local h = require("helpers")
local api = vim.api
local agents = require("services.ai.acp.mock")
local http = require("services.ai.mock_server")

describe("AI review", function()
  local root, notes, slop, srv, reply
  local token = "ghp_" .. ("x"):rep(36)

  local function git(...)
    local res = vim
      .system({ "git", "-c", "user.name=T", "-c", "user.email=t@t.org", ... }, {
        cwd = root,
        text = true,
        env = { GIT_CONFIG_GLOBAL = "/dev/null", GIT_CONFIG_SYSTEM = "/dev/null" },
      })
      :wait()
    assert.equal(0, res.code, res.stderr)
    return res.stdout
  end
  local function commit(message)
    git("add", "-A")
    git("commit", "-q", "--no-verify", "-m", message)
  end
  local function write(name, lines)
    h.write(root .. "/" .. name, table.concat(lines, "\n") .. "\n")
  end
  local function wait(fn)
    assert(http.wait(fn), vim.inspect(notes))
  end
  local function noted(pattern)
    for _, msg in ipairs(notes) do
      if msg:find(pattern) then
        return true
      end
    end
  end
  --- Run a review to its end; returns the user message and the system prompt.
  local function run(cmd)
    local done
    require("slop.core.events").on("review", "Done", function(data)
      done = data.findings
    end, { once = true })
    vim.cmd(cmd or "Slop review")
    wait(function()
      return done
    end)
    local messages = vim.json.decode(srv.requests[#srv.requests].body).messages
    return messages[#messages].content, messages[1].content, done
  end
  local function has(text, part)
    assert.truthy(text:find(part, 1, true), ("missing: %s\n--- in:\n%s"):format(part, text))
  end
  local function listed()
    return vim.tbl_map(function(c)
      return ("%s:%d-%d %s %s"):format(vim.fs.basename(c.path), c.first, c.last, c.severity or "-", c.text)
    end, slop.review.list())
  end

  before_each(function()
    h.reset()
    vim.cmd("silent! %bwipeout!")
    vim.cmd("silent! cclose")
    vim.fn.setqflist({}, "f")
    notes, reply = {}, "No findings."
    vim.notify = function(msg)
      notes[#notes + 1] = msg
    end
    root = h.tmpdir("ai-review")
    git("init", "-q", "-b", "main")
    vim.cmd.cd(root)
    srv = http.start(function(_, res)
      if type(reply) == "function" then
        reply(res)
      else
        res.json(200, { choices = { { message = { content = reply } } } })
      end
    end)
    slop = require("slop")
    slop.setup({ ai = { api = { service = "openai", model = "test", url = srv.url, api_key = false, stream = false } } })
    h.source_plugin()
  end)
  after_each(function()
    if package.loaded["slop.services.ai.acp"] then
      require("slop.services.ai.acp").stop_all()
    end
    slop.setup({ ai = false })
    srv.stop()
  end)

  it("sends uncommitted changes and new files with line numbers, but no secrets, and touches no index", function()
    local before = {}
    for i = 1, 40 do
      before[i] = "line " .. i
    end
    write("a.txt", before)
    write("old name.txt", { "same", "same too", "and this", "and that" })
    write("gone.txt", { "x" })
    commit("First")
    before[12] = "changed 12"
    before[13] = "inserted\n" .. before[13]
    before[39] = "key = " .. token
    write("a.txt", before)
    git("mv", "old name.txt", "new name.txt")
    vim.fn.delete(root .. "/gone.txt")
    write("new.txt", { "brand", "new" })
    write(".env", { "PASSWORD=hunter2" })
    write("package-lock.json", { "{", "}" })
    write("ignored.log", { "noise" })
    write(".gitignore", { "*.log" })
    write("AGENTS.md", { "Use tabs." })
    local status = git("status", "--porcelain")
    local text, system = run()
    has(text, "File: a.txt\n     4   line 4\n")
    has(text, "    11   line 11\n       - line 12\n    12 + changed 12\n    13 + inserted\n    14   line 13\n")
    has(text, "\n   ...\n") -- between two hunks
    local shown = require("slop.modules.review.run").shown(git("diff", "-U8", "--", "a.txt"))["a.txt"]
    assert.equal("line 20", shown[21])
    assert.is_nil(shown[22]) -- first line in the gap between the hunks
    has(text, "    40 + key = <redacted>\n    41   line 40\n")
    has(text, "File: gone.txt\n(deleted file)\n       - x")
    has(text, "File: new name.txt\n(renamed from old name.txt)")
    has(text, "File: new.txt\n(new file)\n     1 + brand\n     2 + new")
    has(text, "File: .env\n([slop: diff of .env omitted])")
    has(text, "File: package-lock.json\n([slop: diff omitted (generated or lock file): +2 -0 lines])")
    for _, absent in ipairs({ "ghp_", "hunter2", "noise" }) do
      assert.falsy(text:find(absent, 1, true), absent)
    end
    has(system, "path:line: severity:")
    has(system, '<project_rules path="AGENTS.md">\nUse tabs.')
    assert.equal(status, git("status", "--porcelain"))
    assert.equal("slop: review: reviewing 8 files against the last commit…", notes[1])
    assert.equal("slop: review: no findings", notes[2])
    assert.equal(0, #vim.fn.getqflist())
  end)

  it("counts empty context even when Git normally omits its space prefix", function()
    git("config", "diff.suppressBlankEmpty", "true")
    write("a.txt", { "start", "", "old", "", "end", "" })
    commit("First")
    write("a.txt", { "start", "", "new", "", "end", "" })
    local text = run()
    has(text, "     2   \n       - old\n     3 + new\n     4   \n     5   end\n     6   ")
  end)

  it("anchors findings to the reviewed lines when the file shrinks during a request", function()
    write("a.txt", { "one", "two", "three", "four", "five" })
    write("b.txt", { "one", "two", "three" })
    vim.cmd.edit(root .. "/a.txt")
    reply = function(res)
      api.nvim_buf_set_lines(0, 0, 2, false, {})
      vim.cmd("silent write")
      write("b.txt", { "two", "three" })
      local text = "a.txt:4-5: warning: last two\nb.txt:3: info: last one"
      res.json(200, { choices = { { message = { content = text } } } })
    end
    run()
    assert.same({ "a.txt:2-3 warning last two", "b.txt:2-2 info last one" }, listed())
  end)

  it("turns findings into comments and quickfix items, in place of those of the last review", function()
    write("a.lua", { "local a = 1", "", "return a" })
    commit("First")
    write("a.lua", { "local a = 1", "local b = a.x", "", "return b" })
    write("sub/b.lua", { "return nil" })
    vim.cmd.edit(root .. "/a.lua")
    api.nvim_buf_set_lines(0, 0, 0, false, { "-- not saved" })
    vim.cmd("5Slop review comment my own")
    reply = table.concat({
      "a.lua:2: error: a is a number, a.x fails",
      "sub/b.lua:1: info: returns nothing",
      "nowhere.lua:7: warning: no such file",
    }, "\n")
    local win = api.nvim_get_current_win()
    local _, _, count = run()
    assert.equal(3, count)
    assert.truthy(noted("1 unsaved buffer"))
    assert.equal("slop: review: 1 error, 1 warning, 1 info", notes[#notes])
    assert.same({
      "a.lua:3-3 error a is a number, a.x fails", -- its line in the buffer
      "a.lua:5-5 - my own",
      "b.lua:1-1 info returns nothing",
    }, listed())
    assert.equal(win, api.nvim_get_current_win())
    local list = vim.fn.getqflist({ title = 0, items = 0, winid = 0 })
    assert.equal("Slop Review", list.title)
    assert.not_equal(0, list.winid)
    assert.same(
      { { 3, "E" }, { 1, "I" }, { 0, "" } },
      vim.tbl_map(function(item)
        return { item.lnum, item.type }
      end, list.items)
    )
    assert.equal("nowhere.lua:7: no such file", list.items[3].text)
    -- the file of a finding shows it as soon as it is open
    vim.cmd.edit(root .. "/sub/b.lua")
    local ns = require("slop.core.util").ns("review")
    local mark = api.nvim_buf_get_extmarks(0, ns, 0, -1, { details = true, type = "virt_text" })[1]
    assert.same({ { "  ● returns nothing", "SlopReviewInfo" } }, mark[4].virt_text)

    reply = "a.lua:4: warning: b is nil then"
    run()
    assert.same({ "a.lua:5-5 - my own", "a.lua:5-5 warning b is nil then" }, listed())
  end)

  it("compares with the point where the branch left another one", function()
    write("a.txt", { "one" })
    commit("First")
    git("checkout", "-q", "-b", "topic")
    write("a.txt", { "one", "two" })
    commit("Topic")
    git("checkout", "-q", "main")
    write("other.txt", { "main only" })
    commit("Main goes on")
    git("checkout", "-q", "topic")
    vim.cmd("Slop review")
    wait(function()
      return noted("nothing to review: no uncommitted changes %(:Slop review <branch>")
    end)
    local text = run("Slop review main")
    assert.equal("File: a.txt\n     1   one\n     2 + two", text)
    assert.same({ "main" }, vim.fn.getcompletion("Slop review ma", "cmdline"))
    for _, bad in ipairs({ "nope", "--output=x" }) do
      vim.cmd("Slop review " .. bad)
      wait(function()
        return noted("not a revision: " .. vim.pesc(bad))
      end)
    end
    assert.equal(0, vim.fn.filereadable("x"))
    assert.equal(1, #srv.requests)
  end)

  it("reviews a repository without commits, and needs one at all", function()
    write("a.txt", { "one" })
    has((run()), "File: a.txt\n(new file)\n     1 + one")
    root = h.tmpdir("sha256")
    git("init", "-q", "--object-format=sha256")
    vim.cmd.cd(root)
    write("a.txt", { "two" })
    has((run()), "File: a.txt\n(new file)\n     1 + two")
    vim.cmd.cd(h.tmpdir("no-repo"))
    vim.cmd("Slop review")
    assert.matches("needs a Git repository", notes[#notes])
  end)

  it("reads the forms in which models write findings, and shows a reply that has none", function()
    local parse = require("slop.modules.review.run").parse
    local function one(line)
      local f = parse(line)[1]
      return f and ("%s|%d-%d|%s|%s"):format(f.path, f.first, f.last, f.severity, f.text)
    end
    assert.equal("a/b.lua|12-12|error|breaks", one("a/b.lua:12: error: breaks"))
    assert.equal("a/b.lua|12-12|warning|breaks", one("- `a/b.lua:12`: **warning**: breaks"))
    assert.equal("a/b.lua|12-15|warning|breaks", one("1. **a/b.lua:12-15**: Warning: breaks"))
    assert.equal("a/b.lua|12-15|error|breaks", one("* a/b.lua:12–15: [critical] - breaks"))
    assert.equal("a/b.lua|12-15|warning|-1 is invalid", one("`a/b.lua:12–15` – warn:-1 is invalid"))
    assert.equal("a/b.lua|12-12|info|breaks: badly", one("./a/b.lua:12:5: nit: breaks: badly"))
    assert.equal("a/b.lua|12-12|info|this breaks", one("`a/b.lua`:12 - this breaks"))
    assert.equal("my file.lua|3-3|error|x", one("my file.lua:3: error: x"))
    assert.equal("a.lua|1-1|error|x\nand y", one("a.lua:1: error: x\n  and y\nThat is all."))
    assert.is_nil(one("No findings."))
    assert.is_nil(one("```"))
    assert.is_nil(one("The time is 12:30 now."))
    assert.is_nil(one("a.lua:12:"))
    assert.is_nil(one("a.lua:12: **warning:**"))

    write("a.txt", { "one" })
    reply = "I think it is mostly fine, but `one` is a strange word."
    run()
    assert.matches("no findings in the expected form", notes[#notes])
    local buf = require("slop.core.ui.scratch").find("review/reply")
    assert.same({ reply }, api.nvim_buf_get_lines(buf, 0, -1, false))
    assert.same({}, listed())
  end)

  it("keeps the findings of a reply that was cut off, and reports a failure", function()
    write("a.txt", { "one", "two" })
    slop.setup({ ai = { api = { service = "openai", model = "test", url = srv.url, api_key = false } } })
    reply = function(res)
      res.stream(200, {
        http.sse({ choices = { { delta = { content = "a.txt:1: error: first\na.txt" } } } }),
        http.sse({ choices = { { delta = { content = ":2: err" }, finish_reason = "length" } } }),
      }, { headers = { ["content-type"] = "text/event-stream" } })
    end
    run()
    assert.same({ "a.txt:1-1 error first" }, listed())
    assert.truthy(noted("incomplete: AI answer cut off"))
    reply = function(res)
      res.json(400, { error = { message = "bad model" } })
    end
    vim.cmd("Slop review")
    wait(function()
      return noted("failed: .*bad model")
    end)
    assert.same({ "a.txt:1-1 error first" }, listed()) -- what the last review found is still true
  end)

  it("does not send an empty review when even the file summaries are folded", function()
    write("a.txt", { ("line "):rep(200) })
    for _, limit in ipairs({ 1, 200 }) do
      notes = {}
      slop.setup({
        ai = { api = { service = "openai", model = "test", url = srv.url, api_key = false, stream = false } },
        review = { max_diff_chars = limit },
      })
      vim.cmd("Slop review")
      wait(function()
        return noted("increase review%.max_diff_chars") or #srv.requests > 0
      end)
      assert.equal(0, #srv.requests)
      assert.is_false(require("slop.modules.review.run").cancel())
    end
  end)

  it("shares the budget between files and says so", function()
    slop.setup({
      ai = { api = { service = "openai", model = "test", url = srv.url, api_key = false, stream = false } },
      review = { max_diff_chars = 4000, instructions = "Mind the gap." },
    })
    write("small.txt", { "one" })
    write("large.txt", vim.split(("some text\n"):rep(2000), "\n", { trimempty = true }))
    local text, system = run()
    assert.truthy(#text < 8000, #text)
    has(text, "File: small.txt\n(new file)\n     1 + one")
    has(text, "[slop: diff truncated: +2000 -0 lines in this file]")
    has(system, "\n\nMind the gap.")
    assert.matches("reviewing 2 files %(1 not completely, see review.max_diff_chars%) against", notes[1])
  end)

  it("waits for as long as something comes in", function()
    write("a.txt", { "one", "two" })
    local setup = { api = { service = "openai", model = "test", url = srv.url, api_key = false } }
    slop.setup({ ai = setup, review = { timeout = 400 } })
    local function delta(content)
      return http.sse({ choices = { { delta = { content = content } } } })
    end
    reply = function(res)
      local chunks =
        { delta("a.txt:1: "), delta("error: "), delta("slow\na.txt:2: "), delta("error: too"), http.sse("[DONE]") }
      res.stream(200, chunks, { delay = 150, headers = { ["content-type"] = "text/event-stream" } })
    end
    run()
    assert.same({ "a.txt:1-1 error slow", "a.txt:2-2 error too" }, listed())
    -- the lines that were complete are kept when nothing more comes
    reply = function(res)
      res.stream(200, { delta("a.txt:2: error: kept\na.txt:1: err") }, { hang = true })
    end
    run()
    assert.same({ "a.txt:2-2 error kept" }, listed())
    assert.truthy(noted("incomplete: .*timed out"), vim.inspect(notes))

    -- an agent may look around meanwhile
    local agent, log = agents.agent({
      default_turn = {
        { chunk = "Let me check." },
        { sleep = 250 },
        { tool = { toolCallId = "1", kind = "search", title = "Search" } },
        { sleep = 250 },
        { chunk = "a.txt:1: error: slow agent" },
      },
    })
    slop.setup({ ai = { acp = agent }, review = { timeout = 400 } })
    local done
    require("slop.core.events").on("review", "Done", function()
      done = true
    end, { once = true })
    vim.cmd("Slop review")
    wait(function()
      return done
    end)
    assert.same({ "a.txt:1-1 error slow agent" }, listed())
    has(log.received("session/prompt")[1].params.prompt[1].text, "Only inspect this project.")
  end)

  it("asks an agent, with the rules that it does not read by itself", function()
    write("a.txt", { "one" })
    write(".gitignore", { "*.md" })
    write(".nvim/rules.md", { "House rules." })
    write("AGENTS.md", { "Use tabs." })
    write("CLAUDE.md", { "Use tabs." })
    local function rules(name, config)
      local agent, log = agents.agent({
        init = { protocolVersion = 1, agentInfo = { name = name, version = "1" } },
        default_turn = { { chunk = "a.txt:1: error: " }, { chunk = "said by " .. name } },
      })
      slop.setup({ ai = { acp = vim.tbl_extend("force", agent, config or {}) } })
      local done
      require("slop.core.events").on("review", "Done", function(data)
        done = data.findings
      end, { once = true })
      vim.cmd("Slop review")
      wait(function()
        return done
      end)
      assert.same({ "a.txt:1-1 error said by " .. name }, listed())
      local prompt = log.received("session/prompt")[1].params.prompt[1].text
      has(prompt, "You review changes")
      has(prompt, "File: a.txt\n(new file)\n     1 + one")
      require("slop.services.ai.acp").stop_all()
      local out = {}
      for path in prompt:gmatch('<project_rules path="([^"]+)">') do
        out[#out + 1] = path
      end
      return out
    end
    assert.same({ ".nvim/rules.md" }, rules("OpenCode"))
    assert.same({ ".nvim/rules.md", "AGENTS.md" }, rules("other"))
    assert.same({ ".nvim/rules.md", "AGENTS.md" }, rules("OpenCode", { reads_rules = false }))
    assert.equal(0, #srv.requests)

    slop.setup({ ai = { acp = { cmd = { "slop-no-such-agent" } } } })
    vim.cmd("Slop review")
    wait(function()
      return noted("review: failed: .*slop%-no%-such%-agent")
    end)
  end)

  it("can be cancelled, and needs a provider", function()
    write("a.txt", { "one" })
    reply = function(res)
      res.hang()
    end
    vim.cmd("Slop review")
    wait(function()
      return #srv.requests == 1
    end)
    vim.cmd("Slop review cancel")
    assert.equal("slop: review: cancelled", notes[#notes])
    vim.cmd("Slop review cancel")
    assert.matches("no review is running", notes[#notes])
    vim.cmd("Slop review")
    vim.cmd("Slop review cancel") -- while git runs
    vim.wait(200)
    assert.equal(1, #srv.requests)
    slop.setup({})
    vim.cmd("Slop review")
    assert.matches(":Slop health", notes[#notes])
    slop.setup({ ai = { api = { service = "openai", modle = "test", api_key = false } } })
    vim.cmd("Slop review")
    assert.matches("invalid AI configuration", notes[#notes])
  end)
end)
