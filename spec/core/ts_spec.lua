local h = require("helpers")

describe("core.ts", function()
  local ts
  local api = vim.api

  local function buf_with(lines, ft)
    local b = api.nvim_create_buf(true, false)
    api.nvim_buf_set_lines(b, 0, -1, false, lines)
    vim.bo[b].filetype = ft or ""
    return b
  end

  before_each(function()
    h.reset()
    ts = require("slop.core.ts")
  end)

  it("lang / has_parser", function()
    local b = buf_with({ "local x = 1" }, "lua")
    assert.equal("lua", ts.lang(b))
    assert.is_true(ts.has_parser(b))
    local n = buf_with({ "x" }, "")
    assert.is_nil(ts.lang(n))
    assert.is_false(ts.has_parser(n))
  end)

  it("uses installed parsers for React and shell filetypes even without registration", function()
    vim.opt.rtp:append(vim.fn.expand("~/.local/share/nvim/site"))
    local cases = {
      { "javascriptreact", "javascript", "function sample(name) {", "  return name;", "}" },
      { "typescriptreact", "tsx", "function sample(name: string) {", "  return name;", "}" },
      { "sh", "bash", "sample() {", "  : ", "}" },
    }
    for _, case in ipairs(cases) do
      local ok, installed = pcall(vim.treesitter.language.add, case[2])
      if ok and installed then
        local buf = buf_with(vim.list_slice(case, 3), case[1])
        assert.equal(case[2], ts.lang(buf))
        assert.equal("sample", ts.scope(buf, { 1, 2 }).name)
        assert.equal(case[2], require("slop.modules.context.scopes").parser(buf):lang())
        api.nvim_buf_delete(buf, { force = true })
        assert.is_nil(ts.parser(buf))
      end
    end
  end)

  it("classifies node types", function()
    assert.equal("function", ts.classify("function_declaration"))
    assert.equal("function", ts.classify("function_definition"))
    assert.equal("method", ts.classify("method_definition"))
    assert.equal("class", ts.classify("class_declaration"))
    assert.equal("function", ts.classify("arrow_function"))
    assert.is_nil(ts.classify("function_call"))
    assert.is_nil(ts.classify("parameters"))
    assert.is_nil(ts.classify("identifier"))
  end)

  it("finds enclosing lua scopes with names, ranges and headers", function()
    local b = buf_with({
      "local M = {}",
      "function M.outer(a, b)",
      "  local function inner(x)",
      "    return x + 1",
      "  end",
      "  return inner(a)",
      "end",
      "return M",
    }, "lua")
    local all = ts.scopes(b, { 3, 6 })
    assert.equal(2, #all)
    assert.equal("function", all[1].kind)
    assert.equal("M.outer", all[1].name)
    assert.are.same({ "function M.outer(a, b)" }, all[1].header)
    assert.are.same({ 1, 0, 6, 3 }, all[1].range)
    assert.equal("inner", all[2].name)
    assert.are.same({ "  local function inner(x)" }, all[2].header)
    local inner = ts.scope(b, { 3, 6 })
    assert.equal("inner", inner.name)
    assert.is_nil(ts.scope(b, { 0, 3 }))
    assert.are.same({}, ts.scopes(buf_with({ "x" }, "")))
  end)

  it("C: function definition header stops at the body", function()
    local b = buf_with({
      "static int",
      "add(int a,",
      "    int b)",
      "{",
      "  return a + b;",
      "}",
    }, "c")
    local s = ts.scope(b, { 4, 4 })
    assert.equal("function", s.kind)
    assert.are.same({ "static int", "add(int a,", "    int b)", "{" }, s.header)
  end)

  it("header parts and type references are not scopes", function()
    for _, t in ipairs({
      "function_declarator",
      "method_index_expression",
      "class_heritage",
      "function_type",
      "struct_field",
    }) do
      assert.is_nil(ts.classify(t), t)
    end
    -- cursor on a function's name / parameter list: the whole function, not its declarator
    local c = buf_with({ "static int", "add(int a,", "    int b)", "{", "  return a + b;", "}" }, "c")
    local s = ts.scope(c, { 1, 1 })
    assert.equal("function_definition", s.type)
    assert.are.same({ 0, 0, 5, 1 }, s.range)
    local l = buf_with({ "local M = {}", "function M:greet(name)", "  return 'hi ' .. name", "end" }, "lua")
    s = ts.scope(l, { 1, 12 })
    assert.equal("function_declaration", s.type)
    assert.are.same({ 1, 0, 3, 3 }, s.range)
    -- a struct type reference (no body) is not a class scope; the definition is
    local st = buf_with({ "struct point { int x; };", "int f(struct point *p) {", "  return p->x;", "}" }, "c")
    s = ts.scope(st, { 1, 14 })
    assert.equal("function_definition", s.type)
    assert.equal("struct_specifier", ts.scope(st, { 0, 16 }).type)
  end)

  it("only types that define a function / method / class are scopes, not what mentions one", function()
    for _, t in ipairs({
      "method_invocation", -- java: every method call
      "method_reference",
      "class_literal",
      "enum_constant",
      "struct_expression", -- rust: a struct literal
      "struct_pattern",
      "enum_variant",
      "enum_variant_list",
      "function_modifiers", -- rust: `pub async`
      "generic_function", -- rust: a call target `f::<T>`
      "enum_assignment", -- typescript: an enum member
      "template_function", -- c++: a call target `f<T>`
      "template_method",
      "lambda_default_capture",
      "namespace_alias_definition",
      "namespace_use_declaration", -- php: `use Foo\Bar;`
      "class_constant_access_expression", -- php: `Foo::BAR`
      "function_static_declaration",
      "enum_case",
      "anonymous_function_use_clause",
      "class_selector", -- css: `.foo`
      "class_pattern", -- python: `case Point(x=0):`
      "method_expression", -- vim: `obj->method()`
      "class_static_block",
    }) do
      assert.is_nil(ts.classify(t), t)
    end
    for t, kind in pairs({
      function_item = "function",
      function_expression = "function",
      generator_function = "function",
      generator_function_declaration = "function",
      local_function_statement = "function",
      anonymous_function = "function",
      func_literal = "function",
      lambda = "function",
      lambda_expression = "function",
      closure_expression = "function",
      method = "method",
      method_declaration = "method",
      singleton_method = "method",
      constructor_declaration = "method",
      class = "class",
      class_definition = "class",
      class_specifier = "class",
      abstract_class_declaration = "class",
      struct_item = "class",
      struct_specifier = "class",
      interface_declaration = "class",
      enum_item = "class",
      enum_declaration = "class",
      impl_item = "class",
      namespace_definition = "class",
      type_declaration = "class",
    }) do
      assert.equal(kind, ts.classify(t), t)
    end
    -- per language: Vim script's `function_declaration` is the `Name(args)` of a function_definition
    assert.equal("function", ts.classify("function_declaration", "lua"))
    assert.is_nil(ts.classify("function_declaration", "vim"))
    local v = buf_with({ "function! s:Greet(name) abort", "  echo a:name", "endfunction" }, "vim")
    local s = ts.scope(v, { 0, 14 }) -- on the name
    assert.equal("function_definition", s.type)
    assert.are.same({ 0, 2 }, { s.range[1], s.range[3] })
  end)

  it("a call is no scope: the smallest scope in a Java / Rust body is the method / function", function()
    -- Nvim bundles neither parser: use installed ones, else skip (like spec/modules/doc/target_spec.lua)
    vim.opt.rtp:append(vim.fn.expand("~/.local/share/nvim/site"))
    local function has(lang)
      local ok, added = pcall(vim.treesitter.language.add, lang)
      return ok and added
    end
    if not has("java") and not has("rust") then
      return pending("no java / rust parser installed")
    end
    if has("java") then
      local b = buf_with({
        "class Service {",
        "  String handle(Request req) {",
        '    log.info("handling {}", req.id());',
        "    return client.fetch(req.url())",
        "        .trim();",
        "  }",
        "}",
      }, "java")
      for _, pos in ipairs({ { 2, 10 }, { 3, 20 }, { 4, 0 } }) do
        local s = ts.scope(b, pos)
        assert.equal("method_declaration", s.type, vim.inspect(pos))
        assert.are.same({ 1, 5 }, { s.range[1], s.range[3] })
      end
      assert.equal("method_declaration", ts.scope(b, { 4, 0 }, { kinds = { "function", "method", "class" } }).type)
    end
    if has("rust") then
      local b = buf_with({
        "struct P { x: i32 }",
        "pub async fn make(a: i32) -> P {",
        "    P {",
        "        x: a,",
        "    }",
        "}",
      }, "rust")
      assert.equal("function_item", ts.scope(b, { 3, 8 }).type) -- in the struct literal
      assert.equal("function_item", ts.scope(b, { 1, 5 }).type) -- on `async`
    end
  end)

  it("the header keeps the signature row the body opens on", function()
    local c = buf_with({ "int f(int a,", "      int b) {", "  return a + b;", "}" }, "c")
    assert.are.same({ "int f(int a,", "      int b) {" }, ts.scope(c, { 2, 2 }).header)
    local l = buf_with({
      "local function f(a,",
      "  b) return a",
      "end",
      "local function g(a,",
      "  b)",
      "  return a",
      "end",
    }, "lua")
    assert.are.same({ "local function f(a,", "  b) return a" }, ts.scope(l, { 1, 8 }).header)
    assert.are.same({ "local function g(a,", "  b)" }, ts.scope(l, { 5, 4 }).header)
  end)

  it("keeps the injected trees the highlighter parsed for the window (a one-cell parse dropped them)", function()
    local lines = { "local M = {}", "function M.setup()" }
    for i = 1, 8 do
      lines[#lines + 1] = ('  vim.cmd("highlight G%d guifg=#%06x")'):format(i, i)
      lines[#lines + 1] = ("  local y%d = %d"):format(i, i)
    end
    vim.list_extend(lines, { "end", "return M" })
    local b = buf_with(lines, "lua")
    api.nvim_set_current_buf(b)
    api.nvim_win_set_cursor(0, { 12, 2 })
    local parser = vim.treesitter.get_parser(b)
    local function injected()
      local child = parser:children().vim
      return { vim.tbl_count(child and child:included_regions() or {}), vim.tbl_count(child and child:trees() or {}) }
    end
    local visible = { { vim.fn.line("w0") - 1, vim.fn.line("w$") + 1 } }
    assert.are.same(visible, ts.parse_ranges(b, 11))
    parser:parse(visible) -- what the highlighter parses on every redraw
    assert.are.same({ 8, 8 }, injected())
    -- typing, then the lookup the completion prompt makes
    api.nvim_buf_set_text(b, 11, 2, 11, 2, { "x" })
    assert.equal("M.setup", ts.scope(b, { 11, 2 }).name)
    assert.are.same({ 8, 8 }, injected())
    -- a row no window shows is parsed on top; a buffer no window shows only at that row
    assert.are.same({ visible[1], { 500, 501 } }, ts.parse_ranges(b, 500))
    assert.are.same({ { 3, 4 } }, ts.parse_ranges(buf_with({ "x" }, "lua"), 3))
  end)

  it("scopes inside an injected language include the host language's scopes", function()
    local b = buf_with({
      "local M = {}",
      "function M.setup(opts)",
      '  vim.cmd("highlight link Foo Bar")',
      "end",
    }, "lua")
    local all = ts.scopes(b, { 2, 20 })
    assert.equal(1, #all)
    assert.equal("M.setup", all[1].name)
    local md = buf_with({ "# Title", "", "```lua", "local function f()", "  return 1", "end", "```" }, "markdown")
    assert.equal("f", ts.scope(md, { 4, 4 }).name)
  end)

  it("parses only the injections at the position", function()
    local lines = { "function M.a()", '  vim.cmd("echo 1")', "end" }
    for i = 1, 200 do
      lines[#lines + 1] = ("local x%d = %d"):format(i, i)
    end
    vim.list_extend(lines, { "function M.b()", '  vim.cmd("echo 2")', "end" })
    local b = buf_with(lines, "lua")
    assert.equal("M.a", ts.scope(b, { 1, 12 }).name)
    local trees = vim.treesitter.get_parser(b):children().vim:trees()
    assert.equal(1, vim.tbl_count(trees), "the far vim.cmd() injection was parsed too")
  end)

  it("the root node of a tree is never a scope (Python's root `module` looks like a Ruby module)", function()
    local b = buf_with({ "local x = 1", "function f()", "  return x", "end" }, "lua")
    -- the Lua root (`chunk`) classified like Python's `module` (kind "class" via "^module$")
    table.insert(ts.kinds, 1, { "^chunk$", "class" })
    local ok, err = pcall(function()
      assert.equal("class", ts.classify("chunk"))
      assert.is_nil(ts.scope(b, { 0, 3 }), "top level: no enclosing scope (not the whole file)")
      local all = ts.scopes(b, { 2, 4 })
      assert.equal(1, #all)
      assert.equal("f", all[1].name)
    end)
    table.remove(ts.kinds, 1)
    assert(ok, err)
    -- the real thing, when a Python parser is installed (language.add returns nil, err without one)
    local has_python, added = pcall(vim.treesitter.language.add, "python")
    if has_python and added then
      local py = buf_with({ "import os", "", "def f(a):", "    return a", "", "X = f(1)" }, "python")
      assert.is_nil(ts.scope(py, { 5, 0 }))
      assert.are.same(
        { "f" },
        vim.tbl_map(function(s)
          return s.name
        end, ts.scopes(py, { 3, 6 }))
      )
    end
  end)

  it("defaults to the cursor position of the current window", function()
    local b = buf_with({ "function f()", "  return 1", "end" }, "lua")
    api.nvim_set_current_buf(b)
    api.nvim_win_set_cursor(0, { 2, 3 })
    assert.equal("f", ts.scope(b).name)
  end)

  it("in_empty_block (table)", function()
    local cases = {
      { { "def f():", "    " }, { 1, 4 }, true },
      { { "def f():", "    ", "print(1)" }, { 1, 4 }, true },
      { { "def f():", "    ", "    return 1" }, { 1, 4 }, false },
      { { "function f()", "  ", "end" }, { 1, 2 }, true },
      { { "function f()", "  ", "  return 1", "end" }, { 1, 2 }, false },
      { { "if (x) {}" }, { 0, 8 }, true },
      { { "if (x) {", "  ", "}" }, { 1, 2 }, true },
      { { "local x = 1", "" }, { 1, 0 }, false },
      { { "foo(bar)", "" }, { 1, 0 }, false },
      { { "for i = 1, 3 do", "", "end" }, { 1, 0 }, true },
      { { "  x = {", "  " }, { 1, 2 }, true },
      { { "def f():", "    pass" }, { 1, 4 }, false },
    }
    for i, c in ipairs(cases) do
      local b = buf_with(c[1], "")
      assert.equal(c[3], ts.in_empty_block(b, c[2]), "case " .. i .. ": " .. table.concat(c[1], "\\n"))
    end
  end)
end)
