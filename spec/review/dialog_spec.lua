--- Tests for answering Claude Code's permission dialog with "No, and tell Claude what to do differently".
--- The screens are the bottom rows of a real Claude Code 2.1.304 terminal.
local dialog = require("claudecode.review.dialog")

local YES_AND_SWITCH =
  "   2. Yes, and switch to accept edits (auto-approve file edits and common file commands) for this session (shift+tab)"

local function screen(options, footer)
  local rows = {
    "⏺ Update(/tmp/proj/a.py)",
    " Opened changes in Neovim ⧉",
    " a.py",
    " Do you want to make this edit to a.py?",
  }
  vim.list_extend(rows, options)
  rows[#rows + 1] = footer or " Esc to cancel · Tab to amend"
  return rows
end

describe("Claude's permission dialog", function()
  it("goes down from Yes towards No", function()
    assert.equal("down", dialog.next_step(screen({ " ❯ 1. Yes", YES_AND_SWITCH, "   3. No" })))
  end)

  it("turns No into 'No, and tell Claude' with Tab", function()
    assert.equal("tab", dialog.next_step(screen({ "   1. Yes", YES_AND_SWITCH, " ❯ 3. No" })))
  end)

  it("types the reason once 'No, and tell Claude what to do differently' is chosen", function()
    local rows =
      screen({ "   1. Yes", YES_AND_SWITCH, " ❯ 3. No, and tell Claude what to do differently" }, " Esc to cancel")

    assert.equal("type", dialog.next_step(rows))
  end)

  it("backs off from 'Yes, and tell Claude what to do next': that applies the edit", function()
    local rows =
      screen({ " ❯ 1. Yes, and tell Claude what to do next", YES_AND_SWITCH, "   3. No" }, " Esc to cancel")

    assert.is_nil(dialog.next_step(rows))
  end)

  it("backs off when no dialog is on screen", function()
    assert.is_nil(dialog.next_step({
      "⏺ pong",
      "────────────────",
      "❯ [⧉ In a.py]",
      "────────────────",
      "  ⏸ manual mode on",
    }))
  end)

  it("backs off from a dialog without a No", function()
    assert.is_nil(dialog.next_step(screen({ " ❯ 1. Yes", "   2. Yes, always" })))
  end)

  it("sees the reason in the dialog even when a narrow terminal wraps it", function()
    local rows = screen({
      "   1. Yes",
      " ❯ 3. No, and tell Claude what to do differently",
      "   make it 7, shipping is",
      "   cheaper now",
    }, " Esc to cancel")

    assert.is_true(dialog.shows(rows, "make it 7, shipping is cheaper now"))
    assert.is_false(dialog.shows(rows, "make it 8, shipping is cheaper now"))
  end)

  describe("for a plan", function()
    -- The bottom rows of Claude Code 2.1.352 in a terminal 34 columns wide.
    local function plan_screen(options)
      local rows = {
        " Files",
        " - /tmp/shop/cart.lua",
        "──────────────────",
        " Would you like to proceed?",
      }
      vim.list_extend(rows, options)
      vim.list_extend(rows, { " ↑ 15 more lines", " ctrl+g to edit in Nvim ·", " …0c7742.md · esc to cancel" })
      return rows
    end
    local feedback = { "   3. Tell Claude what to change", "      shift+tab to approve with", "      this feedback" }

    it("goes down from the Yes answers towards 'Tell Claude what to change'", function()
      local rows =
        plan_screen({ " ❯ 1. Yes, and use auto mode", "   2. Yes, manually approve edits", unpack(feedback) })

      assert.equal("down", dialog.plan_step(rows))
    end)

    it("types the notes once 'Tell Claude what to change' is chosen", function()
      local rows = plan_screen({
        "   1. Yes, and use auto mode",
        "   2. Yes, manually approve edits",
        " ❯ 3. Tell Claude what to change",
        feedback[2],
        feedback[3],
      })

      assert.equal("type", dialog.plan_step(rows))
    end)

    it("backs off from a screen without the plan dialog", function()
      assert.is_nil(dialog.plan_step({ "❯ ", "──────────", "  ⏸ plan mode on" }))
      assert.is_nil(dialog.next_step(plan_screen({ " ❯ 1. Yes, and use auto mode", unpack(feedback) })))
    end)

    it("sees the end of long notes, since the dialog scrolls to it", function()
      local rows = plan_screen({
        "   2. Yes, manually approve edits",
        " ❯ 3. line number 24 of a long",
        "      note",
        "      line number 25 of a long",
        "      note",
      })
      local notes = {}
      for i = 1, 25 do
        notes[#notes + 1] = "line number " .. i .. " of a long note"
      end

      assert.is_true(dialog.shows(rows, table.concat(notes, "\n"), { tail = true }))
      assert.is_false(dialog.shows(rows, table.concat(notes, "\n")))
    end)

    it("says when it gave up while the dialog is still on screen, so the notes stay out of it", function()
      local buf = vim.api.nvim_create_buf(false, true)
      -- An answer below 'Tell Claude what to change' is chosen: the walk does not go up.
      vim.api.nvim_buf_set_lines(buf, 0, -1, false, plan_screen({ "   1. Yes", feedback[1], " ❯ 4. Something new" }))
      local got

      dialog.answer_plan(buf, "use math.floor", function(ok, asking)
        got = { ok, asking }
      end)

      vim.api.nvim_buf_delete(buf, { force = true })
      assert.same({ false, true }, got)
    end)

    it("says the dialog is gone when it is not on screen", function()
      local buf = vim.api.nvim_create_buf(false, true)
      vim.api.nvim_buf_set_lines(buf, 0, -1, false, { "❯ ", "──────────", "  ⏸ plan mode on" })
      local got

      dialog.answer_plan(buf, "use math.floor", function(ok, asking)
        got = { ok, asking }
      end)

      vim.api.nvim_buf_delete(buf, { force = true })
      assert.same({ false, false }, got)
    end)
  end)
end)
