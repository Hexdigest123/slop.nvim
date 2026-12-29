local api = vim.api
local fuzz = require("fuzz")
local h = require("helpers")

vim.opt.rtp:append(vim.fn.expand("~/.local/share/nvim/site"))

local function available(lang)
  local ok, added = pcall(vim.treesitter.language.add, lang)
  return ok and added
end

describe("doc properties", function()
  local buf, doc, reply, message
  before_each(function()
    h.reset()
    vim.notify = function() end
    require("slop").setup({ ai = h.mock_api() })
    require("slop.services.ai.backend").request = function(_, _, req)
      reply, message = req.on_done, req.messages[1].content
      return { cancel = function() end }
    end
    doc = require("slop").doc
    buf = api.nvim_create_buf(false, true)
    vim.bo[buf].filetype = "lua"
    api.nvim_set_current_buf(buf)
  end)

  after_each(function()
    require("slop.modules.doc.request").reset()
    api.nvim_buf_delete(buf, { force = true })
  end)

  it("checks JSDoc aliases, optional defaults and rest bindings, and refuses broken tags", function()
    local languages = vim.tbl_filter(available, { "javascript", "typescript", "tsx" })
    if #languages == 0 then
      return pending("no JS or TS parser installed")
    end
    fuzz.check(4761, 36, function(rand, i)
      local lang = languages[(i - 1) % #languages + 1]
      vim.bo[buf].filetype = lang == "tsx" and "typescriptreact" or lang
      local name = ({ "$item", "_value", "value" })[rand(3)] .. i
      local listed = rand(2) == 1 and name or "old" .. i
      local tag = ({ "@param", "@arg", "@argument" })[rand(3)]
      local typ = ({ "", "{{x: number}} ", '{"}" | "{"} ' })[rand(3)]
      local default = ({ "", "=[1, 2]", '="]"', "={x: 2}" })[rand(4)]
      local suffix = lang == "javascript" and "" or ({ "", " as Fn", " satisfies Fn" })[rand(3)]
      local lines = {
        "/**",
        " * @param_example ignored",
        " * @param " .. listed .. "[].size details",
        " * @arg {...number} ...rest",
        " * " .. tag .. " " .. typ .. "[" .. listed .. default .. "] description",
        " */",
        "const f = ((" .. name .. " = fallback(), ...rest) => " .. name .. ")" .. suffix .. ";",
      }
      api.nvim_buf_set_lines(buf, 0, -1, false, lines)
      local pos = { rand(0, #lines - 1), 0 }
      assert.same({
        params = { name, "rest" },
        documented = { "rest", listed },
        missing = name == listed and {} or { name },
        stale = name == listed and {} or { listed },
        ok = name == listed,
      }, assert(doc.check({ buf = buf, pos = pos })))
      local broken = { "[" .. name .. default, name .. "]", "[" .. name .. "]extra", "{Foo.Bar " .. name, "..." }
      api.nvim_buf_set_lines(buf, 4, 5, false, { " * " .. tag .. " " .. broken[rand(#broken)] })
      local result, err = doc.check({ buf = buf, pos = pos })
      assert.is_nil(result)
      assert.matches("unsupported parameter tag", err)
    end)
  end)

  it("finds the nested assignment from its tags through its body and checks names in order", function()
    fuzz.check(1731, 36, function(rand, i)
      local indent = (" "):rep(rand(1, 6))
      local name = rand(2) == 1 and "M.f" .. i or ('M["event:%d"]'):format(i)
      local lines = { "local function outer()", indent .. "--- Handler." }
      local params, documented, missing, stale = {}, {}, {}, {}
      local count = rand(1, 7)
      for j = 1, count do
        local p = j == 1 and "self" or (j == count and rand(2) == 1 and "..." or "p" .. j)
        local state = rand(4) -- tag only, signature only, or both
        if state == 1 then
          table.insert(stale, 1, p) -- tags are in reverse order
        else
          params[#params + 1] = p
        end
        if state == 2 then
          missing[#missing + 1] = p
        else
          local tag = rand(2) == 1 and "---@param " .. p .. " any" or "-- @tparam[opt] any " .. p
          table.insert(lines, 3, indent .. tag)
          table.insert(documented, 1, p)
        end
      end
      local first = #lines
      if rand(2) == 1 then
        lines[#lines + 1] = indent .. "-- stylua: ignore"
      end
      local head = indent .. name .. " = "
      if rand(2) == 1 then
        lines[#lines + 1], head = head, indent .. "  "
      end
      lines[#lines + 1] = head .. "function(" .. table.concat(params, ", ") .. ")"
      vim.list_extend(lines, { indent .. "  return 1", indent .. "end; -- done", "end" })
      api.nvim_buf_set_lines(buf, 0, -1, false, lines)
      local row = rand(1, #lines - 2)
      local pos = { row, rand(0, #lines[row + 1] - 1) }
      local tick = api.nvim_buf_get_changedtick(buf)
      local t = assert(doc.find(buf, pos))
      assert.equal(name, t.name)
      assert.same({ 1, first }, t.range)
      assert.same({ first, #lines - 2 }, t.rows)
      assert.same({
        params = params,
        documented = documented,
        missing = missing,
        stale = stale,
        ok = #missing + #stale == 0,
      }, assert(doc.check({ buf = buf, pos = pos })))
      assert.equal(tick, api.nvim_buf_get_changedtick(buf))
    end)
  end)

  it("aligns a docstring and its examples independently of the model's indentation and header echo", function()
    local prompt = require("slop.modules.doc.prompt")
    fuzz.check(7312, 32, function(rand, i)
      local indent = (" "):rep(rand(1, 8))
      local first, rest = (" "):rep(rand(0, 6)), (" "):rep(rand(0, 6))
      local quote = rand(2) == 1 and '"""' or "'''"
      local summary = quote .. "Example " .. i
      local code = { "def f(", "    x,", "):", indent .. "return x" }
      local text = { first .. summary, "", rest .. "Example:", rest .. "    f(1)", rest .. quote }
      if rand(2) == 1 then
        text = vim.list_extend(vim.list_slice(code, 1, 3), text)
        text[#text + 1] = code[4]
      end
      ---@type slop.doc.Target
      local t = {
        buf = buf,
        kind = "func",
        type = "function_definition",
        name = "f",
        lang = "python",
        filetype = "python",
        signature = code[1],
        pos = { 0, 0 },
        rows = { 0, 3 },
        range = { 3, 3 },
        indent = indent,
        docstring = true,
        doc = {},
      }
      local lines = assert(prompt.parse("```python\n" .. table.concat(text, "\r\n") .. "\n```", t, code))
      assert.same({ indent .. summary, "", indent .. "Example:", indent .. "    f(1)", indent .. quote }, lines)
      assert.same(lines, prompt.parse(table.concat(lines, "\n"), t, code))
    end)
  end)

  it("converts line docs to blocks and back without losing the doc or touching its neighbours", function()
    local fixtures = vim.tbl_filter(function(f)
      return available(f[1])
    end, {
      { "lua", "-- Copyright (c) Example", "--- @diagnostic disable-next-line", "local f = (function(x) end)", "" },
      { "c", "/** Copyright (c) Example */", "// NOLINTNEXTLINE", "int f(int x);", "" },
      { "cpp", "class C {", "// NOLINTNEXTLINE", "int f(int x);", "};" },
      { "go", "package p", "//go:noinline", "func f(x int) {}", "" },
      { "java", "class C {", "@Deprecated", "int f(int x) { return x; }", "}" },
      { "php", "<?php", "#[Deprecated]", "function f($x) {}", "" },
      { "rust", "mod m {", "#[inline] // detail", "pub fn f(x: i32) {}", "}" },
      { "javascript", "/** @typedef {string} Key */", "// eslint-disable-next-line", "function f(x) {}", "" },
      { "typescript", "class C {", "@Dec() // detail", "f(x: string) { return x; }", "}" },
      { "tsx", "class C {", "@Dec()", "f = (x: string) => <p>{x}</p>;", "}" },
    })
    local diff = require("slop.core.ui.diff")
    fuzz.check(6839, 20, function(rand, i)
      local lang, head, directive, item, tail = unpack(fixtures[(i - 1) % #fixtures + 1])
      vim.bo[buf].filetype = lang
      local indent = rand(2) == 1 and "\t" or (" "):rep(rand(1, 5))
      local prefix = { head }
      if lang == "rust" then
        vim.list_extend(prefix, { indent .. "/// Detached.", "" })
      end
      local leader = lang == "lua" and "---" or lang == "go" and "//" or "///"
      local eq = ("="):rep(rand(0, 3))
      local block = lang == "lua" and { "--[" .. eq .. "[ @param x text ]" .. eq .. "]" }
        or { "/**", " * " .. (lang == "rust" and "Example: /* nested */" or "Summary."), " * @param x value", " */" }
      local function source(lines)
        local out = vim.list_extend({}, prefix)
        for _, line in ipairs(lines) do
          out[#out + 1] = indent .. line
        end
        return vim.list_extend(out, { indent .. directive, indent .. item, tail })
      end
      local old = { leader .. " Original." }
      api.nvim_buf_set_lines(buf, 0, -1, false, source(old))
      for _, new in ipairs({ block, { leader .. " Updated " .. i, leader .. " @param x value" } }) do
        local pos = { #prefix + rand(0, #old + 1), 0 }
        assert.is_true(doc.generate("func", { pos = pos }), lang)
        local existing = "Existing doc comment (update it):\n```" .. vim.bo[buf].filetype .. "\n" .. indent
        assert.truthy(message:find(existing .. table.concat(old, "\n" .. indent) .. "\n```", 1, true), lang)
        reply("```" .. lang .. "\n" .. table.concat(new, "\n") .. "\n```")
        local review = assert(diff.list(buf)[1], lang)
        local expected = source(new)
        assert.same(expected, api.nvim_buf_get_lines(buf, 0, -1, false), lang)
        for _, row in ipairs({ #prefix, #prefix + #new + 1 }) do
          local t = assert(doc.find(buf, { row, 0 }))
          assert.equal("f", t.name, lang)
          assert.same({ #prefix, #prefix + #new }, t.range, lang)
          assert.same(vim.list_slice(expected, #prefix + 1, #prefix + #new), t.doc, lang)
        end
        if lang == "lua" or lang == "javascript" or lang == "typescript" or lang == "tsx" then
          assert.is_true(assert(doc.check({ buf = buf, pos = { #prefix, 0 } })).ok, lang)
        end
        review:accept_all()
        old = new
      end
    end)
  end)

  it("tracks moved docs, discards stale replies and rolls back only the proposed lines", function()
    local diff = require("slop.core.ui.diff")
    fuzz.check(8321, 16, function(rand, i)
      local indent = rand(2) == 1 and "\t" or (" "):rep(rand(1, 5))
      local old = rand(0, 4)
      local lines = { "do" }
      for j = 1, old do
        lines[#lines + 1] = indent .. "--- Old " .. j
      end
      local directive, signature = "-- stylua: ignore", "local function f" .. i .. "(x)"
      vim.list_extend(lines, { indent .. directive, indent .. signature })
      vim.list_extend(lines, { indent .. "  return x", indent .. "end", "end" })
      api.nvim_buf_set_lines(buf, 0, -1, false, lines)
      reply = nil
      assert.is_true(doc.generate("func", { pos = { rand(1, #lines - 2), 0 } }))
      assert.is_true(doc.is_running())
      local shift = rand(0, 4)
      for _ = 1, shift do
        api.nvim_buf_set_lines(buf, 0, 0, false, { "-- preface" })
      end
      local start = shift + 1
      local edit = rand(4) -- new doc, changed body, or only edits above the target
      if edit == 1 then
        api.nvim_buf_set_lines(buf, start, start, false, { indent .. "--- Handwritten." })
      elseif edit == 2 then
        api.nvim_buf_set_lines(buf, start + old + 2, start + old + 3, false, { indent .. "  return 2" })
      end
      local before = api.nvim_buf_get_lines(buf, 0, -1, false)
      local proposed, text
      if rand(2) == 1 then
        proposed = { "--- Summary.", "---", "---@param x any" }
        text = proposed[1] .. ("\n"):rep(rand(2, 4)) .. proposed[3] .. "\n"
      else
        local eq = ("="):rep(rand(0, 3))
        proposed = { "--[" .. eq .. "[Example:", "```lua", directive, "local x = 1", "```", "]" .. eq .. "]" }
        text = table.concat(proposed, "\n")
      end
      assert(reply, "expected a pending Doc request")
      reply("```lua\n" .. text .. "\n" .. directive .. "\n" .. signature .. "\n```")
      assert.is_false(doc.is_running())
      if edit > 2 then
        local expected = vim.list_slice(before, 1, start)
        for _, line in ipairs(proposed) do
          expected[#expected + 1] = indent .. line
        end
        vim.list_extend(expected, before, start + old + 1)
        assert.same(expected, api.nvim_buf_get_lines(buf, 0, -1, false))
        assert.is_true(assert(diff.list(buf)[1]):reject_all())
      end
      assert.same({}, diff.list(buf))
      assert.same(before, api.nvim_buf_get_lines(buf, 0, -1, false))
    end)
  end)
end)
