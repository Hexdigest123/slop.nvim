--- An answer is plain Markdown. Only literal, existing project files can become jump targets.
local M = {}
local api = vim.api
local scratch = require("slop.core.ui.scratch")
local tools = require("slop.modules.ask.tools")
local ns = require("slop.core.util").ns("ask")
local log = require("slop.core.log").scope("ask")
local answer

local function references(root, lines, row_offset)
  local refs = {}
  for row, line in ipairs(lines) do
    local offset = 1
    while #refs < 100 do
      local a, b, lnum = line:find(":(%d+)", offset)
      if not a then
        break
      end
      local col = line:match("^:(%d+)", b + 1)
      if col then
        b = b + #col + 1
      end
      local prefix = line:sub(offset, a - 1)
      -- Backticks delimit filenames containing spaces. Also accept an unquoted path in prose.
      local rel = line:sub(b + 1, b + 1) == "`" and prefix:match("`([^`]+)$") or prefix:match("([^%s`'\"%(%)*<>|]+)$")
      lnum, col = tonumber(lnum), tonumber(col) or 1
      if rel and lnum > 0 and lnum < 2 ^ 31 and col > 0 and col < 2 ^ 31 and tools.path(root, rel) then
        refs[#refs + 1] = { rel = rel, lnum = lnum, col = col, row = row_offset + row, first = a - #rel - 1, last = b }
      end
      offset = b + 1
    end
  end
  return refs
end

local function split(text)
  return vim.split(text:gsub("\r\n", "\n"), "\n", { plain = true })
end

local function add_question(lines, question)
  for _, line in ipairs(split(question)) do
    lines[#lines + 1] = "> " .. line
  end
  lines[#lines + 1] = ""
end

function M.open(origin, question)
  local question_row = 1
  if origin then
    answer = { origin = origin, refs = {}, prefix = {} }
    -- Keep a single answer at the top. On follow-up, quote the questions and link only the answers.
    if #origin.history > 0 then
      for _, turn in ipairs(origin.history) do
        add_question(answer.prefix, turn.question)
        local lines = split(turn.answer)
        vim.list_extend(answer.refs, references(origin.root, lines, #answer.prefix))
        vim.list_extend(answer.prefix, lines)
        answer.prefix[#answer.prefix + 1] = ""
      end
      question_row = #answer.prefix + 1
      add_question(answer.prefix, question)
    end
  elseif not answer or not scratch.find("ask") then
    return log.notify("No answer yet", vim.log.levels.INFO)
  end
  local buf = scratch.open("ask", {
    layout = "split",
    size = 0.4,
    filetype = "markdown",
    enter = true,
    bo = { modeline = false },
    wo = { wrap = true, linebreak = true, conceallevel = 0, number = false, relativenumber = false },
  })
  answer.buf = buf
  require("slop.core.keymaps").apply_buf("ask", buf)
  if origin then
    local keys = require("slop.config").get("ask").keymaps
    local hints = { " Slop Ask" }
    for _, action in ipairs({ "followup", "jump", "next", "quickfix", "close" }) do
      if keys[action] and keys[action] ~= "" then
        local label = action == "followup" and "follow-up" or action
        hints[#hints + 1] = keys[action]:gsub("%%", "%%%%") .. " " .. label
      end
    end
    scratch.set_winbar(buf, table.concat(hints, "  ·  "))
    M.show("Searching the project…")
    -- Leave room below the cursor for the answer, even after a long exchange.
    vim.fn.winrestview({ topline = question_row, lnum = #answer.prefix + 1, col = 0 })
  end
  return buf
end

function M.origin(anywhere)
  if answer and (anywhere or api.nvim_get_current_buf() == answer.buf) and scratch.find("ask") == answer.buf then
    return answer.origin
  end
end

function M.show(text, final)
  if not answer or not api.nvim_buf_is_loaded(answer.buf) then
    return
  end
  local lines = split(text)
  api.nvim_buf_clear_namespace(answer.buf, ns, 0, -1)
  scratch.set_lines(answer.buf, vim.list_extend(vim.list_slice(answer.prefix), lines))
  if final then
    vim.list_extend(answer.refs, references(answer.origin.root, lines, #answer.prefix))
  end
  for _, r in ipairs(answer.refs) do
    api.nvim_buf_set_extmark(answer.buf, ns, r.row - 1, r.first, { end_col = r.last, hl_group = "SlopAskReference" })
  end
end

function M.move(dir)
  if not answer or #answer.refs == 0 then
    return
  end
  local pos = api.nvim_win_get_cursor(0)
  local refs = answer.refs
  local target = dir == 1 and refs[1] or refs[#refs]
  for i = 1, #refs do
    local r = refs[dir == 1 and i or #refs - i + 1]
    if dir * (r.row - pos[1]) > 0 or (r.row == pos[1] and dir * (r.first - pos[2]) > 0) then
      target = r
      break
    end
  end
  api.nvim_win_set_cursor(0, { target.row, target.first })
end

function M.jump()
  if not answer then
    return
  end
  local pos = api.nvim_win_get_cursor(0)
  local ref
  for _, r in ipairs(answer.refs) do
    if r.row == pos[1] then
      ref = ref or r
      if pos[2] >= r.first and pos[2] < r.last then
        ref = r
        break
      end
    end
  end
  local origin = answer.origin
  local path = ref and tools.path(origin.root, ref.rel)
  if not path then
    return log.notify("No valid project reference on this line", vim.log.levels.WARN)
  end
  local ok, err = pcall(function()
    if
      api.nvim_win_is_valid(origin.win)
      and api.nvim_win_get_tabpage(origin.win) == api.nvim_get_current_tabpage()
      and api.nvim_win_get_buf(origin.win) ~= answer.buf
    then
      api.nvim_set_current_win(origin.win)
    else
      vim.cmd("aboveleft split")
      origin.win = api.nvim_get_current_win()
    end
    vim.cmd("normal! m'")
    if api.nvim_buf_get_name(0) ~= path then
      vim.cmd.edit({ args = { path }, magic = { file = false, bar = false } })
    end
    api.nvim_win_set_cursor(0, { ref.lnum, ref.col - 1 })
    vim.cmd("normal! zv")
  end)
  if not ok then
    log.notify("Could not jump to the reference: " .. tostring(err), vim.log.levels.WARN)
  end
end

function M.quickfix()
  local items, seen = {}, {}
  for _, r in ipairs(answer and answer.refs or {}) do
    local path = tools.path(answer.origin.root, r.rel)
    local key = ("%s:%d:%d"):format(r.rel, r.lnum, r.col)
    if path and not seen[key] then
      seen[key] = true
      items[#items + 1] = { filename = path, lnum = r.lnum, col = r.col, text = key }
    end
  end
  if #items == 0 then
    return log.notify("No valid project references", vim.log.levels.INFO)
  end
  vim.fn.setqflist({}, " ", { title = "Slop Ask", items = items })
  vim.cmd.copen()
end

function M.close()
  scratch.close("ask")
end

function M.reset()
  answer = nil
  scratch.delete("ask")
end

return M
