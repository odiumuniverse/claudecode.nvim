---@brief [[
--- List of files with hunks you have not reviewed yet (<leader>ak): open one, keep all of it
--- or revert all of it. Uses snacks.picker, then fzf-lua, then vim.ui.select.
---@brief ]]
---@module 'claudecode.review.picker'

local repo = require("claudecode.review.repo")
local text = require("claudecode.review.text")

local M = {}

local function controller()
  return require("claudecode.review.controller")
end

local function engine()
  return require("claudecode.review")
end

local function read_file(path)
  local f = io.open(path, "rb")
  if not f then
    return nil
  end
  local data = f:read("*a")
  f:close()
  return data
end

local function loaded_buf(path)
  return controller().buffer_of(path)
end

---@class ClaudeCodeReviewItem
---@field path string
---@field rel string Path relative to the cwd
---@field added integer Lines Claude added
---@field removed integer Lines Claude removed
---@field hunks integer Hunks waiting for review
---@field notes integer Notes not sent to Claude yet
---@field new_file boolean
---@field deleted boolean The file is gone from disk, and its base is not a new file
---@field created_at integer|nil When the base was taken; nil for a file that has only notes
---@field top string|nil The git work tree of the file
---@field branch string The branch checked out there, a short commit when detached; "" outside git
---@field diff string Unified diff, base → file; empty for a file that has only notes
---@field label string The line of the list, in columns with the other items
---@field row ClaudeCodeReviewRow The same line in pieces, with their colors; the last piece is the path

---@alias ClaudeCodeReviewRow { [1]: string, [2]: string|nil }[] Pieces of a line and their highlight groups

local function plural(count, word)
  return ("%d %s"):format(count, count == 1 and word or word .. "s")
end

local function pad(s, width, left)
  local room = string.rep(" ", width - vim.fn.strdisplaywidth(s))
  return left and room .. s or s .. room
end

---@param row ClaudeCodeReviewRow
---@return string
local function plain(row)
  return table.concat(vim.tbl_map(function(piece)
    return piece[1]
  end, row))
end

---A line for fzf-lua: each piece in the color of its highlight group.
---@param row ClaudeCodeReviewRow
---@return string
local function ansi(row)
  local bit = require("bit")
  local out = {}
  for _, piece in ipairs(row) do
    local hl = piece[2] and vim.api.nvim_get_hl(0, { name = piece[2], link = false }) or {}
    if hl.fg then
      local r, g, b = bit.rshift(hl.fg, 16), bit.band(bit.rshift(hl.fg, 8), 255), bit.band(hl.fg, 255)
      out[#out + 1] = ("\27[38;2;%d;%d;%dm%s\27[0m"):format(r, g, b, piece[1])
    else
      out[#out + 1] = piece[1]
    end
  end
  return table.concat(out)
end

---What fzf-lua hands an action, without the colors.
---@param entry string
---@return string
local function unansi(entry)
  return (entry:gsub("\27%[[%d;]*m", ""))
end

---The column of the lines Claude added and removed, right-aligned to `width`: +12 in green, -3 in red.
---@param added integer
---@param removed integer
---@param width integer
---@param shown boolean false leaves the column empty
---@return ClaudeCodeReviewRow
local function changes(added, removed, width, shown)
  local sum = shown and ("+%d -%d"):format(added, removed) or ""
  local row = { { string.rep(" ", width - vim.fn.strdisplaywidth(sum)) } }
  if shown then
    vim.list_extend(row, {
      { "+" .. added, "ClaudeCodeReviewAdded" },
      { " " },
      { "-" .. removed, "ClaudeCodeReviewRemoved" },
    })
  end
  return row
end

---What waits in a file: "3 hunks · 1 note", or "new file" and "deleted" for a whole file.
---@param item ClaudeCodeReviewItem
---@return string
local function what_of(item)
  local parts = {}
  if item.new_file then
    parts[1] = "new file"
  elseif item.deleted then
    parts[1] = "deleted"
  elseif item.hunks > 0 then
    parts[1] = plural(item.hunks, "hunk")
  end
  if item.notes > 0 then
    parts[#parts + 1] = plural(item.notes, "note")
  end
  return table.concat(parts, " · ")
end

---When a file came under review: the time today, the day before that, so old files show at a glance.
---@param created_at integer|nil
---@return string
local function age_of(created_at)
  if not created_at then
    return ""
  end
  if os.date("%Y%m%d", created_at) == os.date("%Y%m%d") then
    return os.date("%H:%M", created_at) --[[@as string]]
  end
  return os.date("%b %d", created_at) --[[@as string]]
end

---Label the items in columns: the lines Claude changed, what waits, since when, the branch when the
---files lie in more than one work tree, and the path last. A long path used to come first and pushed
---the counts past the edge of the list.
---@param items ClaudeCodeReviewItem[]
local function label_all(items)
  local cols = { lines = {}, what = {}, age = {} }
  local widths = { lines = 0, what = 0, age = 0, branch = 0 }
  local tops = {}
  for i, item in ipairs(items) do
    cols.lines[i] = item.hunks > 0 and ("+%d -%d"):format(item.added, item.removed) or ""
    cols.what[i] = what_of(item)
    cols.age[i] = age_of(item.created_at)
    for name, col in pairs(cols) do
      widths[name] = math.max(widths[name], vim.fn.strdisplaywidth(col[i]))
    end
    widths.branch = math.max(widths.branch, vim.fn.strdisplaywidth(item.branch))
    if item.top then
      tops[item.top] = true
    end
  end
  local branches = vim.tbl_count(tops) > 1
  for i, item in ipairs(items) do
    item.row = changes(item.added, item.removed, widths.lines, item.hunks > 0)
    item.row[#item.row + 1] = { "  " .. pad(cols.what[i], widths.what) .. "  " }
    item.row[#item.row + 1] = { pad(cols.age[i], widths.age) .. "  ", "ClaudeCodeReviewMeta" }
    if branches then
      item.row[#item.row + 1] = { pad(item.branch, widths.branch) .. "  ", "ClaudeCodeReviewMeta" }
    end
    item.row[#item.row + 1] = { item.rel }
    item.label = plain(item.row)
  end
end

---@return ClaudeCodeReviewItem[]
function M.items()
  local store = controller().store()
  local items, by_path = {}, {}
  if not store then
    return items
  end
  local branches = {}
  local function branch_of(top)
    if top and not branches[top] then
      local head = repo.head(top)
      branches[top] = head and (head.branch or head.head:sub(1, 7)) or ""
    end
    return top and branches[top] or ""
  end
  for _, path in ipairs(controller().refresh_pending()) do
    local base = store:get(path)
    if base then
      local current = read_file(path)
      local hunks =
        require("claudecode.review.hunks").compute((text.to_lines(base.text)), (text.to_lines(current or "")))
      local added, removed = 0, 0
      for _, hunk in ipairs(hunks) do
        added = added + hunk.cur_count
        removed = removed + hunk.base_count
      end
      items[#items + 1] = {
        path = path,
        rel = vim.fn.fnamemodify(path, ":~:."),
        added = added,
        removed = removed,
        hunks = #hunks,
        notes = 0,
        new_file = base.new_file,
        deleted = current == nil and not base.new_file,
        created_at = base.created_at,
        top = base.top,
        branch = branch_of(base.top),
        diff = vim.text.diff(base.text, current or "", { ctxlen = 3 }) or "",
      }
      by_path[path] = items[#items]
    end
  end
  -- A file whose hunks are all decided may still have notes waiting to go to Claude.
  for _, note in ipairs(require("claudecode.review.notes").items()) do
    local item = by_path[note.path]
    if not item then
      local top = repo.top_of(note.path)
      item = {
        path = note.path,
        rel = vim.fn.fnamemodify(note.path, ":~:."),
        added = 0,
        removed = 0,
        hunks = 0,
        notes = 0,
        new_file = false,
        deleted = false,
        top = top,
        branch = branch_of(top),
        diff = "",
      }
      items[#items + 1] = item
      by_path[note.path] = item
    end
    item.notes = item.notes + 1
  end
  table.sort(items, function(a, b)
    return a.path < b.path
  end)
  label_all(items)
  return items
end

---Open the file at its first hunk, or at its first note when no hunk is left.
---@param path string
function M.open(path)
  vim.cmd.edit(vim.fn.fnameescape(path))
  local buf = vim.api.nvim_get_current_buf()
  local hunks = engine().is_attached(buf) and engine().hunks(buf) or {}
  if hunks[1] then
    local row = require("claudecode.review.hunks").anchor(hunks[1], vim.api.nvim_buf_line_count(buf))
    vim.api.nvim_win_set_cursor(0, { row, 0 })
    return
  end
  for _, note in ipairs(require("claudecode.review.notes").items()) do
    if note.path == path then
      vim.api.nvim_win_set_cursor(0, { math.min(note.first, vim.api.nvim_buf_line_count(buf)), 0 })
      return
    end
  end
end

---Accept everything Claude changed in the file; the list is refreshed by the caller.
---@param path string
local function keep_one(path)
  -- A file that has only notes has nothing to keep.
  local store = controller().store()
  if not (store and store:get(path)) or controller().in_doubt(path) then
    return
  end
  local buf = loaded_buf(path)
  if buf and engine().is_attached(buf) then
    engine().keep_all(buf)
  else
    store:remove(path)
  end
end

---Accept everything Claude changed in these files.
---@param paths string[]
function M.keep_files(paths)
  for _, path in ipairs(paths) do
    keep_one(path)
  end
  controller().refresh_pending()
end

---Accept everything Claude changed in the file.
---@param path string
function M.keep_all(path)
  M.keep_files({ path })
end

---Undo everything Claude changed in the file and tell Claude about it; the list is refreshed by the
---caller.
---@param path string
local function revert_one(path)
  local store = controller().store()
  if not (store and store:get(path)) or controller().in_doubt(path) then
    return
  end
  local buf = loaded_buf(path)
  local rel = vim.fn.fnamemodify(path, ":~:.")
  -- Under review or not: from the list the buffer is out of sight, and cX there writes your unsaved
  -- edits with the revert.
  if buf and vim.bo[buf].modified then
    vim.notify("claudecode: " .. rel .. " has unsaved edits; save or drop them first", vim.log.levels.WARN)
    return
  end
  if buf and engine().is_attached(buf) then
    engine().revert_all(buf)
    return
  end
  local base = store:get(path)
  local current = read_file(path) or ""
  local base_lines = text.to_lines(base.text)
  local hunks = require("claudecode.review.hunks").compute(base_lines, (text.to_lines(current)))
  -- After the revert the file is the base, so base coordinates are file coordinates.
  for _, hunk in ipairs(hunks) do
    store:append_revert({
      path = path,
      line = hunk.base_count > 0 and hunk.base_start or hunk.base_start + 1,
      base_lines = hunk.base_lines,
      claude_lines = hunk.cur_lines,
      time = os.time(),
    })
  end
  if base.new_file then
    controller().remove_new_file(path, buf)
  else
    -- Claude may have removed the file's directory with it.
    vim.fn.mkdir(vim.fs.dirname(path), "p")
    local f, err = io.open(path, "wb")
    if not f then
      vim.notify("claudecode: cannot restore " .. rel .. ": " .. tostring(err), vim.log.levels.WARN)
      return
    end
    f:write(base.text)
    f:close()
    if buf then
      vim.api.nvim_buf_call(buf, function()
        vim.cmd("silent! edit")
      end)
    end
  end
  store:remove(path)
end

---Undo everything Claude changed in these files and tell Claude about it. More than one file is
---reverted only once you say so: the files are written at once.
---@param paths string[]
function M.revert_files(paths)
  if #paths > 1 then
    local question = ("Revert %d files to their text before Claude?"):format(#paths)
    if vim.fn.confirm(question, "&Revert\n&Cancel", 2) ~= 1 then
      return
    end
  end
  for _, path in ipairs(paths) do
    revert_one(path)
  end
  controller().refresh_pending()
end

---Undo everything Claude changed in the file and tell Claude about it.
---@param path string
function M.revert_all(path)
  M.revert_files({ path })
end

local function label(item)
  return item.label
end

---What the preview shows for a file: the diff, then the notes not sent yet.
---@param item ClaudeCodeReviewItem
---@return string[]
local function preview_lines(item)
  local lines = item.diff ~= "" and vim.split(item.diff, "\n", { plain = true }) or {}
  for _, note in ipairs(require("claudecode.review.notes").items()) do
    if note.path == item.path then
      lines[#lines + 1] = ("# note at line %d: %s"):format(note.first, (note.text:gsub("\n", " ")))
    end
  end
  return lines
end

---The paths of the files picked in snacks.picker: the selected ones, else the one under the cursor.
---@param picker table
---@param item table|nil
---@return string[]
local function picked(picker, item)
  local selected = picker.selected and picker:selected({ fallback = true }) or {}
  if #selected == 0 and item then
    selected = { item }
  end
  return vim.tbl_map(function(it)
    return it.review.path
  end, selected)
end

---The last `width` display cells of `s`.
---@param s string
---@param width integer
---@return string
local function tail(s, width)
  local out, used = "", 0
  for i = vim.fn.strchars(s) - 1, 0, -1 do
    local char = vim.fn.strcharpart(s, i, 1)
    used = used + vim.fn.strdisplaywidth(char)
    if used > width then
      break
    end
    out = char .. out
  end
  return out
end

---A path in `width` cells: the directory gives way first, from the left and at a slash, then the file
---name, from the left, so that its end and extension stay in sight.
---@param rel string
---@param width integer
---@return string dir With its trailing slash; "" when it did not fit
---@return string name
local function fit_path(rel, width)
  local dir, name = rel:match("^(.*/)([^/]*)$")
  dir, name = dir or "", name or rel
  local name_width = vim.fn.strdisplaywidth(name)
  if vim.fn.strdisplaywidth(dir) + name_width <= width then
    return dir, name
  end
  if name_width + 2 <= width then
    local kept = tail(dir, width - name_width - 1)
    local slash = kept:find("/", 1, true)
    if slash and slash < #kept then
      kept = kept:sub(slash)
    end
    return "…" .. kept, name
  end
  return "", "…" .. tail(name, math.max(width - 1, 0))
end

---How many cells snacks.picker keeps in front of each line, for the selection mark. Its list hands
---the room left to a resolving piece without them, so a path that filled it was cut at the edge.
---@param picker table
---@return integer
local function selection_column(picker)
  local ok, width = pcall(function()
    local opts = picker.opts
    if #picker.list.selected > 0 or opts.formatters.selected.show_always then
      return math.max(vim.api.nvim_strwidth(opts.icons.ui.selected), vim.api.nvim_strwidth(opts.icons.ui.unselected))
    end
    return 1
  end)
  return ok and width or 2
end

---The list stacked over the preview, both full width: the lines of a list and the diff in the preview
---lost their ends side by side. A layout you set in snacks.picker for `source` wins.
---@param source string
---@return table|nil layout
local function stacked(source)
  local Snacks = rawget(_G, "Snacks")
  if vim.tbl_get(Snacks or {}, "config", "picker", "sources", source, "layout") ~= nil then
    return nil
  end
  return { preset = "vertical", layout = { width = 0.8, min_width = 100 } }
end

local function show_snacks(items)
  local Snacks = rawget(_G, "Snacks")
  local picker_items = {}
  for i, item in ipairs(items) do
    picker_items[i] = { idx = i, text = label(item), file = item.path, review = item }
  end
  Snacks.picker.pick({
    source = "claudecode_review",
    title = "Claude review",
    layout = stacked("claudecode_review"),
    items = picker_items,
    format = function(item, picker)
      local review = item.review
      local row = vim.list_slice(review.row, 1, #review.row - 1)
      -- The icon of the file, as in snacks.picker's own lists.
      local ok, icon, icon_hl = pcall(function()
        return Snacks.util.icon(review.path, "file", { fallback = picker.opts.icons.files })
      end)
      if ok and icon then
        row[#row + 1] = { Snacks.picker.util.align(icon, 2), icon_hl, virtual = true }
      end
      -- The path last, in the room left: snacks.picker's own shortening kept a long name whole and
      -- cut it off at the edge, extension and all.
      row[#row + 1] = {
        "",
        resolve = function(max_width)
          local dir, name = fit_path(review.rel, max_width - selection_column(picker))
          return { { dir, "SnacksPickerDir" }, { name, "SnacksPickerFile" } }
        end,
      }
      return row
    end,
    preview = function(ctx)
      ctx.preview:reset()
      ctx.preview:set_lines(preview_lines(ctx.item.review))
      ctx.preview:highlight({ ft = "diff" })
    end,
    confirm = function(picker, item)
      picker:close()
      if item then
        vim.schedule(function()
          M.open(item.review.path)
        end)
      end
    end,
    actions = {
      review_keep_all = function(picker, item)
        local paths = picked(picker, item)
        picker:close()
        M.keep_files(paths)
      end,
      review_revert_all = function(picker, item)
        local paths = picked(picker, item)
        picker:close()
        M.revert_files(paths)
      end,
    },
    win = {
      input = {
        keys = {
          ["<a-o>"] = { "review_keep_all", mode = { "n", "i" }, desc = "keep all" },
          ["<a-x>"] = { "review_revert_all", mode = { "n", "i" }, desc = "revert all" },
        },
        footer = " ⏎ open · tab pick · alt-o keep · alt-x revert ",
        footer_pos = "center",
      },
    },
  })
end

local function show_fzf(items)
  local by_label = {}
  local entries = {}
  for _, item in ipairs(items) do
    by_label[label(item)] = item
    entries[#entries + 1] = ansi(item.row)
  end
  ---@param fn fun(paths: string[])
  local function act(fn)
    return function(selected)
      local paths = {}
      for _, entry in ipairs(selected or {}) do
        local item = by_label[unansi(entry)]
        if item then
          paths[#paths + 1] = item.path
        end
      end
      if #paths > 0 then
        fn(paths)
      end
    end
  end
  require("fzf-lua").fzf_exec(entries, {
    prompt = "Claude review> ",
    -- Tab picks several files for keep all and revert all.
    fzf_opts = { ["--ansi"] = true, ["--multi"] = true },
    actions = {
      ["default"] = act(function(paths)
        M.open(paths[1])
      end),
      ["alt-o"] = act(M.keep_files),
      ["alt-x"] = act(M.revert_files),
    },
  })
end

local function show_select(items)
  vim.ui.select(items, { prompt = "Claude review", format_item = label }, function(item)
    if not item then
      return
    end
    local actions = { "open", "keep all", "revert all" }
    vim.ui.select(actions, { prompt = item.rel }, function(choice)
      if choice == "open" then
        M.open(item.path)
      elseif choice == "keep all" then
        M.keep_all(item.path)
      elseif choice == "revert all" then
        M.revert_all(item.path)
      end
    end)
  end)
end

---@param backend "auto"|"snacks"|"fzf"|"select"|nil
---@return "snacks"|"fzf"|"select"
function M.backend(backend)
  if backend and backend ~= "auto" then
    return backend
  end
  -- The picker LazyVim is set to: snacks.nvim comes with the plugin, so snacks.picker is always
  -- there, and a LazyVim on fzf-lua got a list unlike the rest of its pickers.
  if vim.g.lazyvim_picker == "fzf" and pcall(require, "fzf-lua") then
    return "fzf"
  end
  local Snacks = rawget(_G, "Snacks")
  if Snacks and Snacks.picker and type(Snacks.picker.pick) == "function" then
    return "snacks"
  end
  if pcall(require, "fzf-lua") then
    return "fzf"
  end
  return "select"
end

---Show the files waiting for review.
---@param backend "auto"|"snacks"|"fzf"|"select"|nil
function M.show(backend)
  require("claudecode.review.render").setup()
  local items = M.items()
  if #items == 0 then
    vim.notify("claudecode: nothing waits for review")
    return
  end
  local chosen = M.backend(backend)
  if chosen == "snacks" then
    show_snacks(items)
  elseif chosen == "fzf" then
    show_fzf(items)
  else
    show_select(items)
  end
end

local function notes()
  return require("claudecode.review.notes")
end

local preview_ns = vim.api.nvim_create_namespace("claudecode_review_notes_preview")

---The notes, each labeled in columns: where it sits, the lines of Claude's hunk there, and the
---first line of its text.
---@return ClaudeCodeReviewNoteItem[] items Each with a `label`, a `row` and its `diff`
local function note_items()
  local items = notes().items()
  local places, width, sums, sums_width = {}, 0, {}, 0
  for i, item in ipairs(items) do
    local range = item.first == item.last and tostring(item.first) or (item.first .. "-" .. item.last)
    places[i] = vim.fn.fnamemodify(item.path, ":~:.") .. ":" .. range
    width = math.max(width, vim.fn.strdisplaywidth(places[i]))
    item.diff = notes().diff(item)
    local added, removed = 0, 0
    for _, hunk in ipairs(item.diff.near) do
      added, removed = added + hunk.cur_count, removed + hunk.base_count
    end
    sums[i] = { added = added, removed = removed, shown = #item.diff.near > 0 }
    if sums[i].shown then
      sums_width = math.max(sums_width, vim.fn.strdisplaywidth(("+%d -%d"):format(added, removed)))
    end
  end
  for i, item in ipairs(items) do
    local more = item.text:find("\n", 1, true) and " …" or ""
    item.row = { { pad(places[i], width) .. "  " } }
    if sums_width > 0 then
      vim.list_extend(item.row, changes(sums[i].added, sums[i].removed, sums_width, sums[i].shown))
      item.row[#item.row + 1] = { "  " }
    end
    item.row[#item.row + 1] = { item.text:match("^[^\n]*") .. more }
    item.label = plain(item.row)
  end
  return items
end

---The file of a note in the preview as the review shows it: Claude's hunks, and the note drawn under
---its lines.
local function preview_note(ctx)
  local note = ctx.item.note
  ctx.preview:reset()
  local lines = note.diff.lines
  ctx.preview:set_lines(lines)
  ctx.preview:highlight({ file = note.path })
  require("claudecode.review.render").draw(ctx.preview.win.buf, note.diff.hunks, {
    hint = false,
    line_count = #lines,
  })
  local last = math.min(note.last, #lines)
  if last > 0 then
    local width = require("claudecode.review.note_box").width(ctx.preview.win.win)
    vim.api.nvim_buf_set_extmark(ctx.preview.win.buf, preview_ns, last - 1, 0, {
      virt_lines = notes().frame(note.text, width),
    })
  end
  ctx.preview:loc()
end

local function show_notes_snacks()
  local Snacks = rawget(_G, "Snacks")
  Snacks.picker.pick({
    source = "claudecode_review_notes",
    title = "Claude notes",
    layout = stacked("claudecode_review_notes"),
    finder = function()
      return vim.tbl_map(function(item)
        return { text = item.label, file = item.path, pos = { item.first, 0 }, note = item }
      end, note_items())
    end,
    format = function(item)
      return item.note.row
    end,
    preview = preview_note,
    confirm = function(picker, item)
      picker:close()
      if item then
        vim.schedule(function()
          notes().edit(item.note.id)
        end)
      end
    end,
    actions = {
      note_delete = function(picker, item)
        if not item then
          return
        end
        notes().remove(item.note.id)
        if notes().count() == 0 then
          picker:close()
        else
          picker:refresh()
        end
      end,
      note_send_all = function(picker)
        picker:close()
        vim.schedule(notes().send_all)
      end,
    },
    win = {
      input = {
        keys = {
          ["<a-d>"] = { "note_delete", mode = { "n", "i" }, desc = "delete" },
          ["<c-s>"] = { "note_send_all", mode = { "n", "i" }, desc = "send all" },
        },
        footer = " ⏎ open · alt-d delete · ctrl-s send all ",
        footer_pos = "center",
      },
    },
  })
end

local function show_notes_fzf()
  local by_label, entries = {}, {}
  for _, item in ipairs(note_items()) do
    by_label[item.label] = item
    entries[#entries + 1] = ansi(item.row)
  end
  local function act(fn)
    return function(selected)
      local item = selected and selected[1] and by_label[unansi(selected[1])]
      if item then
        fn(item)
      end
    end
  end
  require("fzf-lua").fzf_exec(entries, {
    prompt = "Claude notes> ",
    fzf_opts = { ["--ansi"] = true },
    actions = {
      ["default"] = act(function(item)
        notes().edit(item.id)
      end),
      ["alt-d"] = act(function(item)
        notes().remove(item.id)
        if notes().count() > 0 then
          vim.schedule(show_notes_fzf)
        end
      end),
      ["ctrl-s"] = function()
        notes().send_all()
      end,
    },
  })
end

local function show_notes_select()
  local function format_item(item)
    return item.label
  end
  vim.ui.select(note_items(), { prompt = "Claude notes", format_item = format_item }, function(item)
    if not item then
      return
    end
    vim.ui.select({ "open", "delete", "send all" }, { prompt = item.label }, function(choice)
      if choice == "open" then
        notes().edit(item.id)
      elseif choice == "delete" then
        notes().remove(item.id)
      elseif choice == "send all" then
        notes().send_all()
      end
    end)
  end)
end

---Show the notes not sent to Claude yet: open one to edit it, delete one, or send them all.
---@param backend "auto"|"snacks"|"fzf"|"select"|nil
function M.show_notes(backend)
  require("claudecode.review.render").setup()
  -- Notes on a change you threw away outside review go first.
  controller().refresh_pending()
  if notes().count() == 0 then
    vim.notify("claudecode: no notes for Claude")
    return
  end
  local chosen = M.backend(backend)
  if chosen == "snacks" then
    show_notes_snacks()
  elseif chosen == "fzf" then
    show_notes_fzf()
  else
    show_notes_select()
  end
end

-- claude://review: every change waiting for review in one buffer, decided there. -----------------

local OVERVIEW = "claude://review"
local CONTEXT = 3
local overview_ns = vim.api.nvim_create_namespace("claudecode_review_overview")

---@type ClaudeCodeReviewKeymaps
local keys = {}

---@class ClaudeCodeOverviewEntry
---@field path string
---@field hunk ClaudeCodeHunk|nil nil on the line that names the file

---What the overview shows on each of its lines.
---@type table<integer, ClaudeCodeOverviewEntry>
local overview_entries = {}

---The hunks of a file and its lines now: the review's own when the file is open under review, so
---that a decision here takes the hunk you see; else the file on disk against its base.
---@param path string
---@param base string The base's bytes
---@return ClaudeCodeHunk[] hunks
---@return string[] cur
local function hunks_of(path, base)
  local buf = loaded_buf(path)
  if buf and engine().is_attached(buf) then
    return engine().hunks(buf), vim.api.nvim_buf_get_lines(buf, 0, -1, false)
  end
  -- As `:edit` would read them, so that the hunks match the review's once the buffer loads: the
  -- encoding of the file, and CRLF endings as 'fileformat' dos.
  local bytes = read_file(path) or ""
  local enc, bomb = text.detect(bytes ~= "" and bytes or base)
  local dos = bytes:find("\r\n", 1, true) ~= nil and not bytes:find("[^\r]\n") and not bytes:find("^\n")
  local before = text.to_lines(text.decode_as(base, enc, bomb), dos)
  local cur = text.to_lines(text.decode_as(bytes, enc, bomb), dos)
  return require("claudecode.review.hunks").compute(before, cur), cur
end

---Draw the overview into `buf`: a line per file, its hunks below it in unified diff with three lines
---of context.
---@param buf integer
local function draw_overview(buf)
  local out, marks, map = {}, {}, {}
  local function add(line, hl, entry)
    out[#out + 1] = line
    marks[#out] = hl
    map[#out] = entry
  end
  local store = controller().store()
  local files, total = {}, 0
  for _, path in ipairs(store and controller().pending() or {}) do
    local base = store:get(path)
    if base then
      local hunks, cur = hunks_of(path, base.text)
      if #hunks > 0 then
        files[#files + 1] = { path = path, hunks = hunks, cur = cur }
        total = total + #hunks
      end
    end
  end
  add(("Claude's changes · %s · %s"):format(plural(#files, "file"), plural(total, "hunk")), "Title")
  local hint = {}
  for _, pair in ipairs({
    { keys.keep, "keep" },
    { keys.revert, "revert" },
    { keys.keep_all, "keep file" },
    { keys.revert_all, "revert file" },
    { "<CR>", "open" },
  }) do
    if pair[1] then
      hint[#hint + 1] = pair[1] .. " " .. pair[2]
    end
  end
  add(table.concat(hint, " · "), "ClaudeCodeReviewHint")
  for _, file in ipairs(files) do
    local added, removed = 0, 0
    for _, hunk in ipairs(file.hunks) do
      added, removed = added + hunk.cur_count, removed + hunk.base_count
    end
    add("")
    add(
      ("%s  +%d -%d"):format(vim.fn.fnamemodify(file.path, ":~:."), added, removed),
      "Directory",
      { path = file.path }
    )
    local shown = 0 -- the last line of the file shown as context
    for _, hunk in ipairs(file.hunks) do
      local entry = { path = file.path, hunk = hunk }
      local before = hunk.cur_count > 0 and hunk.cur_start - 1 or hunk.cur_start
      local after = hunk.cur_count > 0 and hunk.cur_start + hunk.cur_count or hunk.cur_start + 1
      add(
        ("@@ -%d,%d +%d,%d @@"):format(hunk.base_start, hunk.base_count, hunk.cur_start, hunk.cur_count),
        "ClaudeCodeReviewHint",
        entry
      )
      for row = math.max(before - CONTEXT + 1, shown + 1, 1), before do
        add(" " .. file.cur[row], nil, entry)
      end
      for _, line in ipairs(hunk.base_lines) do
        add("-" .. line, "ClaudeCodeReviewDelete", entry)
      end
      for _, line in ipairs(hunk.cur_lines) do
        add("+" .. line, "ClaudeCodeReviewAdd", entry)
      end
      shown = math.min(after + CONTEXT - 1, #file.cur)
      for row = after, shown do
        add(" " .. file.cur[row], nil, entry)
      end
    end
  end
  vim.bo[buf].modifiable = true
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, out)
  vim.bo[buf].modifiable = false
  vim.bo[buf].modified = false
  vim.api.nvim_buf_clear_namespace(buf, overview_ns, 0, -1)
  for row, hl in pairs(marks) do
    vim.api.nvim_buf_set_extmark(buf, overview_ns, row - 1, 0, { line_hl_group = hl })
  end
  overview_entries = map
end

---The first line of each hunk in the overview, top to bottom.
---@param buf integer
---@return integer[]
local function hunk_rows(buf)
  local rows = {}
  for row = 1, vim.api.nvim_buf_line_count(buf) do
    local entry = overview_entries[row]
    if entry and entry.hunk and entry ~= overview_entries[row - 1] then
      rows[#rows + 1] = row
    end
  end
  return rows
end

---Redraw the overview where it is loaded. A cursor on a hunk stays on the hunk of the same number,
---so that after a decision it rests on the next one.
local function redraw_overview()
  local buf = vim.fn.bufnr(OVERVIEW)
  local wins = buf ~= -1 and vim.api.nvim_buf_is_loaded(buf) and vim.fn.win_findbuf(buf) or {}
  -- Out of sight it waits for BufWinEnter: every change you type in a file under review lands here.
  if #wins == 0 then
    return
  end
  local places = {}
  for _, win in ipairs(wins) do
    local row = vim.api.nvim_win_get_cursor(win)[1]
    local entry = overview_entries[row]
    local number = entry and entry.hunk and #vim.tbl_filter(function(r)
      return r <= row
    end, hunk_rows(buf))
    places[win] = { row = row, number = number }
  end
  draw_overview(buf)
  local rows = hunk_rows(buf)
  for win, place in pairs(places) do
    local row = place.number and rows[math.min(place.number, #rows)] or place.row
    vim.api.nvim_win_set_cursor(win, { math.min(row, vim.api.nvim_buf_line_count(buf)), 0 })
  end
end

---Keep or revert, from the overview, the hunk or the file under the cursor. A hunk is decided by the
---review on the file's buffer, loaded for it, so a revert tells Claude and writes the file as `cx`
---in the file does.
---@param how "keep"|"revert"
---@param whole boolean The whole file of the line
local function decide_in_overview(how, whole)
  local entry = overview_entries[vim.api.nvim_win_get_cursor(0)[1]]
  if not entry then
    return
  end
  local path = entry.path
  local deleted = vim.uv.fs_stat(path) == nil and not (controller().store():get(path) or {}).new_file
  if whole or not entry.hunk or deleted then
    if how == "keep" then
      M.keep_files({ path })
    else
      M.revert_files({ path })
    end
    redraw_overview()
    return
  end
  if controller().in_doubt(path) then
    return
  end
  local file_buf = loaded_buf(path)
  if not file_buf then
    file_buf = vim.fn.bufadd(path)
    vim.fn.bufload(file_buf)
  end
  if not engine().is_attached(file_buf) then
    controller().attach_if_pending(file_buf)
  end
  local rel = vim.fn.fnamemodify(path, ":~:.")
  if how == "revert" and vim.bo[file_buf].modified then
    vim.notify("claudecode: " .. rel .. " has unsaved edits; save or drop them first", vim.log.levels.WARN)
    return
  end
  local index
  for i, hunk in ipairs(engine().is_attached(file_buf) and engine().hunks(file_buf) or {}) do
    if
      hunk.base_start == entry.hunk.base_start
      and hunk.cur_start == entry.hunk.cur_start
      and vim.deep_equal(hunk.base_lines, entry.hunk.base_lines)
      and vim.deep_equal(hunk.cur_lines, entry.hunk.cur_lines)
    then
      index = i
      break
    end
  end
  if not index then
    -- The file changed since the overview was drawn.
    redraw_overview()
    vim.notify("claudecode: " .. rel .. " changed; look at the hunk again", vim.log.levels.WARN)
    return
  end
  if how == "keep" then
    engine().keep(file_buf, index)
  else
    engine().revert(file_buf, index)
  end
  redraw_overview()
end

---Set up claude://review: `:edit claude://review` shows every change waiting for review.
---@param opts { keymaps: ClaudeCodeReviewKeymaps }
function M.setup(opts)
  keys = opts.keymaps
  local group = vim.api.nvim_create_augroup("ClaudeCodeReviewOverview", { clear = true })
  vim.api.nvim_create_autocmd("BufReadCmd", {
    group = group,
    pattern = OVERVIEW,
    callback = function(ev)
      vim.bo[ev.buf].buftype = "nofile"
      vim.bo[ev.buf].bufhidden = "hide"
      vim.bo[ev.buf].swapfile = false
      vim.bo[ev.buf].filetype = "claudecode-review"
      require("claudecode.review.render").setup()
      controller().refresh_pending()
      draw_overview(ev.buf)
      local function map(lhs, fn, desc)
        if lhs then
          vim.keymap.set("n", lhs, fn, { buffer = ev.buf, desc = "Claude: " .. desc, nowait = true })
        end
      end
      map(keys.keep, function()
        decide_in_overview("keep", false)
      end, "keep the hunk")
      map(keys.revert, function()
        decide_in_overview("revert", false)
      end, "revert the hunk")
      map(keys.keep_all, function()
        decide_in_overview("keep", true)
      end, "keep the file")
      map(keys.revert_all, function()
        decide_in_overview("revert", true)
      end, "revert the file")
      map(keys.next, function()
        local row = vim.api.nvim_win_get_cursor(0)[1]
        local target = vim.iter(hunk_rows(ev.buf)):find(function(r)
          return r > row
        end)
        if target then
          vim.api.nvim_win_set_cursor(0, { target, 0 })
        end
      end, "next hunk")
      map(keys.prev, function()
        local row = vim.api.nvim_win_get_cursor(0)[1]
        local target = vim.iter(hunk_rows(ev.buf)):rev():find(function(r)
          return r < row
        end)
        if target then
          vim.api.nvim_win_set_cursor(0, { target, 0 })
        end
      end, "previous hunk")
      map("<CR>", function()
        local entry = overview_entries[vim.api.nvim_win_get_cursor(0)[1]]
        if not entry then
          return
        end
        if not entry.hunk then
          return M.open(entry.path)
        end
        vim.cmd.edit(vim.fn.fnameescape(entry.path))
        local count = vim.api.nvim_buf_line_count(0)
        vim.api.nvim_win_set_cursor(0, { require("claudecode.review.hunks").anchor(entry.hunk, count), 0 })
      end, "open the file at the hunk")
    end,
  })
  vim.api.nvim_create_autocmd("BufWinEnter", {
    group = group,
    pattern = OVERVIEW,
    callback = redraw_overview,
  })
  -- Claude edits, you decide in a file: the overview follows.
  vim.api.nvim_create_autocmd("User", {
    group = group,
    pattern = { "ClaudeCodeReviewPending", "ClaudeCodeReviewChanged" },
    callback = function()
      vim.schedule(redraw_overview)
    end,
  })
end

return M
