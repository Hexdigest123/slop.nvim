-- context scopes: context node detection, header rows, candidate collection (injections too) and trimming.
local h = require("helpers")

local api = vim.api

describe("context scopes", function()
  local S
  before_each(function()
    h.reset()
    S = require("slop.modules.context.scopes")
  end)

  local function buf_with(lines, ft)
    local b = api.nvim_create_buf(true, false)
    api.nvim_buf_set_lines(b, 0, -1, false, lines)
    vim.bo[b].filetype = ft
    return b
  end

  local CFG = { max_lines = 3, multiline_threshold = 20, trim_scope = "outer" }
  local function cfg(o)
    return vim.tbl_extend("force", CFG, o or {})
  end

  local function rows(cands)
    return vim.tbl_map(function(c)
      return { c.row, c.last }
    end, cands)
  end

  it("classifies per language, with a generic fallback and user overrides", function()
    assert.is_true(S.is_context("lua", "function_declaration"))
    assert.is_true(S.is_context("lua", "table_constructor"))
    assert.is_false(S.is_context("lua", "function_call"))
    assert.is_false(S.is_context("lua", "block"))
    assert.is_true(S.is_context("c", "else_clause"))
    assert.is_true(S.is_context("cpp", "class_specifier"), "cpp extends c")
    assert.is_true(S.is_context("cpp", "if_statement"))
    assert.is_true(S.is_context("tsx", "interface_declaration"))
    -- unknown language: core.ts kinds + control flow + literals
    for _, t in ipairs({ "if_statement", "for_in_statement", "match_arm", "object", "function_definition", "class" }) do
      assert.is_true(S.is_context("zz", t), t)
    end
    for _, t in ipairs({ "identifier", "call_expression", "formal_parameters", "string", "for_numeric_clause" }) do
      assert.is_false(S.is_context("zz", t), t)
    end
    -- user list replaces the built-in one
    local user = { lua = { "if_statement" } }
    assert.is_true(S.is_context("lua", "if_statement", user))
    assert.is_false(S.is_context("lua", "function_declaration", user))
  end)

  it("header rows end before the body (lua multi-line signature, comments ignored)", function()
    local b = buf_with({
      "function M.f(a,", --0
      "  b)", --1
      "  -- comment", --2
      "  return a", --3
      "end", --4
      "if x then", --5
      "  y()", --6
      "end", --7
    }, "lua")
    local cands = assert(S.candidates(b, 3, 2))
    assert.are.same({ { 0, 1 } }, rows(cands))
    assert.are.same({ { 5, 5 } }, rows(assert(S.candidates(b, 6, 2))))
  end)

  it("C: body on the signature's last row counts, K&R brace does not; else-if shares a row", function()
    local b = buf_with({
      "int f(int a,", --0
      "      int b) {", --1
      "  if (a) {", --2
      "    a++;", --3
      "  } else if (b) {", --4
      "    b++;", --5
      "  }", --6
      "}", --7
      "int g(void)", --8
      "{", --9
      "  return 0;", --10
      "}", --11
    }, "c")
    assert.are.same({ { 0, 1 }, { 2, 2 }, { 4, 4 } }, rows(assert(S.candidates(b, 5, 4))))
    assert.are.same({ { 8, 8 } }, rows(assert(S.candidates(b, 10, 2))))
  end)

  it("uses the preceding UTF-8 character at an exclusive end of line, including an unbraced C branch", function()
    local b = buf_with({ "void f(int x) {", "  if (x)", "    return;", "}" }, "c")
    assert.same({ { 0, 0 }, { 1, 1 } }, rows(S.candidates(b, 2, #"    return;")))
    assert.same({ { 0, 0 } }, rows(S.candidates(b, 3, 1)))
    local line = "    return café"
    vim.opt.rtp:append(vim.fn.expand("~/.local/share/nvim/site"))
    if not vim.treesitter.language.add("python") then
      return pending("no python parser installed")
    end
    b = buf_with({ "def f():", "    café = 1", line, "", "other = 1" }, "python")
    assert.same({ { 0, 0 } }, rows(S.candidates(b, 2, #line)))
    assert.same({}, rows(S.candidates(b, 3, 0)), "an empty line doesn't look back into the previous line")
    assert.same({}, rows(S.candidates(b, 4, 0)))
  end)

  it("markdown's preamble is not a heading; real headings and injections keep their scopes", function()
    local b = buf_with({ "", "", "", "# Heading", "First", "Second" }, "markdown")
    assert.same({}, rows(S.candidates(b, 2, 0)))
    assert.same({ { 3, 3 } }, rows(S.candidates(b, 5, 0)))
    b = buf_with({
      "Introduction",
      "",
      "More prose",
      "",
      "```lua",
      "function f()",
      "  return 1",
      "end",
      "```",
      "",
      "# Header",
      "## Nested",
      "",
      "body",
    }, "markdown")
    assert.same({}, rows(S.candidates(b, 2, 0)))
    assert.same({ { 5, 5 } }, rows(S.candidates(b, 6, 2)))
    assert.same({ { 10, 10 }, { 11, 11 } }, rows(S.candidates(b, 13, 0)))
    b = buf_with({ "Title", "=====", "", "body" }, "markdown")
    assert.same({ { 0, 0 } }, rows(S.candidates(b, 3, 0)))
  end)

  it("walks injected trees (lua inside a markdown fence)", function()
    local b = buf_with({
      "# Title", --0
      "", --1
      "```lua", --2
      "local function f()", --3
      "  return 1", --4
      "end", --5
      "```", --6
    }, "markdown")
    local cands = assert(S.candidates(b, 4, 2))
    assert.are.same({ { 0, 0 }, { 3, 3 } }, rows(cands))
  end)

  it("a huge literal costs a few children per lookup, not one per element (100k-field table)", function()
    local lines = { "return {" }
    for i = 1, 100000 do
      lines[#lines + 1] = ("  k%d = %d,"):format(i, i)
    end
    lines[#lines + 1] = "}"
    local b = buf_with(lines, "lua")
    local parser = vim.treesitter.get_parser(b)
    parser:parse(true)
    -- every TSNode shares one metatable: count the children header_last() walks
    local mt = getmetatable(parser:trees()[1]:root())
    local orig, visited = mt.iter_children, 0
    mt.iter_children = function(node)
      local next_child = orig(node)
      return function()
        local child, field = next_child()
        visited = visited + (child and 1 or 0)
        return child, field
      end
    end
    local ok, cands = pcall(S.candidates, b, 50000, 4)
    mt.iter_children = orig
    assert.is_true(ok, cands)
    assert.are.same({ { 0, 0 } }, rows(cands))
    assert.truthy(visited < 1000, "children visited per lookup: " .. visited)
  end)

  it("returns nil without a parser", function()
    local b = buf_with({ "x", "y" }, "")
    assert.is_nil(S.candidates(b, 0, 0))
  end)

  it("with on_ready an outdated tree is never parsed synchronously; a valid one is not parsed at all", function()
    local b = buf_with({ "function M.f(a)", "  if a then", "    return a", "  end", "end" }, "lua")
    local parser = vim.treesitter.get_parser(b)
    -- record how the parser is asked (LanguageTree:parse(range, on_parse): no callback = it blocks until done)
    local calls, held = {}, nil
    local slow = false -- a parse that does not fit into its first slice: parse() returns nil, the callback comes later
    local orig = parser.parse
    parser.parse = function(self, range, on_parse)
      calls[#calls + 1] = on_parse and "async" or "sync"
      if slow and on_parse then
        held = on_parse
        return nil
      end
      return orig(self, range, on_parse)
    end
    local ready = 0
    local function on_ready()
      ready = ready + 1
    end
    -- fits into the first slice: ready at once, nothing announced
    assert.are.same({ { 0, 0 }, { 1, 1 } }, rows(assert(S.candidates(b, 2, 4, nil, on_ready))))
    assert.are.same({ "async" }, calls)
    -- valid: the tree is used as it is
    assert.are.same({ { 0, 0 }, { 1, 1 } }, rows(assert(S.candidates(b, 2, 4, nil, on_ready))))
    assert.are.same({ "async" }, calls)
    assert.equal(0, ready)
    -- outdated and slow: false now (nil is "no parser"), on_ready when the parse is done
    api.nvim_buf_set_lines(b, 2, 2, false, { "    print(a)" })
    slow = true
    assert.is_false(S.candidates(b, 3, 4, nil, on_ready))
    assert.are.same({ "async", "async" }, calls)
    assert.equal(0, ready)
    slow = false
    orig(parser, { { 3, 4 } }) -- the background parse ran
    held(nil)
    assert.equal(1, ready)
    assert.are.same({ { 0, 0 }, { 1, 1 } }, rows(assert(S.candidates(b, 3, 4, nil, on_ready))))
    -- a timeout announces nothing: the tree is still outdated, the next event asks again
    held("TIMEOUT")
    assert.equal(1, ready)
    -- without on_ready (go_to_context, refresh()): parsed at once
    api.nvim_buf_set_lines(b, 2, 2, false, { "    print(a)" })
    calls = {}
    assert.are.same({ { 0, 0 }, { 1, 1 } }, rows(assert(S.candidates(b, 4, 4))))
    assert.are.same({ "sync" }, calls)
    parser.parse = nil
  end)

  it("pick: start rows above topline or under the float; trim outer / inner; threshold", function()
    local cands = {
      { row = 0, col = 0, last = 1 }, -- 2-row header
      { row = 5, col = 2, last = 5 },
      { row = 20, col = 4, last = 20 }, -- == top: covered once the outer ones show
      { row = 26, col = 6, last = 26 }, -- visible below the float
    }
    local g, ht = S.pick(cands, 20, 10, cfg({ max_lines = 0 }))
    assert.equal(4, ht)
    assert.are.same({ 0, 5, 20 }, { g[1].row, g[2].row, g[3].row })
    g, ht = S.pick(cands, 20, 10, cfg({ max_lines = 3 }))
    assert.equal(2, ht)
    assert.are.same({ 5, 20 }, { g[1].row, g[2].row }, "outer trimmed first")
    g, ht = S.pick(cands, 20, 10, cfg({ max_lines = 3, trim_scope = "inner" }))
    assert.equal(3, ht)
    assert.are.same({ 0, 5 }, { g[1].row, g[2].row })
    g, ht = S.pick(cands, 20, 10, cfg({ max_lines = 0, multiline_threshold = 1 }))
    assert.equal(3, ht)
    assert.equal(1, g[1].rows)
    -- one group taller than the limit is truncated
    g, ht = S.pick({ { row = 0, col = 0, last = 9 } }, 5, 10, cfg({ max_lines = 4 }))
    assert.equal(4, ht)
    assert.equal(4, g[1].rows)
    -- the limit (window / cursor) wins over max_lines
    _, ht = S.pick(cands, 20, 1, cfg({ max_lines = 0 }))
    assert.equal(1, ht)
    assert.are.same({}, (S.pick(cands, 20, 0, cfg())))
  end)

  it("pick: never the cursor row's scope, and not one that only the trimmed rows were hiding", function()
    local function rows_of(groups)
      return vim.tbl_map(function(g)
        return g.row
      end, groups)
    end
    -- function > for (on the topline 19) > if > if on the cursor row 21 (limit 2): the cursor row is never covered,
    -- so its scope must not push the covered `for` out
    local nested = {
      { row = 0, col = 0, last = 0 },
      { row = 19, col = 2, last = 19 },
      { row = 20, col = 4, last = 20 },
      { row = 21, col = 6, last = 21 },
    }
    local g, ht = S.pick(nested, 19, 2, cfg())
    assert.are.same({ 19, 20 }, rows_of(g))
    assert.equal(2, ht)
    -- a 3-row signature makes the `if` on 21 count as hidden; trimmed away (max_lines 3), 21 is visible again
    local sig = { { row = 0, col = 0, last = 2 }, { row = 19, col = 2, last = 19 }, { row = 21, col = 4, last = 21 } }
    g, ht = S.pick(sig, 19, 6, cfg())
    assert.are.same({ 19 }, rows_of(g))
    assert.equal(1, ht)
    -- Once the long signature is trimmed, a visible multiline child can't evict either remaining parent.
    local parents = { sig[1], { row = 5, col = 2, last = 5 }, { row = 6, col = 4, last = 6 } }
    local opts = cfg({ max_lines = 4 })
    local before = S.pick(parents, 7, 8, opts)
    assert.same({ 5, 6 }, rows_of(before))
    parents[4] = { row = 10, col = 6, last = 12 }
    assert.same(before, (S.pick(parents, 7, 8, opts)))
  end)

  it("pick: positions are screen rows (a closed fold over rows 20-39 is one row)", function()
    local function pos(row)
      if row <= 19 then
        return row - 19
      end
      return row <= 39 and 1 or row - 38
    end
    -- a 3-row header covers screen rows 0-2: the topline, the fold and row 40 -> the `for` on 40 is hidden
    local cands = { { row = 0, col = 0, last = 2 }, { row = 40, col = 2, last = 40 } }
    local g, ht = S.pick(cands, 19, 10, cfg({ max_lines = 0 }), pos)
    assert.are.same({ 0, 40 }, { g[1].row, g[2].row })
    assert.equal(4, ht)
    -- counted in buffer rows it would look visible (40 - 19 = 21 rows down) and its header would be lost
    g, ht = S.pick(cands, 19, 10, cfg({ max_lines = 0 }))
    assert.equal(1, #g)
    assert.equal(3, ht)
  end)
end)
