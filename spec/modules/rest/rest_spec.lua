local h = require("helpers")

local function wait_for(fn, ms)
  assert.is_true(vim.wait(ms or 10000, fn, 10), "timed out")
end

describe("rest module", function()
  local mock, srv, root, rest, notes

  local function http_file(rel, text)
    h.write(root .. "/" .. rel, text)
    return root .. "/" .. rel
  end

  local function result_buf()
    return require("slop.core.ui.scratch").find("rest/result")
  end

  local function run_and_wait(fn)
    local n = #srv.requests
    local done = false
    local sub = require("slop.core.events").on("rest", "Response", function()
      done = true
    end)
    fn()
    wait_for(function()
      return done and #srv.requests > n
    end)
    require("slop.core.events").off(sub)
    -- wait for the view (async pretty-print)
    vim.wait(300, function()
      local b = result_buf()
      return b and vim.api.nvim_buf_get_lines(b, 0, 1, false)[1] ~= ""
    end)
  end

  before_each(function()
    h.reset()
    notes = {}
    vim.notify = function(msg, level)
      notes[#notes + 1] = { msg = msg, level = level }
    end
    vim.cmd("silent! tabonly | silent! only | enew!")
    root = h.tmpdir("restroot")
    vim.fn.mkdir(root .. "/.git", "p")
    vim.cmd.cd(root)
    mock = require("services.ai.mock_server")
    srv = mock.start(function(req, res)
      if req.path == "/login" then
        res.send(200, vim.json.encode({ token = "tok-" .. (req.body:match('"user":%s*"(%w+)"') or "?") }), {
          ["Content-Type"] = "application/json",
          ["Set-Cookie"] = "sid=s1; Path=/",
        })
      elseif req.path == "/me" then
        res.send(200, vim.json.encode({ auth = req.headers.authorization or "none", cookie = req.headers.cookie }), {
          ["Content-Type"] = "application/json; charset=utf-8",
        })
      elseif req.path:match("^/as/") then
        res.send(200, "ok", { ["Set-Cookie"] = "sid=" .. req.path:sub(5) .. "; Path=/" })
      elseif req.path == "/rotate/create" then
        res.send(303, "", { Location = "/rotate/result", ["Set-Cookie"] = "sid=rotated; Path=/; HttpOnly" })
      elseif req.path == "/rotate/result" then
        res.json(200, { id = 7 })
      elseif req.path == "/rotate/fail/7" then
        res.send(500, "try later", { ["Set-Cookie"] = "sid=error" .. #srv.requests .. "; Path=/; HttpOnly" })
      elseif req.path == "/consume" then
        res.send(200, "ok", { ["Set-Cookie"] = "nonce=; Path=/; Max-Age=0" })
      elseif req.path:match("^/chain/") then
        local name = req.path:match("^/chain/(.+)")
        local value = tostring(#srv.requests)
        local cookie = name .. "=" .. value .. "; Path=/"
        if name == "me" then
          cookie = "sid=admin; Path=/; HttpOnly; Max-Age=" .. (3600 + #srv.requests)
        elseif name:match("^sticky") then
          cookie = "AWSALB=" .. value .. "; Path=/; Max-Age=3600"
        end
        res.send(200, vim.json.encode({ id = value, cookie = req.headers.cookie }), { ["Set-Cookie"] = cookie })
      elseif req.path == "/fail" then
        res.send(500, "boom", { ["Content-Type"] = "text/plain" })
      elseif req.path == "/auth" then
        if req.body:find('"pw": "right"', 1, true) then
          res.json(200, { token = "tok-right" })
        else
          res.json(401, { error = "bad password" })
        end
      elseif req.path == "/hang" then
        res.hang()
      elseif req.path:match("^/%w+/login$") then
        res.json(200, { token = req.path:match("^/(%w+)/") .. "-token" })
      elseif req.path:match("^/%w+/me$") then
        res.json(200, { auth = req.headers.authorization or "none" })
      elseif req.path == "/moved" then
        res.send(302, "", { Location = "http://127.0.0.1:1/gone" }) -- (a dead port)
      elseif req.path:match("^/echo/") then
        res.json(200, { method = req.method, path = req.path })
      else
        res.send(404, "nope")
      end
    end)
    h.source_plugin()
    require("slop").setup({})
    rest = require("slop").rest
  end)

  after_each(function()
    srv:stop()
  end)

  it("discovers .http/.rest files, skips node_modules, ignores .gitignore", function()
    h.write(root .. "/.gitignore", "requests.http\n")
    http_file("requests.http", "### a\nGET http://x/a")
    http_file("api/users.rest", "### b\nGET http://x/b")
    http_file("node_modules/pkg/x.http", "### c\nGET http://x/c")
    http_file("deep/a/b/c/d.http", "### d\nGET http://x/d")
    local titles = vim.tbl_map(function(r)
      return r.title
    end, rest.requests(root))
    table.sort(titles)
    assert.are.same({ "a", "b", "d" }, titles)
  end)

  it("discovery cache is invalidated on write", function()
    local f = http_file("one.http", "### a\nGET http://x/a")
    assert.equal(1, #rest.requests(root))
    http_file("two.http", "### b\nGET http://x/b")
    assert.equal(1, #rest.requests(root)) -- cached
    vim.cmd.edit(f)
    vim.cmd("silent write")
    assert.equal(2, #rest.requests(root))
  end)

  it("runs the request under the cursor with <CR>, shows a pretty JSON body and winbar", function()
    local f = http_file(
      "api.http",
      ("@base = %s\n\n### Login\n# @name login\nPOST {{base}}/login\nContent-Type: application/json\n\n"):format(
        srv.url
      ) .. '{"user": "ann"}\n'
    )
    vim.cmd.edit(f)
    assert.equal("http", vim.bo.filetype)
    vim.api.nvim_win_set_cursor(0, { 5, 0 })
    local src = vim.api.nvim_get_current_win()
    run_and_wait(function()
      h.feed("<CR>")
    end)
    assert.equal('{"user": "ann"}', srv.requests[1].body)
    local buf = assert(result_buf())
    assert.equal("json", vim.bo[buf].filetype)
    local lines = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
    assert.are.same({ "{", '  "token": "tok-ann"', "}" }, lines)
    local win = require("slop.core.ui.scratch").win(buf)
    assert.not_nil(win)
    assert.equal(src, vim.api.nvim_get_current_win()) -- focus stays in the source
    assert.matches("200 OK", vim.wo[win].winbar)
    assert.matches("POST /login", vim.wo[win].winbar)
    -- H toggles the headers block: real lines above the body (they scroll, wrap, can be searched and yanked)
    vim.api.nvim_set_current_win(win)
    h.feed("H")
    local shown = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
    assert.equal("HTTP/1.1 200 OK", shown[1])
    assert.truthy(vim.tbl_contains(shown, "Content-Type: application/json"))
    assert.are.same({ "", "{", '  "token": "tok-ann"', "}" }, vim.list_slice(shown, #shown - 3))
    assert.is_false(vim.bo[buf].modified)
    h.feed("H")
    assert.are.same({ "{", '  "token": "tok-ann"', "}" }, vim.api.nvim_buf_get_lines(buf, 0, -1, false))
    assert.equal(0, #vim.api.nvim_buf_get_extmarks(buf, -1, 0, -1, {}))
    -- the result window is reused
    vim.api.nvim_set_current_win(src)
    run_and_wait(function()
      rest.run_cursor()
    end)
    -- (ignore floats: the progress module shows the request in one)
    local splits = vim.tbl_filter(function(w)
      return vim.api.nvim_win_get_config(w).relative == ""
    end, vim.api.nvim_tabpage_list_wins(0))
    assert.equal(2, #splits)
  end)

  it("chains: runs the missing dependency first, then uses its response and the cookie jar", function()
    local f = http_file(
      "chain.http",
      table.concat({
        "@base = " .. srv.url,
        "@token = {{login.response.body.$.token}}",
        "### Login",
        "# @name login",
        "POST {{base}}/login",
        "",
        '{"user": "bob"}',
        "",
        "### Me",
        "# @name me",
        "GET {{base}}/me",
        "Authorization: Bearer {{token}}",
      }, "\n")
    )
    vim.cmd.edit(f)
    vim.api.nvim_win_set_cursor(0, { 11, 0 })
    run_and_wait(function()
      rest.run_cursor()
    end)
    wait_for(function()
      return #srv.requests == 2
    end)
    assert.equal("/login", srv.requests[1].path)
    assert.equal("/me", srv.requests[2].path)
    wait_for(function()
      return table.concat(vim.api.nvim_buf_get_lines(result_buf(), 0, -1, false), "\n"):find("auth") ~= nil
    end)
    local body = vim.json.decode(table.concat(vim.api.nvim_buf_get_lines(result_buf(), 0, -1, false), "\n"))
    assert.equal("Bearer tok-bob", body.auth)
    assert.equal("sid=s1", body.cookie)
    -- jar lives in the project state dir, which is gitignored
    assert.truthy(vim.uv.fs_stat(root .. "/.nvim/state/rest/cookies-none.txt"))
    assert.equal("*\n", h.read(root .. "/.nvim/state/.gitignore"))
    -- second run: login response is in memory, only /me is sent
    run_and_wait(function()
      rest.run_cursor()
    end)
    assert.equal(3, #srv.requests)
    assert.equal("/me", srv.requests[3].path)
  end)

  it("blocks sending on unresolved variables with an error naming them (and a diagnostic)", function()
    local f = http_file("bad.http", "### Bad\nGET {{nowhere}}/x?{{alsoMissing}}")
    vim.cmd.edit(f)
    vim.api.nvim_win_set_cursor(0, { 2, 0 })
    rest.run_cursor()
    vim.wait(200)
    assert.equal(0, #srv.requests)
    local found = false
    for _, n in ipairs(notes) do
      if n.msg:find("unresolved variables: {{nowhere}}, {{alsoMissing}}", 1, true) then
        found = true
        assert.equal(vim.log.levels.ERROR, n.level)
      end
    end
    assert.is_true(found)
    local diags = vim.diagnostic.get(0, { severity = vim.diagnostic.severity.ERROR })
    assert.equal(1, #diags)
    assert.equal(1, diags[1].lnum)
  end)

  it("reports dependency cycles without sending", function()
    local f =
      http_file("cyc.http", "# @name a\n# @depends b\nGET http://x/a\n###\n# @name b\n# @depends a\nGET http://x/b")
    vim.cmd.edit(f)
    vim.api.nvim_win_set_cursor(0, { 3, 0 })
    rest.run_cursor()
    vim.wait(100)
    assert.equal(0, #srv.requests)
    assert.truthy(vim.iter(notes):any(function(n)
      return n.msg:find("dependency cycle: a -> b -> a", 1, true) ~= nil
    end))
  end)

  it("@prompt asks via vim.ui.input (prompt beats file vars), cancel aborts", function()
    local f = http_file(
      "prompt.http",
      ('@who = file\n# @prompt who Who are you\nPOST %s/login\n\n{"user": "{{who}}"}'):format(srv.url)
    )
    local asked
    vim.ui.input = function(o, cb)
      asked = o
      cb("carl")
    end
    vim.cmd.edit(f)
    vim.api.nvim_win_set_cursor(0, { 3, 0 })
    run_and_wait(function()
      rest.run_cursor()
    end)
    assert.equal("Who are you: ", asked.prompt)
    assert.equal('{"user": "carl"}', srv.requests[1].body)
    vim.ui.input = function(o, cb)
      asked = o
      cb(nil)
    end
    rest.run_cursor()
    vim.wait(100)
    assert.equal("carl", asked.default) -- last answer offered
    assert.equal(1, #srv.requests)
  end)

  it("uses the selected env (persisted) and .env values", function()
    h.write(
      root .. "/http-client.env.json",
      vim.json.encode({ dev = { base = srv.url }, prod = { base = "http://127.0.0.1:1" } })
    )
    h.write(root .. "/.env", "USERNAME_X=dora\n")
    local f = http_file("env.http", 'POST {{base}}/login\n\n{"user": "{{USERNAME_X}}"}')
    assert.equal("dev", rest.current_env()) -- default when it exists
    rest.env("prod")
    assert.equal("prod", rest.current_env())
    local hist = vim.json.decode(h.read(root .. "/.nvim/state/rest/history.json"))
    assert.equal("prod", hist.env)
    rest.env("dev")
    vim.cmd.edit(f)
    run_and_wait(function()
      rest.run_cursor()
    end)
    assert.equal('{"user": "dora"}', srv.requests[1].body)
    local win = require("slop.core.ui.scratch").win("rest/result")
    assert.matches("%[dev%]", vim.wo[win].winbar)
  end)

  it("cancels a chain during an asynchronous prompt, ignoring late input and further questions", function()
    vim.cmd.edit(http_file("prompt.http", "# @prompt a\n# @prompt b\nGET " .. srv.url .. "/me"))
    local prompts = {}
    vim.ui.input = function(o, cb)
      prompts[#prompts + 1] = { default = o.default, submit = cb }
    end
    rest.run_cursor()
    assert.is_true(rest.cancel())
    prompts[1].submit("old value")
    rest.run_cursor()
    assert.is_nil(prompts[2].default)
    prompts[2].submit("new value")
    wait_for(function()
      return #prompts >= 3
    end)
    assert.is_true(rest.cancel())
    prompts[3].submit("late")
    local flushed = false
    vim.schedule(function()
      flushed = true
    end)
    wait_for(function()
      return flushed
    end)
    assert.equal(3, #prompts)
    assert.is_false(rest.cancel())
    assert.equal(0, #srv.requests)
  end)

  it("<leader>rl re-reads the file and reruns the last request", function()
    local f = http_file("last.http", ('### L\n# @name l\nPOST %s/login\n\n{"user": "v1"}'):format(srv.url))
    vim.cmd.edit(f)
    run_and_wait(function()
      rest.run_cursor()
    end)
    vim.cmd("bwipe!")
    h.write(f, ('### L\n# @name l\nPOST %s/login\n\n{"user": "v2"}'):format(srv.url))
    run_and_wait(function()
      h.feed(" rl")
    end)
    assert.equal('{"user": "v2"}', srv.requests[2].body)
    local hist = vim.json.decode(h.read(root .. "/.nvim/state/rest/history.json"))
    assert.equal("last.http", hist.last.file)
    assert.equal("l", hist.last.name)
    assert.equal("last.http#l", hist.recent[1])
  end)

  it("picker lists every request, recent first, with preview; selecting runs it", function()
    http_file("a.http", ("### First\nPOST %s/login\n\n{}\n### Second\nGET %s/me"):format(srv.url, srv.url))
    http_file("sub/b.http", ("### Third\nGET %s/fail"):format(srv.url))
    local captured
    package.loaded["slop.core.ui.picker"] = {
      pick = function(items, opts)
        captured = { items = items, opts = opts }
      end,
    }
    rest.pick()
    local labels = vim.tbl_map(function(it)
      return it.title
    end, captured.items)
    assert.are.same({ "First", "Second", "Third" }, labels)
    local text = table.concat(vim.tbl_map(function(c)
      return c[1]
    end, captured.opts.format(captured.items[3])))
    assert.matches("^sub/b%.http › Third", text)
    assert.matches("GET", text)
    local pv = captured.opts.preview(captured.items[2])
    assert.equal("http", pv.filetype)
    assert.are.same({ "### Second", "GET " .. srv.url .. "/me" }, pv.lines)
    -- the file the lines come from: cloak masks the preview like that file (Authorization: values)
    assert.equal(captured.items[2].req.file, pv.path)
    assert.matches("a%.http$", pv.path)
    run_and_wait(function()
      captured.opts.on_select(captured.items[3])
    end)
    assert.equal("/fail", srv.requests[1].path)
    local win = require("slop.core.ui.scratch").win("rest/result")
    assert.matches("500", vim.wo[win].winbar)
    -- reopen: the run request is now first
    rest.pick()
    assert.equal("Third", captured.items[1].title)
    -- <C-e> action jumps to the request
    local second = vim.iter(captured.items):find(function(it)
      return it.title == "Second"
    end)
    captured.opts.on_select(second, "edit")
    assert.equal(root .. "/a.http", vim.api.nvim_buf_get_name(0))
    assert.equal(6, vim.api.nvim_win_get_cursor(0)[1])
  end)

  it("picker columns stay aligned with wide (CJK) titles", function()
    http_file("w.http", ("### %s\nGET http://x/a\n### short\nGET http://x/b"):format(string.rep("漢字", 30)))
    local captured
    package.loaded["slop.core.ui.picker"] = {
      pick = function(items, opts)
        captured = { items = items, opts = opts }
      end,
    }
    rest.pick()
    local widths = vim.tbl_map(function(it)
      local chunks = captured.opts.format(it)
      return vim.fn.strdisplaywidth(chunks[1][1] .. chunks[2][1] .. chunks[3][1])
    end, captured.items)
    assert.equal(widths[1], widths[2])
    local title = captured.opts.format(captured.items[1])[3][1]
    assert.equal(48, vim.fn.strdisplaywidth(title))
    assert.matches("…%s*$", title)
  end)

  it("works with the real builtin picker (filter + <CR> runs)", function()
    require("slop").setup({ ui = { picker = "builtin" } })
    http_file("p.http", ("### Alpha\nGET %s/me\n### Beta login\nPOST %s/login\n\n{}"):format(srv.url, srv.url))
    rest.pick()
    local prompt = vim.api.nvim_get_current_buf()
    vim.api.nvim_buf_set_lines(prompt, 0, -1, false, { "beta" })
    vim.api.nvim_exec_autocmds("TextChangedI", { buffer = prompt })
    run_and_wait(function()
      h.feed("<CR>")
    end)
    assert.equal("/login", srv.requests[1].path)
  end)

  it("<leader>rr outside http buffers opens the picker; keymaps never use <leader>rn", function()
    local called = false
    package.loaded["slop.core.ui.picker"] = {
      pick = function()
        called = true
      end,
    }
    http_file("x.http", "GET http://x/")
    h.feed(" rr")
    assert.is_true(called)
    assert.equal("", vim.fn.maparg("<leader>rn", "n"))
  end)

  it("connection errors are shown in the view", function()
    local f = http_file("down.http", "# @timeout 3s\nGET http://127.0.0.1:1/x")
    vim.cmd.edit(f)
    local entry
    require("slop.modules.rest.api").run(require("slop.modules.rest.api").request_at_cursor(0), {
      on_done = function(e)
        entry = e
      end,
    })
    wait_for(function()
      return entry ~= nil
    end)
    assert.matches("onnect", entry.err)
    local win = require("slop.core.ui.scratch").win("rest/result")
    assert.matches("✗", vim.wo[win].winbar)
  end)

  it("commands: :Slop rest run <name>, env completion, cookies clear", function()
    http_file("n.http", ('### N\n# @name named\nPOST %s/login\n\n{"user": "n"}'):format(srv.url))
    run_and_wait(function()
      vim.cmd("Slop rest run named")
    end)
    assert.equal("/login", srv.requests[1].path)
    local spec = require("slop.core.registry").spec("rest")
    assert.are.same({ "named" }, spec.commands.run.complete("na", {}))
    assert.truthy(vim.uv.fs_stat(root .. "/.nvim/state/rest/cookies-none.txt"))
    vim.cmd("Slop rest cookies clear")
    assert.falsy(vim.uv.fs_stat(root .. "/.nvim/state/rest/cookies-none.txt"))
  end)

  it(":Slop rest run <name> in a non-http buffer does not run request-like lines of that buffer", function()
    http_file("n.http", ('### Login\nPOST %s/login\n\n{"user": "real"}'):format(srv.url))
    -- API docs in Markdown: same heading, a request-like line below it
    h.write(root .. "/README.md", ("### Login\nGET %s/me\n"):format(srv.url))
    vim.cmd.edit(root .. "/README.md")
    run_and_wait(function()
      vim.cmd("Slop rest run Login")
    end)
    assert.equal("/login", srv.requests[1].path)
  end)

  it(":Slop rest run <name> prefers the current http file, wherever its cursor is", function()
    http_file("a_other.http", ("### x\n# @name dup\nGET %s/fail"):format(srv.url))
    local f = http_file("b_mine.http", ("@v = 1\n\n### x\n# @name dup\nGET %s/me"):format(srv.url))
    vim.cmd.edit(f)
    vim.api.nvim_win_set_cursor(0, { 1, 0 }) -- on the file variables, outside every request block
    run_and_wait(function()
      vim.cmd("Slop rest run dup")
    end)
    assert.equal("/me", srv.requests[1].path)
  end)

  it("<CR> in a block without a request line runs nothing (not the request above it)", function()
    local f = http_file("draft.http", ("### Delete\nDELETE %s/me\n\n### Draft\n# TODO\n"):format(srv.url))
    vim.cmd.edit(f)
    vim.api.nvim_win_set_cursor(0, { 5, 0 })
    h.feed("<CR>")
    vim.wait(100)
    assert.equal(0, #srv.requests)
    assert.truthy(vim.iter(notes):any(function(n)
      return n.msg:find("no request under the cursor", 1, true) ~= nil
    end))
  end)

  it("lints parser warnings as diagnostics", function()
    local f = http_file("lint.http", "POST http://x/a\n\n{}\n> {% client.global.set('a', 1) %}")
    vim.cmd.edit(f)
    local d = vim.diagnostic.get(0)
    assert.equal(1, #d)
    assert.matches("script blocks", d[1].message)
  end)

  it("<CR> runs the request under the cursor of the CURRENT window (buffer shown twice)", function()
    local f = http_file("two.http", ("### one\nGET %s/me?one\n\n### two\nGET %s/me?two"):format(srv.url, srv.url))
    vim.cmd.edit(f)
    vim.api.nvim_win_set_cursor(0, { 2, 0 })
    vim.cmd("belowright split")
    vim.api.nvim_win_set_cursor(0, { 5, 0 })
    assert.not_equal(vim.api.nvim_get_current_win(), vim.fn.bufwinid(0)) -- the first window is the other one
    run_and_wait(function()
      h.feed("<CR>")
    end)
    assert.equal("two", srv.requests[1].query)
  end)

  it("a dependency answering >= 400 stops the run, and runs again the next time", function()
    local f = http_file(
      "dep.http",
      table.concat({
        "@pw = wrong",
        "### Auth",
        "# @name auth",
        ("POST %s/auth"):format(srv.url),
        "",
        '{"pw": "{{pw}}"}',
        "",
        "### Me",
        "# @name me",
        ("GET %s/me"):format(srv.url),
        "Authorization: Bearer {{auth.response.body.$.token}}",
      }, "\n")
    )
    vim.cmd.edit(f)
    vim.api.nvim_win_set_cursor(0, { 10, 0 })
    local api = require("slop.modules.rest.api")
    local entry
    local function run()
      entry = nil
      api.run(api.request_at_cursor(0), {
        on_done = function(e)
          entry = e
        end,
      })
      wait_for(function()
        return entry ~= nil
      end)
    end
    run()
    assert.equal("dependency 'auth' failed: HTTP 401 Unauthorized", entry.err)
    assert.equal(401, entry.res.status) -- the dependency's response is what the view shows
    assert.equal(1, #srv.requests)
    -- the password is fixed: the failed response must not count as "auth already ran"
    vim.api.nvim_buf_set_lines(0, 0, 1, false, { "@pw = right" })
    local select = vim.ui.select
    vim.ui.select = function(items, opts, cb)
      assert.matches("POST auth", opts.prompt)
      cb(items[2])
    end
    run()
    vim.ui.select = select
    assert.is_nil(entry.err)
    assert.are.same({ "/auth", "/auth", "/me" }, {
      srv.requests[1].path,
      srv.requests[2].path,
      srv.requests[3].path,
    })
    assert.equal("Bearer tok-right", vim.json.decode(entry.res.body).auth)
  end)

  it("an unwritable project root does not stop requests (no history, no jar, warned once)", function()
    local ro = h.tmpdir("readonly")
    vim.fn.mkdir(ro .. "/.git", "p")
    h.write(ro .. "/ro.http", ("GET %s/me"):format(srv.url))
    vim.cmd.edit(ro .. "/ro.http")
    vim.uv.fs_chmod(ro, 365) -- 0555
    local enforced = vim.fn.filewritable(ro) == 0 -- (root ignores permissions)
    local ok, err = pcall(function()
      run_and_wait(function()
        rest.run_cursor()
      end)
      run_and_wait(function()
        rest.run_cursor()
      end)
    end)
    vim.uv.fs_chmod(ro, 493)
    assert.is_true(ok, tostring(err))
    assert.equal(2, #srv.requests)
    if enforced then
      local warned = vim.tbl_filter(function(n)
        return n.msg:find("cannot create the state folder", 1, true) ~= nil
      end, notes)
      assert.equal(1, #warned)
      assert.is_nil(vim.uv.fs_stat(ro .. "/.nvim"))
    end
  end)

  it("keeps the state folder, the history and the cookie jar private", function()
    local f = http_file("p.http", ('POST %s/login\n\n{"user": "p"}'):format(srv.url))
    vim.cmd.edit(f)
    run_and_wait(function()
      rest.run_cursor()
    end)
    local dir = root .. "/.nvim/state/rest"
    assert.equal(448, vim.uv.fs_stat(dir).mode % 512)
    assert.equal(384, vim.uv.fs_stat(dir .. "/cookies-none.txt").mode % 512)
    assert.equal(384, vim.uv.fs_stat(dir .. "/history.json").mode % 512)
  end)

  it("cancel replaces the running state of the view", function()
    local f = http_file("hang.http", ("GET %s/hang"):format(srv.url))
    vim.cmd.edit(f)
    rest.run_cursor()
    wait_for(function()
      return #srv.requests == 1
    end)
    local win = require("slop.core.ui.scratch").win("rest/result")
    assert.matches("running", vim.wo[win].winbar)
    assert.is_true(rest.cancel())
    assert.matches("request cancelled", vim.wo[win].winbar)
    assert.falsy(vim.wo[win].winbar:find("running", 1, true))
  end)

  it("r in the result window reruns in the project of the request, not the cwd's", function()
    local other = h.tmpdir("other")
    vim.fn.mkdir(other .. "/.git", "p")
    h.write(other .. "/http-client.env.json", vim.json.encode({ dev = { base = srv.url } }))
    h.write(other .. "/o.http", "### o\n# @name o\nGET {{base}}/me")
    vim.cmd.edit(other .. "/o.http") -- the cwd stays `root`
    vim.api.nvim_win_set_cursor(0, { 3, 0 })
    run_and_wait(function()
      rest.run_cursor()
    end)
    vim.api.nvim_set_current_win(require("slop.core.ui.scratch").win("rest/result"))
    local api = require("slop.modules.rest.api")
    assert.equal(other, api.root())
    run_and_wait(function()
      h.feed("r")
    end)
    assert.equal(2, #srv.requests)
    assert.is_nil(api._state.results[root])
    assert.equal(200, api._state.results[other].res.status)
  end)

  it("chains inside an unnamed http buffer", function()
    vim.cmd("enew")
    vim.bo.filetype = "http"
    vim.api.nvim_buf_set_lines(0, 0, -1, false, {
      "@base = " .. srv.url,
      "### Login",
      "# @name login",
      "POST {{base}}/login",
      "",
      '{"user": "unnamed"}',
      "",
      "### Me",
      "# @name me",
      "GET {{base}}/me",
      "Authorization: Bearer {{login.response.body.$.token}}",
    })
    vim.api.nvim_win_set_cursor(0, { 10, 0 })
    run_and_wait(function()
      rest.run_cursor()
    end)
    wait_for(function()
      return #srv.requests == 2
    end)
    assert.are.same({ "/login", "/me" }, { srv.requests[1].path, srv.requests[2].path })
    assert.equal("Bearer tok-unnamed", srv.requests[2].headers.authorization)
  end)

  it("a loaded <file>.orig buffer does not replace the requests of <file>", function()
    local f = http_file("api.http", "### Real\n# @name real\nGET http://x/real")
    h.write(root .. "/api.http.orig", "### Old\n# @name old\nDELETE http://x/old")
    vim.cmd.edit(root .. "/api.http.orig") -- only the backup is loaded
    local p = require("slop.modules.rest.discover").parse(f)
    assert.are.same({ "real", "GET", "http://x/real" }, { p.requests[1].name, p.requests[1].method, p.requests[1].url })
    local of_file = vim.tbl_filter(function(r)
      return r.file == f
    end, rest.requests(root))
    assert.are.same(
      { "real" },
      vim.tbl_map(function(r)
        return r.name
      end, of_file)
    )
  end)

  it("keeps literal dollar names in scans, unsaved requests and environment lookups", function()
    local dir = root .. "/$HOME"
    local f = http_file("$HOME/api/posts.$HOME.http", "GET /original")
    h.write(dir .. "/http-client.env.json", '{"dev":{"label":"example"}}')
    h.write(dir .. "/vendor/ignored.http", "GET /ignored")
    local discover = require("slop.modules.rest.discover")
    assert.same({ f }, discover.get(dir).files)
    assert.equal("/original", discover.parse(f).requests[1].url)
    assert.equal("example", require("slop.modules.rest.env").load(f, dir, "dev").label)
    vim.cmd.edit(vim.fn.fnameescape(f))
    vim.api.nvim_set_current_line("GET /updated")
    local req = require("slop.modules.rest.api").request_at_cursor(0)
    assert.equal(f, req.file)
    assert.equal("/updated", discover.parse(f).requests[1].url)
    vim.cmd("enew!")
  end)

  it("status() never scans the project", function()
    h.write(root .. "/http-client.env.json", vim.json.encode({ dev = { base = "x" } }))
    local discover = require("slop.modules.rest.discover")
    local scan, scans = discover.scan, 0
    discover.scan = function(...)
      scans = scans + 1
      return scan(...)
    end
    discover.invalidate()
    for _ = 1, 5 do
      assert.equal("", rest.status())
    end
    assert.equal(0, scans)
    discover.get(root) -- a picker / run scanned meanwhile
    assert.equal("rest[dev]", rest.status())
    require("slop.modules.rest.history").set_env(root, "prod")
    assert.equal("rest[prod]", rest.status())
    assert.equal(1, scans)
  end)

  it("running a request does not scan the project (the dev default comes from the env files it sees)", function()
    h.write(root .. "/api/http-client.env.json", vim.json.encode({ dev = { base = srv.url } }))
    local f = http_file("api/e.http", "GET {{base}}/me")
    local discover = require("slop.modules.rest.discover")
    local scan, scans = discover.scan, 0
    discover.scan = function(...)
      scans = scans + 1
      return scan(...)
    end
    discover.invalidate()
    vim.cmd.edit(f)
    local entry
    local api = require("slop.modules.rest.api")
    api.run(api.request_at_cursor(0), {
      on_done = function(e)
        entry = e
      end,
    })
    wait_for(function()
      return entry ~= nil
    end)
    assert.equal(200, entry.res.status)
    assert.equal("dev", entry.env)
    assert.equal(0, scans)
  end)

  it("the parse cache notices a same-size rewrite within the same second", function()
    local f = http_file("same.http", "GET http://x/aaaa")
    local discover = require("slop.modules.rest.discover")
    assert.equal("http://x/aaaa", discover.parse(f).requests[1].url)
    h.write(f, "GET http://x/bbbb")
    assert.equal("http://x/bbbb", discover.parse(f).requests[1].url)
  end)

  it("a late pretty-print of an older response does not overwrite a newer result", function()
    local view = require("slop.modules.rest.view")
    local format, pending = view.format, nil
    view.format = function(body, _, _, cb)
      pending = function()
        cb(body)
      end
    end
    local old = { status = 200, headers = {}, body = '{"old": true}', content_type = "application/json" }
    view.show({ req = { method = "GET", url = "/a" }, res = old })
    view.format = format
    view.show({ req = { method = "GET", url = "/b" }, err = "GET /b: unresolved variable: {{id}}" })
    pending() -- the old pretty-printer finishes last
    local buf = assert(result_buf())
    assert.equal("GET /b: unresolved variable: {{id}}", vim.api.nvim_buf_get_lines(buf, 0, 1, false)[1])
  end)

  it("rejects a rounded JSON number even if its exact digits are also in a string", function()
    local view = require("slop.modules.rest.view")
    local executable, system, formatted = vim.fn.executable, vim.system, nil
    vim.fn.executable = function()
      return 1
    end
    vim.system = function(_, _, cb)
      cb({ code = 0, stdout = '[1234567890123456800,"1234567890123456789"]\n' })
      return {}
    end
    view.format('[1234567890123456789,"1234567890123456789"]', "json", true, function(text)
      formatted = text
    end)
    vim.fn.executable, vim.system = executable, system
    wait_for(function()
      return formatted ~= nil
    end)
    assert.matches("^%[%s*1234567890123456789,", formatted)
  end)

  it("the result keys (H, q, r) are back after the result buffer was :bdelete'd", function()
    local view = require("slop.modules.rest.view")
    local function show()
      local shown
      local res = { status = 200, headers = {}, body = "hi", content_type = "text/plain" }
      view.show({ req = { method = "GET", url = "/x" }, res = res }, function(b)
        shown = b
      end)
      wait_for(function()
        return shown ~= nil
      end)
      return shown
    end
    vim.cmd("bdelete! " .. show()) -- clears the buffer's mappings (the buffer itself stays)
    local buf = show()
    local lhs = vim.tbl_map(function(m)
      return m.lhs
    end, vim.api.nvim_buf_get_keymap(buf, "n"))
    for _, key in ipairs({ "H", "q", "r" }) do
      assert.truthy(vim.tbl_contains(lhs, key), key .. " not mapped: " .. vim.inspect(lhs))
    end
  end)

  it("shows CRLF text bodies without CRs and SVG as XML", function()
    local view = require("slop.modules.rest.view")
    local function show(ctype, body, method)
      local shown
      local res = { status = 200, headers = {}, body = body, content_type = ctype }
      view.show({ req = { method = method or "GET", url = "/x" }, res = res }, function(b)
        shown = b
      end)
      wait_for(function()
        return shown ~= nil
      end)
      return vim.api.nvim_buf_get_lines(shown, 0, -1, false), vim.bo[shown].filetype
    end
    assert.are.same({ "line one", "line two" }, (show("text/plain", "line one\r\nline two\r\n")))
    local lines, ft = show("image/svg+xml", '<svg xmlns="http://www.w3.org/2000/svg"/>')
    assert.equal("xml", ft)
    assert.truthy(table.concat(lines, "\n"):find("<svg", 1, true))
    assert.is_true(view.is_binary("\0\1", "image/png"))
    assert.same({ "" }, (show("image/png", "", "HEAD")))
  end)
  -- Requests are told apart by file ------------------------------------------------------------------------

  it("a stored response belongs to the request of its file: two files may each have a `login`", function()
    local function file(scope)
      return http_file(
        scope .. ".http",
        table.concat({
          ("@base = %s/%s"):format(srv.url, scope),
          "### Login",
          "# @name login",
          "POST {{base}}/login",
          "",
          "{}",
          "",
          "### Me",
          "# @name me",
          "GET {{base}}/me",
          "Authorization: Bearer {{login.response.body.$.token}}",
        }, "\n")
      )
    end
    local api = require("slop.modules.rest.api")
    local function run_me(f)
      vim.cmd.edit(f)
      vim.api.nvim_win_set_cursor(0, { 10, 0 })
      local entry
      api.run(api.request_at_cursor(0), {
        on_done = function(e)
          entry = e
        end,
      })
      wait_for(function()
        return entry ~= nil
      end)
      return entry
    end
    local prod, staging = file("prod"), file("staging")
    assert.equal("Bearer prod-token", vim.json.decode(run_me(prod).res.body).auth)
    -- staging's own login runs, and staging's `me` never carries the prod token
    assert.equal("Bearer staging-token", vim.json.decode(run_me(staging).res.body).auth)
    assert.are.same(
      { "/prod/login", "/prod/me", "/staging/login", "/staging/me" },
      vim.tbl_map(function(r)
        return r.path
      end, srv.requests)
    )
    -- each file keeps its own: prod's `me` again needs no login, and gets prod's token
    assert.equal("Bearer prod-token", vim.json.decode(run_me(prod).res.body).auth)
    assert.equal(5, #srv.requests)
  end)

  -- Running a request again -----------------------------------------------------------------------------------

  local function sent()
    return vim.tbl_map(function(r)
      return r.method .. " " .. r.path .. (r.query ~= "" and ("?" .. r.query) or "")
    end, srv.requests)
  end

  local function run_named(name)
    local api = require("slop.modules.rest.api")
    local entry
    api.run(assert(api.find(name)), {
      show = false,
      on_done = function(e)
        entry = e
      end,
    })
    wait_for(function()
      return entry ~= nil
    end)
    return entry
  end

  local function login_chain(base)
    return {
      "### login",
      "GET " .. base .. "/login",
      "### me",
      "GET " .. base .. "/me",
      "Authorization: Bearer {{login.response.body.$.token}}",
    }
  end

  it("reuses explicit login and csrf when a target rolls the session expiry and curl reorders the jar", function()
    local text = table.concat({
      "@base = " .. srv.url,
      "### login",
      "POST {{base}}/as/admin",
      "### csrf",
      "GET {{base}}/chain/csrf",
      "### me",
      "# @depends login, csrf",
      "GET {{base}}/chain/me",
      "### customer",
      "POST {{base}}/as/customer",
    }, "\n")
    vim.cmd.edit(http_file("multi.http", text))
    run_named("login")
    for _ = 1, 4 do
      local e = run_named("me")
      assert.is_nil(e.err)
      local cookie = vim.json.decode(e.res.body).cookie
      assert.matches("sid=admin", cookie)
      assert.matches("csrf=2", cookie)
      local lines = rest.plan("me")
      assert.matches("cached", lines[1])
      assert.matches("cached", lines[2])
    end
    assert.same({
      "POST /as/admin",
      "GET /chain/csrf",
      "GET /chain/me",
      "GET /chain/me",
      "GET /chain/me",
      "GET /chain/me",
    }, sent())
    run_named("customer")
    assert.matches("repeat write", rest.plan("me")[1])
    local original = vim.ui.select
    local prompt
    vim.ui.select = function(_, opts, cb)
      prompt = opts.prompt
      cb("Cancel")
    end
    rest.run("me")
    vim.ui.select = original
    assert.matches("POST login", prompt)
    assert.equal(7, #srv.requests)
    run_named("login")
    -- Setting the same value again must retain ownership even without a jar diff.
    run_named("login")
    run_named("customer")
    assert.matches("repeat write", rest.plan("me")[1])
    run_named("login")
    local path = require("slop.modules.rest.history").cookie_file(root, nil)
    assert(os.remove(path))
    assert.matches("repeat write", rest.plan("me")[1])
  end)

  it("rotating a sticky cookie on every hop never blocks a target or repeats the create", function()
    local text = table.concat({
      "@base = " .. srv.url,
      "### login",
      "POST {{base}}/chain/sticky-login",
      "### create",
      "# @depends login",
      "POST {{base}}/chain/sticky-create",
      "### show",
      "# @depends login",
      "GET {{base}}/chain/sticky-show/{{create.response.body.$.id}}",
      "### health",
      "GET {{base}}/chain/sticky-health",
    }, "\n")
    vim.cmd.edit(http_file("sticky.http", text))
    run_named("login")
    for i = 1, 3 do
      if i == 2 then
        run_named("health")
      end
      local e = run_named("show")
      assert.is_nil(e.err)
      assert.equal("show", e.req.name)
      local lines = rest.plan("show")
      assert.matches("cached", lines[1])
      assert.matches("cached", lines[2])
    end
    assert.same({
      "POST /chain/sticky-login",
      "POST /chain/sticky-create",
      "GET /chain/sticky-show/2",
      "GET /chain/sticky-health",
      "GET /chain/sticky-show/2",
      "GET /chain/sticky-show/2",
    }, sent())
  end)

  it("observes redirect-only and 500 session rotations without repeating either POST", function()
    local text = table.concat({
      "@base = " .. srv.url,
      "### login",
      "POST {{base}}/as/admin",
      "### create",
      "# @depends login",
      "POST {{base}}/rotate/create",
      "",
      "{}",
      "### show",
      "# @depends login",
      "GET {{base}}/rotate/fail/{{create.response.body.$.id}}",
    }, "\n")
    vim.cmd.edit(http_file("redirect.http", text))
    run_named("login")
    for _ = 1, 3 do
      local e = run_named("show")
      assert.equal("show", e.req.name, e.err)
      assert.equal(500, e.res.status)
      local lines = rest.plan("show")
      assert.matches("cached", lines[1])
      assert.matches("cached", lines[2])
    end
    assert.same({
      "POST /as/admin",
      "POST /rotate/create",
      "GET /rotate/result",
      "GET /rotate/fail/7",
      "GET /rotate/fail/7",
      "GET /rotate/fail/7",
    }, sent())
    assert.equal("sid=rotated", srv.requests[4].headers.cookie)
    assert.equal("sid=error4", srv.requests[5].headers.cookie)
    assert.equal("sid=error5", srv.requests[6].headers.cookie)
  end)

  it("allows a login to consume the nonce of an earlier dependency", function()
    local text = table.concat({
      "@base = " .. srv.url,
      "### nonce",
      "GET {{base}}/chain/nonce",
      "### login",
      "POST {{base}}/consume",
      "### me",
      "# @depends nonce, login",
      "GET {{base}}/me",
    }, "\n")
    vim.cmd.edit(http_file("consume.http", text))
    for _ = 1, 3 do
      assert.is_nil(run_named("me").err)
    end
    assert.matches("nonce=1", srv.requests[2].headers.cookie)
    assert.same({ "GET /chain/nonce", "POST /consume", "GET /me", "GET /me", "GET /me" }, sent())
  end)

  it("keeps an admin-created ID usable by the customer without reusing the admin login afterwards", function()
    local text = table.concat({
      "@base = " .. srv.url,
      "### loginAdmin",
      "POST {{base}}/as/admin",
      "### loginCustomer",
      "POST {{base}}/as/customer",
      "### createAsAdmin",
      "# @depends loginAdmin",
      "POST {{base}}/echo/create",
      "### readAsCustomer",
      "# @depends createAsAdmin, loginCustomer",
      "GET {{base}}{{createAsAdmin.response.body.$.path}}",
      "### adminPage",
      "# @depends loginAdmin",
      "GET {{base}}/me",
    }, "\n")
    vim.cmd.edit(http_file("roles.http", text))
    assert.is_nil(run_named("readAsCustomer").err)
    assert.equal("sid=admin", srv.requests[2].headers.cookie)
    assert.equal("sid=customer", srv.requests[4].headers.cookie)
    assert.matches("repeat write", rest.plan("adminPage")[1])
    -- If the customer login is already cached, an earlier admin login will displace it.
    -- Include it in the confirmation before either write is sent.
    assert.matches("repeat write", rest.plan("readAsCustomer")[3])
    local choose = vim.ui.select
    local prompted
    vim.ui.select = function(_, opts, cb)
      prompted = opts.prompt
      cb("Cancel")
    end
    rest.run("readAsCustomer")
    local mixed = prompted
    rest.run("adminPage")
    vim.ui.select = choose
    assert.matches("POST loginCustomer", mixed)
    assert.matches("POST loginAdmin", prompted)
    assert.equal(4, #srv.requests)
    run_named("loginAdmin")
    assert.equal("sid=admin", vim.json.decode(run_named("adminPage").res.body).cookie)
  end)

  it("binds a cached write to the session it used and ignores unrelated jar entries", function()
    local text = table.concat({
      "@base = " .. srv.url,
      "### admin",
      "POST {{base}}/as/admin",
      "### customer",
      "POST {{base}}/as/customer",
      "### create",
      "POST {{base}}/echo/create",
      "### show",
      "GET {{base}}{{create.response.body.$.path}}",
    }, "\n")
    vim.cmd.edit(http_file("session.http", text))
    run_named("admin")
    local jar = require("slop.modules.rest.history").cookie_file(root, nil)
    local original = h.read(jar)
    local function extra(value)
      local entries = {
        "elsewhere.test\tFALSE\t/\tFALSE\t0\tsid\t" .. value,
        "127.0.0.1\tFALSE\t/other\tFALSE\t0\tsid\t" .. value,
        "127.0.0.1\tFALSE\t/\tFALSE\t0\tanalytics\t" .. value,
      }
      h.write(jar, original .. table.concat(entries, "\n") .. "\n")
    end
    extra("one")
    run_named("create")
    assert.matches("sid=admin", srv.requests[2].headers.cookie)
    assert.matches("analytics=one", srv.requests[2].headers.cookie)
    extra("two")
    assert.matches("cached", rest.plan("show")[1])
    assert.is_nil(run_named("show").err)
    run_named("customer")
    assert.matches("repeat write", rest.plan("show")[1])
  end)

  it("isolates cookie jars per environment; manual headers and failures leave sessions alone", function()
    h.write(root .. "/http-client.env.json", '{"admin":{"who":"admin"},"customer":{"who":"customer"}}')
    local legacy = root .. "/.nvim/state/rest/cookies.txt"
    h.write(legacy, "# Netscape HTTP Cookie File\n127.0.0.1\tFALSE\t/\tFALSE\t0\tsid\tlegacy\n")
    vim.cmd.edit(http_file(
      "jar.http",
      table.concat({
        "### login",
        "POST " .. srv.url .. "/as/{{who}}",
        "### me",
        "GET " .. srv.url .. "/me",
        "### manual",
        "GET " .. srv.url .. "/as/other",
        "cOoKie: sid=manual",
        "### down",
        "GET http://127.0.0.1:1/",
        "Cookie: sid=offline",
      }, "\n")
    ))
    local hist = require("slop.modules.rest.history")
    local function who()
      return vim.json.decode(run_named("me").res.body).cookie
    end
    rest.env("admin")
    assert.is_nil(who())
    run_named("login")
    assert.equal("sid=admin", who())
    local admin = assert(hist.cookie_file(root, "admin"))
    local before = h.read(admin)
    rest.env("customer")
    assert.is_nil(who())
    run_named("login")
    assert.equal("sid=customer", who())
    local customer = assert(hist.cookie_file(root, "customer"))
    assert.not_equal(admin, customer)
    rest.env("admin")
    assert.is_nil(run_named("manual").resolved.cookie_jar)
    assert.equal("sid=manual", srv.requests[#srv.requests].headers.cookie)
    assert.truthy(run_named("down").err)
    assert.equal(before, h.read(admin))
    assert.equal("sid=admin", who())
    vim.cmd("Slop rest cookies")
    assert.equal(admin, vim.api.nvim_buf_get_name(0))
    vim.cmd.close()
    vim.cmd("Slop rest cookies clear")
    assert.is_nil(vim.uv.fs_stat(admin))
    assert.truthy(vim.uv.fs_stat(customer))
    assert.matches("legacy", h.read(legacy))
    rest.env("customer")
    assert.equal("sid=customer", who())
  end)

  it("isolates chain results by environment and keeps a running chain on one selection", function()
    h.write(
      root .. "/http-client.env.json",
      vim.json.encode({
        dev = { base = srv.url .. "/dev" },
        prod = { base = srv.url .. "/prod" },
      })
    )
    vim.cmd.edit(http_file("api.http", table.concat(login_chain("{{base}}"), "\n")))
    rest.env("dev")
    local events = require("slop.core.events")
    local sub = events.on("rest", "Response", function(d)
      if d.name == "login" then
        rest.env("prod")
      end
    end)
    local dev = run_named("me")
    events.off(sub)
    assert.equal("dev", dev.env)
    assert.equal("Bearer dev-token", vim.json.decode(dev.res.body).auth)
    assert.equal("Bearer prod-token", vim.json.decode(run_named("me").res.body).auth)
    rest.env("dev")
    assert.equal("Bearer dev-token", vim.json.decode(run_named("me").res.body).auth)
    assert.same({ "GET /dev/login", "GET /dev/me", "GET /prod/login", "GET /prod/me", "GET /dev/me" }, sent())
  end)

  it("separates like-named dependencies of unnamed buffers", function()
    for _, scope in ipairs({ "one", "two" }) do
      vim.cmd.enew()
      vim.bo.filetype = "http"
      vim.api.nvim_buf_set_lines(0, 0, -1, false, login_chain(srv.url .. "/" .. scope))
      assert.equal("Bearer " .. scope .. "-token", vim.json.decode(run_named("me").res.body).auth)
    end
    assert.equal(4, #srv.requests)
  end)

  it("a failed refresh invalidates the previously successful login", function()
    vim.cmd.edit(http_file("api.http", table.concat(login_chain(srv.url .. "/dev"), "\n")))
    assert.equal(200, run_named("login").res.status)
    vim.api.nvim_buf_set_lines(0, 1, 2, false, { "GET " .. srv.url .. "/moved" })
    assert.truthy(run_named("login").err)
    assert.matches("dependency 'login' failed", run_named("me").err)
    assert.same({ "GET /dev/login", "GET /moved", "GET /moved" }, sent())
  end)

  it("last and result rerun refuse a different method even at the same position or with the same name", function()
    vim.cmd.edit(http_file("items.http", "### list\nGET " .. srv.url .. "/echo/items"))
    run_and_wait(rest.run_cursor)
    local api = require("slop.modules.rest.api")
    local runner = require("slop.modules.rest.runner")
    runner.execute = function()
      error("unexpected rerun")
    end
    vim.api.nvim_buf_set_lines(0, 0, -1, false, { "### remove", "DELETE " .. srv.url .. "/echo/items/1" })
    rest.last()
    api.rerun_view()
    vim.api.nvim_buf_set_lines(0, 0, 1, false, { "### list" })
    api.reset()
    rest.last()
    assert.same({ "GET /echo/items" }, sent())
  end)

  it("<leader>rl finds an untitled request again after the file was edited above it", function()
    local f =
      http_file("items.http", ("###\nDELETE %s/echo/items/1\n\n###\nGET %s/echo/items\n"):format(srv.url, srv.url))
    vim.cmd.edit(f)
    vim.api.nvim_win_set_cursor(0, { 5, 0 })
    run_and_wait(function()
      rest.run_cursor()
    end)
    -- three lines above: the DELETE now sits on the line the GET was on
    vim.api.nvim_buf_set_lines(0, 0, 0, false, { "# Items API", "# (staging)", "" })
    vim.cmd("silent write")
    assert.matches("^DELETE", vim.api.nvim_buf_get_lines(0, 4, 5, false)[1])
    run_and_wait(function()
      h.feed(" rl")
    end)
    -- (a later session: all it has is the history file)
    require("slop.modules.rest.api").reset()
    run_and_wait(function()
      h.feed(" rl")
    end)
    assert.are.same({ "GET /echo/items", "GET /echo/items", "GET /echo/items" }, sent())
    -- its URL edited in place: every other request is as it was, so it is still that one (the edit applies)
    vim.api.nvim_buf_set_lines(0, 7, 8, false, { ("GET %s/echo/items?page=2"):format(srv.url) })
    run_and_wait(function()
      h.feed(" rl")
    end)
    assert.equal("GET /echo/items?page=2", sent()[4])
    -- edited AND among other requests now: it cannot be told any more. Nothing is sent, rather than another one
    vim.api.nvim_buf_set_lines(0, 0, -1, false, {
      "###",
      ("DELETE %s/echo/items/1"):format(srv.url),
      "###",
      ("GET %s/echo/other"):format(srv.url),
      "###",
      ("PUT %s/echo/third"):format(srv.url),
    })
    notes = {}
    h.feed(" rl")
    vim.wait(200)
    assert.equal(4, #srv.requests)
    assert.truthy(vim.iter(notes):any(function(n)
      return n.msg:find("last request not found in items.http", 1, true) ~= nil
    end))
    -- the history file holds no URL (query strings carry API keys): hashes only
    local hist = h.read(root .. "/.nvim/state/rest/history.json")
    assert.falsy(hist:find("echo", 1, true), hist)
  end)

  it("r in the result view reruns the shown request where it is now, never the one that took its line", function()
    local f = http_file(
      "r.http",
      ("###\nGET %s/echo/items\n###\nGET %s/echo/health\n###\nDELETE %s/echo/items/42\n"):format(
        srv.url,
        srv.url,
        srv.url
      )
    )
    vim.cmd.edit(f)
    vim.api.nvim_win_set_cursor(0, { 4, 0 })
    run_and_wait(function()
      rest.run_cursor()
    end)
    -- the first request is deleted: the DELETE's request line is on line 4 now, where the shown GET was
    vim.api.nvim_buf_set_lines(0, 0, 2, false, {})
    assert.matches("^DELETE", vim.api.nvim_buf_get_lines(0, 3, 4, false)[1])
    local api = require("slop.modules.rest.api")
    run_and_wait(function()
      api.rerun_view()
    end)
    assert.are.same({ "GET /echo/health", "GET /echo/health" }, sent())
    -- the shown request is deleted too: nothing runs
    vim.api.nvim_buf_set_lines(0, 0, 2, false, {})
    notes = {}
    api.rerun_view()
    vim.wait(200)
    assert.equal(2, #srv.requests)
    assert.truthy(vim.iter(notes):any(function(n)
      return n.msg:find("no longer in r.http", 1, true) ~= nil
    end))
  end)

  it("<leader>rl after a run in an unnamed buffer reruns that request, not an older one from a file", function()
    local f = http_file("old.http", ("### Drop\nDELETE %s/echo/cache\n"):format(srv.url))
    vim.cmd.edit(f)
    vim.api.nvim_win_set_cursor(0, { 2, 0 })
    run_and_wait(function()
      rest.run_cursor()
    end)
    vim.cmd("enew")
    vim.bo.filetype = "http"
    vim.api.nvim_buf_set_lines(0, 0, -1, false, { ("GET %s/echo/status"):format(srv.url) })
    run_and_wait(function()
      rest.run_cursor()
    end)
    -- (the buffer is read again: an edit applies)
    vim.api.nvim_buf_set_lines(0, 0, -1, false, { "# note", ("GET %s/echo/status?v=2"):format(srv.url) })
    run_and_wait(function()
      h.feed(" rl")
    end)
    assert.are.same({ "DELETE /echo/cache", "GET /echo/status", "GET /echo/status?v=2" }, sent())
    -- a later session cannot run it again (the buffer is gone), and the DELETE was not the last request
    require("slop.modules.rest.api").reset()
    notes = {}
    h.feed(" rl")
    vim.wait(200)
    assert.equal(3, #srv.requests)
    assert.truthy(vim.iter(notes):any(function(n)
      return n.msg:find("unnamed buffer", 1, true) ~= nil
    end))
  end)

  -- State on disk ---------------------------------------------------------------------------------------------

  it("a cookie jar shipped as a symbolic link is replaced: nothing is written or chmod'ed through it", function()
    local victim = h.tmpdir("victim") .. "/authorized_keys"
    h.write(victim, "ssh-ed25519 AAAA user@host\n")
    vim.uv.fs_chmod(victim, 420) -- 0644
    vim.fn.mkdir(root .. "/.nvim/state/rest", "p")
    vim.uv.fs_symlink(victim, root .. "/.nvim/state/rest/cookies-none.txt")
    local f = http_file("c.http", ('POST %s/login\n\n{"user": "c"}'):format(srv.url))
    vim.cmd.edit(f)
    run_and_wait(function()
      rest.run_cursor()
    end)
    -- (curl opens its -c file for writing before it writes the new jar beside it: through the link, that
    -- emptied the link's target)
    assert.equal("ssh-ed25519 AAAA user@host\n", h.read(victim))
    assert.equal(420, vim.uv.fs_stat(victim).mode % 512)
    local jar = root .. "/.nvim/state/rest/cookies-none.txt"
    assert.equal("file", vim.uv.fs_lstat(jar).type)
    assert.truthy(h.read(jar):find("s1", 1, true))
    -- a link to a directory: chmod 0600 through it made that directory unusable
    vim.uv.fs_unlink(jar)
    local dir = h.tmpdir("victimdir")
    vim.uv.fs_chmod(dir, 493) -- 0755
    vim.uv.fs_symlink(dir, jar)
    run_and_wait(function()
      rest.run_cursor()
    end)
    assert.equal(493, vim.uv.fs_stat(dir).mode % 512)
    assert.equal("file", vim.uv.fs_lstat(jar).type)
  end)

  it("a state folder that is a symbolic link is not used: no history and no jar where it points", function()
    local elsewhere = h.tmpdir("elsewhere")
    h.write(elsewhere .. "/history.json", '{"mine": true}\n')
    vim.uv.fs_chmod(elsewhere, 493) -- 0755
    vim.fn.mkdir(root .. "/.nvim/state", "p")
    vim.uv.fs_symlink(elsewhere, root .. "/.nvim/state/rest")
    local f = http_file("l.http", ('POST %s/login\n\n{"user": "l"}'):format(srv.url))
    vim.cmd.edit(f)
    run_and_wait(function()
      rest.run_cursor()
    end)
    run_and_wait(function()
      rest.run_cursor()
    end)
    assert.equal(2, #srv.requests) -- (requests still run)
    assert.equal('{"mine": true}\n', h.read(elsewhere .. "/history.json"))
    assert.is_nil(vim.uv.fs_stat(elsewhere .. "/cookies-none.txt"))
    assert.equal(493, vim.uv.fs_stat(elsewhere).mode % 512)
    local warned = vim.tbl_filter(function(n)
      return n.msg:find("cannot create the state folder", 1, true) ~= nil
    end, notes)
    assert.equal(1, #warned)
    assert.matches("symbolic link", warned[1].msg)
  end)

  it("the env selection of another Neovim instance is not overwritten by this one's old copy", function()
    local history = require("slop.modules.rest.history")
    h.write(root .. "/http-client.env.json", vim.json.encode({ dev = { b = "d" }, prod = { b = "p" } }))
    local f = http_file("i.http", ("GET %s/me"):format(srv.url))
    rest.env("prod") -- (this instance has the history in memory now)
    local path = root .. "/.nvim/state/rest/history.json"
    -- another instance selects dev: the last explicit selection
    local other = vim.json.decode(h.read(path))
    other.env = "dev"
    vim.wait(20) -- (a later mtime)
    h.write(path, vim.json.encode(other))
    vim.cmd.edit(f)
    run_and_wait(function()
      rest.run_cursor() -- writes the history (recent, last)
    end)
    local now = vim.json.decode(h.read(path))
    assert.equal("dev", now.env)
    assert.equal("i.http#L1", now.recent[1])
    assert.equal("dev", rest.current_env())
    assert.equal("dev", history.env(root))
  end)

  -- Failures ----------------------------------------------------------------------------------------------------

  it("a transfer that failed after a status line is a failure, as a dependency too (and it runs again)", function()
    local f = http_file(
      "moved.http",
      table.concat({
        "### Login",
        "# @name login",
        "# @timeout 3s",
        ("POST %s/moved"):format(srv.url),
        "",
        "{}",
        "",
        "### Me",
        "# @name me",
        ("GET %s/me"):format(srv.url),
        "Authorization: Bearer {{login.response.body.$.token}}",
      }, "\n")
    )
    vim.cmd.edit(f)
    local api = require("slop.modules.rest.api")
    local function run(lnum)
      vim.api.nvim_win_set_cursor(0, { lnum, 0 })
      local entry
      api.run(api.request_at_cursor(0), {
        on_done = function(e)
          entry = e
        end,
      })
      wait_for(function()
        return entry ~= nil
      end)
      return entry
    end
    -- the 302 leads to a dead port: curl fails, with the 302 in its header dump
    local e = run(4)
    assert.matches("onnect", e.err)
    assert.equal(302, e.res.status) -- (shown: its Location says where it went)
    local win = require("slop.core.ui.scratch").win("rest/result")
    assert.matches("✗", vim.wo[win].winbar)
    assert.falsy(vim.wo[win].winbar:find("✓", 1, true))
    assert.equal(e, select(2, api.results())) -- `fix` can work on it
    assert.is_nil(api.response(e.req, root)) -- nothing to chain from
    -- as a dependency: a repeat POST needs confirmation and the target cannot use a partial response
    local choose = vim.ui.select
    vim.ui.select = function(items, opts, cb)
      assert.matches("POST login", opts.prompt)
      cb(items[2])
    end
    for _ = 1, 2 do
      e = run(10)
      assert.matches("^dependency 'login' failed: .*onnect", e.err)
    end
    vim.ui.select = choose
    assert.are.same({ "/moved", "/moved", "/moved" }, {
      srv.requests[1].path,
      srv.requests[2].path,
      srv.requests[3].path,
    })
    assert.equal(3, #srv.requests)
  end)

  it("a request that works again is no longer the failed one", function()
    local f = http_file("again.http", ('### Auth\n# @name auth\nPOST %s/auth\n\n{"pw": "wrong"}\n'):format(srv.url))
    vim.cmd.edit(f)
    vim.api.nvim_win_set_cursor(0, { 3, 0 })
    local api = require("slop.modules.rest.api")
    run_and_wait(function()
      rest.run_cursor()
    end)
    assert.equal(401, select(2, api.results()).res.status)
    vim.api.nvim_buf_set_lines(0, 4, 5, false, { '{"pw": "right"}' })
    run_and_wait(function()
      rest.run_cursor()
    end)
    local last, failed = api.results()
    assert.equal(200, last.res.status)
    assert.is_nil(failed) -- `fix` must not send the old 401 with the repaired block
  end)

  it("the unresolved-variable diagnostic goes away when the request resolves", function()
    local f = http_file("late.http", "GET {{base}}/me")
    vim.cmd.edit(f)
    rest.run_cursor()
    vim.wait(100)
    assert.equal(1, #vim.diagnostic.get(0, { severity = vim.diagnostic.severity.ERROR }))
    h.write(root .. "/http-client.env.json", vim.json.encode({ dev = { base = srv.url } }))
    run_and_wait(function()
      rest.run_cursor()
    end)
    assert.equal(1, #srv.requests)
    assert.equal(0, #vim.diagnostic.get(0, { severity = vim.diagnostic.severity.ERROR }))
  end)

  -- What is shown and sent ------------------------------------------------------------------------------------

  it("the winbar does not show what variables took from .env / private env files, nor secret query values", function()
    h.write(root .. "/.env", "API_KEY=sk_dotenv_SECRET_123\nPAGE=2\n")
    h.write(root .. "/http-client.private.env.json", vim.json.encode({ dev = { pw = "PRIVATE PW" } }))
    local f = http_file(
      "w.http",
      ("GET %s/me?api_key={{API_KEY}}&pw={{pw}}&page={{PAGE}}&token=literal123&q=users"):format(srv.url)
    )
    vim.cmd.edit(f)
    run_and_wait(function()
      rest.run_cursor()
    end)
    -- (the request itself has them)
    assert.equal("api_key=sk_dotenv_SECRET_123&pw=PRIVATE%20PW&page=2&token=literal123&q=users", srv.requests[1].query)
    local bar = vim.wo[require("slop.core.ui.scratch").win("rest/result")].winbar
    for _, secret in ipairs({ "sk_dotenv_SECRET_123", "PRIVATE", "literal123" }) do
      assert.falsy(bar:find(secret, 1, true), secret .. " in the winbar: " .. bar)
    end
    -- short values of names that are not sensitive stay readable
    assert.truthy(bar:find("GET /me?api_key=•••&pw=•••&page=2&token=•••&q=users", 1, true), bar)
    assert.matches("200", bar)
  end)

  it("H: every header is a line of the buffer, however many and however long", function()
    local view = require("slop.modules.rest.view")
    local headers = { { "Content-Type", "text/plain" } }
    for i = 1, 60 do
      headers[#headers + 1] = { ("X-Header-%02d"):format(i), "value-" .. i }
    end
    local long = string.rep("long-value-", 40) .. "END"
    headers[#headers + 1] = { "X-Long", long }
    local shown
    local res = { status = 200, reason = "OK", version = "1.1", headers = headers, body = "hi" }
    view.show({ req = { method = "GET", url = "/x" }, res = res }, function(b)
      shown = b
    end)
    wait_for(function()
      return shown ~= nil
    end)
    assert.are.same({ "hi" }, vim.api.nvim_buf_get_lines(shown, 0, -1, false))
    view.toggle_headers()
    local lines = vim.api.nvim_buf_get_lines(shown, 0, -1, false)
    assert.equal(1 + 62 + 1 + 1, #lines) -- status line, headers, blank line, body
    assert.equal("HTTP/1.1 200 OK", lines[1])
    assert.equal("X-Header-01: value-1", lines[3])
    assert.equal("X-Long: " .. long, lines[63])
    assert.are.same({ "", "hi" }, { lines[64], lines[65] })
    -- the next response: its own headers, still above the body
    res = { status = 404, reason = "Not Found", version = "2", headers = { { "A", "b" } }, body = "no" }
    view.show({ req = { method = "GET", url = "/y" }, res = res }, function(b)
      shown = b
    end)
    assert.are.same({ "HTTP/2 404 Not Found", "A: b", "", "no" }, vim.api.nvim_buf_get_lines(shown, 0, -1, false))
    view.toggle_headers()
    assert.are.same({ "no" }, vim.api.nvim_buf_get_lines(shown, 0, -1, false))
  end)

  it("on the wire: a JSON body is labelled as JSON, a multipart body has CRLF line endings", function()
    local f = http_file(
      "wire.http",
      table.concat({
        "### json",
        ("POST %s/echo/json"):format(srv.url),
        "",
        '{"a": 1}',
        "",
        "### multipart",
        ("POST %s/echo/up"):format(srv.url),
        "Content-Type: multipart/form-data; boundary=B",
        "",
        "--B",
        'Content-Disposition: form-data; name="a"',
        "",
        "1",
        "--B--",
      }, "\n")
    )
    vim.cmd.edit(f)
    for _, lnum in ipairs({ 2, 7 }) do
      vim.api.nvim_win_set_cursor(0, { lnum, 0 })
      run_and_wait(function()
        rest.run_cursor()
      end)
    end
    assert.equal("application/json", srv.requests[1].headers["content-type"])
    assert.equal('{"a": 1}', srv.requests[1].body)
    assert.equal('--B\r\nContent-Disposition: form-data; name="a"\r\n\r\n1\r\n--B--\r\n', srv.requests[2].body)
  end)
end)
