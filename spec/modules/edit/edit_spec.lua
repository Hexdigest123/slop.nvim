local h = require("helpers")
local mock = require("services.ai.acp.mock")

local api = vim.api

local function lines(buf)
  return api.nvim_buf_get_lines(buf or 0, 0, -1, false)
end

describe("edit module (mock ACP agent)", function()
  local edit, diff, reqmod, dir, log, done
  local function setup(plan, opts)
    log = mock.setup(plan, vim.tbl_deep_extend("force", { edit = { agent = "mock" } }, opts or {}))
    edit = require("slop").edit
    diff = require("slop.core.ui.diff")
    reqmod = require("slop.modules.edit.request")
    done = {}
    require("slop.core.events").on("edit", "Done", function(d)
      done[#done + 1] = d
    end)
  end
  local function open(name, content)
    local path = dir .. "/" .. name
    h.write(path, content)
    vim.cmd.edit(path)
    return api.nvim_get_current_buf(), path
  end
  local function wait_review(buf)
    return mock.wait(function()
      return #diff.list(buf) > 0 or #done > 0
    end)
  end
  local function prompts()
    return log.received("session/prompt")
  end
  local function prompt_text(i)
    local p = prompts()[i or 1]
    return p and p.params.prompt[1].text or ""
  end
  --- Was the user told something with `text` in it?
  local function told(text)
    for _, e in ipairs(require("slop.core.log").entries()) do
      if e.msg:find(text, 1, true) then
        return true
      end
    end
    return false
  end

  before_each(function()
    h.reset()
    vim.cmd("silent! %bwipeout!")
    vim.notify = function() end
    dir = h.tmpdir("edit")
    vim.fn.mkdir(dir .. "/.git", "p")
    vim.cmd.cd(dir)
  end)
  after_each(function()
    pcall(function()
      require("slop").edit.cancel("all")
      require("slop.core.ui.diff").close_all()
      require("slop.services.ai.acp").stop_all()
    end)
  end)

  it("round-trips a linewise region: progress, replacement, inline diff, accept = one undo", function()
    setup({ turns = { { { thought = "hmm" }, { sleep = 150 }, { replace_region = "upper" } } } })
    local events, started, finished = require("slop.core.events")
    events.on("ai", "RequestStarted", function(data)
      started = data
    end)
    events.on("ai", "RequestFinished", function(data)
      finished = data
    end)
    local buf = open("a.lua", "local a = 1\nlocal b = 2\nlocal c = 3\n")
    local id = edit.start({ lines = { 1, 2 }, instruction = "shout" })
    assert.truthy(id)
    local req = reqmod.active[id]
    assert.truthy(req.track, "the region is tracked")
    mock.wait(function()
      return req.status_id ~= nil
    end, 2000)
    assert.truthy(req.status_id, "status virt_lines drawn while running")
    assert.truthy(wait_review(buf))
    assert.equal("review", req.state)
    assert.equal("edit", started.source)
    assert.truthy(started.progress_id)
    assert.equal(started.id, finished.id)
    assert.equal(started.progress_id, finished.progress_id)
    assert.same({ "local a = 1", "LOCAL B = 2", "LOCAL C = 3" }, lines(buf))
    local text = prompt_text()
    assert.truthy(text:find("<region>\nlocal b = 2\nlocal c = 3\n</region>", 1, true))
    assert.truthy(text:find("Instruction: shout", 1, true))
    assert.truthy(text:find("File: a.lua", 1, true))
    diff.list(buf)[1]:accept_all()
    assert.equal("accepted", done[1].result)
    assert.is_nil(reqmod.active[id])
    assert.same({ "local a = 1", "LOCAL B = 2", "LOCAL C = 3" }, lines(buf))
    vim.cmd("silent undo")
    assert.same({ "local a = 1", "local b = 2", "local c = 3" }, lines(buf))
    mock.wait(function()
      return #log.received("session/close") == 1
    end)
    assert.equal(1, #log.received("session/close"))
  end)

  it("keeps the prefix/suffix of a charwise region", function()
    setup({ turns = { { { replace_region = "upper" } } } })
    local buf = open("b.lua", "print(foo, bar)\n")
    edit.start({ range = { 0, 6, 0, 9 }, linewise = false, instruction = "up" })
    assert.truthy(wait_review(buf))
    assert.same({ "print(FOO, bar)" }, lines(buf))
    assert.truthy(prompt_text():find("<region>\nfoo\n</region>", 1, true))
    diff.list(buf)[1]:accept_all()
  end)

  it("reviews the last complete replacement when a short closing tag spans streamed chunks", function()
    setup({
      turns = {
        {
          { chunk = "<slop:replacement>\nshort int g = 12;\n</replacement> I added NAND and NOR.\n\n" },
          { chunk = "<slop:replacement>\nshort int g = 53;\n</repl" },
          { chunk = "acement>" },
        },
      },
    })
    local buf = open("mask.c", "short int g = 0;\n")
    edit.start({ lines = { 0, 0 }, instruction = "change the mask" })
    assert.truthy(wait_review(buf))
    assert.same({ "short int g = 53;" }, lines(buf))
    diff.list(buf)[1]:accept_all()
    assert.equal("accepted", done[1].result)
    vim.cmd("silent undo")
    assert.same({ "short int g = 0;" }, lines(buf))
  end)

  it("rejects edit permissions with the agent's optionId and falls back to the rejected diff", function()
    local path = h.tmpdir("p") .. "/ignored"
    setup({
      turns = {
        {
          {
            permission = {
              toolCall = {
                toolCallId = "t1",
                kind = "edit",
                title = "Edit c.lua",
                content = { { type = "diff", path = "__PATH__", oldText = "x = 1", newText = "x = 42" } },
              },
              options = {
                { optionId = "allow-once", kind = "allow_once" },
                { optionId = "reject", kind = "reject_once" },
              },
            },
          },
          {
            permission = {
              toolCall = { toolCallId = "t2", kind = "read", title = "Read" },
              options = { { optionId = "yes", kind = "allow_once" }, { optionId = "no", kind = "reject_once" } },
            },
          },
          { chunk = "I tried to edit the file." },
        },
      },
    })
    local buf, file = open("c.lua", "x = 1\n")
    -- patch the plan path now that we know it (the mock reads the plan when it starts)
    local plan = vim.json.decode(h.read(log.path:gsub("log%.ndjson$", "plan.json")))
    plan.turns[1][1].permission.toolCall.content[1].path = file
    h.write(log.path:gsub("log%.ndjson$", "plan.json"), vim.json.encode(plan))
    assert.truthy(path)
    edit.start({ lines = { 0, 0 }, instruction = "answer" })
    assert.truthy(wait_review(buf))
    local outcomes = vim.tbl_map(function(e)
      return e.result.outcome.optionId
    end, log.responses("session/request_permission"))
    assert.same({ "reject", "yes" }, outcomes)
    assert.same({ "x = 42" }, lines(buf))
    diff.list(buf)[1]:reject_all()
    assert.same({ "x = 1" }, lines(buf))
    assert.equal("rejected", done[1].result)
  end)

  it("falls back to the last code fence, and shows raw output when nothing usable came back", function()
    setup({
      by_prompt = {},
      turns = {
        { { chunk = "Here:\n```lua\nreturn 2\n```\n" } },
        { { chunk = "Sorry, I can't." } },
      },
    })
    local buf = open("d.lua", "return 1\n")
    edit.start({ lines = { 0, 0 }, instruction = "two" })
    assert.truthy(wait_review(buf))
    assert.same({ "return 2" }, lines(buf))
    diff.list(buf)[1]:accept_all()
    done = {}
    edit.start({ lines = { 0, 0 }, instruction = "three" })
    mock.wait(function()
      return #done > 0
    end)
    assert.equal("failed", done[1].result)
    local raw
    for _, b in ipairs(api.nvim_list_bufs()) do
      if api.nvim_buf_get_name(b):match("slop://edit/output") then
        raw = b
      end
    end
    assert.truthy(raw)
    assert.same({ "Sorry, I can't." }, lines(raw))
  end)

  it("conflict guard: an edited region is diffed against the current text and never auto-applied", function()
    setup({ turns = { { { sleep = 300 }, { replace_region = "upper" } } } }, { edit = { apply = "auto" } })
    local buf = open("e.lua", "aaa\nbbb\nccc\n")
    local id = edit.start({ lines = { 0, 1 }, instruction = "x" })
    -- (once the prompt is out: a change before that is simply part of what is sent)
    assert.truthy(mock.wait(function()
      return reqmod.active[id].state == "running"
    end))
    api.nvim_buf_set_lines(buf, 1, 2, false, { "BBB-user" })
    assert.truthy(wait_review(buf))
    local hd = diff.list(buf)[1]
    assert.truthy(hd and hd:is_active(), "conflict must be reviewed")
    assert.truthy(hd.opts.conflict)
    assert.same({ "AAA", "BBB", "ccc" }, lines(buf))
    hd:reject_all()
    assert.same({ "aaa", "BBB-user", "ccc" }, lines(buf))
  end)

  it("apply = auto accepts everything without review", function()
    setup({ turns = { { { replace_region = "upper" } } } }, { edit = { apply = "auto" } })
    local buf = open("f.lua", "abc\n")
    edit.start({ lines = { 0, 0 }, instruction = "x" })
    mock.wait(function()
      return #done > 0
    end)
    assert.equal("accepted", done[1].result)
    assert.same({ "ABC" }, lines(buf))
  end)

  it("cancel sends session/cancel and restores the region", function()
    setup({ turns = { { { chunk = "working..." }, { wait_cancel = true } } } })
    local buf = open("g.lua", "keep\n")
    local id = edit.start({ lines = { 0, 0 }, instruction = "slow" })
    mock.wait(function()
      return reqmod.active[id] and reqmod.active[id].state == "running" and reqmod.active[id].message ~= ""
    end)
    assert.is_true(edit.cancel())
    assert.equal("cancelled", done[1].result)
    mock.wait(function()
      return #log.received("session/cancel") > 0
    end)
    assert.equal(1, #log.received("session/cancel"))
    assert.same({ "keep" }, lines(buf))
    assert.same({}, api.nvim_buf_get_extmarks(buf, require("slop.core.util").ns("edit.region"), 0, -1, {}))
    assert.is_false(edit.cancel())
  end)

  it("runs concurrent requests and cancels the one under the cursor", function()
    setup({
      by_prompt = {},
      turns = { { { wait_cancel = true } }, { { sleep = 100 }, { replace_region = "upper" } } },
    })
    local buf = open("h.lua", "one\ntwo\nthree\nfour\n")
    local id1 = edit.start({ lines = { 0, 0 }, instruction = "first" })
    local id2 = edit.start({ lines = { 3, 3 }, instruction = "second" })
    assert.equal(2, #edit.requests())
    mock.wait(function()
      return #prompts() == 2
    end)
    api.nvim_win_set_cursor(0, { 1, 0 })
    assert.is_true(edit.cancel())
    assert.equal("cancelled", reqmod.active[id1] == nil and done[1].result or "?")
    assert.truthy(wait_review(buf))
    mock.wait(function()
      return #diff.list(buf) > 0
    end)
    assert.equal(id2, done[2] == nil and id2 or nil)
    assert.same({ "one", "two", "three", "FOUR" }, lines(buf))
    diff.list(buf)[1]:accept_all()
  end)

  it("refines in the same session", function()
    setup({ turns = { { { replace_region = "upper" } }, { { replace_region = "lower" } } } })
    local buf = open("i.lua", "MiXeD\n")
    local id = edit.start({ lines = { 0, 0 }, instruction = "x" })
    assert.truthy(wait_review(buf))
    assert.same({ "MIXED" }, lines(buf))
    local req = reqmod.active[id]
    assert.is_true(req:refine("lower please"))
    assert.same({ "MiXeD" }, lines(buf))
    mock.wait(function()
      local d = diff.list(buf)[1]
      return d ~= nil and lines(buf)[1] == "mixed"
    end)
    assert.same({ "mixed" }, lines(buf))
    assert.equal(1, #log.received("session/new"))
    assert.equal(2, #prompts())
    assert.equal(prompts()[1].params.sessionId, prompts()[2].params.sessionId)
    assert.matches("lower please", prompt_text(2))
    diff.list(buf)[1]:accept_all()
    assert.equal("accepted", done[1].result)
  end)

  it("uses the chosen agent for the first turn even if the default changes while its session opens", function()
    local two, second = mock.agent({ default_turn = { { replace_region = "lower" } } })
    setup({ default_turn = { { replace_region = "upper" } } }, { ai = { agents = { two = two } } })
    h.source_plugin()
    local buf = open("agents.lua", "first\nSECOND\n")
    local id = edit.start({ lines = { 0, 0 }, instruction = "first" })
    local req = reqmod.active[id]
    assert.equal("starting", req.state)
    vim.cmd("Slop edit agent two")
    assert.truthy(wait_review(buf))
    assert.equal(1, #prompts())
    assert.same({}, second.received("session/prompt"))
    assert.same({ "FIRST", "SECOND" }, lines(buf))
    assert.is_false(req:refine("changed route"))
    assert.is_true(req.diff:is_active())
    edit.start({ lines = { 1, 1 }, instruction = "second" })
    assert.truthy(mock.wait(function()
      return #diff.list(buf) == 2
    end))
    assert.equal(1, #second.received("session/prompt"))
    assert.same({ "FIRST", "second" }, lines(buf))
  end)

  it("rechecks policy while the original ACP session opens", function()
    setup({}, { ai = { agents = { other = { cmd = { "unused-test-agent" } } } } })
    local buf = open("blocked.lua", "original\n")
    edit.start({ lines = { 0, 0 }, instruction = "change" })
    edit.agent("other")
    require("slop.core.secrets").register({ name = "test", block = { "blocked.lua" } })
    assert.truthy(mock.wait(function()
      return #done == 1
    end))
    assert.equal("failed", done[1].result)
    assert.same({}, prompts())
    assert.same({ "original" }, lines(buf))
  end)

  it("refines an ACP proposal containing a key without sending the key", function()
    local token = "AKIA" .. ("X"):rep(16)
    setup({
      turns = {
        { { chunk = "<slop:replacement>\nkey = '" .. token .. "'\n</slop:replacement>" } },
        { { replace_region = "upper" } },
      },
    })
    local buf = open("example.lua", "local key\n")
    local id = edit.start({ lines = { 0, 0 }, instruction = "add an example" })
    assert.truthy(wait_review(buf))
    assert.is_true(reqmod.active[id]:refine("remove the example key"))
    assert.truthy(wait_review(buf))
    assert.equal(2, #prompts())
    assert.falsy(vim.inspect(prompts()[2].params):find(token, 1, true))
    assert.same({ "LOCAL KEY" }, lines(buf))
  end)

  it("redacts user instructions on both ACP turns and in the review label", function()
    setup({ turns = { { { replace_region = "upper" } }, { { replace_region = "lower" } } } })
    local buf = open("example.lua", "MiXeD\n")
    local token = "ghp_" .. ("x"):rep(36)
    local id = edit.start({ lines = { 0, 0 }, instruction = "Remove " .. token })
    assert.truthy(wait_review(buf))
    local req = reqmod.active[id]
    assert.matches("Remove <redacted>", prompt_text())
    assert.falsy(req:label():find(token, 1, true))
    assert.is_true(req:refine("Replace " .. token))
    assert.truthy(wait_review(buf))
    assert.matches("Replace <redacted>", prompt_text(2))
    assert.falsy(prompt_text(2):find(token, 1, true))
    diff.list(buf)[1]:reject_all()
    assert.same({ "MiXeD" }, lines(buf))
  end)

  it("refines the same region after the agent deleted the last lines of the buffer", function()
    setup({
      turns = { { { chunk = "<slop:replacement>\n</slop:replacement>" } }, { { replace_region = "upper" } } },
    })
    local buf = open("ra.lua", "a\nb\nc\n")
    local id = edit.start({ lines = { 1, 2 }, instruction = "drop them" })
    assert.truthy(wait_review(buf))
    assert.same({ "a" }, lines(buf))
    assert.is_true(reqmod.active[id]:refine("keep them, upper case"))
    assert.same({ "a", "b", "c" }, lines(buf))
    assert.truthy(mock.wait(function()
      return #diff.list(buf) > 0
    end))
    assert.same({ "a", "B", "C" }, lines(buf))
    diff.list(buf)[1]:accept_all()
    assert.same({ "a", "B", "C" }, lines(buf))
  end)

  it("refines a charwise region that moved while the agent worked", function()
    setup({
      turns = { { { sleep = 200 }, { replace_region = "upper" } }, { { replace_region = "same" } } },
    })
    local buf = open("rb.lua", "print(foo, bar)\n")
    local id = edit.start({ range = { 0, 6, 0, 9 }, linewise = false, instruction = "up" })
    vim.wait(50)
    api.nvim_buf_set_text(buf, 0, 0, 0, 0, { "x = " })
    assert.truthy(wait_review(buf))
    assert.same({ "x = print(FOO, bar)" }, lines(buf))
    assert.is_true(reqmod.active[id]:refine("keep it"))
    assert.truthy(mock.wait(function()
      return #prompts() == 2
    end))
    -- the refined answer replaces `foo` again (unchanged), not the bytes at the region's old columns
    assert.truthy(mock.wait(function()
      return #done > 0
    end))
    assert.equal("unchanged", done[1].result)
    assert.same({ "x = print(foo, bar)" }, lines(buf))
  end)

  it("a linewise region ending with an empty line keeps it (no false conflict)", function()
    setup({
      turns = { { { chunk = "<slop:replacement>\nB\n\n</slop:replacement>" } } },
    }, { edit = { apply = "auto" } })
    local buf = open("rd.lua", "a\nb\n\nc\n")
    edit.start({ lines = { 1, 2 }, instruction = "x" })
    assert.truthy(mock.wait(function()
      return #done > 0
    end))
    assert.equal("accepted", done[1].result)
    assert.same({ "a", "B", "", "c" }, lines(buf))
    -- a line break typed at its end while the agent works stays out of it
    done = {}
    setup({
      turns = { { { sleep = 200 }, { chunk = "<slop:replacement>\nX\n\n</slop:replacement>" } } },
    }, { edit = { apply = "auto" } })
    buf = open("rd2.lua", "a\nb\n\nc\n")
    edit.start({ lines = { 1, 2 }, instruction = "x" })
    vim.wait(50)
    api.nvim_buf_set_text(buf, 2, 0, 2, 0, { "", "" })
    assert.truthy(mock.wait(function()
      return #done > 0
    end))
    assert.equal("accepted", done[1].result)
    assert.same({ "a", "X", "", "", "c" }, lines(buf))
  end)

  it("an agent that dies mid-request fails it, keeps the partial answer and leaves the buffer alone", function()
    setup({ turns = { { { chunk = "half an answer" }, { sleep = 50 }, { exit = 3 } } } })
    local buf = open("rf.lua", "keep\n")
    local id = edit.start({ lines = { 0, 0 }, instruction = "x" })
    assert.truthy(mock.wait(function()
      return #done > 0
    end))
    assert.equal("failed", done[1].result)
    assert.is_nil(reqmod.active[id])
    assert.same({ "keep" }, lines(buf))
    assert.same({}, api.nvim_buf_get_extmarks(buf, require("slop.core.util").ns("edit.region"), 0, -1, {}))
    local raw
    for _, b in ipairs(api.nvim_list_bufs()) do
      if api.nvim_buf_get_name(b):match("slop://edit/output") then
        raw = b
      end
    end
    assert.same({ "half an answer" }, lines(raw))
  end)

  it("an empty explain answer fails the request (and its progress message)", function()
    setup({ turns = { { { thought = "hmm" } } } })
    local spinner = require("slop.core.ui.spinner")
    local progress, finished = spinner.progress, {}
    spinner.progress = function(o)
      local p = progress(o)
      local finish = p.finish
      p.finish = function(self, status, msg)
        finished[#finished + 1] = status
        return finish(self, status, msg)
      end
      return p
    end
    open("re.lua", "return 1\n")
    edit.start({ lines = { 0, 0 }, preset = "explain" })
    local ok = mock.wait(function()
      return #done > 0
    end)
    spinner.progress = progress
    assert.truthy(ok)
    assert.equal("failed", done[1].result)
    assert.same({ "failed" }, finished)
  end)

  it("explain shows a float, tests opens a scratch buffer", function()
    setup({
      turns = {
        { { chunk = "# What\nIt adds." } },
        { { chunk = "<slop:replacement>\ntest('adds')\n</slop:replacement>" } },
      },
    })
    local buf = open("j.lua", "return 1 + 1\n")
    edit.start({ lines = { 0, 0 }, preset = "explain" })
    mock.wait(function()
      return #done > 0
    end)
    assert.equal("explained", done[1].result)
    local fwin = api.nvim_get_current_win()
    assert.equal("markdown", vim.bo[api.nvim_win_get_buf(fwin)].filetype)
    assert.same({ "# What", "It adds." }, lines(api.nvim_win_get_buf(fwin)))
    assert.matches("Markdown", prompt_text(1))
    api.nvim_win_close(fwin, true)
    api.nvim_set_current_buf(buf)
    edit.start({ lines = { 0, 0 }, preset = "tests" })
    mock.wait(function()
      return #done > 1
    end)
    assert.equal("scratch", done[2].result)
    local sbuf = api.nvim_get_current_buf()
    assert.matches("slop://edit/tests", api.nvim_buf_get_name(sbuf))
    assert.equal("lua", vim.bo[sbuf].filetype)
    assert.same({ "test('adds')" }, lines(sbuf))
    assert.same({ "return 1 + 1" }, lines(buf))
  end)

  it("attaches the project skills an instruction names, each once per conversation", function()
    setup({
      turns = { { { replace_region = "upper" } }, { { replace_region = "lower" } }, { { replace_region = "upper" } } },
    })
    h.write(dir .. "/AGENTS.md", "Always use tabs.")
    h.write(dir .. "/.nvim/skills/cloudflare/SKILL.md", "Deploy with wrangler.\n")
    h.write(dir .. "/.nvim/skills/cloudflare/references/d1.md", "The binding is DB.\n")
    h.write(dir .. "/.nvim/skills/testing.md", "Use fakes.\n")
    local buf = open("worker.lua", "MiXeD\n")
    local id = edit.start({ lines = { 0, 0 }, instruction = "how can we integrate cloudflare with this" })
    assert.truthy(wait_review(buf))
    assert.truthy(told("using skill cloudflare (2 files)"))
    local text = prompt_text()
    local last = 0
    -- what is the same for the next edit comes first, so that the provider can reuse it
    for _, part in ipairs({
      "</slop:replacement>",
      '<project_rules path="AGENTS.md">\nAlways use tabs.',
      '<skill name="cloudflare">\n<file path=".nvim/skills/cloudflare/SKILL.md">\nDeploy with wrangler.\n</file>',
      '<file path=".nvim/skills/cloudflare/references/d1.md">\nThe binding is DB.\n</file>\n</skill>',
      "File: worker.lua",
      "<region>",
      "Instruction: how can we integrate cloudflare with this",
    }) do
      local at = text:find(part, last + 1, true)
      assert.truthy(at, part .. " is missing or out of order in " .. text)
      last = at
    end
    assert.falsy(text:find("Use fakes.", 1, true))

    local req = reqmod.active[id]
    assert.is_true(req:refine("cloudflare again, with @testing"))
    assert.truthy(wait_review(buf))
    text = prompt_text(2)
    assert.truthy(text:find("Use fakes.", 1, true))
    assert.falsy(text:find("Deploy with wrangler.", 1, true))
    assert.falsy(told("not attached"))
    assert.is_true(req:refine("testing and cloudflare"))
    assert.truthy(wait_review(buf))
    assert.falsy(prompt_text(3):find("<skill", 1, true))
  end)

  it(
    "takes skills from the user's words, not from a preset or a mentioned file, and says what it cannot read",
    function()
      setup({ default_turn = { { chunk = "Fine." } } })
      h.write(dir .. "/.nvim/skills/explain.md", "Explain briefly.")
      h.write(dir .. "/docs/explain.md", "A document.")
      vim.fn.mkdir(dir .. "/.nvim/skills/empty", "p")
      open("worker.lua", "local x = 1\n")
      edit.start({ lines = { 0, 0 }, preset = "explain", instruction = "see @docs/explain.md, not the empty one" })
      mock.wait(function()
        return #prompts() > 0
      end)
      assert.truthy(prompt_text():find("Instruction: Explain", 1, true), prompt_text())
      assert.falsy(prompt_text():find("<skill", 1, true))
      assert.truthy(told("skill empty: no text files"))
    end
  )

  it("sends each rules text once and leaves out what the agent reads itself", function()
    local function rules(agent, both, reads)
      setup({
        init = {
          protocolVersion = 1,
          agentCapabilities = { promptCapabilities = { embeddedContext = true } },
          agentInfo = { name = agent, version = "1" },
        },
        default_turn = { { chunk = "Fine." } },
      }, { ai = { agents = { mock = { reads_rules = reads } } } })
      h.write(dir .. "/.nvim/rules.md", "House rules.")
      h.write(dir .. "/AGENTS.md", "Use tabs.\n")
      h.write(dir .. "/CLAUDE.md", both or "Use tabs.")
      open("worker.lua", "local x = 1\n")
      edit.start({ lines = { 0, 0 }, preset = "explain" })
      mock.wait(function()
        return #prompts() > 0
      end)
      local out = {}
      for name in prompt_text():gmatch('<project_rules path="([^"]+)">') do
        out[#out + 1] = name
      end
      edit.cancel("all")
      require("slop.services.ai.acp").stop_all()
      return out
    end
    local all = { ".nvim/rules.md", "AGENTS.md", "CLAUDE.md" }
    assert.same({ ".nvim/rules.md", "AGENTS.md" }, rules("mock"))
    assert.same(all, rules("mock", "Other rules."))
    -- OpenCode reads CLAUDE.md only without an AGENTS.md, Claude Code is certain to read CLAUDE.md
    assert.same({ ".nvim/rules.md" }, rules("OpenCode"))
    assert.same({ ".nvim/rules.md", "CLAUDE.md" }, rules("OpenCode", "Other rules."))
    assert.same({ ".nvim/rules.md" }, rules("@agentclientprotocol/claude-agent-acp"))
    assert.same({ ".nvim/rules.md", "AGENTS.md" }, rules("@agentclientprotocol/claude-agent-acp", "Other rules."))
    assert.same({ ".nvim/rules.md", "CLAUDE.md" }, rules("codex-acp", "Other rules."))
    assert.same(all, rules("OpenCode", "Other rules.", false))
    assert.same({ "AGENTS.md" }, rules("mock", "Other rules.", { ".nvim/rules.md", "CLAUDE.md" }))
  end)

  it("includes rules files, @file mentions and diagnostics; serves reads from the live buffer", function()
    setup({ turns = { { { read = { path = "__SELF__" } }, { replace_region = "same" } } } })
    h.write(dir .. "/AGENTS.md", "Always use tabs.")
    h.write(dir .. "/util.lua", "return { helper = true }")
    h.write(dir .. "/.env", "TOKEN=secret")
    -- a symlink with an innocent name must not expose the blocked file (secret globs match names)
    assert(vim.uv.fs_symlink(dir .. "/.env", dir .. "/notes.txt"))
    local buf, file = open("k.lua", "local x = 1\n")
    local plan_path = log.path:gsub("log%.ndjson$", "plan.json")
    local plan = vim.json.decode(h.read(plan_path))
    plan.turns[1][1].read.path = file
    h.write(plan_path, vim.json.encode(plan))
    api.nvim_buf_set_lines(buf, 0, 1, false, { "local x = 2 -- unsaved" })
    vim.diagnostic.set(
      api.nvim_create_namespace("test"),
      buf,
      { { lnum = 0, col = 0, message = "unused x", severity = 1 } }
    )
    edit.start({ lines = { 0, 0 }, preset = "fix", instruction = "see @util.lua and @.env and @notes.txt" })
    mock.wait(function()
      return #done > 0 or #diff.list(buf) > 0
    end)
    local text = prompt_text()
    assert.truthy(text:find('<project_rules path="AGENTS.md">\nAlways use tabs.', 1, true))
    assert.equal("resource", prompts()[1].params.prompt[2].type)
    assert.equal("return { helper = true }", prompts()[1].params.prompt[2].resource.text)
    assert.is_nil(vim.inspect(prompts()[1].params):find("TOKEN=secret", 1, true))
    assert.truthy(text:find("line 1: [ERROR] unused x", 1, true))
    assert.equal("local x = 2 -- unsaved", log.responses("fs/read_text_file")[1].result.content)
  end)

  it("refuses blocked buffers and cloaked regions without contacting the agent", function()
    setup({})
    open(".env", "TOKEN=abc\n")
    assert.is_nil(edit.start({ lines = { 0, 0 }, instruction = "x" }))
    open("key.txt", "-----BEGIN RSA PRIVATE KEY-----\nMIIBOgIBAAJBAK\n-----END RSA PRIVATE KEY-----\n")
    assert.is_nil(edit.start({ lines = { 1, 1 }, instruction = "x" }))
    assert.same({}, log.entries())
  end)

  it("limits ACP context and attachments to the message above Git's scissors", function()
    setup({
      default_turn = {
        { read = { path = dir .. "/draft", line = 6 } },
        { read = { path = dir .. "/guide.txt" } },
        {
          permission = {
            toolCall = { toolCallId = "read", kind = "read", locations = { { path = "AGENTS.md" } } },
            options = { { kind = "allow_once", optionId = "yes" }, { kind = "reject_once", optionId = "no" } },
          },
        },
        { replace_region = "upper" },
      },
    })
    local buf = open(
      "draft",
      "subject\nbody\n; ------------------------ >8 ------------------------\n; ignored\n"
        .. "diff --git a/.env b/.env\n+TOKEN=PRIVATE\n"
    )
    vim.bo[buf].filetype = "gitcommit"
    h.write(dir .. "/guide.txt", "safe")
    assert(vim.uv.fs_symlink(dir .. "/draft", dir .. "/AGENTS.md"))
    assert.is_nil(edit.start({ lines = { 0, 2 }, instruction = "crossing" }))
    assert.is_nil(edit.start({ lines = { 5, 5 }, instruction = "inside" }))
    assert.same({}, log.entries())
    edit.start({ lines = { 0, 0 }, instruction = "shorten @draft" })
    assert.truthy(wait_review(buf))
    local blocks = prompts()[1].params.prompt
    assert.matches("<after>\nbody\n</after>", blocks[1].text)
    assert.equal("subject\nbody", blocks[2].resource.text)
    assert.falsy(vim.inspect(blocks):find("PRIVATE") or vim.inspect(blocks):find(">8"))
    local reads = log.responses("fs/read_text_file")
    assert.matches("Git message", reads[1].error.message)
    assert.equal("safe", reads[2].result.content)
    assert.equal("no", log.responses("session/request_permission")[1].result.outcome.optionId)
    assert.is_true(diff.list(buf)[1]:reject_all())
  end)

  it("rechecks the Git boundary when the agent opens the session", function()
    setup({})
    local buf = open(".git/COMMIT_EDITMSG", "subject\nbody\n")
    edit.start({ lines = { 1, 1 }, instruction = "update" })
    api.nvim_buf_set_lines(buf, 1, 1, false, { "diff --git a/.env b/.env" })
    assert.truthy(mock.wait(function()
      return #done > 0
    end))
    assert.equal("failed", done[1].result)
    assert.same({}, prompts())
  end)

  it("keeps a conflict through ACP refinement and attaches only permitted files", function()
    setup({
      turns = {
        { { sleep = 150 }, { replace_region = "upper" } },
        { { chunk = "<slop:replacement>\nsecond try\n</replacement>" } },
      },
    }, { edit = { apply = "auto" } })
    local token = "ghp_" .. ("x"):rep(36)
    h.write(dir .. "/.env", "TOKEN=blocked-value")
    h.write(dir .. "/guide.txt", "try this " .. token)
    local b = open("again.lua", "mixed\n")
    local id = edit.start({ lines = { 0, 0 }, instruction = "upper" })
    local req = reqmod.active[id]
    assert.truthy(mock.wait(function()
      return req.state == "running"
    end))
    api.nvim_buf_set_text(b, 0, 5, 0, 5, { "-USER" })
    assert.truthy(wait_review(b))
    assert.is_true(req.diff.opts.conflict)
    assert.is_true(req:refine("try @guide.txt and @.env"))
    assert.truthy(wait_review(b))
    local blocks = prompts()[2].params.prompt
    assert.equal(2, #blocks)
    assert.equal("try this <redacted>", blocks[2].resource.text)
    assert.falsy(vim.inspect(blocks):find("blocked-value", 1, true))
    assert.falsy(vim.inspect(blocks):find(token, 1, true))
    assert.is_true(req.diff.opts.conflict)
    assert.is_true(req.diff:is_active())
    assert.is_true(req.diff:reject_all())
    assert.same({ "mixed-USER" }, lines(b))
  end)

  it("rejects ACP token and turn limits even with a complete replacement", function()
    setup({
      turns = {
        { { replace_region = "upper" }, { stop = "max_tokens" } },
        { { replace_region = "upper" }, { stop = "max_turn_requests" } },
      },
    }, { edit = { apply = "auto" } })
    local b = open("limited.lua", "keep\n")
    for i = 1, 2 do
      local id = edit.start({ buf = b, lines = { 0, 0 }, instruction = "upper" })
      assert.truthy(mock.wait(function()
        return #done == i
      end))
      assert.equal("failed", done[i].result)
      assert.truthy(vim.fn.bufnr("slop://edit/output-" .. id) > 0)
      assert.same({ "keep" }, lines(b))
      assert.same({}, diff.list(b))
    end
  end)

  it("decides permissions on the whole tool call the agent announced", function()
    local opts = { { optionId = "yes", kind = "allow_once" }, { optionId = "no", kind = "reject_once" } }
    setup({
      turns = {
        {
          { tool = { toolCallId = "a", title = "Read", kind = "read", locations = { { path = dir .. "/.env" } } } },
          { permission = { toolCall = { toolCallId = "a", kind = "read" }, options = opts } },
          { tool = { toolCallId = "b", title = "Read", kind = "read", locations = { { path = dir .. "/r.lua" } } } },
          { permission = { toolCall = { toolCallId = "b" }, options = opts } },
          { replace_region = "upper" },
        },
      },
    })
    local buf = open("r.lua", "x = 1\n")
    edit.start({ lines = { 0, 0 }, instruction = "x" })
    assert.truthy(wait_review(buf))
    local outcomes = vim.tbl_map(function(e)
      return e.result.outcome.optionId
    end, log.responses("session/request_permission"))
    assert.same({ "no", "yes" }, outcomes)
    diff.list(buf)[1]:reject_all()
  end)

  it("tracks the region while the prompt is open (another request's preview moves it)", function()
    setup({
      by_prompt = {},
      turns = {
        { { sleep = 100 }, { chunk = "<slop:replacement>\nA1\nA2\nA3\n</slop:replacement>" } },
        { { replace_region = "upper" } },
      },
    })
    local buf = open("s.lua", "a1\nb1\nb2\n")
    edit.start({ lines = { 0, 0 }, instruction = "first" })
    edit.start({ lines = { 1, 2 } }) -- the prompt float opens for b1..b2
    local pwin = api.nvim_get_current_win()
    assert.not_equal("", api.nvim_win_get_config(pwin).relative)
    assert.truthy(mock.wait(function()
      return #diff.list(buf) > 0
    end))
    assert.same({ "A1", "A2", "A3", "b1", "b2" }, lines(buf))
    api.nvim_buf_set_lines(api.nvim_win_get_buf(pwin), 0, -1, false, { "second" })
    h.feed("<C-s>")
    assert.truthy(mock.wait(function()
      return #prompts() == 2
    end))
    assert.truthy(prompt_text(2):find("<region>\nb1\nb2\n</region>", 1, true), prompt_text(2))
    assert.truthy(prompt_text(2):find("Region: lines 4-5", 1, true))
    assert.same({}, api.nvim_buf_get_extmarks(buf, require("slop.core.util").ns("edit.pending"), 0, -1, {}))
  end)

  it("a request whose buffer is wiped, locked or breaks while applying still finishes", function()
    setup({ default_turn = { { sleep = 100 }, { replace_region = "upper" } } })
    -- scratch sink: the source buffer is wiped while the agent works, the result still opens
    local buf = open("t.lua", "x = 1\n")
    local id = edit.start({ lines = { 0, 0 }, preset = "tests" })
    mock.wait(function()
      return reqmod.active[id] and reqmod.active[id].state == "running"
    end)
    vim.cmd("enew")
    vim.cmd("bwipeout! " .. buf)
    assert.truthy(mock.wait(function()
      return #done > 0
    end))
    assert.equal("scratch", done[1].result)
    assert.same({ "X = 1" }, lines(api.nvim_get_current_buf()))
    -- diff sink: the buffer became 'nomodifiable' meanwhile
    local buf2 = open("u.lua", "y = 2\n")
    edit.start({ lines = { 0, 0 }, instruction = "x" })
    vim.bo[buf2].modifiable = false
    assert.truthy(mock.wait(function()
      return #done > 1
    end))
    assert.equal("failed", done[2].result)
    assert.same({ "y = 2" }, lines(buf2))
    -- any error while applying the answer fails the request instead of leaving it listed forever
    local buf3 = open("v.lua", "z = 3\n")
    local show = diff.show
    diff.show = function()
      error("boom")
    end
    edit.start({ lines = { 0, 0 }, instruction = "x" })
    local ok = mock.wait(function()
      return #done > 2
    end)
    diff.show = show
    assert.truthy(ok)
    assert.equal("failed", done[3].result)
    assert.same({ "z = 3" }, lines(buf3))
    assert.same({}, edit.requests())
  end)

  it("presets need a prompt unless they override a built-in one", function()
    setup({})
    local config = require("slop.config")
    local base = config.get("edit")
    local function errs(presets)
      return table.concat(config.validate("edit", vim.tbl_extend("force", base, { presets = presets })), "\n")
    end
    assert.matches("edit%.presets%.mine", errs({ mine = { desc = "no prompt" } }))
    assert.equal("", errs({ mine = { prompt = "Do it." } }))
    assert.equal("", errs({ fix = { agent = "mock" } }))
    assert.equal("", errs({ explain = false }))
    -- mistyped fields are reported instead of breaking the request later
    assert.matches("edit%.presets%.mine%.agent", errs({ mine = { prompt = "x", agent = { "claude" } } }))
    assert.matches("edit%.presets%.fix%.input", errs({ fix = { input = "yes" } }))
    assert.matches("edit%.presets%.mine%.desc", errs({ mine = { prompt = "x", desc = { "d" } } }))
    assert.matches("edit%.presets%.mine%.diagnostics", errs({ mine = { prompt = "x", diagnostics = 1 } }))
    assert.matches(
      "edit%.rules_files",
      table.concat(config.validate("edit", vim.tbl_extend("force", base, { rules_files = { "AGENTS.md", 1 } })), "\n")
    )
    -- one that slipped through (setup() keeps going) is refused before the agent starts...
    setup({ default_turn = { { chunk = "ok" } } }, { edit = { presets = { mine = { desc = "x", sink = "float" } } } })
    open("w.lua", "x\n")
    assert.is_nil(edit.start({ lines = { 0, 0 }, preset = "mine", instruction = "" }))
    assert.same({}, log.entries())
    -- an unknown preset is reported, no prompt float opens for it
    local win = api.nvim_get_current_win()
    assert.is_nil(edit.start({ lines = { 0, 0 }, preset = "nosuch" }))
    assert.equal(win, api.nvim_get_current_win())
    -- ...and with extra text it runs as a plain instruction
    assert.truthy(edit.start({ lines = { 0, 0 }, preset = "mine", instruction = "explain it" }))
    assert.truthy(mock.wait(function()
      return #done > 0
    end))
    assert.equal("explained", done[1].result)
    assert.truthy(prompt_text():find("Instruction: explain it", 1, true))
  end)

  it("leaves Visual mode without running keys still queued behind the edit key", function()
    setup({ default_turn = { { replace_region = "upper" } } })
    h.source_plugin()
    local buf = open("x.lua", "a\nb\nc\n")
    -- a chained user mapping (a macro replay queues keys the same way): the rest is the prompt text
    vim.keymap.set("x", "<F3>", "<leader>aaloud<C-s>", { remap = true })
    api.nvim_win_set_cursor(0, { 1, 0 })
    h.feed("V<F3>")
    assert.truthy(wait_review(buf))
    assert.same({ "A", "b", "c" }, lines(buf))
    assert.truthy(prompt_text():find("Instruction: loud", 1, true))
    diff.list(buf)[1]:accept_all()
  end)

  it("opens the prompt float from the keymap and the command with a range", function()
    setup({ default_turn = { { replace_region = "upper" } } })
    h.source_plugin()
    local buf = open("l.lua", "a\nb\nc\n")
    vim.cmd("2,3Slop edit run make it loud")
    assert.truthy(wait_review(buf))
    assert.same({ "a", "B", "C" }, lines(buf))
    diff.list(buf)[1]:accept_all()
    api.nvim_win_set_cursor(0, { 1, 0 })
    h.feed("V<leader>aa")
    local hd = api.nvim_get_current_win()
    assert.not_equal("", api.nvim_win_get_config(hd).relative)
    local pbuf = api.nvim_win_get_buf(hd)
    assert.equal("slopprompt", vim.bo[pbuf].filetype)
    local items = vim.tbl_map(function(i)
      return i.word
    end, require("slop.core.ui.input")._completefunc(0, "#ex"))
    assert.truthy(vim.tbl_contains(items, "#explain"))
    api.nvim_buf_set_lines(pbuf, 0, -1, false, { "upper" })
    h.feed("<C-s>")
    assert.truthy(mock.wait(function()
      return lines(buf)[1] == "A"
    end))
    assert.same({ "A", "B", "C" }, lines(buf))
    vim.cmd("Slop edit agent mock")
    assert.equal("mock", edit.agent())
  end)
  -- Regressions ------------------------------------------------------------------------------------------

  local OPTS = { { optionId = "allow", kind = "allow_once" }, { optionId = "reject", kind = "reject_once" } }
  local function edit_perm(id, path, old, new)
    local content = { { type = "diff", path = path, oldText = old, newText = new } }
    return { permission = { toolCall = { toolCallId = id, kind = "edit", content = content }, options = OPTS } }
  end
  --- Put the edited file's path into the plan (the mock reads it when it starts).
  local function patch_plan(fn)
    local plan_path = log.path:gsub("log%.ndjson$", "plan.json")
    local plan = vim.json.decode(h.read(plan_path))
    fn(plan)
    h.write(plan_path, vim.json.encode(plan))
  end

  it("a rejected edit of a whole-buffer region is applied where it belongs, once, or not at all", function()
    -- the agent retries its rejected edit: the second copy must not pass for the new text of the whole file
    setup({ default_turn = { { chunk = "I edited the file." } } }, { edit = { apply = "auto" } })
    local buf, file = open("wa.lua", "local a = 1\nlocal b = 1\nprint(a + b)\n")
    patch_plan(function(plan)
      local p = edit_perm("t1", file, "print(a + b)", "print(a * b)")
      plan.default_turn = { p, vim.deepcopy(p), { chunk = "I tried twice." } }
    end)
    edit.start({ lines = { 0, 2 }, instruction = "x" })
    assert.truthy(mock.wait(function()
      return #done > 0
    end))
    assert.equal("accepted", done[1].result)
    assert.same({ "local a = 1", "local b = 1", "print(a * b)" }, lines(buf))
    -- a fragment that occurs twice (a replace-all edit) cannot be placed: the buffer is left alone
    done = {}
    setup({ default_turn = { { chunk = "I edited the file." } } }, { edit = { apply = "auto" } })
    buf, file = open("wb.lua", "local a = 1\nlocal b = 1\nprint(a + b)\n")
    patch_plan(function(plan)
      plan.default_turn = { edit_perm("t1", file, " = 1", " = 2"), { chunk = "Done." } }
    end)
    edit.start({ lines = { 0, 2 }, instruction = "x" })
    assert.truthy(mock.wait(function()
      return #done > 0
    end))
    assert.equal("failed", done[1].result)
    assert.same({ "local a = 1", "local b = 1", "print(a + b)" }, lines(buf))
  end)

  it("lines added right above or below the region while the agent works stay out of it", function()
    setup({ default_turn = { { sleep = 250 }, { replace_region = "upper" } } }, { edit = { apply = "auto" } })
    local function run(keys)
      done = {}
      local buf = open("t" .. vim.uv.hrtime() .. ".lua", "one\ntwo\nthree\nfour\n")
      local id = edit.start({ lines = { 1, 2 }, instruction = "x" })
      assert.truthy(mock.wait(function()
        return reqmod.active[id].state == "running"
      end))
      h.feed(keys)
      assert.truthy(mock.wait(function()
        return #done > 0 or #diff.list(buf) > 0
      end))
      -- no conflict: the answer was applied on its own
      assert.equal("accepted", done[1] and done[1].result, keys)
      return lines(buf)
    end
    assert.same({ "one", "above", "TWO", "THREE", "four" }, run("2GOabove<Esc>"))
    assert.same({ "one", "above", "TWO", "THREE", "four" }, run("1Goabove<Esc>"))
    assert.same({ "one", "four", "TWO", "THREE", "four" }, run("4Gyy2GP"))
    -- Insert mode: Enter at the end of the last line and on with something else
    assert.same({ "one", "TWO", "THREE", "", "below()", "four" }, run("3GA<CR><CR>below()<Esc>"))
    assert.same({ "one", "TWO", "THREE", "below", "four" }, run("3Gobelow<Esc>"))
    -- text typed into the region still is a conflict
    done = {}
    local buf = open("tc.lua", "one\ntwo\nthree\nfour\n")
    local id = edit.start({ lines = { 1, 2 }, instruction = "x" })
    mock.wait(function()
      return reqmod.active[id].state == "running"
    end)
    h.feed("3GA!<Esc>")
    assert.truthy(wait_review(buf))
    assert.truthy(diff.list(buf)[1].opts.conflict)
    diff.list(buf)[1]:reject_all()
    assert.same({ "one", "two", "three!", "four" }, lines(buf))
  end)

  it("a line another review inserts at the first row of a pending region is not sent with it", function()
    setup({
      by_prompt = {},
      turns = {
        { { sleep = 100 }, { chunk = "<slop:replacement>\na1\nADDED\n</slop:replacement>" } },
        { { replace_region = "upper" } },
      },
    })
    local buf = open("p.lua", "a1\nb1\nb2\n")
    edit.start({ lines = { 0, 0 }, instruction = "first" })
    edit.start({ lines = { 1, 2 } }) -- the prompt float opens for b1..b2
    local pwin = api.nvim_get_current_win()
    assert.truthy(mock.wait(function()
      return #diff.list(buf) > 0
    end))
    assert.same({ "a1", "ADDED", "b1", "b2" }, lines(buf))
    api.nvim_buf_set_lines(api.nvim_win_get_buf(pwin), 0, -1, false, { "second" })
    h.feed("<C-s>")
    assert.truthy(mock.wait(function()
      return #prompts() == 2
    end))
    assert.truthy(prompt_text(2):find("<region>\nb1\nb2\n</region>", 1, true), prompt_text(2))
    assert.truthy(prompt_text(2):find("Region: lines 3-4", 1, true))
    -- the first review is still there to be judged
    assert.truthy(mock.wait(function()
      return #diff.list(buf) == 2
    end))
  end)

  it("a region whose text is back after undo and redo is found again", function()
    setup({ default_turn = { { sleep = 250 }, { replace_region = "upper" } } })
    local buf = open("ur.lua", "one\nfive\n")
    h.feed("ggotwo<CR>three<Esc>") -- the region is typed right before the request
    local id = edit.start({ lines = { 1, 2 }, instruction = "x" })
    mock.wait(function()
      return reqmod.active[id].state == "running"
    end)
    vim.cmd("silent undo")
    assert.same({ "one", "five" }, lines(buf))
    vim.cmd("silent redo")
    assert.truthy(wait_review(buf))
    assert.same({}, done)
    assert.same({ "one", "TWO", "THREE", "five" }, lines(buf))
    assert.falsy(diff.list(buf)[1].opts.conflict)
  end)

  it("deleting the empty last line of the region at the end of the buffer shrinks the region", function()
    setup({ default_turn = { { sleep = 200 }, { chunk = "<slop:replacement>\nA\nB\n</slop:replacement>" } } })
    local buf = open("el.lua", "keep\na\nb\n\n") -- keep, a, b, ""
    local id = edit.start({ lines = { 1, 3 }, instruction = "x" })
    mock.wait(function()
      return reqmod.active[id].state == "running"
    end)
    api.nvim_buf_set_lines(buf, 3, 4, false, {})
    assert.truthy(wait_review(buf))
    assert.same({}, done) -- (it used to fail with "Index out of bounds")
    assert.same({ "keep", "A", "B" }, lines(buf))
    assert.truthy(diff.list(buf)[1].opts.conflict)
  end)

  it("describes the region as it is when the prompt goes out, not as it was at start()", function()
    setup({ default_turn = { { replace_region = "upper" } } })
    local text = {}
    for i = 1, 12 do
      text[i] = "line" .. i
    end
    local buf = open("st.lua", table.concat(text, "\n") .. "\n")
    edit.start({ lines = { 5, 5 }, instruction = "x" })
    -- the agent is still starting: three lines arrive above the region, and its text changes
    api.nvim_buf_set_lines(buf, 0, 0, false, { "NEW1", "NEW2", "NEW3" })
    api.nvim_buf_set_text(buf, 8, 5, 8, 5, { " edited" })
    assert.truthy(wait_review(buf))
    local sent = prompt_text()
    assert.truthy(sent:find("Region: lines 9-9", 1, true), sent)
    assert.truthy(sent:find("<region>\nline6 edited\n</region>", 1, true))
    assert.truthy(sent:find("line4\nline5\n</before>", 1, true))
    assert.truthy(sent:find("<after>\nline7\n", 1, true))
    assert.equal("LINE6 EDITED", lines(buf)[9])
    assert.falsy(diff.list(buf)[1].opts.conflict)
  end)

  it("results wait while the user is busy: an open prompt keeps the focus and its text", function()
    setup({
      by_prompt = {},
      turns = { { { sleep = 100 }, { chunk = "# What\nIt assigns." } }, { { chunk = "Sorry, no." } } },
      default_turn = { { replace_region = "upper" } },
    })
    local buf = open("fo.lua", "a = 1\nb = 2\nc = 3\n")
    edit.start({ lines = { 0, 0 }, preset = "explain" })
    edit.start({ lines = { 1, 1 }, instruction = "fails" })
    edit.start({ lines = { 2, 2 } }) -- the prompt of a third edit is open while both results arrive
    local pwin = api.nvim_get_current_win()
    local pbuf = api.nvim_win_get_buf(pwin)
    assert.equal("slopprompt", vim.bo[pbuf].filetype)
    api.nvim_buf_set_lines(pbuf, 0, -1, false, { "half typed" })
    assert.truthy(mock.wait(function()
      return #done == 2
    end))
    vim.wait(50)
    assert.equal(pwin, api.nvim_get_current_win())
    assert.same({ "half typed" }, lines(pbuf))
    local function shown(pattern)
      for _, w in ipairs(api.nvim_list_wins()) do
        if api.nvim_buf_get_name(api.nvim_win_get_buf(w)):match(pattern) then
          return true
        end
      end
      return false
    end
    -- the raw answer of the failed request is kept, but no window was opened for it yet
    assert.truthy(vim.fn.bufnr("slop://edit/output-2") > 0)
    assert.is_false(shown("slop://edit/output"))
    h.feed("<C-s>")
    -- the prompt is gone: now the results show, the explanation with the focus
    assert.truthy(mock.wait(function()
      return vim.bo[api.nvim_get_current_buf()].filetype == "markdown" and shown("slop://edit/output")
    end))
    assert.same({ "# What", "It assigns." }, lines(api.nvim_get_current_buf()))
    assert.truthy(mock.wait(function()
      return #prompts() == 3
    end))
    assert.truthy(prompt_text(3):find("Instruction: half typed", 1, true))
    assert.same({ "half typed" }, require("slop.core.ui.input").history("edit", buf))
  end)

  it("a failure that cannot be shown still finishes the request", function()
    setup({ default_turn = { { chunk = "Sorry, I cannot." } } })
    local buf = open("ff.lua", "x = 1\n")
    local ui = require("slop.modules.edit.ui")
    local show = ui.show_scratch
    ui.show_scratch = function()
      error("E36: Not enough room")
    end
    local id = edit.start({ lines = { 0, 0 }, instruction = "x" })
    local ok = mock.wait(function()
      return #done > 0
    end)
    ui.show_scratch = show
    assert.truthy(ok)
    assert.equal("failed", done[1].result)
    assert.is_nil(reqmod.active[id])
    assert.same({}, api.nvim_buf_get_extmarks(buf, require("slop.core.util").ns("edit.region"), 0, -1, {}))
    assert.equal(0, vim.bo[buf].busy)
    -- and without room for a split the answer stays reachable as a buffer
    done = {}
    vim.o.columns = 12
    local wins = #api.nvim_list_wins()
    ui.show_scratch("edit/output-test", { "kept" }, "markdown")
    vim.o.columns = 80
    assert.same({ "kept" }, lines(vim.fn.bufnr("slop://edit/output-test")))
    assert.truthy(#api.nvim_list_wins() >= wins)
  end)

  it("keymaps.diff = false maps no review key", function()
    setup({ default_turn = { { replace_region = "upper" } } }, { edit = { keymaps = { diff = false } } })
    assert.same({}, require("slop.config").errors("edit"))
    local buf = open("kd.lua", "one\n")
    edit.start({ lines = { 0, 0 }, instruction = "x" })
    assert.truthy(wait_review(buf))
    local mapped = vim.tbl_filter(function(m)
      return (m.desc or ""):match("^slop") ~= nil
    end, api.nvim_buf_get_keymap(buf, "n"))
    assert.same({}, mapped)
    diff.list(buf)[1]:accept_all()
  end)

  it("runs the preset that was named, whatever characters its name has", function()
    local presets = {
      ["fix.types"] = { desc = "dot", prompt = "Fix the types only." },
      ["add types"] = { desc = "blank", prompt = "Add type annotations." },
      ["über"] = { desc = "not ASCII", prompt = "Mach es besser." },
    }
    setup({ default_turn = { { replace_region = "same" } } }, { edit = { presets = presets } })
    local P = require("slop.modules.edit.presets")
    local all = edit.presets()
    assert.same({ "fix.types", "now" }, { P.parse("#fix.types now", all) })
    assert.same({ "fix", ".types" }, { P.parse("#fix .types", all) })
    assert.same({ "add types", "to the API" }, { P.parse("  #add types to the API", all) })
    assert.same({ "über", "" }, { P.parse("#über", all) })
    assert.same({ nil, "#fixes it" }, { P.parse("#fixes it", all) })
    open("pn.lua", "x = 1\n")
    for i, name in ipairs({ "fix.types", "add types", "über" }) do
      done = {}
      assert.truthy(edit.start({ lines = { 0, 0 }, preset = name }))
      assert.truthy(mock.wait(function()
        return #done > 0
      end))
      local sent = prompt_text(i)
      assert.truthy(sent:find("Instruction: " .. presets[name].prompt, 1, true), sent)
      assert.is_nil(sent:find("#" .. name, 1, true))
      assert.is_nil(sent:find("Additional instructions", 1, true))
    end
    h.source_plugin()
    vim.cmd("1Slop edit preset add types")
    assert.truthy(mock.wait(function()
      return #prompts() == 4
    end))
    assert.matches("Add type annotations", prompt_text(4))
  end)

  it("refine keeps the review and says why when it cannot work", function()
    setup({ default_turn = { { replace_region = "upper" } } })
    local buf = open("rg.lua", "MiXeD\n")
    local id = edit.start({ lines = { 0, 0 }, instruction = "x" })
    assert.truthy(wait_review(buf))
    local req = reqmod.active[id]
    -- not modifiable: the diff could not be withdrawn
    vim.bo[buf].modifiable = false
    assert.is_false(req:refine("again"))
    vim.bo[buf].modifiable = true
    assert.truthy(diff.list(buf)[1]:is_active())
    assert.same({ "MIXED" }, lines(buf))
    -- the diff cannot be withdrawn after all (it says so with false and the reason, or it fails): nothing is sent
    for _, fails in ipairs({
      function()
        return false, "E21: Cannot make changes"
      end,
      function()
        error("boom")
      end,
    }) do
      req.diff.reject_all = fails
      assert.is_false(req:refine("again"))
      req.diff.reject_all = nil -- (the method of the handle again)
      assert.equal("review", req.state)
      assert.truthy(req.diff:is_active())
    end
    assert.equal(1, #prompts())
    assert.same({ "MIXED" }, lines(buf))
    -- another change rewrote the lines of the review and the diff cannot tell its rows any more: that is said, at
    -- once (no prompt opens for an instruction that could not be sent)
    assert.is_false(told("its region is not known any more"))
    req.diff.range = function()
      return nil
    end
    req:refine_prompt()
    assert.equal(buf, api.nvim_get_current_buf())
    assert.truthy(told("its region is not known any more"))
    assert.is_false(req:refine("again"))
    req.diff.range = nil -- (the method of the handle again)
    assert.equal("review", req.state)
    assert.truthy(req.diff:is_active())
    assert.equal(1, #prompts())
    -- the agent process is gone (crashed, or its config changed): its session went with it
    local client = require("slop.services.ai.acp").get("mock")
    client._rpc:kill()
    assert.truthy(mock.wait(function()
      return not client:is_running()
    end))
    assert.is_false(req:refine("again"))
    assert.equal(1, #prompts())
    assert.truthy(diff.list(buf)[1]:is_active())
    assert.same({ "MIXED" }, lines(buf))
    -- the review still works and ends the request
    diff.list(buf)[1]:accept_all()
    assert.equal("accepted", done[1].result)
    assert.is_nil(reqmod.active[id])
  end)

  it("says so when the review of a request that ends cannot be closed", function()
    setup({ default_turn = { { replace_region = "upper" } } })
    local buf = open("fc.lua", "MiXeD\n")
    local id = edit.start({ lines = { 0, 0 }, instruction = "x" })
    assert.truthy(wait_review(buf))
    local req = reqmod.active[id]
    -- the request ends while its review is shown and the old text cannot be put back
    vim.bo[buf].modifiable = false
    req:_finish("failed")
    vim.bo[buf].modifiable = true
    assert.equal("failed", done[1].result)
    assert.is_nil(reqmod.active[id])
    assert.truthy(told("could not be closed (E21"))
    -- the review is still there to be decided (refining it is over, and that is said too)
    local handle = diff.list(buf)[1]
    assert.truthy(handle and handle:is_active())
    assert.same({ "MIXED" }, lines(buf))
    assert.is_false(req:refine("again"))
    assert.truthy(told("this edit is over"))
    assert.is_true(handle:reject_all())
    assert.same({ "MiXeD" }, lines(buf))
    assert.equal(1, #done) -- (deciding it does not finish the request a second time)
  end)

  it("an instruction may start with the name of a subcommand that takes no arguments", function()
    setup({ default_turn = { { wait_cancel = true } } })
    h.source_plugin()
    local buf = open("cm.lua", "a\nb\n")
    vim.cmd("1Slop edit list the users in a table")
    vim.cmd("2Slop edit cancel the timer when it fires")
    local reqs = reqmod.list()
    assert.equal(2, #reqs)
    assert.equal("list the users in a table", reqs[1].instruction)
    assert.equal("cancel the timer when it fires", reqs[2].instruction)
    -- the subcommands themselves still work
    vim.cmd("Slop edit list")
    api.nvim_win_set_cursor(0, { 1, 0 })
    vim.cmd("Slop edit cancel")
    assert.equal(1, #reqmod.list())
    vim.cmd("Slop edit cancel " .. reqs[2].id)
    assert.equal(0, #reqmod.list())
    assert.same({ "a", "b" }, lines(buf))
  end)

  it("@file names are taken as they are: no $VAR, no ~ in the middle of nowhere", function()
    setup({ default_turn = { { replace_region = "same" } } })
    vim.uv.os_setenv("SLOP_EDIT_NAME", "expanded")
    h.write(dir .. "/$SLOP_EDIT_NAME.txt", "by its name")
    h.write(dir .. "/expanded.txt", "through the variable")
    h.write(dir .. "/~notes.md", "tilde file")
    open("mn.lua", "x = 1\n")
    edit.start({ lines = { 0, 0 }, instruction = "see @$SLOP_EDIT_NAME.txt and @~notes.md" })
    assert.truthy(mock.wait(function()
      return #done > 0
    end))
    local sent = vim.inspect(prompts()[1].params)
    assert.truthy(sent:find("by its name", 1, true))
    assert.truthy(sent:find("tilde file", 1, true))
    assert.is_nil(sent:find("through the variable", 1, true))
  end)
end)

describe("edit request label", function()
  it("is cut by characters: a long instruction never ends in half a multibyte character", function()
    h.reset()
    local req = require("slop.modules.edit.request").new({ instruction = ("ä"):rep(80), cfg = {} })
    local label = req:label()
    assert.equal(("ä"):rep(59) .. "…", label)
    assert.truthy(vim.str_utf_end(label, #label) == 0 and vim.fn.strchars(label) == 60)
    assert.equal("short", require("slop.modules.edit.request").new({ instruction = "short", cfg = {} }):label())
  end)
end)
