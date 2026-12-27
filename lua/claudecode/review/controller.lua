---@brief [[
--- Glue between the hooks, the state store and the review engine: attaches the engine to
--- every buffer whose file has a base, saves your cs/cx decisions, and keeps the list of
--- files still waiting for review.
---@brief ]]
---@module 'claudecode.review.controller'

local engine = require("claudecode.review")
local hunk_logic = require("claudecode.review.hunks")
local repo = require("claudecode.review.repo")
local store_mod = require("claudecode.review.store")
local text = require("claudecode.review.text")

local uv = vim.uv or vim.loop

local M = {}

-- An edit that Claude Code was not allowed to make never reports back: forget its note after this long.
M.EDITING_MAX_AGE_S = 30 * 60

-- Waiting for a lock blocks the editor's only thread; a hook holds a lock for a moment, so a lock
-- still there after this long was left behind. The change goes on without it. 20 ms was too short:
-- with three hooks hammering one base, a live hook sometimes held the lock longer, and a session
-- written down in the header was lost.
M.LOCK_WAIT_MS = 100

local state = {
  store = nil, ---@type ClaudeCodeReviewStore|nil
  group = nil, ---@type integer|nil
  pending = {}, ---@type string[]
  -- "top:head" pairs git could not read the objects for: no second try until HEAD moves again.
  unreadable = {}, ---@type table<string, true>
}

local function read_file(path)
  local f = io.open(path, "rb")
  if not f then
    return nil
  end
  local data = f:read("*a")
  f:close()
  return data
end

local function is_dos(buf)
  return vim.bo[buf].fileformat == "dos"
end

local function loaded_buf(path)
  for _, buf in ipairs(vim.api.nvim_list_bufs()) do
    if vim.api.nvim_buf_is_loaded(buf) and vim.bo[buf].buftype == "" then
      local name = vim.api.nvim_buf_get_name(buf)
      if name ~= "" and store_mod.normalize(name) == path then
        return buf
      end
    end
  end
  return nil
end

local function same_lines(a, b, dos)
  return vim.deep_equal((text.to_lines(a, dos)), (text.to_lines(b, dos)))
end

---The loaded buffer of a file. Found by its resolved path, not by bufnr(), which takes a name for a
---pattern: `app/[id]/page.tsx` can match another buffer.
---@param path string Resolved, as the store keeps it
---@return integer|nil
function M.buffer_of(path)
  return loaded_buf(path)
end

---Point the controller at a state directory. A Claude session started from another cwd
---reports its own directory with every hook.
---@param dir string
function M.use_dir(dir)
  if state.store and state.store.dir == dir then
    return
  end
  state.store = store_mod.new(dir, { lock_wait_ms = M.LOCK_WAIT_MS })
  require("claudecode.review.notes").use_dir(dir)
end

---@return ClaudeCodeReviewStore|nil
function M.store()
  return state.store
end

---How far up the folders a new file leaves empty may go: to its work tree, else to the project around
---Neovim's directory. A file outside both (Claude's memory under ~/.claude, say) takes no folder along.
---@param path string
---@return string|nil
local function cleanup_limit(path)
  local top = repo.top_of(path)
  if top then
    return top
  end
  local cwd = uv.fs_realpath(vim.fn.getcwd()) or vim.fn.getcwd()
  local root = repo.top_of(cwd) or cwd
  return vim.startswith(path, root .. "/") and root or nil
end

---A whole new file you reverted is Claude's file, not yours: remove it from disk with the folders it
---leaves empty, and say so. The list of files used to delete it without a word and leave its folder.
---@param path string
---@param buf integer|nil Its buffer, wiped with it
function M.remove_new_file(path, buf)
  if buf and vim.api.nvim_buf_is_valid(buf) then
    pcall(vim.api.nvim_buf_delete, buf, { force = true })
  end
  local limit = cleanup_limit(path)
  vim.fn.delete(path)
  -- fs_rmdir removes only an empty folder.
  local dir = vim.fs.dirname(path)
  while limit and vim.startswith(dir, limit .. "/") and uv.fs_rmdir(dir) do
    dir = vim.fs.dirname(dir)
  end
  vim.notify("claudecode: removed " .. vim.fn.fnamemodify(path, ":~:.") .. ", you reverted the whole new file")
end

---An edit that Claude Code was not allowed to make never reports back, and what changed in the file
---since is yours, not Claude's: forget the bases such edits made.
---@param store ClaudeCodeReviewStore
---@return table<string, true> editing Paths of the edits still under way
local function forget_refused(store)
  local editing, stale = store:editing(M.EDITING_MAX_AGE_S)
  for _, note in ipairs(stale) do
    if note.created then
      store:remove(note.path)
    end
  end
  return editing
end

---Is the file one that an unfinished edit may still be writing, or that you made after Claude Code
---refused that edit? Then it is not listed, reviewed or deleted as Claude's.
---@param path string
---@return boolean
function M.in_doubt(path)
  return state.store ~= nil and state.store:in_doubt(path, M.EDITING_MAX_AGE_S)
end

---A change made to the file outside Claude's tool calls (a formatter, a generator, git without moving
---HEAD, an editor elsewhere) goes into the base, not into Claude's hunks (Store:absorb). Not while
---Claude may be writing the file, an edit of it or any Bash call under way, and not while its buffer
---holds unsaved edits of yours: those go into the base as you type. At first every change on disk
---joined Claude's hunks, and a revert threw away someone else's work.
---@param path string
---@param editing table<string, true> Paths of the edits under way
---@param bash_running? boolean A Bash call is under way; looked up when not given
---@return boolean carried The base moved
local function absorb(path, editing, bash_running)
  local store = state.store
  if not store or editing[path] or store:in_doubt(path, M.EDITING_MAX_AGE_S) then
    return false
  end
  if bash_running == nil then
    bash_running = store:bash_running(M.EDITING_MAX_AGE_S)
  end
  if bash_running then
    return false
  end
  local buf = loaded_buf(path)
  if buf and vim.bo[buf].modified then
    return false
  end
  return store:absorb(path, read_file(path))
end

---No hunk holds the final newline. When the text that came back reaches the end of the file, the
---file gets the final newline, or the lack of it, that the base had.
---@param buf integer
---@param rec ClaudeCodeRevertRecord
---@param base ClaudeCodeReviewBase|nil
local function restore_final_newline(buf, rec, base)
  if not base or base.text == "" then
    return
  end
  local last = rec.line + #rec.base_lines - 1
  if last >= vim.api.nvim_buf_line_count(buf) then
    -- the bytes of a UTF-16 file end in "\n\0": look at the text the buffer holds
    vim.bo[buf].eol = text.decode(base.text, buf):sub(-1) == "\n"
  end
end

---Start or refresh the review of `buf` if its file has a base.
---@param buf integer
function M.attach_if_pending(buf)
  if not state.store or not vim.api.nvim_buf_is_loaded(buf) or vim.bo[buf].buftype ~= "" then
    return
  end
  local name = vim.api.nvim_buf_get_name(buf)
  if name == "" or vim.bo[buf].modified then
    return
  end
  local path = store_mod.normalize(name)
  local store = state.store
  absorb(path, forget_refused(store))
  local base = store:get(path)
  if not base then
    if engine.is_attached(buf) then
      engine.detach(buf)
    end
    return
  end
  if store:in_doubt(path, M.EDITING_MAX_AGE_S) then
    return
  end

  local reverted = false
  local before = (text.to_lines(text.decode(base.text, buf), is_dos(buf)))
  engine.attach(buf, before, {
    on_base = function(lines)
      store:set(path, text.encode(text.to_text(lines, vim.bo[buf].eol, is_dos(buf)), buf))
    end,
    on_revert = function(rec)
      reverted = true
      store:append_revert(rec)
      restore_final_newline(buf, rec, store:get(path))
      require("claudecode.review.notes").drop(buf, rec.line, rec.line + math.max(#rec.base_lines, 1) - 1)
    end,
    on_done = function(reason)
      if reason ~= "resolved" then
        return
      end
      store:remove(path)
      local lines = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
      local empty = #lines == 1 and lines[1] == ""
      -- Nothing of Claude's change is left: you reverted all of it, or it went away on disk and the
      -- buffer was read again. Its notes go with it; after cs they stay.
      if vim.deep_equal(lines, before) or (base.new_file and empty) then
        require("claudecode.review.notes").drop_file(path)
      end
      if base.new_file and reverted and empty then
        vim.schedule(function()
          M.remove_new_file(path, buf)
        end)
      end
      M.refresh_pending()
    end,
    -- Read from disk again: a change from outside Claude goes into the base, and the review starts
    -- over on the new base. Later, since the engine is in the middle of its own callback.
    on_reload = function()
      vim.schedule(function()
        if vim.api.nvim_buf_is_valid(buf) and absorb(path, forget_refused(store)) then
          M.attach_if_pending(buf)
        end
      end)
    end,
  })
  require("claudecode.review.notes").map_send(buf)
end

---Re-read a file Claude rewrote. Reload without a prompt even with 'noautoread'.
local function reload(buf)
  vim.api.nvim_buf_call(buf, function()
    if vim.api.nvim_get_option_value("autoread", { buf = buf }) then
      vim.cmd("silent! checktime " .. buf)
    else
      vim.cmd("silent! edit")
    end
  end)
end

---Handle a PostToolUse notification from the hook process.
---@param payload { dir: string|nil, tool_name: string|nil, session_id: string|nil, cwd: string|nil, files: string[]|nil, untracked_changed: string[]|nil }
function M.on_hook(payload)
  if payload.dir and payload.dir ~= "" then
    M.use_dir(payload.dir)
  end
  if not state.store then
    return
  end
  -- Into a worktree first, so that the files below reload where you look at them.
  require("claudecode.features.worktree").follow(payload.cwd)
  local files = vim.deepcopy(payload.files or {})

  -- An untracked file has no snapshot in git: its open buffer still holds the old text (DESIGN p. 13).
  for _, path in ipairs(payload.untracked_changed or {}) do
    local buf = loaded_buf(path)
    if buf and not vim.bo[buf].modified then
      local old = text.encode(text.buffer_text(buf), buf)
      local now = read_file(path)
      if now and old ~= now then
        state.store:snapshot_text(path, old, false, payload.session_id)
        files[#files + 1] = path
      end
    end
  end

  for _, path in ipairs(files) do
    local buf = loaded_buf(path)
    if buf then
      if vim.bo[buf].modified then
        -- A file without a base (an edit taken without review) has no review to start.
        local later = state.store:get(path) and " Review starts after :e! loads Claude's version." or ""
        vim.notify(
          "claudecode: Claude changed "
            .. vim.fn.fnamemodify(path, ":~:.")
            .. " on disk, but the buffer has unsaved edits."
            .. later,
          vim.log.levels.WARN
        )
      else
        reload(buf)
        M.attach_if_pending(buf)
      end
    end
  end
  M.refresh_pending()
end

---Read objects named `<rev>` or `<rev>:<path>` through one `git cat-file --batch`.
---@param top string
---@param specs string[]
---@return table<integer, string|false>|nil objects By index in `specs`: the contents, false when git has no
---  such object; nil when git failed
local function cat_objects(top, specs)
  local ok, res = pcall(function()
    return vim
      .system({ "git", "-C", top, "cat-file", "--batch" }, {
        stdin = table.concat(specs, "\n") .. "\n",
        text = false,
        env = { GIT_OPTIONAL_LOCKS = "0" },
      })
      :wait(5000)
  end)
  if not ok or res.code ~= 0 or not res.stdout then
    return nil
  end
  local out, pos, objects = res.stdout, 1, {}
  for i = 1, #specs do
    local eol = out:find("\n", pos, true)
    if not eol then
      return nil
    end
    local size = tonumber(out:sub(pos, eol - 1):match("^%x+ %a+ (%d+)$"))
    if size then
      objects[i] = out:sub(eol + 1, eol + size)
      pos = eol + size + 2
    else
      objects[i] = false -- "<spec> missing"
      pos = eol + 1
    end
  end
  return objects
end

---Move a base along a change between two commits, as the hooks move one along an edit made without
---review: the hunks still waiting stay. Blobs carry no CR where a checkout writes CRLF.
---@param base_text string
---@param old string The file in the commit the base matched
---@param new string The file in the commit HEAD points to now
---@return string
local function carried(base_text, old, new)
  local dos = base_text:find("\r\n", 1, true) ~= nil
  local lines =
    hunk_logic.carry((text.to_lines(base_text, dos)), (text.to_lines(old, true)), (text.to_lines(new, true)))
  local eol = base_text == "" and new:sub(-1) == "\n" or base_text:sub(-1) == "\n"
  return text.to_text(lines, eol, dos)
end

---Move the bases of the work tree `top` from the commits they matched to `head`.
---@param store ClaudeCodeReviewStore
---@param top string
---@param head string
---@param bases ClaudeCodeReviewBase[]
---@param changed string[] Paths whose base moved or went away are added here
---@return boolean ok False when git could not read the objects
local function move_to_head(store, top, head, bases, changed)
  local specs, at = {}, {}
  local function ask(spec)
    specs[#specs + 1] = spec
    return #specs
  end
  for i, base in ipairs(bases) do
    local rel = base.path:sub(#top + 2)
    at[i] = {
      commit = base.head and ask(base.head .. "^{commit}"),
      old = base.head and ask(base.head .. ":" .. rel),
      new = ask(head .. ":" .. rel),
    }
  end
  local objects = cat_objects(top, specs)
  if not objects then
    return false
  end
  for i, base in ipairs(bases) do
    -- A commit git no longer has (or none: the repository had no commit yet) cannot say what changed.
    local known = base.head ~= nil and objects[at[i].commit] ~= false
    local old = known and objects[at[i].old] or ""
    local new = objects[at[i].new] or nil
    local current = read_file(base.path)
    local gone = (current == nil and base.new_file) or (current ~= nil and same_lines(base.text, current, true))
    if not gone then
      -- Committed with the rest of HEAD, or checked out over: nothing of Claude's change waits there.
      -- A file that equals HEAD is committed even where carrying a change next to a hunk leaves it out.
      local moved = known and carried(base.text, old, new or "") or base.text
      local committed = current ~= nil and new ~= nil and same_lines(new, current, true)
      if committed or (current == nil and new == nil) or (current ~= nil and same_lines(moved, current, true)) then
        store:remove(base.path)
      else
        store:update(base.path, function(b)
          b.head = head
          return known and carried(b.text, old, new or "") or b.text
        end)
      end
    end
    -- A change that is gone without review goes below, with its notes, as after a discard.
    changed[#changed + 1] = base.path
  end
  return true
end

---Bases follow git's HEAD (DESIGN p. 15). Once HEAD of a work tree has moved since a base matched it
---(a commit, a branch switch, a rebase or a pull, yours in lazygit or Claude's), the base moves along
---the change between the two commits, as it does along Claude's own checkout, and a file that then
---equals its base is kept, as committed. The bases of a work tree that is gone, a removed worktree,
---go with it. HEAD is read from the files of the git directory: git runs only when it moved.
---@param store ClaudeCodeReviewStore
---@param bases ClaudeCodeReviewBase[]
---@param editing table<string, true> Paths of the edits under way: their turn comes after the edit
---@return string[] changed Paths whose base moved or went away
local function follow_heads(store, bases, editing)
  local by_top, changed = {}, {}
  for _, base in ipairs(bases) do
    if not editing[base.path] then
      local top = base.top
      if not top then
        -- A base older than this rule: it matches the HEAD of now as far as anyone can tell.
        top = repo.top_of(base.path)
        local now = top and repo.head(top)
        if now then
          store:update(base.path, function(b)
            b.top, b.head = top, now.head
            return b.text
          end)
        end
      elseif vim.startswith(base.path, top .. "/") and not base.path:find("\n", 1, true) then
        -- `git cat-file --batch` reads one name per line.
        by_top[top] = by_top[top] or {}
        table.insert(by_top[top], base)
      end
    end
  end
  for top, group in pairs(by_top) do
    if not uv.fs_stat(top) then
      for _, base in ipairs(group) do
        store:remove(base.path)
        require("claudecode.review.notes").drop_file(base.path)
        changed[#changed + 1] = base.path
      end
    else
      local now = repo.head(top)
      local moved = vim.tbl_filter(function(base)
        return now ~= nil and base.head ~= now.head
      end, group)
      local key = now and (top .. ":" .. now.head)
      if #moved > 0 and not state.unreadable[key] and not move_to_head(store, top, now.head, moved, changed) then
        state.unreadable[key] = true
      end
    end
  end
  return changed
end

---Files whose base still differs from the file on disk. Drops the bases that no longer do,
---and tells listeners (zen counter, picker) when the list changes.
---@return string[] paths
function M.refresh_pending()
  local pending = {}
  local moved = {}
  if state.store then
    -- PreToolUse takes the base before Claude writes: it equals the file until then (or the file
    -- is not there yet), and the user may well be refreshing the list while Claude waits for permission.
    local editing = forget_refused(state.store)
    local bases = state.store:list()
    moved = follow_heads(state.store, bases, editing)
    -- A change from outside Claude goes into the base before anything is counted.
    local bash_running = state.store:bash_running(M.EDITING_MAX_AGE_S)
    for _, base in ipairs(bases) do
      if absorb(base.path, editing, bash_running) then
        moved[#moved + 1] = base.path
      end
    end
    if #moved > 0 then
      bases = state.store:list()
    end
    for _, base in ipairs(bases) do
      local current = read_file(base.path)
      local unchanged = (current == nil and base.new_file) or (current ~= nil and same_lines(base.text, current, false))
      -- A file in doubt is not Claude's yet, and perhaps never: neither listed nor forgotten.
      if not state.store:in_doubt(base.path, M.EDITING_MAX_AGE_S) then
        if not unchanged then
          pending[#pending + 1] = base.path
        elseif not editing[base.path] then
          -- a leftover: Claude's new file is gone again, or the file already equals its base
          state.store:remove(base.path)
          require("claudecode.review.notes").drop_file(base.path)
        end
      end
    end
  end
  table.sort(pending)
  state.pending = pending
  M.announce()
  -- An open file whose base moved along HEAD shows the hunks against the new base, or none.
  for _, path in ipairs(moved) do
    local buf = loaded_buf(path)
    if buf and not vim.bo[buf].modified then
      M.attach_if_pending(buf)
    end
  end
  return state.pending
end

---Tell listeners (zen, a statusline) what waits for you: the files and the notes.
function M.announce()
  vim.api.nvim_exec_autocmds("User", {
    pattern = "ClaudeCodeReviewPending",
    data = {
      count = #state.pending,
      files = vim.deepcopy(state.pending),
      notes = require("claudecode.review.notes").count(),
    },
  })
end

---@return string[]
function M.pending()
  return vim.deepcopy(state.pending)
end

---What waits for you as a short text for a statusline: "review: 2 files · 3 notes", or "" when
---nothing waits, so that a statusline component disappears. Called without counts, as a statusline
---does, it starts with the hint of the hunk under the cursor when that went to the statusline
---(`hint_overflow`), then what Claude does ("Claude: working"); zen passes its counts and keeps its
---counter short, with Claude in front of you anyway.
---@param files? integer Files waiting for review; the controller's count by default
---@param notes? integer Notes not sent yet
---@return string
function M.status(files, notes)
  local statusline = files == nil
  local hint = statusline and require("claudecode.review.render").overflowing_hint(vim.api.nvim_get_current_buf())
  files = files or #state.pending
  notes = notes or require("claudecode.review.notes").count()
  local parts = {}
  if files > 0 then
    parts[#parts + 1] = ("%d %s"):format(files, files == 1 and "file" or "files")
  end
  if notes > 0 then
    parts[#parts + 1] = ("%d %s"):format(notes, notes == 1 and "note" or "notes")
  end
  local out = {}
  out[#out + 1] = hint or nil
  local claude = statusline and require("claudecode.review.bridge").activity() or ""
  out[#out + 1] = claude ~= "" and claude or nil
  out[#out + 1] = #parts > 0 and ("review: " .. table.concat(parts, " · ")) or nil
  return table.concat(out, " · ")
end

---Open the file after (or before) the one in `bufnr` among the files waiting for review, at its
---first (or last) hunk. The list goes in path order and wraps around. A proposal under review
---before write is not on the list and goes nowhere.
---@param bufnr integer
---@param direction "next"|"prev"
---@return boolean opened
function M.goto_file(bufnr, direction)
  -- The buffer may be gone already: a resolved proposal or a reverted new file wipes it.
  if not vim.api.nvim_buf_is_valid(bufnr) or vim.b[bufnr].claudecode_proposal then
    return false
  end
  local current = store_mod.normalize(vim.api.nvim_buf_get_name(bufnr))
  local others = vim.tbl_filter(function(path)
    return path ~= current
  end, M.refresh_pending())
  if #others == 0 then
    return false
  end
  local forward = direction == "next"
  local target = forward and others[1] or others[#others]
  for i = 1, #others do
    local path = forward and others[i] or others[#others + 1 - i]
    if (forward and path > current) or (not forward and path < current) then
      target = path
      break
    end
  end
  local ok, err = pcall(vim.cmd.edit, vim.fn.fnameescape(target))
  if not ok then
    vim.notify("claudecode: " .. tostring(err), vim.log.levels.WARN)
    return false
  end
  engine.jump(vim.api.nvim_get_current_buf(), forward and "first" or "last")
  return true
end

---The keys that move between hunks, global as well: a buffer under review has its own, and in any
---other file they go to the files waiting for review. Without them `]k` in a file of your own did
---nothing, and the user took the review for broken.
---@param keymaps { next: string|false|nil, prev: string|false|nil }|nil
local function map_moves(keymaps)
  for _, lhs in ipairs(state.moves or {}) do
    pcall(vim.keymap.del, "n", lhs)
  end
  state.moves = {}
  for direction, lhs in pairs(keymaps or {}) do
    -- A global mapping of your own stays: it is yours outside review, ours inside.
    local yours = vim.fn.maparg(lhs or "", "n", false, true)
    if lhs and not (yours.lhs and yours.buffer == 0) then
      vim.keymap.set("n", lhs, function()
        if not M.goto_file(vim.api.nvim_get_current_buf(), direction) then
          vim.notify("claudecode: nothing waits for review")
        end
      end, { desc = "Claude review: " .. direction .. " file waiting for review" })
      state.moves[#state.moves + 1] = lhs
    end
  end
end

---@param opts { dir: string|nil, keymaps: { next: string|false|nil, prev: string|false|nil }|nil }|nil
function M.setup(opts)
  opts = opts or {}
  M.use_dir(opts.dir or require("claudecode.hooks").state_dir(vim.fn.getcwd()))
  map_moves(opts.keymaps)
  require("claudecode.diff_provider").tool_of = function(path)
    return state.store and state.store:edit_tool(path, M.EDITING_MAX_AGE_S)
  end
  state.group = vim.api.nvim_create_augroup("ClaudeCodeReviewController", { clear = true })
  vim.api.nvim_create_autocmd("BufReadPost", {
    group = state.group,
    callback = function(ev)
      -- Notes first: the review keeps their keys and gives them back once every hunk is decided.
      require("claudecode.review.notes").attach(ev.buf)
      M.attach_if_pending(ev.buf)
    end,
  })
  vim.api.nvim_create_autocmd("BufWritePost", {
    group = state.group,
    callback = function(ev)
      require("claudecode.review.notes").written(ev.buf)
    end,
  })
  -- A change you threw away in lazygit, a shell or another app stayed in the list and the
  -- statusline until the next hook: look at the disk again when you may have changed it.
  vim.api.nvim_create_autocmd({ "TermClose", "FocusGained", "ShellCmdPost" }, {
    group = state.group,
    callback = function()
      M.refresh_pending()
    end,
  })
  for _, buf in ipairs(vim.api.nvim_list_bufs()) do
    M.attach_if_pending(buf)
  end
  M.refresh_pending()
end

---Undo setup: detach every buffer and drop the autocmds. Used by tests.
function M.teardown()
  if state.group then
    pcall(vim.api.nvim_del_augroup_by_id, state.group)
    state.group = nil
  end
  for _, buf in ipairs(vim.api.nvim_list_bufs()) do
    if engine.is_attached(buf) then
      engine.detach(buf)
    end
  end
  map_moves(nil)
  state.store = nil
  state.pending = {}
  state.unreadable = {}
  require("claudecode.review.notes").reset()
  require("claudecode.diff_provider").tool_of = function()
    return nil
  end
end

return M
