--- Tests for Claude's plan in Neovim: it opens when Claude asks to approve it, takes notes, and goes
--- once you approve it in Claude's dialog.
local bridge = require("claudecode.review.bridge")
local controller = require("claudecode.review.controller")
local dialog = require("claudecode.review.dialog")
local notes = require("claudecode.review.notes")
local terminal = require("claudecode.terminal")
local write_file = require("helpers").write_file

local function press(keys)
  vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes(keys, true, false, true), "xt", false)
end

---Hand the bridge a hook's message and let its scheduled work run.
local function hook(payload)
  bridge.on_hook(payload)
  vim.wait(20)
end

describe("Claude's plan", function()
  local work, dir, plan, code, code_buf
  local saved = {}
  local answered, sent, dialog_ok, dialog_asking, in_pane, claude_buf

  before_each(function()
    work = vim.uv.fs_realpath(vim.fn.tempname()) or vim.fn.tempname()
    vim.fn.mkdir(work, "p")
    work = vim.uv.fs_realpath(work)
    dir = vim.fn.tempname()
    controller.setup({ dir = dir })
    notes.setup({ note_keymap = "cr", note_range_keymap = "<leader>an", send_keymap = "cR" })
    bridge.enabled = true
    plan = work .. "/plan.md"
    write_file(plan, "# Plan\n\n1. Add discount()\n2. Test it\n")
    code = work .. "/cart.lua"
    write_file(code, "return {}\n")
    vim.cmd.edit(vim.fn.fnameescape(code))
    code_buf = vim.api.nvim_get_current_buf()

    answered, sent, dialog_ok, dialog_asking, in_pane = {}, {}, true, false, false
    claude_buf = vim.api.nvim_create_buf(false, true)
    saved.answer_plan, saved.send, saved.bufnr, saved.in_pane =
      dialog.answer_plan, terminal.send_to_terminal, terminal.get_active_terminal_bufnr, terminal.claude_in_pane
    dialog.answer_plan = function(bufnr, text, done)
      answered[#answered + 1] = { bufnr = bufnr, text = text }
      done(dialog_ok, dialog_asking)
    end
    terminal.send_to_terminal = function(text)
      sent[#sent + 1] = text
      return true
    end
    terminal.get_active_terminal_bufnr = function()
      return not in_pane and claude_buf or nil
    end
    terminal.claude_in_pane = function()
      return in_pane
    end
  end)

  after_each(function()
    hook({ event = "PostToolUse", tool_name = "ExitPlanMode", session_id = "s1" })
    dialog.answer_plan, terminal.send_to_terminal = saved.answer_plan, saved.send
    terminal.get_active_terminal_bufnr, terminal.claude_in_pane = saved.bufnr, saved.in_pane
    bridge.enabled = false
    controller.teardown()
    vim.cmd("silent! %bwipeout!")
    vim.fn.delete(work, "rf")
    vim.fn.delete(dir, "rf")
  end)

  it("opens in the editor window when Claude asks you to approve it, and says how to answer", function()
    hook({ event = "Plan", session_id = "s1", path = plan })

    assert.equal(plan, vim.api.nvim_buf_get_name(0))
    assert.equal("# Plan", vim.api.nvim_get_current_line())
    assert.matches("Claude's plan", vim.wo.winbar)
    assert.matches("approve in Claude", vim.wo.winbar)
  end)

  it("says over the plan what setup gave it: the hint with your keys", function()
    require("claudecode.review.plan").setup({ hint = "Claude's plan · gn note · approve in Claude" })

    hook({ event = "Plan", session_id = "s1", path = plan })

    require("claudecode.review.plan").setup({})
    assert.matches("gn note", vim.wo.winbar)
  end)

  it("stops waiting for the dialog once the turn ends without an approval: Esc, an answer in Claude", function()
    in_pane = true
    hook({ event = "Plan", session_id = "s1", path = plan })

    hook({ event = "Stop", session_id = "s1" })
    vim.api.nvim_win_set_cursor(0, { 3, 0 })
    press("crlater<S-CR>")

    assert.equal(plan, vim.api.nvim_buf_get_name(0))
    assert.equal("", vim.wo.winbar)
    assert.equal(1, #sent)
  end)

  it("still gives the window back to your file after a prompt between two asks", function()
    local win = vim.api.nvim_get_current_win()
    hook({ event = "Plan", session_id = "s1", path = plan })
    hook({ event = "UserPromptSubmit", session_id = "s1" })
    hook({ event = "Plan", session_id = "s1", path = plan })

    assert.matches("approve in Claude", vim.wo[win].winbar)
    hook({ event = "PostToolUse", tool_name = "ExitPlanMode", session_id = "s1" })

    assert.equal(code_buf, vim.api.nvim_win_get_buf(win))
  end)

  it("stops waiting for the dialog once you send Claude a new prompt", function()
    hook({ event = "Plan", session_id = "s1", path = plan })

    hook({ event = "UserPromptSubmit", session_id = "s1" })
    vim.api.nvim_win_set_cursor(0, { 3, 0 })
    press("crlater<S-CR>")

    assert.same({}, answered)
    assert.equal(1, #sent)
  end)

  it("shows the text the hook sent while Claude has not written the file yet, and takes notes on it", function()
    local later = work .. "/later.md"

    hook({ event = "Plan", session_id = "s1", path = later, plan = "# Plan\n\n1. Add discount()\n" })

    assert.equal(later, vim.api.nvim_buf_get_name(0))
    assert.same({ "# Plan", "", "1. Add discount()" }, vim.api.nvim_buf_get_lines(0, 0, -1, false))
    assert.is_false(vim.bo.modified)
    assert.equal("markdown", vim.bo.filetype)
    assert.equal("Claude: note for Claude", vim.fn.maparg("cr", "n", false, true).desc)
  end)

  it("shows the plan Claude asks about, though its file on disk still holds the one before", function()
    hook({ event = "Plan", session_id = "s1", path = plan, plan = "# Plan v2\n\n1. Add discount() with math.floor" })

    assert.same({ "# Plan v2", "", "1. Add discount() with math.floor" }, vim.api.nvim_buf_get_lines(0, 0, -1, false))
    assert.is_false(vim.bo.modified)
  end)

  it("gives the window back to your file once you approve it", function()
    local win = vim.api.nvim_get_current_win()
    hook({ event = "Plan", session_id = "s1", path = plan })

    hook({ event = "PostToolUse", tool_name = "ExitPlanMode", session_id = "s1" })

    assert.equal(code_buf, vim.api.nvim_win_get_buf(win))
    assert.equal("", vim.wo[win].winbar)
  end)

  it("shows the plan again as Claude rewrote it", function()
    hook({ event = "Plan", session_id = "s1", path = plan })
    write_file(plan, "# Plan v2\n\n1. Add discount() with math.floor\n")

    hook({ event = "Plan", session_id = "s1", path = plan })

    assert.equal(plan, vim.api.nvim_buf_get_name(0))
    assert.equal("# Plan v2", vim.api.nvim_buf_get_lines(0, 0, 1, false)[1])
  end)

  it("steps out of zen for the plan, and goes back once you approve it", function()
    local zen = { active = true, left = 0, entered = 0 }
    function zen.is_active()
      return zen.active
    end
    function zen.leave()
      zen.active, zen.left = false, zen.left + 1
    end
    function zen.enter()
      zen.active, zen.entered = true, zen.entered + 1
    end
    local real = package.loaded["claudecode.zen"]
    package.loaded["claudecode.zen"] = zen

    hook({ event = "Plan", session_id = "s1", path = plan })
    hook({ event = "PostToolUse", tool_name = "ExitPlanMode", session_id = "s1" })

    package.loaded["claudecode.zen"] = real
    assert.same({ 1, 1 }, { zen.left, zen.entered })
  end)

  describe("notes", function()
    it("go into Claude's dialog as what to change", function()
      hook({ event = "Plan", session_id = "s1", path = plan })
      vim.api.nvim_win_set_cursor(0, { 3, 0 })

      press("cruse math.floor for cents<S-CR>")

      assert.equal(1, #answered)
      assert.equal(claude_buf, answered[1].bufnr)
      assert.is_truthy(answered[1].text:find("use math.floor for cents", 1, true))
      assert.is_truthy(answered[1].text:find("1. Add discount()", 1, true))
      assert.same({}, sent)
      assert.same({}, notes.list())
    end)

    it("go to Claude's prompt when its dialog is no longer on screen", function()
      dialog_ok = false
      hook({ event = "Plan", session_id = "s1", path = plan })
      vim.api.nvim_win_set_cursor(0, { 3, 0 })

      press("cruse math.floor for cents<S-CR>")

      assert.equal(1, #sent)
      assert.is_truthy(sent[1]:find("use math.floor for cents", 1, true))
      assert.same({}, notes.list())
    end)

    it("stay, and go to the clipboard, when the dialog did not take them but is still on screen", function()
      dialog_ok, dialog_asking = false, true
      hook({ event = "Plan", session_id = "s1", path = plan })
      vim.api.nvim_win_set_cursor(0, { 3, 0 })

      press("cruse math.floor for cents<S-CR>")

      assert.same({}, sent)
      assert.equal(1, #notes.list())
      assert.matches("use math.floor for cents", vim.fn.getreg('"'))
      -- The dialog still asks: the next send tries it again, not the prompt.
      dialog_ok = true
      press("cR")
      assert.equal(2, #answered)
      assert.same({}, sent)
    end)

    it("go to the clipboard for Claude in a pane, whose dialog Neovim cannot see", function()
      in_pane = true
      hook({ event = "Plan", session_id = "s1", path = plan })
      vim.api.nvim_win_set_cursor(0, { 3, 0 })

      press("cruse math.floor for cents<S-CR>")

      assert.same({}, answered)
      assert.same({}, sent)
      assert.equal(1, #notes.list())
      assert.matches("use math.floor for cents", vim.fn.getreg('"'))
    end)

    it("go to Claude's prompt as before once the plan is approved", function()
      hook({ event = "Plan", session_id = "s1", path = plan })
      hook({ event = "PostToolUse", tool_name = "ExitPlanMode", session_id = "s1" })
      vim.api.nvim_win_set_cursor(0, { 1, 0 })

      press("crlater<S-CR>")

      assert.same({}, answered)
      assert.equal(1, #sent)
    end)
  end)
end)
