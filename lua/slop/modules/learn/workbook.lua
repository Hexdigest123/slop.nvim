local api = vim.api
local keys = require("slop.modules.learn.keys")
local project = require("slop.core.project")
local ns = api.nvim_create_namespace("slop.learn")
local feedback = api.nvim_create_namespace("slop.learn.feedback")
local path = vim.fs.joinpath(vim.fn.stdpath("state"), "slop", "learn.json")
local M = {}
local session
local show, menu, press, check

local function save(s)
  -- A session started with saving off has not read the user's progress.
  if not s.save or not require("slop.config").get("learn").save then
    return
  end
  local ok, err = project.write_json(path, { topic = s.page.id, done = s.done })
  if not ok then
    s.save = false
    vim.notify("Slop learn: could not save progress. " .. tostring(err), vim.log.levels.WARN)
  end
end

local function count(s)
  local n = 0
  for _, page in ipairs(s.book.pages) do
    if s.done[page.id] then
      n = n + 1
    end
  end
  return ("%d of %d done"):format(n, #s.book.pages)
end

local function done(s)
  s.passed = true
  if not s.done[s.page.id] then
    s.done[s.page.id] = true
    save(s)
  end
end

local function move(s, offset)
  local pos = s.pos + offset
  if pos > #s.book.pages then
    return menu(s)
  end
  show(s, math.max(1, pos))
end

local function enter(s)
  if s.rows then
    local pos = s.rows[api.nvim_win_get_cursor(0)[1]]
    if pos then
      show(s, pos)
    end
  else
    local was_done = s.passed
    check(s, true)
    -- Enter can arrive before TextChanged when the last edit is still queued.
    if s.passed and (was_done or s.page.answer) then
      move(s, 1)
    end
  end
end

-- Keep a single buffer. Switch back to native editing and search for the
-- text exercises and index. No global maps or input hooks are installed.
local function bindings(s, mode)
  -- A new course or a setup() between steps can change the keys to capture.
  local options = mode == "keys" and require("slop.config").raw()
  if s.mode == mode and s.bound_book == s.book and s.options == options then
    if mode ~= "keys" or (s.leader == vim.g.mapleader and s.localleader == vim.g.maplocalleader) then
      return
    end
  end
  for _, mapping in ipairs(api.nvim_buf_get_keymap(s.buf, "n")) do
    local lhs = s.maps[mapping.callback]
    if lhs and vim.keycode(lhs) == (mapping.lhsrawalt or mapping.lhsraw) then
      vim.keymap.del("n", lhs, { buffer = s.buf })
    end
  end
  s.mode, s.maps = mode, {}
  s.bound_book, s.options = s.book, options
  local function map(lhs, fn)
    vim.keymap.set("n", lhs, fn, { buffer = s.buf, silent = true, nowait = true })
    s.maps[fn] = lhs
  end
  if mode == "keys" then
    s.leader, s.localleader = vim.g.mapleader, vim.g.maplocalleader
    keys.capture(map, s.book, function(key, lhs)
      press(s, key, lhs)
      return session == s and s.mode == "keys"
    end)
  else
    map("q", M.close)
    map("<CR>", function()
      enter(s)
    end)
    map("m", function()
      if s.rows then
        show(s, s.pos)
      else
        menu(s)
      end
    end)
    if mode == "text" then
      map("R", function()
        show(s, s.pos)
      end)
      map("?", function()
        check(s, true)
      end)
      map("<Left>", function()
        move(s, -1)
      end)
      map("<Right>", function()
        move(s, 1)
      end)
    end
  end
end

local function paint(s, lines, styles, cursor, editable)
  local bo = vim.bo[s.buf]
  bo.modifiable = true
  -- Undo may change a sample, but it must never bring back another lesson.
  local undo = bo.undolevels
  bo.undolevels = -1
  api.nvim_buf_set_lines(s.buf, 0, -1, false, lines)
  bo.undolevels = undo
  bo.modifiable = editable
  api.nvim_buf_clear_namespace(s.buf, ns, 0, -1)
  api.nvim_buf_clear_namespace(s.buf, feedback, 0, -1)
  for row, hl in pairs(styles) do
    api.nvim_buf_set_extmark(s.buf, ns, row - 1, 0, { end_col = #lines[row], hl_group = hl })
  end
  api.nvim_win_set_cursor(0, cursor)
end

menu = function(s)
  bindings(s, "menu")
  -- Keep the controls in view when the list opens far down the page.
  vim.wo[0][0].winbar = "  j/k Move   / Search   Enter Open   m Return   q Quit"
  local lines = { "  Slop learn    /    " .. count(s) }
  local styles = { "Title" }
  local format = #s.book.pages >= 100 and "  %s  %3d   %-16s %s" or "  %s  %2d   %-16s %s"
  local section, current
  s.rows = {}
  for i, p in ipairs(s.book.pages) do
    if section ~= p.section then
      section = p.section
      table.insert(lines, "")
      table.insert(lines, "  " .. section)
      styles[#lines] = "Special"
      s.rows[#lines] = i
    end
    local mark = s.done[p.id] and "✓" or "·"
    table.insert(lines, format:format(mark, i, p.id, p.title))
    s.rows[#lines] = i
    if s.done[p.id] then
      styles[#lines] = "DiagnosticOk"
    end
    if i == s.pos then
      current = #lines
    end
  end
  paint(s, lines, styles, { current, 2 }, false)
end

local function message(s, text, hl)
  api.nvim_buf_clear_namespace(s.buf, feedback, 0, -1)
  local last = api.nvim_buf_line_count(s.buf) - 1
  local row = math.min(s.first - 1, last)
  local sign = s.passed and "✓" or "✗"
  if s.passed and not s.command then
    text = s.pos == #s.book.pages and "Done. Press Enter for the list." or "Done. Press Enter for the next lesson."
    hl = "DiagnosticOk"
  elseif not text and s.pos == 1 and s.book.extra then
    text = "For your own setup, use :Slop learn " .. s.book.extra.id
  end
  api.nvim_buf_set_extmark(s.buf, feedback, row, 0, {
    sign_text = sign,
    sign_hl_group = s.passed and "DiagnosticOk" or "DiagnosticWarn",
  })
  api.nvim_buf_set_extmark(s.buf, feedback, last, 0, {
    virt_lines = {
      { { "" } },
      { { "  " .. (text or "Press ? for a hint."), hl or "Comment" } },
      { { "" } },
      { { "  ? Hint   R Retry   m Lessons   ← Back   → Skip   q Quit", "Comment" } },
    },
  })
end

local function preview(s)
  if s.mode ~= "text" or not s.page.preview then
    return
  end
  local start = s.first - 1
  api.nvim_buf_clear_namespace(s.buf, ns, start, -1)
  for i, line in ipairs(api.nvim_buf_get_lines(s.buf, start, -1, false)) do
    s.page.preview(line, function(from, to, group)
      api.nvim_buf_set_extmark(s.buf, ns, start + i - 1, from, { end_col = to, hl_group = group })
    end)
  end
end

local function exercise(s)
  local p = s.page
  if s.mode == "menu" then
    vim.wo[0][0].winbar = s.winbar
  end
  bindings(s, p.steps and "keys" or "text")
  local lines = {
    ("  Slop learn    /    %s    /    %d of %d"):format(p.section, s.pos, #s.book.pages),
    "  " .. p.title,
    "",
    "  " .. p.note,
    "",
  }
  local styles = { [1] = "Comment", [2] = "Title" }
  local function add(line, hl)
    table.insert(lines, line)
    styles[#lines] = hl
  end
  local col, row = 0, 1
  if p.steps then
    local step = p.steps[s.step]
    local seq, off = keys.resolve(step[1])
    -- Only a literal command step waits for Enter. A mapping or the
    -- user's leader can start with a colon, too.
    s.expected_command = step[1]:sub(1, 1) == ":" and seq or nil
    s.expected = seq and not s.expected_command and vim.keycode(seq) or ""
    s.typed, s.command = "", nil
    if s.expected_command then
      s.hint = "Press  " .. s.expected_command .. "  Enter"
    elseif seq then
      s.hint = "Press  " .. keys.label(seq)
    else
      -- A configured key with no default can disappear during a lesson.
      s.hint = "No key assigned. Press → to skip."
    end
    add(("  %d/%d  %s"):format(s.step, #p.steps, step[2]), "Special")
    add(seq and step[4] and "  Try from memory. Press ? for the keys." or "  " .. s.hint, "Identifier")
    add("")
    add(off and "  Practice only. This action is off." or "  Practice only. No command runs.", "Comment")
    s.first = #lines + 1
    local result = p.steps[s.passed and s.step or s.step - 1]
    for _, line in ipairs(vim.split(result and result[3] or "Ready", "\n", { plain = true })) do
      add("  " .. line, "String")
    end
    col = 2
  else
    add("  " .. p.goal, "Special")
    add(p.row and "  Move to a line. Press Enter to check." or "  Edit the sample. Press Esc when done.", "Comment")
    add("")
    s.first = #lines + 1
    for i, line in ipairs(vim.split(p.sample, "\n", { plain = true })) do
      local at = line:find("|", 1, true)
      if at then
        row, col = i, at - 1
        line = line:sub(1, at - 1) .. line:sub(at + 1)
      end
      add(line)
    end
    s.hint = p.hint
  end
  paint(s, lines, styles, { s.first + row - 1, col }, p.answer ~= nil)
  preview(s)
  message(s, p.steps and "Stay in Normal mode. Type the keys here." or nil)
end

show = function(s, pos)
  s.page, s.pos, s.step = s.book.pages[pos], pos, 1
  s.passed, s.rows, s.command = false, nil, nil
  exercise(s)
  save(s)
end

check = function(s, hint)
  if s.mode ~= "text" then
    return
  end
  local p = s.page
  local correct
  if p.row then
    correct = api.nvim_win_get_cursor(0)[1] == s.first + p.row - 1
  else
    local lines = api.nvim_buf_get_lines(s.buf, s.first - 1, -1, false)
    correct = table.concat(lines, "\n") == p.answer
  end
  if correct then
    done(s)
  else
    s.passed = false
  end
  message(s, hint and s.hint or nil, hint and "DiagnosticHint" or nil)
end

local function advance(s)
  if s.step == #s.page.steps then
    done(s)
  else
    s.step = s.step + 1
  end
  exercise(s)
end

-- Even a mistyped command stays in the example. Allow only tutorial navigation.
local function command(s, key, lhs)
  if lhs == "<CR>" then
    local input = s.command
    s.command = nil
    if not s.passed and input == s.expected_command then
      return advance(s)
    elseif input == ":q" or input == ":q!" then
      return M.close()
    elseif input == ":Slop learn" or input == ":Slop learn open" then
      return show(s, s.pos)
    elseif vim.startswith(input, ":Slop learn ") then
      local topic = input:sub(#":Slop learn " + 1):gsub("^open ", "")
      return M.open(topic)
    end
    return message(s, "Try again. " .. s.hint, "DiagnosticWarn")
  elseif lhs == "<Esc>" or lhs == "<C-C>" or lhs == "<BS>" and #s.command == 1 then
    s.command = nil
  elseif lhs == "<BS>" then
    s.command = s.command:gsub(".[\128-\191]*$", "")
  elseif #key == 1 and key:match("[ -~]") then
    s.command = s.command .. key
  elseif lhs:byte() >= 0xc2 then
    s.command = s.command .. lhs
  end
  message(s, s.command or s.hint, "Identifier")
end

press = function(s, key, lhs)
  -- Bind each arrow only once. It may also be part of a practice mapping.
  if lhs == "<Left>" or lhs == "<Right>" then
    if s.passed or s.command or not vim.startswith(s.expected, s.typed .. key) then
      return move(s, lhs == "<Left>" and -1 or 1)
    end
  end
  if s.command then
    return command(s, key, lhs)
  end
  if s.typed == "" and key == ":" and (s.passed or not vim.startswith(s.expected, key)) then
    s.command = ":"
    return message(s, ":", "Identifier")
  end
  -- A configured mapping may start with a navigation key.
  if s.typed == "" and (s.passed or not vim.startswith(s.expected, key)) then
    if key == "q" then
      return M.close()
    elseif key == "m" then
      return menu(s)
    elseif key == "R" then
      return show(s, s.pos)
    elseif key == "?" then
      return message(s, s.hint, "DiagnosticHint")
    end
  end
  if s.passed then
    if lhs == "<CR>" then
      move(s, 1)
    end
    return
  end
  local next_input = s.typed .. key
  if next_input == s.expected then
    return advance(s)
  elseif vim.startswith(s.expected, next_input) then
    s.typed = next_input
    return message(s, "Keys: " .. keys.label(keys.keytrans(s.typed)), "Identifier")
  end
  s.typed = ""
  message(s, "Try again. " .. s.hint, "DiagnosticWarn")
end

local function start(save_progress)
  local state = save_progress and project.read_json(path)
  state = type(state) == "table" and state or {}
  vim.cmd.tabnew()
  local buf = api.nvim_get_current_buf()
  local s = { buf = buf, save = save_progress, maps = {}, done = {}, last = state.topic }
  for id, value in pairs(type(state.done) == "table" and state.done or {}) do
    if type(id) == "string" and value == true then
      s.done[id] = true
    end
  end
  session = s
  local bo, wo = vim.bo[buf], vim.wo
  bo.buftype, bo.bufhidden, bo.buflisted = "nofile", "wipe", false
  bo.swapfile, bo.undofile, bo.modeline = false, false, false
  vim.b[buf].slop_complete = false
  api.nvim_buf_set_name(buf, "slop://learn")
  bo.filetype = "slop-learn"
  s.winbar = vim.wo[0][0].winbar
  wo.number, wo.relativenumber, wo.signcolumn = false, false, "yes"
  wo.wrap, wo.linebreak, wo.foldenable, wo.scrolloff = true, true, false, 0
  local group = api.nvim_create_augroup("slop.learn", { clear = true })
  api.nvim_create_autocmd({ "TextChanged", "TextChangedI", "InsertLeave" }, {
    group = group,
    buffer = buf,
    callback = function(ev)
      if s.mode == "text" and s.page.answer then
        preview(s)
        if ev.event ~= "TextChangedI" then
          check(s, false)
        end
      end
    end,
  })
  api.nvim_create_autocmd("BufWipeout", {
    group = group,
    buffer = buf,
    callback = function()
      if session == s then
        session = nil
      end
    end,
  })
  return s
end

function M.open(topic)
  local book = require("slop.modules.learn.book").build()
  if topic and topic ~= "list" and topic ~= "reset" and not book.index[topic] then
    return vim.notify("Unknown lesson. Try :Slop learn list", vim.log.levels.WARN)
  end
  local s = session
  if s then
    local win = vim.fn.win_findbuf(s.buf)[1]
    if win then
      api.nvim_set_current_win(win)
      if not topic then
        return s.buf
      end
    else
      M.close()
      s = nil
    end
  end
  s = s or start(require("slop.config").get("learn").save)
  s.book = book
  if topic == "reset" then
    s.done, topic = {}, "start"
  end
  s.pos = book.index[topic] or book.index[s.page and s.page.id or s.last] or 1
  s.page = book.pages[s.pos]
  if topic == "list" then
    menu(s)
  else
    show(s, s.pos)
  end
  return s.buf
end

function M.close()
  local s = session
  session = nil
  if s and api.nvim_buf_is_valid(s.buf) and vim.bo[s.buf].buftype == "nofile" then
    api.nvim_buf_delete(s.buf, { force = true })
  end
end

return M
