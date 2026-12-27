---@brief [[
--- Claude Code asks for permission in its terminal while the proposal is open in Neovim, and its
--- dialog has an answer the IDE protocol lacks: "No, and tell Claude what to do differently". The
--- model then gets the rejection with your words and goes on in the same turn. A rejection through
--- openDiff carries no text and ends the turn (docs/DESIGN.md, "What openDiff taught us").
--- The dialog is Claude Code's own screen, so every key is pressed only after the screen shows what
--- the next one needs; anything unexpected backs off and leaves the answer to the caller.
---@brief ]]
---@module 'claudecode.review.dialog'

local M = {}

local KEYS = { down = "\27[B", tab = "\t" }

-- Rows from the bottom of the Claude terminal that the dialog fits in.
local SCREEN_ROWS = 20
-- How long one step may wait for the screen to follow, and how many steps the answer may take.
M.STEP_MS = 150
M.MAX_STEPS = 16

---The next step on the way to "No, and tell Claude what to do differently".
---@param lines string[] The bottom rows of the Claude terminal
---@return "down"|"tab"|"type"|nil step Nil: no such dialog on screen, back off
function M.next_step(lines)
  local start
  for i = #lines, 1, -1 do
    if lines[i]:find("Do you want to", 1, true) then
      start = i
      break
    end
  end
  if not start then
    return nil
  end
  local chosen, has_no = nil, false
  for i = start + 1, #lines do
    local label = lines[i]:match("%d+%.%s+(.-)%s*$")
    if label then
      has_no = has_no or label:match("^No") ~= nil
      if lines[i]:find("❯", 1, true) then
        chosen = label
      end
    end
  end
  if not chosen or not has_no then
    return nil
  end
  if chosen:match("^No, and tell Claude") then
    return "type"
  end
  if chosen:match("^No") then
    return "tab"
  end
  -- Tab on a Yes turns into "Yes, and tell Claude what to do next", which applies the edit.
  if chosen:find("tell Claude", 1, true) then
    return nil
  end
  return "down"
end

-- The question of the dialog that asks to approve a plan.
local PLAN_QUESTION = "Would you like to proceed?"

---The next step on the way to "Tell Claude what to change" in the dialog that asks to approve a plan.
---@param lines string[] The bottom rows of the Claude terminal
---@return "down"|"type"|nil step Nil: no such dialog on screen, back off
function M.plan_step(lines)
  local start
  for i = #lines, 1, -1 do
    if lines[i]:find(PLAN_QUESTION, 1, true) then
      start = i
      break
    end
  end
  if not start then
    return nil
  end
  local chosen, target, option = nil, nil, 0
  for i = start + 1, #lines do
    local label = lines[i]:match("%d+%.%s+(.-)%s*$")
    if label then
      option = option + 1
      -- A narrow terminal may wrap the rest of the label to the next row.
      if label:match("^Tell Claude what") then
        target = option
      end
      if lines[i]:find("❯", 1, true) then
        chosen = option
      end
    end
  end
  if not chosen or not target or chosen > target then
    return nil
  end
  return chosen == target and "type" or "down"
end

---Has `text` arrived in the dialog? A narrow terminal wraps it, so spaces and line breaks do not count.
---@param rows string[] The bottom rows of the Claude terminal
---@param text string
---@param opts { tail: boolean|nil }|nil `tail`: look for the end of the text, where a long text scrolls to
---@return boolean
function M.shows(rows, text, opts)
  local seen = (table.concat(rows):gsub("%s", ""))
  local bare = (text:gsub("%s", ""))
  local wanted = opts and opts.tail and bare:sub(-40) or bare:sub(1, 40)
  return seen:find(wanted, 1, true) ~= nil
end

---@param bufnr integer
---@return string[]
local function screen(bufnr)
  local rows = {}
  local lines = vim.api.nvim_buf_get_lines(bufnr, 0, -1, false)
  for i = #lines, 1, -1 do
    if lines[i]:match("%S") then
      table.insert(rows, 1, lines[i])
      if #rows == SCREEN_ROWS then
        break
      end
    end
  end
  return rows
end

---Walk a dialog in Claude's terminal to its text field, type into it, and press Enter once the text
---shows.
---@param bufnr integer The Claude terminal
---@param next_step fun(rows: string[]): "down"|"tab"|"type"|nil
---@param text string
---@param paste boolean Type `text` as a bracketed paste, which keeps its lines whole; a long one
---scrolls the field to its end
---@param done fun(ok: boolean)
local function answer(bufnr, next_step, text, paste, done)
  local chan = vim.bo[bufnr].channel
  local steps, typed = 0, false
  local function step()
    steps = steps + 1
    if steps > M.MAX_STEPS or not vim.api.nvim_buf_is_valid(bufnr) then
      return done(false)
    end
    local rows = screen(bufnr)
    if typed then
      -- Enter answers the dialog only once the text has arrived in it.
      if M.shows(rows, text, { tail = paste }) then
        vim.fn.chansend(chan, "\r")
        return done(true)
      end
    else
      local key = next_step(rows)
      if key == nil then
        return done(false)
      elseif key == "type" then
        vim.fn.chansend(chan, paste and ("\27[200~" .. text .. "\27[201~") or text)
        typed = true
      else
        vim.fn.chansend(chan, KEYS[key])
      end
    end
    vim.defer_fn(step, M.STEP_MS)
  end
  step()
end

---Answer the dialog in Claude's terminal: No, and tell Claude `text`.
---@param bufnr integer The Claude terminal
---@param text string One line
---@param done fun(ok: boolean) Called once: true when Enter went out with `text` in the dialog
function M.answer_no(bufnr, text, done)
  answer(bufnr, M.next_step, text, false, done)
end

---Answer the dialog that asks to approve a plan: Tell Claude what to change, `text`. Claude keeps
---planning with it in the same turn. The field takes a bracketed paste of several lines whole, and
---scrolls to its end.
---@param bufnr integer The Claude terminal
---@param text string
---@param done fun(ok: boolean, asking: boolean) Called once: ok when Enter went out with `text` in the
---dialog; else `asking` says whether the dialog is still on screen, where typed text would pick an option
function M.answer_plan(bufnr, text, done)
  answer(bufnr, M.plan_step, text, true, function(ok)
    local asking = not ok and vim.api.nvim_buf_is_valid(bufnr) and M.shows(screen(bufnr), PLAN_QUESTION)
    done(ok, asking == true)
  end)
end

return M
