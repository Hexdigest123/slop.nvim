local h = require("helpers")
local api = vim.api

-- Use the real target, prompts, AI adapter, cancellation and applied review. Only HTTP is replaced.
describe("doc review safety", function()
  local doc, diff, requests, messages, root, buf, cancelled

  local function setup(service)
    require("slop").setup({
      doc = { api = { service = service, api_key = false, model = "test" } },
      log = { level = "debug" },
    })
  end

  before_each(function()
    h.reset()
    root = h.tmpdir("doc-review")
    vim.fn.mkdir(root .. "/.git", "p")
    vim.cmd.cd(root)
    vim.opt.rtp:append(vim.fn.expand("~/.local/share/nvim/site"))
    requests, messages, cancelled = {}, {}, 0
    vim.notify = function(msg)
      messages[#messages + 1] = msg
    end
    setup("openai")
    require("slop.core.http").request = function(r)
      requests[#requests + 1] = r
      return {
        cancel = function()
          cancelled = cancelled + 1
        end,
      }
    end
    doc, diff = require("slop").doc, require("slop.core.ui.diff")
  end)

  after_each(function()
    require("slop.modules.doc.request").reset()
    diff.close_all()
  end)

  local function open(ft, lines, row, name)
    buf = api.nvim_create_buf(true, false)
    api.nvim_set_current_buf(buf)
    if name then
      api.nvim_buf_set_name(buf, root .. "/" .. name)
    end
    api.nvim_buf_set_lines(buf, 0, -1, false, lines)
    vim.bo[buf].filetype = ft
    vim.bo[buf].modified = false
    api.nvim_win_set_cursor(0, { row or 1, 0 })
  end

  local function lines()
    return api.nvim_buf_get_lines(buf, 0, -1, false)
  end

  local function answer(text, stop, index)
    local request = assert(requests[index or #requests], vim.inspect(messages))
    local body = { choices = { { message = { content = text }, finish_reason = stop or "stop" } } }
    if stop == "max_tokens" then
      body = { content = { { type = "text", text = text } }, stop_reason = stop }
    end
    request.on_done({
      status = 200,
      json = function()
        return body
      end,
    })
  end

  local function generate(text)
    local n = #requests
    assert.is_true(doc.generate(), vim.inspect(messages))
    assert.equal(n + 1, #requests, vim.inspect(messages))
    answer(text)
    assert.is_false(doc.is_running())
    return assert(diff.list(buf)[1], vim.inspect(messages))
  end

  local function parser(lang)
    local ok, added = pcall(vim.treesitter.language.add, lang)
    return ok and added
  end

  it("cancels before dispatch from Progress and keeps a cached API offline after disabling Doc", function()
    open("lua", { "local function f() end" })
    api.nvim_create_autocmd("Progress", {
      once = true,
      pattern = "slop",
      callback = function()
        doc.cancel()
      end,
    })
    assert.is_false(doc.generate())
    assert.is_false(doc.is_running())
    assert.equal(0, #requests)
    generate("--- Safe.")
    require("slop").setup({ ai = h.mock_api(), doc = false })
    assert.same({}, diff.list(buf))
    assert.same({ "local function f() end" }, lines())
    assert.is_false(doc.generate())
    assert.equal(1, #requests)
  end)

  it("omits unsafe names and paths in the final HTTP payload and progress", function()
    local path, key = "ghp_" .. ("p"):rep(36), "ghp_" .. ("k"):rep(36)
    open("lua", { 'M["' .. key .. '"] = function() end' }, 1, path .. ".lua")
    local progress, started
    api.nvim_create_autocmd("Progress", {
      group = require("slop.core.util").augroup("doc.test"),
      pattern = "slop",
      callback = function(ev)
        if ev.data.status == "running" then
          progress = ev.data
        end
      end,
    })
    api.nvim_create_autocmd("User", {
      group = require("slop.core.util").augroup("doc.test"),
      pattern = "SlopAiRequestStarted",
      callback = function(ev)
        started = ev.data
      end,
    })
    generate("--- Safe.")
    local body = vim.inspect(requests[1].body)
    assert.matches("<redacted>", body)
    assert.falsy(body:find(path, 1, true))
    assert.falsy(body:find(key, 1, true))
    assert.falsy(vim.inspect(progress):find(key, 1, true))
    assert.equal("doc", started.source)
    assert.truthy(started.progress_id)
    assert.equal(progress.id, started.progress_id)
  end)

  it("keeps context-dependent redactions in computed names", function()
    open("lua", { "local M = {}", 'M["internal-route"] = function() end' }, 2, "routes.lua")
    require("slop.core.secrets").register({
      name = "route",
      spans = function(_, ls, first)
        if first == 1 and ls[1]:match("= function") then
          return { { row = 1, col = 3, end_col = 17 } }
        end
        return {}
      end,
    })
    generate("--- Safe.")
    assert.falsy(vim.inspect(requests[1].body):find("internal-route", 1, true))
  end)

  it("sends only the basename when the file is outside the project root", function()
    local outside = h.tmpdir("unrelated-directory")
    open("lua", { "local function f() end" })
    api.nvim_buf_set_name(buf, outside .. "/standalone.lua")
    assert.equal(root, require("slop.core.project").root(buf))
    generate("--- Safe.")
    local body = vim.inspect(requests[1].body)
    assert.matches("File: standalone%.lua", body)
    assert.falsy(body:find(outside, 1, true))
  end)

  it("rejects length-limited OpenAI and Anthropic answers even if the partial comment parses", function()
    local original = { "--- Written by hand.", "---@param a number", "local function f(a) end" }
    for service, stop in pairs({ openai = "length", anthropic = "max_tokens" }) do
      setup(service)
      open("lua", original, 3)
      assert.is_true(doc.generate())
      answer("--- Partial.", stop)
      assert.is_false(doc.is_running())
      assert.same({}, diff.list(buf))
      assert.same(original, lines())
      assert.matches("max_tokens", messages[#messages])
    end
  end)

  it("rejects non-comments and unterminated answers without logging their content, even at debug", function()
    local original = { "--- By hand.", "local function f() end" }
    open("lua", original, 2)
    for _, text in ipairs({
      "--[=[private-reply]=] local n = 1",
      "--[==[private-reply]=]",
      "```lua\n--- private-reply",
      "--- valid\n--[[private-reply",
    }) do
      assert.is_true(doc.generate())
      answer(text)
      assert.same(original, lines())
      assert.same({}, diff.list(buf))
      assert.matches("nothing inserted", messages[#messages])
      assert.matches("standalone comment", messages[#messages])
    end
    assert.falsy(vim.inspect(require("slop.core.log").entries()):find("private-reply", 1, true))
    assert.falsy(vim.inspect(messages):find("private-reply", 1, true))
    generate("--[==[Safe ]=] example.\n]==]"):reject_all()
    assert.same(original, lines())
  end)

  it("checks syntax on both sides of the comment boundary", function()
    for _, case in ipairs({
      { "c", { "int f(void);" }, "// continued \\" },
      { "cpp", { "int f(void);" }, "// continued ??/", "/**\n * Path C:\\bin\\\n */" },
      { "cpp", { "int f(void);" }, "/**\n *\\\n/ int bad; /*\n */" },
      { "php", { "<?php", "function f() {}" }, "#[Deprecated]" },
      { "php", { "<?php", "function f() {}" }, "// ?> outside", "/** Parses ?> as text. */" },
      { "rust", { "fn f() {}" }, "/* includes /* nested */" },
      { "rust", { "fn first() {}", "fn f() {}" }, "/*! Inner. */" },
    }) do
      if parser(case[1]) then
        open(case[1], case[2], #case[2])
        assert.is_true(doc.generate())
        answer(case[3])
        assert.same(case[2], lines(), case[1])
        assert.same({}, diff.list(buf))
        generate(case[4] or "/** Safe. */"):reject_all()
        assert.same(case[2], lines())
      end
    end
  end)

  it("preserves Rust inner block documentation when documenting the following item", function()
    if not parser("rust") then
      return pending("no rust parser installed")
    end
    local original = { "/*! Crate docs.", " * More. */", "fn f() {}" }
    open("rust", original, 3)
    assert.same({ 2, 2 }, assert(doc.find()).range)
    generate("/// First."):accept_all()
    generate("/// Updated."):accept_all()
    assert.same({ original[1], original[2], "/// Updated.", original[3] }, lines())
  end)

  it("regenerates against the original and rejecting restores exactly that text", function()
    for _, original in ipairs({
      { "--- By hand.", "local function f() end" },
      { "local function f() end" },
    }) do
      open("lua", original, #original)
      local first = generate("--- Draft one.\n--- Detail.")
      api.nvim_win_set_cursor(0, { 2, 0 }) -- inside text that will disappear
      local second = generate("--- Draft two.")
      assert.is_false(first:is_active())
      assert.equal(1, #diff.list(buf))
      local msg = vim.inspect(requests[#requests].body)
      assert.falsy(msg:find("Draft one", 1, true))
      if #original == 2 then
        assert.matches("By hand", msg)
      end
      assert.is_true(second:reject_all())
      assert.same(original, lines())
    end
  end)

  it("keeps edited and partially accepted reviews pending until explicitly settled", function()
    local original = { "--- One.", "--- Same.", "--- Three.", "local function f() end" }
    open("lua", original, 4)
    local review = generate("--- New.\n--- Same.\n--- Changed.")
    assert.is_true(review:accept(1))
    assert.is_false(doc.generate())
    assert.is_true(review:is_active())
    assert.equal(1, #requests)
    review:accept_all()
    review = generate("--- Another.")
    api.nvim_buf_set_text(buf, 0, 4, 0, 4, { "Manual " })
    assert.is_false(doc.generate())
    assert.equal(2, #requests)
    assert.is_true(review:is_active())
    assert.equal("--- Manual Another.", lines()[1])
  end)

  it("does not withdraw a proposal that is now above a different declaration", function()
    open("lua", { "--- By hand.", "local function f() end" }, 2)
    local review = generate("--- Draft.")
    api.nvim_buf_set_lines(buf, 1, 2, false, { "local function g() end" })
    assert.is_false(doc.generate())
    assert.equal(1, #requests)
    assert.is_true(review:is_active())
    assert.same({ "--- Draft.", "local function g() end" }, lines())
  end)

  it("protects another module's review before and during generation, allowing unrelated reviews", function()
    local original = { "--- By hand.", "local function f() end", "", "local function g() end" }
    open("lua", original, 2)
    local other = diff.show(buf, { 0, 1 }, { "--- Edit." })
    assert.is_false(doc.generate())
    assert.matches("overlapping review", messages[#messages])
    assert.equal(0, #requests)
    assert.is_true(other:is_active())
    other:reject_all()
    assert.is_true(doc.generate())
    other = diff.show(buf, { 0, 1 }, { "--- Edit." })
    answer("--- Late.")
    assert.equal(1, #diff.list(buf))
    assert.is_true(other:is_active())
    assert.equal("--- Edit.", lines()[1])
    other:reject_all()
    other = diff.show(buf, { 3, 4 }, { "local function new_g() end" })
    generate("--- Fine.")
    assert.equal(2, #diff.list(buf))
    diff.close_all(buf)
    assert.same(original, lines())
  end)

  it("discards replies after a directive's item changes, a new doc appears, or the buffer unloads", function()
    open("lua", { "-- stylua: ignore", "local function f() end", "-- stylua: ignore", "local function g() end" }, 2)
    assert.is_true(doc.generate())
    api.nvim_buf_set_lines(buf, 0, 2, false, {})
    answer("--- f.")
    assert.same({ "-- stylua: ignore", "local function g() end" }, lines())
    assert.is_true(doc.generate())
    api.nvim_buf_set_lines(buf, 0, 0, false, { "--- By hand." })
    answer("--- g.")
    assert.same({ "--- By hand.", "-- stylua: ignore", "local function g() end" }, lines())
    assert.is_true(doc.generate())
    api.nvim_buf_delete(buf, { force = true, unload = true })
    assert.is_false(doc.is_running(buf))
    assert.equal(1, cancelled)
    answer("--- Late.")
    assert.same({}, diff.list(buf))
  end)

  it("does not jump from the preceding function to the review", function()
    open("lua", { "local function f() end", "local function g() end" }, 2)
    assert.is_true(doc.generate())
    api.nvim_win_set_cursor(0, { 1, 3 })
    answer("--- g.")
    assert.same({ 1, 3 }, api.nvim_win_get_cursor(0))
    assert.matches("ready for review", messages[#messages])
  end)

  it("finds parent-owned docs and keeps directives adjacent after repeated updates", function()
    for _, case in ipairs({
      { "lua", "do", "--- ", "-- stylua: ignore", "local function f() end", "end" },
      { "c", "struct Outer {", "/// ", "// NOLINTNEXTLINE", "struct Inner { int a; };", "};" },
      { "cpp", "class Outer {", "/// ", "// NOLINTNEXTLINE", "class Inner {};", "};" },
      { "cpp", "class Outer {", "/// ", "// NOLINTNEXTLINE", "friend int f(Outer);", "};" },
      { "cpp", "namespace N {", "/// ", "// NOLINTNEXTLINE", 'extern "C" int g() { return 1; }', "}" },
    }) do
      if parser(case[1]) then
        local expected = { case[2], "  " .. case[3] .. "Old.", "  " .. case[4], "  " .. case[5], case[6] }
        open(case[1], expected, 4)
        for _, name in ipairs({ "First.", "Second." }) do
          assert.same({ 1, 2 }, assert(doc.find()).range)
          generate(case[3] .. name):accept_all()
          expected[2] = "  " .. case[3] .. name
          assert.same(expected, lines(), case[1])
        end
      end
    end
  end)

  it("refuses shared-row Python docstrings before a request", function()
    if not parser("python") then
      return pending("no python parser installed")
    end
    for _, original in ipairs({
      { "def f(x):", '    """Old."""; return x' },
      { "def f(x):", '    """Old.', '    More."""; return x' },
      { "def f(x):", '    "Old."  # noqa', "    return x" },
    }) do
      open("python", original)
      assert.is_false(doc.generate())
      assert.matches("own lines", messages[#messages])
      assert.same(original, lines())
    end
    assert.equal(0, #requests)
  end)

  it("discards a docstring after a Python rename even when the insertion line is untouched", function()
    if not parser("python") then
      return pending("no python parser installed")
    end
    open("python", { "def f():", "    pass" })
    assert.is_true(doc.generate())
    api.nvim_buf_set_lines(buf, 0, 1, false, { "def g():" })
    answer('"""Doc for f."""')
    assert.same({ "def g():", "    pass" }, lines())
    assert.same({}, diff.list(buf))
  end)

  it("keeps Python tuple expressions, replaces only constant strings and rolls reviews back exactly", function()
    if not parser("python") then
      return pending("no python parser installed")
    end
    for _, body in ipairs({
      { '    "Old.", compute(x)' },
      { '    "Old.",' },
      { '    f"Old. {compute(x)}"' },
      { '    """Old.', '    More."""', doc = true },
      { '    ("Old." " More.")', doc = true },
    }) do
      local original = { "def f(x):", unpack(body) }
      original[#original + 1] = "    return x"
      local expected = { "def f(x):", '    """New."""' }
      if not body.doc then
        vim.list_extend(expected, body)
      end
      expected[#expected + 1] = "    return x"
      open("python", original)
      local first = generate('"""New."""')
      assert.same(expected, lines())
      assert.is_true(first:reject_all())
      assert.same(original, lines())
      generate('"""Draft.\nMore."""')
      generate('"""New."""'):accept_all()
      assert.same(expected, lines())
    end
  end)
end)
