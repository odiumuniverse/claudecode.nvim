---@brief [[
--- Claude's plan in Neovim. When Claude asks to approve its plan (ExitPlanMode), the plan file opens
--- in the editor window, where notes go on its lines as on code. Claude's own dialog takes the answer:
--- you approve there, and the notes go into its "Tell Claude what to change", so Claude keeps planning
--- in the same turn. Once you approve, the window goes back to your file, and zen comes back.
---@brief ]]
---@module 'claudecode.review.plan'

local M = {}

---@class ClaudeCodePlanSession
---@field buf integer The plan file Claude wrote
---@field win integer The window that shows the plan
---@field prev_buf integer What the window showed before
---@field view table
---@field winbar string
---@field from_zen boolean Zen stepped aside for the plan
---@field asking boolean Claude's dialog waits for the answer

---@type ClaudeCodePlanSession|nil
local session

local DEFAULT_HINT = "Claude's plan · approve in Claude"
local hint = DEFAULT_HINT

---@param opts { hint?: string } The line over the plan; features builds it from your keys
function M.setup(opts)
  hint = opts.hint or DEFAULT_HINT
end

---Load the plan Claude asks you to approve into the buffer of its file. The text the hook sent is that
---plan; the file may not be on disk yet when the hook runs, or still hold the plan before your notes.
---It goes in unmodified, so that Claude's file replaces it on the next read. Your unsaved edits of
---the plan stay.
---@param path string
---@param text string|nil
---@return integer bufnr
local function load(path, text)
  local buf = vim.fn.bufadd(path)
  if not vim.api.nvim_buf_is_loaded(buf) then
    vim.fn.bufload(buf)
  elseif not text and not vim.bo[buf].modified then
    vim.api.nvim_buf_call(buf, function()
      vim.cmd("silent edit")
    end)
  end
  if text and not vim.bo[buf].modified then
    local lines = vim.split((text:gsub("\n$", "")), "\n", { plain = true })
    if not vim.deep_equal(lines, vim.api.nvim_buf_get_lines(buf, 0, -1, false)) then
      vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
      vim.bo[buf].modified = false
    end
  end
  if vim.bo[buf].filetype == "" then
    vim.bo[buf].filetype = vim.filetype.match({ filename = path, buf = buf }) or "markdown"
  end
  -- A file not on disk had no BufReadPost: the note keys come from here.
  require("claudecode.review.notes").attach(buf)
  vim.bo[buf].buflisted = true
  return buf
end

---Claude asks you to approve the plan in `path`: show it.
---@param path string|nil
---@param text string|nil The plan as the hook sent it
local function show(path, text)
  if type(path) ~= "string" or (vim.fn.filereadable(path) == 0 and type(text) ~= "string") then
    return
  end
  local zen = package.loaded["claudecode.zen"]
  local from_zen = zen ~= nil and zen.is_active()
  if from_zen then
    zen.leave()
  end
  local buf = load(path, text)
  if session and session.buf == buf and vim.api.nvim_win_is_valid(session.win) then
    -- Claude rewrote the plan after your notes and asks again: the window still goes back to the file
    -- it showed before the first ask.
    session.asking = true
    session.from_zen = session.from_zen or from_zen
    if vim.api.nvim_win_get_buf(session.win) ~= buf then
      vim.api.nvim_win_set_buf(session.win, buf)
    end
  else
    local win = require("claudecode.review.provider").editor_window()
    session = {
      buf = buf,
      win = win,
      prev_buf = vim.api.nvim_win_get_buf(win),
      view = vim.api.nvim_win_call(win, vim.fn.winsaveview),
      winbar = vim.wo[win].winbar,
      from_zen = from_zen,
      asking = true,
    }
    vim.api.nvim_win_set_buf(win, buf)
  end
  vim.wo[session.win].winbar = "%#ClaudeCodeReviewHint# " .. hint:gsub("%%", "%%%%") .. " %*"
  local ok, main = pcall(require, "claudecode")
  local diff_opts = ok and main.state and main.state.config and main.state.config.diff_opts or {}
  if not diff_opts.keep_terminal_focus then
    vim.api.nvim_set_current_win(session.win)
  end
end

---You approved the plan in Claude's dialog: the window goes back to your file, and zen comes back.
local function approved()
  local done = session
  session = nil
  if not done then
    return
  end
  if vim.api.nvim_win_is_valid(done.win) and vim.api.nvim_win_get_buf(done.win) == done.buf then
    if vim.api.nvim_buf_is_valid(done.prev_buf) then
      vim.api.nvim_win_set_buf(done.win, done.prev_buf)
      vim.api.nvim_win_call(done.win, function()
        vim.fn.winrestview(done.view)
      end)
    end
    vim.wo[done.win].winbar = done.winbar
  end
  local zen = package.loaded["claudecode.zen"]
  if done.from_zen and zen then
    vim.schedule(function()
      zen.enter()
    end)
  end
end

---The turn ended or went on without an approval: you pressed Esc, or answered in Claude. The plan
---stays on screen as a file, without the line that says how to answer. The rest of the session stays:
---when Claude asks about the plan again, the approval still gives the window back to your file.
local function dismissed()
  if not session then
    return
  end
  session.asking = false
  if vim.api.nvim_win_is_valid(session.win) and vim.api.nvim_win_get_buf(session.win) == session.buf then
    vim.wo[session.win].winbar = session.winbar
  end
end

---What a hook tells about the plan: Claude asks to approve it, you approved it (its call to
---ExitPlanMode went through), or the turn ended or went on without an approval.
---@param payload table
function M.on_hook(payload)
  if payload.event == "Plan" then
    show(payload.path, payload.plan)
  elseif payload.event == "PostToolUse" and payload.tool_name == "ExitPlanMode" then
    approved()
  elseif payload.event == "UserPromptSubmit" or payload.event == "Stop" then
    dismissed()
  end
end

---Does Claude's dialog wait for the answer to a plan?
---@return boolean
function M.asking()
  return session ~= nil and session.asking
end

---Answer the plan dialog with `message`, while `asking()`: Claude keeps planning with it.
---@param message string
---@param done fun(ok: boolean, asking: boolean|nil) Not ok: no dialog took the message; `asking` when one
---is still on Claude's screen
function M.answer(message, done)
  local claude = require("claudecode.terminal").get_active_terminal_bufnr()
  if not claude then
    return done(false)
  end
  session.asking = false
  require("claudecode.review.dialog").answer_plan(claude, message, function(ok, asking)
    if asking and session then
      session.asking = true
    end
    done(ok, asking)
  end)
end

return M
