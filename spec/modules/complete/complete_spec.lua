local h = require("helpers")
local mock = require("services.ai.mock_server")
local check = require("fuzz").check

-- Integration tests: the real engine + ai service + context against a mock Codestral server.
-- Insert mode: each test body runs inside an insert-mode mapping (<F12>) so nvim_get_mode() is "i" and vim.wait()
-- pumps the mock server; TextChangedI is simulated with engine.sync() after programmatic edits.

describe("complete module", function()
  local api = vim.api
  local srv, engine, ghost, responses, buf

  local function sse_fim(text_chunks)
    local out = {}
    for _, t in ipairs(text_chunks) do
      out[#out + 1] = mock.sse({ choices = { { delta = { content = t } } } })
    end
    out[#out + 1] = mock.sse("[DONE]")
    return out
  end

  local function setup(extra)
    local mine = responses or {}
    srv = mock.start(function(req, res)
      local body = vim.json.decode(req.body)
      local r = table.remove(mine, 1) or { "" }
      if r.status then
        res.json(r.status, { message = "boom" })
      elseif r.html then
        res.send(200, "<html><body>Sign in</body></html>", { ["Content-Type"] = "text/html" })
      elseif body.stream then
        local chunks = sse_fim(r)
        if r.hang then
          table.remove(chunks) -- no [DONE]: wait for the client timeout
        end
        res.stream(200, chunks, { delay = r.delay or 2, hang = r.hang })
      else
        res.json(200, { choices = { { message = { content = table.concat(r) } } } })
      end
    end)
    local opts = vim.tbl_deep_extend("force", {
      ai = { providers = { mock = { kind = "fim", service = "mistral", url = srv.url, model = "m", api_key = false } } },
      complete = {
        provider = "mock",
        debounce = 10,
        context = { neighbors = false, recent_edits = false, ring = false, diagnostics = false },
      },
    }, extra or {})
    require("slop").setup(opts)
    assert(require("slop.core.registry").load("complete"))
    engine = require("slop.modules.complete.engine")
    ghost = require("slop.core.ui.ghost")
  end

  local function open(lines, name, ft)
    local path = h.tmpdir("c") .. "/" .. (name or "main.lua")
    h.write(path, table.concat(lines, "\n") .. "\n")
    vim.cmd.edit(vim.fn.fnameescape(path))
    buf = api.nvim_get_current_buf()
    vim.bo[buf].filetype = ft or "lua"
    return buf
  end

  local function text()
    local g = ghost.get(buf)
    return g and g.text or nil
  end

  local function wait_ghost(expected, settled)
    local ok = vim.wait(3000, function()
      return text() == expected and (not settled or engine.status(buf).state ~= "loading")
    end, 5)
    assert(ok, ("ghost: expected %s, got %s"):format(vim.inspect(expected), vim.inspect(text())))
  end

  local function type_text(s)
    local r, c = unpack(api.nvim_win_get_cursor(0))
    local lines = vim.split(s, "\n", { plain = true })
    api.nvim_buf_set_text(buf, r - 1, c, r - 1, c, lines)
    local nr = r - 1 + #lines - 1
    local nc = #lines == 1 and c + #s or #lines[#lines]
    api.nvim_win_set_cursor(0, { nr + 1, nc })
    engine.sync(buf)
  end

  -- Drive callbacks between specific edits without depending on network timing.
  local function capture_requests()
    local requests = {}
    require("slop.services.ai.backend").request = function(_, _, req)
      requests[#requests + 1] = req
      return { cancel = function() end }
    end
    return requests
  end

  --- run fn in insert mode (append at cursor); errors are re-raised after <Esc>
  local function insert(fn, keys)
    local err
    vim.keymap.set("i", "<F12>", function()
      local ok, e = xpcall(fn, debug.traceback)
      if not ok then
        err = e
      end
    end)
    h.feed((keys or "A") .. "<F12><Esc>")
    if err then
      error(err, 0)
    end
  end

  local function lines()
    return api.nvim_buf_get_lines(buf, 0, -1, false)
  end

  local function health_report()
    local orig, out = vim.health, {}
    vim.health = setmetatable({}, {
      __index = function(_, kind)
        return function(msg, advice)
          out[#out + 1] = kind .. ": " .. tostring(msg) .. " " .. vim.inspect(advice)
        end
      end,
    })
    local ok, err = pcall(require("slop.modules.complete").health)
    vim.health = orig
    assert(ok, err)
    return table.concat(out, "\n")
  end

  before_each(function()
    h.reset()
    vim.notify = function() end
    vim.cmd("silent! %bwipeout!")
    responses = nil
    package.loaded["cmp"] = nil
  end)
  after_each(function()
    if engine then
      engine.teardown()
    end
    if srv then
      srv.stop()
      srv = nil
    end
  end)

  it("auto-triggers after the debounce, streams into ghost text, sends prefix/suffix", function()
    responses = { { "foo", "(bar)" } }
    setup()
    local started, finished = 0, nil
    require("slop.core.events").on("complete", "RequestStarted", function()
      started = started + 1
    end)
    require("slop.core.events").on("complete", "RequestFinished", function(d)
      finished = d
    end)
    open({ "local x = ", "return x" })
    api.nvim_win_set_cursor(0, { 1, 9 })
    insert(function()
      engine.sync(buf)
      wait_ghost("foo(bar)")
      assert.is_true(engine.visible(buf))
      vim.wait(50, function()
        return finished ~= nil
      end)
    end)
    assert.equal(1, started)
    assert.is_true(finished.ok)
    assert.equal(1, #srv.requests)
    local body = vim.json.decode(srv.requests[1].body)
    assert.matches("local x = $", body.prompt)
    assert.matches("^%-%- Path: ", body.prompt)
    assert.equal("\nreturn x", body.suffix)
    assert.are.same({ "\n\n" }, body.stop)
    assert.equal(256, body.max_tokens)
    assert.is_true(body.stream)
    -- InsertLeave clears
    assert.is_false(ghost.is_visible(buf))
  end)

  it("typed-through keeps the suggestion without new requests; accept inserts; full accept re-triggers", function()
    responses = { { "foo(bar)" }, { "" } }
    setup()
    open({ "local x = " })
    insert(function()
      engine.sync(buf)
      wait_ghost("foo(bar)")
      type_text("fo")
      assert.equal("o(bar)", text())
      assert.equal(1, #srv.requests)
      assert.is_true(engine.accept_word())
      assert.equal("(bar)", text())
      assert.is_true(engine.accept())
      assert.is_false(ghost.is_visible(buf))
      -- a new request is scheduled from the new position
      vim.wait(1000, function()
        return #srv.requests == 2
      end)
      assert.equal(2, #srv.requests)
    end)
    assert.are.same({ "local x = foo(bar)" }, lines())
  end)

  it("accept_line walks a multi-line suggestion; undo removes one accept", function()
    responses = { { "if a then\n  b()\nend" } }
    setup({ complete = { cache = false } })
    open({ "" })
    vim.bo[buf].undolevels = 100
    insert(function()
      engine.sync(buf)
      wait_ghost("if a then\n  b()\nend")
      assert.is_true(engine.accept_line())
      assert.equal("\n  b()\nend", text())
      assert.is_true(engine.accept_n_lines(2))
      assert.is_false(engine.visible(buf))
    end, "i")
    assert.are.same({ "if a then", "  b()", "end" }, lines())
    vim.cmd("silent normal! u")
    assert.are.same({ "if a then" }, lines())
  end)

  it("dismiss clears and suppresses until the next change; actions return false when nothing is visible", function()
    responses = { { "xyz" } }
    setup()
    open({ "a = " })
    insert(function()
      assert.is_false(engine.accept())
      assert.is_false(engine.next())
      assert.is_false(engine.dismiss())
      engine.sync(buf)
      wait_ghost("xyz")
      assert.is_true(engine.dismiss())
      assert.is_false(ghost.is_visible(buf))
      engine.sync(buf) -- CursorMovedI without a change: no new request
      vim.wait(80)
      assert.equal(1, #srv.requests)
    end)
  end)

  it("next fetches an alternative lazily (non-streamed, higher temperature); prev wraps; counter shown", function()
    responses = { { "one" }, { "two" }, { "one" } }
    setup()
    open({ "v = " })
    insert(function()
      engine.sync(buf)
      wait_ghost("one")
      assert.is_true(engine.next())
      wait_ghost("two")
      local m = api.nvim_buf_get_extmarks(buf, require("slop.core.util").ns("ghost"), 0, -1, { details = true })[1]
      assert.equal(" (2/2)", m[4].virt_text[2][1])
      local body = vim.json.decode(srv.requests[2].body)
      assert.is_false(body.stream)
      assert.equal(0.4, body.temperature)
      assert.is_true(engine.prev())
      assert.equal("one", text())
      assert.is_true(engine.prev())
      assert.equal("two", text())
      -- third fetch returns a duplicate -> exhausted, wraps
      assert.is_true(engine.next())
      vim.wait(1000, function()
        return #srv.requests == 3 and engine.status(buf).state ~= "loading"
      end)
      assert.equal("one", text())
      assert.is_true(engine.next())
      assert.equal(3, #srv.requests)
    end)
  end)

  it("typing away from a streaming suggestion cancels it and re-requests", function()
    responses = { { "aaa", "bbb", "ccc", "ddd", delay = 60 }, { "zzz" } }
    setup()
    open({ "q = " })
    insert(function()
      engine.sync(buf)
      wait_ghost("aaa")
      type_text("X")
      assert.is_false(ghost.is_visible(buf))
      vim.wait(1000, function()
        return text() == "zzz"
      end)
      assert.equal("zzz", text())
      assert.equal(2, #srv.requests)
    end)
  end)

  it("prefix cache serves a position again without a request", function()
    responses = { { "cached()" } }
    setup()
    open({ "z = " })
    insert(function()
      engine.sync(buf)
      wait_ghost("cached()", true)
      engine.reset(buf)
      assert.is_true(engine.trigger(buf, { manual = true }))
      assert.equal("cached()", text())
      type_text("cac")
      engine.reset(buf)
      engine.trigger(buf, { manual = true })
      assert.equal("hed()", text())
      assert.equal(1, #srv.requests)
    end)
  end)

  it("does not reuse cached indentation after changing the buffer's tab settings", function()
    local reply = "\n\treturn 1\nend"
    responses = { { reply }, { reply }, { reply } }
    setup()
    open({ "function f()" })
    vim.bo[buf].tabstop = 4
    vim.bo[buf].expandtab = true
    insert(function()
      assert(engine.trigger(buf, { manual = true }))
      wait_ghost("\n    return 1\nend", true)
      vim.bo[buf].tabstop = 2
      assert(engine.trigger(buf, { manual = true }))
      wait_ghost("\n  return 1\nend", true)
      vim.bo[buf].expandtab = false
      assert(engine.trigger(buf, { manual = true }))
      wait_ghost(reply, true)
    end)
  end)

  it("clearing the cache keeps the ghost but prevents outstanding replies from restoring old candidates", function()
    setup()
    local requests = capture_requests()
    open({ "" })
    insert(function()
      check(18914, 20, function(rand, i)
        local stage, n = rand(1, 4), #requests
        local function clear_at(step)
          if stage == step then
            engine.clear_cache()
          end
        end
        local before = "local v" .. i .. " = "
        api.nvim_set_current_line(before)
        api.nvim_win_set_cursor(0, { 1, #before })
        assert(engine.trigger(buf, { manual = true }))
        clear_at(1)
        requests[n + 1].on_done({ "first()" })
        clear_at(2)
        assert(engine.next())
        clear_at(3)
        requests[n + 2].on_done({ "second()" })
        clear_at(4)
        assert.equal("second()", text())
        assert(engine.trigger(buf, { manual = true }))
        assert.equal(n + 3, #requests, "cache cleared at step " .. stage)
        requests[n + 3].on_done({ "fresh()" })
        assert(engine.trigger(buf, { manual = true }))
        assert.equal(n + 3, #requests)
        assert.equal("fresh()", text())
      end)
    end, "i")
  end)

  it("a timeout's partial is never cached, even if an alternative succeeds before retrying", function()
    responses = {
      { "compute(alpha, be", hang = true },
      { "complete()" },
      { "partial(", hang = true },
      { "alternative()" },
      { "fresh()" },
    }
    setup({ complete = { timeout = 500 } })
    local c = require("slop").complete
    local finished = {}
    require("slop.core.events").on("complete", "RequestFinished", function(d)
      finished[#finished + 1] = d.ok
    end)
    open({ "local x = " })
    insert(function()
      wait_ghost("compute(alpha, be", true)
      assert.is_true(c.trigger())
      wait_ghost("complete()", true)
      assert.is_true(c.trigger()) -- a successful retry can be reused
      assert.equal("complete()", text())
    end)
    open({ "local y = " })
    insert(function()
      wait_ghost("partial(", true)
      assert.is_true(c.next())
      wait_ghost("alternative()", true)
      assert.is_true(c.trigger())
      wait_ghost("fresh()", true)
    end)
    assert.same({ false, true, false, true, true }, finished)
    assert.equal(5, #srv.requests)
  end)

  it("gates: blocked files, vim.b.completion=false, excluded filetypes, mid-line text, auto toggle", function()
    setup()
    open({ "TOKEN=" }, ".env", "sh")
    insert(function()
      assert.is_false(engine.trigger(buf, { manual = true }))
    end)
    open({ "x" }, "a.lua")
    vim.b[buf].completion = false
    insert(function()
      assert.is_false(engine.trigger(buf, { manual = true }))
    end)
    open({ "x" }, "b.txt", "help")
    insert(function()
      assert.is_false(engine.trigger(buf, { manual = true }))
    end)
    open({ "foo(bar)" }, "c.lua")
    api.nvim_win_set_cursor(0, { 1, 3 })
    insert(function()
      assert.is_false(engine.trigger(buf, { manual = true }))
    end, "i")
    require("slop").complete.toggle()
    open({ "y = " }, "d.lua")
    insert(function()
      engine.sync(buf)
      vim.wait(60)
      assert.is_false(ghost.is_visible(buf))
      assert.equal(false, (engine.allowed(buf, false)))
      assert.is_true((engine.allowed(buf, true)))
    end)
    assert.equal(0, #srv.requests)
  end)

  it("mid-line before closers: single-line request with a newline stop", function()
    responses = { { "a, b)\nmore" } }
    setup()
    open({ "f()" })
    api.nvim_win_set_cursor(0, { 1, 2 })
    insert(function()
      engine.trigger(buf, { manual = true })
      wait_ghost("a, b")
    end, "i")
    local body = vim.json.decode(srv.requests[1].body)
    assert.are.same({ "\n\n", "\n" }, body.stop)
    assert.equal(")", body.suffix)
  end)

  it("normalizes the initial newline of an inline chat reply in both the preview and final insertion", function()
    responses = { { "\n", ", b", ")", "\nextra", delay = 70 }, { "\r\n, c)\nextra" } }
    setup({ ai = { providers = { mock = { kind = "chat" } } } })
    open({ "count(a)" })
    api.nvim_win_set_cursor(0, { 1, 7 })
    insert(function()
      wait_ghost(", b")
      assert.equal("loading", engine.status(buf).state)
      wait_ghost(", b", true)
      assert.is_true(engine.accept())
    end, "i")
    assert.same({ "count(a, b)" }, lines())
    local slop = require("slop")
    local opts = vim.deepcopy(slop.config.raw())
    opts.complete.stream = false
    slop.setup(opts)
    open({ "count(a)" })
    api.nvim_win_set_cursor(0, { 1, 7 })
    insert(function()
      wait_ghost(", c", true)
      assert.is_true(engine.accept())
    end, "i")
    assert.same({ "count(a, c)" }, lines())
  end)

  it("accepting a streamed body leaves the existing else branch intact", function()
    responses = { { "count(a)", "\n  else\n    c()", "\n  end" } }
    setup({ ai = { providers = { mock = { kind = "chat" } } } })
    open({ "  if a then", "    local n = ", "  else", "    b()", "  end" })
    api.nvim_win_set_cursor(0, { 2, 0 })
    insert(function()
      wait_ghost("count(a)", true)
      assert.is_true(engine.accept())
    end)
    assert.same({ "  if a then", "    local n = count(a)", "  else", "    b()", "  end" }, lines())
  end)

  it("does not trigger over another owner's ghost text (commit)", function()
    setup()
    open({ "" }, "COMMIT_EDITMSG", "gitcommit")
    insert(function()
      ghost.show(buf, 0, 0, "feat: x", { id = "slop.commit:1" })
      assert.is_false(engine.trigger(buf, { manual = true }))
      assert.is_false(engine.accept())
      assert.equal("feat: x", text())
    end)
  end)

  it("lazy-loads on InsertEnter in a buffer opened before the plugin loaded; keymaps fall through", function()
    responses = { { "ok()" } }
    srv = mock.start(function(_, res)
      local r = table.remove(responses, 1) or { "" }
      res.stream(200, sse_fim(r))
    end)
    h.source_plugin()
    require("slop").setup({
      ai = { providers = { mock = { kind = "fim", service = "mistral", url = srv.url, model = "m", api_key = false } } },
      complete = { provider = "mock", debounce = 10 },
    })
    open({ "", "below" })
    api.nvim_win_set_cursor(0, { 1, 0 })
    assert.is_false(require("slop.core.registry").is_loaded("complete"))
    ghost = require("slop.core.ui.ghost")
    vim.keymap.set("i", "<F11>", function()
      vim.wait(3000, function()
        return text() == "ok()"
      end, 5)
    end)
    -- <C-e> with nothing visible falls through to native (inserts the char below); then the suggestion is accepted
    h.feed("i<C-e><Esc>")
    assert.are.same({ "b", "below" }, lines())
    engine = require("slop.modules.complete.engine")
    api.nvim_buf_set_lines(buf, 0, 1, false, { "" })
    api.nvim_win_set_cursor(0, { 1, 0 })
    h.feed("i<F11><C-y><Esc>")
    assert.are.same({ "ok()", "below" }, lines())
  end)

  it("cmp source: pcall-registered when cmp is loaded; serves the engine's items", function()
    responses = { { "from_engine" } }
    local registered = {}
    package.loaded["cmp"] = {
      register_source = function(name, src)
        registered[name] = src
      end,
      visible = function()
        return false
      end,
    }
    setup({ complete = { frontend = "both" } })
    assert.not_nil(registered.slop)
    local src = registered.slop
    assert.equal("slop", src:get_debug_name())
    open({ "w = " })
    local got
    insert(function()
      engine.sync(buf)
      wait_ghost("from_engine")
      src:complete({ context = { bufnr = buf, option = {} } }, function(res)
        got = res
      end)
    end)
    assert.equal(1, #got.items)
    assert.equal("from_engine", got.items[1].insertText)
    assert.equal("from_engine", got.items[1].label)
    assert.same({ line = 0, character = 4 }, got.items[1].textEdit.range.start)
    assert.same(got.items[1].textEdit.range.start, got.items[1].textEdit.range["end"])
    assert.is_true(got.isIncomplete)
  end)

  it("cmp-only frontend: no ghost, the source drives a request", function()
    responses = { { "menu_item\nsecond" } }
    package.loaded["cmp"] = {
      register_source = function(_, src)
        package.loaded["cmp"].src = src
      end,
    }
    setup({ complete = { frontend = "cmp" } })
    open({ "m = " })
    local got
    insert(function()
      engine.sync(buf)
      vim.wait(60)
      assert.equal(0, #srv.requests)
      package.loaded["cmp"].src:complete({ context = { bufnr = buf, option = { reason = "manual" } } }, function(res)
        got = res
      end)
      vim.wait(2000, function()
        return got ~= nil
      end)
      assert.is_false(ghost.is_visible(buf))
    end)
    assert.equal("menu_item …", got.items[1].label)
    assert.equal("menu_item\nsecond", got.items[1].insertText)
  end)

  it("cmp inserts repeated punctuation at the exact UTF-16 request position, including after non-BMP text", function()
    responses = { { ":string name;" }, { ":string name;" } }
    setup({ complete = { frontend = "cmp" } })
    local src = require("slop.modules.complete.cmp").source.new()
    assert.equal("utf-16", src:get_position_encoding_kind())
    for _, case in ipairs({ { "std:", 4 }, { "🌍ü std:", 8 } }) do
      local prefix, units = unpack(case)
      open({ "// comment", prefix }, "main.cpp", "cpp")
      insert(function()
        local cursor = { line = 1, character = units, row = 2, col = #prefix + 1 }
        local ctx = { bufnr = buf, cursor = cursor, cursor_line = prefix, option = { reason = "manual" } }
        local edit
        src:complete({ context = ctx }, function(res)
          edit = res.items[1].textEdit
        end)
        cursor.character = 0 -- the source must have captured the position before dispatch
        assert(vim.wait(2000, function()
          return edit ~= nil
        end))
        local pos = { line = 1, character = units }
        assert.same({ newText = ":string name;", range = { start = pos, ["end"] = pos } }, edit)
        local immediate
        src:complete({ context = { bufnr = buf } }, function(res)
          immediate = res.items[1].textEdit
        end)
        assert.same(edit, immediate)
        vim.lsp.util.apply_text_edits({ edit }, buf, src:get_position_encoding_kind())
      end, "GA")
      assert.same({ "// comment", prefix .. ":string name;" }, lines())
    end
    assert.equal(2, #srv.requests)
  end)

  it("cmp edits insert only the untyped multiline remainder, including on prefix cache hits", function()
    setup({ complete = { frontend = "cmp", multiline = true } })
    local requests = capture_requests()
    local src = require("slop.modules.complete.cmp").source.new()
    local words = { "🌍", "变量", "é", "ä🚲文" }
    open({ "" })
    vim.bo[buf].expandtab = true
    insert(function()
      check(960221, 36, function(rand, i)
        local before, after = "v" .. i .. " = use(", rand(2) == 1 and ")" or ");"
        local word, ts = words[rand(#words)], rand(2, 6)
        vim.bo[buf].tabstop = ts
        api.nvim_buf_set_lines(buf, 0, -1, false, { "header", before .. after, "tail" })
        api.nvim_win_set_cursor(0, { 2, #before })
        local ctx = { bufnr = buf, option = { reason = "manual" } }
        local replies = {}
        local function receive(res)
          replies[#replies + 1] = res.items
        end
        src:complete({ context = ctx }, receive)
        assert.equal(i, #requests)
        local raw = 'join(\r\n\t"' .. word .. '",\r\n\tother\r\n)'
        requests[i].on_done({ raw, raw .. after })
        local want = raw:gsub("\r\n", "\n"):gsub("\t", (" "):rep(ts))
        assert.equal(1, #replies[1])
        assert.equal(want, replies[1][1].insertText)
        local typed = "join(\n" .. (" "):rep(ts) .. '"' .. word
        if rand(2) == 1 then
          typed = typed .. '",\n' .. (" "):rep(rand(0, ts))
        end
        type_text(typed)
        if rand(2) == 1 then
          engine.reset(buf) -- serve the new cursor from the prefix cache
        end
        local row, col = unpack(api.nvim_win_get_cursor(0))
        ctx.cursor_line = api.nvim_get_current_line()
        if rand(2) == 1 then
          ctx.cursor = { row = row, col = col + 1 }
        end
        src:complete({ context = ctx }, receive)
        assert.equal(i, #requests)
        assert.equal(2, #replies)
        local edit = replies[2][1].textEdit
        assert.equal(want:sub(#typed + 1), edit.newText)
        vim.lsp.util.apply_text_edits({ edit }, buf, src:get_position_encoding_kind())
        assert.same(vim.split("header\n" .. before .. want .. after .. "\ntail", "\n"), lines())
        engine.reset(buf)
      end)
    end, "i")
  end)

  it("manual cmp completion in both only reads the ghost; a switch to virtualtext retires the source", function()
    responses = { { "once()", delay = 30 } }
    local src, removed
    package.loaded["cmp"] = {
      register_source = function(_, s)
        src = s
        return 15
      end,
      unregister_source = function(id)
        removed = id
      end,
    }
    setup({ complete = { frontend = "both", cache = false } })
    local slop = require("slop")
    open({ "local x = " })
    local function ask()
      local result
      src:complete({ context = { bufnr = buf, option = { reason = "manual" } } }, function(res)
        result = res.items
      end)
      return result
    end
    insert(function()
      assert.is_true(slop.complete.trigger())
      assert.same({}, ask()) -- waiting for the first chunk
      wait_ghost("once()", true)
      assert.equal("once()", ask()[1].insertText)
    end)
    local opts = vim.deepcopy(slop.config.raw())
    opts.complete.frontend = "virtualtext"
    opts.complete.condition = function()
      return false
    end
    slop.setup(opts)
    assert.equal(15, removed)
    assert.is_false(src:is_available())
    insert(function()
      assert.same({}, ask())
      vim.wait(40)
    end)
    assert.equal(1, #srv.requests)
  end)

  it("switching away from cmp also cancels a late registration", function()
    setup({ complete = { frontend = "cmp" } })
    local slop = require("slop")
    local opts = vim.deepcopy(slop.config.raw())
    opts.complete.frontend = "virtualtext"
    slop.setup(opts)
    local count = 0
    package.loaded["cmp"] = {
      register_source = function()
        count = count + 1
      end,
    }
    api.nvim_exec_autocmds("User", { pattern = "CmpReady", modeline = false })
    assert.equal(0, count)
  end)

  it("manual cmp-only completion bypasses the auto condition and buffer toggle", function()
    responses = { { "manual()" } }
    local src
    package.loaded["cmp"] = {
      register_source = function(_, s)
        src = s
      end,
    }
    setup({ complete = {
      frontend = "cmp",
      condition = function()
        return false
      end,
    } })
    open({ "local y = " })
    vim.b[buf].slop_complete = false
    insert(function()
      local got
      local function ask(reason)
        got = nil
        src:complete({ context = { bufnr = buf, option = { reason = reason } } }, function(res)
          got = res.items
        end)
      end
      ask("auto")
      assert.same({}, got)
      ask("manual")
      assert(vim.wait(2000, function()
        return got ~= nil
      end))
      assert.equal("manual()", got[1].insertText)
      assert.is_false(engine.visible(buf))
    end)
    assert.equal(1, #srv.requests)
  end)

  it("typing past a pending cmp request settles the callback once without stale items", function()
    responses = { { "stale" } }
    setup({ complete = { frontend = "cmp" } })
    local src = require("slop.modules.complete.cmp").source.new()
    local replies = {}
    open({ "local x = " })
    insert(function()
      src:complete({ context = { bufnr = buf, option = { reason = "manual" } } }, function(res)
        replies[#replies + 1] = res.items
      end)
      type_text("z")
      assert.equal("idle", engine.status(buf).state)
      vim.wait(40)
    end)
    assert.same({ {} }, replies)
  end)

  it("rejects a cmp edit at the old cursor even if the reply arrives before TextChangedI", function()
    setup({ complete = { frontend = "cmp" } })
    local src = require("slop.modules.complete.cmp").source.new()
    local requests, replies = capture_requests(), {}
    open({ "f()" })
    api.nvim_win_set_cursor(0, { 1, 2 })
    insert(function()
      src:complete({ context = { bufnr = buf, option = { reason = "manual" } } }, function(res)
        replies[#replies + 1] = res.items
      end)
      api.nvim_set_current_line("f(x)")
      api.nvim_win_set_cursor(0, { 1, 3 })
      requests[1].on_done({ "xyz" })
      engine.sync(buf)
    end, "i")
    assert.same({ {} }, replies)
  end)

  it("settles cmp with no edit if a RequestFinished handler moved the cursor", function()
    setup({ complete = { frontend = "cmp" } })
    local requests, replies = capture_requests(), {}
    local src = require("slop.modules.complete.cmp").source.new()
    open({ "a = ", "b = " })
    require("slop.core.events").on("complete", "RequestFinished", function()
      api.nvim_win_set_cursor(0, { 2, 4 })
    end)
    insert(function()
      src:complete({ context = { bufnr = buf, option = { reason = "manual" } } }, function(res)
        replies[#replies + 1] = res.items
      end)
      requests[1].on_done({ "value()" })
    end)
    assert.same({ {} }, replies)
  end)

  it("missing API key: one notification, no request, never throws", function()
    vim.uv.os_unsetenv("NOPE_KEY")
    setup({ ai = { providers = { mock = { api_key = "NOPE_KEY" } } } })
    local notes = {}
    vim.notify = function(msg)
      notes[#notes + 1] = msg
    end
    open({ "k = " })
    insert(function()
      engine.trigger(buf, { manual = true })
      vim.wait(100)
      engine.trigger(buf, { manual = true })
      vim.wait(100)
    end)
    assert.equal(0, #srv.requests)
    assert.equal(1, #notes)
    assert.matches("NOPE_KEY is not set", notes[1])
  end)

  it("commands, api and health", function()
    h.source_plugin()
    setup({ ai = { providers = { fim = { kind = "fim", model = "example", url = "http://127.0.0.1:9" } } } })
    local c = require("slop")
    assert.is_true(c.complete.is_enabled())
    vim.cmd("Slop complete disable")
    assert.is_false(c.complete.is_enabled())
    vim.cmd("Slop complete enable")
    open({ "x" })
    vim.cmd("Slop complete toggle buffer")
    assert.is_false(c.complete.is_enabled())
    assert.is_true(engine.auto)
    vim.cmd("Slop complete provider fim")
    assert.equal("fim", c.complete.status().provider)
    assert.are.same(
      { "acp", "api", "fim", "mock" },
      require("slop.core.commands").complete("", "Slop complete provider ", 23)
    )
    local spec = require("slop.modules.complete")
    local ok = pcall(spec.health)
    assert.is_true(ok)
  end)

  it("sources reports only packed context, survives InsertLeave and cache hits, and never starts a request", function()
    h.source_plugin()
    responses = { { "suggestion_text" } }
    setup({
      complete = {
        context = { neighbors = true, recent_edits = true, ring = true, diagnostics = true, budget = 4000 },
        condition = function()
          return api.nvim_get_mode().mode == "i"
        end,
      },
    })
    local slop = require("slop")
    local c = slop.complete
    local dir = h.tmpdir("provenance")
    vim.fn.mkdir(dir .. "/.git", "p")
    local function file(name, contents)
      h.write(dir .. "/" .. name, contents .. "\n")
      vim.cmd.edit(vim.fn.fnameescape(dir .. "/" .. name))
      return api.nvim_get_current_buf()
    end
    local neighbor = file("lib/helper.lua", "local common_symbol = 'neighbor_text'")
    local edit = file("notes.txt", "old_edit_text")
    api.nvim_set_current_line("new_edit_text")
    local ring = file("snippet.txt", "ring_text\nsecond_line\nthird_line")
    file("oversize.lua", "local common_symbol = '" .. string.rep("x", 2000) .. "'")
    buf = file("src/main.lua", "local result = common_symbol")
    vim.diagnostic.set(api.nvim_create_namespace("complete.sources"), buf, {
      { lnum = 0, col = 0, message = "private_diagnostic", severity = vim.diagnostic.severity.WARN },
    })
    local messages = {}
    vim.notify = function(msg)
      messages[#messages + 1] = msg
    end
    vim.cmd("Slop complete sources")
    assert.matches("no completion sources", messages[#messages])
    assert.same({}, c.sources())
    assert.equal(0, #srv.requests)
    local expected = {
      { kind = "buffer", buf = buf, path = "src/main.lua" },
      { kind = "diagnostics", buf = buf, path = "src/main.lua" },
      { kind = "neighbor", buf = neighbor, path = "lib/helper.lua" },
      { kind = "recent_edit", buf = edit, path = "notes.txt" },
      { kind = "ring", buf = ring, path = "snippet.txt" },
    }
    insert(function()
      wait_ghost("suggestion_text", true)
      assert.same(expected, c.sources(buf))
    end)
    local prompt = vim.json.decode(srv.requests[1].body).prompt
    for _, value in ipairs({ "neighbor_text", "new_edit_text", "ring_text", "private_diagnostic" }) do
      assert.matches(value, prompt)
    end
    assert.falsy(prompt:find("oversize", 1, true))
    assert.same(expected, c.sources())
    c.sources()[1].path = "modified"
    vim.cmd("Slop complete sources")
    local msg = messages[#messages]
    for _, entry in ipairs(expected) do
      assert.truthy(msg:find(entry.path, 1, true), msg)
    end
    for _, private in ipairs({ dir, "common_symbol", "suggestion_text", "_text", "private_diagnostic", "oversize" }) do
      assert.falsy(msg:find(private, 1, true), msg)
    end
    insert(function()
      assert.is_true(c.trigger())
      assert.equal("suggestion_text", text())
      assert.same(expected, c.sources())
    end)
    assert.equal(1, #srv.requests)
    slop.setup(vim.deepcopy(slop.config.raw()))
    assert.same({}, c.sources())
    assert.equal(1, #srv.requests)
  end)

  it("sources withholds credential-like names and invalidates renamed paths", function()
    h.source_plugin()
    responses = { { "ok()" } }
    setup()
    local c = require("slop").complete
    local token = "ghp_" .. string.rep("A", 36)
    open({ "local x = " }, token .. ".lua")
    insert(function()
      wait_ghost("ok()", true)
    end)
    assert.same({ { kind = "buffer", buf = buf } }, c.sources())
    assert.falsy(srv.requests[1].body:find(token, 1, true))
    local message
    vim.notify = function(msg)
      message = msg
    end
    vim.cmd("Slop complete sources")
    assert.falsy(message:find(token, 1, true))
    vim.cmd("silent file " .. vim.fn.fnameescape(h.tmpdir("rename") .. "/elsewhere.lua"))
    assert.same({}, c.sources())
    assert.equal(1, #srv.requests)
  end)

  it("uses a literal filename in sources and the prompt without expanding environment variables", function()
    responses = { { "ok()" } }
    setup()
    vim.env.SLOP_SOURCE_TEST = "private_value"
    local name = "$SLOP_SOURCE_TEST.lua"
    open({ "local x = " }, name)
    insert(function()
      wait_ghost("ok()", true)
    end)
    local path = require("slop").complete.sources()[1].path
    vim.env.SLOP_SOURCE_TEST = nil
    assert.equal(name, path)
    assert.truthy(srv.requests[1].body:find(name, 1, true))
    assert.falsy(srv.requests[1].body:find("private_value", 1, true))
  end)

  it("rechecks contributing buffers before lazy alternatives and cache reuse", function()
    responses = { { "original()" }, { "updated()" } }
    setup({ complete = { context = { neighbors = true } } })
    local c = require("slop").complete
    local other = open({ "local shared_symbol = 'donor_marker'" }, "other.lua")
    local dir = vim.fs.dirname(api.nvim_buf_get_name(other))
    vim.cmd.edit(vim.fn.fnameescape(dir .. "/main.lua"))
    buf = api.nvim_get_current_buf()
    vim.bo.filetype = "lua"
    api.nvim_set_current_line("local x = shared_symbol")
    insert(function()
      wait_ghost("original()", true)
      assert.equal(other, c.sources()[2].buf)
      vim.b[other].slop_complete = false
      c.next()
      assert.same({}, c.sources())
      assert.is_false(c.is_visible())
      assert.is_true(c.trigger())
      wait_ghost("updated()", true)
    end)
    assert.equal(2, #srv.requests)
    assert.matches("donor_marker", srv.requests[1].body)
    assert.falsy(srv.requests[2].body:find("donor_marker", 1, true))
  end)

  it("rechecks the target after a request-started handler changes its effective path", function()
    setup()
    open({ "local x = " })
    local slop = require("slop")
    require("slop.core.events").on("complete", "RequestStarted", function()
      slop.cloak.attach(buf, vim.fs.dirname(api.nvim_buf_get_name(buf)) .. "/.env")
    end)
    insert(function()
      slop.complete.trigger()
      vim.wait(40)
      assert.equal("idle", slop.complete.status().state)
      assert.same({}, slop.complete.sources())
    end)
    assert.equal(0, #srv.requests)
  end)

  local function wait_settled(n)
    vim.wait(2000, function()
      return #srv.requests == n and engine.status(buf).state ~= "loading"
    end, 5)
    vim.wait(20)
  end

  it("an empty response does not stop suggestions: typing on requests again", function()
    responses = { { "" }, { "second()" } }
    setup()
    open({ "local x = " })
    insert(function()
      engine.sync(buf)
      wait_settled(1)
      type_text("f")
      wait_ghost("second()")
    end)
    assert.equal(2, #srv.requests)
  end)

  it("a failed request (HTTP 500) does not stop suggestions either", function()
    responses = { { status = 500 }, { "second()" } }
    setup()
    open({ "local x = " })
    insert(function()
      engine.sync(buf)
      wait_settled(1)
      type_text("f")
      wait_ghost("second()")
    end)
    assert.equal(2, #srv.requests)
  end)

  it("a streamed candidate that post-processing rejects is not shown (duplicate of the next line)", function()
    responses = { { "\nreturn x" } }
    setup({ complete = { cache = false } })
    open({ "local x = ", "return x" })
    api.nvim_win_set_cursor(0, { 1, 9 })
    insert(function()
      engine.sync(buf)
      wait_settled(1)
      assert.is_nil(text())
      assert.is_false(engine.accept())
    end)
    assert.are.same({ "local x = ", "return x" }, lines())
  end)

  it("every RequestStarted gets a RequestFinished, also when typing cancels the request", function()
    responses = { { "aaa", "bbb", "ccc", "ddd", delay = 60 }, { "zzz" } }
    setup()
    local started, finished = {}, {}
    require("slop.core.events").on("complete", "RequestStarted", function(d)
      started[#started + 1] = d.id
    end)
    require("slop.core.events").on("complete", "RequestFinished", function(d)
      finished[#finished + 1] = d
    end)
    open({ "q = " })
    insert(function()
      engine.sync(buf)
      wait_ghost("aaa")
      type_text("X") -- stale while streaming: cancelled
      wait_ghost("zzz", true)
    end)
    assert.equal(2, #started)
    assert.are.same(
      started,
      vim.tbl_map(function(d)
        return d.id
      end, finished)
    )
    assert.is_false(finished[1].ok)
    assert.equal("cancelled", finished[1].error)
    assert.is_true(finished[2].ok)
  end)

  it("an independent AI cancellation clears loading and finishes the completion exactly once", function()
    responses = { { "partial", "_more", "_more", delay = 100 } }
    setup()
    local id, finished = nil, {}
    local events = require("slop.core.events")
    events.on("ai", "RequestStarted", function(d)
      id = d.id
    end)
    events.on("complete", "RequestFinished", function(d)
      finished[#finished + 1] = d.error
    end)
    open({ "local x = " })
    insert(function()
      wait_ghost("partial")
      assert.is_true(require("slop.services.ai").cancel(id))
      assert(vim.wait(1000, function()
        return engine.status(buf).state == "idle"
      end))
      assert.is_false(engine.visible(buf))
    end)
    assert.same({ "cancelled" }, finished)
  end)

  it("<M-n> + a non-digit: the key goes back in front of pending typeahead, multibyte intact", function()
    responses = { { "if a then\n  b()\nend" } }
    setup({ complete = { cache = false } })
    open({ "" })
    insert(function()
      engine.sync(buf)
      wait_ghost("if a then\n  b()\nend")
      -- typeahead as during a macro replay: <M-n> — z <Esc> ("—" is E2 80 94: contains K_SPECIAL)
      api.nvim_feedkeys("—z", "mti", true)
      api.nvim_feedkeys(vim.keycode("<M-n>"), "mti", false)
    end, "i")
    assert.are.same({ "if a then—z" }, lines())
  end)

  describe("native popup menu visible (0.12 'autocomplete', i_CTRL-N, omnifunc)", function()
    local probes, calls
    local function spy(name)
      local orig = engine[name]
      engine[name] = function(...)
        calls[#calls + 1] = name
        return orig(...)
      end
    end
    local function prepare()
      responses = { { "ghost_text()" } }
      setup({ complete = { cache = false } })
      open({ "x = " })
      probes, calls = {}, {}
      spy("next")
      spy("dismiss")
      spy("accept")
      vim.keymap.set("i", "<F10>", function()
        probes[#probes + 1] = { line = api.nvim_get_current_line(), pum = vim.fn.pumvisible() }
      end)
    end
    after_each(function()
      vim.o.completeopt = "menu,popup"
    end)

    it("<C-n>, <C-y> (item selected) and <C-e> go to the menu, not to the ghost", function()
      prepare()
      insert(function()
        engine.sync(buf)
        wait_ghost("ghost_text()")
        vim.fn.complete(vim.fn.col("."), { "alpha", "beta" }) -- inserts and selects "alpha"
        -- queued in reverse: "i" inserts at the front of the typeahead
        api.nvim_feedkeys(vim.keycode("<F10><C-y><F10>"), "mti", false)
        -- <C-n> through slop's map (Vim leaves it unmapped in complete() mode, 'autocomplete' maps it)
        vim.fn.maparg("<C-n>", "i", false, true).callback()
      end)
      assert.are.same({ { line = "x = beta", pum = 1 }, { line = "x = beta", pum = 0 } }, probes)
      assert.are.same({}, calls)

      prepare()
      insert(function()
        engine.sync(buf)
        wait_ghost("ghost_text()")
        vim.fn.complete(vim.fn.col("."), { "alpha", "beta" })
        api.nvim_feedkeys(vim.keycode("<C-e><F10>"), "mti", false)
      end)
      assert.are.same({ { line = "x = ", pum = 0 } }, probes) -- the menu closed and restored the typed text
      assert.are.same({}, calls)
    end)

    it("<C-y> still accepts the ghost when no menu item is selected", function()
      prepare()
      vim.o.completeopt = "menu,noselect"
      insert(function()
        engine.sync(buf)
        wait_ghost("ghost_text()")
        vim.fn.complete(vim.fn.col("."), { "alpha", "beta" })
        api.nvim_feedkeys(vim.keycode("<C-y><F10>"), "mti", false)
      end)
      assert.are.same({ { line = "x = ghost_text()", pum = 0 } }, probes)
      assert.are.same({ "accept" }, calls)
    end)

    it("a suggestion accepted with the menu open is not taken back by the next <C-e>", function()
      prepare()
      vim.o.completeopt = "menu,noselect"
      insert(function()
        engine.sync(buf)
        wait_ghost("ghost_text()")
        vim.fn.complete(vim.fn.col("."), { "alpha", "beta" })
        -- (the completion that closed the menu was still active: its <C-e> restored "x = ")
        api.nvim_feedkeys(vim.keycode("<C-y><F10><C-e><F10>"), "mti", false)
      end)
      assert.are.same({ { line = "x = ghost_text()", pum = 0 }, { line = "x = ghost_text()", pum = 0 } }, probes)
    end)

    it("an action behind a <Plug> on another key is not the menu's, whatever key the config names", function()
      prepare()
      vim.o.completeopt = "menu,noselect"
      vim.keymap.set("i", "<F9>", "<Plug>(slop-complete-dismiss)", { remap = true })
      insert(function()
        engine.sync(buf)
        wait_ghost("ghost_text()")
        vim.fn.complete(vim.fn.col("."), { "alpha", "beta" })
        api.nvim_feedkeys(vim.keycode("<F9><F10>"), "mti", false) -- (keymaps.dismiss is still <C-e>, a menu key)
      end)
      assert.are.same({ "dismiss" }, calls)
      assert.equal(1, probes[1].pum)
    end)
  end)

  it("a suggestion served by the prefix cache still fetches alternatives on next", function()
    responses = { { "one" }, { "two" } }
    setup()
    open({ "v = " })
    insert(function()
      engine.sync(buf)
      wait_ghost("one", true)
    end)
    insert(function() -- Insert mode again at the same place: served by the cache
      engine.sync(buf)
      wait_ghost("one", true)
      assert.equal(1, #srv.requests)
      assert.is_true(engine.next())
      wait_ghost("two")
    end)
    assert.equal(2, #srv.requests)
  end)

  it("the streamed preview is post-processed: accepted before the reply is complete it inserts no repeat", function()
    -- a chat model that repeats the typed word; the finished suggestion is ".bar(1, 2)"
    responses = { { "foo", ".bar(", "1, 2", ")", delay = 150 }, { "" }, { "" } }
    setup({ ai = { providers = { mock = { kind = "chat" } } }, complete = { cache = false } })
    open({ "local y = foo" })
    insert(function()
      engine.sync(buf)
      wait_ghost(".bar(")
      assert.equal("loading", engine.status(buf).state)
      assert.is_true(engine.accept())
      assert.are.same({ "local y = foo.bar(" }, lines())
      wait_ghost("1, 2)", true) -- the rest of the same suggestion goes on
      assert.is_true(engine.accept())
    end)
    assert.are.same({ "local y = foo.bar(1, 2)" }, lines())
  end)

  it("a streamed duplicate of the next line is never shown, not even while it streams", function()
    responses = { { "\n", "return x", "", "", "", delay = 60 } }
    setup({ complete = { cache = false, stop = {} } })
    open({ "local x = 1", "return x" })
    api.nvim_win_set_cursor(0, { 1, 0 })
    local seen = {}
    insert(function()
      engine.sync(buf)
      vim.wait(1500, function()
        seen[#seen + 1] = text()
        return #srv.requests == 1 and engine.status(buf).state == "idle"
      end, 5)
      vim.wait(30)
      assert.is_false(engine.accept())
    end)
    assert.are.same({}, seen)
    assert.are.same({ "local x = 1", "return x" }, lines())
  end)

  it("keeps typed-through text across a temporarily hidden preview of the next line", function()
    setup({ ai = { providers = { mock = { kind = "chat" } } } })
    local requests = capture_requests()
    open({ "" })
    insert(function()
      check(704429, 30, function(rand, i)
        local indent, word = (" "):rep(rand(1, 4)), "fetch" .. i
        local echo = rand(2) == 1 and indent or ""
        local next_line = indent .. word .. "()"
        api.nvim_buf_set_lines(buf, 0, -1, false, { indent, next_line })
        api.nvim_win_set_cursor(0, { 1, #indent })
        assert(engine.trigger(buf, { manual = true }))
        local req = requests[i]
        req.on_chunk(echo .. word, echo .. word)
        assert.equal(word, text())
        if rand(2) == 1 then
          assert(engine.accept_word())
        else
          type_text(word:sub(1, rand(#word)))
        end
        local typed = api.nvim_get_current_line():sub(#indent + 1)
        req.on_chunk("()", echo .. word .. "()")
        assert.is_nil(text())
        assert.same({}, engine.items(buf))
        assert.equal("loading", engine.status(buf).state)
        local outcome = rand(4)
        if outcome == 1 then
          req.on_done({ echo .. word .. "()" }) -- duplicate stays hidden if it really was final
          assert.equal("idle", engine.status(buf).state)
          assert.is_nil(text())
          return
        end
        local diverged = outcome == 2
        if diverged then
          type_text("!")
          assert.is_true(req.is_cancelled())
        end
        local final = word .. "().value"
        req.on_chunk(".value", echo .. final)
        req.on_done({ echo .. final })
        if diverged then
          assert.is_nil(text())
          assert.is_false(engine.accept())
        else
          assert.equal(final:sub(#typed + 1), text())
          assert(engine.accept())
          assert.same({ indent .. final, next_line }, lines())
        end
      end)
    end, "i")
  end)

  it("nothing is suggested in Replace mode; <Insert> from Insert mode takes the suggestion away", function()
    responses = { { "xyz" } }
    setup({ complete = { cache = false } })
    open({ "a = " })
    insert(function()
      assert.equal("R", api.nvim_get_mode().mode)
      engine.sync(buf)
      vim.wait(80)
      assert.is_false(engine.trigger(buf, { manual = true }))
    end, "$R")
    assert.equal(0, #srv.requests)
    local seen
    vim.keymap.set("i", "<F12>", function()
      engine.sync(buf)
      wait_ghost("xyz", true)
    end)
    vim.keymap.set("i", "<F11>", function()
      seen = { mode = api.nvim_get_mode().mode, ghost = text() }
    end)
    h.feed("A<F12><Insert><F11><Esc>")
    assert.are.same({ mode = "R" }, seen)
  end)

  it("a key nvim-cmp maps over slop's falls back through slop to the native key, once", function()
    setup()
    open({ "", "below" })
    api.nvim_win_set_cursor(0, { 1, 0 })
    -- cmp.utils.keymap.listen(): a global mapping over the one found, which is its fallback
    local n = 0
    local inner = vim.fn.maparg("<C-e>", "i", false, true).callback
    vim.keymap.set("i", "<C-e>", function()
      n = n + 1
      inner()
    end, { desc = "cmp.utils.keymap.set_map" })
    h.feed("i<C-e><Esc>") -- (was: E5108 stack overflow)
    assert.equal(1, n)
    assert.are.same({ "b", "below" }, lines())
    vim.keymap.del("i", "<C-e>")
  end)

  it("<M-w> with nothing to accept is the unmapped key again (<Esc>w), not a typed w", function()
    setup()
    open({ "one two" })
    api.nvim_win_set_cursor(0, { 1, 0 })
    h.feed("i<M-w>")
    assert.equal("n", api.nvim_get_mode().mode)
    assert.are.same({ "one two" }, lines())
    assert.are.same({ 1, 4 }, api.nvim_win_get_cursor(0))
  end)

  it("the user's mapping on a slop key stays behind it when the module is disabled and enabled again", function()
    vim.keymap.set("i", "<C-e>", "<End>")
    setup()
    local registry = require("slop.core.registry")
    local function col_after()
      open({ "abc def" })
      api.nvim_win_set_cursor(0, { 1, 0 })
      local col
      vim.keymap.set("i", "<F11>", function()
        col = vim.fn.col(".")
      end)
      h.feed("i<C-e><F11><Esc>")
      return col
    end
    assert.equal(8, col_after())
    registry.disable("complete")
    assert.equal(8, col_after())
    registry.enable("complete")
    engine = require("slop.modules.complete.engine")
    assert.equal(8, col_after())
    registry.enable("complete") -- (already loaded, as `:Slop modules enable complete`: keymaps are applied again)
    assert.equal(8, col_after())
    vim.keymap.del("i", "<C-e>")
  end)

  it("setup() run again with other keymaps maps the new key and gives the old one back", function()
    vim.keymap.set("i", "<C-y>", "USER")
    responses = { { "first()" }, { "" } }
    setup({ complete = { cache = false } })
    local providers = { mock = { kind = "fim", service = "mistral", url = srv.url, model = "m", api_key = false } }
    require("slop").setup({
      ai = { providers = providers },
      complete = {
        provider = "mock",
        debounce = 10,
        cache = false,
        keymaps = { accept = "<C-l>", dismiss = false },
        context = { neighbors = false, recent_edits = false, ring = false, diagnostics = false },
      },
    })
    assert.equal("slop: accept suggestion", vim.fn.maparg("<C-l>", "i", false, true).desc)
    assert.equal("USER", vim.fn.maparg("<C-y>", "i"))
    assert.equal("", vim.fn.maparg("<C-e>", "i"))
    open({ "x = " })
    vim.keymap.set("i", "<F11>", function()
      engine.sync(buf)
      wait_ghost("first()", true)
    end)
    h.feed("A<F11><C-l><Esc>")
    assert.are.same({ "x = first()" }, lines())
    vim.keymap.del("i", "<C-y>")
  end)

  it("show_with_cmp_menu = false: requests follow the typing; the ghost is back when the menu closes", function()
    responses = { { "" }, { "second()" } }
    local visible, handlers = true, {}
    package.loaded["cmp"] = {
      visible = function()
        return visible
      end,
      close = function() end,
      event = {
        on = function(_, name, fn)
          handlers[name] = fn
        end,
        off = function(_, name)
          handlers[name] = nil
        end,
      },
    }
    setup({ complete = { show_with_cmp_menu = false, cache = false } })
    open({ "local x = " })
    insert(function()
      engine.sync(buf)
      wait_settled(1)
      type_text("f") -- typed on with the menu open (was: no request for the new text)
      vim.wait(2000, function()
        return #srv.requests == 2 and engine.status(buf).state ~= "loading"
      end, 5)
      assert.equal(2, #srv.requests)
      assert.is_nil(text(), "hidden while the menu is open")
      assert.is_false(engine.accept())
      visible = false
      handlers.menu_closed()
      vim.wait(500, function()
        return text() ~= nil
      end, 5)
      assert.equal("second()", text())
      visible = true
      handlers.menu_opened()
      vim.wait(500, function()
        return text() == nil
      end, 5)
      assert.is_nil(text())
    end)
    engine.teardown()
    assert.are.same({}, handlers)
  end)

  it("the nvim-cmp source is registered once when cmp is loaded after the module", function()
    setup({ complete = { frontend = "both" } }) -- nvim-cmp is not loaded yet: the module waits for it
    local n, unregistered = 0, {}
    package.loaded["cmp"] = {
      register_source = function()
        n = n + 1
        -- like the real one: the event fires before register_source() returns (was: registered 10 times, E218)
        api.nvim_exec_autocmds("User", { pattern = "CmpRegisterSource", modeline = false })
        return n
      end,
      unregister_source = function(id)
        unregistered[#unregistered + 1] = id
      end,
    }
    api.nvim_exec_autocmds("User", { pattern = "CmpReady", modeline = false })
    assert.equal(1, n)
    assert.is_true(require("slop.modules.complete.cmp").is_registered())
    require("slop.core.registry").disable("complete")
    assert.are.same({ 1 }, unregistered)
  end)

  it("an answer that is no completion at all (a web page, HTTP 200) is said, once", function()
    responses = { { html = true }, { html = true } }
    setup({ complete = { cache = false } })
    local notes = {}
    vim.notify = function(msg)
      notes[#notes + 1] = msg
    end
    open({ "k = " })
    insert(function()
      engine.trigger(buf, { manual = true })
      wait_settled(1)
      engine.trigger(buf, { manual = true })
      wait_settled(2)
    end)
    assert.equal(1, #notes, vim.inspect(notes))
    assert.matches("complete: mock: ", notes[1]) -- (the ai service's words for it follow)
  end)

  it("disabling the module unregisters the nvim-cmp source", function()
    local src, unregistered = nil, {}
    package.loaded["cmp"] = {
      register_source = function(_, s)
        src = s
        return 7
      end,
      unregister_source = function(id)
        unregistered[#unregistered + 1] = id
      end,
    }
    setup({ complete = { frontend = "cmp" } })
    open({ "m = " })
    assert.is_true(src:is_available())
    require("slop.core.registry").disable("complete")
    assert.are.same({ 7 }, unregistered)
    assert.is_false(src:is_available())
    -- a cmp that kept the source object anyway gets nothing, and nothing is sent
    local got
    insert(function()
      src:complete({ context = { bufnr = buf, option = { reason = "manual" } } }, function(res)
        got = res
      end)
      vim.wait(100)
    end)
    assert.are.same({}, got.items)
    assert.equal(0, #srv.requests)
  end)

  it("health never prints an api_key value that is not an env var name", function()
    for _, pasted in ipairs({ "sk-live-PASTED0123456789abcdef", "aB3dE5fG7hJ9kL1mN3pQ5rS7tU9vW1xY" }) do
      require("slop").setup({
        ai = {
          providers = {
            p = { kind = "fim", service = "mistral", url = "http://127.0.0.1:9", model = "m", api_key = pasted },
          },
        },
        complete = { provider = "p" },
      })
      local all = health_report()
      assert.is_nil(all:find(pasted, 1, true), all)
      assert.matches(pasted:find("-", 1, true) and "environment variable NAME" or "named by api_key", all)
    end
  end)

  it("health uses runtime choices and the active ACP command after a rejected reload", function()
    setup({ ai = { acp = { vim.v.progpath, "--headless" } } })
    local slop = require("slop")
    assert.matches("provider `mock`", health_report())
    slop.complete.set_provider("acp")
    assert.truthy(health_report():find(vim.v.progpath, 1, true))
    slop.setup({ ai = { acp = { "unused-agent" } }, complete = { provider = "api", debounce = "oops" } })
    local report = health_report()
    assert.truthy(report:find(vim.v.progpath, 1, true))
    assert.falsy(report:find("unused-agent", 1, true))
    assert.matches("last valid settings", report)
    assert.equal(0, #srv.requests)
  end)

  it("<C-c> leaves Insert mode without InsertLeave: the ghost goes away, a streaming request is cancelled", function()
    responses = { { "foo(bar)" }, { "aaa", "bbb", "ccc", "ddd", delay = 80 } }
    setup()
    local finished = {}
    require("slop.core.events").on("complete", "RequestFinished", function(d)
      finished[#finished + 1] = d
    end)
    open({ "local x = " })
    vim.keymap.set("i", "<F12>", function()
      engine.sync(buf)
      wait_ghost("foo(bar)", true)
    end)
    h.feed("A<F12><C-c>")
    assert.equal("n", api.nvim_get_mode().mode)
    assert.is_nil(text(), "a finished suggestion must not stay in Normal mode")
    open({ "local y = " })
    vim.keymap.set("i", "<F12>", function()
      engine.sync(buf)
      wait_ghost("aaa")
    end)
    h.feed("A<F12><C-c>")
    assert.is_nil(text())
    assert.equal("idle", engine.status(buf).state)
    assert.equal("cancelled", finished[#finished].error)
    vim.wait(400)
    assert.is_nil(text(), "nothing is drawn when the stream goes on")
  end)

  it("keys typed right before an accept (typeahead: no TextChangedI in between) are not accepted twice", function()
    responses = { { "üñí')" }, { "üñí')" }, { "üñí')" } }
    setup({ complete = { cache = false } })
    open({ "local s = f('äö" })
    vim.keymap.set("i", "<F12>", function()
      wait_ghost("üñí')", true)
    end)
    h.feed("A<F12>ü<C-y><Esc>") -- one burst: Vim fires TextChangedI only when no key is pending
    assert.are.same({ "local s = f('äöüñí')" }, lines())
    -- typed away from the suggestion: nothing stale is inserted, the key does its own job
    open({ "local t = f('äö" })
    h.feed("A<F12>x<C-y><Esc>")
    assert.are.same({ "local t = f('äöx" }, lines())
  end)

  it("the prefix cache never serves another file's suggestion (same text around the cursor)", function()
    responses = { { "import os" }, { "local M = {}" } }
    setup()
    open({ "" }, "a.py", "python")
    insert(function()
      engine.sync(buf)
      wait_ghost("import os", true)
    end)
    open({ "" }, "b.lua", "lua")
    insert(function()
      engine.sync(buf)
      wait_ghost("local M = {}", true)
    end)
    assert.equal(2, #srv.requests)
  end)

  it("candidates = 3 fetches three candidates right away", function()
    responses = { { "one" }, { "two" }, { "three" }, { "four" } }
    setup({ complete = { candidates = 3 } })
    open({ "v = " })
    local total
    insert(function()
      engine.sync(buf)
      vim.wait(2000, function()
        return #srv.requests >= 3 and engine.status(buf).state ~= "loading"
      end, 5)
      vim.wait(50)
      total = engine.status(buf).total
    end)
    assert.equal(3, total)
    assert.equal(3, #srv.requests)
  end)

  it("keeps the selected candidate when typing or accepting a word filters an earlier candidate", function()
    responses = { { "return value" }, { "self.first()" }, { "self.second()" } }
    setup({ complete = { candidates = 3 } })
    open({ "  " })
    local function select_second()
      assert.is_true(engine.trigger(buf, { manual = true }))
      assert(vim.wait(2000, function()
        return #engine.items(buf) == 3
      end))
      assert.is_true(engine.next())
      assert.equal("self.first()", text())
    end
    insert(function()
      select_second()
      assert.is_true(engine.accept_word())
      assert.equal(".first()", text())
      assert.equal(1, engine.status(buf).index)
      assert.equal(2, engine.status(buf).total)
      assert.is_true(engine.accept())
    end)
    assert.same({ "  self.first()" }, lines())
    api.nvim_set_current_line("  ")
    insert(function()
      select_second() -- prefix cache
      api.nvim_feedkeys(vim.keycode("self.<C-y>"), "mti", false)
    end)
    assert.same({ "  self.first()" }, lines())
    assert.equal(3, #srv.requests)
  end)

  it("accepts a chat model's leading line break at the end of a Python signature", function()
    responses = { { "\n", "    return 42" } }
    setup({ ai = { providers = { mock = { kind = "chat" } } } })
    open({ "def f():" }, "main.py", "python")
    insert(function()
      wait_ghost("\n    return 42", true)
      assert.is_true(engine.accept())
    end)
    assert.same({ "def f():", "    return 42" }, lines())
  end)

  it("keeps a fetched alternative after the streamed candidate stopped at max_lines", function()
    responses = { { "one\nnext\nmore", delay = 20 }, { "two" } }
    setup({ complete = { max_lines = 1 } })
    open({ "local x = " })
    insert(function()
      engine.sync(buf)
      wait_ghost("one", true)
      assert.is_true(engine.next())
      wait_ghost("two", true)
      assert.same({ "one", "two" }, engine.items(buf))
    end)
    assert.equal(2, #srv.requests)
  end)

  it("changing the provider model with setup invalidates the cache for the same cursor", function()
    responses = { { "old_model()" }, { "new_model()" } }
    setup()
    open({ "local x = " })
    insert(function()
      engine.sync(buf)
      wait_ghost("old_model()", true)
    end)
    require("slop").setup({
      ai = {
        providers = { mock = { kind = "fim", service = "mistral", url = srv.url, model = "new", api_key = false } },
      },
      complete = { provider = "mock", debounce = 10 },
    })
    insert(function()
      engine.sync(buf)
      wait_ghost("new_model()", true)
    end)
    assert.equal("new", vim.json.decode(srv.requests[2].body).model)
  end)

  it("setup() run again: an invalid complete config is not applied; `enabled = false` stops every request", function()
    responses = { { "first()" }, { "second()" } }
    setup()
    local providers = { mock = { kind = "fim", service = "mistral", url = srv.url, model = "m", api_key = false } }
    require("slop").setup({ ai = { providers = providers }, complete = { provider = "mock", debounce = "soon" } })
    open({ "local x = " })
    insert(function()
      engine.sync(buf) -- TextChangedI: must not throw (timer:start("soon"))
      wait_ghost("first()", true)
    end)
    require("slop").setup({ ai = { providers = providers }, complete = { provider = "mock", enabled = false } })
    open({ "local y = " })
    insert(function()
      engine.sync(buf)
      vim.wait(100)
      assert.is_false(engine.trigger(buf, { manual = true }))
    end)
    assert.equal(1, #srv.requests, "a disabled module sends nothing")
  end)

  it("cannot restart context tracking via a retained API after disabling AI", function()
    setup()
    local slop = require("slop")
    local retained = slop.complete
    local edits = require("slop.services.ai.context.edits")
    local ai = vim.deepcopy(slop.config.get("ai"))
    ai.enabled = false
    slop.setup({ ai = ai })
    assert.is_false(edits.is_attached())
    assert.is_false(retained.is_enabled())
    assert.is_false(retained.enable())
    assert.is_false(retained.trigger())
    retained.set_provider("mock")
    assert.is_false(edits.is_attached())
  end)

  it("an invalid reload cannot reroute the previous named local provider to a shared API or a new URL", function()
    responses = { { "one" }, { "two" }, { "three" } }
    setup()
    local slop = require("slop")
    local opts = {
      ai = {
        provider = "api",
        api = { service = "openrouter", model = "shared", api_key = false, url = srv.url .. "/shared" },
        providers = {
          local_fim = { kind = "fim", service = "ollama", model = "local", api_key = false, url = srv.url .. "/local" },
        },
      },
      complete = { provider = "local_fim", debounce = 10 },
    }
    slop.setup(opts)
    open({ "local x = " })
    insert(function()
      wait_ghost("one", true)
    end)
    opts.complete = { debounce = "oops", frontend = "cmp" }
    opts.ai.providers.local_fim.url = srv.url .. "/changed"
    opts.ai.providers.local_fim.model = "redirected"
    slop.setup(opts)
    assert.matches("complete%.debounce", slop.config.errors("complete")[1])
    assert.equal("local_fim", slop.complete.status().provider)
    assert.same({}, slop.complete.sources())
    local report = health_report()
    assert.matches("local_fim` %(fim, ollama, local%)", report)
    assert.matches("last valid settings", report)
    assert.matches("frontend: virtualtext", report)
    assert.falsy(report:find("redirected", 1, true))
    assert.falsy(report:find("openrouter", 1, true))
    insert(function()
      wait_ghost("two", true)
    end)
    opts.complete = { debounce = 10 }
    slop.setup(opts)
    assert.matches("openrouter, shared", health_report())
    insert(function()
      wait_ghost("three", true)
    end)
    assert.equal("/local", srv.requests[1].path)
    assert.equal("/local", srv.requests[2].path)
    assert.equal("local", vim.json.decode(srv.requests[2].body).model)
    assert.equal("/shared", srv.requests[3].path)
  end)

  it("a saveas between deleting an HTTP credential and flushing the baseline cannot expose the old value", function()
    responses = { { "safe()" } }
    setup({ cloak = { disable_completion = false }, complete = { context = { ring = true, recent_edits = true } } })
    open({ "GET https://example.test", "Authorization: Bearer OLD_PRIVATE", "Accept: text/plain" }, "req.http", "http")
    local dir = vim.fs.dirname(api.nvim_buf_get_name(buf))
    vim.cmd("2delete _")
    vim.cmd("silent saveas " .. vim.fn.fnameescape(dir .. "/public.txt"))
    api.nvim_buf_set_lines(buf, 1, 2, false, { "Accept: application/json" })
    vim.cmd.edit(vim.fn.fnameescape(dir .. "/main.lua"))
    buf = api.nvim_get_current_buf()
    api.nvim_set_current_line("local x = ")
    insert(function()
      wait_ghost("safe()", true)
    end)
    local prompt = vim.json.decode(srv.requests[1].body).prompt
    assert.falsy(prompt:find("OLD_PRIVATE", 1, true), prompt)
    assert.matches("application/json", prompt)
  end)

  it("frontend = cmp: the trigger key opens nvim-cmp with the slop source (not an invisible request)", function()
    local opened
    package.loaded["cmp"] = {
      register_source = function() end,
      complete = function(o)
        opened = o
        return true
      end,
    }
    setup({ complete = { frontend = "cmp" } })
    open({ "m = " })
    local started
    insert(function()
      started = require("slop").complete.trigger()
      vim.wait(100)
    end)
    assert.is_true(started)
    assert.equal(0, #srv.requests)
    assert.are.same({ { name = "slop" } }, opened.config.sources)
  end)

  it("setup() run again with frontend = cmp registers the nvim-cmp source", function()
    local registered
    package.loaded["cmp"] = {
      register_source = function(name)
        registered = name
      end,
    }
    setup()
    assert.is_nil(registered)
    local providers = { mock = { kind = "fim", service = "mistral", url = srv.url, model = "m", api_key = false } }
    require("slop").setup({ ai = { providers = providers }, complete = { provider = "mock", frontend = "cmp" } })
    assert.equal("slop", registered)
  end)
end)
