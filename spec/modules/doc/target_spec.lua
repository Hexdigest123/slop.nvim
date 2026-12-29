local h = require("helpers")

local LUA = {
  "---old doc", --  0
  "---@param a integer", --  1
  "local function foo(a, b)", --  2
  "  return a", --  3
  "end", --  4
  "local M = {}", --  5
  "M.bar = function(x) end", --  6
  "local t = { f = function() end, g = {} }", --  7
  "vim.schedule(function() end)", --  8
  "", --  9
  "-- detached", -- 10
  "", -- 11
  "function M.qux()", -- 12
  "  local inner = function() end", -- 13
  "  return inner", -- 14
  "end", -- 15
  "return M", -- 16
}

local C = {
  "/**", --  0
  " * Add.", --  1
  " */", --  2
  "static int add(int a, int b) { return a + b; }", --  3
  "int proto(int x);", --  4
  "typedef struct { int x; } Point;", --  5
  "struct node { int v; };", --  6
  "enum color { RED, GREEN };", --  7
  "typedef int myint;", --  8
  "void f(struct node *n);", --  9
  "int x = 1; /* trailing */", -- 10
  "int g(void) { return 0; }", -- 11
}

---@param lines string[]
---@param ft string
---@return integer
local function scratch(lines, ft)
  local buf = vim.api.nvim_create_buf(true, false)
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
  vim.bo[buf].filetype = ft
  vim.api.nvim_set_current_buf(buf)
  return buf
end

describe("doc target (lua)", function()
  local doc, buf
  before_each(function()
    h.reset()
    require("slop").setup({})
    doc = require("slop").doc
    buf = scratch(LUA, "lua")
  end)

  local function find(row, col, kind)
    return doc.find(buf, { row, col }, kind)
  end

  it("finds a local function and its attached doc comment", function()
    local t = assert(find(3, 4))
    assert.equal("func", t.kind)
    assert.equal("function_declaration", t.type)
    assert.equal("foo", t.name)
    assert.are.same({ 2, 4 }, t.rows)
    assert.are.same({ 0, 2 }, t.range)
    assert.are.same({ "---old doc", "---@param a integer" }, t.doc)
    assert.equal("", t.indent)
  end)

  it("a cursor on the doc comment targets the item below it", function()
    local t = assert(find(0, 0))
    assert.equal("foo", t.name)
    assert.are.same({ 0, 2 }, t.range)
    -- inside the comment's text (a comment_content node)
    assert.equal("foo", assert(find(0, 5)).name)
    assert.equal("foo", assert(find(1, 8)).name)
  end)

  it("tables assigned to variables are classes (cursor anywhere on the line)", function()
    local t = assert(find(5, 0))
    assert.equal("class", t.kind)
    assert.equal("M", t.name)
    assert.are.same({ 5, 5 }, t.range)
    assert.are.same({}, t.doc)
  end)

  it("anonymous functions are documented through their declaration", function()
    local t = assert(find(6, 0))
    assert.equal("func", t.kind)
    assert.equal("M.bar", t.name)
    t = assert(find(7, 18))
    assert.equal("f", t.name)
    assert.equal("func", t.kind)
  end)

  it("anonymous functions passed as arguments are not documentable", function()
    local t, err = find(8, 20)
    assert.is_nil(t)
    assert.matches("no documentable item", err)
  end)

  it("follows parentheses around assigned values and skips parenthesized callbacks", function()
    buf = scratch({ "local M = (({}))", "M.run = (function(x)", "  call((function() end))", "end)" }, "lua")
    assert.equal("M", assert(find(0, 0)).name)
    for row = 1, 3 do
      assert.equal("M.run", assert(find(row, 0)).name)
    end
  end)

  it("a comment separated by a blank line is not the doc", function()
    local t = assert(find(14, 2))
    assert.equal("M.qux", t.name)
    assert.are.same({}, t.doc)
    assert.are.same({ 12, 12 }, t.range)
  end)

  it("innermost item wins; the indentation follows the item", function()
    local t = assert(find(13, 2))
    assert.equal("inner", t.name)
    assert.equal("  ", t.indent)
    assert.are.same({ 13, 13 }, t.rows)
  end)

  it("kind filters climb to the enclosing item of that kind", function()
    local t = assert(find(13, 20, "func"))
    assert.equal("inner", t.name)
    local c, err = find(3, 4, "class")
    assert.is_nil(c)
    assert.matches("no class", err)
    local ty, terr = find(3, 4, "type")
    assert.is_nil(ty)
    assert.matches("no type", terr)
  end)

  it("a trailing ',' or ';' does not hide a function value from the end-of-line probe", function()
    buf = scratch({ "local M = {", "  f = function() end,", "}", "local h = function() end;" }, "lua")
    local t = assert(find(1, 2))
    assert.equal("func", t.kind)
    assert.equal("f", t.name)
    assert.are.same({ 1, 1 }, t.range)
    t = assert(find(3, 0))
    assert.equal("h", t.name)
  end)

  it("a comment after code belongs to its line: the cursor on it means that line's item, not the next one", function()
    buf = scratch({
      "function M.a() return 1 end -- first helper", --  0
      "function M.b() return 2 end", --  1
      "local M = {} -- the module", --  2
      "return M", --  3
    }, "lua")
    local t = assert(find(0, 35)) -- on the trailing comment
    assert.equal("M.a", t.name)
    assert.are.same({ 0, 0 }, t.range)
    t = assert(find(0, 42)) -- at its end
    assert.equal("M.a", t.name)
    -- the end-of-line probe stops at the code too: `local M = {} -- ...` with the cursor on `local`
    t = assert(find(2, 0))
    assert.equal("class", t.kind)
    assert.equal("M", t.name)
    assert.equal("M", assert(find(2, 20)).name)
  end)

  it("a value that starts on the line after the `=` is documented through its declaration", function()
    buf = scratch({
      "local function outer()", --  0
      "  local handler =", --  1
      "    function(a, b)", --  2
      "      return a + b", --  3
      "    end", --  4
      "  return handler", --  5
      "end", --  6
      "M.long_name =", --  7
      "  function() end", --  8
    }, "lua")
    for _, pos in ipairs({ { 1, 8 }, { 2, 6 }, { 3, 8 } }) do
      local t = assert(find(pos[1], pos[2]))
      assert.equal("handler", t.name, vim.inspect(pos))
      assert.are.same({ 1, 4 }, t.rows)
      assert.are.same({ 1, 1 }, t.range)
      assert.equal("  ", t.indent)
    end
    assert.equal("M.long_name", assert(find(7, 0)).name)
    assert.equal("outer", assert(find(5, 4)).name)
  end)

  it("a directive above the doc comment is not part of the doc", function()
    buf = scratch({
      "-- stylua: ignore", --  0
      "---Old.", --  1
      "local function k(a)   return a   end", --  2
    }, "lua")
    local t = assert(find(2, 0))
    assert.are.same({ 1, 2 }, t.range)
    assert.are.same({ "---Old." }, t.doc)
    assert.are.same({ 2, 2 }, t.rows)
  end)

  it("a license header of several comments is not the doc; a doc-style comment under it is", function()
    buf = scratch({
      "-- Copyright (c) 2024 Example", --  0
      "-- Licensed under the MIT license.", --  1
      "-- See LICENSE for details.", --  2
      "local function main() end", --  3
    }, "lua")
    local t = assert(find(3, 0))
    assert.are.same({}, t.doc)
    assert.are.same({ 3, 3 }, t.range)
    buf = scratch({
      "-- Copyright (c) 2024 Example", --  0
      "-- Licensed under the MIT license.", --  1
      "---The entry point.", --  2
      "local function main() end", --  3
    }, "lua")
    t = assert(find(3, 0))
    assert.are.same({ "---The entry point." }, t.doc)
    assert.are.same({ 2, 3 }, t.range)
  end)

  it("unknown kinds and invalid buffers are errors, not exceptions", function()
    local t, err = doc.find(buf, { 3, 4 }, "function")
    assert.is_nil(t)
    assert.matches("unknown kind", err)
    t, err = doc.find(99999)
    assert.is_nil(t)
    assert.matches("invalid buffer", err)
  end)

  it("tool directives stay attached to the item: the doc goes above them", function()
    buf = scratch({
      "---Old.", --  0
      "---@diagnostic disable-next-line: unused-local", --  1
      "local function k(a) end", --  2
      "-- stylua: ignore", --  3
      "local function s() end", --  4
    }, "lua")
    local t = assert(find(2, 0))
    assert.are.same({ 0, 1 }, t.range)
    assert.are.same({ "---Old." }, t.doc)
    assert.are.same({ 1, 2 }, t.rows)
    t = assert(find(4, 0))
    assert.are.same({ 3, 3 }, t.range)
    assert.are.same({}, t.doc)
    t = assert(find(3, 3)) -- on the directive: the item below it
    assert.equal("s", t.name)
  end)
end)

describe("doc target (c)", function()
  local doc, buf
  before_each(function()
    h.reset()
    require("slop").setup({})
    doc = require("slop").doc
    buf = scratch(C, "c")
  end)

  local function find(row, col, kind)
    return doc.find(buf, { row, col }, kind)
  end

  it("function with a block doc comment", function()
    local t = assert(find(3, 35))
    assert.equal("add", t.name)
    assert.are.same({ 0, 3 }, t.range)
    assert.are.same({ "/**", " * Add.", " */" }, t.doc)
    t = assert(find(1, 3)) -- inside the comment
    assert.equal("add", t.name)
  end)

  it("prototypes are functions, plain declarations are not", function()
    local t = assert(find(4, 0))
    assert.equal("func", t.kind)
    assert.equal("proto", t.name)
    assert.equal("func", assert(find(9, 10)).kind)
    assert.is_nil((find(10, 4)))
  end)

  it("structs are classes; typedefs and enums are types", function()
    local t = assert(find(5, 20))
    assert.equal("class", t.kind)
    assert.equal("struct_specifier", t.type)
    assert.are.same({ 5, 5 }, t.range)
    t = assert(find(5, 20, "type"))
    assert.equal("type_definition", t.type)
    assert.equal("Point", t.name)
    assert.equal("node", assert(find(6, 15)).name)
    assert.equal("type", assert(find(7, 15)).kind)
    assert.equal("myint", assert(find(8, 0)).name)
  end)

  it("a trailing comment on the previous line is not a doc", function()
    local t = assert(find(11, 0))
    assert.equal("g", t.name)
    assert.are.same({}, t.doc)
  end)

  it("trailing comments, license lines and directives above the doc (C)", function()
    buf = scratch({
      "int a(void); // first", --  0
      "int b(void); // second", --  1
    }, "c")
    assert.equal("a", assert(find(0, 20)).name) -- at the end of the line, on the comment
    assert.equal("b", assert(find(1, 15)).name)
    buf = scratch({
      "// Copyright (c) 2024 Example Corp.", --  0
      "// Licensed under the MIT license.", --  1
      "// See LICENSE for details.", --  2
      "int main(void) { return 0; }", --  3
      "// SPDX-License-Identifier: MIT", --  4
      "/** Old. */", --  5
      "int f(void);", --  6
      "// clang-format off", --  7
      "/** Old. */", --  8
      "int   g ( void );", --  9
    }, "c")
    local t = assert(find(3, 4))
    assert.are.same({}, t.doc)
    assert.are.same({ 3, 3 }, t.range)
    t = assert(find(6, 4)) -- a doc comment (`/**`) under a license line (`//`) is the doc
    assert.are.same({ "/** Old. */" }, t.doc)
    assert.are.same({ 5, 6 }, t.range)
    t = assert(find(9, 6)) -- the directive above the doc stays out of it
    assert.are.same({ "/** Old. */" }, t.doc)
    assert.are.same({ 8, 9 }, t.range)
  end)

  it("a directive keeps its place above the item; a license header is never the doc", function()
    buf = scratch({
      "/** Old. */", --  0
      "// NOLINTNEXTLINE(readability-identifier-naming)", --  1
      "int Bad_Name(void) { return 0; }", --  2
      "/*", --  3
      " * Copyright (c) 2024 Example", --  4
      " * SPDX-License-Identifier: MIT", --  5
      " */", --  6
      "int main(void) { return 0; }", --  7
    }, "c")
    local t = assert(find(2, 4))
    assert.are.same({ 0, 1 }, t.range)
    assert.are.same({ "/** Old. */" }, t.doc)
    t = assert(find(7, 4))
    assert.are.same({ 7, 7 }, t.range)
    assert.are.same({}, t.doc)
  end)
end)

describe("doc target (other)", function()
  before_each(function()
    h.reset()
    require("slop").setup({})
  end)

  it("no parser: an error", function()
    local buf = scratch({ "foo" }, "nosuchlang")
    local t, err = require("slop").doc.find(buf, { 0, 0 })
    assert.is_nil(t)
    assert.matches("no treesitter parser", err)
  end)

  it("C++: skips ambiguous local construction but retains prototypes and constructors", function()
    vim.opt.rtp:append(vim.fn.expand("~/.local/share/nvim/site"))
    local ok, added = pcall(vim.treesitter.language.add, "cpp")
    if not (ok and added) then
      return pending("no cpp parser installed")
    end
    local buf = scratch({
      "struct C {",
      "  C(int);",
      "  void method(T);",
      "};",
      "C::C(int) {}",
      "int proto(T);",
      "void outer(std::mutex& mu) {",
      "  std::lock_guard<std::mutex> lock(mu);",
      "  std::lock_guard lock2(mu);",
      "  C local(mu);",
      "  int typed(int n);",
      "  int empty();",
      "  extern int imported(T);",
      "  void callback(T);",
      "  std::unique_lock<std::mutex> guard(mu, std::defer_lock);",
      "  std::unique_lock<std::mutex> lock3(impl::mu, ::std::defer_lock);",
      "  int typed_ref(const std::mutex&);",
      "  int typed_name(std::string s);",
      "}",
      "int outside(std::string);",
    }, "cpp")
    for row, name in pairs({
      [1] = "C",
      [2] = "method",
      [4] = "C::C",
      [5] = "proto",
      [7] = "outer",
      [8] = "outer",
      [9] = "outer",
      [10] = "typed",
      [11] = "empty",
      [12] = "imported",
      [13] = "callback",
      [14] = "outer",
      [15] = "outer",
      [16] = "typed_ref",
      [17] = "typed_name",
      [19] = "outside",
    }) do
      assert.equal(name, assert(require("slop").doc.find(buf, { row, 2 }, "func")).name, "row " .. row)
    end
  end)

  it("C++: finds reference returns and skips construction in labels and preprocessor branches", function()
    vim.opt.rtp:append(vim.fn.expand("~/.local/share/nvim/site"))
    local ok, added = pcall(vim.treesitter.language.add, "cpp")
    if not (ok and added) then
      return pending("no cpp parser installed")
    end
    local buf = scratch({
      "Widget& get_widget(int index);",
      "const Widget &&get_other();",
      "struct C {",
      "  Widget& member();",
      "};",
      "void outer(int argc, char **argv) {",
      "  std::string name(argv[1]);",
      "  int typed(int a[10]);",
      "  switch (argc) {",
      "  case 1:",
      "    Locker lock(mu);",
      "    break;",
      "  }",
      "#ifdef ENABLE",
      "  Locker guard(mu);",
      "#endif",
      "  Foo product(a * b);",
      "  Foo mask(a & b);",
      "  Foo both(a && b);",
      "  extern Foo prototype(Type *arg);",
      "  Foo explicit_type(const Type &arg);",
      "}",
    }, "cpp")
    for row, name in pairs({
      [0] = "get_widget",
      [1] = "get_other",
      [3] = "member",
      [6] = "outer",
      [7] = "typed",
      [10] = "outer",
      [14] = "outer",
      [16] = "outer",
      [17] = "outer",
      [18] = "outer",
      [19] = "prototype",
      [20] = "explicit_type",
    }) do
      assert.equal(name, assert(require("slop").doc.find(buf, { row, 5 }, "func")).name, "row " .. row)
    end
  end)

  it("C++: follows friend and linkage headers without consuming a braced linkage block", function()
    vim.opt.rtp:append(vim.fn.expand("~/.local/share/nvim/site"))
    local ok, added = pcall(vim.treesitter.language.add, "cpp")
    if not (ok and added) then
      return pending("no cpp parser installed")
    end
    local buf = scratch({
      "struct C {",
      "  /// Old.",
      "  template <typename T>",
      "  friend int f(T v) { return 1; }",
      "};",
      "/** Old. */",
      'extern "C"',
      "int g(int);",
      "/** Group. */",
      'extern "C" {',
      "  /** Member. */",
      "  int h(int);",
      "}",
    }, "cpp")
    local doc = require("slop").doc
    for _, case in ipairs({ { "f", 1, 3 }, { "g", 5, 7 }, { "h", 10, 11 } }) do
      for row = case[2], case[3] do
        local t = assert(doc.find(buf, { row, 0 }))
        assert.equal(case[1], t.name)
        assert.same({ case[2], case[2] + 1 }, t.range)
        assert.same({ case[2] + 1, case[3] }, t.rows)
      end
    end
    assert.is_nil((doc.find(buf, { 9, 0 }, "func")))
  end)

  it("languages without a table use the core.ts fallback", function()
    local langs = require("slop.modules.doc.langs")
    assert.equal("func", langs.fallback_kind("function_definition"))
    assert.equal("func", langs.fallback_kind("method_declaration"))
    assert.equal("class", langs.fallback_kind("class_definition"))
    assert.equal("type", langs.fallback_kind("interface_declaration"))
    assert.equal("type", langs.fallback_kind("enum_item"))
    assert.is_nil(langs.fallback_kind("call_expression"))
    -- vim script has no table: the fallback finds functions
    local buf = scratch({ "function! Foo()", "  echo 1", "endfunction" }, "vim")
    local t = require("slop").doc.find(buf, { 1, 2 })
    assert.not_nil(t)
    assert.equal("func", t.kind)
    -- also from the header line: the whole function, not its `Foo()` part (a `function_declaration` there)
    assert.is_nil(langs.fallback_kind("function_declaration", "vim"))
    t = assert(require("slop").doc.find(buf, { 0, 11 }))
    assert.equal("function_definition", t.type)
    assert.are.same({ 0, 2 }, t.rows)
    assert.equal("Foo", t.name)
  end)

  it("python: a body on the header's last line is a one-line definition", function()
    -- Nvim bundles no python parser: drive build() with the few node methods it uses
    local function node(t, range, fields)
      return {
        type = function()
          return t
        end,
        named = function()
          return true
        end,
        range = function()
          return unpack(range)
        end,
        field = function(_, name)
          return (fields or {})[name] or {}
        end,
        parent = function() end,
        prev_named_sibling = function() end,
        named_child = function() end,
        iter_children = function()
          return function() end
        end,
      }
    end
    local langs = require("slop.modules.doc.langs")
    local target = require("slop.modules.doc.target")
    local buf = scratch({ "def h(", "    a,", "): return a" }, "python")
    local def = node("function_definition", { 0, 0, 2, 11 }, { body = { node("block", { 2, 3, 2, 11 }) } })
    local t, err = target.build(buf, def, def, "func", "python", langs.langs.python)
    assert.is_nil(t)
    assert.matches("one%-line definitions", err)
    -- the body on its own line: the docstring goes at its start
    vim.api.nvim_buf_set_lines(buf, 0, -1, false, { "def h(", "    a,", "):", "    return a" })
    def = node("function_definition", { 0, 0, 3, 12 }, { body = { node("block", { 3, 4, 3, 12 }) } })
    t = assert(target.build(buf, def, def, "func", "python", langs.langs.python))
    assert.are.same({ 3, 3 }, t.range)
    assert.equal("    ", t.indent)

    -- Python's grammar uses `string` even for f-strings and bytes. Those are code, not an old doc.
    local body = def:field("body")[1]
    local statement = node("expression_statement", { 3, 4, 3, 18 })
    statement.child_count = function()
      return 1
    end
    statement.has_error = function()
      return false
    end
    statement.named_child = function()
      return node("string", { 3, 4, 3, 18 })
    end
    body.iter_children = function()
      local next_child = statement
      return function()
        local child = next_child
        next_child = nil
        return child
      end
    end
    for _, prefix in ipairs({ "f", "b", "rb", "FR", "r", "u", "" }) do
      vim.api.nvim_buf_set_lines(buf, 3, 4, false, { "    " .. prefix .. '"""Example."""' })
      statement.range = function()
        return 3, 4, 3, 18 + #prefix
      end
      t = assert(target.build(buf, def, def, "func", "python", langs.langs.python))
      assert.same({ 3, prefix:find("[bBfF]") and 3 or 4 }, t.range)
    end
  end)

  it("code embedded in another language: a markdown code block, the function around an injected string", function()
    local buf =
      scratch({ "# Title", "", "```lua", "---Old.", "local function f(a)", "  return a", "end", "```" }, "markdown")
    local t = assert(require("slop").doc.find(buf, { 5, 2 }))
    assert.equal("f", t.name)
    assert.equal("lua", t.lang)
    assert.equal("lua", t.filetype)
    assert.are.same({ 3, 4 }, t.range)
    assert.are.same({ "---Old." }, t.doc)
    assert.is_nil((require("slop").doc.find(buf, { 0, 0 })))
    -- a cursor in an injected string (vim.cmd -> vim) finds the Lua function around it
    buf = scratch({ "local function g()", "  vim.cmd('echo 1')", "end" }, "lua")
    t = assert(require("slop").doc.find(buf, { 1, 13 }))
    assert.equal("g", t.name)
    assert.equal("lua", t.filetype)
  end)

  it("typescript: decorators of a class member are its siblings, a decorated export starts at its decorator", function()
    -- Nvim bundles no typescript parser: use an installed one, else skip
    vim.opt.rtp:append(vim.fn.expand("~/.local/share/nvim/site"))
    -- language.add throws on Nvim 0.10 but returns nil, err since 0.11
    local ok, added = pcall(vim.treesitter.language.add, "typescript")
    if not (ok and added) then
      return pending("no typescript parser installed")
    end
    local buf = scratch({
      "/** Class doc. */", --  0
      "@Component({", --  1
      '  selector: "x",', --  2
      "})", --  3
      "export class Comp {", --  4
      "  /** Old. */", --  5
      "  @HostListener(", --  6
      '    "click",', --  7
      "  )", --  8
      "  @Other()", --  9
      "  onClick(): void {}", -- 10
      "}", -- 11
    }, "typescript")
    for _, pos in ipairs({ { 10, 2 }, { 8, 2 }, { 7, 5 }, { 6, 4 }, { 5, 4 } }) do
      local t = assert(require("slop").doc.find(buf, pos))
      assert.equal("onClick", t.name)
      assert.are.same({ 6, 10 }, t.rows)
      assert.are.same({ 5, 6 }, t.range)
    end
    for _, pos in ipairs({ { 4, 7 }, { 2, 2 }, { 0, 0 } }) do
      local t = assert(require("slop").doc.find(buf, pos))
      assert.equal("Comp", t.name)
      assert.are.same({ 1, 11 }, t.rows)
      assert.are.same({ 0, 1 }, t.range)
    end
    -- an arrow function that starts on the line after the `=` (how prettier breaks long and curried ones)
    buf = scratch({
      "export function useThing() {", --  0
      "  const onClick =", --  1
      "    (id: string) =>", --  2
      "    (ev: MouseEvent) => {", --  3
      "      console.log(id, ev);", --  4
      "    };", --  5
      "  return onClick;", --  6
      "}", --  7
    }, "typescript")
    for _, pos in ipairs({ { 1, 8 }, { 2, 6 }, { 3, 6 }, { 4, 8 } }) do
      local t = assert(require("slop").doc.find(buf, pos))
      assert.equal("onClick", t.name, vim.inspect(pos))
      assert.are.same({ 1, 5 }, t.rows)
      assert.are.same({ 1, 1 }, t.range)
    end
    assert.equal("useThing", assert(require("slop").doc.find(buf, { 6, 4 })).name)
    local lines = {
      "class C {",
      "  /** Handler. */  ",
      "  @First(",
      "    // argument",
      "    1",
      "  ) // detail",
      "  @Second() handle() {}",
      "}",
    }
    buf = scratch(lines, "typescript")
    for row = 1, 6 do
      for col = 0, #lines[row + 1] - 1 do
        local t = assert(require("slop").doc.find(buf, { row, col }))
        assert.equal("handle", t.name, ("row %d col %d"):format(row, col))
        assert.same({ 1, 2 }, t.range)
      end
    end
  end)

  it("syntax_for() falls back to 'commentstring'", function()
    local langs = require("slop.modules.doc.langs")
    assert.are.same({ "--" }, langs.syntax_for("lua").line)
    assert.are.same({ line = { ";" } }, langs.syntax_for("unknownft", "; %s"))
    assert.are.same({ line = {}, block = { "<!--", "-->" } }, langs.syntax_for("unknownft", "<!-- %s -->"))
    assert.is_nil(langs.syntax_for("unknownft", ""))
  end)
end)
