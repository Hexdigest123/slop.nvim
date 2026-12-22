local h = require("helpers")
local mock = require("services.ai.mock_server")

describe("rest cookie ownership across independent branches", function()
  local srv, root, api, rest, prompts, approve, calls, limit, cookie, expired, login_form
  local choose = vim.ui.select

  before_each(function()
    h.reset()
    root = h.tmpdir("rest-roles")
    vim.fn.mkdir(root .. "/.git", "p")
    vim.cmd.cd(root)
    vim.cmd.enew({ bang = true })
    vim.notify = function() end
    h.source_plugin()
    require("slop").setup({ ai = false })
    api = require("slop.modules.rest.api")
    rest = require("slop").rest
    prompts, approve, calls, limit, expired = {}, true, 0, 0, false
    login_form = false
    vim.ui.select = function(items, opts, cb)
      prompts[#prompts + 1] = opts.prompt
      cb(items[approve and 2 or 1])
    end
    local runner = require("slop.modules.rest.runner")
    local execute = runner.execute
    runner.execute = function(r, cb)
      calls = calls + 1
      -- No automatic retries or redirects: cap actual transfers before they reach the wire.
      if calls > limit then
        cb(nil, { kind = "curl", message = "transfer budget exceeded" })
        return
      end
      return execute(r, cb)
    end
    srv = mock.start(function(req, res)
      local who = req.path:match("^/login/(%w+)$")
      local headers = {}
      if who and not login_form then
        headers["Set-Cookie"] = cookie .. "=" .. who .. #srv.requests .. "; Path=/; HttpOnly"
      elseif req.path == "/logout" or expired then
        headers["Set-Cookie"] = cookie .. "=; Path=/; HttpOnly; Max-Age=0"
      elseif req.path == "/profile" or req.path == "/dashboard" then
        local role = (req.headers.cookie or ""):match("=(%a+)") or "guest"
        headers["Set-Cookie"] = cookie .. "=" .. role .. #srv.requests .. "; Path=/; HttpOnly"
      end
      res.json(200, { id = 7 }, headers)
    end)
  end)

  after_each(function()
    vim.ui.select = choose
    srv:stop()
  end)

  local function load(method, key, extra)
    cookie = key
    local text = table.concat({
      "@base = " .. srv.url,
      "### loginAdmin",
      method .. " {{base}}/login/admin",
      "### loginCustomer",
      method .. " {{base}}/login/customer",
      "### createAsAdmin",
      "# @depends loginAdmin",
      "POST {{base}}/orders",
      "",
      "{}",
      "### readAsCustomer",
      "# @depends createAsAdmin, loginCustomer",
      "GET {{base}}/orders/{{createAsAdmin.response.body.$.id}}",
      "### adminPage",
      "# @depends loginAdmin",
      "GET {{base}}/admin",
      "### customerPage",
      "# @depends loginCustomer",
      "GET {{base}}/customer",
      "### health",
      "GET {{base}}/health",
      "### check",
      "# @depends health, saveAdmin",
      "GET {{base}}/admin",
      "### saveAdmin",
      "# @depends loginAdmin",
      "POST {{base}}/save",
      extra or "",
    }, "\n")
    h.write(root .. "/roles.http", text)
    vim.cmd.edit(root .. "/roles.http")
  end

  local orders
  local function run(name, budget, expected_error)
    local start = #srv.requests
    limit = calls + budget
    local entry
    prompts = {}
    api.run(assert(api.find(name)), {
      show = false,
      on_done = function(e)
        entry = e
      end,
    })
    assert.is_true(vim.wait(3000, function()
      return not api._state.running
    end, 5))
    assert.truthy(calls <= limit, name .. " exceeded the transfer limit")
    if expected_error then
      assert.matches(expected_error, entry and entry.err)
      assert.falsy(entry.err:find("run again", 1, true))
      return
    end
    if not approve then
      assert.is_nil(entry)
      assert.equal(start, #srv.requests)
      return
    end
    assert.truthy(entry, name)
    assert.is_nil(entry.err, name .. ": " .. tostring(entry.err))
    assert.equal(name, entry.req.name)
    local created = 0
    for i = start + 1, #srv.requests do
      local r = srv.requests[i]
      local role = (r.headers.cookie or ""):match("=(%a+)")
      if r.path == "/orders" then
        assert.equal("POST", r.method)
        assert.equal("admin", role)
        assert.truthy(name == "readAsCustomer" or name == "newPage")
        created = created + 1
        if orders > 0 then
          assert.matches("POST createAsAdmin", table.concat(prompts))
        end
        orders = orders + 1
      elseif r.path == "/admin" or r.path == "/save" or r.path == "/logout" then
        assert.equal("admin", role)
      elseif r.path == "/customer" or r.path == "/orders/7" then
        assert.equal("customer", role)
      end
    end
    assert.truthy(created <= 1, "duplicate order")
    if name == "readAsCustomer" then
      assert.equal("/orders/7", srv.requests[#srv.requests].path)
    end
  end

  it("stops an unforeseen switch before the target write and asks before restoring the session", function()
    local extra = table.concat({
      "### fresh",
      "GET {{base}}/login/admin",
      "### submit",
      "# @depends fresh, loginCustomer",
      "POST {{base}}/submit",
    }, "\n")
    load("POST", "unfamiliar", extra)
    run("customerPage", 2)
    limit = calls + 1
    api.run(assert(api.find("submit")), { show = false })
    assert.is_true(vim.wait(3000, function()
      return not api._state.running
    end, 5))
    assert.equal(3, calls)
    assert.equal("/login/admin", srv.requests[3].path)
    assert.matches("changed a cached session", api.results().err)
    run("submit", 0, "conflicting cookie dependencies")
    assert.same({}, prompts)
    approve = false
    run("customerPage", 0)
    assert.matches("POST loginCustomer", table.concat(prompts))
    approve = true
    run("customerPage", 2)
    assert.equal("/login/customer", srv.requests[4].path)
  end)

  local conflicting = table.concat({
    "### createAsCustomer",
    "# @depends loginCustomer",
    "POST {{base}}/customer-orders",
    "### adminReadsOrder",
    "# @depends loginAdmin, createAsCustomer",
    "GET {{base}}/admin/orders/{{createAsCustomer.response.body.$.id}}",
    "### customerReads",
    "# @depends loginCustomer, createAsAdmin",
    "GET {{base}}/orders/{{createAsAdmin.response.body.$.id}}",
    "### ship",
    "# @depends createAsAdmin, createAsCustomer, loginAdmin",
    "POST {{base}}/ship",
    "### adminAgain",
    "# @depends loginAdmin",
    "GET {{base}}/admin/again",
    "### aba",
    "# @depends createAsAdmin, createAsCustomer, adminAgain",
    "GET {{base}}/admin",
  }, "\n")

  for _, name in ipairs({ "adminReadsOrder", "customerReads", "ship", "aba" }) do
    it("blocks " .. name .. " at the first known conflict and before any retries", function()
      load("POST", "sid", conflicting)
      local first_write = name == "ship" or name == "aba"
      run(name, first_write and 3 or 2, "conflicting cookie dependencies")
      assert.equal(first_write and 3 or 2, #srv.requests)
      for i, req in ipairs(srv.requests) do
        if first_write and i == 2 then
          assert.equal("/orders", req.path)
          assert.matches("sid=admin", req.headers.cookie)
        else
          assert.matches("^/login/", req.path)
        end
      end
      assert.matches("conflicting cookie dependencies", table.concat(rest.plan(name)))
      for _ = 1, 2 do
        run(name, 0, "conflicting cookie dependencies")
        assert.same({}, prompts)
      end
      assert.equal(first_write and 3 or 2, #srv.requests)
    end)
  end

  it("blocks two indirect identities before writing and permits an explicit current login", function()
    local extra = table.concat({
      "### viewAsCustomer",
      "# @depends loginCustomer",
      "GET {{base}}/customer",
      "### mixed",
      "# @depends viewAsCustomer, createAsAdmin",
      "GET {{base}}/admin",
      "### explicitAdmin",
      "# @depends viewAsCustomer, loginAdmin, saveAdmin",
      "GET {{base}}/admin",
    }, "\n")
    load("POST", "token", extra)
    run("adminPage", 2)
    run("mixed", 1, "conflicting cookie dependencies")
    run("mixed", 0, "conflicting cookie dependencies")
    assert.same({}, prompts)
    run("explicitAdmin", 4)
    assert.equal("/save", srv.requests[#srv.requests - 1].path)
    assert.equal("/admin", srv.requests[#srv.requests].path)
  end)

  it("follows a linear chain of rolling cookies and refuses conflicting direct dependencies", function()
    local extra = table.concat({
      "### profile",
      "# @depends loginAdmin",
      "GET {{base}}/profile",
      "### dashboard",
      "# @depends profile",
      "GET {{base}}/dashboard",
      "### ambiguous",
      "# @depends loginAdmin, profile",
      "GET {{base}}/dashboard",
    }, "\n")
    load("POST", "sid", extra)
    run("dashboard", 3)
    assert.equal("sid=admin1", srv.requests[2].headers.cookie)
    assert.equal("sid=admin2", srv.requests[3].headers.cookie)
    run("ambiguous", 0, "conflicting cookie dependencies")
    approve = false
    run("dashboard", 0)
    assert.matches("POST loginAdmin", table.concat(prompts))
    approve = true
    run("dashboard", 3)
    assert.equal("sid=admin5", srv.requests[6].headers.cookie)
  end)

  it("does not accept an HTTP 200 without a replacement credential after logout", function()
    load("GET", "sid", "### logout\n# @depends loginAdmin\nGET {{base}}/logout")
    run("adminPage", 2)
    run("logout", 1)
    login_form = true
    for _ = 1, 2 do
      run("adminPage", 1, "did not restore")
      assert.matches("GET loginAdmin", table.concat(prompts))
      assert.equal("/login/admin", srv.requests[#srv.requests].path)
    end
    login_form = false
    run("adminPage", 2)
    assert.equal("/admin", srv.requests[#srv.requests].path)
  end)

  for _, method in ipairs({ "GET", "POST" }) do
    for _, action in ipairs({ "logout", "timeout" }) do
      it(method .. " login requires confirmation after " .. action .. " deletes a session with HTTP 200", function()
        load(method, "sid", "### logout\n# @depends loginAdmin\nGET {{base}}/logout")
        run("adminPage", 2)
        expired = action == "timeout"
        run(expired and "adminPage" or "logout", 1)
        expired = false
        assert.is_nil(api.response(api.find("loginAdmin")))
        assert.falsy(rest.plan("adminPage")[1]:find("cached", 1, true))
        approve = false
        run("adminPage", 0)
        assert.matches(method .. " loginAdmin", table.concat(prompts))
        approve = true
        run("adminPage", 2)
        assert.equal("/login/admin", srv.requests[4].path)
        run("adminPage", 1)
        assert.same({}, prompts)
      end)
    end

    it(method .. " customer login after admin creation does not renew the admin's cookie", function()
      local extra = table.concat({
        "### loginNew",
        "# @depends createAsAdmin",
        method .. " {{base}}/login/customer",
        "### newPage",
        "# @depends loginNew",
        "GET {{base}}/customer",
      }, "\n")
      load(method, ".AspNetCore.Cookies", extra)
      orders = 0
      run("newPage", 4)
      assert.equal(1, orders)
      assert.is_nil(api.response(api.find("loginAdmin")))
      approve = false
      run("adminPage", 0)
      assert.matches(method .. " loginAdmin", table.concat(prompts))
      approve = true
      run("adminPage", 2)
      assert.equal("/login/admin", srv.requests[5].path)
      assert.equal(1, orders)
    end)

    for _, key in ipairs({ "sid", "token", ".AspNetCore.Cookies", "custom_marker" }) do
      it(method .. " setters of " .. key .. " keep the correct identity on every run", function()
        orders = 0
        load(method, key)
        run("readAsCustomer", 4)
        assert.equal(1, orders)
        assert.falsy(rest.plan("adminPage")[1]:find("cached", 1, true))
        approve = false
        run("adminPage", 0)
        assert.matches(method .. " loginAdmin", table.concat(prompts))
        run("readAsCustomer", 0)
        assert.matches("POST createAsAdmin", table.concat(prompts))
        if method == "POST" then
          assert.matches("POST loginCustomer", table.concat(prompts))
        end
        approve = true
        run("readAsCustomer", 4)
        run("adminPage", 2)
        run("customerPage", 2)
        assert.matches(method .. " loginCustomer", table.concat(prompts))
        run("adminPage", 2)
        run("readAsCustomer", 4)
        run("customerPage", 1)
        run("readAsCustomer", 4)
        assert.truthy(#srv.requests <= 23)
      end)
    end

    it(method .. " cached cookie setter survives an unrelated GET", function()
      orders = 0
      load(method, "unfamiliar")
      run("saveAdmin", 2)
      run("check", 2)
      assert.equal("/health", srv.requests[3].path)
      assert.equal("/admin", srv.requests[4].path)
      assert.same({}, prompts)
    end)

    it(method .. " restores a previously cached customer login after a new admin branch", function()
      orders = 0
      load(method, ".AspNetCore.Cookies")
      run("customerPage", 2)
      run("readAsCustomer", 4)
      assert.equal(1, orders)
      assert.equal("/login/customer", srv.requests[5].path)
      assert.equal("/orders/7", srv.requests[6].path)
      if method == "POST" then
        assert.matches("POST loginCustomer", table.concat(prompts))
      end
    end)
  end
end)
