local h = require("helpers")
local mock = require("services.ai.acp.mock")
local http = require("services.ai.mock_server")

describe("the global AI switch", function()
  local slop, reg, notes
  before_each(function()
    h.reset()
    vim.cmd("silent! %bwipeout!")
    vim.g.mapleader = " "
    notes = {}
    vim.notify = function(msg)
      notes[#notes + 1] = msg
    end
    slop = require("slop")
    reg = require("slop.core.registry")
  end)

  it("stays quiet on insert and commit, gives setup guidance on demand and leaves drafts untouched", function()
    local root = h.tmpdir("unconfigured")
    h.write(root .. "/.git/COMMIT_EDITMSG", "\n# empty commit\n")
    h.write(root .. "/sample.lua", "return 1\n")
    vim.cmd.cd(root)
    h.source_plugin()
    local ai, sent = require("slop.services.ai"), 0
    ai.chat = function()
      sent = sent + 1
    end
    ai.complete_fim = ai.chat
    vim.cmd.edit(root .. "/sample.lua")
    vim.cmd("doautocmd InsertEnter")
    local complete = slop.complete
    local edits = require("slop.services.ai.context.edits")
    assert.is_false(complete.is_enabled())
    assert.equal("undefined", complete.status().provider)
    assert.is_false(edits.is_attached())
    vim.cmd.edit(root .. "/.git/COMMIT_EDITMSG")
    vim.bo.filetype = "gitcommit"
    local flushed = false
    vim.schedule(function()
      flushed = true
    end)
    assert.truthy(vim.wait(1000, function()
      return flushed
    end))
    assert.is_nil(slop.commit.state())
    assert.same({}, notes)
    vim.api.nvim_set_current_line("my unsaved draft")
    local buf = vim.api.nvim_get_current_buf()
    for _, command in ipairs({
      "Slop commit!",
      "SlopAsk why?",
      "Slop edit",
      "Slop doc",
      "Slop rest gen",
      "Slop rest fix",
    }) do
      local count = #notes
      vim.cmd(command)
      assert.truthy(#notes > count, command)
      assert.matches(":Slop health", notes[#notes], command)
      assert.equal(buf, vim.api.nvim_get_current_buf())
      assert.equal("my unsaved draft", vim.api.nvim_get_current_line())
    end
    assert.is_false(complete.trigger())
    assert.matches(":Slop health", notes[#notes])
    assert.equal(0, sent)
    assert.is_nil(package.loaded["slop.services.ai.acp.client"])
    assert.equal("GET", slop.rest.parse({ "GET /status" }).requests[1].method)
    slop.setup({ complete = h.mock_api() })
    assert.is_true(edits.is_attached())
    assert.is_true(complete.is_enabled())
    slop.setup({})
    assert.is_false(edits.is_attached())
    assert.is_false(complete.is_enabled())
    assert.equal("undefined", complete.status().provider)
    assert.equal(0, sent)
    vim.cmd("enew!")
  end)

  it("works before startup, wins over runtime overrides and leaves ordinary REST and LSP features enabled", function()
    vim.g.slop = { ai = false, ask = { enabled = true }, doc = { enabled = true } }
    h.source_plugin()
    vim.bo.filetype = "gitcommit"
    vim.cmd("doautocmd InsertEnter")
    local names = vim.fn.getcompletion("Slop ", "cmdline")
    for _, name in ipairs({ "complete", "commit", "edit", "ask", "doc" }) do
      assert.is_false(reg.is_enabled(name))
      assert.is_false(reg.is_loaded(name))
      assert.falsy(vim.tbl_contains(names, name))
      assert.is_nil((reg.enable(name)))
      assert.is_nil((reg.load(name)))
    end
    assert.equal(0, vim.fn.exists(":SlopAsk"))
    for _, key in ipairs({ " aq", " aa", " at", " ra", " rx", " nd" }) do
      assert.equal("", vim.fn.maparg(key, "n"), key)
    end
    for _, name in ipairs({ "rest", "cloak", "term", "progress", "context", "marks", "todo" }) do
      assert.is_true(reg.is_enabled(name))
      assert.truthy(vim.tbl_contains(names, name))
    end
    assert.equal("<Plug>(slop-rest-run)", vim.fn.maparg(" rr", "n"))
    local rest = vim.fn.getcompletion("Slop rest ", "cmdline")
    assert.truthy(vim.tbl_contains(rest, "run"))
    assert.falsy(vim.tbl_contains(rest, "fix"))
    assert.falsy(vim.tbl_contains(rest, "gen"))
    vim.cmd("Slop rest gen desc test")
    assert.matches("AI is disabled", notes[#notes])
    assert.equal("GET", slop.rest.parse({ "GET /abc" }).requests[1].method)
    slop.rest.gen({ mode = "desc" })
    slop.rest.fix()
    assert.matches("AI is disabled", notes[#notes])
    assert.is_nil(package.loaded["slop.services.ai"])
    assert.is_nil(package.loaded["slop.services.ai.acp"])
  end)

  it("reconfigures loaded modules, cancels requests and stops agents without a restart", function()
    h.source_plugin()
    local dir = h.tmpdir("switch")
    h.write(dir .. "/x.lua", "return 1\n")
    vim.cmd.edit(dir .. "/x.lua")
    local agent, log = mock.agent({ turns = { { { wait_cancel = true } } } })
    slop.setup({ ai = { provider = "acp", acp = agent } })
    local srv = http.start(function(_, res)
      res.hang()
    end)
    local err
    local ai = reg.service("ai")
    ai.chat({
      provider = { kind = "chat", url = srv.url, model = "test", api_key = false },
      messages = { { role = "user", content = "test" } },
      on_done = function(_, e)
        err = e
      end,
    })
    reg.enable("complete")
    local edit = slop.edit
    assert.truthy(edit.start({ lines = { 0, 0 }, instruction = "update" }))
    assert(mock.wait(function()
      return #log.received("session/prompt") == 1 and #srv.requests == 1
    end))
    local acp = require("slop.services.ai.acp")
    local client = acp.clients()[1]
    slop.setup({ ai = { enabled = false }, complete = { enabled = true } })
    assert(mock.wait(function()
      return err and not client:is_running()
    end))
    srv.stop()
    assert.equal("cancelled", err.kind)
    assert.same({}, acp.clients())
    assert.same({}, edit.requests())
    assert.is_nil(edit.start({ instruction = "again" }))
    assert.is_false(reg.is_loaded("edit"))
    assert.is_false(reg.is_loaded("complete"))
    assert.is_false(slop.config.get("complete").enabled)
    assert.equal("", vim.fn.maparg(" ra", "n"))
    assert.equal(0, vim.fn.exists(":SlopAsk"))
    slop.setup({ ai = { enabled = true } })
    assert.equal(2, vim.fn.exists(":SlopAsk"))
    assert.equal("<Plug>(slop-rest-gen)", vim.fn.maparg(" ra", "n"))
    assert.truthy(reg.load("complete"))
    reg.disable("complete")
  end)

  it("refuses direct service calls before resolving a key, starting a process or sending data", function()
    local key_calls, errors = 0, {}
    local agent, log = mock.agent()
    slop.setup({ ai = { enabled = false, agents = { mock = agent } } })
    local p = {
      kind = "chat",
      model = "test",
      url = "unused",
      api_key = function()
        key_calls = key_calls + 1
        return "key"
      end,
    }
    local function done(_, e)
      errors[#errors + 1] = e.message or e
    end
    local ai = reg.service("ai")
    ai.chat({ provider = p, messages = {}, on_done = done })
    ai.complete_fim({ provider = p, prompt = "a", suffix = "", on_done = done })
    require("slop.services.ai.acp").client("mock"):new_session({}, done)
    assert(mock.wait(function()
      return #errors == 3
    end))
    for _, e in ipairs(errors) do
      assert.matches("disabled", e)
    end
    assert.equal(0, key_calls)
    assert.same({}, log.entries())
  end)

  it("skips provider checks while disabled", function()
    local report = h.checkhealth('require("slop").setup({ ai = false })')
    assert.matches("AI is disabled", report)
    assert.falsy(report:find("MISTRAL_API_KEY", 1, true))
    assert.falsy(report:find("vibe-acp", 1, true))
  end)
end)
