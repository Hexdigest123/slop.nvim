local fuzz = require("fuzz")
local todo = require("slop.modules.todo")
local keywords = require("slop.modules.todo.keywords")
local render = require("slop.modules.todo.render")
local search = require("slop.modules.todo.search")
local utf8 = require("slop.core.util").utf8

describe("todo", function()
  local buf, words
  before_each(function()
    buf = vim.api.nvim_get_current_buf()
    local cfg = vim.deepcopy(todo.defaults)
    cfg.signs = false
    cfg.keywords.DO_2 = { alt = { "Later" } }
    todo.setup(cfg)
    words = todo.api.keywords().by_word
  end)
  after_each(todo.teardown)

  it("agrees on keywords, authors and byte ranges in grep records and edited comments", function()
    vim.bo[buf].commentstring, vim.bo[buf].comments = "-- %s", ""
    -- Fragments end in punctuation, so even adjacent fragments have a word boundary.
    local tokens = {
      { "TODO:", "TODO", "TODO" },
      { "FIXME(A B)", "FIXME", "FIX", "A B" },
      { "BUG(李):", "BUG", "FIX", "李" },
      { "DO_2():", "DO_2", "DO_2", "" },
      { "Later:", "Later", "DO_2" },
      { "xTODO:" },
      { "_FIX:" },
      { "9BUG:" },
      { "later:" },
      { "TODO :" },
      { "FIXES:" },
    }
    local gaps = { "", " ", "é", "🌿", "\t", " 文 " }
    fuzz.check(51791, 100, function(rand, i)
      local line, expected = "--", {}
      for _ = 1, rand(1, 8) do
        local text, word, group, author = unpack(tokens[rand(#tokens)])
        line = line .. gaps[rand(#gaps)]
        if word then
          expected[#expected + 1] = { col = #line, stop = #line + #text, word = word, group = group, author = author }
        end
        line = line .. text
      end
      line = line .. gaps[rand(#gaps)] .. "TODO(unclosed"
      local hits = keywords.match(line, words)
      local sep = rand(2) == 1 and ":" or "\0"
      local results = search.parse("./x\0" .. i .. sep .. line .. "\r\n", "/project", words)
      assert.equal(#expected, #hits, line)
      assert.equal(#expected, #results, line)
      for j, e in ipairs(expected) do
        local m, r = hits[j], results[j]
        local fields = { e.word, e.group, vim.trim(line:sub(e.stop + 1)), e.author }
        assert.same({ e.col, e.col + #e.word, e.stop }, { m.col, m.kw_end, m.end_col }, line)
        assert.same({ i, e.col + 1, line }, { r.lnum, r.col, r.line }, line)
        assert.same(fields, { m.keyword, m.group.name, m.message, m.author }, line)
        assert.same(fields, { r.keyword, r.group, r.message, r.author }, line)
      end

      vim.api.nvim_buf_set_lines(buf, 0, -1, false, { line })
      local last, badges = 0, 0
      for _, item in ipairs(render.items(buf, 0, 0)[0] or {}) do
        assert.truthy(last <= item.col and item.col < item.end_col and item.end_col <= #line, line)
        local text = line:sub(item.col + 1, item.end_col)
        assert.equal(text, utf8(text), line)
        if item.badge then
          badges = badges + 1
          local e = expected[badges]
          assert.truthy(item.col <= e.col and item.end_col >= e.stop, line)
          assert.equal(words[e.word].hl, item.hl, line)
          assert.falsy(text:find("\t"), line)
        end
        last = item.end_col
      end
      assert.equal(#expected, badges, line)
    end)
  end)

  it("respects the 100-line block look-back in any draw order after moving the opener", function()
    vim.bo[buf].commentstring, vim.bo[buf].comments = "/* %s */", ""
    local lines = {}
    for i = 1, 120 do
      lines[i] = "  TODO: 文"
    end
    vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
    local opener = 0
    fuzz.check(41771, 24, function(rand)
      vim.api.nvim_buf_set_lines(buf, opener, opener + 1, false, { "  TODO: 文" })
      opener = rand(0, 15)
      vim.api.nvim_buf_set_lines(buf, opener, opener + 1, false, { "/*" })
      local order = { 98, 99, 100, 101, 102, 103 }
      while #order > 0 do
        local row = opener + table.remove(order, rand(#order))
        assert.equal(row <= opener + 100, render.items(buf, row, row)[row] ~= nil, "row " .. row)
      end
      assert.same({ opener + 100, 2 }, render.find(buf, { 119, 0 }, -1, words, false))
    end)
  end)

  it("rechecks continuation text, indentation and length after an edit in the middle of a chain", function()
    local leaders = { "--", "#", "//", "REM", " *" }
    fuzz.check(384263, 48, function(rand)
      local leader = leaders[rand(#leaders)]
      local block = leader == " *"
      vim.bo[buf].commentstring, vim.bo[buf].comments = block and "/* %s */" or leader .. " %s", ""
      local head = leader .. (" "):rep(rand(3, 7))
      local prefix = head .. "  "
      local lines = { (block and "/*" .. head:sub(3) or head) .. "TODO: start" }
      for i = 2, 12 do
        lines[i] = prefix .. "more"
      end
      vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
      local initial = render.items(buf, 0, 11)
      assert.not_nil(initial[10], lines[1])
      assert.is_nil(initial[11])

      local row, size = rand(1, 9), rand(399, 401)
      local indented = (" "):rep(#prefix) .. leader
      local edits = {
        { prefix .. ("x"):rep(size - #prefix), #prefix },
        { head .. "aligned" },
        { leader .. ({ "!", "_", "文" })[rand(3)] .. "        early" },
        { indented },
        { indented .. "   late", #indented + 3 },
        { "" },
      }
      local line, col = unpack(edits[rand(#edits)])
      vim.api.nvim_buf_set_lines(buf, row, row + 1, false, { line })
      -- Draw the end of the chain first, as when scrolling up to the edit.
      for r = 11, 1, -1 do
        local drawn = render.items(buf, r, r)[r]
        if r > 10 or (r >= row and (not col or #line > 400)) then
          assert.is_nil(drawn, line)
        else
          local item = assert(drawn, line)[1]
          assert.same(
            { r == row and col or #prefix, r == row and #line or #lines[r + 1], words.TODO.hl_text },
            { item.col, item.end_col, item.hl },
            line
          )
        end
      end
    end)
  end)

  it("agrees with filtered grep positions after inserting, replacing and deleting rows", function()
    vim.bo[buf].commentstring, vim.bo[buf].comments = "-- %s", ""
    local samples = { "-- BUG: one TODO: two", "-- ✓Later(李)", "-- DO_2: a FIXME: b", "-- xTODO:", "-- plain" }
    local filters = { {}, { "FIX" }, { "BUG", "Later" }, { "DO_2", "TODO" } }
    local lines = vim.list_slice(samples)
    vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
    fuzz.check(209473, 64, function(rand)
      local row, op = rand(#lines), rand(3)
      local remove = op ~= 1 or #lines >= 12
      local insert = op ~= 3 or #lines == 1
      local line = samples[rand(#samples)]
      if remove then
        table.remove(lines, row)
      end
      if insert then
        table.insert(lines, row, line)
      end
      vim.api.nvim_buf_set_lines(buf, row - 1, remove and row or row - 1, false, insert and { line } or {})
      local records = {}
      for i, l in ipairs(lines) do
        records[i] = ("./x\0%d:%s\n"):format(i, l)
      end
      local selected = keywords.select(todo.api.keywords(), filters[rand(#filters)])
      local hits = search.parse(table.concat(records), "/project", selected)
      local r = rand(#lines)
      local pos = { r - 1, rand(0, #lines[r] - 1) }
      local before, after
      for _, hit in ipairs(hits) do
        if hit.lnum < r or (hit.lnum == r and hit.col - 1 < pos[2]) then
          before = hit
        elseif hit.lnum > r or hit.col - 1 > pos[2] then
          after = hit
          break
        end
      end
      local function check(dir, wrap, expected)
        local want = expected and { expected.lnum - 1, expected.col - 1 }
        assert.same(want, render.find(buf, pos, dir, selected, wrap))
      end
      check(1, false, after)
      check(-1, false, before)
      check(1, true, after or hits[1])
      check(-1, true, before or hits[#hits])
    end)
  end)

  it("updates keyword and text colors when a reconfiguration reuses a highlight name", function()
    local names = { "A", "A_TEXT", "ABC_DEF", "ABCDEF", "ABC_DEF_TEXT", "AbCdEf_", "a", "Atext", "ZZZ" }
    fuzz.check(951069, 32, function(rand, i)
      local groups = {}
      for j, name in ipairs(names) do
        if rand(2) == 1 then
          groups[name] = { color = ("#%06x"):format(j * 1000 + i) }
        end
      end
      local kw = keywords.compile({ keywords = groups })
      keywords.apply_highlights(kw, keywords.colors)
      for name, g in pairs(kw.groups) do
        for _, hl in ipairs({ g.hl, g.hl_text }) do
          local color = vim.api.nvim_get_hl(0, { name = hl, link = false }).fg
          assert.equal(tonumber(g.color:sub(2), 16), color, name .. " " .. hl)
        end
      end
    end)
  end)
end)
