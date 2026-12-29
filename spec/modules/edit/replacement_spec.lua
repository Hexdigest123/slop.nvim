local h = require("helpers")

describe("edit replacement protocol", function()
  local R
  before_each(function()
    h.reset()
    R = require("slop.modules.edit.replacement")
  end)

  describe("from_tag", function()
    it("takes the last complete block and trims one newline at each edge", function()
      local msg =
        "Sure.\n<slop:replacement>\nold\n</slop:replacement>\nBetter:\n<slop:replacement>\n  a\n  b\n</slop:replacement>"
      assert.equal("  a\n  b", R.from_tag(msg))
    end)

    it("accepts a missing slop: prefix on the closing tag and keeps the last complete answer", function()
      local first = "<slop:replacement>\nshort int g = 12;\n</replacement> I added NAND and NOR."
      local code = 'short int g = 53;\n  printf("NOR 0b%08b\\n", ~(g | h) & 0xFF);'
      local second = "<slop:replacement>\n" .. code .. "\n</replacement> "
      assert.equal("short int g = 12;", R.from_tag(first))
      assert.same({ code, "tag" }, { R.extract(first .. "\n\n" .. second, { old_text = "short int g = 0;" }) })
      assert.equal(code, R.from_tag("<slop:replacement>old</slop:replacement>\n" .. second))
      assert.equal(code, R.from_tag(second .. "\n<slop:replacement>\ncut off"))
    end)

    it("accepts a short close at the end or before an explanation mentioning the full close", function()
      assert.equal("inline", R.from_tag("<slop:replacement>inline</replacement>"))
      assert.equal("x", R.from_tag("<slop:replacement>\r\nx\r\n  </replacement>\r\n"))
      assert.equal("x", R.from_tag("<slop:replacement>\nx\n</replacement> I closed with </slop:replacement>."))
    end)

    it("preserves literal replacement tags in code and still requires an opening slop: tag", function()
      local xml = "<replacement>value</replacement>\n<other/>"
      assert.equal(xml, R.from_tag("<slop:replacement>\n" .. xml .. "\n</slop:replacement>"))
      assert.is_nil(R.from_tag(xml))
      for _, partial in ipairs({
        'print("</replacement>")',
        'print("</replacement> is a tag")',
        '<replacement id="1">\nvalue\n</replacement>\n<other',
        "x\n</replacement",
      }) do
        local t, err = R.from_tag("<slop:replacement>\n" .. partial)
        assert.is_nil(t)
        assert.equal("unterminated", err)
      end
    end)

    it("unwraps a fence that wraps the whole block, keeps empty blocks", function()
      assert.equal("x = 1", R.from_tag("<slop:replacement>\n```lua\nx = 1\n```\n</slop:replacement>"))
      assert.equal("x = 1", R.from_tag("<slop:replacement>\r\n```lua\r\nx = 1```\r\n</slop:replacement>"))
      assert.equal("", R.from_tag("<slop:replacement>\n</slop:replacement>"))
      assert.equal("inline", R.from_tag("<slop:replacement>inline</slop:replacement>"))
    end)

    it("reports unterminated blocks", function()
      local t, err = R.from_tag("<slop:replacement>\nhalf")
      assert.is_nil(t)
      assert.equal("unterminated", err)
      assert.is_nil(R.from_tag("no tags"))
    end)

    it("refuses nested tags even when the outer close is missing or a fallback is available", function()
      local inner = "<slop:replacement>inner</slop:replacement>"
      for _, msg in ipairs({
        "<slop:replacement>outer" .. inner,
        "Suggested:\n  <slop:replacement>\n" .. inner .. "\n</replacement>",
        "Here: <slop:replacement>outer" .. inner .. "end</slop:replacement>",
      }) do
        local text, err = R.extract(msg, { old_text = "x" }, { { oldText = "x", newText = "fallback" } })
        assert.is_nil(text)
        assert.matches("nested", err)
      end
    end)

    it("takes the innermost opening tag when the answer mentions the tag in prose", function()
      local msg =
        "I put the new code in the <slop:replacement> block below.\n<slop:replacement>\nx = 2\n</slop:replacement>"
      assert.equal("x = 2", R.from_tag(msg))
      assert.same({ "x = 2", "tag" }, { R.extract(msg, { old_text = "x = 1" }) })
    end)

    it("keeps the fences of a region that is itself one fenced block", function()
      local msg = "Done.\n<slop:replacement>\n```lua\nprint(2)\n```\n</slop:replacement>"
      assert.same({ "```lua\nprint(2)\n```", "tag" }, { R.extract(msg, { old_text = "```lua\nprint(1)\n```" }) })
      assert.same({ "print(2)", "tag" }, { R.extract(msg, { old_text = "print(1)" }) })
    end)
  end)

  it("from_fence takes the last fenced block", function()
    assert.equal("two", R.from_fence("```\none\n```\ntext\n```lua\ntwo\n```\n"))
    assert.is_nil(R.from_fence("nothing"))
  end)

  describe("from_diffs", function()
    local ctx =
      { path = "/p/a.lua", old_text = "local a = 1\nlocal b = 2", file_before = "-- head\n", file_after = "\n-- tail" }

    it("applies a fragment diff that occurs once in the region", function()
      local d = { { path = "/p/a.lua", oldText = "b = 2", newText = "b = 3" } }
      assert.equal("local a = 1\nlocal b = 3", R.from_diffs(d, ctx))
    end)

    it("counts overlapping occurrences when checking an ACP fragment", function()
      assert.is_nil(R.from_diffs({ { oldText = "aa", newText = "X" } }, { old_text = "aaa" }))
    end)

    it("cuts a whole-file diff down to the region", function()
      local d = { { path = "/p/a.lua", oldText = "whatever", newText = "-- head\nNEW\n-- tail" } }
      assert.equal("NEW", R.from_diffs(d, ctx))
      -- agents send file contents with the final newline; buffer text never ends in one
      d = { { path = "/p/a.lua", oldText = "whatever", newText = "-- head\nNEW\n-- tail\n" } }
      assert.equal("NEW", R.from_diffs(d, ctx))
      -- a buffer whose last line is empty, with and without the file's final newline in the diff
      local ectx = vim.tbl_extend("force", ctx, { file_after = "\n-- tail\n" })
      d = { { path = "/p/a.lua", oldText = "whatever", newText = "-- head\nNEW\n-- tail\n\n" } }
      assert.equal("NEW", R.from_diffs(d, ectx))
      d = { { path = "/p/a.lua", oldText = "whatever", newText = "-- head\nNEW\n-- tail\n" } }
      assert.equal("NEW", R.from_diffs(d, ectx))
      -- a region at the end of the file gets no stray final newline (with nothing behind the region to vouch for a
      -- whole-file text, the diff's old text has to be the file)
      local tctx = vim.tbl_extend("force", ctx, { file_after = "" })
      local file = "-- head\nlocal a = 1\nlocal b = 2"
      d = { { path = "/p/a.lua", oldText = file .. "\n", newText = "-- head\nNEW\n" } }
      assert.equal("NEW", R.from_diffs(d, tctx))
      d = { { path = "/p/a.lua", oldText = file, newText = "-- head\nNEW" } }
      assert.equal("NEW", R.from_diffs(d, tctx))
      -- the agent has no old text for a file it writes anew: its text is the whole file
      d = { { path = "/p/a.lua", newText = "-- head\nNEW\n" } }
      assert.equal("NEW", R.from_diffs(d, tctx))
    end)

    it("a fragment that is not found exactly once is no whole-file text (region = the whole buffer)", function()
      local whole = {
        path = "/p/a.lua",
        old_text = "local a = 1\nlocal b = 1\nprint(a + b)",
        file_before = "",
        file_after = "",
      }
      -- occurs twice (a replace-all edit)
      assert.is_nil(R.from_diffs({ { path = "/p/a.lua", oldText = " = 1", newText = " = 2" } }, whole))
      -- not in the buffer (other whitespace, unsaved changes)
      local d = { { path = "/p/a.lua", oldText = "print( a + b )", newText = "print(a * b)" } }
      assert.is_nil(R.from_diffs(d, whole))
      -- a region up to the end of the file: the same
      local tail = vim.tbl_extend("force", whole, { file_before = "-- head\n" })
      assert.is_nil(R.from_diffs({ { path = "/p/a.lua", oldText = "nope", newText = "-- head\nprint(1)" } }, tail))
      -- the real whole-file diff still works, with or without the file's final newline
      local new = "local a = 2\nlocal b = 2\nprint(a + b)"
      assert.equal(new, R.from_diffs({ { path = "/p/a.lua", oldText = whole.old_text, newText = new } }, whole))
      d = { { path = "/p/a.lua", oldText = whole.old_text .. "\n", newText = new .. "\n" } }
      assert.equal(new, R.from_diffs(d, whole))
    end)

    it("applies a retried edit once", function()
      local d = { path = "/p/a.lua", oldText = "local b = 2", newText = "local b = 2\nlocal c = 3" }
      assert.equal("local a = 1\nlocal b = 2\nlocal c = 3", R.from_diffs({ d, vim.deepcopy(d) }, ctx))
      -- retried on a whole-buffer region: the second copy finds nothing to replace and must not replace everything
      local whole = { path = "/p/a.lua", old_text = "local a = 1\nprint(a)", file_before = "", file_after = "" }
      local e = { path = "/p/a.lua", oldText = "print(a)", newText = "print(a * 2)" }
      assert.equal("local a = 1\nprint(a * 2)", R.from_diffs({ e, vim.deepcopy(e) }, whole))
      -- two different edits both apply
      local f = { path = "/p/a.lua", oldText = "local a = 1", newText = "local a = 5" }
      assert.equal("local a = 5\nprint(a * 2)", R.from_diffs({ e, f }, whole))
    end)

    it("ignores other files and unmatched diffs", function()
      assert.is_nil(R.from_diffs({ { path = "/p/b.lua", oldText = "b = 2", newText = "x" } }, ctx))
      assert.is_nil(R.from_diffs({ { path = "/p/a.lua", oldText = "zzz", newText = "x" } }, ctx))
    end)
  end)

  it("extract falls back tag -> diff -> fence -> error", function()
    local ctx = { path = "/a", old_text = "x" }
    assert.same({ "1", "tag" }, { R.extract("<slop:replacement>1</slop:replacement>\n```\n2\n```", ctx) })
    assert.same({ "y", "diff" }, { R.extract("```\n2\n```", ctx, { { path = "/a", oldText = "x", newText = "y" } }) })
    assert.same({ "2", "fence" }, { R.extract("here:\n```\n2\n```", ctx) })
    local t, err = R.extract("I cannot", ctx)
    assert.is_nil(t)
    assert.matches("did not return", err)
    t, err = R.extract("<slop:replacement>\ncut off", ctx)
    assert.matches("truncated", err)
  end)

  it("never falls back to a rejected diff or inner fence after an unterminated tag", function()
    local msg = "<slop:replacement>\n# Build\n```sh\nmake build\n```\n"
    local t, err = R.extract(msg, { old_text = "x" }, { { oldText = "x", newText = "y" } })
    assert.is_nil(t)
    assert.matches("truncated", err)
    assert.is_nil((R.extract(msg, { old_text = "x" })))
  end)

  describe("validate", function()
    it("normalises CRLF and the trailing newline of linewise regions", function()
      assert.same({ "a", "b" }, R.validate("a\r\nb\n", { old_text = "x", linewise = true }))
      assert.same({ "a", "" }, R.validate("a\n", { old_text = "x", linewise = false }))
      assert.same({}, R.validate("", { old_text = "x", linewise = true }))
      -- a region ending with an empty line: the final newline is that line
      assert.same({ "B", "" }, R.validate("B\n", { old_text = "b\n", linewise = true }))
    end)

    it("rejects nested tags and secret placeholders the original did not contain", function()
      assert.is_nil((R.validate("<slop:replacement>", { old_text = "", linewise = true })))
      local _, err = R.validate("token = <redacted>", { old_text = "token = x", linewise = true })
      assert.matches("placeholder", err)
      assert.same({ "a <redacted>" }, R.validate("a <redacted>", { old_text = "a <redacted>", linewise = true }))
    end)

    it("restores a dropped base indentation", function()
      local old = "    if x then\n      y()\n    end"
      assert.same(
        { "    if x then", "      z()", "", "    end" },
        R.validate("if x then\n  z()\n\nend", { old_text = old, linewise = true })
      )
      assert.same({ "  kept" }, R.validate("  kept", { old_text = "    a", linewise = true }))
      -- nested lines of an answer that lost its base stand as deep as outer lines of the region did
      local nested = "if a then\n    if c then\n        b()\n    end\nend"
      assert.same(
        { "    if a then", "        if c then", "            b()", "        end", "    end" },
        R.validate(nested, { old_text = "    if a then\n        b()\n    end", linewise = true })
      )
    end)

    it("leaves an answer alone that kept its indentation and has a line that belongs at column 0", function()
      local function kept(old, new)
        assert.same(vim.split(new, "\n", { plain = true }), R.validate(new, { old_text = old, linewise = true }))
      end
      -- a heredoc: its body and terminator must stay at column 0
      kept(
        '  if [ -n "$1" ]; then\n    echo deploying\n  fi',
        '  if [ -n "$1" ]; then\n    cat <<EOF\ndeploying $1\nEOF\n  fi'
      )
      -- C: a label and preprocessor lines
      kept(
        "\tint r = g();\n\treturn r;",
        "\tint r = g();\n\tif (r < 0)\n\t\tgoto out;\n#ifdef DEBUG\n\tlog(r);\n#endif\nout:\n\treturn r;"
      )
      -- the first line is rewritten: the lines the answer shares with the region tell
      kept("    foo();\n    bar();", "    baz();\n#ifdef DEBUG\n    bar();\n#endif")
      -- nothing in common with the region: an indented first line means nothing was dropped
      kept("  local s = 1", "  local s = [[\ntext\n]]")
    end)
  end)

  describe("presets", function()
    it("merges user presets, removes false ones and parses #name", function()
      local P = require("slop.modules.edit.presets")
      local all = P.all({ explain = false, mine = { prompt = "Do it", desc = "mine" }, fix = { agent = "claude" } })
      assert.is_nil(all.explain)
      assert.equal("Do it", all.mine.prompt)
      assert.equal("claude", all.fix.agent)
      assert.is_true(all.fix.diagnostics)
      assert.equal("float", P.all().explain.sink)
      assert.equal("scratch", P.all().tests.sink)
      assert.same({ "mine", "extra words" }, { P.parse("#mine extra words", all) })
      assert.same({ nil, "#nope x" }, { P.parse("#nope x", all) })
      assert.truthy(vim.tbl_contains(P.names(), "optimize"))
    end)
  end)

  describe("prompt", function()
    it("contains the protocol, region, context, rules, diagnostics and files", function()
      local P = require("slop.modules.edit.prompt")
      local blocks, text = P.build({
        sink = "diff",
        path = "/r/a.lua",
        rel = "a.lua",
        filetype = "lua",
        srow = 3,
        erow = 4,
        region = { "x = 1", "y = 2" },
        before = { "-- before" },
        after = { "-- after" },
        instruction = "rename",
        rules = { { rel = "AGENTS.md", text = "use tabs" } },
        files = { { path = "/r/b.lua", rel = "b.lua", text = "B" } },
        diagnostics = { "line 4: [ERROR] boom" },
      })
      assert.equal(1, #blocks)
      for _, needle in ipairs({
        "<slop:replacement>",
        "lines 4-5",
        "<region>\nx = 1\ny = 2\n</region>",
        "<before>\n-- before\n</before>",
        '<project_rules path="AGENTS.md">\nuse tabs',
        '<file path="b.lua">\nB\n</file>',
        "line 4: [ERROR] boom",
        "Instruction: rename",
        "Do NOT edit, create, delete or move files",
      }) do
        assert.truthy(text:find(needle, 1, true), needle)
      end
      local eblocks = P.build({
        sink = "float",
        path = "/r/a.lua",
        rel = "a.lua",
        filetype = "lua",
        srow = 0,
        erow = 0,
        scol = 2,
        ecol = 5,
        region = { "abc" },
        before = {},
        after = {},
        instruction = "why?",
        files = { { path = "/r/b.lua", rel = "b.lua", text = "B" } },
        embedded = true,
      })
      assert.equal(2, #eblocks)
      assert.equal("resource", eblocks[2].type)
      assert.matches("Markdown", eblocks[1].text)
      assert.matches("byte column 3", eblocks[1].text)
      assert.equal(
        "Explain it\n\nAdditional instructions from the user: briefly",
        P.instruction({ prompt = "Explain it" }, " briefly ")
      )
    end)

    it("a preset without a prompt falls back to the user's text", function()
      local P = require("slop.modules.edit.prompt")
      assert.equal("do it", P.instruction({ name = "mine" }, " do it "))
      assert.equal("", P.instruction({ name = "mine" }, nil))
    end)
  end)
end)
