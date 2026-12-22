local h = require("helpers")

describe("project", function()
  local project, root
  before_each(function()
    h.reset()
    project = require("slop.core.project")
    root = h.tmpdir("proj")
    vim.fn.mkdir(root .. "/.git", "p")
    vim.fn.mkdir(root .. "/src/deep", "p")
  end)

  it("finds the root from a buffer path via markers", function()
    h.write(root .. "/src/deep/file.lua", "x")
    vim.cmd.edit(root .. "/src/deep/file.lua")
    assert.equal(root, project.root())
    assert.equal(root, project.root(0))
  end)

  it("falls back to cwd for unnamed buffers / no markers", function()
    local plain = h.tmpdir("plain")
    vim.cmd.cd(plain)
    vim.cmd.enew()
    assert.equal(plain, project.root())
    vim.cmd.cd(root .. "/src")
    assert.equal(root, project.root())
  end)

  it("honours custom root markers", function()
    require("slop.config").setup({ project = { root_markers = { "marker.txt" } } })
    h.write(root .. "/src/marker.txt", "")
    h.write(root .. "/src/deep/a.lua", "")
    vim.cmd.edit(root .. "/src/deep/a.lua")
    assert.equal(root .. "/src", project.root())
  end)

  it("dir() and file() resolve inside <root>/.nvim", function()
    assert.equal(root .. "/.nvim/commit.md", project.dir({ root = root }, "commit.md"))
    assert.is_nil(project.file("commit.md", { root = root }))
    h.write(root .. "/.nvim/commit.md", "rules")
    assert.equal(root .. "/.nvim/commit.md", project.file("commit.md", { root = root }))
  end)

  it("uses cwd for help files from another repository", function()
    local other = h.tmpdir("help")
    vim.fn.mkdir(other .. "/.git", "p")
    h.write(other .. "/doc/intro.txt", "help")
    vim.cmd.cd(root)
    vim.cmd.edit(other .. "/doc/intro.txt")
    vim.bo.buftype = "help"
    assert.equal(root, project.root())
    vim.cmd.enew()
  end)

  it("rejects links at any component and paths outside the project", function()
    local other = h.tmpdir("other")
    h.write(other .. "/slop/commit.md", "external")
    assert.truthy(vim.uv.fs_symlink(other, root .. "/.config"))
    require("slop.config").setup({ project = { dir = ".config/slop" } })
    local opts = { root = root }
    assert.is_nil(project.checked_dir(opts))
    assert.is_nil(project.file("commit.md", opts))
    assert.has_error(function()
      project.state("marks", "marks.json", opts)
    end, "symbolic link")
    assert.is_nil(vim.uv.fs_stat(other .. "/slop/state"))
    require("slop.config").setup({})
    vim.fn.mkdir(root .. "/.nvim", "p")
    assert.truthy(vim.uv.fs_symlink(other .. "/slop", root .. "/.nvim/link"))
    assert.truthy(vim.uv.fs_symlink(other .. "/slop/commit.md", root .. "/.nvim/commit.md"))
    assert.is_nil(project.file("link/commit.md", opts))
    assert.is_nil(project.file("commit.md", opts))
    h.write(root .. "/file", "not a convention")
    assert.is_nil(project.file("../file", opts))
  end)

  it("uses the same canonical project directory for reads and writes with a leading ./", function()
    require("slop.config").setup({ project = { dir = "./.nvim" } })
    local opts = { root = root }
    assert.equal(project.checked_dir(opts), project.dir(opts))
    assert.equal(project.state("marks", "marks.json", opts), project.dir(opts, "state", "marks", "marks.json"))
  end)

  it("state() creates dirs lazily and ignores itself inside state/", function()
    local p = project.state("rest", "cookies.txt", { root = root })
    assert.equal(root .. "/.nvim/state/rest/cookies.txt", p)
    assert.truthy(vim.uv.fs_stat(root .. "/.nvim/state/rest"))
    assert.is_nil(vim.uv.fs_stat(p), "file itself is not created")
    assert.equal("*\n", h.read(root .. "/.nvim/state/.gitignore"))
    project.state("term", nil, { root = root })
    assert.equal("*\n", h.read(root .. "/.nvim/state/.gitignore"))
    assert.is_nil(h.read(root .. "/.nvim/.gitignore"))
  end)

  it("state() leaves an existing .nvim/.gitignore alone", function()
    h.write(root .. "/.nvim/.gitignore", "secret.md")
    project.state("x", nil, { root = root })
    assert.equal("secret.md", h.read(root .. "/.nvim/.gitignore"))
  end)

  it("saving generated state between git stash -u and pop leaves the stash restorable", function()
    local repo = h.tmpdir("stash")
    local function git(...)
      local r = vim.system({ "git", ... }, { cwd = repo, text = true }):wait()
      assert.equal(0, r.code, r.stderr)
      return r.stdout
    end
    git("init", "-q")
    git("config", "user.name", "Test")
    git("config", "user.email", "test@example.com")
    git("-c", "commit.gpgsign=false", "commit", "-qm", "base", "--allow-empty")
    local opts = { root = repo }
    local marks = project.state("marks", "marks.json", opts)
    h.write(marks, "{}")
    assert.equal("", git("status", "--porcelain"))
    h.write(repo .. "/.nvim/.gitignore", "state/\n")
    git("stash", "push", "-u")
    project.state("marks", "marks.json", opts)
    assert.equal("", git("status", "--porcelain"))
    git("stash", "pop")
    assert.equal("state/\n", h.read(repo .. "/.nvim/.gitignore"))
    assert.equal("{}", h.read(marks))
  end)

  it("write_json/read_json round-trip atomically", function()
    local p = project.state("rest", "history.json", { root = root })
    assert.is_true(project.write_json(p, { b = { 1, 2 }, a = "x" }))
    assert.are.same({ a = "x", b = { 1, 2 } }, project.read_json(p))
    assert.is_true(project.write_json(p, { v = 2 }))
    assert.are.same({ v = 2 }, project.read_json(p))
    local leftovers = vim.fn.glob(p .. ".tmp.*", false, true)
    assert.are.same({}, leftovers)
  end)

  it("read_json reports missing and invalid files", function()
    local data, err = project.read_json(root .. "/nope.json")
    assert.is_nil(data)
    assert.truthy(err)
    h.write(root .. "/bad.json", "{nope")
    data, err = project.read_json(root .. "/bad.json")
    assert.is_nil(data)
    assert.matches("invalid json", err)
  end)

  it("write_file creates parent directories", function()
    assert.is_true(project.write_file(root .. "/a/b/c.txt", "hi"))
    assert.equal("hi", h.read(root .. "/a/b/c.txt"))
  end)

  it("root() and the fallback keep `$NAME` in a directory name (no environment variable)", function()
    vim.env.SLOP_PROJECT_TEST = "expanded"
    local odd = root .. "/pkg.$SLOP_PROJECT_TEST"
    vim.fn.mkdir(odd .. "/.git", "p")
    h.write(odd .. "/a.lua", "x")
    vim.cmd.edit(vim.fn.fnameescape(odd .. "/a.lua"))
    local got = project.root()
    vim.env.SLOP_PROJECT_TEST = nil
    assert.equal(odd, got)
  end)

  it("root() does not fail when the working directory was removed", function()
    -- getcwd() is "" then, and vim.fs.root() asserts on a path that is relative to it
    local gone, plain = h.tmpdir("gone"), h.tmpdir("plain")
    h.write(root .. "/src/deep/file.lua", "x")
    h.write(plain .. "/x.txt", "x")
    vim.cmd.cd(gone)
    vim.fn.delete(gone, "d")
    local ok, err = pcall(function()
      assert.equal("", vim.fn.getcwd())
      vim.cmd.enew()
      assert.equal(vim.fs.normalize(vim.uv.os_homedir()), project.root(), "no file, no cwd: the home directory")
      vim.cmd.edit(root .. "/src/deep/file.lua")
      assert.equal(root, project.root(), "the root of the buffer's file")
      vim.cmd.edit(plain .. "/x.txt")
      assert.equal(plain, project.root(), "no root marker: the directory of the file")
    end)
    vim.cmd.cd(root)
    assert(ok, err)
  end)

  it("state() protects an existing state folder and preserves prior rules", function()
    -- shipped with a repository, without a .gitignore: what slop writes there must not end up in a commit
    vim.fn.mkdir(root .. "/.nvim/state/rest", "p")
    project.state("rest", nil, { root = root })
    assert.equal("*\n", h.read(root .. "/.nvim/state/.gitignore"))
    h.write(root .. "/.nvim/.gitignore", "state/\n!state/\n")
    h.write(root .. "/.nvim/state/.gitignore", "*\n!rest/\n")
    project.state("rest", nil, { root = root })
    assert.equal("state/\n!state/\n", h.read(root .. "/.nvim/.gitignore"))
    assert.equal("*\n!rest/\n*\n", h.read(root .. "/.nvim/state/.gitignore"))
    -- other patterns that cover it are left alone
    for _, text in ipairs({ "*\n", "/state\n", "# mine\nstate/*\n" }) do
      h.write(root .. "/.nvim/.gitignore", text)
      project.state("rest", nil, { root = root })
      assert.equal(text, h.read(root .. "/.nvim/.gitignore"))
    end
  end)

  it("state() replaces a symlinked state/.gitignore without copying what is behind the link", function()
    -- git does not follow it, and a cloned repository may ship it as a link to a private file of the user:
    -- appended to, its text would end up in a file that gets committed
    local secret = h.tmpdir("home") .. "/id_key"
    h.write(secret, "PRIVATE KEY\n")
    vim.fn.mkdir(root .. "/.nvim/state", "p")
    assert.truthy(vim.uv.fs_symlink(secret, root .. "/.nvim/state/.gitignore"))
    project.state("rest", nil, { root = root })
    assert.equal("file", vim.uv.fs_lstat(root .. "/.nvim/state/.gitignore").type)
    assert.equal("*\n", h.read(root .. "/.nvim/state/.gitignore"))
    assert.equal("PRIVATE KEY\n", h.read(secret))
  end)

  it("state() does not follow a symlinked state/ or state/<module> (a cloned repository may ship them)", function()
    local elsewhere = h.tmpdir("elsewhere")
    vim.fn.mkdir(root .. "/.nvim/state", "p")
    assert.truthy(vim.uv.fs_symlink(elsewhere, root .. "/.nvim/state/marks"))
    assert.has_error(function()
      project.state("marks", "marks.json", { root = root })
    end, "state/marks is a symbolic link")
    -- the other modules of that project are not affected
    assert.equal(root .. "/.nvim/state/rest", project.state("rest", nil, { root = root }))
    local other = h.tmpdir("other")
    vim.fn.mkdir(other .. "/.nvim", "p")
    assert.truthy(vim.uv.fs_symlink(elsewhere, other .. "/.nvim/state"))
    assert.has_error(function()
      project.state("rest", nil, { root = other })
    end, "state is a symbolic link")
    assert.are.same({}, vim.fn.readdir(elsewhere), "nothing was created behind the links")
    -- an error without a Lua source position (callers show it)
    local ok, err = pcall(project.state, "rest", nil, { root = other })
    assert.is_false(ok)
    assert.matches("^" .. vim.pesc(other) .. "/%.nvim/state is a symbolic link", err)
  end)

  it("write_file keeps the old file when not every byte could be written, or fsync / close failed", function()
    local uv = vim.uv
    local fs_write, fs_fsync, fs_close = uv.fs_write, uv.fs_fsync, uv.fs_close
    local p = root .. "/.nvim/state/marks/marks.json"
    local old, new = ("old "):rep(200), ("new "):rep(300)
    assert.is_true(project.write_file(p, old))
    local ok, err = pcall(function()
      local function leftovers()
        return vim.fn.glob(p .. ".tmp.*", false, true)
      end
      -- a disk that takes 10 more bytes and is full then (a short write is no error of write(2))
      local calls = 0
      uv.fs_write = function(fd, data, offset)
        calls = calls + 1
        if calls == 1 then
          return fs_write(fd, data:sub(1, 10), offset)
        end
        return nil, "ENOSPC: no space left on device", "ENOSPC"
      end
      local wrote, werr = project.write_file(p, new)
      assert.is_false(wrote)
      assert.matches("ENOSPC", werr)
      assert.equal(old, h.read(p), "the good file is kept")
      assert.are.same({}, leftovers())
      -- a write that the kernel takes in two parts is completed
      calls = 0
      uv.fs_write = function(fd, data, offset)
        calls = calls + 1
        return fs_write(fd, calls == 1 and data:sub(1, 10) or data, offset)
      end
      assert.is_true(project.write_file(p, new))
      assert.equal(new, h.read(p))
      assert.equal(2, calls)
      uv.fs_write = fs_write
      -- nothing is written at all: an error, not an endless loop
      uv.fs_write = function()
        return 0
      end
      wrote, werr = project.write_file(p, old)
      assert.is_false(wrote)
      assert.matches("short write", werr)
      uv.fs_write = fs_write
      -- the data did not reach the disk
      uv.fs_fsync = function()
        return nil, "EIO: i/o error", "EIO"
      end
      wrote, werr = project.write_json(p, { a = 1 })
      assert.is_false(wrote)
      assert.matches("EIO", werr)
      -- (a filesystem without fsync is fine)
      uv.fs_fsync = function()
        return nil, "EINVAL: invalid argument", "EINVAL"
      end
      assert.is_true(project.write_file(p, new .. "!"))
      uv.fs_fsync = fs_fsync
      uv.fs_close = function(fd)
        fs_close(fd)
        return nil, "EDQUOT: disk quota exceeded", "EDQUOT"
      end
      wrote, werr = project.write_file(p, old)
      assert.is_false(wrote)
      assert.matches("EDQUOT", werr)
      uv.fs_close = fs_close
      assert.equal(new .. "!", h.read(p))
      assert.are.same({}, leftovers())
    end)
    uv.fs_write, uv.fs_fsync, uv.fs_close = fs_write, fs_fsync, fs_close
    assert(ok, err)
  end)

  it("write_file keeps the file's permissions and never writes through a symlink", function()
    -- a cloned repository may ship `.nvim/state/...` as links to the user's files (~/.bashrc): replace the link
    local target = root .. "/home/.bashrc"
    h.write(target, "export PATH\n")
    local link = root .. "/.nvim/state/marks/marks.json"
    vim.fn.mkdir(vim.fs.dirname(link), "p")
    assert.truthy(vim.uv.fs_symlink(target, link))
    assert.is_true(project.write_json(link, { a = 1 }))
    assert.equal("file", vim.uv.fs_lstat(link).type, "the link is replaced by the written file")
    assert.equal("export PATH\n", h.read(target), "the link's target is untouched")
    assert.are.same({ a = 1 }, project.read_json(link))
    assert.are.same({}, vim.fn.glob(root .. "/.nvim/state/marks/*.tmp.*", false, true))
    -- e.g. rest's history.json, made private (0600) because it may hold secrets: a rewrite keeps it private
    local priv = root .. "/.nvim/state/rest/history.json"
    h.write(priv, "{}")
    vim.uv.fs_chmod(priv, 384)
    assert.is_true(project.write_json(priv, { b = 2 }))
    assert.equal(384, vim.uv.fs_stat(priv).mode % 512)
    assert.are.same({ b = 2 }, project.read_json(priv))
  end)
end)
