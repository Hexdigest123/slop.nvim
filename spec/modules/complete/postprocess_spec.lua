local h = require("helpers")

describe("complete.postprocess", function()
  local pp
  before_each(function()
    h.reset()
    pp = require("slop.modules.complete.postprocess")
  end)

  local function ctx(o)
    return vim.tbl_extend("force", { before = "", after = "", next_lines = {}, expandtab = true, tabstop = 4 }, o or {})
  end

  it("valid_mid_line (copilot gate)", function()
    local cases = {
      { "", true },
      { ")", true },
      { "  ) ", true },
      { "]);", true },
      { '"', true },
      { "}:", true },
      { ") {", true },
      { "foo", false },
      { ", bar)", false },
      { "+ 1", false },
    }
    for _, c in ipairs(cases) do
      assert.equal(c[2], pp.valid_mid_line(c[1]), vim.inspect(c[1]))
    end
  end)

  it("process (table)", function()
    local cases = {
      -- name, text, ctx, expected
      { "plain", "x + 1", {}, "x + 1" },
      { "trailing ws", "x + 1  \n\n", {}, "x + 1" },
      { "blank", "  \n ", {}, "" },
      { "single line mode", "foo()\nbar()", { multiline = false }, "foo()" },
      { "rest of line ) dropped", "a, b)", { before = "f(", after = ")" }, "a, b" },
      { "rest of line on first line", "a)\n  more", { before = "f(", after = ")" }, "a\n  more" },
      { "padded first line", "a)  \n  more", { before = "f(", after = ")" }, "a\n  more" },
      { "rest of line kept when not at end", "a) + 1", { before = "f(", after = ")" }, "a) + 1" },
      { "space before rest", "x then", { before = "if ", after = " then" }, "x" },
      { "space kept", "x = 1", { before = "local ", after = "= 1" }, "x " },
      { "duplicate of next line", "return x", { next_lines = { "", "  return x" } }, "" },
      {
        "closing bracket dedupe",
        "  return 1\nend",
        { before = "  ", next_lines = { "end" } },
        "  return 1",
      },
      {
        "closing brace dedupe (multiple)",
        "x = 1;\n  }\n}",
        { before = "    ", next_lines = { "  }", "}" } },
        "x = 1;",
      },
      {
        "closer not in document is kept",
        "  return 1\nend",
        { before = "  ", next_lines = { "local y" } },
        "  return 1\nend",
      },
      {
        "block end: dedent cuts",
        "return 1\nend\n\nfunction g()\n  return 2\nend",
        { before = "  ", next_lines = {} },
        "return 1\nend",
      },
      {
        "block end: opened block ends at base level",
        "\n  return 1\nend\nprint(f())",
        { before = "function f()", next_lines = {} },
        "\n  return 1\nend",
      },
      { "max_lines", "a\nb\nc\nd", { max_lines = 2 }, "a\nb" },
      { "repetitive", string.rep("x = 1 ", 12), {}, "" },
      {
        "indent tabs -> spaces",
        "if x then\n\treturn\nend",
        { expandtab = true, tabstop = 4 },
        "if x then\n    return\nend",
      },
      {
        "indent spaces -> tabs",
        "if x then\n        y\nend",
        { expandtab = false, tabstop = 4 },
        "if x then\n\t\ty\nend",
      },
      { "chat: typed indentation stripped", "    return x", { before = "    ", chat = true }, "return x" },
      { "chat: repeated word stripped", "foo.bar()", { before = "local y = foo", chat = true }, ".bar()" },
    }
    for _, c in ipairs(cases) do
      assert.equal(c[4], pp.process(c[2], ctx(c[3])), c[1])
    end
  end)

  it("rest of the line: a closer or quote that belongs to the suggestion stays, a repeated one goes", function()
    local cases = {
      -- name, text, before, after, expected
      { "own ) inside auto-closed ()", "len(x)", "print(", ")", "len(x)" },
      { "own ] inside []", "a[0], b[1]", "t = [", "]", "a[0], b[1]" },
      { "own } inside {}", "x = { 1 }", "f({", "})", "x = { 1 }" },
      { "own quotes inside quotes", '" .. name .. "', 'local s = "', '"', '" .. name .. "' },
      { "own > of a generic", "Map<K, V>", "List<", ">", "Map<K, V>" },
      { "own > after padding", "Map<K, V>", "List< ", ">", "Map<K, V>" },
      { "padded generic", "Map< K, V >>", "List<", " >", "Map< K, V >" },
      { "repeated > before a space", "T>", "List<", " > ;", "T" },
      { "a comparison is no bracket", "x < y>", "f<", ">", "x < y" },
      { "repeated )", "a, b)", "f(", ")", "a, b" },
      { "repeated ) after an own one", "len(x))", "print(", ")", "len(x)" },
      { "only the first closer repeated", "len(x))", "f(g(", "))", "len(x)" },
      { "only the first closer before punctuation", "len(x))", "print(", ");", "len(x)" },
      { "quote before the remaining closers", 'hello"', 'print("', '");', "hello" },
      { "echo ends with the next block opener", "a}] {", "if flags[Key{X: ", "}] {", "a" },
      { "echo omits the space before a brace", "ready()){", "if (", ") {", "ready()" },
      { "echo adds a space before a semicolon", "g(x)) ;", "f(", ");", "g(x)" },
      { "repeated >", "String>", "List<", ">", "String" },
      { "an arrow is no bracket", "x => x.y>", "f<", ">", "x => x.y" },
      { "needed ): two brackets are open, one is closed", "x)", "f(g(", ")", "x)" },
      { "one ) too many of two", "x))", "f(g(", ")", "x)" },
      { "the bracket was opened on an earlier line", ", c)", "  b", ")", ", c" },
      { "own call, bracket opened earlier", ", f(c)", "  b", ")", ", f(c)" },
      { "repeated quote and )", 'hello")', 'print("', '")', "hello" },
      { "repeated after an own string", 'y" .. g("z")', 'f("', '")', 'y" .. g("z' },
      { "a bracket in a string opens nothing", '"(" .. x)', "f(", ")", '"(" .. x' },
      { "an apostrophe in a comment is no quote", "x)", "-- it's (", ")", "x" },
      { "closer and more", "len(x));", "print(", ");", "len(x)" },
      { "nothing but the rest", ")", "f(", ")", "" },
      { "nothing but a needed closer", ")", "f(g(x", ")", ")" },
      { "first line of several: own closer", "g(a)\n  more", "f(", ")", "g(a)\n  more" },
    }
    for _, c in ipairs(cases) do
      local out = pp.process(c[2], ctx({ before = c[3], after = c[4], multiline = c[2]:find("\n") ~= nil }))
      assert.equal(c[5], out, c[1])
    end
  end)

  it("closers already in the document: only at the same indentation", function()
    local cases = {
      -- name, text, ctx, expected
      {
        "the end of a block the suggestion opens, before the function's end",
        "if x then\n    return x\n  end",
        { before = "  ", next_lines = { "end" } },
        "if x then\n    return x\n  end",
      },
      {
        "only the outer end is already in the document",
        "\n  if x then\n    return x\n  end\nend",
        { before = "function f()", next_lines = { "end" } },
        "\n  if x then\n    return x\n  end",
      },
      {
        "the same with braces",
        "if (x) {\n    return x;\n  }",
        { before = "  ", next_lines = { "}" } },
        "if (x) {\n    return x;\n  }",
      },
      {
        "the end of the block the cursor is in",
        "return compute(x)\n  end",
        { before = "    ", next_lines = { "end" } },
        "return compute(x)\n  end",
      },
      { "only the missing end", "\n  end", { before = "    return 1", next_lines = { "end" } }, "\n  end" },
      { "the same end again (a line break first)", "\nend", { before = "  return 1", next_lines = { "end" } }, "" },
      { "the same end again (on the cursor line)", "end", { before = "  ", next_lines = { "  end" } }, "" },
      { "an end closing a one-liner", "end", { before = "    if x then y() ", next_lines = { "  end" } }, "end" },
      { "inline end before outer end)", "end", { before = "if ok then run() ", next_lines = { "end)" } }, "end" },
      {
        "tabs and spaces of the same width",
        "x()\n\t}",
        { before = "\t\t", next_lines = { "    }" }, tabstop = 4, expandtab = false },
        "x()",
      },
    }
    for _, c in ipairs(cases) do
      assert.equal(c[4], pp.process(c[2], ctx(c[3])), c[1])
    end
  end)

  it("uses all the following closing lines supplied by the engine", function()
    local doc = {}
    for level = 8, 0, -1 do
      doc[#doc + 1] = ("  "):rep(level) .. "end"
    end
    assert.equal("run()", pp.snip_closers("run()\n" .. table.concat(doc, "\n"), doc))
  end)

  it("keeps compound closers and the bodies of dedented clauses, then stops at unrelated code", function()
    local cases = {
      { "useEffect(() => {", "\n  run();\n}, []);" },
      { "  ", "run();\n}, [value]);" },
      { "", "}, []);" },
      { "try {", "\n  act();\n} catch (err) {\n  report(err);\n} finally {\n  clean();\n}" },
      { "", "} catch (err) {\n  report(err);\n}" },
      { "}", "\ncatch (err) {\n  report(err);\n}" },
      { "    ", "work()\nexcept ValueError:\n    recover()\nfinally:\n    clean()" },
      { "    ", "inside()\nelif retry:\n    retry_now()\nelse:\n    quit()" },
      { "  ", "run()\nelseif ready then\n  start()\nelse\n  wait()\nend" },
      { "", "if (x) {\n  a();\n} else if (y) {\n  b();\n}" },
      { "if [ -f a ]; then", "\n  x\nelif [ -f b ]; then\n  y\nelse\n  z\nfi" },
      { "if ($a) {", "\n    x();\n} elseif ($b) {\n    y();\n} else {\n    z();\n}" },
      { "if a", "\n  x\nelsif b\n  y\nelse\n  z\nend" },
      { "begin", "\n  x\nrescue Foo => e\n  y\nensure\n  z\nend" },
      { "", "rescue\n  recover\nensure\n  finish\nend" },
      { "if a:", "\n    x()\nelse:  # fallback\n    y()" },
    }
    for _, case in ipairs(cases) do
      local c = ctx({ before = case[1] })
      local raw = case[2] .. "\nunrelated()"
      assert.equal(case[2], pp.process(raw, c), raw)
      assert.equal(case[2], pp.preview(pp.partial(raw, c), c), raw)
      assert.same({ case[2], true }, { pp.partial(raw .. "\n", c) }, raw)
    end
    assert.equal("}, []);", pp.process("}, []);", ctx({ next_lines = { "}" } })))
    assert.equal("run();\n}, []);", pp.process("run();\n}, []);", ctx({ before = "  ", next_lines = { "}" } })))
    assert.equal("run();", pp.process("run();\n}, []);", ctx({ before = "  ", next_lines = { "}, []);" } })))
    assert.equal("return x", pp.process("return x\nelsewhere()", ctx({ before = "  " })))
    assert.equal("return x", pp.process("return x\nrescue_queue()", ctx({ before = "  " })))
    assert.equal("return x", pp.process("return x\nrescue()", ctx({ before = "  " })))
  end)

  it("stops before existing clauses and trims a bare closer only in the direction the document supplies", function()
    local cases = {
      -- before, document suffix, reply, expected insertion
      { "  ", { "", "else", "  b()", "end" }, "x()\nelse\n  y()\nend", "x()" },
      { "  ", { "  more()", "else", "  b()", "end" }, "x()\nelse\n  y()\nend", "x()" },
      { "    ", { "except ValueError:", "    b()" }, "a()\nexcept ValueError:\n    c()", "a()" },
      { "    ", { "else:  # existing" }, "a()\nelse:\n    b()", "a()" },
      { "  ", { "} catch (e) {" }, "a();\n} catch (err) {\n  b();\n}", "a();" },
      { "  ", { "} else {" }, "a();\n} else {\n  b();\n}", "a();" },
      { "", { "} else {" }, "} else {\n  b();\n}", "" },
      { "  ", { "} else {" }, "a();\n}", "a();" },
      { "  ", { "} else { // fallback" }, "a();\n}", "a();" },
      { "  ", { "}," }, "a: 1,\n}", "a: 1," },
      { "  ", { "});" }, "a();\n}", "a();" },
      { "", { "}," }, "}", "" },
      { "  ", { "end)" }, "a()\nend", "a()" },
      { "  ", { "endpoint()" }, "a()\nend", "a()\nend" },
      { "  ", { "}" }, "a();\n} else {\n  b();\n}", "a();\n} else {\n  b();" },
      { "  ", { "end" }, "x()\nelse\n  y()\nend", "x()\nelse\n  y()" },
      { "  ", { "} else {" }, "if (x) {\n    a();\n  }", "if (x) {\n    a();\n  }" },
      { "  ", { "else" }, "if x then\n    a()\n  else\n    b()\n  end", "if x then\n    a()\n  else\n    b()\n  end" },
    }
    for _, case in ipairs(cases) do
      local c = ctx({ before = case[1], next_lines = case[2] })
      assert.equal(case[4], pp.process(case[3], c), vim.inspect(case))
      local raw, stopped = pp.partial(case[3] .. "\nunrelated()\n", c)
      assert.is_true(stopped, vim.inspect(case))
      assert.equal(case[4], pp.preview(raw, c), vim.inspect(case))
    end
  end)

  it("normalizes a chat preamble only for a single-line insertion with a suffix", function()
    local c = ctx({ before = "count(a", after = ")", chat = true, multiline = false })
    assert.same({ "", false }, { pp.partial("\n", c) })
    assert.same({ ", b", false }, { pp.partial("\r\n, b", c) })
    assert.same({ ", b)", true }, { pp.partial("\n, b)\nmore", c) })
    assert.equal(", b", pp.process("\n, b)\nmore", c))
    assert.equal(", b", pp.preview("\r\n, b)", c))
    assert.equal(" + x", pp.process("\n + x", c))
    assert.equal("", pp.process("\n\nunrelated", c))
    c.chat = false
    assert.equal("", pp.process("\n, b", c))
    c.chat, c.after = true, ""
    assert.equal("", pp.process("\n, b", c))
    c.multiline = true
    assert.equal("\n    body()", pp.process("\n    body()", c))
  end)

  it("preview: the streamed text is shown as it would be if the reply ended there", function()
    local chat = { before = "local y = foo", chat = true }
    assert.equal("", pp.preview("fo", ctx(chat)), "may still repeat the typed word")
    assert.equal(".bar(", pp.preview("foo.bar(", ctx(chat)))
    assert.equal("bar(", pp.preview("bar(", ctx(chat)))
    assert.equal("a, b", pp.preview("a, b)", ctx({ before = "f(", after = ")", multiline = false })))
    assert.equal("arg", pp.preview("arg\r", ctx({ before = "f(", after = ")", multiline = false })))
    assert.equal("", pp.preview("\nreturn x", ctx({ before = "local x = 1", next_lines = { "return x" } })))
    assert.equal("foo()", pp.preview("foo()\n", ctx()))
  end)

  it("process_all dedupes after processing", function()
    assert.are.same({ "a", "b" }, pp.process_all({ "a ", "a", "", "b" }, ctx()))
  end)

  it("partial: single-line stops at the newline; multi-line stops at block end / max lines", function()
    assert.are.same({ "foo", false }, { pp.partial("foo", ctx({ multiline = false })) })
    assert.are.same({ "foo", true }, { pp.partial("foo\nba", ctx({ multiline = false })) })
    assert.are.same({ "a\nb", false }, { pp.partial("a\nb", ctx()) })
    local d, done = pp.partial("return 1\nend\nlocal z", ctx({ before = "  " }))
    assert.equal("return 1\nend", d)
    assert.is_true(done)
    d, done = pp.partial("1\n2\n3\n4\n", ctx({ max_lines = 2 }))
    assert.equal("1\n2", d)
    assert.is_true(done)
    assert.same({ "1\n2", true }, { pp.partial("1\n2\n", ctx({ max_lines = 2 })) })
    local limited = ctx({ before = "  ", max_lines = 3 })
    assert.same({ "x()\nend", true }, { pp.partial("x()\nend\nunrelated()\n", limited) })
  end)

  it("does not end a stream at a chat model's echo of the preceding closer", function()
    local c = ctx({ before = "  })", chat = true })
    local reply = "})\n  .map(fn)"
    assert.same({ reply, false }, { pp.partial(reply, c) })
    local raw, stopped = pp.partial(reply .. "\nnext()\n", c)
    assert.is_true(stopped)
    assert.equal("\n  .map(fn)", pp.preview(raw, c))
  end)

  it("is_repetitive / tokens", function()
    assert.are.same({ "a", ".", "b", "(", ")" }, pp.tokens("a.b ()"))
    assert.is_true(pp.is_repetitive(string.rep("ab ", 20)))
    assert.is_false(pp.is_repetitive("local function foo(a, b) return a + b end"))
  end)

  it("is_closer", function()
    for _, l in ipairs({ "}", "  end", ")", "  });", "fi", "</div>", "} else {" }) do
      assert.is_true(pp.is_closer(l), l)
    end
    for _, l in ipairs({ "x = 1", "endpoint()", "return" }) do
      assert.is_false(pp.is_closer(l), l)
    end
  end)
end)

describe("complete.cache", function()
  local Cache
  before_each(function()
    h.reset()
    Cache = require("slop.modules.complete.cache")
  end)

  it("serves typed-through and backspaced prefixes with equal suffix", function()
    local c = Cache.new(3)
    c:put("local x = ", "\nend", { "foo(1)", "bar" })
    assert.are.same({ "foo(1)", "bar" }, c:get("local x = ", "\nend"))
    assert.are.same({ "o(1)" }, c:get("local x = fo", "\nend"))
    assert.is_nil(c:get("local x = foo(1)", "\nend"))
    assert.is_nil(c:get("local x = fo", "\nother"))
    assert.is_nil(c:get("local y = ", "\nend"))
  end)

  it("LRU size and replace", function()
    local c = Cache.new(2)
    c:put("a", "", { "1" })
    c:put("b", "", { "2" })
    c:put("c", "", { "3" })
    assert.is_nil(c:get("a", ""))
    c:put("b", "", { "22" })
    assert.are.same({ "22" }, c:get("b", ""))
    assert.equal(2, #c.entries)
    c:put("z", "", {})
    assert.equal(2, #c.entries)
    c:clear()
    assert.is_nil(c:get("b", ""))
  end)
end)
