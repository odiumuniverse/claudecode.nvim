---@brief [[
--- What each Claude Code hook does for the review. Runs in the hook process, not the editor.
---@brief ]]
---@module 'claudecode.hooks.handlers'

local uv = vim.uv or vim.loop

local M = {}

local EDIT_TOOLS = { Edit = true, Write = true, MultiEdit = true, NotebookEdit = true }
-- Claude's task list: the statusline counts it.
local TASK_TOOLS = { TaskCreate = true, TaskUpdate = true, TodoWrite = true }

-- Bigger files and binary files stay out of review: extmarks over megabytes of text crawl.
M.MAX_BYTES = 2 * 1024 * 1024
-- A Bash snapshot older than this belongs to a call that never finished.
M.STALE_BASH_S = 24 * 3600
-- An edit or a Bash call under way this long ago never finished: it no longer stops a change from
-- outside going into the base. The editor waits as long (controller.EDITING_MAX_AGE_S).
M.EDITING_MAX_AGE_S = 30 * 60
local SNIFF_BYTES = 8000

---A file past MAX_BYTES is not read at all: it stays out of review, and reading it would cost
---the memory and time for nothing.
---@param path string
---@return string|nil data nil when the file is missing or too big
---@return boolean too_big
local function read_all(path)
  local info = uv.fs_stat(path)
  if info and info.size > M.MAX_BYTES then
    return nil, true
  end
  local fd = uv.fs_open(path, "r", 384)
  if not fd then
    return nil, false
  end
  local stat = uv.fs_fstat(fd)
  local data = stat and uv.fs_read(fd, stat.size, 0) or nil
  uv.fs_close(fd)
  return data, false
end

---@param text string|nil
---@param too_big boolean|nil The file was too big to read
---@return boolean
local function reviewable(text, too_big)
  if too_big then
    return false
  end
  if not text then
    return true -- a new file
  end
  return #text <= M.MAX_BYTES and not text:sub(1, SNIFF_BYTES):find("\0", 1, true)
end

local function edit_path(input)
  local tool_input = type(input.tool_input) == "table" and input.tool_input or {}
  local path = tool_input.file_path or tool_input.notebook_path
  return type(path) == "string" and path ~= "" and path or nil
end

-- Claude's permission mode picks the review (docs/DESIGN.md, "How the modes work"): manual asks before every
-- edit, so the proposal opens in Neovim; accept-edits takes edits without review, and so does plan
-- mode, where Claude writes only its plan file; the other modes let Claude go on and leave hunks behind.
local ASK_MODES = { default = true, manual = true }
local UNREVIEWED_MODES = { acceptEdits = true, plan = true }

local function unreviewed(input)
  return UNREVIEWED_MODES[input.permission_mode] == true
end

local function ask()
  return {
    hookSpecificOutput = {
      hookEventName = "PreToolUse",
      permissionDecision = "ask",
      permissionDecisionReason = "Review this edit in Neovim",
    },
  }
end

---Do two lists of hunks hold the same changes, wherever they sit?
---@param a ClaudeCodeHunk[]
---@param b ClaudeCodeHunk[]
---@return boolean
local function same_changes(a, b)
  if #a ~= #b then
    return false
  end
  for i = 1, #a do
    if not (vim.deep_equal(a[i].base_lines, b[i].base_lines) and vim.deep_equal(a[i].cur_lines, b[i].cur_lines)) then
      return false
    end
  end
  return true
end

---Move a base along an edit made without review: only the hunks still waiting for you stay.
local function carry(store, path, before, current, session_id)
  if not before or not current then
    return false
  end
  local text = require("claudecode.review.text")
  local hunks = require("claudecode.review.hunks")
  local joined = false
  -- The base is read under the lock it is written back under: you may keep a hunk meanwhile.
  local moved = store:update(path, function(base)
    local base_lines, before_lines, after_lines =
      (text.to_lines(base.text)), (text.to_lines(before)), (text.to_lines(current))
    local lines = hunks.carry(base_lines, before_lines, after_lines)
    local eol = base.text == "" and current:sub(-1) == "\n" or base.text:sub(-1) == "\n"
    joined = not same_changes(hunks.compute(base_lines, before_lines), hunks.compute(lines, after_lines))
    base.known = current
    return text.to_text(lines, eol)
  end)
  -- An edit that joined a hunk still waiting is part of it now, and a revert takes it back: that
  -- session has to hear of it. An edit away from every hunk is nobody's to revert.
  if moved and joined then
    store:add_session(path, session_id)
  end
  return moved
end

---A change made to these files outside Claude since review last knew them (a formatter in another
---terminal while Neovim did not look) goes into their bases before Claude touches them: after
---Claude's edit it could no longer be told from Claude's (Store:absorb). Not while another edit or
---Bash call of Claude's may be writing them.
---@param store ClaudeCodeReviewStore
---@param paths string[]
local function absorb(store, paths)
  if store:bash_running(M.EDITING_MAX_AGE_S) then
    return
  end
  local editing = store:editing(M.EDITING_MAX_AGE_S)
  for _, path in ipairs(paths) do
    path = require("claudecode.review.store").normalize(path)
    if not editing[path] then
      local current, too_big = read_all(path)
      if not too_big then
        store:absorb(path, current)
      end
    end
  end
end

---After Claude's tool call: review knows the file as the call left it.
---@param store ClaudeCodeReviewStore
---@param path string
local function learn(store, path)
  local current, too_big = read_all(path)
  if current and not too_big then
    store:set_known(path, current)
  end
end

local function context(event, text)
  if not text then
    return nil
  end
  return { hookSpecificOutput = { hookEventName = event, additionalContext = text } }
end

-- Paths in the summary are relative to Claude's working directory, as Claude names them.
-- A session hears of the reverts of its own edits, and of those that no session claims.
local function take_summary(store, input)
  local records = store:take_reverts(input.session_id)
  return require("claudecode.review.summary").render(records, input.cwd)
end

local function pre_tool_use(store, input, env)
  if input.tool_name == "ExitPlanMode" then
    -- The plan opens in Neovim for reading and notes; Claude's own dialog takes the answer, so the
    -- hook decides nothing.
    local tool_input = type(input.tool_input) == "table" and input.tool_input or {}
    require("claudecode.hooks.notify").send(env.nvim, {
      event = "Plan",
      session_id = input.session_id,
      path = type(tool_input.planFilePath) == "string" and tool_input.planFilePath or nil,
      -- Claude may write the file only after this hook.
      plan = type(tool_input.plan) == "string" and tool_input.plan or nil,
    })
    return nil
  end
  if EDIT_TOOLS[input.tool_name] then
    local path = edit_path(input)
    local text, too_big = nil, false
    if path then
      text, too_big = read_all(path)
    end
    if path and reviewable(text, too_big) then
      absorb(store, { path })
      if unreviewed(input) then
        -- No review for this edit: a base already waiting for you only moves along with it.
        if store:get(path) then
          store:save_before(input.tool_use_id, text or "")
        end
        return nil
      end
      local stamp = require("claudecode.review.store").stamp(path)
      -- An earlier edit of this file was refused and you changed the file since: its base is out of date.
      store:forget_refused(path, stamp)
      store:begin_edit(input.tool_use_id, path, store:snapshot(path, input.session_id), stamp, input.tool_name)
      -- You may still take this edit without review: "Yes, and switch to accept edits" at Claude's
      -- prompt. PostToolUse then carries it into the base and needs the file as it was.
      store:save_before(input.tool_use_id, text or "")
      if ASK_MODES[input.permission_mode] and env.before_write then
        return ask()
      end
    end
  elseif input.tool_name == "Bash" then
    store:drop_stale_bash(M.STALE_BASH_S)
    -- A Bash call may write any file under review.
    absorb(
      store,
      vim.tbl_map(function(base)
        return base.path
      end, store:list())
    )
    local tool_input = type(input.tool_input) == "table" and input.tool_input or {}
    local command = type(tool_input.command) == "string" and tool_input.command or nil
    local snaps = require("claudecode.hooks.git").snapshots(input.cwd or uv.cwd(), env.project, command)
    if #snaps > 0 then
      store:save_bash(input.tool_use_id, snaps, M.MAX_BYTES)
    end
  end
end

---Where Claude works after the call: the worktree EnterWorktree went into, else the cwd of the input.
---@param input table
---@return string|nil
local function cwd_after(input)
  local response = type(input.tool_response) == "table" and input.tool_response or {}
  if input.tool_name == "EnterWorktree" and type(response.worktreePath) == "string" then
    return response.worktreePath
  end
  return type(input.cwd) == "string" and input.cwd or nil
end

local function post_tool_use(store, input, env)
  local payload = {
    event = "PostToolUse",
    dir = env.dir,
    tool_name = input.tool_name,
    -- Neovim follows Claude into a worktree and out of it.
    cwd = cwd_after(input),
    -- the editor takes the base of an untracked file Bash changed, and needs to know whose edit it was
    session_id = type(input.session_id) == "string" and input.session_id or nil,
    files = {},
    untracked_changed = {},
  }
  if TASK_TOOLS[input.tool_name] then
    payload.tool_input, payload.tool_response = input.tool_input, input.tool_response
  end

  -- The mode can change between the two hooks of one call (shift+tab, "Yes, and switch to accept
  -- edits" at Claude's prompt). An edit goes without review if PreToolUse took it so (a copy of the
  -- file and no note) or if Claude ends the call in accept-edits or plan mode: you took the edit.
  local before, without_review
  if EDIT_TOOLS[input.tool_name] then
    local noted = store:is_editing(input.tool_use_id)
    before = store:take_before(input.tool_use_id)
    without_review = unreviewed(input) or (before ~= nil and not noted)
  end

  if without_review then
    local path = edit_path(input)
    store:end_edit(input.tool_use_id, path)
    if path then
      local current, too_big = read_all(path)
      if not too_big then
        carry(store, path, before, current, input.session_id)
      end
      -- Without a base there is nothing to move, but an open buffer still has to reload.
      payload.files[1] = require("claudecode.review.store").normalize(path)
    end
  elseif EDIT_TOOLS[input.tool_name] then
    local path = edit_path(input)
    store:end_edit(input.tool_use_id, path)
    if path then
      local base = store:get(path)
      local current, too_big = read_all(path)
      if base and not too_big and base.text == (current or "") and not base.new_file then
        store:remove(path)
      elseif base then
        store:add_session(path, input.session_id)
        learn(store, path)
      end
      payload.files[1] = require("claudecode.review.store").normalize(path)
    end
  elseif input.tool_name == "Bash" then
    local snaps = store:take_bash(input.tool_use_id)
    if snaps then
      -- A call that began before an update of the plugin left one snapshot, not a list.
      if snaps.top then
        snaps = { snaps }
      end
      local changes = require("claudecode.hooks.git").changes_all(snaps)
      store:drop_bash_copies(input.tool_use_id)
      -- Only a base already waiting for you moves along such a change; its buffer reloads.
      local function move_along(change)
        local current, too_big = read_all(change.path)
        if not too_big then
          carry(store, change.path, change.text, current, input.session_id)
        end
        payload.files[#payload.files + 1] = change.path
      end
      -- Git checked these files out when the call moved HEAD: they are not Claude's edits.
      for _, change in ipairs(changes.checked_out) do
        move_along(change)
      end
      if unreviewed(input) then
        -- Bash's edits need no review either.
        for _, change in ipairs(changes.tracked) do
          move_along(change)
        end
        -- Open buffers of the other files Bash wrote reload too; none of them gets a base.
        vim.list_extend(payload.files, changes.created)
        vim.list_extend(payload.files, changes.untracked_changed)
      else
        for _, change in ipairs(changes.tracked) do
          if reviewable(change.text) and reviewable(read_all(change.path)) then
            store:forget_refused(change.path)
            store:snapshot_text(change.path, change.text or "", change.text == nil, input.session_id)
            learn(store, change.path)
            payload.files[#payload.files + 1] = change.path
          end
        end
        for _, path in ipairs(changes.created) do
          if reviewable(read_all(path)) then
            store:forget_refused(path)
            store:snapshot_text(path, "", true, input.session_id)
            learn(store, path)
            payload.files[#payload.files + 1] = path
          end
        end
        payload.untracked_changed = changes.untracked_changed
      end
      for _, file in ipairs(payload.files) do
        store:end_edit(nil, file)
      end
      -- A base this call moved along its checkout, or took over its reset, matches the new HEAD. The
      -- other bases of the repository are left to the editor, which follows HEAD (DESIGN p. 15).
      for _, change in ipairs(vim.list_extend(vim.list_slice(changes.checked_out), changes.tracked)) do
        if change.head then
          store:set_head(change.path, change.head)
        end
      end
    end
  end

  require("claudecode.hooks.notify").send(env.nvim, payload)
  return context("PostToolUse", take_summary(store, input))
end

---@param event string Hook event name from argv
---@param input table Decoded hook input
---@param env { dir: string, nvim: string|nil, before_write: boolean|nil, project: string|nil }
---@return table|nil output JSON object for stdout
function M.handle(event, input, env)
  local store = require("claudecode.review.store").new(env.dir)
  if event == "PreToolUse" then
    return pre_tool_use(store, input, env)
  elseif event == "PostToolUse" then
    return post_tool_use(store, input, env)
  elseif event == "UserPromptSubmit" then
    -- The statusline says Claude works, and later when it is done.
    require("claudecode.hooks.notify").send(env.nvim, { event = "UserPromptSubmit", session_id = input.session_id })
    return context("UserPromptSubmit", take_summary(store, input))
  elseif event == "Stop" then
    require("claudecode.hooks.notify").send(env.nvim, { event = "Stop", session_id = input.session_id })
  elseif event == "Notification" then
    -- "Claude is waiting for your input": shown in Neovim, since the settings turn Claude's own
    -- notification off.
    require("claudecode.hooks.notify").send(env.nvim, {
      event = "Notification",
      message = input.message,
      title = input.title,
      notification_type = input.notification_type,
    })
  end
  return nil
end

---Keep the last hook errors where `:checkhealth claudecode` can show them.
---@param dir string
---@param event string|nil
---@param err any
function M.log(dir, event, err)
  local path = dir .. "/hooks.log"
  local stat = uv.fs_stat(path)
  local mode = (stat and stat.size > 64 * 1024) and "w" or "a"
  local f = io.open(path, mode)
  if f then
    f:write(string.format("%s %s %s\n", os.date("!%Y-%m-%dT%H:%M:%SZ"), tostring(event), tostring(err)))
    f:close()
  end
end

return M
