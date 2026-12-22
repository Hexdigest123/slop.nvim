local h = require("helpers")

describe("secrets", function()
  local secrets
  before_each(function()
    h.reset()
    vim.notify = function() end
    secrets = require("slop.core.secrets")
  end)

  it("blocks the built-in default globs with no provider registered", function()
    -- cloak is a lazily-loaded secrets provider; disable it to test the bare default path.
    require("slop.config").setup({ cloak = false })
    for _, p in ipairs({
      "/p/.env",
      "/p/.env.local",
      "/p/.env.example",
      "/p/certs/server.pem",
      "/p/id.key",
      "/p/a.p12",
      "/p/b.pfx",
      "/p/my_secret.txt",
      "/p/config/secrets.yaml",
      "/p/aws_credentials",
      "/p/credentials.json",
      "/p/my-private-key.txt",
    }) do
      assert.is_true(secrets.is_blocked(p), p)
    end
    for _, p in ipairs({ "/p/main.lua", "/p/env.lua", "/p/README.md", "/p/keyboard.c" }) do
      assert.is_false(secrets.is_blocked(p), p)
    end
    assert.equal(0, #secrets.providers())
  end)

  it("redact_text replaces blocked files entirely", function()
    local text, n = secrets.redact_text("API_KEY=abc\nX=1", "/p/.env")
    assert.equal("<redacted>", text)
    assert.equal(1, n)
    text, n = secrets.redact_text("local x = 1", "/p/main.lua")
    assert.equal("local x = 1", text)
    assert.equal(0, n)
  end)

  it("always redacts PEM private key bodies", function()
    local pem = table.concat(
      { "x", "-----BEGIN RSA PRIVATE KEY-----", "MIIEabc", "def", "-----END RSA PRIVATE KEY-----", "y" },
      "\n"
    )
    local text, n = secrets.redact_text(pem, "/p/notes.md")
    assert.equal(2, n)
    assert.falsy(text:find("MIIEabc", 1, true))
    assert.truthy(text:find("BEGIN RSA PRIVATE KEY", 1, true))
  end)

  it("honours config secrets.block and the effective-path buffer var", function()
    require("slop.config").setup({ secrets = { block = { "*.vault" } } })
    assert.is_true(secrets.is_blocked("/p/x.vault"))
    assert.is_false(secrets.is_blocked("/p/.env"), "user list replaces the default list")
    local buf = vim.api.nvim_create_buf(false, true)
    vim.b[buf].slop_secret_path = "/p/thing.vault"
    assert.is_true(secrets.is_blocked(buf))
    assert.is_true(secrets.is_cloaked(buf))
  end)

  it("applies provider spans and block globs", function()
    secrets.register({
      name = "test",
      block = { "*.private.env.json" },
      match_path = function(p)
        return p:match("%.ya?ml$") ~= nil
      end,
      spans = function(_, lines, first_row)
        local out = {}
        for i, l in ipairs(lines) do
          local s, e = l:find("token: (%S+)")
          if s then
            local vs = l:find("%S+$")
            out[#out + 1] = { row = first_row + i - 1, col = vs - 1, end_col = e }
          end
        end
        return out
      end,
    })
    assert.is_true(secrets.is_blocked("/p/dev.private.env.json"))
    local text, n = secrets.redact_text("name: x\ntoken: hunter2\n", "/p/c.yaml")
    assert.equal("name: x\ntoken: <redacted>\n", text)
    assert.equal(1, n)
    text = secrets.redact_text("token: hunter2", "/p/c.lua")
    assert.equal("token: hunter2", text, "provider does not match .lua")
    local lines = secrets.redact_lines("/p/c.yml", { "token: a", "ok" }, 10)
    assert.are.same({ "token: <redacted>", "ok" }, lines)

    local buf = vim.api.nvim_create_buf(false, true)
    vim.b[buf].slop_secret_path = "/p/c.yaml"
    vim.api.nvim_buf_set_lines(buf, 0, -1, false, { "name: x", "token: hunter2" })
    assert.is_true(secrets.is_cloaked(buf))
    assert.is_true(secrets.is_cloaked(buf, { 1, 0, 1, 20 }))
    assert.is_false(secrets.is_cloaked(buf, { 0, 0, 0, 7 }))
    assert.is_false(secrets.is_cloaked(buf, { 1, 0, 1, 5 }))
    secrets.unregister("test")
    assert.is_false(secrets.is_cloaked(buf))
  end)

  it("redact_diff omits blocked files and redacts content lines", function()
    secrets.register({
      name = "t",
      spans = function(_, lines)
        local out = {}
        for i, l in ipairs(lines) do
          local s, e = l:find("SECRET%w*")
          if s then
            out[#out + 1] = { row = i - 1, col = s - 1, end_col = e }
          end
        end
        return out
      end,
    })
    local diff = table.concat({
      "diff --git a/.env b/.env",
      "index 1..2 100644",
      "--- a/.env",
      "+++ b/.env",
      "@@ -1 +1 @@",
      "-A=1",
      "+A=2",
      "diff --git a/main.lua b/main.lua",
      "--- a/main.lua",
      "+++ b/main.lua",
      "@@ -1,2 +1,2 @@",
      " local x = 1",
      "-local k = 'SECRETold'",
      "+local k = 'SECRETnew'",
      "--- comment-looking removed line SECRETx",
    }, "\n")
    local out, n = secrets.redact_diff(diff)
    assert.falsy(out:find("A=2", 1, true))
    assert.truthy(out:find("[slop: diff of .env omitted]", 1, true))
    assert.falsy(out:find("SECRET", 1, true))
    assert.truthy(out:find("+local k = '<redacted>'", 1, true))
    assert.truthy(out:find(" local x = 1", 1, true))
    assert.equal(4, n)
  end)

  it("filter_paths drops blocked paths", function()
    assert.are.same({ "/a/b.lua" }, secrets.filter_paths({ "/a/.env", "/a/b.lua", "/a/k.pem" }))
  end)

  it("block globs ignore letter case", function()
    require("slop.config").setup({ cloak = false })
    for _, p in ipairs({
      "/p/.ENV",
      "/p/.Env.local",
      "/p/server.PEM",
      "/p/Server.Key",
      "/p/Secrets.toml",
      "/p/client_Secret.json",
      "/p/Credentials.json",
      "/p/ID_RSA",
      "/p/.NETRC",
      "/p/.Kube/Config",
      "/p/Service-Account.JSON",
    }) do
      assert.is_true(secrets.is_blocked(p), p)
    end
    assert.is_false(secrets.is_blocked("/p/README.md"))
    assert.is_false(secrets.is_blocked("/p/Keyboard.c"))
    assert.are.same({ "/a/Main.lua" }, secrets.filter_paths({ "/a/.ENV", "/a/Main.lua", "/a/K.PEM" }))
    -- the user's globs too, whatever case they are written in
    require("slop.config").setup({ cloak = false, secrets = { block = { "*.Vault", "Private/**" } } })
    assert.is_true(secrets.is_blocked("/p/x.VAULT"))
    assert.is_true(secrets.is_blocked("/p/private/notes.txt"))
    assert.is_true(secrets.match_glob("*.HTTP", "/p/api.http"))
    assert.is_true(secrets.match_glob("config/*.yaml", "/p/Config/DB.YAML"))
  end)

  it("a glob in secrets.block that is not valid is a config error (it would block nothing)", function()
    local config = require("slop.config")
    for _, g in ipairs(config.core_defaults.secrets.block) do
      assert.is_true(secrets.valid_glob(g), g) -- (the schema does not compile the default list)
    end
    config.setup({ cloak = false, secrets = { block = { "*.pem", "*.{pem,key" } } })
    local errs = table.concat(config.errors("secrets"), "\n")
    assert.matches("secrets%.block: expected list of file globs", errs)
    assert.matches("item 2 is not a valid glob", errs)
    assert.falsy(errs:find("{pem", 1, true), "option values are not echoed")
    config.setup({ cloak = false, secrets = { block = { "" } } })
    assert.matches("item 1 is not a valid glob", table.concat(config.errors("secrets"), "\n"))
    config.setup({ cloak = false, secrets = { block = { "*.pem", "~/vault/**", "*.{key,p12}", "[Ss]ecret?" } } })
    assert.are.same({}, config.errors("secrets"))
    assert.is_false(secrets.valid_glob("secret[0-9.txt"))
    assert.is_false(secrets.valid_glob(""))
    assert.is_false(secrets.valid_glob(3))
  end)

  it("an invalid replacement block list keeps the defaults and any valid custom globs", function()
    local config = require("slop.config")
    for _, bad in ipairs({ { env = ".env*" }, { "*.vault", 5 }, { "*.vault", "*.{broken" }, "wrong" }) do
      config.setup({ secrets = { block = bad } })
      assert.truthy(#config.errors("secrets") > 0)
      assert.is_true(secrets.is_blocked("/p/credentials.json"))
      assert.is_true(secrets.is_blocked("/p/.env.local"))
      if type(bad) == "table" and bad[1] then
        assert.is_true(secrets.is_blocked("/p/account.vault"))
      end
    end
  end)

  it("masks a markerless key fragment of a standalone patch without masking adjacent code", function()
    local chunk = ("MIIEkeyBODY12345"):rep(4)
    local out = secrets.redact_diff("@@ -12,2 +12,2 @@\n-" .. chunk .. "\n+" .. chunk .. "Q\n local visible = 1")
    assert.falsy(out:find("keyBODY", 1, true))
    assert.matches("local visible = 1", out)
  end)

  it("filter_paths normalizes each path once (bulk filtering of a project's file list)", function()
    local paths = {}
    for i = 1, 500 do
      paths[#paths + 1] = ("/p/src/file%d.lua"):format(i)
    end
    vim.list_extend(paths, { "/p/.env", "/p/home/.kube/config", "/p/.nvim/state/rest/cookies.txt" })
    assert.is_false(secrets.is_blocked("/p/x.lua")) -- providers loaded, config resolved
    local normalize, calls = vim.fs.normalize, 0
    vim.fs.normalize = function(...)
      calls = calls + 1
      return normalize(...)
    end
    local ok, kept = pcall(secrets.filter_paths, paths)
    vim.fs.normalize = normalize
    assert(ok, kept)
    assert.equal(500, #kept)
    assert.equal("/p/src/file500.lua", kept[500])
    -- (it was once per path and glob: ~27 globs, 1.5 s for 20k paths)
    assert.is_true(calls <= #paths + 5, ("%d vim.fs.normalize calls for %d paths"):format(calls, #paths))
  end)

  it("redact_diff with opts.root: absolute and ~/ globs (and symlinks) match the repo-relative diff paths", function()
    local root = h.tmpdir("repo")
    local home = vim.fs.normalize(vim.uv.os_homedir())
    require("slop.config").setup({ cloak = false, secrets = { block = { root .. "/private/**", "~/vault/**" } } })
    local function diff(p)
      return ("diff --git a/%s b/%s\n--- a/%s\n+++ b/%s\n@@ -0,0 +1 @@\n+TOKEN=abc123"):format(p, p, p, p)
    end
    local out = secrets.redact_diff(diff("private/notes.txt"))
    assert.truthy(out:find("TOKEN=abc123", 1, true), "without root the relative path cannot match")
    out = secrets.redact_diff(diff("private/notes.txt"), { root = root })
    assert.falsy(out:find("TOKEN=abc123", 1, true), out)
    assert.matches("diff of private/notes%.txt omitted", out, "the header keeps the diff's own path")
    -- a repository below ~/vault
    out = secrets.redact_diff(diff("a.txt"), { root = home .. "/vault/repo" })
    assert.falsy(out:find("TOKEN=abc123", 1, true), out)
    -- a tracked symlink to a blocked file
    require("slop.config").setup({ cloak = false })
    h.write(root .. "/.env", "TOKEN=abc123\n")
    assert.truthy(vim.uv.fs_symlink(root .. "/.env", root .. "/settings.conf"))
    out = secrets.redact_diff(diff("settings.conf"), { root = root })
    assert.falsy(out:find("TOKEN=abc123", 1, true), out)
    -- and the paths of the other sections are unchanged
    out = secrets.redact_diff(diff("main.lua"), { root = root })
    assert.truthy(out:find("TOKEN=abc123", 1, true))
    assert.matches("^diff %-%-git a/main%.lua b/main%.lua", out)
  end)

  it("an empty secrets.placeholder does not hang redact_diff", function()
    -- in a child nvim: a busy loop cannot be interrupted from Lua, the child is killed after the timeout
    local script = vim.fn.tempname() .. ".lua"
    h.write(
      script,
      [[
      require("slop").setup({ secrets = { placeholder = "" } })
      local secrets = require("slop.core.secrets")
      local diff = table.concat({
        "diff --git a/main.lua b/main.lua", "--- a/main.lua", "+++ b/main.lua", "@@ -1 +1 @@",
        "-x", "+aws = AKIAIOSFODNN7EXAMPLE",
      }, "\n")
      local out, n = secrets.redact_diff(diff)
      io.stdout:write(vim.json.encode({ out = out, n = n }))
    ]]
    )
    local res = vim
      .system({ vim.v.progpath, "--headless", "--clean", "-u", "NONE", "--cmd", "set rtp^=" .. h.root, "-l", script }, {
        text = true,
      })
      :wait(15000)
    assert.equal(0, res.code, "redact_diff hung or failed: " .. tostring(res.stderr))
    local got = vim.json.decode(res.stdout)
    assert.equal("diff --git a/main.lua b/main.lua\n--- a/main.lua\n+++ b/main.lua\n@@ -1 +1 @@\n-x\n+aws = ", got.out)
    assert.equal(1, got.n)
  end)

  describe("redact_diff headers", function()
    local function finder()
      secrets.register({
        name = "http-only",
        match_path = function(p)
          return p:match("%.http$") ~= nil
        end,
        spans = function(_, lines)
          local out = {}
          for i, l in ipairs(lines) do
            local s = l:find("Bearer ", 1, true)
            if s then
              out[#out + 1] = { row = i - 1, col = s + 6, end_col = #l }
            end
          end
          return out
        end,
      })
    end
    before_each(function()
      require("slop.config").setup({ cloak = false })
      finder()
    end)
    after_each(function()
      secrets.unregister("http-only")
    end)

    it("drops the line of the file git repeats after a hunk header's closing @@", function()
      -- (git's "function context": the nearest line above the hunk that starts with a letter, here a header that
      -- no hunk line shows; found by redacting real `git diff` output)
      local out, n = secrets.redact_diff(table.concat({
        "diff --git a/api.http b/api.http",
        "index 7c7a166..0d5579f 100644",
        "--- a/api.http",
        "+++ b/api.http",
        "@@ -8,5 +8,5 @@ Authorization: Bearer hdrTOKENabc.def.ghi",
        '   "c": 3,',
        '-  "d": 4',
        '+  "d": 5',
        "@@ -40 +40,2 @@ MIIEvQIBADANBgkqhkiG9w0BAQEFAASCBKcwggSjAgEAAoIBAQC7VJTUt9Us8cKj",
        " x",
        "+y",
        "diff --git a/settings.py b/settings.py",
        "--- a/settings.py",
        "+++ b/settings.py",
        '@@ -6,2 +6,2 @@ STRIPE_KEY = "sk_live_0123456789abcdefABCDEF"',
        "-    6,",
        "+    7,",
        "@@@ -1,2 -1,2 +1,3 @@@ combined = AKIAIOSFODNN7EXAMPLE",
        "@@ garbage that is no range AKIAIOSFODNN7EXAMPLE",
      }, "\n"))
      for _, leak in ipairs({ "hdrTOKEN", "MIIEvQ", "sk_live_", "AKIAIOSFODNN7EXAMPLE", "Authorization" }) do
        assert.falsy(out:find(leak, 1, true), leak)
      end
      assert.truthy(out:find("\n@@ -8,5 +8,5 @@\n", 1, true))
      assert.truthy(out:find("\n@@ -40 +40,2 @@\n", 1, true))
      assert.truthy(out:find("\n@@ -6,2 +6,2 @@\n", 1, true))
      assert.truthy(out:find("\n@@@ -1,2 -1,2 +1,3 @@@\n", 1, true))
      assert.matches("\n@@$", out)
      assert.truthy(out:find('+  "d": 5', 1, true))
      assert.equal(0, n)
    end)

    it("names with a space: the TAB git puts after them in ---/+++ is not part of the name", function()
      local function diff(old, new, tab)
        return table.concat({
          ("diff --git a/%s b/%s"):format(old, new),
          "similarity index 79%",
          "rename from " .. old,
          "rename to " .. new,
          ("--- a/%s%s"):format(old, tab),
          ("+++ b/%s%s"):format(new, tab),
          "@@ -1,3 +1,3 @@",
          " GET https://example.invalid/x",
          "-Authorization: Bearer oldtoken123",
          "+Authorization: see the vault",
          " X-Other: Bearer unchangedtoken",
        }, "\n")
      end
      -- a rename to a name without rules: the old side still has the old name's rules
      local out = secrets.redact_diff(diff("api tests.http", "api notes.txt", "\t"))
      assert.falsy(out:find("oldtoken123", 1, true), out)
      assert.truthy(out:find("-Authorization: Bearer <redacted>", 1, true))
      assert.truthy(out:find("+Authorization: see the vault", 1, true))
      assert.truthy(out:find("--- a/api tests.http\t\n", 1, true), "header lines are kept as they are")
      -- an unchanged line is in both files: secret when either name's rules say so
      assert.falsy(out:find("unchangedtoken", 1, true), out)
      assert.equal(out, (secrets.redact_diff(diff("api tests.http", "api notes.txt", "\t"))))
      -- in place: both sides
      out = secrets.redact_diff(table.concat({
        "diff --git a/my api.http b/my api.http",
        "--- a/my api.http\t",
        "+++ b/my api.http\t",
        "@@ -1 +1 @@",
        "-Authorization: Bearer old",
        "+Authorization: Bearer new",
      }, "\n"))
      assert.truthy(out:find("-Authorization: Bearer <redacted>\n+Authorization: Bearer <redacted>", 1, true), out)
    end)

    it("paths that git C-quoted are unquoted (diff --git, ---/+++, rename from)", function()
      for line, want in pairs({
        ['diff --git "a/caf\\303\\251/.env" "b/caf\\303\\251/.env"'] = { "café/.env", "café/.env" },
        ['diff --git a/plain.txt "b/pl\\303\\244n.txt"'] = { "plain.txt", "plän.txt" },
        ['diff --git "a/na\\303\\257ve.http" b/new name.txt'] = { "naïve.http", "new name.txt" },
        ['diff --git "a/we\\"ird\\\\dir/tab\\tname.http" "b/x\\ny"'] = { 'we"ird\\dir/tab\tname.http', "x\ny" },
        ["diff --git a/a.txt b/b c.txt"] = { "a.txt", "b c.txt" },
        ['diff --git "a/unterminated b/x'] = {},
        ["index 1..2 100644"] = {},
      }) do
        assert.are.same(want, { secrets.diff_paths(line) }, line)
      end
      -- (what real `git diff` prints for these names)
      local out = secrets.redact_diff(table.concat({
        'diff --git "a/caf\\303\\251/.env" "b/caf\\303\\251/.env"',
        "index 750364e..fe95f01 100644",
        '--- "a/caf\\303\\251/.env"',
        '+++ "b/caf\\303\\251/.env"',
        "@@ -1 +1 @@",
        "-KEY=envsecret1",
        "+KEY=envsecret2",
        'diff --git "a/caf\\303\\251/api.http" "b/caf\\303\\251/api.http"',
        '--- "a/caf\\303\\251/api.http"',
        '+++ "b/caf\\303\\251/api.http"',
        "@@ -1,2 +1,2 @@",
        " GET https://example.invalid/x",
        "-Authorization: Bearer oldtoken123",
        "+Authorization: Bearer newtoken123",
        'diff --git "a/na\\303\\257ve.http" b/renamed.txt',
        "similarity index 95%",
        'rename from "na\\303\\257ve.http"',
        "rename to renamed.txt",
        '--- "a/na\\303\\257ve.http"',
        "+++ b/renamed.txt",
        "@@ -1,2 +1,2 @@",
        "-Authorization: Bearer movedtoken789",
        "+see the vault",
        'diff --git "a/we\\"ird dir/tab\\tname.http" "b/we\\"ird dir/tab\\tname.http"',
        '--- "a/we\\"ird dir/tab\\tname.http"\t',
        '+++ "b/we\\"ird dir/tab\\tname.http"\t',
        "@@ -1 +1 @@",
        "-Authorization: Bearer oldcookie456",
        "+Authorization: Bearer newcookie456",
        'diff --git a/docs.txt "b/secr\\303\\251ts/id_rsa"',
        "rename from docs.txt",
        'rename to "secr\\303\\251ts/id_rsa"',
        "@@ -1 +1 @@",
        "-was public",
        "+now private",
      }, "\n"))
      for _, leak in ipairs({ "envsecret", "token123", "movedtoken789", "cookie456", "now private" }) do
        assert.falsy(out:find(leak, 1, true), leak .. "\n" .. out)
      end
      assert.truthy(out:find("[slop: diff of café/.env omitted]", 1, true), out)
      assert.truthy(out:find("[slop: diff of secréts/id_rsa omitted]", 1, true), out)
      assert.truthy(out:find('--- "a/caf\\303\\251/api.http"\n', 1, true), "quoted header lines are kept")
      assert.truthy(out:find("+see the vault", 1, true))
      -- a control character of an unquoted name does not break the note's line
      out = secrets.redact_diff('diff --git "a/x\\ny/.env" "b/x\\ny/.env"\n@@ -1 +1 @@\n+A=1')
      assert.truthy(out:find("[slop: diff of x?y/.env omitted]", 1, true), out)
    end)

    it("opts.path: the file of a diff made in memory (hunks without a header, a path with ' b/' in it)", function()
      local hunks = "@@ -1,2 +1,2 @@\n GET /x\n-Authorization: Bearer old\n+Authorization: Bearer new"
      assert.truthy(secrets.redact_diff(hunks):find("Bearer old", 1, true), "no header, no path: no rule can apply")
      local out, n = secrets.redact_diff(hunks, { path = "/p/my b/api.http" })
      local red = "Authorization: Bearer <redacted>"
      assert.equal("@@ -1,2 +1,2 @@\n GET /x\n-" .. red .. "\n+" .. red, out)
      assert.equal(2, n)
      -- it wins over what a header says
      out = secrets.redact_diff("diff --git a/notes.txt b/notes.txt\n--- a/notes.txt\n+++ b/notes.txt\n" .. hunks, {
        path = "/p/my b/api.http",
      })
      assert.falsy(out:find("Bearer old", 1, true), out)
      assert.falsy(out:find("Bearer new", 1, true), out)
      -- a blocked file is not sent at all
      out, n = secrets.redact_diff("@@ -1 +1 @@\n-A=1\n+A=2", { path = "/p/my b/.env" })
      assert.equal("[slop: diff of /p/my b/.env omitted]", out)
      assert.equal(1, n)
    end)
  end)

  describe("symlinks", function()
    it("a link with an innocent name to a blocked file is blocked (paths and buffers)", function()
      require("slop.config").setup({ cloak = false })
      local dir = h.tmpdir("links")
      h.write(dir .. "/.env", "API_KEY=supersecret\n")
      assert(vim.uv.fs_symlink(dir .. "/.env", dir .. "/app.conf"))
      assert.is_true(secrets.is_blocked(dir .. "/app.conf"))
      assert.equal("<redacted>", (secrets.redact_text("API_KEY=supersecret", dir .. "/app.conf")))
      vim.cmd.edit(dir .. "/app.conf")
      local buf = vim.api.nvim_get_current_buf()
      assert.equal(dir .. "/app.conf", vim.api.nvim_buf_get_name(buf), "precondition: the buffer keeps the link name")
      assert.is_true(secrets.is_blocked(buf))
      assert.is_true(secrets.is_cloaked(buf))
      assert.are.same({ "<redacted>" }, (secrets.redact_lines(buf, vim.api.nvim_buf_get_lines(buf, 0, -1, false))))
      -- a linked directory: the target path is matched by "/" globs (.kube/config)
      vim.fn.mkdir(dir .. "/.kube", "p")
      h.write(dir .. "/.kube/config", "token: abc\n")
      assert(vim.uv.fs_symlink(dir .. "/.kube", dir .. "/kube"))
      assert.is_true(secrets.is_blocked(dir .. "/kube/config"))
      assert.are.same({ dir .. "/main.lua" }, secrets.filter_paths({ dir .. "/app.conf", dir .. "/main.lua" }))
      -- a relative path is not resolved against Neovim's cwd (diff paths are relative to the repository)
      local cwd = vim.fn.getcwd()
      vim.cmd.cd(dir)
      local ok, err = pcall(function()
        assert.is_false(secrets.is_blocked("app.conf"))
      end)
      vim.cmd.cd(cwd)
      assert(ok, err)
    end)
  end)

  it("globs starting with ~/ match below the home directory", function()
    require("slop.config").setup({ cloak = false, secrets = { block = { "~/private/**", "~/.config/app/token.json" } } })
    local home = vim.fs.normalize("~")
    assert.is_true(secrets.is_blocked(home .. "/private/notes.txt"))
    assert.is_true(secrets.is_blocked(home .. "/.config/app/token.json"))
    assert.is_false(secrets.is_blocked(home .. "/public/notes.txt"))
    assert.is_false(secrets.is_blocked("/elsewhere/private/notes.txt"))
    assert.is_true(secrets.match_glob("~/.aws/credentials", home .. "/.aws/credentials"))
  end)

  it("loads secret providers (manifest provides = secrets) on first query", function()
    secrets.is_blocked("/p/x.lua")
    assert.is_true(require("slop.core.registry").is_loaded("cloak"))
  end)

  describe("redact_diff renames / copies", function()
    it("omits a section whose OLD path is blocked (its '-' lines are the old file's content)", function()
      local diff = table.concat({
        "diff --git a/config/secrets.yml b/config/settings.yml",
        "similarity index 60%",
        "rename from config/secrets.yml",
        "rename to config/settings.yml",
        "--- a/config/secrets.yml",
        "+++ b/config/settings.yml",
        "@@ -1,2 +1,2 @@",
        " production:",
        "-  stripe_key: sk_live_TOPSECRET_123",
        "+  stripe_key: <%= ENV['STRIPE_KEY'] %>",
        "diff --git a/a.txt b/.env.example",
        "copy from a.txt",
        "copy to .env.example",
        "diff --git a/.env b/env.txt",
        "@@ -1 +1 @@",
        "-API=old-secret",
        "+API=",
      }, "\n")
      local out = secrets.redact_diff(diff)
      assert.falsy(out:find("TOPSECRET", 1, true))
      assert.falsy(out:find("old-secret", 1, true))
      assert.truthy(out:find("[slop: diff of config/secrets.yml omitted]", 1, true))
      assert.truthy(out:find("[slop: diff of .env.example omitted]", 1, true))
      assert.truthy(out:find("[slop: diff of .env omitted]", 1, true))
    end)

    it("redacts the old side with the OLD path's provider rules", function()
      secrets.register({
        name = "yaml-only",
        match_path = function(p)
          return p:match("%.ya?ml$") ~= nil
        end,
        spans = function(_, lines)
          local out = {}
          for i, l in ipairs(lines) do
            local s = l:find("password: ", 1, true)
            if s then
              out[#out + 1] = { row = i - 1, col = s + 9, end_col = #l }
            end
          end
          return out
        end,
      })
      local out = secrets.redact_diff(table.concat({
        "diff --git a/db.yaml b/db.txt",
        "rename from db.yaml",
        "rename to db.txt",
        "--- a/db.yaml",
        "+++ b/db.txt",
        "@@ -1 +1 @@",
        "-password: hunter2",
        "+password: see vault",
      }, "\n"))
      assert.falsy(out:find("hunter2", 1, true))
      assert.truthy(out:find("+password: see vault", 1, true), "new side uses the new path's (no) rules")
      secrets.unregister("yaml-only")
    end)
  end)

  describe("private keys", function()
    local BODY = "MIIEvQIBADANBgkqhkiG9w0BAQEFAASCBKcwggSjAgEAAoIBAQC7VJTUt9Us8cKj"
    local BODY2 = "MgorwmaSPBRpQyAAUqaHMVMy9x2RSdj8wXCvl3mq8f6hFuEJUBd6FT9PmQ8F4Gld"

    local function leaks(text, path)
      local red = secrets.redact_text(text, path or "/p/notes.txt")
      return red:find(BODY, 1, true) ~= nil or red:find(BODY2, 1, true) ~= nil or red:find("lQOYBGV", 1, true) ~= nil
    end

    it("finds markers anywhere in a line, one-line escaped keys and PGP blocks", function()
      assert.is_false(
        leaks(
          ('{\n  "private_key": "-----BEGIN PRIVATE KEY-----\\n%s\\n%s\\n-----END PRIVATE KEY-----\\n",\n}'):format(
            BODY,
            BODY2
          ),
          "/p/service.json"
        )
      )
      assert.is_false(
        leaks(
          ("const k = `-----BEGIN RSA PRIVATE KEY-----\n%s\n%s\n-----END RSA PRIVATE KEY-----`"):format(BODY, BODY2),
          "/p/tls_test.go"
        )
      )
      assert.is_false(
        leaks(
          ('KEY = ("-----BEGIN PRIVATE KEY-----\\n"\n  "%s\\n"\n  "%s\\n"\n  "-----END PRIVATE KEY-----\\n")'):format(
            BODY,
            BODY2
          ),
          "/p/fixtures.py"
        )
      )
      assert.is_false(leaks(table.concat({
        "-----BEGIN PGP PRIVATE KEY BLOCK-----",
        "Version: GnuPG v2",
        "",
        "lQOYBGVxyzABCAC7q1",
        "=abcd",
        "-----END PGP PRIVATE KEY BLOCK-----",
      }, "\n")))
      assert.is_false(
        leaks(('KEY="-----BEGIN OPENSSH PRIVATE KEY----- %s %s -----END OPENSSH PRIVATE KEY-----"'):format(BODY, BODY2))
      )
      -- the markers themselves stay (the AI still sees that a key was there)
      local red = secrets.redact_text(("-----BEGIN EC PRIVATE KEY-----\n%s\n-----END EC PRIVATE KEY-----"):format(BODY))
      assert.equal("-----BEGIN EC PRIVATE KEY-----\n<redacted>\n-----END EC PRIVATE KEY-----", red)
    end)

    it("redacts a window that starts inside a key (END without BEGIN, look-back for buffers)", function()
      local lines = { "x", "-----BEGIN RSA PRIVATE KEY-----", BODY, BODY2, BODY, "-----END RSA PRIVATE KEY-----", "y" }
      -- path source: the END marker below the window's key lines
      local out = secrets.redact_lines("/p/notes.md", vim.list_slice(lines, 4, 7), 3)
      assert.are.same({ "<redacted>", "<redacted>", "-----END RSA PRIVATE KEY-----", "y" }, out)
      -- buffer source: rows above the window are looked back, even without an END in the window
      local buf = vim.api.nvim_create_buf(false, true)
      vim.api.nvim_buf_set_name(buf, "/p/key-notes.md")
      vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
      assert.are.same({ "<redacted>", "<redacted>" }, (secrets.redact_lines(buf, { BODY2, BODY }, 3)))
      assert.are.same(
        { { row = 3, col = 0, end_col = #BODY2 }, { row = 4, col = 0, end_col = #BODY } },
        secrets.spans(buf, { BODY2, BODY }, 3)
      )
      -- without a buffer (no look-back possible) and without an END the window is left alone
      assert.are.same({ BODY2, BODY }, (secrets.redact_lines("/p/key-notes.md", { BODY2, BODY }, 3)))
    end)

    it("protects the first line of a buffer starting mid-key even when only a later END identifies it", function()
      local buf = vim.api.nvim_create_buf(false, true)
      local lines = { BODY, BODY2, "-----END OPENSSH PRIVATE KEY-----", "public" }
      vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
      assert.are.same({ "<redacted>", "<redacted>", lines[3], "public" }, (secrets.redact_lines(buf, lines)))
      assert.are.same({ "<redacted>" }, (secrets.redact_lines(buf, { BODY }, 0)))
      assert.equal("unrelated instruction", (secrets.redact_text("unrelated instruction", buf)))
      assert.falsy(secrets.redact_text(table.concat(lines, "\n"), buf):find(BODY, 1, true))
      assert.are.same({ { row = 0, col = 0, end_col = #BODY } }, secrets.spans(buf, { BODY }, 0))
      assert.is_true(secrets.is_cloaked(buf, { 0, 0, 0, 4 }))
      assert.is_false(secrets.is_cloaked(buf, { 3, 0, 3, 6 }))
      vim.api.nvim_buf_set_lines(buf, 2, 3, false, { "end of ordinary file" })
      assert.is_false(secrets.is_cloaked(buf, { 0, 0, 0, 4 }))
    end)

    it('keys written line by line as string literals in code (.. / . / + concatenation, b"…", calls)', function()
      local BEG, END, TAIL = "-----BEGIN PRIVATE KEY-----", "-----END PRIVATE KEY-----", "dGVzdGtleQ=="
      local function tail_leaks(text, path)
        local red = secrets.redact_text(text, path)
        return leaks(text, path) or red:find(TAIL, 1, true) ~= nil
      end
      -- Lua (this very file writes a key that way), leading and trailing operator
      local lua = 'local k = "%s\\n"\n  .. "%s\\n"\n  .. "%s\\n"\n  .. "%s\\n"\n  .. "%s"\nlocal after = 1'
      assert.is_false(tail_leaks(lua:format(BEG, BODY, BODY2, TAIL, END), "/p/x.lua"))
      assert.equal(
        ('local k = "%s\\n"\n<redacted>\n<redacted>\n<redacted>\n  .. "%s"\nlocal after = 1'):format(BEG, END),
        (secrets.redact_text(lua:format(BEG, BODY, BODY2, TAIL, END), "/p/x.lua"))
      )
      assert.is_false(
        tail_leaks(('k = "%s\\n" ..\n  "%s\\n" ..\n  "%s\\n" ..\n  "%s"'):format(BEG, BODY, TAIL, END), "/p/x.lua")
      )
      -- PHP / Perl
      assert.is_false(
        tail_leaks(('$k = "%s\\n" .\n  "%s\\n" .\n  "%s\\n" .\n  "%s";'):format(BEG, BODY, TAIL, END), "/p/x.php")
      )
      assert.is_false(
        tail_leaks(('$k = "%s\\n"\n  . "%s\\n"\n  . "%s\\n"\n  . "%s";'):format(BEG, BODY, TAIL, END), "/p/x.php")
      )
      -- Python bytes literals; the END line keeps its prefix
      local py = ('KEY = (\n    b"%s\\n"\n    b"%s\\n"\n    b"%s\\n"\n    b"%s\\n"\n)'):format(BEG, BODY, TAIL, END)
      assert.is_false(tail_leaks(py, "/p/x.py"))
      assert.truthy(secrets.redact_text(py, "/p/x.py"):find('    b"' .. END, 1, true))
      -- Java with comments after the operator, a builder, shell echo lines
      local java = 'String k = "%s\\n" + // header\n  "%s\\n" + // 1\n  "%s\\n" + // last\n  "%s";'
      assert.is_false(tail_leaks(java:format(BEG, BODY, TAIL, END), "/p/X.java"))
      java = 'sb.append("%s\\n");\nsb.append("%s\\n");\nsb.append("%s\\n");\nsb.append("%s");'
      assert.is_false(tail_leaks(java:format(BEG, BODY, TAIL, END), "/p/X.java"))
      local sh = "echo '%s' > k\necho '%s' >> k\necho '%s' >> k\necho '%s' >> k\nchmod 600 k"
      sh = sh:format(BEG, BODY, TAIL, END)
      assert.equal(
        ("echo '%s' > k\n<redacted>\n<redacted>\necho '%s' >> k\nchmod 600 k"):format(BEG, END),
        (secrets.redact_text(sh, "/p/x.sh"))
      )
      -- several literals on one line, list items, quoted text, the "-" lines of a patch file
      assert.is_false(leaks(('k = "%s\\n" + "%s\\n" + "%s\\n" + "%s"'):format(BEG, BODY, BODY2, END), "/p/x.js"))
      assert.is_false(leaks(("key:\n  - %s\n  - %s\n  - %s"):format(BEG, BODY, END), "/p/x.yaml"))
      assert.is_false(leaks(("> %s\n> %s\n> %s"):format(BEG, BODY, END), "/p/x.md"))
      assert.is_false(leaks(("-%s\n-%s\n-%s"):format(BEG, BODY, END), "/p/x.patch"))
      -- the ssh.com format
      local B2, E2 = "---- BEGIN SSH2 ENCRYPTED PRIVATE KEY ----", "---- END SSH2 ENCRYPTED PRIVATE KEY ----"
      assert.equal(
        B2 .. "\n<redacted>\n<redacted>\n" .. E2,
        (secrets.redact_text(("%s\nSubject: me\n%s\n%s"):format(B2, BODY, E2)))
      )
    end)

    it("code around a marker is still only a mention", function()
      for _, code in ipairs({
        'if line:find("-----BEGIN PRIVATE KEY-----", 1, true) then\n  return\nend\nlocal x = 1',
        'if (pem.includes("-----BEGIN PRIVATE KEY-----")) {\n  console.log("Found");\n}',
        'echo "expecting -----BEGIN PRIVATE KEY----- here"\necho "done" >> log\nexit 1',
        "const begin = '-----BEGIN PRIVATE KEY-----'\nconst encoding = 'utf8'\nconst n = 1",
      }) do
        assert.equal(code, (secrets.redact_text(code, "/p/x.txt")), code)
      end
    end)

    it("a key block longer than LOOKBACK rows still covers a window in its middle", function()
      local lines = { "-----BEGIN PGP PRIVATE KEY BLOCK-----", "" }
      for _ = 1, 600 do
        lines[#lines + 1] = BODY
      end
      vim.list_extend(lines, { "-----END PGP PRIVATE KEY BLOCK-----", "local x = 1", BODY })
      local buf = vim.api.nvim_create_buf(false, true)
      vim.api.nvim_buf_set_name(buf, "/p/backup.asc")
      vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
      assert.is_true(600 > secrets.LOOKBACK * 2)
      for _, from in ipairs({ 150, 250, 400, 540 }) do
        local red, n = secrets.redact_lines(buf, vim.api.nvim_buf_get_lines(buf, from, from + 60, false), from)
        assert.equal(60, n, "rows from " .. from)
        assert.are.same({ "<redacted>" }, vim.fn.uniq(red))
        assert.is_true(secrets.is_cloaked(buf, { from + 5, 0, from + 5, 10 }))
      end
      -- below the block, and a base64-looking line that follows no key
      assert.is_false(secrets.is_cloaked(buf, { 603, 0, 604, 64 }))
      assert.are.same({ "local x = 1", BODY }, (secrets.redact_lines(buf, { "local x = 1", BODY }, 603)))
    end)

    it("a mere mention of a marker in code does not redact what follows", function()
      local code = table.concat({
        "func isKey(s string) bool {",
        '  return strings.HasPrefix(s, "-----BEGIN PRIVATE KEY-----")',
        "}",
        "func other() int {",
        "  return 42",
        "}",
        'const endMark = "-----END PRIVATE KEY-----"',
      }, "\n")
      local red, n = secrets.redact_text(code, "/p/pem.go")
      assert.equal(code, red)
      assert.equal(0, n)
      local prose = "Keys start with -----BEGIN RSA PRIVATE KEY-----\nand you must never commit them to the repository"
      assert.equal(prose, (secrets.redact_text(prose)))
    end)
  end)

  describe("providers", function()
    it("a provider that throws (or returns invalid spans) fails closed and is reported once", function()
      local notes = {}
      vim.notify = function(msg)
        notes[#notes + 1] = msg
      end
      secrets.register({
        name = "broken",
        spans = function()
          error("malformed pattern (missing ']')")
        end,
      })
      local out, n = secrets.redact_lines("/p/a.txt", { "password=hunter2", "" })
      assert.are.same({ "<redacted>", "" }, out)
      assert.equal(1, n)
      secrets.redact_lines("/p/a.txt", { "again" })
      local reported = vim.tbl_filter(function(m)
        return m:find("broken", 1, true) ~= nil
      end, notes)
      assert.equal(1, #reported)
      assert.falsy(reported[1]:find("hunter2", 1, true))
      assert.is_true(secrets.is_cloaked((function()
        local b = vim.api.nvim_create_buf(false, true)
        vim.api.nvim_buf_set_lines(b, 0, -1, false, { "anything" })
        return b
      end)()))
      secrets.register({
        name = "broken",
        spans = function()
          return { { row = 0, col = "x" } }
        end,
      })
      assert.are.same({ "<redacted>" }, (secrets.redact_lines("/p/a.txt", { "token" })))
      secrets.unregister("broken")
      assert.are.same({ "token" }, (secrets.redact_lines("/p/a.txt", { "token" })))
    end)
  end)

  describe("token detectors", function()
    before_each(function()
      require("slop.config").setup({ cloak = false })
    end)

    local function red(s)
      return (secrets.redact_text(s, "/p/main.lua"))
    end

    it("redact common token shapes (only the secret part)", function()
      local cases = {
        { "aws = AKIAIOSFODNN7EXAMPLE", "aws = <redacted>" },
        { "ASIAY34FZKBOKMUTVV7A,", "<redacted>," },
        { "t: ghp_0123456789abcdefghijklmnopqrstuvwxyz", "t: <redacted>" },
        { "gho_0123456789abcdefghijklmnopqrstuvwxyzAB", "<redacted>" },
        { "github_pat_11ABCDEFG0123456789_abcdefghijklmnopqrstuvwxyz", "<redacted>" },
        { "GITLAB=glpat-abcdefghij0123456789", "GITLAB=<redacted>" },
        { "slack xoxb-1234567890-abcdefghij", "slack <redacted>" },
        { 'k = "sk-proj-abcdefghijklmnopqrstuvwxyz0123456789"', 'k = "<redacted>"' },
        { "sk-ant-api03-abcdefghijklmnopqrstuvwxyz-ABC_def", "<redacted>" },
        { "sk-0123456789abcdefghijklmnopqrstuvwxyzABCDEF0123", "<redacted>" },
        { "sk_live_0123456789abcdefABCDEF / rk_test_0123456789abcdefABCDEF", "<redacted> / <redacted>" },
        { "key=AIzaSyA-1234567890abcdefghijklmnopqrstu", "key=<redacted>" },
        {
          "Bearer eyJhbGciOiJIUzI1NiJ9.eyJzdWIiOiIxMjM0NTY3ODkwIn0.dozjgNryP4J3jVmNHl0w5N_XgL0n3I9PlFUP0THsR8U.",
          "Bearer <redacted>.",
        },
        { "postgres://admin:hunter2@db.internal:5432/app", "postgres://admin:<redacted>@db.internal:5432/app" },
        { "redis://:s3cr3t@cache:6379/0", "redis://:<redacted>@cache:6379/0" },
      }
      for _, c in ipairs(cases) do
        assert.equal(c[2], red(c[1]), c[1])
      end
    end)

    it("leave identifiers, prose, hex hashes, UUIDs and URLs without passwords alone", function()
      for _, s in ipairs({
        "task-runner-integration-tests-and-more",
        "disk_live_backup_service_0123456789abcdef",
        "AKIA_CONSTANT AKIAIOSFODNN7EXAMPLEX xAKIAIOSFODNN7EXAMPLE",
        "my_sk-thing-abcdefghijklmnopqrstuvwxyz",
        "ghp_short eyJustAWord xoxo-kisses AIzaShort sk-learn sk_live_short glpat-short",
        "Ask the AKIA team about sk-learn and JWT eyJ tokens.",
        "4b825dc642cb6eb9a060e54bf8d69288fbee4904",
        "6ef19b41225c5369f1c104d45d8d85efa9b057b53b14b4b9b939dd74decc5321",
        "123e4567-e89b-12d3-a456-426614174000",
        "https://example.com:8080/path?x=1@y git@github.com:org/repo.git ssh://git@github.com/org/repo",
        "mailto:user@example.com http://user@host/ https://user:@host/",
        "local skeleton = require('sk-ui')",
      }) do
        assert.equal(s, red(s))
      end
    end)

    it("leave what only refers to a secret alone: variables, placeholders, kebab-case identifiers", function()
      for _, s in ipairs({
        "DATABASE_URL: postgres://app:${POSTGRES_PASSWORD}@db:5432/app",
        "REDIS_URL: redis://:$REDIS_PASSWORD@cache:6379/0",
        "url: amqp://{{rabbit_user}}:{{rabbit_pass}}@mq/",
        "url: https://deploy:${{secrets.DEPLOY_TOKEN}}@example.com/repo.git",
        "url: postgres://user:${var.db_password}@host/db",
        'local url = ("%s://%s:%s@%s/%s"):format(scheme, user, pass, host, db)',
        'url = f"postgresql://{user}:{password}@{host}/{db}"',
        'url = "postgresql://%(user)s:%(password)s@%(host)s/db" % cfg',
        'url = "mysql://#{user}:#{pass}@#{host}/db"',
        "# connect with mysql://USER:<password>@HOST/DB or mysql://user:[password]@host/db",
        "mask: https://user:***@host/",
        ".sk-toggleable__label-arrow { color: red }",
        "import sk-learn-contrib-extra-package-name",
        "placeholder: sk-your-api-key-goes-here-please",
      }) do
        assert.equal(s, red(s))
      end
      -- real values stay secrets, also next to a variable or with a default in it
      for from, to in pairs({
        ["postgres://app:hunter2@db/app"] = "postgres://app:<redacted>@db/app",
        ["postgres://app:p$VAR@db/app"] = "postgres://app:<redacted>@db/app",
        ["postgres://app:${PW:-hunter2}@db/app"] = "postgres://app:<redacted>@db/app",
        ["postgres://app:$ecret!@db/app"] = "postgres://app:<redacted>@db/app",
        ["mysql://USER:PASSWORD@HOST/DB"] = "mysql://USER:<redacted>@HOST/DB",
        ["sk-toggleable-label-arrow-V2"] = "<redacted>",
        ["sk-abcdefghijklmnopqrst0"] = "<redacted>",
      }) do
        assert.equal(to, red(from), from)
      end
      -- so such a line does not count as secret (no completion, no edit) either
      local buf = vim.api.nvim_create_buf(false, true)
      vim.api.nvim_buf_set_name(buf, "/p/docker-compose.yml")
      vim.api.nvim_buf_set_lines(buf, 0, -1, false, { "  DB_URL: postgres://app:${POSTGRES_PASSWORD}@db:5432/app" })
      assert.is_false(secrets.is_cloaked(buf))
    end)

    it("are AI-only (never display spans) and can be turned off with secrets.detectors = false", function()
      local tok = "aws = AKIAIOSFODNN7EXAMPLE"
      assert.equal(1, #secrets.spans("/p/main.lua", { tok }))
      assert.equal(0, #secrets.spans("/p/main.lua", { tok }, 0, { display = true }))
      local config = require("slop.config")
      local get = config.get
      config.get = function(ns)
        local v = get(ns)
        if ns == "secrets" then
          v = vim.tbl_extend("force", v, { detectors = false })
        end
        return v
      end
      local ok, err = pcall(function()
        assert.equal(tok, red(tok))
        -- private keys are not a "detector": they stay redacted
        assert.equal(
          "-----BEGIN PRIVATE KEY-----\n<redacted>\n-----END PRIVATE KEY-----",
          red(
            "-----BEGIN PRIVATE KEY-----\n"
              .. "MIIEvQIBADANBgkqhkiG9w0BAQEFAASCBKcwggSjAgEAAoIBAQC7VJTUt9Us8cKj\n"
              .. "-----END PRIVATE KEY-----"
          )
        )
      end)
      config.get = get
      assert(ok, err)
    end)
  end)
end)
