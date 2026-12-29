local h = require("helpers")
local api = vim.api
local http = require("services.ai.mock_server")

describe("ask history", function()
  local root, srv, notes, answers, changes
  local token = "ghp_" .. ("x"):rep(36)

  local function git(...)
    local res = vim
      .system({ "git", "-c", "user.name=Somebody", "-c", "user.email=some@body.org", ... }, {
        cwd = root,
        text = true,
        env = { GIT_CONFIG_GLOBAL = "/dev/null", GIT_CONFIG_SYSTEM = "/dev/null" },
      })
      :wait()
    assert.equal(0, res.code, res.stderr)
    return vim.trim(res.stdout)
  end
  --- Commit the work tree; returns the abbreviated hash.
  local function commit(message, date)
    git("add", "-A")
    git("commit", "-q", "--no-verify", "--date=" .. (date or "2026-01-01") .. "T12:00:00Z", "-m", message)
    return git("rev-parse", "--short", "HEAD")
  end
  --- Write lines and commit them.
  local function version(name, lines, message, date)
    h.write(root .. "/" .. name, table.concat(lines, "\n") .. "\n")
    return commit(message, date)
  end
  local function displayed(name)
    local buf = require("slop.core.ui.scratch").find(name or "ask")
    return buf and table.concat(api.nvim_buf_get_lines(buf, 0, -1, false), "\n") or ""
  end
  local function body(i)
    return vim.json.decode(srv.requests[i or #srv.requests].body)
  end
  local function sent(i)
    local messages = body(i).messages
    return messages[#messages].content, messages[1].content
  end
  local function wait(fn)
    assert(http.wait(fn), displayed() .. "\n" .. vim.inspect(notes))
  end
  --- Ask, and return the last message and the system prompt of the request.
  local function ask(cmd)
    local n, answered = #srv.requests, #answers == 0 and "An answer." or answers[1]
    if type(cmd) == "function" then
      cmd()
    else
      vim.cmd(cmd)
    end
    wait(function()
      return #srv.requests > n and displayed():find(answered, 1, true)
    end)
    return sent()
  end
  --- What the module would send for lines of the current buffer.
  local function collect(first, last)
    local text, err, done
    local buf = api.nvim_get_current_buf()
    local job = { buf = buf, path = api.nvim_buf_get_name(buf), linewise = true }
    job.effective = require("slop.core.secrets").effective_path(buf)
    changes.collect(job, { first - 1, 0, last - 1, 0 }, function(t, e)
      text, err, done = t, e, true
    end)
    assert(http.wait(function()
      return done
    end))
    return text, err
  end
  local function has(text, part)
    assert.truthy(text:find(part, 1, true), ("missing: %s\n--- in:\n%s"):format(part, text))
  end
  local function lacks(text, part)
    assert.falsy(text:find(part, 1, true), ("unexpected: %s\n--- in:\n%s"):format(part, text))
  end

  before_each(function()
    h.reset()
    vim.cmd("silent! %bwipeout!")
    vim.g.mapleader = " "
    notes, answers = {}, {}
    vim.notify = function(msg)
      notes[#notes + 1] = msg
    end
    root = h.tmpdir("history")
    git("init", "-q")
    vim.cmd.cd(root)
    srv = http.start(function(_, res)
      res.json(200, { choices = { { message = { content = table.remove(answers, 1) or "An answer." } } } })
    end)
    h.source_plugin()
    require("slop").setup({
      ai = { api = { service = "openai", model = "test", url = srv.url, api_key = false } },
      complete = false,
    })
    changes = require("slop.modules.ask.changes")
  end)
  after_each(function()
    require("slop").setup({ ai = false })
    srv.stop()
  end)

  it("finds the committed lines that a range of the buffer comes from", function()
    local old = { "a", "b", "c", "d", "e", "f" }
    local function map(new, first, last)
      local function text(l)
        return table.concat(l, "\n") .. "\n"
      end
      local from, to = changes.old_range(vim.text.diff(text(old), text(new), { result_type = "indices" }), first, last)
      return from and from .. "-" .. to
    end
    assert.equal("2-4", map(old, 2, 4))
    local above = { "x", "y", "a", "b", "c", "d", "e", "f" }
    assert.equal("2-4", map(above, 4, 6))
    assert.equal("1-4", map(above, 2, 6)) -- starts in the new lines
    assert.is_nil(map(above, 1, 2))
    assert.equal("1-6", map({ "a", "b", "x", "y", "c", "d", "e", "f" }, 1, 8))
    assert.equal("2-2", map({ "a", "b", "x", "y", "c", "d", "e", "f" }, 2, 4))
    assert.is_nil(map({ "a", "b", "x", "y", "c", "d", "e", "f" }, 3, 4))
    assert.equal("3-4", map({ "a", "b", "x", "e", "f" }, 3, 3)) -- replaced: what was there
    assert.equal("2-5", map({ "a", "b", "e", "f" }, 2, 3)) -- deleted in between
    assert.equal("5-6", map({ "a", "b", "e", "f" }, 3, 4)) -- deleted just above
    assert.equal("1-2", map({ "a", "b", "e", "f" }, 1, 2)) -- deleted just below
    assert.equal("5-5", map({ "a", "b", "X", "Y", "Z", "e", "f" }, 6, 6))
    assert.equal("4-6", map({ "d", "e", "f" }, 1, 3))
  end)

  it("explains a Visual selection from its commits and uncommitted edits, and opens a cited commit", function()
    local one = version("old.lua", { "local top", "", "local function wait()", "  return 1", "end" }, "Add wait")
    git("mv", "old.lua", "new.lua")
    local two = version(
      "new.lua",
      { "local top", "", "local function wait()", "  return 2", "end", "", "local other = 1" },
      "Wait longer\n\nOne second was too short.\n\nReviewed-by: Some One <some@one.org>\nChange-Id: I123",
      "2026-02-03"
    )
    version(
      "new.lua",
      { "local top", "", "local function wait()", "  return 2", "end", "", "local other = 2" },
      "Something else"
    )
    vim.cmd.edit("new.lua")
    api.nvim_buf_set_lines(0, 0, 0, false, { "-- not saved", "-- yet" })
    api.nvim_buf_set_lines(0, 5, 6, false, { "  return 3" })
    api.nvim_win_set_cursor(0, { 5, 0 })
    answers =
      { ("It waited 1 second first, then 2 (`%s`, 2026-02-03). See `new.lua:6:3`.\nNot `abcdef1`."):format(two) }
    local prompt, system = ask(function()
      h.feed("Vjj<Space>ah")
    end)
    assert.equal(1, #srv.requests)
    has(prompt, "Question: How did this code change over time, and why?")
    has(prompt, "Selection: new.lua:5:1\nlocal function wait()\n  return 3\nend")
    has(prompt, "Uncommitted changes to the selected lines:\n local function wait()\n-  return 2\n+  return 3\n end\n")
    has(
      prompt,
      ("commit %s (2026-02-03): Wait longer\n\nOne second was too short.\n\n local function wait()\n"):format(two)
    )
    has(prompt, "-  return 1\n+  return 2\n")
    has(
      prompt,
      ("commit %s (2026-01-01): Add wait\n\n[the file was called old.lua]\n[this commit added the file]\n"):format(one)
    )
    has(prompt, "+local function wait()\n+  return 1\n+end")
    assert.truthy(prompt:find("commit " .. two, 1, true) < prompt:find("commit " .. one, 1, true))
    for _, private in ipairs({ "Something else", "Reviewed", "@", "Somebody", "Change-Id", "Project search" }) do
      lacks(prompt, private)
    end
    has(system, "how the selected code changed over time")

    -- the hash is a reference, an unknown one is not
    h.feed("gg0]r")
    assert.same({ 1, 35 }, api.nvim_win_get_cursor(0))
    h.feed("]r]r")
    assert.same({ 1, 35 }, api.nvim_win_get_cursor(0), "after the last one comes the first one")
    local split = api.nvim_get_current_win()
    h.feed("<CR>")
    wait(function()
      return displayed("ask/commit") ~= ""
    end)
    local shown = displayed("ask/commit")
    has(shown, "commit " .. git("rev-parse", two))
    has(shown, "One second was too short.")
    has(shown, "-  return 1\n+  return 2")
    lacks(shown, "local other")
    h.feed("q")
    assert.equal(split, api.nvim_get_current_win())
    h.feed("gq")
    assert.equal(1, #vim.fn.getqflist())
    assert.equal(6, vim.fn.getqflist()[1].lnum)
  end)

  it("takes a range and a question, and the current line without a selection", function()
    version("a.lua", { "one", "two", "three" }, "First")
    version("a.lua", { "one", "2", "three" }, "Digit")
    version("a.lua", { "one", "2", "3" }, "Another digit")
    vim.cmd.edit("a.lua")
    local prompt = ask("1,2Slop ask history Why a digit?")
    has(prompt, "Question: Why a digit?")
    has(prompt, "Uncommitted changes: none in the selected lines.")
    has(prompt, "): Digit")
    lacks(prompt, "Another digit")
    vim.cmd("Slop ask cancel")
    vim.cmd.buffer("a.lua")
    api.nvim_win_set_cursor(0, { 3, 0 })
    prompt = ask(function()
      h.feed("<Space>ah")
    end)
    has(prompt, "Selection: a.lua:3:1\n3")
    has(prompt, "Another digit")
    lacks(prompt, "): Digit")
    vim.cmd.buffer("a.lua")
    prompt = ask(function()
      require("slop").ask.history(nil, { 2, 2 })
    end)
    has(prompt, "Selection: a.lua:2:1\n2")
  end)

  it("stops an exclusive selection at the line break and preserves trailing whitespace changes", function()
    version("a.txt", { "one", "two" }, "First")
    version("a.txt", { "one  ", "two" }, "Add spaces")
    version("a.txt", { "one  ", "three" }, "Change next line")
    vim.cmd.edit("a.txt")
    local prompt = ask(function()
      local old = vim.o.selection
      vim.o.selection = "exclusive"
      h.feed("gg0vj0<leader>ah")
      vim.o.selection = old
    end)
    lacks(prompt, "Change next line")
    has(prompt, "-one\n+one  \n")
  end)

  it("treats text added to an empty committed file as new lines", function()
    h.write(root .. "/a.txt", "")
    commit("Empty file")
    vim.cmd.edit("a.txt")
    api.nvim_buf_set_lines(0, 0, -1, false, { "new" })
    local text, err = collect(1, 1)
    assert.is_nil(text)
    has(err, "not committed yet")
  end)

  it("uses the literal filename for history even when it contains an environment variable", function()
    version("$HOME.txt", { "literal" }, "Add literal")
    vim.cmd.edit({ args = { root .. "/$HOME.txt" }, magic = { file = false } })
    local text, err = collect(1, 1)
    assert.is_nil(err)
    has(text, "Uncommitted changes: none")
    has(text, "+literal")
  end)

  it("reads the history again for a follow-up and searches the project then", function()
    version("a.lua", { "local limit = 1", "return limit" }, "Add a limit")
    version("a.lua", { "local limit = 2", "return limit" }, "Raise the limit")
    vim.cmd.edit("a.lua")
    ask("1Slop ask history")
    api.nvim_buf_set_lines(vim.fn.bufnr("a.lua"), 0, 1, false, { "local limit = 3" })
    local prompt, system = ask("Slop ask followup Who uses the limit?")
    has(prompt, "Question: Who uses the limit?")
    has(prompt, "-local limit = 2\n+local limit = 3")
    has(prompt, "Raise the limit")
    has(prompt, "Project search:\na.lua:1:")
    has(system, "how the selected code changed over time")
    assert.equal(4, #body().messages)
    -- without the selection the conversation goes on, without a history that nobody can look up
    api.nvim_buf_set_lines(vim.fn.bufnr("a.lua"), 0, 1, false, {})
    vim.cmd("Slop ask followup Who else?")
    assert.matches("selection is no longer available", notes[#notes])
    prompt, system = ask("Slop ask followup Who else?")
    lacks(prompt, "Raise the limit")
    lacks(system, "how the selected code changed over time")
  end)

  it("previews the request with a bang and sends exactly that", function()
    version("a.lua", { "local a = 1" }, "Add a")
    vim.cmd.edit("a.lua")
    vim.cmd("1Slop! ask history")
    wait(function()
      return displayed("ask/preview"):find("Commits that changed", 1, true)
    end)
    has(displayed("ask/preview"), "): Add a")
    assert.equal(0, #srv.requests)
    local prompt = ask(function()
      h.feed("<CR>")
    end)
    has(prompt, "+local a = 1")
    -- a commit made after the preview is not in it
    vim.cmd.buffer("a.lua")
    vim.cmd("1Slop! ask history")
    wait(function()
      return displayed("ask/preview"):find("Commits that changed", 1, true)
    end)
    version("a.lua", { "local a = 2" }, "Change a")
    h.feed("<CR>")
    wait(function()
      return (notes[#notes] or ""):find("Project context changed", 1, true)
    end)
    assert.equal(1, #srv.requests)
  end)

  it("says why there is no history and sends nothing", function()
    local function refused(cmd, message)
      local n = #notes
      vim.cmd(cmd)
      wait(function()
        return #notes > n
      end)
      has(notes[#notes], message)
    end
    h.write(root .. "/a.lua", "one\n")
    vim.cmd.edit("a.lua")
    refused("Slop ask history", "no commits yet")
    version("b.lua", { "one" }, "First")
    git("rm", "-q", "--cached", "a.lua")
    git("commit", "-q", "-m", "Forget a")
    vim.cmd.buffer("a.lua")
    refused("Slop ask history", "not in the last commit")
    vim.cmd.edit("b.lua")
    api.nvim_buf_set_lines(0, 1, 1, false, { "two" })
    refused("2Slop ask history", "not committed yet")
    has(displayed(), "The selected lines are not committed yet, so they have no history.")
    refused("Slop ask history", "Select code in a file") -- in the answer split
    vim.cmd("enew")
    refused("Slop ask history", "needs a file in a Git repository")
    local loose = h.tmpdir("loose") .. "/x.lua"
    h.write(loose, "x\n")
    vim.cmd.edit(loose)
    refused("Slop ask history", "needs a file in a Git repository")
    assert.equal(0, #srv.requests)
  end)

  it("redacts old versions and messages, and leaves out what a blocked file held", function()
    local function settings(line)
      return { "local M = {}", line, "M.first = 1", "M.second = 2", "M.third = 3", "return M" }
    end
    version(".env", settings("secret_of_the_env = 2"), "Add settings")
    git("mv", ".env", "settings.lua")
    version("settings.lua", settings("public = 2"), "Rename, it has " .. token .. " no more")
    version("settings.lua", settings("key = '" .. token .. "'"), "Oops")
    version("settings.lua", settings("key = os.getenv()"), "Fix, ask me@some.org")
    vim.cmd.edit("settings.lua")
    api.nvim_buf_set_lines(0, 1, 2, false, { "key = '" .. token .. "'" })
    local text = collect(2, 2)
    lacks(text, "ghp_")
    lacks(text, "secret_of_the_env")
    lacks(text, "@")
    has(text, "Rename, it has <redacted> no more")
    has(text, "[slop: diff of .env omitted]")
    has(text, "Fix, ask [email]")
    has(text, "-key = os.getenv()\n+key = '<redacted>'")
  end)

  it("hides a private key whose markers are outside the selection, in commits and in edits", function()
    local function pem(line)
      local out = { "text", "-----BEGIN RSA PRIVATE KEY-----" }
      for i = 1, 6 do
        out[#out + 1] = (i == 3 and line or "MIIEpAIBAAKCAQEA" .. i):rep(3)
      end
      return vim.list_extend(out, { "-----END RSA PRIVATE KEY-----" })
    end
    version("key.txt", pem("c2hvcnQgbGluZSBvbmU1"), "Add")
    version("key.txt", pem("c2hvcnQgbGluZSB0d28y"), "Change")
    vim.cmd.edit("key.txt")
    api.nvim_buf_set_lines(0, 4, 5, false, { ("dGhlIHRoaXJkIG9uZTEy"):rep(3) })
    local text = collect(5, 5)
    has(text, "Uncommitted changes to the selected lines:\n")
    for _, part in ipairs({ "c2hvcnQ", "dGhlIHR", "MIIEpA" }) do
      lacks(text, part)
    end
  end)

  it("compares text, not encodings or line breaks", function()
    local function write(bytes)
      local f = assert(io.open(root .. "/legacy.c", "wb"))
      f:write(bytes)
      f:close()
    end
    write("// gr\252\223e\r\nint a = 1;\r\n")
    commit("Gr\195\188\195\159e")
    write("// gr\252\223e\r\nint a = 2;\r\n")
    commit("Two")
    vim.cmd("edit ++enc=latin1 ++ff=dos legacy.c")
    local text = collect(1, 2)
    has(text, "Uncommitted changes: none")
    has(text, "-int a = 1;\n+int a = 2;")
    assert.equal(text, require("slop.core.util").utf8(text))
  end)

  it("keeps the first commit and the newest within the budget, and shortens the rest", function()
    local out, last = {}, 160
    local function data(s)
      return ("data %d\n%s\n"):format(#s, s)
    end
    for i = 1, last do
      local lines = {}
      for k = 1, 40 do
        lines[k] = k == 20 and ("value = %d -- %s"):format(i, ("x"):rep(600)) or "line " .. k
      end
      out[#out + 1] = ("commit refs/heads/many\ncommitter T <t@t.org> %d +0000\n"):format(1700000000 + i * 86400)
        .. data("Change number " .. i)
        .. "M 100644 inline many.txt\n"
        .. data(table.concat(lines, "\n") .. "\n")
    end
    local res = vim.system({ "git", "fast-import", "--quiet" }, { cwd = root, stdin = table.concat(out) }):wait()
    assert.equal(0, res.code, res.stderr)
    git("checkout", "-q", "many")
    vim.cmd.edit("many.txt")
    local text = collect(1, 40)
    assert.truthy(#text < 30000, #text)
    has(text, "): Change number 160\n\n[16 unchanged lines]\n line 17\n line 18\n line 19\n-value = 159 --")
    has(text, "): Change number 1\n\n[this commit added the file]\n+line 1\n")
    assert.matches("%): Change number 1%d%d %[diff not shown%]\n\ncommit", text)
    local missing = assert(tonumber(text:match("%[(%d+) commits not listed%]")))
    assert.equal(last, missing + select(2, text:gsub("\ncommit %x+ %(", "")))
    lacks(text, "older commits")

    -- one large change is cut at a line
    version("big.txt", vim.split(("some line of text\n"):rep(900), "\n", { trimempty = true }), "Large")
    vim.cmd.edit("big.txt")
    text = collect(1, 900)
    assert.truthy(#text < 7000, #text)
    has(text, "+some line of text\n[diff cut: +900 -0 lines in total]")
  end)

  it("uses what a slow git had printed, and says so for a shallow clone", function()
    version("a.lua", { "a = 1" }, "One")
    version("a.lua", { "a = 2" }, "Two")
    version("a.lua", { "a = 3" }, "Three")
    vim.cmd.edit("a.lua")
    local core = require("slop.core.git")
    local run = core.run
    local cut
    core.run = function(args, opts, cb)
      return run(args, opts, function(res)
        if args[1] == "log" then
          res = { code = 124, stdout = res.stdout:sub(1, cut), stderr = "" }
        end
        cb(res)
      end)
    end
    cut = -10
    local text, err = collect(1, 1)
    has(text, "Three")
    has(text, "Two")
    lacks(text, "One")
    has(text, "[There are older commits. The last one above did not add the code.]")
    cut = 0
    text, err = collect(1, 1)
    assert.is_nil(text)
    assert.equal("Git could not read the history: it took too long", err)
    core.run = run

    local clone = h.tmpdir("clone")
    git("clone", "-q", "--depth", "2", "file://" .. root, clone .. "/c")
    vim.cmd.edit(clone .. "/c/a.lua")
    text = collect(1, 1)
    has(text, "Three")
    has(text, "shallow clone: older commits may be missing")
  end)

  it("stops git when the question is cancelled", function()
    version("a.lua", { "a = 1" }, "One")
    vim.cmd.edit("a.lua")
    local core = require("slop.core.git")
    local run, killed, finish = core.run, 0, nil
    core.run = function(_, _, cb)
      finish = cb
      return {
        kill = function()
          killed = killed + 1
        end,
      }
    end
    vim.cmd("Slop ask history")
    has(displayed(), "Reading the history of these lines…")
    vim.cmd("Slop ask cancel")
    assert.equal(1, killed)
    finish({ code = 0, stdout = "false\n1234567\n", stderr = "" })
    core.run = run
    has(displayed(), "Question cancelled.")
    assert.equal(0, #srv.requests)
  end)

  it("stops when the source is wiped while Git is reading it", function()
    version("a.lua", { "a = 1" }, "One")
    vim.cmd.edit("a.lua")
    local src = api.nvim_get_current_buf()
    vim.cmd("Slop ask history")
    api.nvim_buf_delete(src, { force = true })
    wait(function()
      return displayed():find("original buffer is gone", 1, true)
    end)
    assert.equal(0, #srv.requests)
  end)
end)
