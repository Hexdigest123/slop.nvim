--- An answer is plain Markdown. Only literal, existing project files and commits that git listed can become
--- jump targets.
local M = {}
local api = vim.api
local scratch = require("slop.core.ui.scratch")
local tools = require("slop.modules.ask.tools")
local ns = require("slop.core.util").ns("ask")
local log = require("slop.core.log").scope("ask")
local answer, last

local function reference_path(origin, rel)
  if origin.source_only and vim.fs.joinpath(origin.root, (rel:gsub("^%./", ""))) ~= origin.path then
    return
  end
  return tools.path(origin.root, rel)
end

local function location(line, offset, quoted)
  while true do
    local a, b, lnum = line:find("[:#]L?%s*(%d+)", offset)
    if not a then
      return
    end
    local _, ticks = line:sub(offset, a - 1):gsub("`", "")
    if ticks % 2 == 1 then
      quoted = not quoted
    end
    local hash = line:sub(a, a) == "#"
    if not hash or line:sub(a + 1, a + 1) == "L" then
      local col = line:match("^:(%d+)", b + 1)
      if col then
        b = b + #col + 1
      end
      -- Consume a whole range as one reference to its first position.
      local tail = line:match("^%-L?%d+:%d+", b + 1) or line:match("^%-L?%d+", b + 1)
      b = b + (tail and #tail or 0)
      -- In issue#L2.lua:7 the hash belongs to the filename, even if a file
      -- called issue exists. Backticks allow spaces and commas in that name.
      local more = quoted and "^[^`:#]*`?[:#]L?%s*%d" or "^[^%s`,:#]*[:#]L?%s*%d"
      if not hash or not line:find(more, b + 1) then
        return a, b, lnum, col, quoted
      end
    end
    offset = b + 1
  end
end

local function references(origin, lines, row_offset)
  local refs = {}
  for row, line in ipairs(lines) do
    local offset, quoted = 1, false
    while #refs < 100 do
      local a, b, lnum, col, inside = location(line, offset, quoted)
      if not a then
        break
      end
      quoted = inside == true
      local prefix = line:sub(offset, a - 1)
      -- Accept `path:line`, `path`:line, path#Lline and the first location
      -- of a range. Every spelling still goes through the literal path checks.
      local rel = prefix:match("`([^`]+)`$")
      local first = rel and a - #rel - 2
      if not rel and line:sub(b + 1, b + 1) == "`" then
        rel = prefix:match("`([^`]+)$")
      end
      if not rel then
        rel = prefix:match("([^%s`'\"%(%)*<>|,]+)$")
        if rel and rel:sub(1, 1) == "[" and line:sub(b + 1, b + 1) == "]" then
          rel = rel:sub(2)
        end
      end
      lnum, col = tonumber(lnum), tonumber(col) or 1
      if rel and lnum > 0 and lnum < 2 ^ 31 and col > 0 and col < 2 ^ 31 and reference_path(origin, rel) then
        refs[#refs + 1] =
          { rel = rel, lnum = lnum, col = col, row = row_offset + row, first = first or a - #rel - 1, last = b }
      end
      offset = b + 1
    end
    offset = 1
    while origin.commits and #refs < 100 do
      local a, b = line:find("%f[%w]%x%x%x%x+%f[^%w]", offset)
      if not a then
        break
      end
      local commit = origin.commits[line:sub(a, b)]
      if commit then
        refs[#refs + 1] = { commit = commit, row = row_offset + row, first = a - 1, last = b }
      end
      offset = b + 1
    end
  end
  table.sort(refs, function(a, b)
    if a.row ~= b.row then
      return a.row < b.row
    end
    return a.first < b.first
  end)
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

-- A preview never takes ownership of an existing conversation's selection.
function M.release(origin)
  if not (answer and answer.origin == origin) and not (last and last.origin == origin) then
    tools.untrack_selection(origin)
  end
end

function M.open(origin, question)
  local question_row = 1
  local restore
  if origin then
    local old = answer
    answer = { origin = origin, refs = {}, prefix = {} }
    if old then
      M.release(old.origin)
    end
    -- Keep a single answer at the top. On follow-up, quote the questions and link only the answers.
    if #origin.history > 0 then
      for _, turn in ipairs(origin.history) do
        add_question(answer.prefix, turn.question)
        local lines = split(turn.answer)
        vim.list_extend(answer.refs, references(origin, lines, #answer.prefix))
        vim.list_extend(answer.prefix, lines)
        answer.prefix[#answer.prefix + 1] = ""
      end
      question_row = #answer.prefix + 1
      add_question(answer.prefix, question)
    end
  elseif not answer or not scratch.find("ask") then
    return log.notify("No answer yet", vim.log.levels.INFO)
  elseif answer.failed and last and last.origin ~= answer.origin then
    local failed = answer
    answer = last
    M.release(failed.origin)
    restore = true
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
    local first = #origin.history == 0
    M.show(first and origin.changes and "Reading the history of these lines…" or "Searching the project…")
    -- Leave room below the cursor for the answer, even after a long exchange.
    vim.fn.winrestview({ topline = question_row, lnum = #answer.prefix + 1, col = 0 })
  elseif restore then
    local history = answer.origin.history
    M.show(history[#history].answer)
    api.nvim_win_set_cursor(0, { #answer.prefix + 1, 0 })
  end
  return buf
end

function M.origin(anywhere)
  if answer and (anywhere or api.nvim_get_current_buf() == answer.buf) and scratch.find("ask") == answer.buf then
    -- Only :Slop ask open explicitly restores the previous completed thread.
    return answer.origin
  end
end

function M.completed()
  return answer and answer == last
end

function M.failed(question, message, partial)
  if not answer then
    return
  end
  answer.failed = true
  if #answer.origin.history == 0 then
    add_question(answer.prefix, question)
  end
  if last and last.origin ~= answer.origin then
    message = message .. "\nUse :Slop ask open to recover the last completed answer."
  end
  if partial and partial:find("%S") then
    message = "**Partial answer (incomplete)**\n\n" .. partial .. "\n\n" .. message
  end
  M.show(message)
end

function M.show(text, final)
  if not answer or not api.nvim_buf_is_loaded(answer.buf) then
    return
  end
  local lines = split(text)
  api.nvim_buf_clear_namespace(answer.buf, ns, 0, -1)
  scratch.set_lines(answer.buf, vim.list_extend(vim.list_slice(answer.prefix), lines))
  if final then
    local old = last
    last = answer
    if old then
      M.release(old.origin)
    end
    vim.list_extend(answer.refs, references(answer.origin, lines, #answer.prefix))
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
  if ref and ref.commit then
    return require("slop.modules.ask.changes").show(ref.commit)
  end
  local origin = answer.origin
  local path = ref and reference_path(origin, ref.rel)
  if not path then
    return log.notify("No valid project reference on this line", vim.log.levels.WARN)
  end
  local ok, err = pcall(function()
    if
      api.nvim_win_is_valid(origin.win)
      and api.nvim_win_get_tabpage(origin.win) == api.nvim_get_current_tabpage()
      and api.nvim_win_get_buf(origin.win) ~= answer.buf
      and vim.bo[api.nvim_win_get_buf(origin.win)].buftype == ""
      and not vim.wo[origin.win].winfixbuf
      and api.nvim_win_get_config(origin.win).relative == ""
    then
      api.nvim_set_current_win(origin.win)
    else
      local focused, why = require("slop.core.util").focus_file_window()
      if not focused then
        return log.notify("No file window available: " .. why, vim.log.levels.WARN)
      end
      origin.win = api.nvim_get_current_win()
    end
    vim.cmd("normal! m'")
    if api.nvim_buf_get_name(0) ~= path then
      vim.cmd.edit({ args = { path }, mods = { hide = true }, magic = { file = false, bar = false } })
    end
    local line = api.nvim_buf_get_lines(0, ref.lnum - 1, ref.lnum, false)[1]
    if not line or ref.col > math.max(1, #line) then
      return log.notify(
        ("Citation %s:%d:%d is outside the file."):format(ref.rel, ref.lnum, ref.col),
        vim.log.levels.WARN
      )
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
    local path = r.rel and reference_path(answer.origin, r.rel)
    local key = path and ("%s:%d:%d"):format(path, r.lnum, r.col)
    if path and not seen[key] then
      seen[key] = true
      local text = ("%s:%d:%d"):format(r.rel, r.lnum, r.col)
      items[#items + 1] = { filename = path, lnum = r.lnum, col = r.col, text = text }
    end
  end
  if #items == 0 then
    return log.notify("No valid project references", vim.log.levels.INFO)
  end
  vim.fn.setqflist({}, " ", { title = "Slop Ask", items = items })
  answer.quickfix_id = vim.fn.getqflist({ id = 0 }).id
  vim.cmd.copen()
end

function M.owns_quickfix(origin)
  return answer
    and answer.origin == origin
    and answer.quickfix_id
    and vim.bo.buftype == "quickfix"
    and vim.fn.getwininfo(api.nvim_get_current_win())[1].loclist == 0
    and vim.fn.getqflist({ id = 0 }).id == answer.quickfix_id
end

function M.close()
  scratch.close("ask")
end

local preview_name = "ask/preview"

function M.preview(confirm, cancel, closed)
  local buf = scratch.open(preview_name, {
    layout = "split",
    size = 0.5,
    filetype = "text",
    enter = true,
    bo = { modeline = false, bufhidden = "wipe" },
    wo = {
      wrap = true,
      linebreak = true,
      conceallevel = 0,
      foldenable = false,
      number = false,
      relativenumber = false,
    },
    winbar = " Slop Ask preview  ·  q cancel",
  })
  scratch.set_lines(buf, { "Gathering context…" })
  vim.keymap.set("n", "<CR>", confirm, { buffer = buf, desc = "Send reviewed Ask question" })
  vim.keymap.set("n", "q", cancel, { buffer = buf, desc = "Cancel Ask preview" })
  vim.keymap.set("n", "<C-c>", cancel, { buffer = buf, desc = "Cancel Ask preview" })
  api.nvim_create_autocmd("BufUnload", { buffer = buf, once = true, callback = closed })
  return buf
end

function M.review(buf, provider, system, messages)
  local lines = {
    not provider and "Local preview only. AI provider is undefined. Run :Slop health to configure one."
      or provider == "acp" and "ACP: the agent may inspect additional files after confirmation."
      or "API request",
    "",
    "System:",
    system,
  }
  for _, message in ipairs(messages) do
    vim.list_extend(lines, { "", message.role .. ":", message.content })
  end
  scratch.set_lines(buf, lines)
  scratch.set_winbar(
    buf,
    provider and " Slop Ask preview  ·  <CR> send  ·  q cancel" or " Slop Ask preview  ·  q close"
  )
  return api.nvim_buf_get_changedtick(buf)
end

function M.close_preview(buf)
  if buf and scratch.find(preview_name) == buf then
    scratch.delete(preview_name)
  end
end

-- Hiding keeps the conversation; deleting the buffer also discards its backup and marks.
function M.forget(buf)
  if not answer or (buf and answer.buf ~= buf) then
    return
  end
  tools.untrack_selection(answer.origin)
  if last then
    tools.untrack_selection(last.origin)
  end
  answer, last = nil, nil
end

function M.reset()
  M.forget()
  scratch.delete("ask")
end

return M
