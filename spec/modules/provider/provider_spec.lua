local h = require("helpers")
local agents = require("services.ai.acp.mock")
local http = require("services.ai.mock_server")

require("module_contract")("provider", {
  keymap = "pick",
  exercise = function(api)
    assert.equal("default", api.current())
    assert.same({ "default" }, api.list())
  end,
})

describe("provider module", function()
  local slop, backend, reg, notes, srv
  local TASKS = { "ask", "commit", "complete", "doc", "edit", "rest", "review" }

  before_each(function()
    h.reset()
    vim.cmd("silent! %bwipeout!")
    notes = {}
    vim.notify = function(msg, level)
      notes[#notes + 1] = { msg, level }
    end
    slop = require("slop")
    backend = require("slop.services.ai.backend")
    reg = require("slop.core.registry")
  end)
  after_each(function()
    vim.g.slop = nil
    if package.loaded["slop.services.ai.acp"] then
      require("slop.services.ai.acp").stop_all()
    end
    slop.setup({ ai = false })
    if srv then
      srv.stop()
      srv = nil
    end
  end)

  local function api(model, extra)
    return vim.tbl_extend(
      "force",
      { url = "http://127.0.0.1:9/" .. model, model = model, api_key = false },
      extra or {}
    )
  end
  local function route(task)
    return backend.resolve(task, slop.config.get(task))
  end
  --- What each module would use: a model name, an agent, "off" or "undefined".
  local function routes()
    local out = {}
    for _, task in ipairs(TASKS) do
      local r = route(task)
      if not reg.is_enabled(task) then
        out[task] = "off"
      elseif type(r.api) == "table" then
        out[task] = r.api.model
      else
        out[task] = r.api or r.agent or "undefined"
      end
    end
    return out
  end
  --- A setup in which every module has a route of its own, in all the ways there are.
  local function everything(profiles)
    return {
      ai = {
        api = api("shared"),
        providers = { named = api("named", { kind = "chat" }) },
        agents = { robot = { cmd = { "robot" } }, other = { cmd = { "other" } } },
        profiles = profiles,
      },
      ask = { provider = "acp", acp = { cmd = { "asker" } } },
      commit = { provider = "named" },
      complete = { api = api("fim", { kind = "fim" }) },
      doc = { api = api("doc") },
      edit = { agent = "robot" },
      rest = { ai = { backend = "acp", agent = "other", target = "t.http" } },
      review = { api = api("strict") },
    }
  end
  local written = {
    ask = "ask.acp",
    commit = "named",
    complete = "fim",
    doc = "doc",
    edit = "robot",
    rest = "other",
    review = "strict",
  }

  it("moves every module and leaves none on its old route; back again restores them", function()
    slop.setup(everything({
      ["local"] = { api = api("small") },
      agent = { acp = { cmd = { "worker" } } },
      mixed = {
        provider = "api",
        api = api("small"),
        acp = { cmd = { "worker" } },
        ask = { provider = "acp" },
        complete = false,
        doc = { provider = "named" },
        edit = { agent = "other" },
        rest = { api = api("web") },
      },
    }))
    assert.same(written, routes())
    assert.is_true(slop.provider.switch("local"))
    assert.equal("local", slop.provider.current())
    for task, to in pairs(routes()) do
      assert.equal("small", to, task)
    end
    assert.equal("ai.profiles.local.api", route("doc").path)
    assert.equal("t.http", slop.config.get("rest").ai.target) -- what is no route stays

    assert.is_true(slop.provider.switch("agent"))
    for task, to in pairs(routes()) do
      assert.equal("ai.profiles.agent.acp", to, task)
    end

    assert.is_true(slop.provider.switch("mixed"))
    assert.same({
      ask = "ai.profiles.mixed.acp",
      commit = "small",
      complete = "off",
      doc = "named",
      edit = "other",
      rest = "web",
      review = "small",
    }, routes())
    assert.equal("ai.profiles.mixed.rest.api", route("rest").path)

    assert.is_true(slop.provider.switch("default"))
    assert.equal("default", slop.provider.current())
    assert.same(written, routes())
    for _, task in ipairs(vim.list_extend({ "ai", "provider" }, TASKS)) do
      assert.same({}, slop.config.errors(task), task)
      assert.same({}, slop.config.unknown(task), task)
    end
  end)

  it("turns modules on and off with the profile, but not against :Slop modules or rest's own switch", function()
    slop.setup({
      ai = {
        api = api("shared"),
        profiles = {
          with = { api = api("p"), complete = { api = api("fim", { kind = "fim" }) }, rest = { api = api("web") } },
          without = { api = api("p"), complete = false, edit = false },
        },
      },
      complete = false,
      rest = false,
    })
    h.source_plugin()
    assert.is_false(reg.is_enabled("complete"))
    slop.provider.switch("with")
    assert.is_true(reg.is_enabled("complete"))
    assert.is_false(reg.is_enabled("rest"))
    assert.truthy(reg.load("complete"))
    assert.truthy(reg.load("edit"))
    slop.provider.switch("without")
    assert.is_false(reg.is_loaded("complete"))
    assert.is_false(reg.is_loaded("edit"))
    assert.equal("", vim.fn.maparg("<leader>aa", "n"))
    slop.provider.switch("default")
    assert.is_false(reg.is_enabled("complete"))
    assert.is_true(reg.is_enabled("edit"))
    assert.truthy(slop.edit)
    reg.disable("complete")
    slop.provider.switch("with")
    assert.is_false(reg.is_enabled("complete"))
    slop.config.set_enabled("complete", nil)
    assert.is_true(reg.is_enabled("complete"))
  end)

  it("starts with ai.profile, keeps a choice over a new setup() and falls back when it is gone", function()
    local profiles = { a = { api = api("a") }, b = { api = api("b") } }
    slop.setup({ ai = { api = api("shared"), profile = "a", profiles = profiles } })
    assert.equal("a", slop.provider.current())
    assert.equal("a", route("ask").api.model)
    slop.provider.switch("default")
    assert.equal("shared", route("ask").api.model)
    slop.provider.switch("b")
    slop.setup({ ai = { api = api("shared"), profile = "a", profiles = profiles } })
    assert.equal("b", slop.provider.current())
    slop.setup({ ai = { api = api("shared"), profile = "a", profiles = { a = profiles.a } } })
    assert.equal("a", slop.provider.current())
    slop.setup({ ai = { api = api("shared") } })
    assert.equal("default", slop.provider.current())
    assert.equal("shared", route("ask").api.model)
  end)

  it("applies a profile of vim.g.slop before setup() runs", function()
    local out = h.nvim(
      [[
      io.stdout:write(vim.fn.maparg("<leader>aa", "n") .. "|" .. vim.fn.maparg("<leader>aq", "n"))
    ]],
      {
        init = [[
        vim.g.slop = {
          ai = { profile = "p", profiles = { p = { api = { url = "http://x", model = "m" }, edit = false } } },
        }
      ]],
      }
    )
    assert.equal("|<Plug>(slop-ask-ask)", out)
  end)

  it("replaces a profile of vim.g.slop as a unit", function()
    vim.g.slop =
      { ai = { profiles = { p = { api = api("old", { headers = { X = "old" } }) }, q = { api = api("q") } } } }
    slop.setup({ ai = { profiles = { p = { acp = { cmd = { "new" } } } } } })
    local profiles = slop.config.get("ai").profiles
    assert.same({ acp = { cmd = { "new" } } }, profiles.p)
    assert.equal("q", profiles.q.api.model)
  end)

  it("reports mistakes in any profile and then sends nothing", function()
    local cases = {
      { { x = { api = { model = "m" } } }, "ai.profiles.x.api.url" },
      { { x = {} }, "ai.profiles.x: expected `api` or `acp`" },
      { { x = "local" }, "ai.profiles.x: expected table" },
      { { x = { api = api("m"), acp = { cmd = { "a" } } } }, "ai.profiles.x: expected a `provider`" },
      { { x = { provider = "acp", api = api("m") } }, "ai.profiles.x.acp: expected the settings" },
      { { x = { api = api("m"), modle = 1 } }, "ai.profiles.x.modle: expected provider, api, acp or an AI module" },
      { { x = { api = api("m"), ask = { timeout = 5 } } }, "ai.profiles.x.ask.timeout: expected provider, api or acp" },
      { { x = { api = api("m"), ask = { api = api("f", { kind = "fim" }) } } }, "ai.profiles.x.ask.api.kind" },
      { { x = { api = api("m"), ask = true } }, "ai.profiles.x.ask: expected table|false" },
      { { x = { api = api("m"), rest = false } }, "ai.profiles.x.rest: expected table" },
      {
        { x = { api = api("m"), edit = { agent = "nobody" } } },
        "ai.profiles.x.edit.agent: expected a name in ai.agents",
      },
      { { x = { api = api("m"), doc = { provider = "nobody" } } }, "ai.profiles.x.doc.provider" },
      { { default = { api = api("m") } }, "ai.profiles.default: expected a name" },
      { { usage = { api = api("m") } }, "ai.profiles.usage: expected a name" },
      { { ["a b"] = { api = api("m") } }, "ai.profiles.a b: expected a name" },
    }
    for _, case in ipairs(cases) do
      slop.setup({ ai = { api = api("shared"), profiles = case[1] } })
      local errors = table.concat(slop.config.errors("ai"), "\n")
      assert.truthy(errors:find(case[2], 1, true), case[2] .. "\n" .. errors)
      assert.is_false(slop.provider.switch("x"))
      assert.equal("default", slop.provider.current())
    end
    slop.setup({ ai = { api = api("shared"), profile = "nope", profiles = { x = { api = api("m") } } } })
    assert.matches(
      "ai.profile: expected 'default' or a name in ai.profiles",
      table.concat(slop.config.errors("ai"), "\n")
    )
    assert.equal("default", slop.provider.current())
    slop.setup({ ai = { api = api("shared"), profiles = { x = { api = api("m") } } } })
    assert.same({}, slop.config.errors("ai"))
    assert.is_false(slop.provider.switch("y"))
    assert.matches("no profile 'y' in ai.profiles %(have: default, x%)", notes[#notes][1])
  end)

  it("keeps completion usable and refuses to pick from invalid profiles", function()
    local profile = { api = api("small") }
    slop.setup({ ai = { profiles = { profile, work = profile, default = profile } } })
    assert.same({ "default", "work" }, slop.provider.list())
    assert.is_nil(slop.provider.pick())
    assert.matches("invalid AI configuration", notes[#notes][1])
  end)

  it("sends the next request to the new provider while a running answer goes on", function()
    local hold
    srv = http.start(function(req, res)
      local function answer()
        res.json(200, { choices = { { message = { content = req.path }, finish_reason = "stop" } } })
      end
      if req.path == "/old" then
        hold = answer
      else
        answer()
      end
    end)
    local function at(path)
      return { url = srv.url .. path, model = "m", api_key = false }
    end
    slop.setup({ ai = { api = at("/shared"), profiles = { new = { api = at("/new") } } }, doc = { api = at("/old") } })
    local got = {}
    local function send(name)
      backend.request("doc", slop.config.get("doc"), {
        messages = { { role = "user", content = "q" } },
        on_done = function(text, err)
          got[name] = text or err
        end,
      })
    end
    send("first")
    assert(http.wait(function()
      return hold ~= nil
    end))
    slop.provider.switch("new")
    send("second")
    assert(http.wait(function()
      return got.second ~= nil
    end))
    hold()
    assert(http.wait(function()
      return got.first ~= nil
    end))
    assert.same({ first = "/old", second = "/new" }, got)
  end)

  it("lets an agent finish its turn after the switch to another one", function()
    local one = agents.agent({ turns = { { { sleep = 300 }, { chunk = "from one" } } } })
    local two = agents.agent({ turns = { { { chunk = "from two" } } } })
    slop.setup({ ai = { acp = one, profiles = { two = { acp = two } } } })
    local got = {}
    local function send(name)
      backend.request("ask", slop.config.get("ask"), {
        messages = { { role = "user", content = "q" } },
        on_done = function(text, err)
          got[name] = text or err
        end,
      })
    end
    send("one")
    local acp = require("slop.services.ai.acp")
    assert(agents.wait(function()
      local c = acp.get("ai.acp")
      return c and next(c.sessions) ~= nil
    end))
    slop.provider.switch("two")
    send("two")
    assert(agents.wait(function()
      return got.one and got.two
    end))
    assert.same({ one = "from one", two = "from two" }, got)
  end)

  it("lets a running edit finish after the switch, over HTTP and with an agent", function()
    local dir = h.tmpdir("switch")
    vim.fn.mkdir(dir .. "/.git", "p")
    vim.cmd.cd(dir)
    h.write(dir .. "/a.lua", "local a = 1\nlocal b = 2\n")
    vim.cmd.edit(dir .. "/a.lua")
    local buf = vim.api.nvim_get_current_buf()
    local diff = require("slop.core.ui.diff")
    local held
    srv = http.start(function(_, res)
      held = res
    end)
    local agent, log = agents.agent({ turns = { { { sleep = 300 }, { replace_region = "upper" } } } })
    slop.setup({
      ai = {
        api = { url = srv.url, model = "m", api_key = false, stream = false },
        profiles = { robot = { acp = agent } },
      },
    })
    local function finish(line, expected)
      assert(agents.wait(function()
        return #diff.list(buf) > 0
      end))
      diff.list(buf)[1]:accept_all()
      assert.equal(expected, vim.api.nvim_buf_get_lines(buf, line, line + 1, false)[1])
    end
    slop.edit.start({ lines = { 0, 0 }, instruction = "x" })
    assert(agents.wait(function()
      return held
    end))
    slop.provider.switch("robot")
    local answer = "<slop:replacement>\nlocal a = 2\n</slop:replacement>"
    held.json(200, { choices = { { message = { content = answer }, finish_reason = "stop" } } })
    finish(0, "local a = 2")

    slop.edit.start({ lines = { 1, 1 }, instruction = "x" })
    assert(agents.wait(function()
      return #log.received("session/prompt") == 1
    end))
    slop.provider.switch("default")
    finish(1, "LOCAL B = 2")
  end)

  it("drops the agent chosen for Edit with a switch, and a preset's agent while a profile is in use", function()
    local seen
    slop.setup({
      ai = {
        api = api("shared"),
        agents = { robot = { cmd = { "robot" } }, other = { cmd = { "other" } } },
        profiles = { p = { api = api("p") }, q = { api = api("q") } },
      },
      edit = { presets = { polish = { prompt = "polish", agent = "robot" } } },
    })
    package.loaded["slop.modules.edit.request"] = {
      reset = function() end,
      new = function(o)
        seen = o.agent
        return {
          start = function()
            return true
          end,
        }
      end,
    }
    vim.api.nvim_buf_set_lines(0, 0, -1, false, { "a" })
    local function used(opts)
      seen = nil
      slop.edit.start(vim.tbl_extend("force", { lines = { 0, 0 } }, opts))
      return seen
    end
    assert.equal("shared", used({ instruction = "x" }))
    assert.equal("robot", used({ preset = "polish" }))
    slop.edit.agent("other")
    assert.equal("other", used({ instruction = "x" }))
    slop.provider.switch("p")
    assert.equal("p", used({ instruction = "x" }))
    assert.equal("p", used({ preset = "polish" }))
    assert.equal("robot", used({ preset = "polish", agent = "robot" }))
    slop.edit.agent("other") -- for as long as this profile is in use
    assert.equal("other", used({ instruction = "x" }))
    slop.provider.switch("q")
    assert.equal("q", used({ instruction = "x" }))
    slop.provider.switch("default")
    assert.equal("shared", used({ instruction = "x" }))
    assert.equal("robot", used({ preset = "polish" }))
  end)

  it("switches from the command line and the picker, and tells who listens", function()
    slop.setup({
      ui = { picker = "select" },
      ai = {
        api = api("shared", { service = "router" }),
        profiles = { ["local"] = { api = api("small"), complete = false }, robot = { acp = { cmd = { "robot" } } } },
      },
    })
    h.source_plugin()
    local changes = {}
    require("slop.core.events").on("provider", "Changed", function(data)
      changes[#changes + 1] = data.name
    end)
    assert.same({ "local" }, vim.fn.getcompletion("Slop provider lo", "cmdline"))
    assert.same({ "default", "local", "robot", "switch", "usage" }, vim.fn.getcompletion("Slop provider ", "cmdline"))
    assert.same({ "robot" }, vim.fn.getcompletion("Slop provider switch r", "cmdline"))
    assert.same({ "today" }, vim.fn.getcompletion("Slop provider usage t", "cmdline"))
    vim.cmd("Slop provider local")
    assert.equal("slop: provider: local · small", notes[#notes][1])

    local select, shown = vim.ui.select, nil
    vim.ui.select = function(items, opts, choose)
      shown = vim.tbl_map(opts.format_item, items)
      choose(items[3])
    end
    vim.cmd("Slop provider")
    vim.ui.select = select
    assert.same({ "  default  router · shared", "● local    small", "  robot    robot (agent)" }, shown)
    assert(vim.wait(1000, function()
      return #changes == 2
    end))
    assert.equal("robot", slop.provider.current())
    assert.same({ "local", "robot" }, changes)
  end)

  it("shows in the picker's preview where each module goes", function()
    local setup = everything({ mixed = { api = api("small"), complete = false, edit = { agent = "other" } } })
    setup.doc = { acp = { cmd = { "robot" } } } -- the settings of a named agent
    slop.setup(setup)
    local picker = require("slop.core.ui.picker")
    local pick, opts = picker.pick, nil
    picker.pick = function(_, o)
      opts = o
    end
    slop.provider.pick()
    picker.pick = pick
    assert.same({
      "ask        asker (agent)",
      "commit     named",
      "complete   fim",
      "doc        robot (agent)",
      "edit       robot (agent)",
      "rest       other (agent)",
      "review     strict",
    }, opts.preview("default").lines)
    assert.same({
      "ask        small",
      "commit     small",
      "complete   off",
      "doc        small",
      "edit       other (agent)",
      "rest       small",
      "review     small",
    }, opts.preview("mixed").lines)
    -- :Slop modules switches take precedence over a profile, including when previewing another one.
    slop.config.set_enabled("edit", false)
    slop.config.set_enabled("complete", true)
    assert.equal("edit       off", opts.preview("default").lines[5])
    assert.equal("edit       off", opts.preview("mixed").lines[5])
    assert.equal("complete   small", opts.preview("mixed").lines[3])
    slop.config.set_enabled("complete", nil)
    assert.equal("complete   off", opts.preview("mixed").lines[3])
  end)

  it("checks the profiles that are not in use in :checkhealth", function()
    local report = h.checkhealth([[
      require("slop").setup({
        ai = {
          api = { url = "http://x", model = "m", api_key = false },
          profile = "used",
          profiles = {
            used = { api = { url = "http://x", model = "u", api_key = false } },
            cloud = {
              api = { url = "http://x", model = "c", service = "mistral", api_key = "SLOP_NO_SUCH_KEY" },
              edit = { acp = { cmd = { "slop-no-such-program" } } },
            },
          },
        },
      })
    ]])
    assert.matches("Profile `used` %(in use%)", report)
    assert.matches("ai%.profiles%.cloud%.api`: %$SLOP_NO_SUCH_KEY is NOT set", report)
    assert.matches("`slop%-no%-such%-program` not found", report)
    assert.matches("Profile: used %(default, cloud, used%)", report)
  end)
end)
