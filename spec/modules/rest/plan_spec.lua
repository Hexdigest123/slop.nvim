local h = require("helpers")
local a = vim.api

describe("rest preflight", function()
  local root, rest, api, runner, sent, notes, choices, allow, answer
  local input, select, secret = vim.ui.input, vim.ui.select, vim.fn.inputsecret

  local function edit(lines)
    h.write(root .. "/api.http", table.concat(lines, "\n"))
    vim.cmd.edit(root .. "/api.http")
  end

  local function response(status, body)
    return { status = status, headers = {}, body = body or "" }
  end

  before_each(function()
    h.reset()
    root = h.tmpdir("preflight")
    vim.fn.mkdir(root .. "/.git", "p")
    vim.cmd.cd(root)
    vim.cmd("silent! only!")
    vim.cmd.enew({ bang = true })
    sent, notes, choices, allow = {}, {}, {}, false
    vim.notify = function(msg)
      notes[#notes + 1] = msg
    end
    vim.ui.select = function(items, opts, cb)
      choices[#choices + 1] = opts.prompt
      cb(items[allow and 2 or 1])
    end
    h.source_plugin()
    require("slop").setup({ rest = { result = { format = false } } })
    rest = require("slop").rest
    api = require("slop.modules.rest.api")
    runner = require("slop.modules.rest.runner")
    answer = function()
      return response(200, '{"token":"synthetic","id":123}')
    end
    runner.execute = function(r, cb)
      sent[#sent + 1] = r
      vim.schedule(function()
        cb(answer(r))
      end)
      return {
        is_active = function()
          return false
        end,
      }
    end
  end)

  after_each(function()
    vim.ui.input, vim.ui.select, vim.fn.inputsecret = input, select, secret
    require("slop.core.registry").disable("rest")
  end)

  local function run(name)
    local entry
    api.run(assert(api.find(name)), {
      show = false,
      on_done = function(e)
        entry = e
      end,
    })
    assert.is_true(vim.wait(1000, function()
      return not api._state.running
    end))
    return entry
  end

  local chain = {
    "@base = https://one.test",
    "### login",
    "POST {{base}}/login",
    "",
    '{"password":"{{password}}"}',
    "### me",
    "GET {{base}}/me",
    "Authorization: Bearer {{login.response.body.$.token}}",
  }

  it("rechecks credentials and host, confirms stale writes and never forwards an old token", function()
    h.write(root .. "/.env", "password=first")
    edit(chain)
    answer = function(r)
      return response(200, r.body and vim.json.encode({ token = r.url .. vim.json.decode(r.body).password }) or "")
    end
    assert.equal("Bearer https://one.test/loginfirst", run("me").resolved.headers[1][2])
    assert.matches("cached", rest.plan("me")[1])
    run("me")
    assert.equal(3, #sent)
    h.write(root .. "/.env", "password=second")
    assert.matches("confirm: repeat write", rest.plan("me")[1])
    assert.is_nil(run("me"))
    assert.equal(3, #sent)
    assert.matches("POST login", choices[1])
    allow = true
    assert.equal("Bearer https://one.test/loginsecond", run("me").resolved.headers[1][2])
    a.nvim_buf_set_lines(0, 0, 1, false, { "@base = https://two.test" })
    assert.equal("Bearer https://two.test/loginsecond", run("me").resolved.headers[1][2])
    assert.equal(3, #choices)
    a.nvim_buf_set_lines(0, 6, 7, false, { "GET https://third.test/me" })
    assert.matches("different origins", run("me").err)
    assert.equal(7, #sent)
  end)

  it("checks required fields on a 200, rejects expired credentials and invalidates after 401", function()
    h.write(root .. "/.env", "password=first")
    edit(chain)
    local replies = {
      response(200, '{"error":"bad login"}'),
      response(200, '{"token":"old","expires_in":0}'),
      response(200, '{"token":"fresh","expires_in":3600}'),
      response(401),
      response(200, '{"token":"replacement"}'),
      response(200),
    }
    answer = function()
      return table.remove(replies, 1)
    end
    assert.matches("missing {{login.response.body", run("me").err)
    assert.is_nil(api.response(api.find("login")))
    assert.equal(1, #sent)
    allow = true
    assert.matches("expired", run("me").err)
    assert.equal(2, #sent)
    assert.equal(401, run("me").res.status)
    assert.is_nil(api.response(api.find("login")))
    allow = false
    assert.is_nil(run("me"))
    assert.equal(4, #sent)
    allow = true
    assert.equal("Bearer replacement", run("me").resolved.headers[1][2])
    assert.equal(6, #sent)
  end)

  it("revalidates every ancestor and records a new version even for identical response bytes", function()
    edit({
      "### source",
      "GET https://one.test/id",
      "### create",
      "# @depends source",
      "POST https://one.test/create",
      "### result",
      "GET https://one.test/{{create.response.body.$.id}}",
    })
    run("result")
    run("result")
    assert.equal(4, #sent)
    run("source")
    local lines = rest.plan("result")
    assert.matches("cached", lines[1])
    assert.matches("repeat write", lines[2])
    assert.is_nil(run("result"))
    assert.equal(5, #sent)
    allow = true
    run("result")
    assert.equal(7, #sent)
    a.nvim_buf_set_lines(0, 1, 2, false, { "GET https://one.test/new" })
    allow = false
    assert.is_nil(run("result"))
    assert.equal(7, #sent) -- the warning precedes even the GET
  end)

  it("blocks an explicit cookie dependency returning a JSON error with HTTP 200", function()
    edit({ "### auth", "POST https://one.test/login", "### me", "# @depends auth", "GET https://one.test/me" })
    answer = function()
      return response(200, '{"error":{"message":"bad account"}}')
    end
    assert.matches("response contains an error", run("me").err)
    assert.is_nil(run("me"))
    assert.equal(1, #sent)
    assert.matches("POST auth", choices[1])
  end)

  it("does not deliver an approval to an edited request or across a disable", function()
    edit({
      "### create",
      "POST https://one.test/create",
      "### inspect",
      "GET https://one.test",
      "",
      "// {{create.response.body.$.id}}",
    })
    local choose
    vim.ui.select = function(_, _, cb)
      choose = cb
    end
    rest.run("inspect")
    a.nvim_buf_set_lines(0, 1, 2, false, { "POST https://one.test/other" })
    choose("Run")
    assert.equal(0, #sent)
    assert.is_false(api._state.running)
    rest.run("inspect")
    vim.cmd("Slop modules disable rest")
    vim.cmd("Slop modules enable rest")
    choose("Run")
    assert.equal(0, #sent)
    assert.is_false(api._state.running)
  end)

  it("keeps a transfer and its input state intact during a preview, even for broken inputs", function()
    edit({
      "### busy",
      "GET https://one.test/busy",
      "### create",
      "POST https://one.test/create",
      "",
      "< ./absent.json",
      "### final",
      "GET https://one.test/{{create.response.body.$.id}}",
    })
    local done
    runner.execute = function(_, cb)
      done = cb
      return {
        cancel = function()
          done = nil
        end,
      }
    end
    rest.run("busy")
    local seq, current = api._state.seq, require("slop.modules.rest.view").current()
    local file = root .. "/.nvim/state/rest/history.json"
    local before = h.read(file)
    local lines = rest.plan("final")
    assert.matches("missing include", lines[1])
    assert.equal(seq, api._state.seq)
    assert.is_true(api._state.running)
    assert.equal(current, require("slop.modules.rest.view").current())
    assert.equal(before, h.read(file))
    done(response(200, "finished"))
    assert.equal("finished", api.results().res.body)
  end)

  it("collects all prompts first, ignores shadowed aliases, and keeps explicit dependencies", function()
    edit({
      "@id = {{create.response.body.$.id}}",
      "@alias = {{id}}",
      "### create",
      "POST https://one.test/orders",
      "### show",
      "# @prompt id Existing order",
      "GET https://one.test/{{alias}}",
      "### explicit",
      "# @depends create",
      "# @prompt id",
      "GET https://one.test/{{id}}",
    })
    vim.ui.input = function(_, cb)
      cb(nil)
    end
    assert.equal(1, #rest.plan("show"))
    assert.equal(2, #rest.plan("explicit"))
    run("show")
    run("explicit")
    assert.equal(0, #sent)
    assert.is_nil(vim.uv.fs_stat(root .. "/.nvim"))
    vim.ui.input = function(_, cb)
      cb("42")
    end
    assert.equal("https://one.test/42", run("show").resolved.url)
    assert.equal(1, #sent)
    run("explicit")
    assert.equal("POST", sent[2].method)
    assert.equal(3, #sent)
  end)

  it("keeps credential prompts out of input history, ShaDa and defaults", function()
    edit({
      "### login",
      "# @prompt password",
      "# @prompt-secret custom",
      "# @prompt passphrase",
      "# @prompt totp",
      "# @prompt passcode",
      "POST https://one.test/login",
      "",
      "{{password}} {{custom}} {{passphrase}} {{totp}} {{passcode}}",
    })
    local old, oldfile = vim.o.shada, vim.o.shadafile
    local path = root .. "/prompt.shada"
    local calls = 0
    vim.ui.input = function()
      error("unexpected ordinary prompt")
    end
    vim.fn.inputsecret = function(prompt, default)
      assert.is_nil(default)
      calls = calls + 1
      a.nvim_feedkeys(vim.keycode("synthetic-value-" .. calls .. "<CR>"), "nt", false)
      return secret(prompt)
    end
    local ok, err = pcall(function()
      vim.o.shada, vim.o.shadafile = "'10,@50", path
      vim.fn.histadd("@", "visible-control")
      for i = 0, 1 do
        local expected = {}
        for j = 1, 5 do
          expected[j] = "synthetic-value-" .. (5 * i + j)
        end
        assert.equal(table.concat(expected, " "), run("login").resolved.body)
      end
      vim.cmd("wshada! " .. vim.fn.fnameescape(path))
      local disk = assert(h.read(path))
      assert.matches("visible%-control", disk)
      assert.falsy(disk:find("synthetic-value", 1, true))
      assert.falsy(vim.inspect(api._state.prompts):find("synthetic-value", 1, true))
      assert.falsy(h.read(root .. "/.nvim/state/rest/history.json"):find("synthetic-value", 1, true))
    end)
    vim.o.shada, vim.o.shadafile = old, oldfile
    assert(ok, err)
    vim.fn.inputsecret = function()
      return ""
    end
    run("login")
    assert.equal(2, #sent)
  end)

  it("plans built-in environment lookups precisely without calling overrides or revealing credentials", function()
    local key = "SLOP_REST_TEST_PLAN_PW"
    local old = vim.env[key]
    vim.env[key] = "private-process"
    h.write(root .. "/.env", "HOST=private-host.test\nUSER_LOGIN=private-file\n")
    edit({
      "### login",
      "POST https://{{$dotenv HOST}}/login",
      "",
      '{"u":"{{$dotenv USER_LOGIN}}","pw":"{{$processEnv SLOP_REST_TEST_PLAN_PW}}"}',
      "### me",
      "GET https://{{$dotenv HOST}}/me",
      "Authorization: Bearer {{login.response.body.$.token}}",
      "### typo",
      "GET https://one.test/{{$uuidd}}/{{$dotenv ABSENT_VAR}}",
    })
    local ok, err = pcall(function()
      assert.is_nil(run("me").err)
      local lines = rest.plan("me")
      assert.matches("cached", lines[1])
      assert.falsy(table.concat(lines):find("private", 1, true))
      assert.falsy(table.concat(lines):find("dynamic", 1, true))
      assert.is_nil(run("me").err)
      assert.equal(3, #sent)
      assert.equal(0, #choices)
      vim.env[key] = "new-value"
      assert.matches("repeat write", rest.plan("me")[1])
      vim.env[key] = nil
      assert.matches("missing: %$processEnv SLOP_REST_TEST_PLAN_PW", rest.plan("me")[1])
      assert.matches("missing: %$dotenv ABSENT_VAR", rest.plan("typo")[1])
      assert.matches("missing: %$uuidd", rest.plan("typo")[1])
      local calls = 0
      local function count()
        calls = calls + 1
        return "from-user"
      end
      require("slop").setup({ rest = { dynamic = { processEnv = count, dotenv = count } } })
      assert.matches("dynamic", rest.plan("me")[1])
      assert.equal(0, calls)
      assert.equal(3, #sent)
    end)
    vim.env[key] = old
    assert(ok, err)
  end)

  it("masks ambiguous userinfo while preserving plain numeric ports and bracketed IPv6", function()
    edit({
      "### hash",
      "GET https://alice:pw#x@one.test/path",
      "### query",
      "GET https://alice:pw?x@one.test/path",
      "### slash",
      "GET https://alice:pw/x@one.test/path",
      "### numeric",
      "GET https://alice:123#x@one.test/path",
      "### bare",
      "GET https://private-token/x@one.test/path",
      "### badport",
      "GET https://alice:pw/path",
      "### good",
      "GET https://alice:pw@one.test:8443/path",
      "### ipv6",
      "GET https://[::1]:8443/path",
    })
    for _, name in ipairs({ "hash", "query", "slash", "numeric", "bare", "badport" }) do
      local line = rest.plan(name)[1]
      assert.falsy(line:find("alice", 1, true), line)
      assert.falsy(line:find("private-token", 1, true), line)
      assert.matches("https://•••", line)
    end
    assert.matches("https://one%.test:8443/", rest.plan("good")[1])
    assert.matches("https://%[::1%]:8443/", rest.plan("ipv6")[1])
  end)

  it("confirms a write inferred only from a comment-like body and preserves real text", function()
    edit({
      "### create",
      "POST https://one.test/orders",
      "### show",
      "GET https://one.test/show",
      "",
      "# next {{create.response.body.$.id}}",
      "### text",
      "POST https://one.test/text",
      "",
      "alpha",
      "# real text",
      "omega",
    })
    assert.matches("comment%-like body", rest.plan("show")[1])
    assert.is_nil(run("show"))
    assert.equal(0, #sent)
    assert.matches("POST create", choices[1])
    allow = true
    assert.equal("# next 123", run("show").resolved.body)
    assert.equal("alpha\n# real text\nomega", run("text").resolved.body)
    assert.equal(2, #choices)
  end)

  it("does not execute dependencies for a known unresolved variable and freezes dynamic inputs", function()
    local calls = 0
    require("slop").setup({
      rest = {
        dynamic = {
          next = function()
            calls = calls + 1
            return tostring(calls)
          end,
        },
      },
    })
    edit({
      "### create",
      "POST https://one.test/create",
      "### get",
      "GET https://one.test/{{create.response.body.$.id}}/{{$next}}/{{$next}}",
      "X-Header: {{missing_for_preflight}}",
    })
    assert.matches("missing_for_preflight", run("get").err)
    assert.equal(0, #sent)
    a.nvim_buf_set_lines(0, 4, 5, false, {})
    calls = 0
    assert.equal("https://one.test/123/1/2", run("get").resolved.url)
    assert.equal(2, calls)
  end)

  it("last retries the selected request after correcting an unknown dependency", function()
    edit({ "### previous", "GET https://one.test/old", "### item", "# @depends missing", "GET https://one.test/item" })
    run("previous")
    assert.matches("unknown request", run("item").err)
    assert.equal(1, #sent)
    a.nvim_buf_set_lines(0, 3, 4, false, {})
    rest.last()
    assert.is_true(vim.wait(1000, function()
      return not api._state.running
    end))
    assert.equal("https://one.test/item", sent[2].url)
  end)

  it("plans by cursor and name without executing code, exposing credentials or creating state", function()
    local function forbidden()
      error("preview tried to execute a request or a prompt")
    end
    runner.execute, vim.ui.input, vim.ui.select, vim.fn.inputsecret = forbidden, forbidden, forbidden, forbidden
    local calls = 0
    require("slop").setup({
      rest = { dynamic = {
        custom = function()
          calls = calls + 1
        end,
      } },
    })
    require("slop.services.ai.backend").request = forbidden
    h.write(root .. "/.env", "PRIVATE_HOST=hidden.local\n")
    edit({
      "### login",
      "# @prompt-secret identity",
      "POST https://{{PRIVATE_HOST}}/literal-private-path",
      "X-Identity: {{identity}}",
      "### target",
      "# @depends login",
      "GET https://user:example-password@one.test/users?token=literal-key",
      "Authorization: Bearer literal-header",
      "X-ID: {{$custom}} {{$uuid}} {{rest_missing_xyz}}",
    })
    a.nvim_win_set_cursor(0, { 7, 0 })
    local edited, tick = a.nvim_get_current_buf(), a.nvim_buf_get_changedtick(0)
    local state = vim.deepcopy(api._state)
    local lines = rest.plan()
    assert.same(lines, rest.plan("target"))
    assert.equal(2, #lines)
    assert.matches("1. login  POST", lines[1])
    assert.matches("prompt: identity", lines[1])
    assert.matches("2. target  GET https://one.test/", lines[2])
    assert.matches("dynamic", lines[2])
    assert.matches("missing: rest_missing_xyz", lines[2])
    for _, value in ipairs({ "user", "hidden.local", "example-password", "literal-" }) do
      assert.falsy(table.concat(lines):find(value, 1, true))
    end
    vim.cmd("Slop rest plan target")
    assert.equal("rest/plan", require("slop.core.ui.scratch").name(a.nvim_get_current_buf()))
    assert.is_false(vim.bo.modifiable)
    assert.same(lines, a.nvim_buf_get_lines(0, 0, -1, false))
    h.feed("q")
    assert.equal(edited, a.nvim_get_current_buf())
    assert.equal(tick, a.nvim_buf_get_changedtick(0))
    assert.equal(0, calls)
    assert.same(state, api._state)
    assert.is_nil(vim.uv.fs_stat(root .. "/.nvim"))
    assert.same({ "target" }, require("slop.core.registry").spec("rest").commands.plan.complete("tar"))
  end)

  it("plans a picker selection outside HTTP; late selection after disable is inert", function()
    edit(chain)
    vim.cmd.enew()
    local select_request
    package.loaded["slop.core.ui.picker"] = {
      pick = function(items, opts)
        assert.is_nil(opts.preview)
        assert.falsy(vim.inspect(items):find("password", 1, true))
        select_request = function()
          opts.on_select(items[2])
        end
      end,
    }
    vim.cmd("Slop rest plan")
    select_request()
    assert.matches("login", vim.fn.getline(1))
    assert.matches("me", vim.fn.getline(2))
    h.feed("q")
    vim.cmd("Slop rest plan")
    vim.cmd("Slop modules disable rest")
    vim.cmd("Slop modules enable rest")
    select_request()
    assert.is_nil(require("slop.core.ui.scratch").find("rest/plan"))
    assert.equal(0, #sent)
    assert.is_nil(vim.uv.fs_stat(root .. "/.nvim"))
  end)

  it("previews and runs a moved picker entry with its current variables, refusing a method change", function()
    edit({ "@id = first", "### show", "GET https://one.test/{{id}}" })
    local item, picker
    require("slop.core.ui.picker").pick = function(items, opts)
      item, picker = items[1], opts
    end
    rest.pick()
    a.nvim_buf_set_lines(0, 0, 0, false, { "@id = earlier", "### draft", "# no request" })
    assert.same({ "### show", "GET https://one.test/{{id}}" }, picker.preview(item).lines)
    picker.on_select(item, "edit")
    assert.equal(6, a.nvim_win_get_cursor(0)[1])
    assert.is_true(vim.bo.modified)
    rest.pick()
    a.nvim_buf_set_lines(0, 0, 0, false, { "# moved again", "", "" })
    picker.on_select(item)
    assert.is_true(vim.wait(1000, function()
      return not api._state.running
    end))
    assert.equal("https://one.test/first", sent[1].url)
    rest.pick()
    a.nvim_buf_set_lines(0, 8, 9, false, { "HEAD https://one.test/{{id}}" })
    picker.on_select(item)
    assert.equal(1, #sent)
  end)

  it("keeps a failed POST when a different body at the same URL succeeds", function()
    edit({ "POST https://one.test/items", "", "a", "###", "POST https://one.test/items", "", "b" })
    local reply
    runner.execute = function(_, cb)
      reply = cb
    end
    local function run_at(line, status)
      a.nvim_win_set_cursor(0, { line, 0 })
      api.run(api.request_at_cursor(), { show = false })
      a.nvim_buf_set_lines(0, 0, 0, false, { "# moved while waiting" })
      reply(response(status))
      local _, failed = api.results()
      return failed
    end
    local failed = assert(run_at(1, 500))
    assert.equal(failed, run_at(6, 200))
    assert.is_nil(run_at(3, 200))
  end)

  it("cancelling clears the previous result and retains the shown request for a query edit", function()
    edit({ "GET https://one.test/old", "###", "GET https://one.test/item?v=1" })
    rest.run_cursor()
    assert.is_true(vim.wait(1000, function()
      return not api._state.running
    end))
    local view = require("slop.modules.rest.view")
    view.toggle_headers()
    a.nvim_win_set_cursor(0, { 3, 0 })
    rest.run_cursor()
    assert.is_true(rest.cancel())
    local buf = require("slop.core.ui.scratch").find(view.NAME)
    assert.same({ "" }, a.nvim_buf_get_lines(buf, 0, -1, false))
    a.nvim_buf_set_lines(0, 2, 3, false, { "GET https://one.test/item?v=2" })
    api.rerun_view()
    assert.is_true(vim.wait(1000, function()
      return not api._state.running
    end))
    assert.equal("https://one.test/item?v=2", sent[3].url)
    assert.equal(sent[3], api.results().resolved)
  end)

  it("cancellation while opening the result window leaves the cancelled winbar in place", function()
    edit({ "GET https://one.test/item" })
    local view = require("slop.modules.rest.view")
    view.show({ req = { method = "GET", url = "/old" }, res = response(200, "old") })
    view.close()
    a.nvim_create_autocmd("BufWinEnter", { pattern = "slop://rest/result", once = true, callback = rest.cancel })
    rest.run_cursor()
    assert.equal(0, #sent)
    local win = require("slop.core.ui.scratch").win("rest/result")
    assert.matches("request cancelled", vim.wo[win].winbar)
    assert.same({ "" }, a.nvim_buf_get_lines(a.nvim_win_get_buf(win), 0, -1, false))
  end)

  it("refuses both rerun paths after wiping the unnamed source", function()
    vim.bo.filetype = "http"
    local src = a.nvim_get_current_buf()
    a.nvim_buf_set_lines(src, 0, -1, false, { "POST https://one.test/create" })
    rest.run_cursor()
    assert.is_true(vim.wait(1000, function()
      return not api._state.running
    end))
    a.nvim_buf_delete(src, { force = true })
    vim.cmd("Slop rest last")
    a.nvim_set_current_win(require("slop.core.ui.scratch").win("rest/result"))
    h.feed("r")
    assert.equal(1, #sent)
    assert.matches("last request not found", table.concat(notes))
    assert.matches("no longer", table.concat(notes))
  end)

  it("disabling cancels transfers, drops callbacks and lint, and supports a clean reload", function()
    edit({ "### get", "GET https://one.test", "> ./unsupported.js" })
    local b = a.nvim_get_current_buf()
    local late, cancelled
    runner.execute = function(_, cb)
      late = cb
      return {
        is_active = function()
          return true
        end,
        cancel = function()
          cancelled = true
        end,
      }
    end
    rest.run_cursor()
    local registry = require("slop.core.registry")
    local ns = require("slop.core.util").ns("rest.diagnostics")
    assert.equal(1, #vim.diagnostic.get(b, { namespace = ns }))
    require("slop").setup({ rest = false })
    assert.is_true(cancelled)
    assert.equal("disabled", registry.status("rest"))
    assert.is_nil(require("slop").load("rest"))
    assert.is_nil(require("slop.core.ui.scratch").find("rest/result"))
    assert.equal("", vim.fn.maparg("<CR>", "n"))
    a.nvim_exec_autocmds("TextChanged", { buffer = b })
    assert.equal(0, #vim.diagnostic.get(b, { namespace = ns }))
    assert.is_nil(rest.run_cursor())
    assert.is_false(api._state.running)
    vim.cmd("Slop modules enable rest")
    assert.equal(1, #vim.diagnostic.get(b, { namespace = ns }))
    late(response(200, "late"))
    assert.is_nil(api.results())
    assert.is_nil(require("slop.core.ui.scratch").find("rest/result"))
    local submit
    vim.ui.input = function(_, cb)
      submit = cb
    end
    a.nvim_buf_set_lines(b, 0, -1, false, { "# @prompt label", "GET https://one.test/{{label}}" })
    rest.run_cursor()
    vim.cmd("Slop modules disable rest")
    vim.cmd("Slop modules enable rest")
    submit("old")
    assert.same({}, api._state.prompts)
    assert.is_false(api._state.running)
  end)
end)
