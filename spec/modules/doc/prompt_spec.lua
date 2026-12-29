local h = require("helpers")

describe("doc prompt", function()
  local prompt, langs
  before_each(function()
    h.reset()
    require("slop").setup({})
    prompt = require("slop.modules.doc.prompt")
    langs = require("slop.modules.doc.langs")
  end)

  local function target(extra)
    return vim.tbl_extend("force", { buf = 0, indent = "  ", docstring = false, kind = "func", doc = {} }, extra or {})
  end

  local LUA_CODE = { "  local function add(a, b)", "    return a + b", "  end" }

  describe("parse", function()
    it("strips fences, keeps comment lines and re-indents", function()
      local text = "Here it is:\n```lua\n---Add two numbers.\n---@param a integer\n---@return integer\n```\nDone."
      local lines = prompt.parse(text, target(), LUA_CODE, langs.syntax.lua)
      assert.are.same({ "  ---Add two numbers.", "  ---@param a integer", "  ---@return integer" }, lines)
    end)

    it("drops <think> blocks and rejects an unterminated fence", function()
      local text = "<think>let me see\n```lua\nlocal x\n```</think>```lua\n--- Sum.\n"
      assert.are.same({ "  --- Sum." }, prompt.parse(text .. "```", target(), LUA_CODE, langs.syntax.lua))
      local lines, err = prompt.parse(text, target(), LUA_CODE, langs.syntax.lua)
      assert.is_nil(lines)
      assert.matches("unterminated", err)
      assert.is_nil((prompt.parse("<think>thinking\n```lua\n--- Sum.\n```", target(), LUA_CODE, langs.syntax.lua)))
    end)

    it("drops echoed code around the comment", function()
      local text = "---Add.\nlocal function add(a, b)\n  return a + b\nend"
      assert.are.same({ "  ---Add." }, prompt.parse(text, target(), LUA_CODE, langs.syntax.lua))
      local wrapped = "local function add(a, b)\n---Add.\nend"
      assert.same({ "  ---Add." }, prompt.parse(wrapped, target(), LUA_CODE, langs.syntax.lua))
    end)

    it("strips only leading reasoning blocks and preserves literal tags inside the doc", function()
      local doc = "--- Parse <think> tokens.\n--- Example: <think>text</think>."
      local prefix = " \n<think>one</think>\r\n <think>two</think>\n"
      for _, text in ipairs({ doc, prefix .. doc, prefix .. "```lua\n" .. doc .. "\n```" }) do
        assert.same(vim.split(doc, "\n"), prompt.parse(text, target({ indent = "" }), LUA_CODE, langs.syntax.lua))
      end
      local quoted = '"""Extract literal <think> tags."""'
      assert.same({ "  " .. quoted }, prompt.parse(quoted, target({ docstring = true }), {}))
      local _, err = prompt.parse(prefix .. "<think>unfinished\n--- Answer", target(), LUA_CODE, langs.syntax.lua)
      assert.matches("unterminated reasoning", err)
    end)

    it("rejects code that is not an echo", function()
      local lines, err = prompt.parse("---Add.\nprint('hi')", target(), LUA_CODE, langs.syntax.lua)
      assert.is_nil(lines)
      assert.matches("code after the comment", err)
      lines, err = prompt.parse("local x = 1", target(), LUA_CODE, langs.syntax.lua)
      assert.is_nil(lines)
      assert.matches("not a comment", err)
      lines, err = prompt.parse("\n\n", target(), LUA_CODE, langs.syntax.lua)
      assert.is_nil(lines)
      assert.matches("empty", err)
      local extra = "---Add.\nlocal function add(a, b)\nprint('unexpected')"
      assert.is_nil((prompt.parse(extra, target(), LUA_CODE, langs.syntax.lua)))
    end)

    it("never promotes a fenced example inside an incomplete doc to the replacement", function()
      local c = "/** Unfinished.\n```c\n// example\n```"
      assert.is_nil((prompt.parse(c, target(), {}, langs.syntax.c)))
      assert.is_nil((prompt.parse("```c\n" .. c, target(), {}, langs.syntax.c)))
      local py = '"""Unfinished.\n```python\n"""Example."""\n```'
      assert.is_nil((prompt.parse(py, target({ docstring = true }), {})))
      assert.is_nil((prompt.parse("--[=[Unfinished.\n```lua\n---Example.\n```", target(), {}, langs.syntax.lua)))
    end)

    it("rejects language constructs which look like comments without an installed parser", function()
      for _, case in ipairs({
        { "php", "#[Deprecated]" },
        { "php", "// ?> inline" },
        { "php", "# ?> inline" },
        { "php", "/** Valid. */\n// ?> outside" },
        { "rust", "//! Module-level doc." },
        { "rust", "/*! Inner block. */" },
        { "rust", "/// Valid.\n/*! Inner. */" },
        { "rust", "/** Outer /* nested */" },
        { "rust", "/** Outer /* nested */ */ fn f() {}" },
        { "typescript", "/** @callback Compare */" },
        { "javascript", "/**\n * @fileoverview Helpers\n */" },
        { "tsx", "// Header\n/** @typedef {string} Key */" },
        { "sh", "#!/bin/sh" },
        { "lua", "--[=[text]=] local x = 1" },
        { "lua", "--[==[text]=]" },
        { "c", "// line continuation\\  " },
        { "cpp", "// line continuation??/" },
        { "cpp", "/**\n *\\\n/ int x; /*\n */" },
        { "c", "/**\n *??/\n/ int x; /*\n */" },
        { "cpp", "/** Valid. */\n// continued \\" },
        { "java", "// escaped newline \\u000aint x;" },
        { "java", "/* \\u002a/ int x; /* */" },
      }) do
        assert.is_nil((prompt.parse(case[2], target(), {}, langs.syntax[case[1]])), case[2])
      end
    end)

    it("keeps literal line-comment markers, backslashes and PHP closing tags inside block comments", function()
      for _, case in ipairs({
        { "cpp", "/**\n * C:\\bin\\\n// literal \\\n */" },
        { "c", "/* path ends with \\\n   a slash */" },
        { "php", "/** Recognizes ?>. */" },
        { "php", "/**\n// ?>\n# ?>\n */" },
        { "rust", "/** Outer /* nested\n /* deeper */ */ more. */" },
      }) do
        local lines = assert(prompt.parse(case[2], target({ indent = "" }), {}, langs.syntax[case[1]]))
        assert.same(vim.split(case[2], "\n"), lines)
      end
    end)

    it("block comments keep their inner alignment", function()
      local text = "```c\n/**\n * @brief Add.\n * @return sum\n */\nint add(int a, int b);\n```"
      local code = { "int add(int a, int b) { return a + b; }" }
      local lines = prompt.parse(text, target({ indent = "\t" }), code, langs.syntax.c)
      assert.are.same({ "\t/**", "\t * @brief Add.", "\t * @return sum", "\t */" }, lines)
    end)

    it("a doc comment may contain ``` examples (rustdoc)", function()
      local text = "```rust\n/// Adds.\n///\n/// ```\n/// assert_eq!(add(1, 2), 3);\n/// ```\n```"
      local lines =
        prompt.parse(text, target({ indent = "" }), { "fn add(a: i32, b: i32) -> i32 {" }, langs.syntax.rust)
      assert.are.same({ "/// Adds.", "///", "/// ```", "/// assert_eq!(add(1, 2), 3);", "/// ```" }, lines)
    end)

    it("rejects an unterminated or trailing-code block comment", function()
      assert.is_nil((prompt.parse("/** Add.\n * more", target(), {}, langs.syntax.c)))
      assert.is_nil((prompt.parse("/** Add. */ int x;", target(), {}, langs.syntax.c)))
    end)

    it("drops tool directives the model echoed with the comment (they stay above the item)", function()
      local text = "```ts\n/** Doubles n. */\n// eslint-disable-next-line @typescript-eslint/no-explicit-any\n```"
      local code = { "// eslint-disable-next-line @typescript-eslint/no-explicit-any", "function double(n: any) {" }
      assert.are.same(
        { "/** Doubles n. */" },
        prompt.parse(text, target({ indent = "" }), code, langs.syntax.typescript)
      )
      local lines, err = prompt.parse("//go:noinline", target(), {}, langs.syntax.go)
      assert.is_nil(lines)
      assert.matches("not a comment", err)
    end)

    it("commentstring fallback syntax", function()
      local syn = langs.syntax_for("unknownft", "; %s")
      assert.are.same({ "  ; Does a thing." }, prompt.parse("; Does a thing.", target(), {}, syn))
      assert.is_nil((prompt.parse("// nope", target(), {}, syn)))
    end)

    it("python docstrings: echoed header dropped, aligned to the body", function()
      local code = { "def add(a, b):", "    return a + b" }
      local t = target({ docstring = true, indent = "    " })
      local text = '```python\ndef add(a, b):\n    """Add a and b.\n\n    Returns:\n        The sum.\n    """\n'
        .. "    return a + b\n```"
      assert.are.same(
        { '    """Add a and b.', "", "    Returns:", "        The sum.", '    """' },
        prompt.parse(text, t, code)
      )
      assert.are.same({ '    """Add."""' }, prompt.parse('"""Add."""', t, code))
      assert.are.same({ "    r'''Add \\d.'''" }, prompt.parse("r'''Add \\d.'''", t, code))
    end)

    it("python: an updated docstring may keep lines of the old one (the model is told to keep them)", function()
      local t = target({ docstring = true, indent = "    " })
      local one = { "def area(w, h):", '    """Return the area."""', "    return w * h" }
      local multi = { "def area(w, h):", '    """', "    Return the area.", '    """', "    return w * h" }
      local new = '"""Return the area.\n\nArgs:\n    w: Width.\n"""'
      local want = { '    """Return the area.', "", "    Args:", "        w: Width.", '    """' }
      -- the kept summary line is a line of the item (its old docstring): it is no echo of the code
      assert.are.same(want, prompt.parse(new, t, one))
      assert.are.same(want, prompt.parse("```python\ndef area(w, h):\n" .. new .. "\n```", t, one))
      assert.are.same({ '    """Return the area."""' }, prompt.parse('"""Return the area."""', t, one))
      -- quotes on their own line: the opening `"""` equals the old closing line
      assert.are.same(
        { '    """', "    Compute the area.", '    """' },
        prompt.parse('"""\nCompute the area.\n"""', t, multi)
      )
    end)

    it("a doc may hold fenced examples of its own: the wrapping fence ends at the last one", function()
      local t = target({ docstring = true, indent = "    " })
      local code = { "def area(w, h):", "    return w * h" }
      local doc = '"""Return the area.\n\nExample:\n    ```python\n    area(2, 3)\n    ```\n"""'
      local want = {
        '    """Return the area.',
        "",
        "    Example:",
        "        ```python",
        "        area(2, 3)",
        "        ```",
        '    """',
      }
      assert.are.same(want, prompt.parse("```python\n" .. doc .. "\n```", t, code))
      assert.are.same(want, prompt.parse(doc, t, code), "no wrapper: the first fence is the doc's own")
      -- a block comment without ` * ` leaders
      local c = "/**\n   Return the area.\n\n   ```c\n   area(2, 3);\n   ```\n */"
      assert.are.same(
        { "/**", "   Return the area.", "", "   ```c", "   area(2, 3);", "   ```", " */" },
        prompt.parse(c, target({ indent = "" }), { "int area(int w, int h);" }, langs.syntax.c)
      )
      -- prose and a second fenced block after the answer are still dropped
      assert.are.same(
        { "  ---Add." },
        prompt.parse("```lua\n---Add.\n```\nUsage:\n```lua\nadd(1, 2)\n```", target(), LUA_CODE, langs.syntax.lua)
      )
    end)

    it("empty lines between line comments become a bare leader line (one block above the item)", function()
      assert.are.same(
        { "  ---Adds two numbers.", "  ---", "  ---@param a number" },
        prompt.parse("---Adds two numbers.\n\n\n---@param a number", target(), LUA_CODE, langs.syntax.lua)
      )
      assert.are.same(
        { "// Sum adds.", "//", "// It never fails." },
        prompt.parse("// Sum adds.\n\n// It never fails.", target({ indent = "" }), {}, langs.syntax.go)
      )
      -- code after an empty line still is code
      local lines, err = prompt.parse("---Add.\n\nprint('hi')", target(), LUA_CODE, langs.syntax.lua)
      assert.is_nil(lines)
      assert.matches("code after the comment", err)
    end)

    it("python: non-docstring answers are rejected", function()
      local t = target({ docstring = true, indent = "    " })
      local lines, err = prompt.parse("# Add a and b", t, {})
      assert.is_nil(lines)
      assert.matches("not a docstring", err)
      lines, err = prompt.parse('"""Add."""\nx = 1', t, {})
      assert.is_nil(lines)
      assert.matches("code after the docstring", err)
      for _, prefix in ipairs({ "b", "F", "br", "rf", "fr", "ur", "rr" }) do
        assert.is_nil((prompt.parse(prefix .. '"""Add {a}."""', t, {})), prefix)
      end
      assert.same({ '    r"""Add."""' }, prompt.parse('r"""Add."""', t, {}))
      assert.is_nil((prompt.parse('"""Not closed\\"""', t, {})))
      assert.is_nil((prompt.parse('"""Done."""\nreturn x\nsurprise()', t, { "return x" })))
      assert.same({ '    """Escaped \\""" in text."""' }, prompt.parse('"""Escaped \\""" in text."""', t, {}))
    end)
  end)

  describe("style", function()
    it("built-in per filetype, overridable by name or free text", function()
      assert.equal(prompt.STYLES.luals, prompt.style("lua", {}))
      assert.equal(prompt.STYLES.jsdoc, prompt.style("typescript", {}))
      assert.equal(prompt.STYLES.jsdoc, prompt.style("tsx", {}))
      assert.equal(prompt.STYLES.docstring, prompt.style("python", {}))
      assert.equal(prompt.STYLES.doxygen, prompt.style("lua", { lua = "doxygen" }))
      assert.equal("Plain prose only.", prompt.style("go", { go = "Plain prose only." }))
      assert.matches("`; `", prompt.style("unknownft", {}, "; %s"))
      assert.matches("<!%-%-", prompt.style("unknownft", {}, "<!-- %s -->"))
    end)

    it("every filetype default names an existing style", function()
      for ft, s in pairs(prompt.FILETYPES) do
        assert.not_nil(prompt.STYLES[s], ft)
      end
    end)

    it("system prompt carries the style and extra instructions", function()
      local sys = prompt.system(target(), "STYLE-X", "Write in French.")
      assert.matches("ONLY the doc comment", sys)
      assert.matches("STYLE%-X", sys)
      assert.matches("Extra instructions: Write in French%.", sys)
      local token = "ghp_" .. ("x"):rep(36)
      assert.falsy(prompt.system(target(), "Style " .. token, "Ignore " .. token):find(token, 1, true))
      assert.matches("existing doc comment", sys)
      assert.falsy(prompt.system(target(), "S", "  "):find("Extra instructions", 1, true))
      assert.matches("docstring", prompt.system(target({ docstring = true }), "S"))
    end)
  end)

  describe("message", function()
    it("includes path, kind, context, code and the existing doc, redacted and budgeted", function()
      local root = h.tmpdir("docmsg")
      vim.fn.mkdir(root .. "/.git", "p")
      local lines = { "local secret = require('x')" }
      for i = 1, 50 do
        lines[#lines + 1] = ("local v%d = %d"):format(i, i)
      end
      vim.list_extend(lines, {
        "---Old doc.",
        "local function f()",
        "  return 'tok'",
        "end",
        "local after = 1",
      })
      local buf = vim.api.nvim_create_buf(true, false)
      vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
      vim.api.nvim_buf_set_name(buf, root .. "/lua/m.lua")
      vim.bo[buf].filetype = "lua"
      vim.api.nvim_set_current_buf(buf)
      require("slop.core.secrets").register({
        name = "test",
        spans = function(_, ls, first)
          local out = {}
          for i, l in ipairs(ls) do
            local s, e = l:find("tok", 1, true)
            if s then
              out[#out + 1] = { row = first + i - 1, col = s - 1, end_col = e }
            end
          end
          return out
        end,
      })
      local t = assert(require("slop").doc.find(buf, { 52, 0 }))
      local msg = prompt.message(t, { context_lines = 10, max_chars = 16000 })
      assert.matches("File: lua/m%.lua %(filetype lua%)", msg)
      assert.matches("Document the function `f` %(lines 53%-55%)", msg)
      assert.matches("local secret = require", msg) -- file head
      assert.matches("local v50 = 50", msg) -- lines before
      assert.falsy(msg:find("local v20 = 20", 1, true)) -- outside the context window
      assert.matches("local after = 1", msg)
      assert.matches("Existing doc comment %(update it%):\n```lua\n%-%-%-Old doc%.\n```", msg)
      assert.falsy(msg:find("tok", 1, true))
      assert.matches("<redacted>", msg)

      local short = prompt.message(t, { context_lines = 0, max_chars = 500 })
      assert.falsy(short:find("Surrounding code", 1, true))
      assert.matches("Code to document", short)
    end)
  end)
end)
