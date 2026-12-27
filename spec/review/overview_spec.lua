--- Tests for claude://review: every change waiting for review in one buffer, decided there.
local controller = require("claudecode.review.controller")
local helpers = require("helpers")
local picker = require("claudecode.review.picker")
local store_mod = require("claudecode.review.store")

local read_file, write_file = helpers.read_file, helpers.write_file

local function press(keys)
  vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes(keys, true, false, true), "xt", false)
end

local KEYS = { keep = "cs", revert = "cx", keep_all = "cS", revert_all = "cX", next = "]k", prev = "[k" }
local OVERVIEW_NAME = "claude://review"

describe("claude://review", function()
  local work, dir, store

  -- Claude changed `name` from `before` to `after` while you were away.
  local function changed(name, before, after)
    local path = work .. "/" .. name
    write_file(path, before)
    store:snapshot(path)
    write_file(path, after)
    return path
  end

  local function lines()
    return vim.api.nvim_buf_get_lines(0, 0, -1, false)
  end

  ---Put the cursor on the first line that is `text`.
  local function cursor_on(text)
    for i, line in ipairs(lines()) do
      if line == text then
        vim.api.nvim_win_set_cursor(0, { i, 0 })
        return
      end
    end
    error("no line " .. text .. " in\n" .. table.concat(lines(), "\n"))
  end

  local A_BEFORE = "one\ntwo\nthree\nfour\nfive\nsix\nseven\neight\nnine\nten\n"
  local A_AFTER = "one\nTWO\nthree\nfour\nfive\nsix\nseven\neight\nnine\nTEN\n"

  before_each(function()
    work = vim.fn.tempname()
    vim.fn.mkdir(work, "p")
    work = vim.uv.fs_realpath(work)
    vim.cmd.cd(vim.fn.fnameescape(work))
    dir = vim.fn.tempname()
    store = store_mod.new(dir)
    controller.setup({ dir = dir })
    picker.setup({ keymaps = KEYS })
  end)

  after_each(function()
    controller.teardown()
    vim.cmd("silent! %bwipeout!")
    vim.cmd.cd("-")
    vim.fn.delete(work, "rf")
    vim.fn.delete(dir, "rf")
  end)

  it("shows every hunk of every file waiting for review, file by file", function()
    changed("a.txt", A_BEFORE, A_AFTER)
    changed("b.txt", "alpha\n", "alpha\nbeta\n")

    vim.cmd.edit("claude://review")

    local text = table.concat(lines(), "\n")
    assert.equal("nofile", vim.bo.buftype)
    assert.is_false(vim.bo.modifiable)
    assert.matches("a%.txt  %+2 %-2", text)
    assert.matches("b%.txt  %+1 %-0", text)
    assert.matches(" one\n%-two\n%+TWO\n three", text)
    assert.matches("%-ten\n%+TEN", text)
    assert.matches(" alpha\n%+beta", text)
    assert.is_truthy(text:find("a.txt", 1, true) < text:find("b.txt", 1, true))
  end)

  it("keeps the hunk under the cursor and only it, and leaves the file as it is", function()
    local a = changed("a.txt", A_BEFORE, A_AFTER)
    vim.cmd.edit("claude://review")
    cursor_on("+TWO")

    press("cs")

    local text = table.concat(lines(), "\n")
    assert.equal(A_AFTER, read_file(a))
    assert.is_nil(text:find("TWO", 1, true))
    assert.matches("%-ten\n%+TEN", text)
    assert.equal("one\nTWO\nthree\nfour\nfive\nsix\nseven\neight\nnine\nten\n", store:get(a).text)
    assert.equal(OVERVIEW_NAME, vim.api.nvim_buf_get_name(0))
  end)

  it("reverts the hunk under the cursor on disk, tells Claude, and rests on the next hunk", function()
    local a = changed("a.txt", A_BEFORE, A_AFTER)
    vim.cmd.edit("claude://review")
    cursor_on("+TWO")

    press("cx")

    assert.equal("one\ntwo\nthree\nfour\nfive\nsix\nseven\neight\nnine\nTEN\n", read_file(a))
    assert.equal(1, #store:take_reverts())
    assert.is_nil(table.concat(lines(), "\n"):find("TWO", 1, true))
    assert.matches("^@@", vim.api.nvim_get_current_line())
    assert.equal(OVERVIEW_NAME, vim.api.nvim_buf_get_name(0))
  end)

  it("keeps or reverts the whole file from the line that names it", function()
    local a = changed("a.txt", A_BEFORE, A_AFTER)
    changed("b.txt", "alpha\n", "alpha\nbeta\n")
    vim.cmd.edit("claude://review")
    cursor_on("a.txt  +2 -2")

    press("cx")

    assert.equal(A_BEFORE, read_file(a))
    assert.is_nil(table.concat(lines(), "\n"):find("a.txt", 1, true))
    assert.matches("b%.txt", table.concat(lines(), "\n"))
  end)

  it("decides a hunk of a file with CRLF endings that no buffer holds yet", function()
    local a = changed("dos.txt", "one\r\ntwo\r\nthree\r\n", "one\r\nTWO\r\nthree\r\n")
    vim.cmd.edit("claude://review")

    assert.matches("%-two\n%+TWO\n three", table.concat(lines(), "\n"))
    cursor_on("+TWO")
    press("cs")

    -- Its only hunk is kept: the file is reviewed.
    assert.is_nil(store:get(a))
    assert.equal("one\r\nTWO\r\nthree\r\n", read_file(a))
    assert.is_nil(table.concat(lines(), "\n"):find("TWO", 1, true))
  end)

  it("opens the file at the hunk under the cursor with Enter", function()
    local a = changed("a.txt", A_BEFORE, A_AFTER)
    vim.cmd.edit("claude://review")
    cursor_on("-ten")

    press("<CR>")

    assert.equal(a, vim.api.nvim_buf_get_name(0))
    assert.equal(10, vim.api.nvim_win_get_cursor(0)[1])
  end)

  it("goes from hunk to hunk with ]k and [k, across files", function()
    changed("a.txt", A_BEFORE, A_AFTER)
    changed("b.txt", "alpha\n", "alpha\nbeta\n")
    vim.cmd.edit("claude://review")
    vim.api.nvim_win_set_cursor(0, { 1, 0 })

    press("]k")
    assert.equal("@@ -2,1 +2,1 @@", vim.api.nvim_get_current_line())
    press("]k]k")
    assert.equal("@@ -1,0 +2,1 @@", vim.api.nvim_get_current_line())
    press("[k")
    assert.equal("@@ -10,1 +10,1 @@", vim.api.nvim_get_current_line())
  end)

  it("follows Claude: a file Claude changes while the overview is open shows up in it", function()
    changed("a.txt", A_BEFORE, A_AFTER)
    vim.cmd.edit("claude://review")

    changed("c.txt", "x\n", "y\n")
    controller.refresh_pending()
    vim.wait(50)

    assert.matches("c%.txt  %+1 %-1", table.concat(lines(), "\n"))
  end)

  it("shows what Claude changed while it was out of sight once you come back to it", function()
    local a = changed("a.txt", A_BEFORE, A_AFTER)
    vim.cmd.edit("claude://review")
    vim.cmd.edit(vim.fn.fnameescape(a))

    changed("c.txt", "x\n", "y\n")
    controller.refresh_pending()
    vim.wait(50)
    vim.cmd.buffer("claude://review")

    assert.matches("c%.txt  %+1 %-1", table.concat(lines(), "\n"))
  end)

  it("will not revert a hunk of a file with unsaved edits, since the revert writes the file", function()
    local a = changed("a.txt", A_BEFORE, A_AFTER)
    vim.cmd.edit(vim.fn.fnameescape(a))
    vim.api.nvim_buf_set_lines(0, 4, 5, false, { "FIVE" })
    vim.cmd.edit("claude://review")
    cursor_on("+TWO")

    press("cx")

    assert.equal(A_AFTER, read_file(a))
    assert.matches("%+TWO", table.concat(lines(), "\n"))
  end)
end)
