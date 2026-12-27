local h = require("helpers")
local http = require("services.ai.mock_server")
local mock = require("services.ai.acp.mock")
local api = vim.api

describe("shared AI settings", function()
  local slop, backend, root, srv
  local tasks = { "ask", "complete", "commit", "doc", "edit", "rest" }

  local function settings(name)
    return slop.config.get(name)
  end

  before_each(function()
    h.reset()
    vim.notify = function() end
    vim.cmd("silent! %bwipeout!")
    root = h.tmpdir("backend")
    vim.fn.mkdir(root .. "/.git", "p")
    vim.cmd.cd(root)
    slop = require("slop")
    backend = require("slop.services.ai.backend")
  end)

  after_each(function()
    vim.g.slop = nil
    slop.setup({ ai = false })
    if srv then
      srv.stop()
      srv = nil
    end
  end)

  it("replaces whole destinations across vim.g.slop and setup including registry entries", function()
    local old =
      { kind = "chat", model = "old", url = "http://127.0.0.1:9", api_key = "OLD_VAR", headers = { X = "old" } }
    local new = { kind = "chat", model = "new", url = "http://127.0.0.1:8" }
    local cmd = { cmd = { "new" } }
    vim.g.slop = {
      ai = {
        api = old,
        providers = { shared = old, other = old },
        agents = { work = { cmd = { "old" }, env = { X = "old" } } },
      },
      ask = { api = old },
      rest = { ai = { api = old } },
    }
    slop.setup({
      ai = { api = new, providers = { shared = new }, agents = { work = cmd } },
      ask = { api = new },
      rest = { ai = { api = new } },
    })
    for _, task in ipairs({ "ai", "ask", "rest" }) do
      assert.same(new, backend.snapshot(task, settings(task)).api)
    end
    assert.same(new, settings("ai").providers.shared)
    assert.same(old, settings("ai").providers.other)
    assert.same(cmd, settings("ai").agents.work)
  end)

  it("rejects nested typos, malformed switches and chat tasks using named FIM", function()
    local notes = {}
    vim.notify = function(msg)
      notes[#notes + 1] = msg
    end
    slop.setup({ ai = true })
    assert.matches("ai: expected", notes[#notes])
    slop.setup({ ai = { enabled = "yes" } })
    assert.matches("ai%.enabled", notes[#notes])
    slop.setup({
      ai = {
        api = { service = "openai", model = "m", apikey = "DO_NOT_ECHO" },
        acp = { cmd = { "unused-agent" }, initTimeout = 5 },
      },
    })
    local errors = table.concat(slop.config.errors("ai"))
    assert.matches("ai%.api%.apikey", errors)
    assert.matches("ai%.acp%.initTimeout", errors)
    assert.falsy(errors:find("DO_NOT_ECHO", 1, true))
    local opts =
      { ai = { providers = { code = { kind = "fim", model = "m", api_key = false, url = "http://127.0.0.1:9" } } } }
    for _, task in ipairs(tasks) do
      opts[task] = { provider = "code" }
    end
    slop.setup(opts)
    for _, task in ipairs(tasks) do
      assert.equal(task == "complete", #slop.config.errors(task) == 0, task)
    end
    opts.ai = false
    slop.setup(opts)
    for _, task in ipairs(tasks) do
      assert.same({}, slop.config.errors(task))
    end
  end)

  it("honours legacy REST backend selection even with a named chat alternative", function()
    local agent = mock.agent()
    slop.setup({
      ai = {
        agents = { work = agent },
        providers = { chat = { kind = "chat", model = "m", url = "http://127.0.0.1:9" } },
      },
      rest = { ai = { backend = "acp", agent = "work", provider = "chat" } },
    })
    assert.same({}, slop.config.errors("rest"))
    assert.same(agent, backend.snapshot("rest", settings("rest")).acp)
    assert.equal(60000, settings("rest").ai.timeout)
    assert.equal(4096, settings("rest").ai.max_tokens)
  end)

  it("cancels a request from its start event before handing it to the transport", function()
    slop.setup({ ask = h.mock_api() })
    local ai, events = require("slop.services.ai"), require("slop.core.events")
    local sent, finished, result, cancelled, repeated
    require("slop.core.http").request = function()
      sent = true
    end
    events.on("ai", "RequestStarted", function(data)
      cancelled, repeated = ai.cancel(data.id), ai.cancel(data.id)
    end)
    events.on("ai", "RequestFinished", function(data)
      finished = data
    end)
    backend.request("ask", settings("ask"), {
      messages = {},
      on_done = function(_, err)
        result = err
      end,
    })
    assert(mock.wait(function()
      return result
    end))
    assert.is_true(cancelled)
    assert.is_false(repeated)
    assert.falsy(sent)
    assert.equal("cancelled", finished.error)
    assert.equal("cancelled", result.kind)
  end)

  it("opens only the surviving queued ACP session and keeps partial completions on timeout", function()
    local agent, log = mock.agent({ default_turn = { { chunk = "a + b" }, { wait_cancel = true } } })
    slop.setup({ ai = { acp = agent } })
    local cancelled, partial, problem = 0, nil, nil
    for i = 1, 5 do
      local handle = backend.request("complete", settings("complete"), {
        cwd = root,
        prompt = "local answer = ",
        suffix = "",
        stream = true,
        timeout = 500,
        on_done = function(items, err)
          if err and err.kind == "cancelled" then
            cancelled = cancelled + 1
          else
            partial, problem = items, err
          end
        end,
      })
      if i < 5 then
        handle:cancel()
      end
    end
    assert(mock.wait(function()
      return problem and cancelled == 4
    end))
    assert.equal("timeout", problem.kind)
    assert.same({ "a + b" }, partial)
    assert.equal(1, #log.received("session/new"))
    assert.equal(1, #log.received("session/prompt"))
  end)

  it("keeps a shared ACP client alive across a stale completion and separates tool-delimited text", function()
    local first, old_log = mock.agent()
    slop.setup({ ai = { acp = first } })
    local cfg = settings("complete")
    local stale = backend.snapshot("complete", cfg)
    local next_agent, log = mock.agent({
      default_turn = {
        { chunk = "Looking" },
        { tool = { toolCallId = "1", kind = "search", title = "Search" } },
        { sleep = 200 },
        { chunk = "Found" },
      },
    })
    slop.setup({ ai = { acp = next_agent }, complete = { debounce = "invalid" } })
    local answer, problem
    backend.request("ask", settings("ask"), {
      messages = {},
      cwd = root,
      on_done = function(text)
        answer = text
      end,
    })
    assert(mock.wait(function()
      return #log.received("session/prompt") == 1
    end))
    backend.request("complete", cfg, {
      prompt = "local answer = ",
      suffix = "",
      cwd = root,
      on_done = function(_, err)
        problem = err
      end,
    }, stale)
    assert(mock.wait(function()
      return answer and problem
    end))
    assert.equal("config", problem.kind)
    assert.equal("Looking\n\nFound", answer)
    assert.same({}, old_log.entries())
  end)

  it("never chooses a provider or agent from an empty config, environment or named registry", function()
    local old = vim.env.MISTRAL_API_KEY
    vim.env.MISTRAL_API_KEY = "test-key"
    local named = {
      providers = {
        chat = { kind = "chat", model = "registered", url = "http://127.0.0.1:9", api_key = false },
        fim = { kind = "fim", model = "registered", url = "http://127.0.0.1:9", api_key = false },
      },
      agents = { vibe = { cmd = { "unused-test-agent" } } },
    }
    for _, opts in ipairs({ {}, { ai = named }, { ai = { provider = "api" } }, { ai = { provider = "acp" } } }) do
      slop.setup(opts)
      for _, name in ipairs(tasks) do
        local c = settings(name)
        assert.is_nil(c.provider)
        assert.is_nil(c.agent)
        assert.is_nil(c.api)
        assert.is_nil(c.acp)
        assert.same({ label = "undefined" }, backend.resolve(name, c), name)
        assert.same({ label = "undefined" }, backend.snapshot(name, c), name)
        assert.same({}, slop.config.errors(name))
      end
    end
    vim.env.MISTRAL_API_KEY = old
    slop.setup({ ai = named, ask = { provider = "chat" }, edit = { agent = "vibe" } })
    assert.equal("registered", backend.snapshot("ask", settings("ask")).api.model)
    assert.equal("unused-test-agent", backend.snapshot("edit", settings("edit")).acp.cmd[1])
    assert.is_nil(backend.resolve("complete", settings("complete")).provider)
  end)

  it("leaves the other modules idle when a single task is configured", function()
    for _, target in ipairs(tasks) do
      slop.setup({ [target] = h.mock_api() })
      assert.is_nil(settings("ai").provider)
      for _, name in ipairs(tasks) do
        local route = backend.resolve(name, settings(name))
        assert.equal(name == target and "api" or nil, route.provider, name)
        assert.same({}, slop.config.unknown(name))
      end
    end
  end)

  it("accepts a single inline block but never chooses between two unselected transports", function()
    local c = h.mock_api()
    c.provider = nil
    slop.setup({ ai = c })
    assert.equal("api", backend.resolve("ask", settings("ask")).provider)
    c.acp = { "unused-test-agent" }
    slop.setup({ ai = c })
    for _, name in ipairs(tasks) do
      assert.is_nil(backend.resolve(name, settings(name)).provider)
    end
    c.api = nil
    slop.setup({ ai = c })
    assert.equal("acp", backend.resolve("ask", settings("ask")).provider)
  end)

  it("uses the chosen API or ACP for every module, with no second provider to set up", function()
    for service, url in pairs({
      anthropic = "https://api.anthropic.com/v1/messages",
      openrouter = "https://openrouter.ai/api/v1/chat/completions",
    }) do
      slop.setup({ ai = { provider = "api", api = { service = service, model = "example" } } })
      assert.same({}, slop.config.errors("ai"))
      assert.same({}, slop.config.unknown("ai"))
      for _, name in ipairs(tasks) do
        local b = backend.resolve(name, settings(name))
        assert.equal("api", b.provider, name)
        assert.equal(url, b.api.url)
        assert.equal("chat", b.api.kind)
        assert.equal(service:upper() .. "_API_KEY", select(2, require("slop.services.ai").api_key_source(b.api)))
      end
    end
    slop.setup({ ai = { provider = "acp", acp = { "opencode2", "acp" } } })
    assert.same({}, slop.config.errors("ai"))
    for _, name in ipairs(tasks) do
      local b = backend.resolve(name, settings(name))
      assert.equal("acp", b.provider, name)
      assert.same({ "opencode2", "acp" }, b.acp.cmd)
    end
  end)

  it("allows each task to select its own command or API without inheriting keys from another endpoint", function()
    for _, name in ipairs(tasks) do
      local local_cfg = { provider = "acp", acp = { cmd = { "vibe-acp" }, env = { MODE = "safe" } } }
      local opts = {
        ai = { provider = "api", api = { service = "anthropic", model = "shared", api_key = "PRIVATE_KEY" } },
        [name] = local_cfg,
      }
      slop.setup(opts)
      assert.same({}, slop.config.errors(name))
      assert.same({}, slop.config.unknown(name))
      local b = backend.resolve(name, settings(name))
      assert.equal("acp", b.provider, name)
      assert.same(local_cfg.acp, b.acp)
      local_cfg.provider, local_cfg.api = "api", { service = "openrouter", model = "other" }
      slop.setup(opts)
      local p = backend.resolve(name, settings(name)).api
      assert.equal("other", p.model, name)
      assert.equal("https://openrouter.ai/api/v1/chat/completions", p.url)
      assert.is_nil(p.api_key)
    end
  end)

  it("reports invalid inline options by path without disclosing keys", function()
    local literal = "sk-NEVER-LOG-THIS"
    slop.setup({
      ai = { provider = "other", api = { service = "unknown", api_key = literal }, acp = { cmd = "bad" } },
      ask = { provider = "acp", acp = { cmd = {} } },
      doc = { provider = "api", api = { kind = "fim", model = "x", url = "u" } },
    })
    local errors = table.concat(slop.config.errors("ai"), "\n")
    for _, field in ipairs({ "ai.provider", "ai.api.model", "ai.api.url", "ai.api.api_key", "ai.acp.cmd" }) do
      assert.truthy(errors:find(field, 1, true), errors)
    end
    assert.falsy(errors:find(literal, 1, true))
    assert.matches("ask%.acp%.cmd", table.concat(slop.config.errors("ask")))
    assert.matches("doc%.api%.kind", table.concat(slop.config.errors("doc")))
  end)

  it("runs edit over HTTP, including a follow-up on the original region and rejecting the diff", function()
    srv = http.start(function(req, res)
      local body = vim.json.decode(req.body)
      local answer = #body.messages == 1 and "I increased it.\n\n<slop:replacement>\nreturn 2\n</replacement>"
        or "<slop:replacement>\nreturn 3\n</slop:replacement>"
      res.json(200, { content = { { type = "text", text = answer } } })
    end)
    local keys = 0
    slop.setup({
      ai = {
        provider = "api",
        api = {
          service = "anthropic",
          model = "test",
          url = srv.url,
          api_key = function()
            keys = keys + 1
            return "mock-key"
          end,
        },
      },
    })
    h.write(root .. "/code.lua", "return 1\n")
    vim.cmd.edit(root .. "/code.lua")
    local id = slop.edit.start({ lines = { 0, 0 }, instruction = "increase" })
    local request = require("slop.modules.edit.request").active[id]
    assert(http.wait(function()
      return request.state == "review"
    end))
    assert.equal("return 2", api.nvim_get_current_line())
    assert.equal("mock-key", srv.requests[1].headers["x-api-key"])
    assert.is_true(request:refine("one more"))
    assert(http.wait(function()
      return request.state == "review"
    end))
    assert.equal(1, keys)
    local body = vim.json.decode(srv.requests[2].body)
    assert.matches("<region>\nreturn 1\n</region>", body.messages[1].content)
    assert.equal("assistant", body.messages[2].role)
    assert.matches("return 2", body.messages[2].content)
    assert.matches("one more", body.messages[3].content)
    assert.equal("return 3", api.nvim_get_current_line())
    request.diff:reject_all()
    assert.equal("return 1", api.nvim_get_current_line())
    assert.is_nil(package.loaded["slop.services.ai.acp.client"])
  end)

  it("streams ACP completions as chat-FIM and uses separate sessions on the same agent for chat tasks", function()
    local agent, log = mock.agent({
      turns = { { { chunk = "now()" }, { chunk = "\n<END>\nlater()" } } },
      default_turn = { { thought = "hidden" }, { chunk = "only " }, { chunk = "the answer" } },
    })
    slop.setup({ ai = { provider = "acp", acp = agent } })
    local items, preview
    backend.request("complete", settings("complete"), {
      prompt = "local t = ",
      suffix = "\nreturn t",
      on_chunk = function(_, s)
        preview = s
      end,
      on_done = function(result)
        items = result
      end,
    })
    assert(mock.wait(function()
      return items
    end))
    assert.same({ "now()", "later()" }, items)
    assert.equal("now()", preview)
    local prompt = log.received("session/prompt")[1].params.prompt[1].text
    assert.matches("local t = </before_cursor>", prompt)
    assert.matches("<after_cursor>\nreturn t", prompt)
    for _, name in ipairs({ "commit", "doc", "rest" }) do
      local result
      backend.request(name, settings(name), {
        cwd = root,
        system = "system",
        messages = { { role = "user", content = "test " .. name } },
        on_done = function(text)
          result = text
        end,
      })
      assert(mock.wait(function()
        return result
      end))
      assert.equal("only the answer", result)
    end
    assert.equal(1, #log.received("initialize"))
    assert.equal(4, #log.received("session/new"))
    assert(mock.wait(function()
      return #log.received("session/close") == 4
    end))
  end)

  it("cancels a slow ACP prompt with exactly one on_done", function()
    local agent, log = mock.agent({ default_turn = { { wait_cancel = true } } })
    slop.setup({ ai = { provider = "acp", acp = agent } })
    local errors = {}
    local handle = backend.request("doc", settings("doc"), {
      messages = { { role = "user", content = "hello" } },
      on_done = function(_, err)
        errors[#errors + 1] = err.kind
      end,
    })
    assert(mock.wait(function()
      return #log.received("session/prompt") == 1
    end))
    handle:cancel()
    handle:cancel()
    assert(mock.wait(function()
      return #log.received("session/cancel") == 1
    end))
    assert.same({ "cancelled" }, errors)
  end)

  it("uses the chosen ACP command for real completion, doc and REST module actions", function()
    local agent, log = mock.agent({
      turns = {
        { { chunk = "now()" } },
        { { chunk = "```lua\n---Reads the time.\n```" } },
        { { chunk = "```http\nGET /clock\n```" } },
      },
    })
    slop.setup({ ai = { provider = "acp", acp = agent } })
    h.write(root .. "/clock.lua", "local function clock()\n  return 42\nend\nlocal t = \n")
    vim.cmd.edit(root .. "/clock.lua")
    vim.bo.filetype = "lua"
    local complete = slop.complete
    local suggestion
    vim.keymap.set("i", "<F12>", function()
      complete.trigger()
      mock.wait(function()
        return complete.is_visible()
      end)
      suggestion = complete.items()[1]
    end, { buffer = true })
    h.feed("GA<F12><Esc>")
    assert.equal("now()", suggestion)
    local diff = require("slop.core.ui.diff")
    api.nvim_win_set_cursor(0, { 1, 0 })
    assert.is_true(slop.doc.generate())
    assert(mock.wait(function()
      return #diff.list(0) == 1
    end))
    assert.equal("---Reads the time.", api.nvim_get_current_line())
    diff.list(0)[1]:reject_all()
    slop.rest.gen({ mode = "desc", text = "read the clock" })
    assert(mock.wait(function()
      return #diff.list(0) == 1
    end))
    assert.equal("GET /clock", api.nvim_get_current_line())
    assert.equal(3, #log.received("session/prompt"))
    diff.list(0)[1]:reject_all()
  end)
end)
