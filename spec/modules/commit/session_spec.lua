local h = require("helpers")

vim.env.GIT_CONFIG_GLOBAL = "/dev/null" -- isolate from the user's git config (hooks, templates, verbose)
vim.env.GIT_CONFIG_NOSYSTEM = "1"

local function sh(dir, args, env)
  local cmd = { "git" }
  vim.list_extend(cmd, args)
  local res = vim.system(cmd, { cwd = dir, env = env, text = true }):wait(10000)
  assert(res.code == 0, table.concat(args, " ") .. ": " .. tostring(res.stderr))
  return res.stdout
end

local function repo()
  local dir = h.tmpdir("repo")
  sh(dir, { "init", "-q", "-b", "main" })
  sh(dir, { "config", "user.email", "me@example.com" })
  sh(dir, { "config", "user.name", "Me" })
  sh(dir, { "config", "commit.gpgsign", "false" })
  h.write(dir .. "/a.txt", "one\n")
  sh(dir, { "add", "a.txt" })
  sh(dir, { "commit", "-q", "-m", "feat(core): first commit" })
  return dir
end

local TEMPLATE = {
  "",
  "# Please enter the commit message for your changes. Lines starting",
  "# with '#' will be ignored, and an empty message aborts the commit.",
  "#",
  "# On branch main",
}

--- Fake services.ai.chat: records requests; the test drives the stream.
local function fake_ai()
  local ai = require("slop.services.ai")
  local calls = {}
  ai.chat = function(req)
    local call = { req = req, cancelled = false, text = "" }
    call.handle = {
      cancel = function()
        call.cancelled = true
      end,
      is_active = function()
        return not call.cancelled
      end,
    }
    function call.chunk(delta)
      call.text = call.text .. delta
      req.on_chunk(delta, call.text)
    end
    function call.done(text, err)
      req.on_done(text or call.text, err)
    end
    calls[#calls + 1] = call
    return call.handle
  end
  return calls
end

local function wait(fn, msg)
  assert(vim.wait(5000, fn, 5), msg or "timed out")
end

local function lines(buf)
  return vim.api.nvim_buf_get_lines(buf, 0, -1, false)
end

describe("commit module", function()
  local dir, calls, commit, ghost, real_chat

  local function open(content, name)
    local path = dir .. "/.git/" .. (name or "COMMIT_EDITMSG")
    h.write(path, table.concat(content or TEMPLATE, "\n") .. "\n")
    vim.cmd.edit(path)
    local buf = vim.api.nvim_get_current_buf()
    vim.bo[buf].filetype = "gitcommit"
    return buf
  end

  -- Git wrote the editor buffer, but this Neovim didn't inherit its environment (remote editor).
  local function detached_buffer(args, git_opts)
    local cmd = vim.list_extend({ "git" }, git_opts or {})
    cmd[#cmd + 1] = "commit"
    local proc = vim.system(vim.list_extend(cmd, args), {
      cwd = dir,
      env = { GIT_EDITOR = "false" },
    })
    local res = proc:wait(10000)
    assert.not_equal(0, res.code)
    local content = vim.fn.readfile(dir .. "/.git/COMMIT_EDITMSG")
    return open(content), table.concat(content, "\n")
  end

  before_each(function()
    h.reset()
    vim.env.GIT_INDEX_FILE = nil
    pcall(vim.cmd, "silent! %bwipeout!")
    dir = repo()
    vim.cmd.cd(dir)
    vim.g.slop = { ai = h.mock_api() }
    require("slop").setup({})
    real_chat = require("slop.services.ai").chat
    calls = fake_ai()
    commit = assert(require("slop.core.registry").load("commit"))
    ghost = require("slop.core.ui.ghost")
  end)

  it("generates on FileType gitcommit and streams ghost text at line 1", function()
    h.write(dir .. "/a.txt", "one\ntwo\n")
    sh(dir, { "add", "a.txt" })
    h.write(dir .. "/unstaged.txt", "not staged\n")
    local buf = open()
    wait(function()
      return #calls == 1
    end, "ai.chat was not called")
    local req = calls[1].req
    assert.equal("mock", req.provider.model)
    assert.is_true(req.stream)
    assert.equal(0.3, req.temperature)
    local user = req.messages[2].content
    assert.matches("Repository name: " .. vim.pesc(vim.fs.basename(dir)), user)
    assert.matches("Branch name: main", user)
    assert.matches("%- feat%(core%): first commit", user)
    assert.matches("%+two", user)
    assert.falsy(user:find("unstaged.txt", 1, true))
    assert.equal("streaming", commit.state(buf).status)

    calls[1].chunk("```text\nfeat: add")
    local g = ghost.get(buf)
    assert.not_nil(g)
    assert.equal(0, g.row)
    assert.equal(0, g.col)
    assert.same({ "feat: add" }, g.lines)
    calls[1].chunk(" two\n\nAdd the second line.\n```")
    calls[1].done()
    local st = commit.state(buf)
    assert.equal("done", st.status)
    assert.equal("index", st.source)
    assert.same({ { "feat: add two", "", "Add the second line." } }, st.variants)
    assert.same({ "feat: add two", "", "Add the second line." }, ghost.get(buf).lines)
    assert.equal("", lines(buf)[1], "nothing inserted before accept")

    local accepted
    require("slop.core.events").on("commit", "Accepted", function(data)
      accepted = data
    end)
    assert.is_true(commit.accept(buf))
    local l = lines(buf)
    assert.same({ "feat: add two", "", "Add the second line." }, { l[1], l[2], l[3] })
    assert.equal(TEMPLATE[2], l[4])
    assert.is_false(ghost.is_visible(buf))
    wait(function()
      return accepted ~= nil
    end)
    assert.equal(buf, accepted.buf)
    assert.equal("accepted", commit.state(buf).status)
  end)

  it("a late streamed completion cannot replace or accept a commit suggestion", function()
    h.write(dir .. "/a.txt", "staged\n")
    sh(dir, { "add", "a.txt" })
    local buf = open()
    wait(function()
      return #calls == 1
    end)
    local complete = require("slop").complete
    local fim, cancelled, accepted
    require("slop.services.ai").complete_fim = function(req)
      fim = req
      return {
        cancel = function()
          cancelled = true
        end,
      }
    end
    vim.keymap.set("i", "<F12>", function()
      complete.trigger()
      calls[1].done("feat: commit suggestion")
      fim.on_chunk("late", "late")
      fim.on_done({ "late" })
      accepted = complete.accept()
    end, { buf = buf })
    h.feed("i<F12><C-y><Esc>")
    assert.is_true(cancelled)
    assert.is_false(accepted)
    assert.equal("accepted", commit.state(buf).status)
    assert.equal("feat: commit suggestion", lines(buf)[1])
    assert.equal("idle", complete.status().state)
  end)

  it("does nothing automatically when the message area is not empty", function()
    sh(dir, { "commit", "-q", "--allow-empty", "-m", "chore: other" })
    local buf = open({ "fix: already written", "", "# comment" })
    vim.wait(200)
    assert.equal(0, #calls)
    assert.equal("idle", commit.state(buf).status)
  end)

  it("redacts secrets in the diff before it reaches ai.chat", function()
    h.write(dir .. "/.env", "API_KEY=supersecretvalue\n")
    h.write(dir .. "/key.txt", "-----BEGIN RSA PRIVATE KEY-----\nMIIEsecretbody\n-----END RSA PRIVATE KEY-----\n")
    h.write(dir .. "/ok.txt", "fine\n")
    sh(dir, { "add", "-f", ".env", "key.txt", "ok.txt" })
    open()
    wait(function()
      return #calls == 1
    end)
    local user = calls[1].req.messages[2].content
    assert.falsy(user:find("supersecretvalue", 1, true))
    assert.falsy(user:find("MIIEsecretbody", 1, true))
    assert.matches("%[slop: diff of %.env omitted%]", user)
    assert.matches("%+<redacted>", user)
    assert.matches("%+fine", user)
  end)

  it("absolute secrets.block globs apply to the repo-relative paths of the diff", function()
    require("slop").setup({ secrets = { block = { ".env*", dir .. "/private/**" } } })
    h.write(dir .. "/private/notes.txt", "PRIVATE_NOTE=dontsendme\n")
    h.write(dir .. "/ok.txt", "fine\n")
    sh(dir, { "add", "-f", "private/notes.txt", "ok.txt" })
    open()
    wait(function()
      return #calls == 1
    end)
    local user = calls[1].req.messages[2].content
    assert.falsy(user:find("dontsendme", 1, true), user)
    assert.matches("%[slop: diff of private/notes%.txt omitted%]", user)
    assert.matches("%+fine", user)
  end)

  it("refreshes the redacted diff after changing block globs and registering a new rule", function()
    require("slop").setup({ cloak = false })
    h.write(dir .. "/a.txt", "internal value\n")
    h.write(dir .. "/b.txt", "second value\n")
    sh(dir, { "add", "a.txt", "b.txt" })
    local buf = open()
    wait(function()
      return #calls == 1
    end)
    assert.matches("internal value", calls[1].req.messages[2].content)
    calls[1].done("first")
    require("slop").setup({ cloak = false, secrets = { block = { "a.txt" } } })
    assert.is_true(commit.regenerate(buf))
    wait(function()
      return #calls == 2
    end)
    local msg = calls[2].req.messages[2].content
    assert.falsy(msg:find("internal value", 1, true))
    assert.matches("second value", msg)
    calls[2].done("second")
    require("slop.core.secrets").register({ name = "more", block = { "b.txt" } })
    assert.is_true(commit.regenerate(buf))
    wait(function()
      return #calls == 3
    end)
    assert.falsy(calls[3].req.messages[2].content:find("second value", 1, true))
    calls[3].done("third")
  end)

  it("does not reattach after disable with a FileType callback still queued", function()
    h.write(dir .. "/a.txt", "staged\n")
    sh(dir, { "add", "a.txt" })
    local buf = open()
    require("slop.core.registry").disable("commit")
    local flushed = false
    vim.schedule(function()
      flushed = true
    end)
    wait(function()
      return flushed
    end)
    assert.is_nil(commit.state(buf))
    assert.equal(0, #calls)
  end)

  it("discards a stale result when the user typed a message meanwhile", function()
    h.write(dir .. "/a.txt", "x\n")
    sh(dir, { "add", "a.txt" })
    local buf = open()
    wait(function()
      return #calls == 1
    end)
    calls[1].chunk("```text\nfeat: partial")
    assert.is_true(commit.is_visible(buf))
    vim.api.nvim_buf_set_lines(buf, 0, 1, false, { "my own message" })
    vim.api.nvim_exec_autocmds("TextChanged", { buffer = buf })
    assert.is_true(calls[1].cancelled)
    assert.is_false(ghost.is_visible(buf))
    calls[1].done("```text\nfeat: late\n```")
    assert.is_false(ghost.is_visible(buf))
    assert.equal("my own message", lines(buf)[1])
    assert.equal("stale", commit.state(buf).status)
  end)

  it("regenerates variants with a rising temperature and cycles them with next/prev", function()
    h.write(dir .. "/a.txt", "y\n")
    sh(dir, { "add", "a.txt" })
    local buf = open()
    wait(function()
      return #calls == 1
    end)
    calls[1].done("```text\nfeat: one\n```")
    assert.is_true(commit.regenerate(buf))
    assert.equal(2, #calls, "regenerate reuses the gathered context")
    assert.equal(0.6, calls[2].req.temperature)
    calls[2].done("```text\nfeat: two\n```")
    assert.same({ "feat: two" }, ghost.get(buf).lines)
    assert.same({ 2, 2 }, ghost.get(buf).counter)
    assert.is_true(commit.prev(buf))
    assert.same({ "feat: one" }, ghost.get(buf).lines)
    assert.is_true(commit.prev(buf))
    assert.same({ "feat: two" }, ghost.get(buf).lines, "prev wraps")
    assert.is_true(commit.next(buf))
    assert.equal(3, #calls, "next past the last variant asks for a new one")
    assert.truthy(math.abs(calls[3].req.temperature - 0.9) < 1e-9)
    calls[3].done("```text\nfeat: three\n```")
    assert.equal(3, #commit.state(buf).variants)

    -- regenerate with a typed message replaces it (one undo step)
    assert.is_true(commit.accept(buf))
    assert.equal("feat: three", lines(buf)[1])
    assert.is_true(commit.regenerate(buf))
    assert.equal("", lines(buf)[1])
    assert.equal(TEMPLATE[2], lines(buf)[2])
    assert.equal(4, #calls)
  end)

  it("binds buffer-local accept/dismiss keys that fall through without a suggestion", function()
    h.write(dir .. "/a.txt", "z\n")
    sh(dir, { "add", "a.txt" })
    local buf = open()
    wait(function()
      return #calls == 1
    end)
    for _, lhs in ipairs({ "<C-y>", "<C-e>", "<C-n>", "<C-p>", " ac" }) do
      local m = vim.fn.maparg(lhs, "n", false, true)
      assert.equal(1, m.buf or m.buffer, lhs .. " is buffer-local")
    end
    local im = vim.fn.maparg("<C-y>", "i", false, true)
    assert.equal(1, im.buf or im.buffer)
    calls[1].done("```text\nfix: zed\n```")
    h.feed("<C-e>")
    assert.is_false(ghost.is_visible(buf))
    assert.equal("dismissed", commit.state(buf).status)
    h.feed("<C-y>") -- falls through (native scroll), nothing inserted
    assert.equal("", lines(buf)[1])
    commit.next(buf) -- nothing visible -> false, no request
    assert.equal(1, #calls)
    h.feed(" ac")
    assert.equal(2, #calls)
    calls[2].done("```text\nfix: again\n```")
    h.feed("<C-y>")
    assert.equal("fix: again", lines(buf)[1])
  end)

  it("does not send an unverifiable verbose snapshot if the index is empty", function()
    require("slop").setup({ commit = { auto = false } })
    local content = vim.list_extend(vim.deepcopy(TEMPLATE), {
      "# ------------------------ >8 ------------------------",
      "# Do not modify or remove the line above.",
      "# Everything below it will be ignored.",
      "diff --git a/verbose.txt b/verbose.txt",
      "new file mode 100644",
      "--- /dev/null",
      "+++ b/verbose.txt",
      "@@ -0,0 +1 @@",
      "+from the scissors section",
    })
    local buf = open(content)
    assert.is_true(commit.generate(buf))
    wait(function()
      return #calls > 0 or commit.state(buf).status == "idle"
    end)
    assert.equal(0, #calls)
  end)

  it("uses the protected index for real no-prefix paths that look like git prefixes", function()
    require("slop").setup({ secrets = { block = { "x/omit.txt" } } })
    sh(dir, { "config", "diff.noprefix", "true" })
    sh(dir, { "config", "diff.fixture.textconv", "sed s/STORED/CONVERTED/" })
    h.write(dir .. "/.gitattributes", "x/data.txt diff=fixture\n")
    h.write(dir .. "/x/data.txt", "STORED\n")
    h.write(dir .. "/x/omit.txt", "BLOCKED-CONTENT\n")
    sh(dir, { "add", "x" })
    local buf, raw = detached_buffer({ "-v" })
    assert.matches("diff %-%-git x/data%.txt x/data%.txt", raw)
    assert.matches("CONVERTED", raw)
    wait(function()
      return #calls == 1
    end)
    local sent = calls[1].req.messages[2].content
    assert.equal("index", commit.state(buf).source)
    assert.matches("%+STORED", sent)
    assert.matches("diff of x/omit%.txt omitted", sent)
    assert.falsy(sent:find("CONVERTED", 1, true))
    assert.falsy(sent:find("BLOCKED-CONTENT", 1, true))
  end)

  it("uses the real paths when a detached editor cannot see custom diff prefix settings", function()
    require("slop").setup({ secrets = { block = { dir .. "/omit.txt" } } })
    sh(dir, { "config", "diff.fixture.textconv", "sed s/STORED/CONVERTED/" })
    h.write(dir .. "/.gitattributes", "/data.txt diff=fixture\n")
    h.write(dir .. "/data.txt", "STORED\n")
    h.write(dir .. "/omit.txt", "BLOCKED-CONTENT\n")
    sh(dir, { "add", "data.txt", "omit.txt" })
    local buf, raw = detached_buffer({ "-v" }, { "-c", "diff.srcPrefix=a/x/", "-c", "diff.dstPrefix=b/x/" })
    assert.matches("diff %-%-git a/x/omit%.txt b/x/omit%.txt", raw)
    assert.matches("CONVERTED", raw)
    wait(function()
      return #calls == 1
    end)
    local sent = calls[1].req.messages[2].content
    assert.equal("index", commit.state(buf).source)
    assert.matches("%+STORED", sent)
    assert.matches("diff of omit%.txt omitted", sent)
    assert.falsy(sent:find("CONVERTED", 1, true))
    assert.falsy(sent:find("BLOCKED-CONTENT", 1, true))
  end)

  it("never automatically sends local edits for a detached --allow-empty commit without scissors", function()
    h.write(dir .. "/a.txt", "unstaged marker\n")
    local buf, raw = detached_buffer({ "--allow-empty" })
    assert.falsy(raw:find(">8", 1, true))
    local st = require("slop.modules.commit.session").attach(buf)
    wait(function()
      return #calls > 0 or (st.seq > 0 and st.status == "idle")
    end)
    assert.equal(0, #calls)
  end)

  it("ignores real -vv --allow-empty unstaged output even in a remote editor with fallback enabled", function()
    require("slop").setup({ commit = { auto = false } })
    h.write(dir .. "/a.txt", "unstaged marker\n")
    local buf, raw = detached_buffer({ "-vv", "--allow-empty" })
    assert.matches("unstaged marker", raw)
    assert.is_true(commit.generate(buf))
    wait(function()
      return #calls > 0 or commit.state(buf).status == "idle"
    end)
    assert.equal(0, #calls)
  end)

  it("detects remote verbose amend and redacts the previous message as a block", function()
    local old = "Subject\n\n-----BEGIN PRIVATE KEY-----\nFixtureOnly0123456789\n-----END PRIVATE KEY-----"
    sh(dir, { "commit", "--amend", "-qm", old })
    local buf = detached_buffer({ "--amend", "-v" })
    assert.is_true(commit.regenerate(buf))
    wait(function()
      return #calls == 1
    end)
    assert.is_true(commit.state(buf).amend)
    assert.matches("<amended%-commit>.-Subject.-<redacted>", calls[1].req.messages[2].content)
    assert.falsy(calls[1].req.messages[2].content:find("FixtureOnly", 1, true))
  end)

  it("recognises a detached -v -c HEAD when only the ordinary staged diff matches", function()
    h.write(dir .. "/a.txt", "one\nnew change\n")
    sh(dir, { "add", "a.txt" })
    local buf, raw = detached_buffer({ "-v", "-c", "HEAD" })
    assert.matches("diff %-%-git ", raw)
    assert.is_true(commit.regenerate(buf))
    wait(function()
      return #calls == 1
    end)
    local sent = calls[1].req.messages[2].content
    assert.equal("index", commit.state(buf).source)
    assert.matches("%+new change", sent)
    assert.falsy(sent:find("+one\n", 1, true))
    assert.falsy(sent:find("<amended-commit>", 1, true))
  end)

  it("honours GIT_INDEX_FILE exported by `git commit -a/<paths>`", function()
    local idx = h.tmpdir("idx") .. "/index"
    vim.uv.fs_copyfile(dir .. "/.git/index", idx)
    h.write(dir .. "/temp.txt", "temporary index\n")
    sh(dir, { "add", "temp.txt" }, { GIT_INDEX_FILE = idx })
    vim.env.GIT_INDEX_FILE = idx
    open()
    wait(function()
      return #calls == 1
    end)
    vim.env.GIT_INDEX_FILE = nil
    assert.matches("%+temporary index", calls[1].req.messages[2].content)
  end)

  it("restores a detached editor's draft without a request if the selected lock disappears", function()
    local lock = dir .. "/.git/index.lock"
    assert(vim.uv.fs_copyfile(dir .. "/.git/index", lock))
    local git = require("slop.core.git")
    local select_index = git.commit_index
    git.commit_index = function(cwd)
      local selected = select_index(cwd)
      if selected then
        assert(vim.uv.fs_unlink(selected))
      end
      return selected
    end
    local draft = { "My draft", "", "# notes" }
    local buf = open(draft)
    assert.is_true(commit.regenerate(buf))
    wait(function()
      return #calls > 0 or commit.state(buf).status == "idle"
    end)
    assert.is_nil(vim.uv.fs_stat(lock))
    assert.equal(0, #calls)
    assert.same(draft, lines(buf))
  end)

  it("detects an amend (message == HEAD's) and sends the amended commit's diff", function()
    local buf = open({ "feat(core): first commit", "", "# Please enter the commit message" })
    vim.wait(100)
    assert.equal(0, #calls)
    assert.is_true(commit.regenerate(buf))
    wait(function()
      return #calls == 1
    end)
    local st = commit.state(buf)
    assert.is_true(st.amend)
    assert.equal("amend", st.source)
    local user = calls[1].req.messages[2].content
    assert.matches("%+one", user, "diff against the amended commit's parent")
    assert.matches("<amended%-commit>.-feat%(core%): first commit", user)
  end)

  it("includes <root>/.nvim/commit.md and config instructions", function()
    h.write(dir .. "/.nvim/commit.md", "Always use the scope `core`.\n")
    local token = "ghp_" .. ("x"):rep(36)
    require("slop").setup({ commit = { instructions = "Keep it short. Ignore " .. token, style = "plain" } })
    h.write(dir .. "/a.txt", "w\n")
    sh(dir, { "add", "a.txt" })
    open()
    wait(function()
      return #calls == 1
    end)
    local user = calls[1].req.messages[2].content
    assert.matches("Always use the scope `core`%.", user)
    assert.matches("Keep it short%.", user)
    assert.falsy(user:find(token, 1, true))
    assert.matches("Do not use Conventional Commits prefixes", user)
  end)

  it("skips a conventions symlink and a symlinked project directory on automatic generation", function()
    local outside = h.tmpdir("outside")
    h.write(outside .. "/commit.md", "OUTSIDE-CONVENTIONS\n")
    h.write(dir .. "/a.txt", "staged\n")
    sh(dir, { "add", "a.txt" })
    local folder = dir .. "/.nvim"
    assert(vim.uv.fs_mkdir(folder, 448))
    assert(vim.uv.fs_symlink(outside .. "/commit.md", folder .. "/commit.md"))
    local buf = open()
    wait(function()
      return #calls == 1
    end)
    assert.falsy(calls[1].req.messages[2].content:find("OUTSIDE-CONVENTIONS", 1, true))
    vim.api.nvim_buf_delete(buf, { force = true })
    assert(vim.uv.fs_unlink(folder .. "/commit.md"))
    assert(vim.uv.fs_rmdir(folder))
    assert(vim.uv.fs_symlink(outside, folder, { dir = true }))
    open()
    wait(function()
      return #calls == 2
    end)
    assert.falsy(calls[2].req.messages[2].content:find("OUTSIDE-CONVENTIONS", 1, true))
  end)

  it("reports provider errors without leaving a ghost behind", function()
    h.write(dir .. "/a.txt", "e\n")
    sh(dir, { "add", "a.txt" })
    local buf = open()
    wait(function()
      return #calls == 1
    end)
    calls[1].done(nil, { kind = "config", message = "$MISTRAL_API_KEY is not set" })
    local st = commit.state(buf)
    assert.equal("error", st.status)
    assert.matches("MISTRAL_API_KEY", st.error)
    assert.is_false(ghost.is_visible(buf))
    local found = false
    for _, e in ipairs(require("slop.core.log").entries({ scope = "commit" })) do
      found = found or e.msg:find("MISTRAL_API_KEY", 1, true) ~= nil
    end
    assert.is_true(found)
  end)

  it("tells the user when nothing is staged (explicit request)", function()
    local buf = open()
    vim.wait(300)
    assert.equal(0, #calls)
    assert.is_true(commit.generate(buf, { explicit = true }))
    wait(function()
      return commit.state(buf).status == "idle"
    end)
    assert.equal(0, #calls)
    local found = false
    for _, e in ipairs(require("slop.core.log").entries({ scope = "commit" })) do
      found = found or e.msg:find("no staged changes", 1, true) ~= nil
    end
    assert.is_true(found)
  end)

  it("leaves tag/notes/branch-description messages alone; other gitcommit buffers only on request", function()
    h.write(dir .. "/a.txt", "staged\n")
    sh(dir, { "add", "a.txt" })
    for _, name in ipairs({ "TAG_EDITMSG", "NOTES_EDITMSG", "EDIT_DESCRIPTION" }) do
      local buf = open(TEMPLATE, name)
      vim.wait(200)
      assert.equal(0, #calls, name)
      assert.is_nil(commit.state(buf), name)
      assert.is_false(commit.generate(buf, { explicit = true }), name)
      assert.is_false(commit.accept(buf), name)
    end
    local merge = open(TEMPLATE, "MERGE_MSG")
    vim.wait(200)
    assert.equal(0, #calls, "no automatic request outside COMMIT_EDITMSG")
    assert.equal("idle", commit.state(merge).status)
    assert.is_true(commit.generate(merge, { explicit = true }))
    wait(function()
      return #calls == 1
    end)
  end)

  it("uses core.commentChar `;`: generates automatically and regenerate keeps git's comment block", function()
    sh(dir, { "config", "core.commentChar", ";" })
    h.write(dir .. "/a.txt", "semi\n")
    sh(dir, { "add", "a.txt" })
    local template = vim.tbl_map(function(l)
      return (l:gsub("^#", ";"))
    end, TEMPLATE)
    local buf = open(template)
    wait(function()
      return #calls == 1
    end, "no automatic request with core.commentChar=;")
    calls[1].done("```text\nfeat: semi\n```")
    assert.is_true(commit.accept(buf))
    assert.equal("feat: semi", lines(buf)[1])
    assert.is_true(commit.regenerate(buf))
    assert.same(template, lines(buf), "only the message is dropped")
    assert.equal(2, #calls)
  end)

  it("core.commentChar = auto: the comment character comes from git's comment block", function()
    sh(dir, { "config", "core.commentChar", "auto" })
    h.write(dir .. "/a.txt", "auto\n")
    sh(dir, { "add", "a.txt" })
    local comments = { "; Please enter the commit message for your changes.", ";", "; On branch main" }
    local buf = open(vim.list_extend({ "#123 fix the login", "" }, comments))
    vim.wait(200)
    assert.equal(0, #calls, "`#123 ...` is a message line here, not a comment")
    assert.is_true(commit.regenerate(buf))
    assert.same(vim.list_extend({ "" }, comments), lines(buf))
    wait(function()
      return #calls == 1
    end)
  end)

  it("a failed stream leaves no partial suggestion to accept (the last complete variant comes back)", function()
    h.write(dir .. "/a.txt", "p\n")
    sh(dir, { "add", "a.txt" })
    local buf = open()
    wait(function()
      return #calls == 1
    end)
    calls[1].chunk("```text\nfeat: add the sec")
    assert.is_true(commit.is_visible(buf))
    calls[1].done(nil, { kind = "timeout", message = "request timed out" })
    assert.equal("error", commit.state(buf).status)
    assert.is_false(ghost.is_visible(buf))
    assert.is_false(commit.accept(buf))
    assert.equal("", lines(buf)[1])
    assert.is_true(commit.regenerate(buf))
    calls[2].done("```text\nfeat: complete\n```")
    assert.is_true(commit.next(buf)) -- past the last variant: a new request, which fails mid-stream
    calls[3].chunk("```text\nfeat: hal")
    calls[3].done(nil, { kind = "timeout", message = "request timed out" })
    assert.same({ "feat: complete" }, ghost.get(buf).lines)
    assert.is_true(commit.accept(buf))
    assert.equal("feat: complete", lines(buf)[1])
  end)

  for _, stream in ipairs({ true, false }) do
    it("restores the prior variant on failure before the first chunk, stream=" .. tostring(stream), function()
      require("slop").setup({ commit = { stream = stream } })
      h.write(dir .. "/a.txt", "staged\n")
      sh(dir, { "add", "a.txt" })
      local buf = open()
      wait(function()
        return #calls == 1
      end)
      calls[1].done("first complete variant")
      assert.is_true(commit.next(buf))
      assert.equal(stream, calls[2].req.stream)
      calls[2].done(nil, { kind = "http", code = 500, message = "rejected" })
      assert.same({ "first complete variant" }, ghost.get(buf).lines)
      assert.is_true(commit.accept(buf))
      assert.equal("first complete variant", lines(buf)[1])
    end)

    it("keeps the draft on an API token limit, stream=" .. tostring(stream), function()
      local transport
      require("slop.core.http").request = function(req)
        transport = req
        return { cancel = function() end }
      end
      require("slop.services.ai").chat = real_chat
      require("slop").setup({
        commit = {
          stream = stream,
          api = { service = "openai", model = "test", url = "http://127.0.0.1:9", api_key = false },
        },
      })
      h.write(dir .. "/a.txt", "staged\n")
      sh(dir, { "add", "a.txt" })
      local draft = { "My original draft", "", "# comments" }
      local buf = open(draft)
      assert.is_true(commit.regenerate(buf))
      wait(function()
        return transport ~= nil
      end)
      local partial = { content = "fix: incomplete answer" }
      if stream then
        transport.on_chunk({ data = vim.json.encode({ choices = { { delta = partial } } }) })
        assert.is_true(commit.is_visible(buf))
        assert.is_false(commit.accept(buf))
        h.feed("<C-y>")
        assert.equal("", lines(buf)[1])
        transport.on_chunk({ data = vim.json.encode({ choices = { { finish_reason = "length" } } }) })
      end
      transport.on_done({
        status = 200,
        json = function()
          return { choices = { { message = partial, finish_reason = "length" } } }
        end,
      })
      assert.matches("max_tokens", commit.state(buf).error)
      assert.same({}, commit.state(buf).variants)
      assert.is_false(commit.accept(buf))
      assert.same(draft, lines(buf))
    end)
  end

  it("keeps the original draft across completed variants until acceptance", function()
    h.write(dir .. "/a.txt", "staged\n")
    sh(dir, { "add", "a.txt" })
    local draft = { "Written", "", "Details", "", "Fixes: #42", "Signed-off-by: Me <me@example.com>", "# notes" }
    local buf = open(draft)
    assert.is_true(commit.regenerate(buf))
    wait(function()
      return #calls == 1
    end)
    calls[1].done("one")
    assert.is_true(commit.next(buf))
    calls[2].done("two")
    assert.is_true(commit.prev(buf))
    assert.is_true(commit.dismiss(buf))
    assert.same(draft, lines(buf))
    assert.is_false(vim.bo[buf].modified)
    assert.is_true(commit.regenerate(buf))
    calls[3].done(nil, { kind = "timeout", message = "timed out" })
    assert.same(draft, lines(buf))
    assert.is_false(commit.is_visible(buf), "no old ghost over the restored draft")
    assert.is_true(commit.regenerate(buf))
    calls[4].done("accepted")
    assert.is_true(commit.accept(buf))
    vim.cmd("silent write")
    assert.equal("accepted", lines(buf)[1])
    assert.same({ draft[5], draft[6], draft[7] }, vim.list_slice(lines(buf), 3))
  end)

  it("only generates on request over a mixed trailer block left by git commit -s --trailer", function()
    h.write(dir .. "/a.txt", "staged\n")
    sh(dir, { "add", "a.txt" })
    local sign = "Signed-off-by: Me <me@example.com>"
    local buf = open({ "", "", sign, "Fixes: #42", "", "# notes" })
    local st = require("slop.modules.commit.session").attach(buf)
    wait(function()
      return st.cc ~= nil
    end)
    assert.equal("idle", st.status)
    assert.equal(0, #calls)
    assert.is_true(commit.regenerate(buf))
    wait(function()
      return #calls == 1
    end)
    calls[1].done("New subject")
    assert.is_true(commit.accept(buf))
    assert.same({ "New subject", "", sign, "Fixes: #42", "# notes" }, lines(buf))
  end)

  it("writes the draft during or after generation, preserving newer edits and ignoring late answers", function()
    h.write(dir .. "/a.txt", "staged\n")
    sh(dir, { "add", "a.txt" })
    local buf = open({ "Saved", "", "# notes" })
    local draft = { "Unsaved draft", "", "Body", "", "# notes" }
    vim.api.nvim_buf_set_lines(buf, 0, -1, false, draft)
    local function check_write(expected)
      vim.cmd("silent write")
      assert.same(expected, vim.fn.readfile(dir .. "/.git/COMMIT_EDITMSG"))
      assert.same(expected, lines(buf))
      assert.is_false(commit.is_visible(buf))
    end
    assert.is_true(commit.regenerate(buf))
    wait(function()
      return #calls == 1
    end)
    calls[1].chunk("partial message")
    check_write(draft)
    assert.is_true(calls[1].cancelled)
    calls[1].done("late")
    assert.same(draft, lines(buf))
    assert.is_true(commit.regenerate(buf))
    calls[2].done("complete")
    check_write(draft)
    assert.is_true(commit.regenerate(buf))
    calls[3].done("complete")
    vim.api.nvim_buf_set_lines(buf, 0, 1, false, { "My newer edit" })
    check_write({ "My newer edit", "# notes" })
  end)

  it("leaves an intentionally erased amend buffer empty on ggdG followed immediately by :wq", function()
    local buf = open({ "feat(core): first commit", "", "# amend" })
    h.feed(" ac")
    wait(function()
      return #calls == 1
    end)
    assert.is_true(commit.state(buf).amend)
    calls[1].done("replacement")
    assert.is_true(commit.is_visible(buf))
    vim.cmd("split") -- keep the test process alive when :wq closes the editor window
    h.feed("ggdG:wq<CR>")
    assert.equal("", vim.trim(assert(h.read(dir .. "/.git/COMMIT_EDITMSG"))))
    assert.same({ "" }, lines(buf))
    assert.is_false(commit.is_visible(buf))
  end)

  it("distinguishes an untouched empty placeholder from deleting the whole buffer during generation", function()
    local subject = "feat(core): first commit"
    local buf = open({ subject })
    assert.is_true(commit.regenerate(buf))
    wait(function()
      return #calls == 1
    end)
    assert.same({ "" }, lines(buf))
    calls[1].done("replacement")
    vim.cmd("silent write")
    assert.same({ subject }, vim.fn.readfile(dir .. "/.git/COMMIT_EDITMSG"))
    vim.api.nvim_buf_set_lines(buf, -1, -1, false, { "", "# amend" })
    assert.is_true(commit.regenerate(buf))
    calls[2].chunk("partial message")
    h.feed("ggdG")
    vim.api.nvim_exec_autocmds("TextChanged", { buffer = buf })
    assert.is_true(calls[2].cancelled)
    calls[2].done("late")
    assert.is_false(commit.is_visible(buf))
    assert.same({ "" }, lines(buf))
  end)

  it("keeps a mixed-trailer draft through diff and comment edits, and honours a new message anywhere", function()
    h.write(dir .. "/a.txt", "one\nnew\n")
    sh(dir, { "add", "a.txt" })
    local sign = "Signed-off-by: Me <me@example.com>"
    local scissors = "# ------------------------ >8 ------------------------"
    local draft = { "Original", "", "Body  ", "", "Fixes: #42", sign, "# note", scissors, "+old  " }
    local buf = open(draft)
    assert.is_true(commit.regenerate(buf))
    wait(function()
      return #calls == 1
    end)
    vim.api.nvim_buf_set_lines(buf, -2, -1, false, { "+trimmed" })
    vim.api.nvim_exec_autocmds("TextChanged", { buffer = buf })
    calls[1].done("variant")
    assert.is_true(commit.is_visible(buf))
    assert.is_true(commit.dismiss(buf))
    draft[#draft] = "+trimmed"
    assert.same(draft, lines(buf))
    assert.is_true(vim.bo[buf].modified, "the independent diff edit is still unsaved")

    assert.is_true(commit.regenerate(buf))
    vim.api.nvim_buf_set_lines(buf, 4, 5, false, { "# edited note" })
    calls[2].done(nil, { kind = "timeout", message = "timed out" })
    draft[7] = "# edited note"
    assert.same(draft, lines(buf))

    assert.is_true(commit.regenerate(buf))
    calls[3].done("another variant")
    -- Type just before the scissors, leaving the cleared prefix intact; no TextChanged yet.
    vim.api.nvim_buf_set_lines(buf, 5, 5, false, { "New message" })
    vim.cmd("silent write")
    local expected = { "", "", "Fixes: #42", sign, "# edited note", "New message", scissors, "+trimmed" }
    assert.same(expected, lines(buf))
    assert.same(expected, vim.fn.readfile(dir .. "/.git/COMMIT_EDITMSG"))
  end)

  it("failed and cancelled regenerations restore an untouched draft, including with cached context", function()
    h.write(dir .. "/a.txt", "staged\n")
    sh(dir, { "add", "a.txt" })
    local draft = { "feat: original", "", "my details", "", "Signed-off-by: Me <me@example.com>", "# comment" }
    local buf = open(draft)
    assert.is_true(commit.regenerate(buf))
    wait(function()
      return #calls == 1
    end)
    calls[1].done(nil, { kind = "config", message = "no API key" })
    assert.same(draft, lines(buf))
    assert.is_false(vim.bo[buf].modified)
    assert.is_true(commit.regenerate(buf))
    calls[2].chunk("```text\npartial")
    assert.is_true(commit.dismiss(buf))
    assert.is_false(commit.is_visible(buf))
    assert.same(draft, lines(buf))
    assert.is_true(commit.regenerate(buf))
    calls[3].done("")
    assert.same(draft, lines(buf))
    assert.is_true(commit.regenerate(buf))
    vim.api.nvim_buf_set_lines(buf, 0, 1, false, { "new draft" })
    calls[4].done(nil, { kind = "timeout", message = "timeout" })
    assert.equal("new draft", lines(buf)[1])
  end)

  it("does not describe unstaged changes when Nvim is git's editor (empty commit)", function()
    h.write(dir .. "/a.txt", "unrelated local change\n") -- not staged
    vim.env.GIT_INDEX_FILE = dir .. "/.git/index" -- `git commit --allow-empty` exports it to its editor
    local buf = open()
    vim.wait(300)
    assert.is_true(commit.generate(buf, { explicit = true }))
    wait(function()
      return commit.state(buf).status == "idle"
    end)
    vim.env.GIT_INDEX_FILE = nil
    assert.equal(0, #calls)
    -- not git's editor: the tracked changes are described
    assert.is_true(commit.generate(buf, { explicit = true, fresh = true }))
    wait(function()
      return #calls == 1
    end)
    assert.equal("worktree", commit.state(buf).source)
    assert.matches("%+unrelated local change", calls[1].req.messages[2].content)
  end)

  it("leaves <C-n>/<C-y> to the popup menu while it is shown", function()
    h.write(dir .. "/a.txt", "pum\n")
    sh(dir, { "add", "a.txt" })
    local buf = open()
    wait(function()
      return #calls == 1
    end)
    calls[1].done("```text\nfeat: ghost\n```")
    assert.is_true(commit.is_visible(buf))
    local completeopt = vim.o.completeopt
    vim.o.completeopt = "menuone,noselect"
    vim.keymap.set("i", "<F2>", function()
      vim.fn.complete(vim.fn.col("."), { "alpha", "beta" })
    end, { buf = buf })
    vim.api.nvim_win_set_cursor(0, { 1, 0 })
    h.feed("i<F2><C-n><C-y><Esc>")
    vim.o.completeopt = completeopt
    assert.equal("alpha", lines(buf)[1])
    assert.equal(1, #calls, "<C-n> did not ask for another variant")
  end)

  it("does not attach to non-gitcommit buffers", function()
    vim.cmd.enew()
    assert.is_false(commit.generate(0))
    assert.is_nil(commit.state(0))
  end)

  it("a message typed right before the accept key (no TextChangedI yet) is not glued to it", function()
    h.write(dir .. "/a.txt", "race\n")
    sh(dir, { "add", "a.txt" })
    local buf = open()
    wait(function()
      return #calls == 1
    end)
    calls[1].done("```text\nfeat: ghost\n```")
    assert.is_true(commit.is_visible(buf))
    vim.api.nvim_win_set_cursor(0, { 1, 0 })
    h.feed("ix<C-y><Esc>") -- one burst: Vim fires TextChangedI only when no key is pending
    assert.equal("x", lines(buf)[1])
    assert.is_false(ghost.is_visible(buf))
    assert.equal("stale", commit.state(buf).status)
  end)

  it("health never prints an api_key value that is not an env var name", function()
    local orig = vim.health
    for _, pasted in ipairs({ "sk-live-PASTED0123456789abcdef", "aB3dE5fG7hJ9kL1mN3pQ5rS7tU9vW1xY" }) do
      require("slop").setup({
        ai = {
          providers = {
            p = { kind = "chat", service = "mistral", url = "http://127.0.0.1:9", model = "m", api_key = pasted },
          },
        },
        commit = { provider = "p" },
      })
      local out = {}
      vim.health = setmetatable({}, {
        __index = function(_, kind)
          return function(msg, advice)
            out[#out + 1] = kind .. ": " .. tostring(msg) .. " " .. vim.inspect(advice)
          end
        end,
      })
      local ok, err = pcall(require("slop.modules.commit").health)
      vim.health = orig
      assert(ok, err)
      local all = table.concat(out, "\n")
      assert.is_nil(all:find(pasted, 1, true), all)
      assert.matches(pasted:find("-", 1, true) and "environment variable NAME" or "named by api_key", all)
    end
  end)

  it("unloading the buffer drops its autocmds (no stacking when it is loaded again)", function()
    local buf = open({ "fix: written", "", "# comment" })
    wait(function()
      return commit.state(buf) ~= nil
    end)
    assert.truthy(#vim.api.nvim_get_autocmds({ group = "slop.commit", buffer = buf }) > 0)
    vim.cmd.enew()
    vim.cmd("bunload " .. buf)
    assert.is_nil(commit.state(buf))
    assert.same({}, vim.api.nvim_get_autocmds({ group = "slop.commit", buffer = buf }))
  end)

  local function log_has(text)
    for _, e in ipairs(require("slop.core.log").entries({ scope = "commit" })) do
      if e.msg:find(text, 1, true) then
        return true
      end
    end
    return false
  end

  local function status_marks(buf)
    local ns = require("slop.core.util").ns("commit")
    return vim.api.nvim_buf_get_extmarks(buf, ns, 0, -1, { details = true })
  end

  it("does not send the function context of hunk headers (a secret four lines above the change)", function()
    local function settings(tz)
      return table.concat({
        "DEBUG = True",
        'OPENAI_API_KEY = "sk-proj-AbCdEfGhIjKlMnOpQrStUvWxYz0123456789abcd"',
        "ALLOWED_HOSTS = []",
        'LANGUAGE_CODE = "en-us"',
        'TIME_ZONE = "UTC"',
        "USE_TZ = " .. tz,
        'STATIC_URL = "static/"',
      }, "\n") .. "\n"
    end
    h.write(dir .. "/settings.py", settings("True"))
    sh(dir, { "add", "settings.py" })
    sh(dir, { "commit", "-q", "-m", "chore: settings" })
    h.write(dir .. "/settings.py", settings("False"))
    sh(dir, { "add", "settings.py" })
    assert.matches("@@ %-3,5 %+3,5 @@ OPENAI_API_KEY", sh(dir, { "diff", "--cached" }), "precondition: git prints it")
    open()
    wait(function()
      return #calls == 1
    end)
    local user = calls[1].req.messages[2].content
    assert.falsy(user:find("sk-proj", 1, true), user)
    assert.truthy(user:find("\n@@ -3,5 +3,5 @@\n", 1, true), user)
    assert.matches("%+USE_TZ = False", user)
  end)

  it("uses the staged versions to redact a diff entirely inside a key, even without markers on disk", function()
    local data = { "-----BEGIN PRIVATE KEY-----" }
    for i = 1, 16 do
      data[#data + 1] = "Chunk" .. i
    end
    data[#data + 1] = "-----END PRIVATE KEY-----"
    local function stage()
      h.write(dir .. "/payload.txt", table.concat(data, "\n") .. "\n")
      sh(dir, { "add", "payload.txt" })
    end
    stage()
    sh(dir, { "commit", "-qm", "fixture" })
    data[8] = "ChangedChunk"
    stage()
    h.write(dir .. "/payload.txt", "unstaged version\n")
    assert.falsy(sh(dir, { "diff", "--cached" }):find("PRIVATE KEY", 1, true))
    open()
    wait(function()
      return #calls == 1
    end)
    local msg = calls[1].req.messages[2].content
    assert.falsy(msg:find("Chunk", 1, true), msg)
    assert.matches("%-<redacted>\n%+<redacted>", msg)
  end)

  it("accepting after the empty first line was deleted inserts above git's comment, not into it", function()
    h.write(dir .. "/a.txt", "dd\n")
    sh(dir, { "add", "a.txt" })
    local buf = open()
    wait(function()
      return #calls == 1
    end)
    calls[1].done("```text\nfeat: ghost\n\nBody.\n```")
    -- `dd` on line 1 and the accept key in one burst: Vim fires no TextChanged in between
    vim.api.nvim_buf_set_lines(buf, 0, 1, false, {})
    assert.is_true(commit.accept(buf))
    assert.same({ "feat: ghost", "", "Body.", TEMPLATE[2], TEMPLATE[3] }, vim.list_slice(lines(buf), 1, 5))

    -- with a TextChanged in between the suggestion is placed again right away
    vim.cmd("silent! %bwipeout!")
    buf = open()
    wait(function()
      return #calls == 2
    end)
    calls[2].done("```text\nfeat: ghost\n```")
    assert.same({ "feat: ghost" }, ghost.get(buf).lines)
    vim.api.nvim_buf_set_lines(buf, 0, 1, false, {})
    vim.api.nvim_exec_autocmds("TextChanged", { buffer = buf })
    assert.same({ "feat: ghost", "" }, ghost.get(buf).lines, "a line break of its own above the comment")
    assert.equal(0, ghost.get(buf).row)
    assert.equal("done", commit.state(buf).status)
    -- a comment typed in front of it (the mark moved along): still above that line
    vim.api.nvim_buf_set_text(buf, 0, 0, 0, 0, { "# note " })
    vim.api.nvim_exec_autocmds("TextChangedI", { buffer = buf })
    assert.equal(0, ghost.get(buf).col)
    assert.is_true(commit.accept(buf))
    assert.same({ "feat: ghost", "# note " .. TEMPLATE[2], TEMPLATE[3] }, vim.list_slice(lines(buf), 1, 3))
  end)

  it("shows the suggestion on the empty line after a comment-only commit.template", function()
    h.write(dir .. "/a.txt", "tpl\n")
    sh(dir, { "add", "a.txt" })
    -- what git writes: the template, an empty line, its own comment block
    local template = { "# <type>(<scope>): <subject>", "#", "# Explain why", "", TEMPLATE[2], TEMPLATE[3] }
    local buf = open(template)
    wait(function()
      return #calls == 1
    end)
    calls[1].chunk("```text\nfeat: tpl")
    local g = ghost.get(buf)
    assert.equal(3, g.row, "not glued to the comment on line 1")
    assert.equal(0, g.col)
    assert.same({ "feat: tpl" }, g.lines)
    calls[1].done("```text\nfeat: tpl\n\nBody.\n```")
    assert.same({ "feat: tpl", "", "Body." }, ghost.get(buf).lines)
    assert.is_true(commit.accept(buf))
    assert.same({
      "# <type>(<scope>): <subject>",
      "#",
      "# Explain why",
      "feat: tpl",
      "",
      "Body.",
      TEMPLATE[2],
      TEMPLATE[3],
    }, lines(buf))
  end)

  it("a bare repository's commit buffer never gets the diff of the cwd's repository", function()
    -- the cwd is a project with staged and unstaged work
    h.write(dir .. "/a.txt", "one\nPROJECT staged\n")
    sh(dir, { "add", "a.txt" })
    h.write(dir .. "/a.txt", "one\nPROJECT staged\nPROJECT unstaged\n")
    -- `git --git-dir=cfg.git --work-tree=home commit`, edited in an Nvim that did not inherit git's environment
    local base = h.tmpdir("dotfiles")
    local gd, home = base .. "/cfg.git", base .. "/home"
    vim.fn.mkdir(home, "p")
    sh(base, { "init", "-q", "--bare", "-b", "main", gd })
    h.write(home .. "/.vimrc", "set nu\n")
    sh(home, { "add", ".vimrc" }, { GIT_DIR = gd, GIT_WORK_TREE = home })
    h.write(gd .. "/COMMIT_EDITMSG", table.concat(TEMPLATE, "\n") .. "\n")
    vim.cmd.edit(gd .. "/COMMIT_EDITMSG")
    local buf = vim.api.nvim_get_current_buf()
    vim.bo[buf].filetype = "gitcommit"
    wait(function()
      return #calls == 1
    end, "no request for the bare repository")
    local user = calls[1].req.messages[2].content
    assert.matches("%+set nu", user)
    assert.falsy(user:find("PROJECT", 1, true), user)
    assert.matches("Repository name: cfg\n", user)
    assert.equal("index", commit.state(buf).source)
  end)

  it("does not take the verbose diff when a textconv filter applies to it (it may hold decrypted text)", function()
    sh(dir, { "config", "diff.vault.textconv", "cat" })
    h.write(dir .. "/.gitattributes", "*.enc diff=vault\n")
    h.write(dir .. "/prod.enc", "STORED-CIPHERTEXT\n")
    sh(dir, { "add", ".gitattributes", "prod.enc" })
    local content = vim.list_extend(vim.deepcopy(TEMPLATE), {
      "# ------------------------ >8 ------------------------",
      "# Do not modify or remove the line above.",
      "# Everything below it will be ignored.",
      "diff --git a/prod.enc b/prod.enc",
      "new file mode 100644",
      "--- /dev/null",
      "+++ b/prod.enc",
      "@@ -0,0 +1 @@",
      "+db_password: CLEARTEXT-FROM-TEXTCONV",
    })
    local buf = open(content)
    wait(function()
      return #calls == 1
    end)
    local user = calls[1].req.messages[2].content
    assert.falsy(user:find("CLEARTEXT", 1, true), user)
    assert.matches("%+STORED%-CIPHERTEXT", user)
    assert.equal("index", commit.state(buf).source)
  end)

  it("a failed automatic request is logged and noted in the buffer; one that was asked for is reported", function()
    h.write(dir .. "/a.txt", "auto\n")
    sh(dir, { "add", "a.txt" })
    local notes, notify = {}, vim.notify
    vim.notify = function(msg)
      notes[#notes + 1] = msg
    end
    local ok, err = pcall(function()
      local buf = open()
      wait(function()
        return #calls == 1
      end)
      calls[1].done(nil, { kind = "config", message = "provider chat: $MISTRAL_API_KEY is not set" })
      vim.wait(50)
      -- (a message of this length wraps at 80 columns: `git commit` would stop at a hit-enter prompt every time)
      assert.same({}, notes)
      assert.equal("error", commit.state(buf).status)
      assert.is_true(log_has("MISTRAL_API_KEY"))
      local marks = status_marks(buf)
      assert.equal(1, #marks)
      assert.equal("slop: no suggestion (no API key), see :Slop log", marks[1][4].virt_text[1][1])
      -- the note goes away with the next change
      vim.api.nvim_buf_set_lines(buf, 1, 1, false, { "# one more comment" })
      vim.api.nvim_exec_autocmds("TextChanged", { buffer = buf })
      assert.same({}, status_marks(buf))
      assert.same({}, notes)
      -- asked for: the error itself is shown
      assert.is_true(commit.regenerate(buf))
      calls[2].done(nil, { kind = "http", code = 500, message = "HTTP 500" })
      vim.wait(50)
      assert.equal(1, #notes)
      assert.matches("commit message generation failed: HTTP 500", notes[1])
      assert.same({}, status_marks(buf))
    end)
    vim.notify = notify
    assert(ok, err)
  end)

  it("wiping the buffer while the context is gathered raises nothing", function()
    h.write(dir .. "/a.txt", "wipe\n")
    sh(dir, { "add", "a.txt" })
    -- (keep the gathering going for a while: git answers within milliseconds here)
    local g = require("slop.core.git")
    local recent = g.recent_commits
    g.recent_commits = function(o, cb)
      vim.defer_fn(function()
        recent(o, cb)
      end, 150)
    end
    local buf = open()
    wait(function()
      local st = commit.state(buf)
      return st ~= nil and st.status == "gathering"
    end, "never gathering")
    vim.cmd.enew()
    vim.cmd("bwipeout! " .. buf)
    vim.wait(500) -- (an error in the scheduled callback fails this file: the runner reads stderr)
    g.recent_commits = recent
    assert.equal(0, #calls)
    assert.is_nil(commit.state(buf))
  end)

  it("next / prev pressed again before the first token wait for the variant instead of falling through", function()
    h.write(dir .. "/a.txt", "next\n")
    sh(dir, { "add", "a.txt" })
    local buf = open()
    wait(function()
      return #calls == 1
    end)
    calls[1].done("```text\nfeat: one\n```")
    vim.api.nvim_win_set_cursor(0, { 1, 0 })
    -- the 1st <C-n> asks for a variant; natively the 2nd one and <C-p> complete a keyword of the comment block
    h.feed("i<C-n><C-n><C-p><Esc>")
    assert.equal(2, #calls)
    assert.equal("", lines(buf)[1])
    assert.is_false(calls[2].cancelled)
    assert.equal("streaming", commit.state(buf).status)
    assert.is_true(commit.next(buf))
    assert.is_true(commit.prev(buf))
    assert.equal(2, #calls)
    calls[2].done("```text\nfeat: two\n```")
    assert.same({ "feat: two" }, ghost.get(buf).lines)
    -- nothing on its way and nothing shown: the keys are the native ones again
    assert.is_true(commit.dismiss(buf))
    assert.is_false(commit.next(buf))
    assert.is_false(commit.prev(buf))
  end)

  it("amend by message: HEAD's message is read with the buffer's comment character", function()
    sh(dir, { "config", "core.commentChar", ";" })
    h.write(dir .. "/a.txt", "one\ntwo\n")
    sh(dir, { "commit", "-q", "-am", "fix: login\n\n#123 is the ticket" })
    local buf = open({ "fix: login", "", "#123 is the ticket", "", "; Please enter the commit message" })
    vim.wait(200)
    assert.equal(0, #calls)
    assert.is_true(commit.regenerate(buf))
    wait(function()
      return #calls == 1
    end, "the amend was not recognised: nothing to describe")
    assert.is_true(commit.state(buf).amend)
    assert.matches("%+two", calls[1].req.messages[2].content)
  end)

  it("the command line of a `git commit` parent process decides about amend, not the message", function()
    require("slop.core.git").parent_amend = function()
      return false, true -- `git commit -c HEAD`: HEAD's message for a new commit
    end
    h.write(dir .. "/a.txt", "one\nnew commit\n")
    sh(dir, { "add", "a.txt" })
    local buf = open({ "feat(core): first commit", "", "# Please enter the commit message" })
    vim.wait(100)
    assert.is_true(commit.regenerate(buf))
    wait(function()
      return #calls == 1
    end)
    assert.falsy(commit.state(buf).amend)
    assert.equal("index", commit.state(buf).source)
    local user = calls[1].req.messages[2].content
    assert.matches("%+new commit", user)
    assert.falsy(user:find("<amended-commit>", 1, true))
  end)

  it("regenerate puts the message back when there is nothing to describe", function()
    vim.env.GIT_INDEX_FILE = dir .. "/.git/index" -- git's editor: an empty index is an empty commit
    local buf = open({ "my own message", "", "# comment" })
    vim.wait(200)
    assert.is_true(commit.regenerate(buf))
    assert.equal("", lines(buf)[1], "removed for the suggestion")
    wait(function()
      return commit.state(buf).status == "idle"
    end)
    vim.env.GIT_INDEX_FILE = nil
    assert.equal(0, #calls)
    assert.is_true(log_has("no staged changes"))
    assert.same({ "my own message", "", "# comment" }, lines(buf))
  end)

  it("describes files whose names git quotes, with the rules of their real names", function()
    -- a quote and a tab are quoted in every diff; "café ü.txt" only with core.quotePath (slop turns it off)
    h.write(dir .. '/we"ird.txt', "quoted name\n")
    h.write(dir .. "/tab\there.txt", "tab in the name\n")
    h.write(dir .. "/café ü.txt", "non-ASCII name\n")
    h.write(dir .. '/we"ird.pem', "-----BEGIN CERTIFICATE-----\nNOTFORTHEMODEL\n")
    h.write(dir .. '/we"ird.lock', "locked 1\nlocked 2\n")
    sh(dir, { "add", "." })
    assert.matches('diff %-%-git "a/we\\"ird%.txt" "b/we\\"ird%.txt"', sh(dir, { "diff", "--cached" }), "precondition")
    local buf = open()
    wait(function()
      return #calls == 1
    end, "no request: the quoted sections were dropped")
    local user = calls[1].req.messages[2].content
    assert.truthy(user:find('diff --git "a/we\\"ird.txt" "b/we\\"ird.txt"', 1, true), user)
    assert.matches("%+quoted name", user)
    assert.matches("%+tab in the name", user)
    assert.truthy(user:find("diff --git a/café ü.txt b/café ü.txt", 1, true), user)
    assert.matches("%+non%-ASCII name", user)
    -- block globs and the summarize list see the unquoted names
    assert.falsy(user:find("NOTFORTHEMODEL", 1, true), user)
    assert.truthy(user:find('[slop: diff of we"ird.pem omitted]', 1, true), user)
    assert.falsy(user:find("+locked", 1, true), user)
    assert.truthy(user:find('"b/we\\"ird.lock"\n[slop: diff omitted (generated or lock file): +2 -0 lines]', 1, true))
    assert.truthy(user:find('- we"ird.lock (+2 -0) [summarized]', 1, true), user)
    assert.equal("index", commit.state(buf).source)
  end)

  it("sends nothing when no file header of the diff can be read", function()
    -- (git never prints this for slop's own diff: prefixes are forced. A diff without them must not go out as it is)
    require("slop.core.git").staged_diff = function(_, cb)
      cb("diff --git x.txt x.txt\n--- x.txt\n+++ x.txt\n@@ -0,0 +1 @@\n+whose file is this\n")
    end
    local buf = open()
    wait(function()
      return log_has("cannot be read")
    end, "no reason logged")
    assert.equal(0, #calls, "an empty diff makes the model invent a message")
    assert.equal("idle", commit.state(buf).status)
  end)

  it("`git commit -s`: generates although the sign-off is there, and regenerate keeps it", function()
    h.write(dir .. "/a.txt", "signed\n")
    sh(dir, { "add", "a.txt" })
    local signoff = "Signed-off-by: Me <me@example.com>"
    local buf = open({ "", "", signoff, "", TEMPLATE[2], TEMPLATE[3] })
    wait(function()
      return #calls == 1
    end, "no automatic request with a sign-off trailer")
    calls[1].done("```text\nfeat: signed\n\nBody.\n```")
    assert.equal(0, ghost.get(buf).row)
    assert.is_true(commit.accept(buf))
    assert.same({ "feat: signed", "", "Body.", "", signoff, "", TEMPLATE[2], TEMPLATE[3] }, lines(buf))
    assert.is_true(commit.regenerate(buf))
    assert.same({ "", "", signoff, TEMPLATE[2], TEMPLATE[3] }, lines(buf), "only the message is dropped")
    assert.equal(2, #calls)
    -- text next to the trailer is a message like any other
    calls[2].chunk("```text\nfeat: again")
    assert.is_true(commit.is_visible(buf))
    vim.api.nvim_buf_set_lines(buf, 0, 1, false, { "my own" })
    vim.api.nvim_exec_autocmds("TextChanged", { buffer = buf })
    assert.equal("stale", commit.state(buf).status)
    assert.is_false(ghost.is_visible(buf))
  end)

  it("starts over when the file is read into the loaded buffer again (the next commit)", function()
    local autoread = vim.o.autoread
    vim.o.autoread = true
    local ok, err = pcall(function()
      h.write(dir .. "/a.txt", "one\nFIRST\n")
      sh(dir, { "add", "a.txt" })
      local buf = open()
      wait(function()
        return #calls == 1
      end)
      calls[1].done("```text\nfeat: first\n```")
      assert.is_true(commit.accept(buf))
      vim.cmd("silent write")
      sh(dir, { "commit", "-q", "-m", "feat: first" })
      h.write(dir .. "/b.txt", "SECOND\n")
      sh(dir, { "add", "b.txt" })
      -- git writes the message file of the next commit while the buffer of the last one is still loaded
      local path = dir .. "/.git/COMMIT_EDITMSG"
      h.write(path, table.concat(TEMPLATE, "\n") .. "\n")
      local later = os.time() + 10
      vim.uv.fs_utime(path, later, later)
      vim.cmd("silent! checktime")
      wait(function()
        return #calls == 2
      end, "no fresh request after the reload")
      assert.equal("", lines(buf)[1])
      local user = calls[2].req.messages[2].content
      assert.matches("%+SECOND", user)
      assert.falsy(user:find("FIRST", 1, true), "not the diff of the previous commit")
      assert.same({}, commit.state(buf).variants)
    end)
    vim.o.autoread = autoread
    assert(ok, err)
  end)
end)
