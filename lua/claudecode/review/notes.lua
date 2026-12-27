---@brief [[
--- Notes on Claude's changes: what you want Claude to rework, typed right under the line in
--- question. They are kept on disk next to the bases and go to Claude together, in one message.
---@brief ]]
---@module 'claudecode.review.notes'

local note_box = require("claudecode.review.note_box")

local M = {}

M.ns = vim.api.nvim_create_namespace("claudecode_review_notes")
-- The lines of each note in a loaded buffer, kept apart from what is drawn.
local track_ns = vim.api.nvim_create_namespace("claudecode_review_notes_track")

---@class ClaudeCodeReviewNotesOpts
---@field send? "batch"|"enter"
---@field advance? boolean
---@field send_keymap? string|false Global normal-mode key that sends every note
---@field local_send_keymap? string|false The same in a file under review or with a note; Enter without notes
---@field note_keymap? string|false Normal-mode key for a note on the line, in every file
---@field note_range_keymap? string|false Visual-mode key for a note on the selected lines, in every file

---@class ClaudeCodeReviewNote
---@field id integer
---@field path string
---@field first integer 1-based
---@field last integer
---@field text string
---@field created_at integer

local DEFAULTS = {
  send = "batch",
  advance = true,
  send_keymap = false,
  local_send_keymap = false,
  note_keymap = false,
  note_range_keymap = false,
}

local config = vim.deepcopy(DEFAULTS)

---@type { dir: string|nil, notes: ClaudeCodeReviewNote[], marks: table<integer, { buf: integer, track: integer, shown: integer }>, send_key: string|nil }
local state = { dir = nil, notes = {}, marks = {}, send_key = nil }

---Does a buffer-local mapping of another plugin hold the key? Then it stays.
---@param bufnr integer
---@param mode string
---@param lhs string
---@return boolean
local function taken(bufnr, mode, lhs)
  return vim.api.nvim_buf_call(bufnr, function()
    return vim.fn.maparg(lhs, mode, false, true)
  end).buffer == 1
end

---The note keys in a file Claude never touched, as Cursor's Cmd+K: select, say what to do, and the
---change comes back as hunks. Mapped before the review attaches, which keeps a buffer's own mappings
---and gives them back once every hunk is decided. Not in a terminal, help, a list or a tree, and not
---over a buffer-local mapping of another plugin.
---@param bufnr integer
local function map_note_keys(bufnr)
  if vim.bo[bufnr].buftype ~= "" or vim.api.nvim_buf_get_name(bufnr) == "" then
    return
  end
  local function map(mode, lhs, callback)
    if lhs and not taken(bufnr, mode, lhs) then
      vim.keymap.set(mode, lhs, callback, { buffer = bufnr, desc = "Claude: note for Claude" })
    end
  end
  map("n", config.note_keymap, function()
    local row = vim.api.nvim_win_get_cursor(0)[1]
    M.open(bufnr, row, row)
  end)
  map("x", config.note_range_keymap, function()
    local first, last = vim.fn.line("v"), vim.fn.line(".")
    vim.cmd.normal({ args = { vim.keycode("<Esc>") }, bang = true })
    M.open(bufnr, math.min(first, last), math.max(first, last))
  end)
end

---@param opts ClaudeCodeReviewNotesOpts|nil
function M.setup(opts)
  config = vim.tbl_extend("force", vim.deepcopy(DEFAULTS), opts or {})
  if state.send_key then
    pcall(vim.keymap.del, "n", state.send_key)
    state.send_key = nil
  end
  -- Global, not buffer-local: the last cs of a review takes the buffer's keys away, and that is
  -- just when you want to send.
  if config.send_keymap then
    vim.keymap.set("n", config.send_keymap, function()
      M.send_all()
    end, { desc = "Claude: send the review notes" })
    state.send_key = config.send_keymap
  end
  for _, bufnr in ipairs(vim.api.nvim_list_bufs()) do
    local noted = vim.iter(state.marks):any(function(_, mark)
      return mark.buf == bufnr
    end)
    if vim.api.nvim_buf_is_loaded(bufnr) then
      if noted or require("claudecode.review").is_attached(bufnr) then
        M.map_send(bufnr)
      end
      map_note_keys(bufnr)
    end
  end
  pcall(vim.api.nvim_del_user_command, "ClaudeCodeReviewSend")
  vim.api.nvim_create_user_command("ClaudeCodeReviewSend", function()
    M.send_all()
  end, { desc = "Claude: send the review notes" })
  -- Virtual lines do not wrap: a box drawn for a wider window would lose its right edge once the
  -- Claude split, zen or a :vsplit narrows the window.
  vim.api.nvim_create_autocmd({ "WinResized", "VimResized" }, {
    group = vim.api.nvim_create_augroup("ClaudeCodeReviewNotes", { clear = true }),
    callback = function()
      M.refit()
    end,
  })
end

---Shift+Enter in Normal mode sends the notes, as it does in the box: the user pressed it after the
---last note and nothing happened. Only in a file under review or with a note, so neo-tree, quickfix
---and other lists keep theirs; without a note to send it is Enter.
---@param bufnr integer
function M.map_send(bufnr)
  local lhs = config.local_send_keymap
  local mapped = vim.b[bufnr].claudecode_notes_send
  if mapped == lhs then
    return
  end
  if mapped then
    pcall(vim.keymap.del, "n", mapped, { buffer = bufnr })
    vim.b[bufnr].claudecode_notes_send = nil
  end
  if not lhs or taken(bufnr, "n", lhs) then
    return
  end
  vim.keymap.set("n", lhs, function()
    if #state.notes > 0 then
      M.send_all()
    else
      local count = vim.v.count > 0 and vim.v.count or ""
      vim.api.nvim_feedkeys(vim.keycode(count .. "<CR>"), "mi", false)
    end
  end, { buffer = bufnr, desc = "Claude: send the review notes" })
  vim.b[bufnr].claudecode_notes_send = lhs
end

local function file_of(dir)
  return dir .. "/notes.json"
end

---Write the notes through a temporary file and a rename, as the store writes bases.
local function persist()
  if not state.dir then
    return
  end
  vim.fn.mkdir(state.dir, "p", tonumber("700", 8))
  local path = file_of(state.dir)
  local tmp = path .. ".tmp" .. vim.uv.os_getpid()
  local f = io.open(tmp, "wb")
  if not f then
    return
  end
  f:write(vim.json.encode({ version = 1, notes = state.notes }))
  f:close()
  vim.uv.fs_rename(tmp, path)
  require("claudecode.review.controller").announce()
end

---@param bufnr integer
---@return string|nil path
local function path_of(bufnr)
  local name = vim.api.nvim_buf_get_name(bufnr)
  if name == "" then
    return nil
  end
  return require("claudecode.review.store").normalize(name)
end

---Break `text` into lines of at most `width` display cells, at spaces where it can.
---@param text string
---@param width integer
---@return string[]
local function wrap(text, width)
  local out = {}
  for _, line in ipairs(vim.split(text, "\n", { plain = true })) do
    -- The indentation of code in a note stays; past the box's width it cannot.
    local indent = line:match("^%s*"):sub(1, math.floor(width / 2))
    local cur = indent
    for word in line:gmatch("%S+") do
      local joined = cur == indent and (indent .. word) or (cur .. " " .. word)
      if vim.fn.strdisplaywidth(joined) <= width then
        cur = joined
      else
        if cur ~= indent then
          out[#out + 1] = cur
        end
        while vim.fn.strdisplaywidth(word) > width do
          local part = vim.fn.strcharpart(word, 0, width)
          out[#out + 1] = part
          word = vim.fn.strcharpart(word, vim.fn.strchars(part))
        end
        cur = word
      end
    end
    out[#out + 1] = cur
  end
  return out
end

---A saved note as the box it was typed in, dimmed and without the hints, so it stays where your eyes
---were. The user found the one gray line it used to be hard to find. As high as the live box at most.
---@param text string
---@param width integer Text width of the box, as note_box.width gives it
---@return table[] virt_lines
function M.frame(text, width)
  local border, inner = "ClaudeCodeReviewNoteBorder", "ClaudeCodeReviewNote"
  local title = " note "
  local lines = { { { "╭" .. title .. string.rep("─", width - vim.fn.strdisplaywidth(title)) .. "╮", border } } }
  local wrapped = wrap(text, width - 2)
  local max = note_box.MAX_HEIGHT
  if #wrapped > max then
    wrapped = vim.list_slice(wrapped, 1, max - 1)
    wrapped[#wrapped + 1] = "…"
  end
  for _, line in ipairs(wrapped) do
    local pad = string.rep(" ", width - 2 - vim.fn.strdisplaywidth(line))
    lines[#lines + 1] = { { "│ ", border }, { line .. pad, inner }, { " │", border } }
  end
  lines[#lines + 1] = { { "╰" .. string.rep("─", width) .. "╯", border } }
  return lines
end

---Draw a saved note as a dimmed box under its last line.
---@param note ClaudeCodeReviewNote
---@param bufnr integer
local function draw(note, bufnr)
  local mark = state.marks[note.id]
  local first, last = note.first, note.last
  if mark then
    local pos = vim.api.nvim_buf_get_extmark_by_id(bufnr, track_ns, mark.track, { details = true })
    if pos[1] then
      first, last = pos[1] + 1, (pos[3].end_row or pos[1]) + 1
    end
  end
  local count = vim.api.nvim_buf_line_count(bufnr)
  first, last = math.min(first, count), math.min(last, count)
  local track = vim.api.nvim_buf_set_extmark(bufnr, track_ns, first - 1, 0, {
    id = mark and mark.track or nil,
    end_row = last - 1,
    end_col = 0,
    right_gravity = false,
    end_right_gravity = true,
  })
  -- Virtual lines belong to the buffer, not to a window: fit the narrowest window that shows it.
  local width
  for _, win in ipairs(vim.fn.win_findbuf(bufnr)) do
    width = math.min(width or math.huge, note_box.width(win))
  end
  local shown = vim.api.nvim_buf_set_extmark(bufnr, M.ns, last - 1, 0, {
    id = mark and mark.shown or nil,
    virt_lines = M.frame(note.text, width or note_box.width(nil)),
  })
  state.marks[note.id] = { buf = bufnr, track = track, shown = shown }
  M.map_send(bufnr)
end

---Take the dimmed box off the screen while the live box edits the note; its lines stay tracked.
---@param note ClaudeCodeReviewNote
local function hide(note)
  local mark = state.marks[note.id]
  if mark and mark.shown and vim.api.nvim_buf_is_valid(mark.buf) then
    pcall(vim.api.nvim_buf_del_extmark, mark.buf, M.ns, mark.shown)
    mark.shown = nil
  end
end

---Draw every shown note again at the width of its window now.
function M.refit()
  for _, note in ipairs(state.notes) do
    local mark = state.marks[note.id]
    -- A box hidden for editing stays hidden.
    if mark and mark.shown and vim.api.nvim_buf_is_valid(mark.buf) then
      draw(note, mark.buf)
    end
  end
end

---@param note ClaudeCodeReviewNote
local function undraw(note)
  local mark = state.marks[note.id]
  if mark and vim.api.nvim_buf_is_valid(mark.buf) then
    pcall(vim.api.nvim_buf_del_extmark, mark.buf, track_ns, mark.track)
    pcall(vim.api.nvim_buf_del_extmark, mark.buf, M.ns, mark.shown)
  end
  state.marks[note.id] = nil
end

---Draw the notes of a buffer that was just read, and give it the note keys.
---@param bufnr integer
function M.attach(bufnr)
  local path = path_of(bufnr)
  if not path then
    return
  end
  map_note_keys(bufnr)
  for _, note in ipairs(state.notes) do
    if note.path == path then
      draw(note, bufnr)
    end
  end
end

---Use the notes in a state directory: the one of the project Claude works in.
---@param dir string
function M.use_dir(dir)
  if state.dir == dir then
    return
  end
  for _, note in ipairs(state.notes) do
    undraw(note)
  end
  state.dir = dir
  state.notes = {}
  local f = io.open(file_of(dir), "rb")
  if f then
    local ok, data = pcall(vim.json.decode, f:read("*a"))
    f:close()
    if ok and type(data) == "table" and type(data.notes) == "table" then
      state.notes = data.notes
    end
  end
  for _, bufnr in ipairs(vim.api.nvim_list_bufs()) do
    if vim.api.nvim_buf_is_loaded(bufnr) then
      M.attach(bufnr)
    end
  end
end

---Forget the directory and take the notes off the screen; they stay on disk. Used by teardown.
function M.reset()
  for _, note in ipairs(state.notes) do
    undraw(note)
  end
  state.dir, state.notes = nil, {}
end

---@return integer
function M.count()
  return #state.notes
end

---@return ClaudeCodeReviewNote[]
function M.list()
  return vim.deepcopy(state.notes)
end

---The note whose lines take in `row` of the buffer.
---@param bufnr integer
---@param row integer
---@return ClaudeCodeReviewNote|nil
local function note_at(bufnr, row)
  for _, note in ipairs(state.notes) do
    local mark = state.marks[note.id]
    if mark and mark.buf == bufnr then
      local pos = vim.api.nvim_buf_get_extmark_by_id(bufnr, track_ns, mark.track, { details = true })
      if pos[1] and row - 1 >= pos[1] and row - 1 <= (pos[3].end_row or pos[1]) then
        return note
      end
    end
  end
end

---Is there a note on any of the lines `first`..`last` of the buffer?
---@param bufnr integer
---@param first integer
---@param last integer
---@return boolean
function M.noted(bufnr, first, last)
  for _, note in ipairs(state.notes) do
    local mark = state.marks[note.id]
    if mark and mark.buf == bufnr then
      local pos = vim.api.nvim_buf_get_extmark_by_id(bufnr, track_ns, mark.track, { details = true })
      if pos[1] and pos[1] + 1 <= last and (pos[3].end_row or pos[1]) + 1 >= first then
        return true
      end
    end
  end
  return false
end

---Forget the notes on lines `first`..`last`: you reverted them, and the text they were about is gone.
---@param bufnr integer
---@param first integer
---@param last integer
function M.drop(bufnr, first, last)
  local before = #state.notes
  state.notes = vim.tbl_filter(function(note)
    local mark = state.marks[note.id]
    if not (mark and mark.buf == bufnr) then
      return true
    end
    local pos = vim.api.nvim_buf_get_extmark_by_id(bufnr, track_ns, mark.track, { details = true })
    if pos[1] and pos[1] + 1 <= last and (pos[3].end_row or pos[1]) + 1 >= first then
      undraw(note)
      return false
    end
    return true
  end, state.notes)
  if #state.notes ~= before then
    persist()
  end
end

---Forget every note of a file whose change from Claude went away without review: git checkout,
---a discard in lazygit, or Claude undid it. They were about that change. After `cs` they stay.
---@param path string
function M.drop_file(path)
  local before = #state.notes
  state.notes = vim.tbl_filter(function(note)
    if note.path == path then
      undraw(note)
      return false
    end
    return true
  end, state.notes)
  if #state.notes ~= before then
    persist()
  end
end

---@param id integer
---@return boolean forgotten
local function forget(id)
  local before = #state.notes
  state.notes = vim.tbl_filter(function(note)
    if note.id == id then
      undraw(note)
      return false
    end
    return true
  end, state.notes)
  return #state.notes ~= before
end

---Delete a note, whether its file is open or not.
---@param id integer
function M.remove(id)
  if forget(id) then
    persist()
  end
end

---Save the text of a note, a new one or `note`; an empty text deletes it.
---@param bufnr integer
---@param first integer
---@param last integer
---@param text string
---@param note ClaudeCodeReviewNote|nil
local function save(bufnr, first, last, text, note)
  if note then
    if text == "" then
      forget(note.id)
    else
      note.text = text
      draw(note, bufnr)
    end
  elseif text ~= "" then
    local id = 1
    for _, n in ipairs(state.notes) do
      id = math.max(id, n.id + 1)
    end
    note = { id = id, path = path_of(bufnr), first = first, last = last, text = text, created_at = os.time() }
    state.notes[#state.notes + 1] = note
    draw(note, bufnr)
  end
  persist()
end

---Open the box for a note on lines `first`..`last` of the buffer, or for the note already there.
---@param bufnr integer
---@param first integer
---@param last integer
---@param opts { advance: boolean|nil }|nil `advance = false` keeps the cursor still after Enter
function M.open(bufnr, first, last, opts)
  local advance = config.advance and not (opts and opts.advance == false)
  local win = vim.api.nvim_win_get_buf(0) == bufnr and vim.api.nvim_get_current_win() or vim.fn.win_findbuf(bufnr)[1]
  if not win or not path_of(bufnr) then
    return
  end
  local note = note_at(bufnr, first)
  if note then
    local mark = state.marks[note.id]
    local pos = vim.api.nvim_buf_get_extmark_by_id(bufnr, track_ns, mark.track, { details = true })
    first, last = pos[1] + 1, (pos[3].end_row or pos[1]) + 1
  end
  local name = vim.fn.fnamemodify(vim.api.nvim_buf_get_name(bufnr), ":t")
  local lines = first == last and tostring(first) or (first .. "-" .. last)
  local function save_and_send(text)
    save(bufnr, first, last, text, note)
    M.send_all()
  end
  -- The live box takes the place of the dimmed one while you edit; it comes back if you do not save.
  local function put_back()
    if note and state.marks[note.id] and vim.api.nvim_buf_is_valid(bufnr) then
      draw(note, bufnr)
    end
  end
  if note then
    hide(note)
  end
  note_box.open(win, last, {
    ns = M.ns,
    title = " note · " .. name .. ":" .. lines .. " ",
    footer = config.send == "enter" and " ⏎ send · esc cancel " or " ⏎ save · ⇧⏎ send all · esc cancel ",
    text = note and note.text or nil,
    keys = {
      ["<CR>"] = config.send == "enter" and save_and_send or function(text)
        save(bufnr, first, last, text, note)
        -- A note is a decision on the hunk: on to the next one, as after cs. In a file without review
        -- it decides nothing, and the cursor stays.
        local review = require("claudecode.review")
        if advance and text ~= "" and review.is_attached(bufnr) then
          review.move_on(bufnr, first)
        end
      end,
      ["<S-CR>"] = save_and_send,
      -- For a terminal that sends Shift+Enter as a plain Enter.
      ["<C-s>"] = save_and_send,
      ["<Esc>"] = put_back,
    },
    on_dismiss = put_back,
  })
end

---Where a note sits now: the lines of its mark while its buffer is loaded, else the saved ones.
---@param note ClaudeCodeReviewNote
---@return integer first, integer last, integer|nil bufnr
local function lines_of(note)
  local mark = state.marks[note.id]
  if mark and vim.api.nvim_buf_is_valid(mark.buf) then
    local pos = vim.api.nvim_buf_get_extmark_by_id(mark.buf, track_ns, mark.track, { details = true })
    if pos[1] then
      return pos[1] + 1, (pos[3].end_row or pos[1]) + 1, mark.buf
    end
  end
  return note.first, note.last, nil
end

---Open the file of a note at the note, with its box to edit it. Editing decides nothing, so the
---cursor stays on the note after Enter.
---@param id integer
function M.edit(id)
  local note
  for _, n in ipairs(state.notes) do
    if n.id == id then
      note = n
    end
  end
  if not note then
    return
  end
  vim.cmd.edit(vim.fn.fnameescape(note.path))
  local bufnr = vim.api.nvim_get_current_buf()
  local first, last = lines_of(note)
  local count = vim.api.nvim_buf_line_count(bufnr)
  first, last = math.min(first, count), math.min(last, count)
  vim.api.nvim_win_set_cursor(0, { first, 0 })
  M.open(bufnr, first, last, { advance = false })
end

---The buffer is on disk now: its notes keep their lines there, for when the buffer is gone.
---Unsaved edits that move a note do not count, since they may never reach the file.
---@param bufnr integer
function M.written(bufnr)
  local moved = false
  for _, note in ipairs(state.notes) do
    local first, last, from = lines_of(note)
    if from == bufnr and (first ~= note.first or last ~= note.last) then
      note.first, note.last = first, last
      moved = true
    end
  end
  if moved then
    persist()
  end
end

---@class ClaudeCodeReviewNoteItem
---@field id integer
---@field path string
---@field first integer The line the note starts on now
---@field last integer
---@field text string
---@field bufnr integer|nil The loaded buffer of its file

---The notes by file and line, on the lines they sit on now.
---@return ClaudeCodeReviewNoteItem[]
function M.items()
  local items = {}
  for _, note in ipairs(state.notes) do
    local first, last, bufnr = lines_of(note)
    items[#items + 1] = { id = note.id, path = note.path, first = first, last = last, text = note.text, bufnr = bufnr }
  end
  table.sort(items, function(a, b)
    if a.path ~= b.path then
      return a.path < b.path
    end
    return a.first < b.first
  end)
  return items
end

-- At most this many lines of the code a note is about go into the message, so Claude finds the spot.
local EXCERPT_LINES = 3

---@class ClaudeCodeReviewNoteDiff
---@field lines string[] The lines of the file now: its loaded buffer, else the file on disk
---@field hunks ClaudeCodeHunk[] Claude's hunks in the file that wait for review
---@field near ClaudeCodeHunk[] Those drawn on the lines of the note

---Claude's changes around a note: what the review shows on its lines.
---@param item ClaudeCodeReviewNoteItem
---@return ClaudeCodeReviewNoteDiff
function M.diff(item)
  local lines
  if item.bufnr then
    lines = vim.api.nvim_buf_get_lines(item.bufnr, 0, -1, false)
  else
    local ok, read = pcall(vim.fn.readfile, item.path)
    lines = ok and read or {}
  end
  local review, hunks = require("claudecode.review"), {}
  if item.bufnr and review.is_attached(item.bufnr) then
    hunks = review.hunks(item.bufnr)
  else
    local store = require("claudecode.review.controller").store()
    local base = store and store:get(item.path)
    if base then
      local text = require("claudecode.review.text")
      hunks = require("claudecode.review.hunks").compute((text.to_lines(base.text)), lines)
    end
  end
  local near = {}
  for _, hunk in ipairs(hunks) do
    local row = require("claudecode.review.hunks").anchor(hunk, #lines)
    if row >= item.first and row <= item.last then
      near[#near + 1] = hunk
    end
  end
  return { lines = lines, hunks = hunks, near = near }
end

---A line of code in the message: `mark` is "-", "+" or " ".
local function code(mark, line)
  return (mark .. " " .. vim.trim(line)):gsub("%s+$", "")
end

---The code a note is about, as a diff: what Claude removed with "-", above the line it was
---removed at, what it added with "+", the rest as it is. A note on the line under a deleted comment
---used to send only that line, and Claude never learned which comment the note meant.
---@param item ClaudeCodeReviewNoteItem
---@param diff ClaudeCodeReviewNoteDiff
---@return string[]
local function excerpt(item, diff)
  local out = {}
  local function removed(hunk)
    for i, line in ipairs(hunk.base_lines) do
      if i > EXCERPT_LINES then
        out[#out + 1] = "- …"
        return
      end
      out[#out + 1] = code("-", line)
    end
  end
  local stop = math.min(item.last, item.first + EXCERPT_LINES - 1)
  for row = item.first, stop do
    local added, below = false, {}
    for _, hunk in ipairs(diff.near) do
      local at, above = require("claudecode.review.hunks").anchor(hunk, #diff.lines)
      if at == row then
        if above then
          removed(hunk)
        else
          below[#below + 1] = hunk
        end
      end
      added = added or (row >= hunk.cur_start and row < hunk.cur_start + hunk.cur_count)
    end
    if diff.lines[row] then
      out[#out + 1] = code(added and "+" or " ", diff.lines[row])
    end
    for _, hunk in ipairs(below) do
      removed(hunk)
    end
  end
  if item.last > stop then
    out[#out + 1] = "  …"
  end
  return out
end

---The code of a note on lines Claude did not change, as it is in the file, without the indentation
---its lines share.
---@param item ClaudeCodeReviewNoteItem
---@param diff ClaudeCodeReviewNoteDiff
---@return string[]
local function plain_excerpt(item, diff)
  local stop = math.min(item.last, item.first + EXCERPT_LINES - 1)
  local lines = vim.list_slice(diff.lines, item.first, stop)
  local prefix
  for _, line in ipairs(lines) do
    if line:find("%S") then
      local lead = line:match("^%s*")
      local n = 0
      while prefix and n < #prefix and n < #lead and prefix:byte(n + 1) == lead:byte(n + 1) do
        n = n + 1
      end
      prefix = prefix and prefix:sub(1, n) or lead
    end
  end
  local out = {}
  for _, line in ipairs(lines) do
    out[#out + 1] = (line:sub(#(prefix or "") + 1):gsub("%s+$", ""))
  end
  if item.last > stop then
    out[#out + 1] = "…"
  end
  return out
end

---A path as Claude names it: relative to the working directory when the file is inside it.
---@param path string
---@return string
local function display_path(path)
  local cwd = vim.uv.cwd()
  if cwd and vim.startswith(path, cwd .. "/") then
    return path:sub(#cwd + 2)
  end
  return path
end

---The message that carries every note to Claude. The code of each note goes in a fenced block: Claude
---Code shows the message as Markdown, and without the block `+ line` turned into a list item drawn
---with "-", and `# comment` into a heading. A note on Claude's change gets a diff block; a note on
---code Claude did not change gets the code as it is, in a block of its language.
---@return string
function M.message()
  local items, on_edits, notes = M.items(), 0, {}
  for i, item in ipairs(items) do
    local diff = M.diff(item)
    local range = item.first == item.last and tostring(item.first) or (item.first .. "-" .. item.last)
    local parts = { "", ("%d. %s:%s"):format(i, display_path(item.path), range) }
    local lines, fence
    if #diff.near > 0 then
      on_edits = on_edits + 1
      lines, fence = excerpt(item, diff), "```diff"
    else
      local filetype = item.bufnr and vim.bo[item.bufnr].filetype or vim.filetype.match({ filename = item.path })
      lines, fence = plain_excerpt(item, diff), "```" .. (filetype or "")
    end
    if #lines > 0 then
      parts[#parts + 1] = fence
      vim.list_extend(parts, lines)
      parts[#parts + 1] = "```"
    end
    vim.list_extend(parts, vim.split(item.text, "\n", { plain = true }))
    vim.list_extend(notes, parts)
  end
  local legend = "Lines with - are what you removed, + what you added."
  local header
  if on_edits == #items then
    header = { "Notes on your edits from my review in Neovim.", legend, "Please rework these places:" }
  elseif on_edits > 0 then
    header = { "Notes from my review in Neovim.", legend, "Please act on each note:" }
  else
    header = { "Notes from Neovim.", "Please act on each note:" }
  end
  return table.concat(vim.list_extend(header, notes), "\n")
end

---Send every note to Claude and forget them. While Claude asks you to approve its plan, they go into
---its dialog as what to change; else to its prompt. Without a Claude to take the message the notes
---stay, and the message goes to the clipboard.
---@return boolean sent False when the message went to the clipboard
function M.send_all()
  if #state.notes == 0 then
    vim.notify("claudecode: no notes to send", vim.log.levels.INFO)
    return false
  end
  local message = M.message()
  local sent = {}
  for _, note in ipairs(state.notes) do
    sent[note.id] = true
  end
  local count = #state.notes
  local function forget_sent()
    for _, note in ipairs(state.notes) do
      if sent[note.id] then
        undraw(note)
      end
    end
    -- A note you saved while the dialog took the message stays for later.
    state.notes = vim.tbl_filter(function(note)
      return not sent[note.id]
    end, state.notes)
    persist()
    vim.notify(("claudecode: sent %d %s to Claude"):format(count, count == 1 and "note" or "notes"))
  end
  local function keep(warning)
    pcall(vim.fn.setreg, "+", message)
    vim.fn.setreg('"', message)
    vim.notify(warning .. ". The notes stay, and the message is in the clipboard", vim.log.levels.WARN)
  end
  local terminal = require("claudecode.terminal")
  -- Asked first, so that only this one warning shows when Claude is not running here. A pane provider (rex, ghostty)
  -- knows whether its pane runs only when it sends.
  local term_buf = terminal.get_active_terminal_bufnr()
  local in_pane = terminal.claude_in_pane()
  local running = term_buf ~= nil and vim.api.nvim_buf_is_valid(term_buf) or in_pane
  local function to_prompt()
    if running and terminal.send_to_terminal(message) then
      forget_sent()
      return true
    end
    keep(
      in_pane and "claudecode: the notes did not reach Claude's pane" or "claudecode: Claude is not running in Neovim"
    )
    return false
  end
  local plan = require("claudecode.review.plan")
  if not plan.asking() then
    return to_prompt()
  end
  -- Text typed into a pane would land in the dialog wherever its cursor is, and Neovim cannot see it.
  if in_pane then
    keep("claudecode: Claude asks about its plan in its pane: paste the notes into 'Tell Claude what to change'")
    return false
  end
  plan.answer(message, function(ok, asking)
    if ok then
      forget_sent()
    elseif asking then
      -- Typed into the dialog, the message would pick an option.
      keep("claudecode: Claude's plan dialog did not take the notes: paste them into 'Tell Claude what to change'")
    else
      -- The dialog is gone: you answered it in Claude yourself.
      to_prompt()
    end
  end)
  return true
end

return M
