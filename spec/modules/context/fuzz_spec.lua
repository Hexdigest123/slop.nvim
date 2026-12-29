local api = vim.api
local openers = { { "local function f", "" }, { "if test", " then" }, { "while ready", " do" } }
local blocks = {
  { "if ok then", "end" },
  { "for i = 1, 3 do", "end" },
  { "while ready do", "end" },
  { "do if ok then", "end end" },
  { "local t = { run = function()", "end }", #"local t = " },
}

-- Record each header's rows and jump column as we write it, independently of the parser.
local function source(rand, i)
  local n, opener = rand(2, 8), openers[rand(#openers)]
  local lines, ends = { opener[1] .. i .. "(a," }, { "end" }
  local headers = { { row = 0, col = 0, rows = n } }
  for j = 2, n - 1 do
    lines[j] = "  b" .. j .. ","
  end
  lines[n] = "  z)" .. opener[2]
  if rand(3) == 1 then
    -- The signature and the first statement share a line. Pin it only once.
    headers[1].rows = n - 1
    headers[2] = { row = n - 1, col = #lines[n] + 1, rows = 1 }
    lines[n] = lines[n] .. " if a then"
    ends[2] = "end"
  end
  for j = 1, rand(0, 5) do
    local block, pad = blocks[rand(#blocks)], ("  "):rep(j)
    headers[#headers + 1] = { row = #lines, col = #pad + (block[3] or 0), rows = 1 }
    lines[#lines + 1], ends[#ends + 1] = pad .. block[1], pad .. block[2]
  end
  local height = #lines
  local body = rand(2) == 1 and "    print(a)   " or "    -- comment"
  for _ = 1, 20 do
    lines[#lines + 1] = body
  end
  return vim.list_extend(lines, vim.fn.reverse(ends)), headers, height
end

it("pins and jumps to the generated Lua headers across edits, buffer switches and scrolling", function()
  local context = require("slop.modules.context")
  local cfg = vim.deepcopy(context.defaults)
  context.setup(cfg)
  local win = api.nvim_get_current_win()
  local bufs = { api.nvim_get_current_buf(), api.nvim_create_buf(true, false) }
  for _, buf in ipairs(bufs) do
    vim.bo[buf].filetype = "lua"
  end

  require("fuzz").check(3139, 100, function(rand, i)
    local lines, headers, height = source(rand, i)
    local buf = bufs[rand(#bufs)]
    api.nvim_win_set_buf(win, buf)
    api.nvim_buf_set_lines(buf, 0, -1, false, lines)
    vim.wo.number, vim.wo.relativenumber = true, rand(2) == 1
    cfg.mode = rand(2) == 1 and "cursor" or "topline"
    cfg.trim_scope = rand(2) == 1 and "inner" or "outer"
    cfg.separator = rand(2) == 1 and "─" or false

    -- Scroll into a contiguous run of headers with room for all, or past them
    -- with one row per scope and a budget constrained by the cursor and separator.
    local top, cursor, count
    if rand(2) == 1 then
      cfg.max_lines, cfg.multiline_threshold = 0, 20
      top = rand(1, height + 1)
      cursor, count = top + height + 1, top == 1 and 0 or #headers
    else
      cfg.max_lines, cfg.multiline_threshold = rand(1, 6), 1
      headers[1].rows = 1
      top = height + rand(1, 4)
      cursor = top + rand(0, 9)
      local room = math.max(0, cursor - top - (cfg.separator and 1 or 0))
      count = math.min(#headers, cfg.max_lines, room)
    end
    local col = rand(0, #lines[cursor] - 1)
    vim.fn.winrestview({ topline = top, lnum = cursor, col = col })
    context.api.refresh()
    assert.equal(top, vim.fn.line("w0"))
    assert.same({ cursor, col }, api.nvim_win_get_cursor(win))
    local first = cfg.trim_scope == "inner" and 1 or #headers - count + 1
    local expected = vim.list_slice(headers, first, first + count - 1)
    assert.same(expected, context.api.contexts())
    local st = require("slop.modules.context.render")._state.wins[win]
    if count == 0 then
      assert.falsy(st and (st.fwin or st.gwin))
    else
      local text, numbers = {}, {}
      for _, g in ipairs(expected) do
        for lnum = g.row + 1, g.row + g.rows do
          text[#text + 1] = lines[lnum]
          numbers[#numbers + 1] = tostring(vim.wo.relativenumber and cursor - lnum or lnum)
        end
      end
      assert.same(text, api.nvim_buf_get_lines(st.buf, 0, -1, false))
      assert.same(numbers, vim.tbl_map(vim.trim, api.nvim_buf_get_lines(st.gbuf, 0, -1, false)))
    end
    local depth = rand(#headers)
    local target = headers[#headers - depth + 1]
    assert.is_true(context.api.go_to_context(depth))
    assert.same({ target.row + 1, target.col }, api.nvim_win_get_cursor(win))
  end)
  context.teardown()
end)

it("trims nested C headers while scrolling and jumping in resized splits", function()
  local context = require("slop.modules.context")
  local render = require("slop.modules.context.render")
  local cfg = vim.deepcopy(context.defaults)
  context.setup(cfg)
  local wins = { api.nvim_get_current_win() }
  vim.bo.filetype = "c"
  vim.wo.wrap = false
  vim.cmd("vsplit")
  wins[2] = api.nvim_get_current_win()
  require("fuzz").check(21191, 60, function(rand)
    local k = rand(2)
    local win, other = wins[k], wins[3 - k]
    api.nvim_set_current_win(win)
    api.nvim_win_set_config(win, { width = rand(22, 50) })
    cfg.mode = rand(2) == 1 and "cursor" or "topline"
    cfg.trim_scope = rand(2) == 1 and "outer" or "inner"
    cfg.separator = rand(2) == 1 and "─" or false
    cfg.max_lines = rand(2, 6)
    cfg.multiline_threshold = rand(cfg.max_lines, 8)

    local lines = vim.fn["repeat"]({ "__attribute__((hot))" }, rand(0, 3))
    local pad = rand(2) == 1 and "   " or "\t"
    local outer = { row = #lines, col = #pad, rows = cfg.max_lines }
    lines[#lines + 1] = pad .. "int f(int x,"
    for j = 3, rand(cfg.max_lines, 8) do
      lines[#lines + 1] = "    int y" .. j .. ","
    end
    lines[#lines + 1] = "    int z) {"
    vim.list_extend(lines, vim.fn["repeat"]({ "  work();" }, cfg.max_lines))
    local inner = { row = #lines, col = 2, rows = 2 }
    vim.list_extend(lines, { "  if (x &&", "      z) {" })
    vim.list_extend(lines, vim.fn["repeat"]({ "    work();" }, 25))
    vim.list_extend(lines, { "  }", "}" })
    api.nvim_buf_set_lines(0, 0, -1, false, lines)

    -- If dropping the signature would expose the `if` again, it cannot replace the signature.
    local cursor = inner.row + 11
    for _, gap in ipairs({ rand(1, cfg.max_lines - 1), -3 }) do
      vim.fn.winrestview({ topline = inner.row + 1 - gap, lnum = cursor, col = 4 })
      context.api.refresh()
      assert.same({}, context.api.contexts(other))
      local expected = (gap > 0 or cfg.trim_scope == "inner") and outer or inner
      assert.same({ expected }, context.api.contexts())
      local float = api.nvim_win_get_config(render._state.wins[win].fwin)
      assert.equal(win, float.win)
      assert.equal(api.nvim_win_get_width(win), float.col + float.width)
    end
    assert.is_true(context.api.go_to_context())
    assert.same({ inner.row + 1, inner.col }, api.nvim_win_get_cursor(win))
    assert.is_true(context.api.go_to_context())
    assert.same({ outer.row + 1, outer.col }, api.nvim_win_get_cursor(win))
    assert.is_false(context.api.go_to_context())
    vim.cmd("normal! ``")
    assert.same({ inner.row + 1, inner.col }, api.nvim_win_get_cursor(win))
  end)
  context.teardown()
  api.nvim_win_close(wins[2], true)
end)
