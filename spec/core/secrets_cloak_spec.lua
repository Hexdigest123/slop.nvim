-- core.secrets v2 additions (owner: cloak): spans(), display providers, ensure() fast path.
local h = require("helpers")

describe("secrets v2", function()
  local secrets
  before_each(function()
    h.reset()
    vim.notify = function() end
    secrets = require("slop.core.secrets")
  end)

  local function finder(word, display)
    return {
      name = "find_" .. word,
      display = display,
      spans = function(_, lines, first_row)
        local out = {}
        for i, l in ipairs(lines) do
          local init = 1
          while true do
            local s, e = l:find(word, init, true)
            if not s then
              break
            end
            out[#out + 1] = { row = first_row + i - 1, col = s - 1, end_col = e }
            init = e + 1
          end
        end
        return out
      end,
    }
  end

  it("spans() unions and merges providers per row with absolute rows", function()
    secrets.register(finder("abc"))
    secrets.register(finder("bcd"))
    local spans = secrets.spans("/p/x.txt", { "xxabcdyy abc", "none", "bcd" }, 5)
    assert.are.same({
      { row = 5, col = 2, end_col = 6 },
      { row = 5, col = 9, end_col = 12 },
      { row = 7, col = 0, end_col = 3 },
    }, spans)
  end)

  it("spans() includes the built-in PEM rule unless display-only", function()
    secrets.register(finder("tok", true))
    local lines = { "-----BEGIN PRIVATE KEY-----", "MIIE", "-----END PRIVATE KEY-----", "tok" }
    assert.equal(2, #secrets.spans(nil, lines))
    local d = secrets.spans(nil, lines, 0, { display = true })
    assert.are.same({ { row = 3, col = 0, end_col = 3 } }, d)
  end)

  it("display-only spans skip providers without display = true", function()
    secrets.register(finder("tok"))
    assert.equal(0, #secrets.spans("/p/a", { "tok" }, 0, { display = true }))
    assert.equal(1, #secrets.spans("/p/a", { "tok" }, 0))
  end)

  it("match_path is not called for unnamed sources", function()
    local called = false
    local p = finder("tok")
    p.match_path = function()
      called = true
      return true
    end
    secrets.register(p)
    assert.equal(0, #secrets.spans(nil, { "tok" }))
    assert.is_false(called)
    assert.equal(1, #secrets.spans("/p/a", { "tok" }))
  end)

  it("generation() changes with the provider list", function()
    local g = secrets.generation()
    secrets.register(finder("abc"))
    assert.is_true(secrets.generation() > g)
    g = secrets.generation()
    secrets.register(finder("abc")) -- replaced: other rules
    assert.is_true(secrets.generation() > g)
    g = secrets.generation()
    secrets.unregister("find_abc")
    assert.is_true(secrets.generation() > g)
  end)

  it("loads providers once per config generation", function()
    local registry = require("slop.core.registry")
    local calls = 0
    local orig = registry.load_capability
    registry.load_capability = function(cap)
      calls = calls + 1
      return orig(cap)
    end
    secrets.is_blocked("/p/a.lua")
    secrets.is_blocked("/p/b.lua")
    secrets.redact_text("x", "/p/c.lua")
    assert.equal(1, calls)
    require("slop.config").setup({})
    secrets.is_blocked("/p/a.lua")
    assert.equal(2, calls)
  end)

  it("redact_diff applies multi-line rules per hunk (PEM body in a non-blocked file)", function()
    local diff = table.concat({
      "diff --git a/deploy/key.txt b/deploy/key.txt",
      "--- a/deploy/key.txt",
      "+++ b/deploy/key.txt",
      "@@ -1,2 +1,6 @@",
      " note",
      "-old",
      "+-----BEGIN OPENSSH PRIVATE KEY-----",
      "+MIIEsecretbody1",
      "+MIIEsecretbody2",
      "+-----END OPENSSH PRIVATE KEY-----",
      "\\ No newline at end of file",
    }, "\n")
    local out, n = secrets.redact_diff(diff)
    assert.falsy(out:find("MIIE", 1, true))
    assert.truthy(out:find("+-----BEGIN OPENSSH PRIVATE KEY-----\n+<redacted>\n+<redacted>\n", 1, true))
    assert.truthy(out:find(" note\n-old\n", 1, true))
    assert.truthy(out:find("\\ No newline at end of file", 1, true))
    assert.equal(2, n)
  end)

  it("is_cloaked catches a range inside a PEM body whose BEGIN/END lie outside it", function()
    local buf = vim.api.nvim_create_buf(false, true)
    vim.api.nvim_buf_set_name(buf, "/p/notes.md")
    vim.api.nvim_buf_set_lines(buf, 0, -1, false, {
      "intro",
      "-----BEGIN RSA PRIVATE KEY-----",
      "MIIEaaaa",
      "MIIEbbbb",
      "-----END RSA PRIVATE KEY-----",
      "outro",
    })
    assert.is_true(secrets.is_cloaked(buf, { 3, 0, 3, 4 }))
    assert.is_true(secrets.is_cloaked(buf, { 2, 2, 3, 1 }))
    assert.is_false(secrets.is_cloaked(buf, { 0, 0, 0, 5 }))
    assert.is_false(secrets.is_cloaked(buf, { 5, 0, 5, 5 }))
  end)

  describe("with the cloak provider", function()
    it("redacts BOM-prefixed HTTP variables in unopened files and diffs without shifting the span", function()
      local root = h.tmpdir("cloak-bom")
      local path, bom = root .. "/login.http", "\239\187\191"
      local first = bom .. "@token = PRIVATE"
      h.write(path, first .. "\nGET /public\n")
      assert.equal(-1, vim.fn.bufnr(path))
      local context = require("slop.services.ai.context").file(path, { root = root })
      assert.equal(bom .. "@token = <redacted>\nGET /public\n", context.text)
      assert.equal(-1, vim.fn.bufnr(path))
      local red = secrets.redact_text(bom .. "Authorization: Bearer x", path)
      assert.equal(bom .. "Authorization: Bearer <redacted>", red)
      local diff = secrets.redact_diff("@@ -0,0 +1 @@\n+" .. first, { path = path })
      assert.equal("@@ -0,0 +1 @@\n+" .. bom .. "@token = <redacted>", diff)
    end)

    it("protects REST headers, comments and mixed query/form keys in both pattern modes", function()
      local parser = require("slop.modules.rest.parser")
      local lines = {
        "GET /?password=PRIVATE_1&api_key=PRIVATE_2&auth=PRIVATE_3&page=2",
        "X_API_Key: PRIVATE_4",
        "X.Auth.Token : PRIVATE_5",
        "Proxy-Authorization  : Bearer PRIVATE_6",
        "X!$%&'*+^_`|~-Key: PRIVATE_7",
        "# Authorization : Basic PRIVATE_8",
        "  // X-Auth-Token: PRIVATE_9",
        "",
        'user[password]=PRIVATE_a&token[]=PRIVATE_b&auth="PRIVATE c"&name=ok',
      }
      assert.equal(4, #parser.parse(lines).requests[1].headers)
      for _, try_all in ipairs({ true, false }) do
        require("slop").setup({ cloak = { try_all_patterns = try_all } })
        local diff = "@@ -0,0 +1,9 @@\n+" .. table.concat(lines, "\n+")
        local red = secrets.redact_diff(diff, { path = "/p/api.rest" })
        assert.falsy(red:find("PRIVATE", 1, true), red)
        assert.truthy(red:find("Proxy-Authorization  : Bearer <redacted>", 1, true), red)
        assert.truthy(red:find("&page=2", 1, true))
        assert.truthy(red:find("&name=ok", 1, true))
        assert.falsy(secrets.redact_text(table.concat(lines, "\n"), "api.http"):find("PRIVATE", 1, true))
      end
    end)

    it("redacts shell values and continuations, including partial buffer ranges and detached hunks", function()
      local lines = {
        "export NORMAL=public SOME_KEY_KEY=some-value-value",
        "export TOKEN='first",
        "second part",
        "third' # visible",
        'PASSWORD="first\\"',
        'last" # ok',
        "export PATH=/bin",
      }
      local expected = {
        "export NORMAL=public SOME_KEY_KEY=<redacted>",
        "export TOKEN='<redacted>",
        "<redacted>",
        "<redacted>' # visible",
        'PASSWORD="<redacted>',
        '<redacted>" # ok',
        "export PATH=/bin",
      }
      for _, path in ipairs({ ".zshrc", ".bash_profile", "deploy.sh", "run.bash", "env.zsh" }) do
        assert.are.same(expected, (secrets.redact_lines(path, lines)), path)
      end
      local b = vim.api.nvim_create_buf(false, true)
      vim.b[b].slop_secret_path = "/p/.zshrc"
      vim.api.nvim_buf_set_lines(b, 0, -1, false, lines)
      assert.are.same({ "<redacted>" }, (secrets.redact_lines(b, { lines[3] }, 2)))
      assert.is_true(secrets.is_cloaked(b, { 2, 0, 2, 4 }))
      assert.is_false(secrets.is_cloaked(b, { 6, 0, 6, 10 }))
      local diff = secrets.redact_diff("@@ -3 +3 @@\n-second part\n+new part", { path = "/p/.zshrc" })
      assert.falsy(diff:find("part", 1, true), diff)
      require("slop").setup({ cloak = { builtin_patterns = false } })
      assert.are.same(lines, (secrets.redact_lines(b, lines)))
    end)

    it("tracks backslash continuations and arrays in whole files, individual rows and diffs", function()
      local path = "/p/deploy.sh"
      local lines = {
        "export MY_KEY=a\\",
        "second\\",
        "third # ok",
        "TOKEN=literal\\\\",
        "echo public",
        "export \\",
        '  "PGPASSWORD=one',
        'two" "API_KEYS=three"',
        "declare -a API_KEYS=(first",
        "  second # ) is a comment",
        '  "third)" $(printf foo)',
        "  last) # trailing",
        "export PATH=/bin",
      }
      local expected = {
        "export MY_KEY=<redacted>",
        "<redacted>",
        "<redacted> # ok",
        "TOKEN=<redacted>",
        "echo public",
        "export \\",
        '  "PGPASSWORD=<redacted>',
        '<redacted>" "API_KEYS=<redacted>"',
        "declare -a API_KEYS=<redacted>",
        "<redacted>",
        "<redacted>",
        "<redacted> # trailing",
        "export PATH=/bin",
      }
      local buf = vim.api.nvim_create_buf(false, true)
      vim.b[buf].slop_secret_path = path
      vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
      assert.are.same(expected, (secrets.redact_lines(path, lines)))
      for i = #lines, 1, -1 do
        assert.equal(expected[i], secrets.redact_lines(buf, { lines[i] }, i - 1)[1], "line " .. i)
      end
      assert.equal("export MY_KEY=<redacted>\n<redacted>", (secrets.redact_text("export MY_KEY=a\\\r\nb", path)))
      local hunk = secrets.redact_diff("@@ -2 +2 @@\n-second\n+replacement", { path = path })
      assert.equal("@@ -2 +2 @@\n-<redacted>\n+<redacted>", hunk)
    end)

    it("only starts multiline dotenv masking at a quoted value, including dotted and dashed names", function()
      require("slop").setup({ secrets = { block = {} } })
      local lines = {
        "NAME=Pierre's app",
        "# visible",
        "API.KEY = 'first",
        "hidden tail' # ok",
        'NAME=word"word',
        "# still visible",
        'export ACCESS-TOKEN="start',
        'embedded \\" quote',
        'end" # done',
      }
      local expected = {
        "NAME=<redacted>",
        "# visible",
        "API.KEY =<redacted>",
        "<redacted>' # ok",
        "NAME=<redacted>",
        "# still visible",
        "export ACCESS-TOKEN=<redacted>",
        "<redacted>",
        '<redacted>" # done',
      }
      local buf = vim.api.nvim_create_buf(false, true)
      vim.b[buf].slop_secret_path = "/p/.env"
      vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
      assert.are.same(expected, (secrets.redact_lines(buf, lines)))
      for i, line in ipairs(lines) do
        assert.equal(expected[i], secrets.redact_lines(buf, { line }, i - 1)[1])
      end
    end)

    it("keeps dotenv paths ending in a backslash separate from later quoted credentials", function()
      require("slop").setup({ secrets = { block = {} } })
      local lines = {
        [[DIR='C:\x\']],
        "OKPORT=80",
        [[DIR2='C:\dir\' # cache]],
        "export API.KEY = 'first",
        "private tail' # ok",
        [[NAME='it\'s one line']],
        [[TOKEN='it\'s]],
        "a second line' # visible",
        [[TOKEN='escaped at the end\']],
        "still private'",
        "TOKEN='first",
        [[it\'s private' # done]],
        [[DIR3='C:\dir\\']],
        "HOST=x",
      }
      local expected = {
        "DIR=<redacted>",
        "OKPORT=<redacted>",
        "DIR2=<redacted>",
        "export API.KEY =<redacted>",
        "<redacted>' # ok",
        "NAME=<redacted>",
        "TOKEN=<redacted>",
        "<redacted>' # visible",
        "TOKEN=<redacted>",
        "<redacted>'",
        "TOKEN=<redacted>",
        "<redacted>' # done",
        "DIR3=<redacted>",
        "HOST=<redacted>",
      }
      local buf = vim.api.nvim_create_buf(false, true)
      vim.b[buf].slop_secret_path = "/p/.env"
      vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
      assert.are.same(expected, (secrets.redact_lines(buf, lines)))
      assert.equal(table.concat(expected, "\n"), (secrets.redact_text(table.concat(lines, "\n"), buf)))
      for i = #lines, 1, -1 do
        assert.equal(expected[i], secrets.redact_lines(buf, { lines[i] }, i - 1)[1], "row " .. i)
      end
    end)

    it("a query before cloak is loaded still applies cloak rules (capability lazy-load)", function()
      local registry = require("slop.core.registry")
      assert.is_false(registry.is_loaded("cloak"))
      local out, n = secrets.redact_lines("/p/api.http", { "GET /x", "Authorization: Bearer abc.def" })
      assert.is_true(registry.is_loaded("cloak"))
      assert.are.same({ "GET /x", "Authorization: Bearer <redacted>" }, out)
      assert.equal(1, n)
    end)

    it("block = true rules and core globs block whole files", function()
      assert.is_true(secrets.is_blocked("/p/.nvim/state/rest/cookies.txt"))
      assert.is_true(secrets.is_blocked("/home/u/.netrc"))
      assert.is_true(secrets.is_blocked("/home/u/.aws/credentials"))
      assert.is_false(secrets.is_blocked("/p/api.http"))
      assert.is_false(secrets.is_blocked("/p/http-client.env.json"))
    end)

    it("a symlink is redacted with the rules of its target (AI only; display spans follow the name)", function()
      local dir = h.tmpdir("cloaklink")
      h.write(dir .. "/api.http", "GET /x\nAuthorization: Bearer abc\n")
      assert(vim.uv.fs_symlink(dir .. "/api.http", dir .. "/requests.txt"))
      local lines = { "GET /x", "Authorization: Bearer abc" }
      assert.are.same(
        { "GET /x", "Authorization: Bearer <redacted>" },
        (secrets.redact_lines(dir .. "/requests.txt", lines))
      )
      vim.cmd.edit(dir .. "/requests.txt")
      local buf = vim.api.nvim_get_current_buf()
      assert.is_true(secrets.is_cloaked(buf, { 1, 0, 1, 25 }))
      assert.equal("GET /x\nAuthorization: Bearer <redacted>", (secrets.redact_text(table.concat(lines, "\n"), buf)))
    end)

    it("redact_diff redacts cloak spans of non-blocked files", function()
      local diff = table.concat({
        "diff --git a/api.http b/api.http",
        "--- a/api.http",
        "+++ b/api.http",
        "@@ -1,2 +1,2 @@",
        " GET https://x",
        "-Authorization: Bearer old",
        "+Authorization: Bearer new",
        "diff --git a/.nvim/state/rest/cookies.txt b/.nvim/state/rest/cookies.txt",
        "@@ -1 +1 @@",
        "+x\tsid\tabc",
      }, "\n")
      local out = secrets.redact_diff(diff)
      assert.truthy(out:find("+Authorization: Bearer <redacted>", 1, true))
      assert.truthy(out:find("-Authorization: Bearer <redacted>", 1, true))
      assert.truthy(out:find("[slop: diff of .nvim/state/rest/cookies.txt omitted]", 1, true))
      assert.falsy(out:find("sid", 1, true))
    end)

    it("display toggles never disable redaction; is_cloaked follows text", function()
      require("slop").cloak.disable()
      local buf = vim.api.nvim_create_buf(false, true)
      vim.b[buf].slop_secret_path = "/p/api.http"
      vim.api.nvim_buf_set_lines(buf, 0, -1, false, { "GET /x", "Cookie: sid=1" })
      assert.is_true(secrets.is_cloaked(buf))
      assert.is_true(secrets.is_cloaked(buf, { 1, 8, 1, 10 }))
      assert.is_false(secrets.is_cloaked(buf, { 0, 0, 0, 6 }))
      assert.is_false(secrets.is_cloaked(buf, { 1, 0, 1, 7 }), "header name is not secret")
      assert.equal("GET /x\nCookie: <redacted>", (secrets.redact_text("GET /x\nCookie: sid=1", buf)))
    end)

    it("user rules (cloak.patterns) and add_rules() feed redaction", function()
      require("slop").setup({
        cloak = { patterns = { { file_pattern = "*.yaml", cloak_pattern = "(password: ).+", replace = "%1" } } },
      })
      assert.are.same({ "password: <redacted>" }, (secrets.redact_lines("/p/a.yaml", { "password: x" })))
      assert.are.same({ "A=1" }, (secrets.redact_lines("/p/x.envish", { "A=1" })))
      require("slop").cloak.add_rules(
        "mine",
        { { file_pattern = "*.ini", cloak_pattern = "(key=).+", replace = "%1" } }
      )
      assert.are.same({ "key=<redacted>" }, (secrets.redact_lines("/p/a.ini", { "key=v" })))
      require("slop").cloak.remove_rules("mine")
      assert.are.same({ "key=v" }, (secrets.redact_lines("/p/a.ini", { "key=v" })))
    end)

    it("file patterns ignore letter case", function()
      local red = secrets.redact_lines("/p/API.HTTP", { "Authorization: Bearer x" })
      assert.are.same({ "Authorization: Bearer <redacted>" }, red)
      assert.is_true(secrets.is_blocked("/home/u/.AWS/Credentials"))
      assert.is_true(secrets.is_blocked("/p/.Nvim/State/rest/cookies.txt"))
    end)

    it("an invalid cloak option does not switch AI redaction off: a fallback provider takes over", function()
      local notes = {}
      vim.notify = function(m)
        notes[#notes + 1] = m
      end
      local registry = require("slop.core.registry")
      require("slop").setup({
        cloak = {
          render = "overlayy", -- a typo in a display option: the module does not load
          exclude = { "example.yaml" },
          patterns = {
            { file_pattern = "*.yaml", cloak_pattern = "(password: ).+", replace = "%1" },
            { file_pattern = { "*.ini", "*.cfg" }, cloak_pattern = "(key=.+" }, -- does not compile
          },
        },
      })
      local http = { "GET /x", "Authorization: Bearer abc.def" }
      assert.are.same({ "GET /x", "Authorization: Bearer <redacted>" }, (secrets.redact_lines("/p/api.http", http)))
      assert.is_false(registry.is_loaded("cloak"))
      -- builtin `block = true` rules, the user's valid rule (and exclude), the files of the invalid rule
      assert.is_true(secrets.is_blocked("/p/.nvim/state/rest/cookies.txt"))
      assert.are.same({ "password: <redacted>" }, (secrets.redact_lines("/p/a.yaml", { "password: x" })))
      assert.are.same({ "password: x" }, (secrets.redact_lines("/p/example.yaml", { "password: x" })))
      assert.is_true(secrets.is_blocked("/p/app.ini"))
      assert.is_true(secrets.is_blocked("/p/app.cfg"))
      assert.is_false(secrets.is_blocked("/p/app.txt"))
      local told = vim.tbl_filter(function(m)
        return m:find("could not load", 1, true) ~= nil
      end, notes)
      assert.equal(1, #told, vim.inspect(notes))
      assert.matches("AI requests are still redacted", told[1])
      assert.matches("files of the invalid rules are blocked", told[1])
      -- add_rules() sets count meanwhile
      local api = require("slop.modules.cloak").api
      api.add_rules("mine", { { file_pattern = "*.toml", cloak_pattern = "(token = ).+", block = true } })
      assert.is_true(secrets.is_blocked("/p/x.toml"))
      api.remove_rules("mine")
      assert.is_false(secrets.is_blocked("/p/x.toml"))
      -- no masks on screen meanwhile, and nothing breaks for the display side
      assert.are.same({}, api.spans(0))

      -- the config is fixed: the module loads and its own provider replaces the fallback
      require("slop").setup({ cloak = {} })
      assert.are.same({ "GET /x", "Authorization: Bearer <redacted>" }, (secrets.redact_lines("/p/api.http", http)))
      assert.is_true(registry.is_loaded("cloak"))
      assert.is_false(secrets.is_blocked("/p/app.ini"))
      assert.are.same({ "password: x" }, (secrets.redact_lines("/p/a.yaml", { "password: x" })))
      assert.equal(1, #secrets.providers())

      -- an invalid option given to the loaded module: it keeps its last valid config
      require("slop").setup({ cloak = { cloak_character = "" } })
      assert.are.same({ "GET /x", "Authorization: Bearer <redacted>" }, (secrets.redact_lines("/p/api.http", http)))
      assert.equal(1, #secrets.providers())
    end)

    it("the fallback provider goes when cloak is disabled", function()
      require("slop").setup({ cloak = { cloak_character = "" } })
      local http = { "Authorization: Bearer abc.def" }
      assert.are.same({ "Authorization: Bearer <redacted>" }, (secrets.redact_lines("/p/api.http", http)))
      assert.equal(1, #secrets.providers())
      require("slop").setup({ cloak = false })
      assert.are.same(http, (secrets.redact_lines("/p/api.http", http)))
      assert.equal(0, #secrets.providers())
      assert.is_true(secrets.is_blocked("/p/.env"))
    end)

    it("preserves redaction across invalid enabled flags, recovery and opt-out", function()
      local slop = require("slop")
      local registry = require("slop.core.registry")
      local function covered(flag)
        slop.setup({ cloak = { enabled = flag } })
        assert.equal("Cookie: <redacted>", (secrets.redact_text("Cookie: private", "/p/x.http")))
        assert.is_true(secrets.is_blocked("/p/.nvim/state/x"))
        assert.equal(flag == true, registry.is_loaded("cloak"))
        assert.equal(1, #secrets.providers())
      end
      covered(1)
      covered(true)
      covered("yes")
      covered(true)
      for _, off in ipairs({ false, { enabled = false } }) do
        slop.setup({ cloak = off })
        assert.equal("Cookie: private", (secrets.redact_text("Cookie: private", "/p/x.http")))
        assert.is_false(secrets.is_blocked("/p/.nvim/state/x"))
        assert.equal(0, #secrets.providers())
        covered(1)
      end
    end)

    it("blocks all files for unusable globs on startup and retains a good live policy on bad setup", function()
      local slop = require("slop")
      local notes = {}
      vim.notify = function(msg)
        notes[#notes + 1] = msg
      end
      local good = { file_pattern = "*.yaml", cloak_pattern = "(password: ).+", replace = "%1" }
      local bad = { file_pattern = "*.{yaml,yml", cloak_pattern = "(password: ).+", replace = "%1" }
      local dir = h.tmpdir("cloak-fallback")
      local path, value = dir .. "/app.yaml", "password: SYNTHETIC"
      h.write(path, value)
      local context = require("slop.services.ai.context")
      for _, patterns in ipairs({ { bad }, good, { { file_pattern = { "*.yaml", "*.{" }, cloak_pattern = "=.+" } } }) do
        notes = {}
        slop.setup({ cloak = { patterns = patterns }, secrets = { agent_reads = "allow" } })
        assert.equal("<redacted>", (secrets.redact_text(value, path)))
        assert.is_true(secrets.is_blocked(dir .. "/other.txt"))
        assert.is_nil((context.file(path, { root = dir })))
        local read = require("slop.services.ai.acp").read_text_file({ path = path }, { root = dir })
        assert.equal("<redacted>", read)
        assert.matches("All named files are blocked for AI", table.concat(notes, "\n"))
      end
      slop.setup({ cloak = { patterns = { good } } })
      assert.equal("password: <redacted>", context.file(path, { root = dir }).text)
      assert.is_false(secrets.is_blocked(dir .. "/other.txt"))
      slop.setup({ cloak = { patterns = { bad } } })
      assert.equal("password: <redacted>", context.file(path, { root = dir }).text)
    end)

    it("cloak disabled in config -> no cloak provider (core block list still applies)", function()
      require("slop").setup({ cloak = { enabled = false } })
      assert.are.same({ "Cookie: sid=1" }, (secrets.redact_lines("/p/api.http", { "Cookie: sid=1" })))
      assert.is_true(secrets.is_blocked("/p/.env"))
      assert.is_false(require("slop.core.registry").is_loaded("cloak"))
    end)
  end)
end)
