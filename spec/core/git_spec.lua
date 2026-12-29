local h = require("helpers")

vim.env.GIT_CONFIG_GLOBAL = "/dev/null" -- isolate from the user's git config (hooks, templates, verbose)
vim.env.GIT_CONFIG_NOSYSTEM = "1"

--- Run git synchronously (tests only).
local function sh(dir, args, env)
  local cmd = { "git", "-c", "core.quotepath=off" }
  vim.list_extend(cmd, args)
  local res = vim.system(cmd, { cwd = dir, env = env, text = true }):wait(10000)
  assert(res.code == 0, table.concat(args, " ") .. ": " .. tostring(res.stderr))
  return res.stdout
end

local function repo(name)
  local dir = h.tmpdir(name or "repo")
  sh(dir, { "init", "-q", "-b", "main" })
  sh(dir, { "config", "user.email", "me@example.com" })
  sh(dir, { "config", "user.name", "Me" })
  sh(dir, { "config", "commit.gpgsign", "false" })
  return dir
end

local function commit(dir, file, text, msg, author)
  h.write(dir .. "/" .. file, text)
  sh(dir, { "add", file })
  local args = { "commit", "-q", "-m", msg }
  if author then
    vim.list_extend(args, { "--author", author })
  end
  sh(dir, args)
end

--- Call an async git.* function and wait for its callback.
local function await(fn, ...)
  local out, done = nil, false
  local args = { ... }
  args[#args + 1] = function(...)
    out = { ... }
    done = true
  end
  fn(unpack(args))
  assert(
    vim.wait(10000, function()
      return done
    end, 5),
    "callback never ran"
  )
  return unpack(out)
end

describe("core.git", function()
  local git
  before_each(function()
    h.reset()
    vim.env.GIT_INDEX_FILE = nil
    git = require("slop.core.git")
  end)

  describe("root / git_dir", function()
    it("finds the work tree from a file, a COMMIT_EDITMSG path and a directory", function()
      local dir = repo()
      h.write(dir .. "/src/a.lua", "x")
      assert.equal(dir, git.root(dir .. "/src/a.lua"))
      assert.equal(dir, git.root(dir .. "/.git/COMMIT_EDITMSG"))
      assert.equal(dir .. "/.git", git.git_dir(dir .. "/.git/COMMIT_EDITMSG"))
      assert.equal(dir .. "/.git", git.git_dir(dir .. "/src/a.lua"))
      assert.equal(dir, git.root(dir .. "/src"))
    end)

    it("keeps literal directory names in Git paths and pending commit indexes", function()
      local dir = h.tmpdir("git") .. "/$HOME"
      vim.fn.mkdir(dir, "p")
      sh(dir, { "init", "-q" })
      local gd = dir .. "/.git"
      local msg = gd .. "/COMMIT_EDITMSG"
      h.write(msg, "example\n")
      h.write(gd .. "/next-index-12.lock", "placeholder")
      assert.equal(dir, git.root(msg))
      assert.equal(gd, git.git_dir(msg))
      assert.equal(gd .. "/next-index-12.lock", git.commit_index(dir))
    end)

    it("handles buffers, b:git_dir (fugitive) and fugitive:// names", function()
      local dir = repo()
      local other = h.tmpdir("plain")
      vim.cmd.cd(other)
      h.write(dir .. "/.git/COMMIT_EDITMSG", "\n# comment\n")
      vim.cmd.edit(dir .. "/.git/COMMIT_EDITMSG")
      assert.equal(dir, git.root(0))
      assert.equal(dir, git.root())
      local scratch = vim.api.nvim_create_buf(false, true)
      vim.b[scratch].git_dir = dir .. "/.git"
      assert.equal(dir, git.root(scratch))
      assert.equal(dir, git.root("fugitive://" .. dir .. "/.git//0/src/a.lua"))
    end)

    it("maps a linked worktree's COMMIT_EDITMSG to that worktree", function()
      local dir = repo()
      commit(dir, "a.txt", "a\n", "init")
      local wt = h.tmpdir("wt") .. "/tree"
      sh(dir, { "worktree", "add", "-q", wt })
      local gd = vim.fs.normalize(vim.trim(sh(wt, { "rev-parse", "--absolute-git-dir" })))
      assert.equal(wt, git.root(gd .. "/COMMIT_EDITMSG"))
      assert.equal(gd, git.git_dir(wt .. "/a.txt"))
      assert.equal(wt, git.root(wt .. "/a.txt"))
    end)

    it("returns nil outside a repository", function()
      local other = h.tmpdir("plain")
      vim.cmd.cd(other)
      assert.is_nil(git.root(other .. "/x.txt"))
    end)

    it(
      "uses GIT_DIR / GIT_WORK_TREE exported by `git --git-dir=… --work-tree=… commit` (bare dotfiles repos)",
      function()
        local base = h.tmpdir("dotfiles")
        local gd, home = base .. "/dot.git", base .. "/home"
        vim.fn.mkdir(home, "p")
        sh(base, { "init", "-q", "--bare", gd })
        h.write(home .. "/.vimrc", "set nu\n")
        local env = { GIT_DIR = gd, GIT_WORK_TREE = home }
        sh(home, { "add", ".vimrc" }, env)
        h.write(gd .. "/COMMIT_EDITMSG", "\n# comment\n")
        local cwd = vim.fn.getcwd()
        vim.cmd.cd(home)
        -- git starts the editor in the work tree with a RELATIVE GIT_WORK_TREE
        vim.env.GIT_DIR, vim.env.GIT_WORK_TREE = gd, "."
        local ok, err = pcall(function()
          assert.equal(gd, git.git_dir(gd .. "/COMMIT_EDITMSG"))
          assert.equal(home, git.root(gd .. "/COMMIT_EDITMSG"))
          local diff = await(git.staged_diff, { cwd = git.root(gd .. "/COMMIT_EDITMSG") })
          assert.matches("b/%.vimrc", diff)
        end)
        vim.env.GIT_DIR, vim.env.GIT_WORK_TREE = nil, nil
        vim.cmd.cd(cwd)
        assert(ok, err)
        -- without the environment a bare repository still has no work tree
        assert.is_nil(git.root(gd .. "/COMMIT_EDITMSG"))
      end
    )

    it("a file in a bare git dir has no work tree, whatever repository the cwd is in", function()
      local project = repo("project")
      local base = h.tmpdir("dotfiles")
      local gd = base .. "/cfg.git"
      sh(base, { "init", "-q", "--bare", gd })
      h.write(gd .. "/COMMIT_EDITMSG", "\n# comment\n")
      local cwd = vim.fn.getcwd()
      vim.cmd.cd(project)
      local ok, err = pcall(function()
        -- (an editor that did not inherit GIT_DIR / GIT_WORK_TREE: nvr, flatten.nvim)
        assert.is_nil(git.root(gd .. "/COMMIT_EDITMSG"), "not the repository of the cwd")
        assert.equal(gd, git.git_dir(gd .. "/COMMIT_EDITMSG"))
        vim.cmd.edit(gd .. "/COMMIT_EDITMSG")
        assert.is_nil(git.root(0))
        -- a file outside every repository still maps to the cwd's (scratch gitcommit buffers)
        assert.equal(project, git.root(base .. "/notes.txt"))
      end)
      vim.cmd.cd(cwd)
      assert(ok, err)
    end)

    it("does not throw when the cwd was deleted", function()
      local cwd = vim.fn.getcwd()
      local gone = h.tmpdir("gone")
      vim.uv.chdir(gone)
      vim.uv.fs_rmdir(gone)
      local buf = vim.api.nvim_create_buf(false, true)
      vim.api.nvim_set_current_buf(buf)
      local ok, err = pcall(function()
        assert.is_nil(git.root(0))
        assert.is_nil(git.git_dir(0))
        assert.is_nil(git.root("relative/file.txt"))
        local res = await(git.run, { "--version" }, {})
        assert.not_nil(res.code)
      end)
      vim.uv.chdir(cwd)
      assert(ok, err)
    end)
  end)

  describe("staged_diff", function()
    local dir
    before_each(function()
      dir = repo()
      commit(dir, "a.txt", "one\n", "feat: first")
    end)

    it("returns only staged changes, with a/ b/ prefixes even with odd diff config", function()
      sh(dir, { "config", "diff.mnemonicPrefix", "true" })
      sh(dir, { "config", "diff.noprefix", "true" })
      h.write(dir .. "/a.txt", "one\ntwo\n")
      sh(dir, { "add", "a.txt" })
      h.write(dir .. "/b.txt", "unstaged\n")
      local diff, err = await(git.staged_diff, { cwd = dir })
      assert.is_nil(err)
      assert.matches("diff %-%-git a/a%.txt b/a%.txt", diff)
      assert.matches("\n%+two\n", diff)
      assert.falsy(diff:find("b.txt", 1, true))
    end)

    it("preserves the context sign on blank lines regardless of diff.suppressBlankEmpty", function()
      commit(dir, "a.txt", "one\n\nthree\n", "feat: blank line")
      sh(dir, { "config", "diff.suppressBlankEmpty", "true" })
      h.write(dir .. "/a.txt", "one\n\nnew\n")
      sh(dir, { "add", "a.txt" })
      local diff, err = await(git.staged_diff, { cwd = dir })
      assert.is_nil(err)
      assert.matches("\n one\n \n%-three\n%+new\n", diff)
    end)

    it("overrides custom source and destination prefixes that look like subdirectories", function()
      sh(dir, { "config", "diff.srcPrefix", "a/x/" })
      sh(dir, { "config", "diff.dstPrefix", "b/x/" })
      h.write(dir .. "/a.txt", "two\n")
      sh(dir, { "add", "a.txt" })
      local diff = await(git.staged_diff, { cwd = dir })
      assert.matches("^diff %-%-git a/a%.txt b/a%.txt\n", diff)
      assert.matches("\n%-%-%- a/a%.txt\n%+%+%+ b/a%.txt\n", diff)
    end)

    it("is empty when nothing is staged and falls back to the work tree on request", function()
      h.write(dir .. "/a.txt", "one\nchanged\n")
      assert.equal("", (await(git.staged_diff, { cwd = dir })))
      local diff = await(git.staged_diff, { cwd = dir, worktree = true })
      assert.matches("%+changed", diff)
    end)

    it("honours GIT_INDEX_FILE (opts.env and the inherited environment)", function()
      local idx = h.tmpdir("idx") .. "/index"
      vim.uv.fs_copyfile(dir .. "/.git/index", idx)
      h.write(dir .. "/c.txt", "temp index\n")
      sh(dir, { "add", "c.txt" }, { GIT_INDEX_FILE = idx })
      assert.equal("", (await(git.staged_diff, { cwd = dir })))
      local diff = await(git.staged_diff, { cwd = dir, env = { GIT_INDEX_FILE = idx } })
      assert.matches("b/c%.txt", diff)
      vim.env.GIT_INDEX_FILE = idx
      diff = await(git.staged_diff, { cwd = dir })
      vim.env.GIT_INDEX_FILE = nil
      assert.matches("%+temp index", diff)
    end)

    it("amend diffs the index against the amended commit's parent", function()
      commit(dir, "b.txt", "bee\n", "feat: second")
      h.write(dir .. "/a.txt", "one\nmore\n")
      sh(dir, { "add", "a.txt" })
      local diff = await(git.staged_diff, { cwd = dir, amend = true })
      assert.matches("b/b%.txt", diff, "includes the amended commit's own changes")
      assert.matches("%+more", diff, "and what is staged now")
      local plain = await(git.staged_diff, { cwd = dir })
      assert.falsy(plain:find("b.txt", 1, true))
    end)

    it("amend of a root commit diffs against the empty tree", function()
      local diff = await(git.staged_diff, { cwd = dir, amend = true })
      assert.matches("new file mode", diff)
      assert.matches("%+one", diff)
    end)

    it("works on an unborn branch", function()
      local fresh = repo("fresh")
      h.write(fresh .. "/n.txt", "new\n")
      sh(fresh, { "add", "n.txt" })
      local diff = await(git.staged_diff, { cwd = fresh })
      assert.matches("%+new", diff)
    end)

    it("reports git errors", function()
      local other = h.tmpdir("plain")
      local diff, err = await(git.staged_diff, { cwd = other })
      assert.is_nil(diff)
      assert.matches("git diff failed", err)
    end)

    it("uses the index lock of a commit in progress when GIT_INDEX_FILE was not inherited (remote editors)", function()
      h.write(dir .. "/b.txt", "staged\n")
      sh(dir, { "add", "b.txt" })
      -- `git commit -a` in progress: the index to commit is .git/index.lock (written before COMMIT_EDITMSG)
      local lock = dir .. "/.git/index.lock"
      vim.uv.fs_copyfile(dir .. "/.git/index", lock)
      h.write(dir .. "/a.txt", "one\ncommitted by -a\n")
      sh(dir, { "add", "a.txt" }, { GIT_INDEX_FILE = lock })
      h.write(dir .. "/.git/COMMIT_EDITMSG", "\n# Please enter the commit message\n")
      assert.equal(lock, git.commit_index(dir))
      local diff = await(git.staged_diff, { cwd = dir })
      assert.matches("b/a%.txt", diff)
      assert.matches("b/b%.txt", diff)
      -- an inherited GIT_INDEX_FILE wins (the local-editor case)
      vim.env.GIT_INDEX_FILE = dir .. "/.git/index"
      assert.is_nil(git.commit_index(dir))
      diff = await(git.staged_diff, { cwd = dir })
      vim.env.GIT_INDEX_FILE = nil
      assert.falsy(diff:find("a.txt", 1, true))
      -- `git commit <paths>`: next-index-<pid>.lock is preferred over index.lock
      local next_index = dir .. "/.git/next-index-4242.lock"
      vim.uv.fs_copyfile(lock, next_index)
      assert.equal(next_index, git.commit_index(dir))
      os.remove(next_index)
      -- a stale lock (much older than COMMIT_EDITMSG) is ignored
      local old = os.time() - 3600
      vim.uv.fs_utime(lock, old, old)
      assert.is_nil(git.commit_index(dir))
      -- a still-present unreadable candidate falls back to the default index
      h.write(lock, "not an index")
      diff = await(git.staged_diff, { cwd = dir })
      assert.matches("b/b%.txt", diff)
      assert.falsy(diff:find("a.txt", 1, true))
      os.remove(lock)
    end)

    it("discards a successful deletion diff if the selected commit lock vanishes during spawn", function()
      h.write(dir .. "/.git/COMMIT_EDITMSG", "\n# commit\n")
      local run = git.run
      local lock, attempts
      git.run = function(args, opts, cb)
        if args[1] == "diff" then
          attempts = attempts + 1
          if opts.env and opts.env.GIT_INDEX_FILE == lock then
            assert(vim.uv.fs_unlink(lock))
          end
        end
        return run(args, opts, cb)
      end
      for _, filename in ipairs({ "index.lock", "next-index-42.lock" }) do
        lock, attempts = dir .. "/.git/" .. filename, 0
        assert(vim.uv.fs_copyfile(dir .. "/.git/index", lock))
        local diff, err = await(git.staged_diff, { cwd = dir })
        assert.is_nil(diff)
        assert.matches("index lock disappeared", err)
        assert.equal(1, attempts, "never retry against a different index")
        diff, err = await(git.staged_diff, { cwd = dir, env = { GIT_INDEX_FILE = lock } })
        assert.is_nil(diff)
        assert.matches("index lock disappeared", err)
        assert.equal(1, attempts, "do not run git with an already missing pinned lock")
      end
    end)

    it("amend in a shallow clone whose parent is missing shows what is staged, not the whole repository", function()
      for i = 1, 4 do
        h.write(dir .. "/file" .. i .. ".txt", "content " .. i .. "\n")
      end
      sh(dir, { "add", "." })
      sh(dir, { "commit", "-q", "-m", "feat: many files" })
      commit(dir, "a.txt", "one\nsmall fix\n", "fix: small")
      local clone = h.tmpdir("shallow") .. "/clone"
      sh(dir, { "clone", "-q", "--depth", "1", "file://" .. dir, clone })
      sh(clone, { "config", "user.email", "me@example.com" })
      sh(clone, { "config", "user.name", "Me" })
      -- nothing staged: the changes of the amended commit itself cannot be known
      local diff, err = await(git.staged_diff, { cwd = clone, amend = true })
      assert.is_nil(diff)
      assert.matches("shallow clone", err)
      h.write(clone .. "/a.txt", "one\nsmall fix\ntypo\n")
      sh(clone, { "add", "a.txt" })
      diff, err = await(git.staged_diff, { cwd = clone, amend = true })
      assert.is_nil(err)
      assert.matches("%+typo", diff)
      assert.falsy(diff:find("file1.txt", 1, true), "the rest of the repository is not new")
      assert.falsy(diff:find("new file mode", 1, true))
    end)

    it("amend of a root commit in a SHA-256 repository uses that format's empty tree", function()
      local d = h.tmpdir("sha256")
      local init = vim.system({ "git", "init", "-q", "-b", "main", "--object-format=sha256", d }):wait()
      if init.code ~= 0 then
        return -- git without SHA-256 support
      end
      sh(d, { "config", "user.email", "me@example.com" })
      sh(d, { "config", "user.name", "Me" })
      sh(d, { "config", "commit.gpgsign", "false" })
      commit(d, "a.txt", "one\n", "root")
      h.write(d .. "/a.txt", "one\ntwo\n")
      sh(d, { "add", "a.txt" })
      local diff, err = await(git.staged_diff, { cwd = d, amend = true })
      assert.is_nil(err)
      assert.matches("new file mode", diff)
      assert.matches("%+two", diff)
      local wdiff, werr = await(git.staged_diff, { cwd = d, worktree = true })
      assert.is_nil(werr)
      assert.matches("%+two", wdiff)
    end)
  end)

  describe("branch / log / config", function()
    it("branch: name, unborn and detached", function()
      local dir = repo()
      assert.equal("main", (await(git.branch, { cwd = dir })))
      commit(dir, "a.txt", "a\n", "init")
      sh(dir, { "checkout", "-q", "-b", "feat/JIRA-1-thing" })
      assert.equal("feat/JIRA-1-thing", (await(git.branch, { cwd = dir })))
      sh(dir, { "checkout", "-q", "--detach" })
      local b, err = await(git.branch, { cwd = dir })
      assert.is_nil(b)
      assert.is_nil(err)
    end)

    it("log returns subjects newest first and {} for an unborn HEAD", function()
      local dir = repo()
      assert.same({}, (await(git.log, { cwd = dir })))
      commit(dir, "a.txt", "1\n", "feat: one\n\nbody")
      commit(dir, "a.txt", "2\n", "fix: two")
      commit(dir, "a.txt", "3\n", "docs: three")
      assert.same({ "docs: three", "fix: two" }, (await(git.log, { cwd = dir, n = 2 })))
      assert.same({}, (await(git.log, { cwd = dir, n = 0 })))
    end)

    it("recent_commits splits the user's own subjects from the repository's", function()
      local dir = repo()
      commit(dir, "a.txt", "1\n", "chore: theirs", "Other <other@example.com>")
      commit(dir, "a.txt", "2\n", "feat: mine")
      commit(dir, "a.txt", "3\n", "fix: theirs again", "Other <other@example.com>")
      local rc = await(git.recent_commits, { cwd = dir, n = 5 })
      assert.same({ "feat: mine" }, rc.user)
      assert.same({ "fix: theirs again", "feat: mine", "chore: theirs" }, rc.repo)
    end)

    it("config_get returns values and nil when unset", function()
      local dir = repo()
      assert.equal("me@example.com", (await(git.config_get, "user.email", { cwd = dir })))
      local v, err = await(git.config_get, "slop.nothing", { cwd = dir })
      assert.is_nil(v)
      assert.is_nil(err)
    end)

    it("log / head_message ignore log.showSignature (signed commits)", function()
      if vim.fn.executable("ssh-keygen") == 0 then
        return
      end
      local dir = repo()
      local key = h.tmpdir("sshkey") .. "/key"
      assert(
        vim.system({ "ssh-keygen", "-q", "-t", "ed25519", "-N", "", "-f", key, "-C", "me@example.com" }):wait().code
          == 0
      )
      h.write(key .. ".allowed", "me@example.com " .. vim.fn.readfile(key .. ".pub")[1] .. "\n")
      sh(dir, { "config", "gpg.format", "ssh" })
      sh(dir, { "config", "user.signingkey", key })
      sh(dir, { "config", "gpg.ssh.allowedSignersFile", key .. ".allowed" })
      sh(dir, { "config", "commit.gpgsign", "true" })
      commit(dir, "a.txt", "1\n", "feat: one")
      commit(dir, "a.txt", "2\n", "fix: two\n\nbody")
      sh(dir, { "config", "log.showSignature", "true" })
      assert.matches("[Ss]ignature", sh(dir, { "log", "-1", "--format=%s" }), "precondition: git prints signatures")
      assert.same({ "fix: two", "feat: one" }, (await(git.log, { cwd = dir })))
      assert.equal("fix: two\n\nbody", vim.trim(await(git.head_message, { cwd = dir })))
    end)

    it("uses_textconv: only a path whose diff driver has a textconv filter", function()
      local dir = repo()
      commit(dir, "a.txt", "a\n", "init")
      assert.is_false((await(git.uses_textconv, { "a.txt", "prod.enc" }, { cwd = dir })), "no driver configured")
      sh(dir, { "config", "diff.vault.textconv", "cat" })
      assert.is_false((await(git.uses_textconv, { "a.txt", "prod.enc" }, { cwd = dir })), "no path uses the driver")
      h.write(dir .. "/.gitattributes", "*.enc diff=vault\n*.lua diff=lua\n")
      assert.is_true((await(git.uses_textconv, { "a.txt", "prod.enc" }, { cwd = dir })))
      assert.is_false((await(git.uses_textconv, { "a.txt", "x.lua" }, { cwd = dir })), "a driver without textconv")
      -- no work tree to read .gitattributes from (git runs in a bare git dir): any driver counts
      assert.is_true((await(git.uses_textconv, { "a.txt" }, { cwd = dir, bare = true })))
      sh(dir, { "config", "--unset", "diff.vault.textconv" })
      assert.is_false((await(git.uses_textconv, { "prod.enc" }, { cwd = dir, bare = true })))
    end)

    it("head_message returns HEAD's full message", function()
      local dir = repo()
      assert.is_nil((await(git.head_message, { cwd = dir })))
      commit(dir, "a.txt", "1\n", "feat: one\n\nbody line")
      assert.equal("feat: one\n\nbody line", vim.trim(await(git.head_message, { cwd = dir })))
    end)

    it("run() passes stdin and calls back on the main loop", function()
      local dir = repo()
      local res = await(git.run, { "hash-object", "--stdin" }, { cwd = dir, stdin = "hello\n" })
      assert.equal(0, res.code)
      assert.equal("ce013625030ba8dba906f756967f9e9ca394464a", vim.trim(res.stdout))
      local fast
      git.run({ "--version" }, { cwd = dir }, function()
        fast = vim.in_fast_event()
      end)
      vim.wait(5000, function()
        return fast ~= nil
      end)
      assert.is_false(fast)
    end)
  end)

  describe("parent_amend", function()
    it("detects a `git commit --amend` ancestor process", function()
      if not vim.uv.fs_stat("/proc/self") then
        return
      end
      local p = vim.system({ "bash", "-c", "exec -a git sh -c 'sleep 5; :' x commit --amend" })
      vim.wait(100)
      assert.is_true(git.parent_amend(p.pid))
      p:kill(9)
      local q = vim.system({ "bash", "-c", "exec -a git sh -c 'sleep 5; :' x commit -v" })
      vim.wait(100)
      assert.is_false(git.parent_amend(q.pid))
      q:kill(9)
      assert.is_false(git.parent_amend())
    end)

    it("also tells whether a `git commit` process was found at all (its command line is the answer then)", function()
      if not vim.uv.fs_stat("/proc/self") then
        return
      end
      local p = vim.system({ "bash", "-c", "exec -a git sh -c 'sleep 5; :' x commit --amend" })
      -- `git commit -c HEAD` reuses HEAD's message for a NEW commit
      local q = vim.system({ "bash", "-c", "exec -a git sh -c 'sleep 5; :' x commit -c HEAD" })
      vim.wait(100)
      assert.same({ true, true }, { git.parent_amend(p.pid) })
      assert.same({ false, true }, { git.parent_amend(q.pid) })
      p:kill(9)
      q:kill(9)
      assert.same({ false, false }, { git.parent_amend() }, "no git commit ancestor: nothing is known")
    end)
  end)

  describe("parse_commit_buffer", function()
    local SC = "# ------------------------ >8 ------------------------"

    it("treats a template with only comments as empty", function()
      local r = git.parse_commit_buffer({
        "",
        "# Please enter the commit message for your changes. Lines starting",
        "# with '#' will be ignored.",
        "#",
        "# On branch main",
      })
      assert.is_true(r.empty)
      assert.same({}, r.message)
      assert.equal("#", r.comment_char)
      assert.equal(2, r.first_comment)
      assert.is_nil(r.scissors)
      assert.is_nil(r.diff)
    end)

    it("returns the message without comments and blank edges", function()
      local r = git.parse_commit_buffer({ "", "feat: x  ", "", "body", "", "# comment", "" })
      assert.is_false(r.empty)
      assert.same({ "feat: x", "", "body" }, r.message)
    end)

    it("extracts the verbose diff below the scissors (commit -v)", function()
      local r = git.parse_commit_buffer({
        "",
        "# Please enter the commit message",
        SC,
        "# Do not modify or remove the line above.",
        "# Everything below it will be ignored.",
        "diff --git a/a.txt b/a.txt",
        "index 5626abf..814f4a4 100644",
        "--- a/a.txt",
        "+++ b/a.txt",
        "@@ -1 +1,2 @@",
        " one",
        "+# not a comment inside the diff",
        "",
      })
      assert.is_true(r.empty)
      assert.equal(3, r.scissors)
      assert.equal(
        "diff --git a/a.txt b/a.txt\nindex 5626abf..814f4a4 100644\n--- a/a.txt\n+++ b/a.txt\n@@ -1 +1,2 @@\n one\n+# not a comment inside the diff\n",
        r.diff
      )
    end)

    it("keeps only the staged part of commit -vv and normalises mnemonic prefixes", function()
      local r = git.parse_commit_buffer({
        "fix: thing",
        SC,
        "# Do not modify or remove the line above.",
        "# Changes to be committed:",
        "diff --git c/a.txt i/a.txt",
        "--- c/a.txt",
        "+++ i/a.txt",
        "@@ -1 +1 @@",
        "--- c/not-a-header",
        "+new",
        "# --------------------------------------------------",
        "# Changes not staged for commit:",
        "diff --git i/b.txt w/b.txt",
        "+unstaged",
      })
      assert.same({ "fix: thing" }, r.message)
      assert.equal(
        "diff --git a/a.txt b/a.txt\n--- a/a.txt\n+++ b/a.txt\n@@ -1 +1 @@\n--- c/not-a-header\n+new\n",
        r.diff
      )
    end)

    it("refuses diffs whose headers it cannot read (diff.noprefix)", function()
      local r = git.parse_commit_buffer({ "", SC, "diff --git a.txt a.txt", "--- a.txt", "+++ a.txt" })
      assert.is_nil(r.diff)
      assert.matches("unrecognised diff header", r.diff_error)
    end)

    it("rejects unprefixed directories, ambiguous paths and inconsistent patch headers", function()
      for _, body in ipairs({
        { "diff --git x/file x/file" },
        { "diff --git a/file a/file" },
        { "diff --git a/file i/file" },
        { "diff --git a/part b/file b/part b/file" },
        { "diff --git a/file b/file", "rename from a/file", "rename to b/file" },
        { "diff --git a/file b/file", "--- a/file", "+++ b/other" },
        { "diff --git a/../file b/../file" },
      }) do
        local r = git.parse_commit_buffer(vim.list_extend({ "", SC }, body))
        assert.is_nil(r.diff, vim.inspect(body))
        assert.not_nil(r.diff_error)
      end
      local r = git.parse_commit_buffer({ "", SC, "diff --git c/a file i/a file", "--- c/a file\t", "+++ i/a file\t" })
      assert.equal("diff --git a/a file b/a file\n--- a/a file\t\n+++ b/a file\t\n", r.diff)
    end)

    it("declines the sole unstaged section of commit -vv without relying on the language of git status", function()
      local r = git.parse_commit_buffer({ "", SC, "diff --git i/file w/file", "+local" })
      assert.is_nil(r.diff)
      r = git.parse_commit_buffer({ "", SC, "# " .. ("-"):rep(50), "# Lokale Änderungen:", "diff --git a/x b/x" })
      assert.is_nil(r.diff)
      assert.matches("unstaged", r.diff_error)
    end)

    it("honours another comment char (from the scissors line or opts)", function()
      local lines =
        { "", "; Please enter", "; ------------------------ >8 ------------------------", "diff --git a/x b/x" }
      local r = git.parse_commit_buffer(lines)
      assert.equal(";", r.comment_char)
      assert.is_true(r.empty)
      assert.equal(3, r.scissors)
      r = git.parse_commit_buffer({ "# a real line", "; comment" }, { comment_char = ";" })
      assert.same({ "# a real line" }, r.message)
    end)

    it("core.commentChar=@: a hunk header is no comment (the verbose diff is not cut there)", function()
      local lines = {
        "",
        "@ Please enter the commit message",
        "@ ------------------------ >8 ------------------------",
        "@ Do not modify or remove the line above.",
        "diff --git c/a.txt i/a.txt",
        "--- c/a.txt",
        "+++ i/a.txt",
        "@@ -1 +1,2 @@",
        " one",
        "+two",
        "diff --git c/n.txt i/n.txt",
        "--- /dev/null",
        "+++ i/n.txt",
        "@@ -0,0 +1 @@",
        "+new",
        "@ --------------------------------------------------",
        "@ Changes not staged for commit:",
        "diff --git i/b.txt w/b.txt",
        "+unstaged",
      }
      local r = git.parse_commit_buffer(lines)
      assert.equal("@", r.comment_char)
      assert.is_true(r.empty)
      assert.equal(
        "diff --git a/a.txt b/a.txt\n--- a/a.txt\n+++ b/a.txt\n@@ -1 +1,2 @@\n one\n+two\n"
          .. "diff --git a/n.txt b/n.txt\n--- /dev/null\n+++ b/n.txt\n@@ -0,0 +1 @@\n+new\n",
        r.diff
      )
    end)

    it("diff = false leaves the scissors section alone", function()
      local r = git.parse_commit_buffer({ "msg", SC, "diff --git a/a.txt b/a.txt", "+x" }, { diff = false })
      assert.same({ "msg" }, r.message)
      assert.equal(2, r.scissors)
      assert.is_nil(r.diff)
    end)

    it("finds the first empty line and the sign-off trailers that close the message", function()
      -- `git commit -s`
      local r = git.parse_commit_buffer({ "", "", "Signed-off-by: Me <me@example.com>", "", "# Please enter" })
      assert.is_false(r.empty)
      assert.is_true(r.only_trailers)
      assert.same({ 3, 3 }, r.trailers)
      assert.equal(1, r.first_blank)
      -- a message with trailers
      r = git.parse_commit_buffer({
        "feat: x",
        "",
        "Body.",
        "",
        "Co-authored-by: A <a@example.com>",
        "# a comment between",
        "signed-off-by: Me <me@example.com>",
        "",
        "# Please enter",
      })
      assert.is_false(r.only_trailers)
      assert.same({ 5, 7 }, r.trailers)
      assert.equal(2, r.first_blank)
      -- a subject has the same shape as a trailer: only sign-off style tokens count
      r = git.parse_commit_buffer({ "fix: typo", "", "# Please enter" })
      assert.is_false(r.only_trailers)
      assert.is_nil(r.trailers)
      r = git.parse_commit_buffer({ "Change-Id: I0123456789abcdef", "# Please enter" })
      assert.is_true(r.only_trailers)
      assert.is_nil(r.first_blank, "no empty line above the trailers")
      -- trailers glued to text are part of that paragraph
      r = git.parse_commit_buffer({ "feat: x", "Signed-off-by: Me <me@example.com>" })
      assert.is_nil(r.trailers)
      -- comment-only template: the empty line git puts after it
      r = git.parse_commit_buffer({ "# <type>: <subject>", "#", "", "# Please enter", SC, "", "diff --git a/x b/x" })
      assert.is_true(r.empty)
      assert.equal(3, r.first_blank)
      r = git.parse_commit_buffer({ "# only", "# comments", SC, "", "diff --git a/x b/x" })
      assert.is_nil(r.first_blank, "empty lines below the scissors do not count")
    end)

    it("preserves mixed trailer paragraphs without treating ordinary trailers as an empty message", function()
      local sign = "Signed-off-by: Me <me@example.com>"
      local r = git.parse_commit_buffer({ "Subject", "", "Fixes: #12", sign, "Refs: other", "  continued", "# end" })
      assert.same({ 3, 6 }, r.trailers)
      assert.is_false(r.only_trailers)
      r = git.parse_commit_buffer({ "", "", "Fixes: #12", sign })
      assert.same({ 3, 4 }, r.trailers)
      assert.is_false(r.only_trailers)
      assert.is_nil(git.parse_commit_buffer({ "Subject", "", "Ordinary paragraph", sign }).trailers)
      assert.is_nil(git.parse_commit_buffer({ "Subject", "", "Fixes: #12" }).trailers)
      local picked = "(cherry picked from commit " .. ("a"):rep(64) .. ")"
      r = git.parse_commit_buffer({ "Subject", "", picked, sign })
      assert.same({ 3, 4 }, r.trailers)
      assert.is_false(r.only_trailers)
      assert.is_nil(git.parse_commit_buffer({ "Subject", "", "(a parenthetical comment)", sign }).trailers)
    end)
  end)

  describe("split_diff", function()
    it("splits sections and counts changes", function()
      local diff = table.concat({
        "diff --git a/a.txt b/a.txt",
        "--- a/a.txt",
        "+++ b/a.txt",
        "@@ -1,2 +1,2 @@",
        "-old",
        "+new",
        "+more",
        " ctx",
        "diff --git a/old.txt b/new.txt",
        "similarity index 90%",
        "rename from old.txt",
        "rename to new.txt",
        "diff --git a/img.png b/img.png",
        "Binary files a/img.png and b/img.png differ",
        "",
      }, "\n")
      local files = git.split_diff(diff)
      assert.equal(3, #files)
      assert.equal("a.txt", files[1].path)
      assert.equal(2, files[1].added)
      assert.equal(1, files[1].removed)
      assert.equal("new.txt", files[2].path)
      assert.equal("old.txt", files[2].old_path)
      assert.is_true(files[3].binary)
      assert.equal(diff, files[1].text .. files[2].text .. files[3].text)
    end)

    it("reads the names git C-quoted in the headers", function()
      local diff = table.concat({
        'diff --git "a/we\\"ird.txt" "b/we\\"ird.txt"',
        "--- /dev/null",
        '+++ "b/we\\"ird.txt"',
        "@@ -0,0 +1 @@",
        "+x",
        'diff --git "a/caf\\303\\251 \\303\\274.txt" "b/tab\\there.txt"',
        "similarity index 100%",
        'rename from "caf\\303\\251 \\303\\274.txt"',
        'rename to "tab\\there.txt"',
        "diff --git a/plain.txt b/plain.txt",
        "@@ -1 +1 @@",
        "-a",
        "+b",
        "",
      }, "\n")
      local files = git.split_diff(diff)
      assert.equal(3, #files)
      assert.equal('we"ird.txt', files[1].path)
      assert.is_nil(files[1].old_path)
      assert.equal(1, files[1].added)
      assert.equal("tab\there.txt", files[2].path)
      assert.equal("café ü.txt", files[2].old_path)
      assert.equal("plain.txt", files[3].path)
      assert.equal(diff, files[1].text .. files[2].text .. files[3].text, "the sections keep git's lines")
    end)
  end)
end)
