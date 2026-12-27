--- Tests for what Neovim does with a hook's message: Claude's notifications here.
local bridge = require("claudecode.review.bridge")
local terminal = require("claudecode.terminal")

describe("hook bridge", function()
  local notify, active, shown, claude_buf

  before_each(function()
    notify, active, shown = vim.notify, terminal.get_active_terminal_bufnr, {}
    vim.notify = function(msg, level, opts)
      shown[#shown + 1] = { msg = msg, level = level, title = opts and opts.title }
    end
    claude_buf = vim.api.nvim_create_buf(false, true)
    terminal.get_active_terminal_bufnr = function()
      return claude_buf
    end
    bridge.enabled = true
  end)

  after_each(function()
    vim.notify, terminal.get_active_terminal_bufnr = notify, active
    bridge.enabled = false
    vim.cmd("silent! %bwipeout!")
  end)

  local function notification()
    bridge.on_hook({
      event = "Notification",
      message = "Claude is waiting for your input",
      title = "Claude Code",
      notification_type = "idle_prompt",
    })
    vim.wait(100, function()
      return #shown > 0
    end)
  end

  it("shows Claude's notification with vim.notify while you work in another window", function()
    notification()

    assert.same({ { msg = "Claude is waiting for your input", level = vim.log.levels.INFO, title = "Claude" } }, shown)
  end)

  it("keeps quiet while the cursor is in Claude's terminal", function()
    vim.api.nvim_set_current_buf(claude_buf)

    notification()

    assert.same({}, shown)
  end)

  it("looks at the files under review again after a tool that edits, not after one that changes no file", function()
    local controller = require("claudecode.review.controller")
    controller.setup({ dir = vim.fn.tempname() })
    local looked = 0
    local id = vim.api.nvim_create_autocmd("User", {
      pattern = "ClaudeCodeReviewPending",
      callback = function()
        looked = looked + 1
      end,
    })
    local function hook(payload)
      bridge.on_hook(payload)
      vim.wait(20)
    end

    hook({
      event = "PostToolUse",
      tool_name = "TaskCreate",
      tool_input = { subject = "alpha" },
      tool_response = { task = { id = "1" } },
    })
    hook({ event = "PostToolUse", tool_name = "TodoWrite", tool_input = { todos = {} } })
    hook({ event = "PostToolUse", tool_name = "ExitPlanMode" })
    local after_turn_tools = looked
    hook({ event = "PostToolUse", tool_name = "Edit", files = {} })
    vim.api.nvim_del_autocmd(id)
    controller.teardown()

    assert.equal(0, after_turn_tools)
    assert.is_true(looked > 0)
  end)

  describe("Claude's state in the statusline", function()
    local status = require("claudecode.review.controller").status
    -- A session of its own for each test: Claude's task list lives as long as its session.
    local sid, sessions = nil, 0

    before_each(function()
      sessions = sessions + 1
      sid = "s" .. sessions
    end)

    ---Hand the bridge a hook's message and let its scheduled work run.
    local function hook(payload)
      bridge.on_hook(payload)
      vim.wait(20)
    end

    after_each(function()
      hook({ event = "Stop", session_id = sid })
      vim.api.nvim_set_current_buf(claude_buf)
      vim.api.nvim_exec_autocmds("BufEnter", { buffer = claude_buf })
    end)

    it("says Claude works once you send a prompt, and is done at the end of its turn", function()
      hook({ event = "UserPromptSubmit", session_id = sid })
      assert.equal("Claude: working", status())

      hook({ event = "Stop", session_id = sid })
      assert.equal("Claude: done", status())
    end)

    it("counts Claude's tasks and names the one in progress", function()
      hook({ event = "UserPromptSubmit", session_id = sid })
      for id, name in ipairs({ "alpha", "beta", "gamma" }) do
        hook({
          event = "PostToolUse",
          session_id = sid,
          tool_name = "TaskCreate",
          tool_input = { subject = name, description = "Task " .. name, activeForm = "Doing " .. name },
          tool_response = { task = { id = tostring(id), subject = name } },
        })
      end
      local function update(id, to)
        hook({
          event = "PostToolUse",
          session_id = sid,
          tool_name = "TaskUpdate",
          tool_input = { taskId = id, status = to },
          tool_response = { success = true, taskId = id },
        })
      end

      update("1", "in_progress")
      assert.equal("Claude: 1/3 Doing alpha", status())

      update("1", "completed")
      update("2", "in_progress")
      assert.equal("Claude: 2/3 Doing beta", status())

      update("2", "completed")
      update("3", "deleted")
      assert.equal("Claude: working", status())
    end)

    it("reads the whole list from TodoWrite", function()
      hook({
        event = "PostToolUse",
        session_id = sid,
        tool_name = "TodoWrite",
        tool_input = {
          todos = {
            { content = "Write tests", activeForm = "Writing tests", status = "completed" },
            { content = "Fix the bug", activeForm = "Fixing the bug", status = "in_progress" },
            { content = "Update docs", activeForm = "Updating docs", status = "pending" },
          },
        },
      })

      assert.equal("Claude: 2/3 Fixing the bug", status())
    end)

    it("waits for you at a permission prompt, and works again once you answer", function()
      hook({ event = "UserPromptSubmit", session_id = sid })
      hook({ event = "Notification", notification_type = "permission_prompt", message = "Claude needs your permission" })
      assert.equal("Claude: waiting for you", status())

      hook({ event = "PostToolUse", session_id = sid, tool_name = "Bash" })
      assert.equal("Claude: working", status())
    end)

    it("says so with vim.notify when Claude is done out of sight", function()
      hook({ event = "UserPromptSubmit", session_id = sid })

      hook({ event = "Stop", session_id = sid })

      assert.same({ { msg = "Claude is done", level = vim.log.levels.INFO, title = "Claude" } }, shown)
    end)

    it("keeps quiet when Claude is done in a window you see", function()
      vim.cmd("vsplit")
      vim.api.nvim_win_set_buf(0, claude_buf)
      vim.cmd("wincmd p")
      hook({ event = "UserPromptSubmit", session_id = sid })

      hook({ event = "Stop", session_id = sid })

      assert.same({}, shown)
      vim.cmd("only")
    end)

    it("says nothing of 'done' when the cursor is in Claude's terminal as it ends its turn", function()
      hook({ event = "UserPromptSubmit", session_id = sid })
      vim.api.nvim_set_current_buf(claude_buf)

      hook({ event = "Stop", session_id = sid })

      assert.equal("", status())
    end)

    it("forgets 'done' once you go to Claude's terminal", function()
      hook({ event = "Stop", session_id = sid })

      vim.api.nvim_set_current_buf(claude_buf)

      assert.equal("", status())
    end)
  end)
end)
