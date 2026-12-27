---@brief [[
--- Receiving end of the hook notifications (see claudecode.hooks.notify). The hook process
--- calls `on_hook` through nvim_exec_lua; the work waits for a safe point in the main loop.
---@brief ]]
---@module 'claudecode.review.bridge'

local M = {}

M.enabled = false

---Claude's own notification ("Claude is waiting for your input"), which the hooks' settings turn off
---in the terminal. Not while you look at Claude: there it is noise.
---@param payload { message: string|nil }
local function show(payload)
  if type(payload.message) ~= "string" or payload.message == "" then
    return
  end
  local claude = require("claudecode.terminal").get_active_terminal_bufnr()
  if claude and vim.api.nvim_get_current_buf() == claude then
    return
  end
  vim.notify(payload.message, vim.log.levels.INFO, { title = "Claude" })
end

-- What Claude does now, for the statusline, as the hooks of the session started from Neovim tell it.
---@class ClaudeCodeActivityTask
---@field id string
---@field title string
---@field status string "pending", "in_progress" or "completed"
---@type { state: "working"|"waiting"|"done"|nil, session: string|nil, tasks: ClaudeCodeActivityTask[] }
local activity = { state = nil, session = nil, tasks = {} }

-- A task's title gets at most this many cells of the statusline.
local TITLE_WIDTH = 40

local function set_state(value)
  if activity.state ~= value then
    activity.state = value
    vim.cmd("redrawstatus!")
  end
end

---What Claude does now: "Claude: working", "Claude: 2/5 Writing tests", "Claude: waiting for you",
---"Claude: done", or "" when nothing is going on.
---@return string
function M.activity()
  if activity.state == "waiting" then
    return "Claude: waiting for you"
  elseif activity.state == "done" then
    return "Claude: done"
  elseif activity.state ~= "working" then
    return ""
  end
  local completed, current = 0, nil
  for _, task in ipairs(activity.tasks) do
    if task.status == "completed" then
      completed = completed + 1
    elseif task.status == "in_progress" then
      current = current or task
    end
  end
  if not current then
    return "Claude: working"
  end
  local title = current.title
  if vim.fn.strdisplaywidth(title) > TITLE_WIDTH then
    title = vim.fn.strcharpart(title, 0, TITLE_WIDTH - 1) .. "…"
  end
  return ("Claude: %d/%d %s"):format(completed + 1, #activity.tasks, title)
end

---@param value any
---@return string|nil
local function text_or_nil(value)
  return type(value) == "string" and value ~= "" and value or nil
end

---Follow Claude's task list: TaskCreate and TaskUpdate change it one task at a time, TodoWrite sends
---all of it. Other messages leave it as it is.
---@param payload table
local function track_tasks(payload)
  local input = type(payload.tool_input) == "table" and payload.tool_input or {}
  local response = type(payload.tool_response) == "table" and payload.tool_response or {}
  if payload.tool_name == "TodoWrite" and type(input.todos) == "table" then
    activity.tasks = {}
    for i, todo in ipairs(input.todos) do
      if type(todo) == "table" then
        local title = text_or_nil(todo.activeForm) or text_or_nil(todo.content) or ""
        activity.tasks[#activity.tasks + 1] = { id = tostring(i), title = title, status = tostring(todo.status) }
      end
    end
  elseif payload.tool_name == "TaskCreate" and type(response.task) == "table" and response.task.id ~= nil then
    local title = text_or_nil(input.activeForm) or text_or_nil(input.subject) or ""
    activity.tasks[#activity.tasks + 1] = { id = tostring(response.task.id), title = title, status = "pending" }
  elseif payload.tool_name == "TaskUpdate" and input.taskId ~= nil then
    for i, task in ipairs(activity.tasks) do
      if task.id == tostring(input.taskId) then
        if input.status == "deleted" then
          table.remove(activity.tasks, i)
        else
          task.status = text_or_nil(input.status) or task.status
          task.title = text_or_nil(input.activeForm) or text_or_nil(input.subject) or task.title
        end
        break
      end
    end
  end
end

---What a hook tells about Claude's turn, for the statusline.
---@param payload table
local function follow_activity(payload)
  local said = M.activity()
  local session = text_or_nil(payload.session_id)
  if session and session ~= activity.session then
    activity.session, activity.tasks = session, {}
  end
  if payload.event == "UserPromptSubmit" or payload.event == "PostToolUse" then
    track_tasks(payload)
    activity.state = "working"
  elseif payload.event == "Stop" then
    local terminal = require("claudecode.terminal")
    local claude = terminal.get_active_terminal_bufnr()
    -- You look at Claude: it says so itself.
    activity.state = vim.api.nvim_get_current_buf() ~= claude and "done" or nil
    -- Claude in front of you: its terminal in a window of this tab, or its pane beside Neovim.
    local shown = terminal.claude_in_pane()
      or claude ~= nil
        and vim.iter(vim.api.nvim_tabpage_list_wins(0)):any(function(win)
          return vim.api.nvim_win_get_buf(win) == claude
        end)
    if not shown then
      local controller = require("claudecode.review.controller")
      local review = controller.status(#controller.pending(), require("claudecode.review.notes").count())
      vim.notify(review == "" and "Claude is done" or ("Claude is done · " .. review), vim.log.levels.INFO, {
        title = "Claude",
      })
    end
  elseif payload.event == "Notification" then
    local kind = payload.notification_type
    if kind == "permission_prompt" or kind == "elicitation_dialog" then
      activity.state = "waiting"
    elseif kind == "idle_prompt" and activity.state ~= "done" then
      -- No Stop after you interrupt Claude or turn down its edit: it waits for you all the same.
      activity.state = nil
    end
  end
  -- Claude calls many tools in a turn: redraw only when the statusline would say something else.
  if M.activity() ~= said then
    vim.cmd("redrawstatus!")
  end
end

local group = vim.api.nvim_create_augroup("ClaudeCodeActivity", { clear = true })
-- "Done" is said once you look at Claude.
vim.api.nvim_create_autocmd("BufEnter", {
  group = group,
  callback = function(ev)
    if activity.state == "done" and ev.buf == require("claudecode.terminal").get_active_terminal_bufnr() then
      set_state(nil)
    end
  end,
})
-- A closed Claude does nothing.
vim.api.nvim_create_autocmd("TermClose", {
  group = group,
  callback = function(ev)
    local claude = require("claudecode.terminal").get_active_terminal_bufnr()
    if ev.buf == claude or claude == nil then
      activity.tasks = {}
      set_state(nil)
    end
  end,
})

-- Tool calls that change no file: the review has nothing to look at after them.
local TURN_TOOLS = { ExitPlanMode = true, TaskCreate = true, TaskUpdate = true, TodoWrite = true }

---@param payload table
function M.on_hook(payload)
  if not M.enabled or type(payload) ~= "table" then
    return
  end
  vim.schedule(function()
    follow_activity(payload)
    require("claudecode.review.plan").on_hook(payload)
    if payload.event == "Notification" then
      show(payload)
    elseif payload.event == "PostToolUse" and not TURN_TOOLS[payload.tool_name] then
      local ok, err = pcall(require("claudecode.review.controller").on_hook, payload)
      if not ok then
        require("claudecode.logger").error("review", "Hook notification failed:", err)
      end
    end
  end)
end

return M
