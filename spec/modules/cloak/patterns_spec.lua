-- cloak pattern matching: cloak.nvim semantics as the oracle, plus the bugs it no longer has.
local h = require("helpers")

describe("cloak patterns", function()
  local P
  before_each(function()
    h.reset()
    P = require("slop.modules.cloak.patterns")
  end)

  local function spans(rule_list, line, opts)
    local out = {}
    for _, s in ipairs(P.compute(P.normalize(rule_list), { line }, 0, opts)) do
      out[#out + 1] = { line:sub(s.col + 1, s.end_col), s.prefix }
    end
    return out
  end

  it("default rule keeps the '=' visible and masks the rest (greedy, incl. comments)", function()
    local r = { { file_pattern = ".env*", cloak_pattern = "=.+" } }
    assert.are.same({ { "value # c", "" } }, spans(r, "KEY=value # c"))
    assert.are.same({}, spans(r, "# just a comment"))
    assert.are.same({}, spans(r, "EMPTY="))
  end)

  it("normalises replace like cloak.nvim (README example)", function()
    local rules = {
      {
        file_pattern = ".env*",
        cloak_pattern = { "(a=).+", { "(b=).+" }, { "(c=).+", replace = "[inner] %1" } },
        replace = "[outer] %1",
      },
    }
    local n = P.normalize(rules)[1]
    assert.equal("[outer] %1", n.patterns[1].replace)
    assert.is_nil(n.patterns[2].replace, "inner table does not inherit")
    assert.equal("[inner] %1", n.patterns[3].replace)
    -- prefix differing from the original is drawn over the whole match
    assert.are.same({ { "a=1234567890ab", "[outer] a=" } }, spans(rules, "a=1234567890ab"))
    -- no replace -> legacy first char stays visible
    assert.are.same({ { "=1234567890ab", "" } }, spans(rules, "b=1234567890ab"))
    assert.are.same({ { "c=1234567890ab", "[inner] c=" } }, spans(rules, "c=1234567890ab"))
  end)

  it("a replace equal to the original keeps it as real text", function()
    local r = { { file_pattern = "*", cloak_pattern = "(token: ).+", replace = "%1" } }
    assert.are.same({ { "hunter2", "" } }, spans(r, "token: hunter2"))
  end)

  it("the legacy visible first character is a whole (multibyte) character", function()
    local r = { { file_pattern = "*", cloak_pattern = "：%S+" } }
    assert.are.same({ { "secret", "" } }, spans(r, "名前：secret # note"))
    r = { { file_pattern = "*", cloak_pattern = "é.+" } }
    assert.are.same({ { "tait", "" } }, spans(r, "x=était"))
  end)

  it("replace without capture groups is ignored (legacy first char)", function()
    local r = { { file_pattern = "*", cloak_pattern = "=.+", replace = "XX" } }
    assert.are.same({ { "abc", "" } }, spans(r, "K=abc"))
  end)

  it("replace may be a function or a table", function()
    local r = {
      {
        file_pattern = "*",
        cloak_pattern = "(k=).+",
        replace = function(c)
          return "<" .. c .. ">"
        end,
      },
    }
    assert.are.same({ { "k=12345678", "<k=>" } }, spans(r, "k=12345678"))
    r = { { file_pattern = "*", cloak_pattern = "(%w+=).+", replace = { ["k="] = "K:" } } }
    assert.are.same({ { "k=123", "K:" } }, spans(r, "k=123"))
  end)

  it("finds multiple matches per line", function()
    local r = { { file_pattern = "*", cloak_pattern = "=%w+" } }
    assert.are.same({ { "x1", "" }, { "y22", "" } }, spans(r, "A=x1 B=y22"))
  end)

  it("touching matches: the search goes on at the last char of a match, like cloak.nvim", function()
    -- `%d%d%d` matches 123, 345, 567, 789: each one's visible first char lies under the previous mask
    -- (going on after the match instead matched 123, 456, 789 and left 4 and 7 visible)
    local line = "pin 123456789"
    local masked = {}
    for _, sp in ipairs(P.compute(P.normalize({ { file_pattern = "*", cloak_pattern = "%d%d%d" } }), { line }, 0)) do
      for c = sp.col + 1, sp.end_col do
        masked[c] = true
      end
    end
    for c = 6, #line do
      assert.is_true(masked[c] == true, ("column %d (%s) not masked"):format(c, line:sub(c, c)))
    end
    assert.is_nil(masked[5], "the first char of the run stays visible")
  end)

  it("try_all_patterns: earliest start, tie -> longest; false -> list order", function()
    local r = { { file_pattern = "*", cloak_pattern = { "b=%w", "a=%w+", "a=%w+%s%w+" } } }
    assert.are.same({ { "=1 2", "" }, { "=3", "" } }, spans(r, "a=1 2 b=3"))
    assert.are.same(
      { { "=3", "" } },
      spans(r, "a=1 2 b=3", { try_all_patterns = false }),
      "first pattern in list order that matches anywhere"
    )
  end)

  -- Instrument only synchronous scans in this test process. Always restore
  -- the library, including when the scanner raises an error.
  local function count_searches(line, fn, ...)
    local original, counts, total = string.find, {}, 0
    -- selene: allow(incorrect_standard_library_use)
    string.find = function(text, pat, ...)
      if text == line then
        total = total + 1
        counts[pat] = (counts[pat] or 0) + 1
      end
      return original(text, pat, ...)
    end
    local ok, result = pcall(fn, ...)
    -- selene: allow(incorrect_standard_library_use)
    string.find = original
    assert(ok, result)
    return result, counts, total
  end

  it("reuses deferred matches and misses, but retries ^ relative to the next start", function()
    local pats = { { "XX" }, { "later=%w+" }, { "=%w+" } }
    local line = ("a=one "):rep(400) .. "later=two"
    local result, counts = count_searches(line, P.match_line, line, pats, true)
    assert.equal(401, #result)
    for i = 1, 400 do
      assert.equal("one", line:sub(result[i].col + 1, result[i].end_col))
    end
    assert.equal("ater=two", line:sub(result[401].col + 1, result[401].end_col))
    assert.equal(1, counts.XX)
    assert.equal(2, counts["later=%w+"])
    local anchored = { { file_pattern = "*", cloak_pattern = { "=x", "^xyz" } } }
    assert.are.same({ { "x", "" }, { "yz", "" } }, spans(anchored, "a=xyz"))
  end)

  it("terminates on single-char and empty matches (cloak.nvim infinite loop)", function()
    local r = { { file_pattern = "*", cloak_pattern = "=%S*" } }
    assert.are.same({ { "x", "" } }, spans(r, "A= B=x"))
    r = { { file_pattern = "*", cloak_pattern = "x*" } }
    assert.are.same({}, spans(r, "abc"))
    r = { { file_pattern = "*", cloak_pattern = "." } }
    assert.equal(0, #spans(r, "abc"), "1-char matches only keep the legacy visible char")
  end)

  it("stacked rules compose and overlapping spans merge", function()
    local rules = P.normalize({
      { file_pattern = "*.yaml", cloak_pattern = "(password: ).+", replace = "%1" },
      { file_pattern = "secrets/*", cloak_pattern = "(token: ).+", replace = "%1" },
      { file_pattern = "*.yaml", cloak_pattern = "(pass)word: .+", replace = "%1" },
    })
    local path = "/p/x/secrets/app.yaml"
    local applied = P.rules_for(rules, path)
    assert.equal(3, #applied)
    local s = P.compute(applied, { "password: a", "token: b" }, 3)
    assert.are.same({
      { row = 3, col = 4, end_col = 11, prefix = "" },
      { row = 4, col = 7, end_col = 8, prefix = "" },
    }, s)
  end)

  it("file patterns: no '/' -> basename, else full path; exclude wins", function()
    local rules = P.normalize({
      { file_pattern = ".env*", cloak_pattern = "=.+" },
      { file_pattern = "config/*.yaml", cloak_pattern = ":.+" },
    })
    assert.equal(1, #P.rules_for(rules, "/a/b/.env.local"))
    assert.equal(1, #P.rules_for(rules, "/a/.envrc"))
    assert.equal(0, #P.rules_for(rules, "/a/env"))
    assert.equal(1, #P.rules_for(rules, "/a/config/db.yaml"))
    assert.equal(0, #P.rules_for(rules, "/a/other/db.yaml"))
    assert.equal(0, #P.rules_for(rules, "/a/.env.example", { ".env.example" }))
    assert.equal(0, #P.rules_for(rules, ""))
    -- letter case is ignored, in the rules' globs and in `exclude`
    assert.equal(1, #P.rules_for(rules, "/a/.ENV.Local"))
    assert.equal(1, #P.rules_for(rules, "/a/Config/DB.YAML"))
    assert.equal(0, #P.rules_for(rules, "/a/.ENV.EXAMPLE", { ".env.example" }))
    local upper = P.normalize({ { file_pattern = "*.YAML", cloak_pattern = ":.+" } })
    assert.equal(1, #P.rules_for(upper, "/a/db.yaml"))
  end)

  it("validate reports file patterns that are no valid globs (they would match no file)", function()
    local errs = P.validate({
      { file_pattern = ".env*", cloak_pattern = "=.+" },
      { file_pattern = "*.{yaml,yml", cloak_pattern = ":.+" },
      { file_pattern = { "*.ini", "", "secret[0-9.txt" }, cloak_pattern = "=.+" },
    }, "patterns")
    assert.equal(3, #errs, vim.inspect(errs))
    assert.matches("^patterns%[2%]%.file_pattern: invalid glob", errs[1])
    assert.matches("^patterns%[3%]%.file_pattern%[2%]: invalid glob", errs[2])
    assert.matches("^patterns%[3%]%.file_pattern%[3%]: invalid glob", errs[3])
  end)

  it("validate reports bad patterns with paths", function()
    local errs = P.validate({
      { file_pattern = ".env*", cloak_pattern = "=.+" },
      { file_pattern = 3, cloak_pattern = { "ok", "[unclosed" } },
      { file_pattern = "*", cloak_pattern = { { "(%" } } },
    }, "patterns")
    assert.equal(3, #errs)
    assert.matches("^patterns%[2%]%.file_pattern", errs[1])
    assert.matches("^patterns%[2%]%.cloak_pattern%[2%]: invalid Lua pattern", errs[2])
    assert.matches("^patterns%[3%]%.cloak_pattern%[1%]%[1%]", errs[3])
    assert.are.same({}, P.validate(P.builtin, "builtin"))
  end)

  it("rejects single rules, sparse lists and malformed inner lists", function()
    local rule = { file_pattern = "*.yaml", cloak_pattern = ":.+" }
    assert.matches("list of rules", P.validate(rule, "patterns")[1])
    assert.matches("list of rules", P.validate({ [2] = rule }, "patterns")[1])
    for _, field in ipairs({ "file_pattern", "cloak_pattern" }) do
      local r = vim.deepcopy(rule)
      r[field] = { [1] = r[field], [3] = "lost" }
      assert.matches(field, P.validate({ r }, "patterns")[1])
    end
    local valid = { { file_pattern = "*", cloak_pattern = { "(a=).+", replace = "%1" } } }
    assert.are.same({}, P.validate(valid, "patterns"))
  end)

  it("validate catches pattern errors that only show up when the matcher reaches them", function()
    -- string.find("", pat) accepts all of these; matching "API_KEY=x" etc. throws
    local bad = {
      ["(password: .+"] = "unfinished capture",
      ["=.+%"] = "ends with '%%'",
      ["=[%w"] = "missing ']'",
      ["=%f"] = "missing '%[' after '%%f'",
      ["=%f[%w"] = "missing ']'",
      ["password: %b"] = "missing arguments to '%%b'",
      ["a%1(b)"] = "invalid capture index",
      ["x%0"] = "invalid capture index",
      ["a)"] = "invalid pattern capture",
      [("(.)"):rep(33)] = "too many captures",
    }
    for pat, err in pairs(bad) do
      local errs = P.validate({ { file_pattern = "*", cloak_pattern = pat } }, "patterns")
      assert.equal(1, #errs, pat)
      assert.matches("^patterns%[1%]%.cloak_pattern: invalid Lua pattern .*" .. err, errs[1])
    end
    local good = { "=.+", "(%w+)=%1", "[]]", "[^]]+", "[%]]", "%b()", "%f[%w]%w+", "()=", "%%", "^(%s*)%S.*" }
    for _, pat in ipairs(good) do
      assert.are.same({}, P.validate({ { file_pattern = "*", cloak_pattern = pat } }, "patterns"), pat)
    end
  end)

  it("compute fails closed when a pattern throws anyway: the whole line is a span, reported once", function()
    local msgs = {}
    local notify = vim.notify
    vim.notify = function(m)
      msgs[#msgs + 1] = m
    end
    local rules = P.normalize({ { file_pattern = "*", cloak_pattern = "(password: .+" } }, "mine")
    local s = P.compute(rules, { "user: me", "password: hunter2", "" }, 4)
    assert.are.same({ { row = 5, col = 0, end_col = 17, prefix = "" } }, s)
    P.compute(rules, { "password: again" }, 0)
    vim.wait(20)
    vim.notify = notify
    assert.equal(1, #msgs)
    assert.matches("mine%[1%]: pattern error %(unfinished capture%)", msgs[1])
  end)

  describe("builtin rules", function()
    local function apply(path, line)
      local rules = P.rules_for(P.normalize(P.builtin), path)
      local out = {}
      for _, s in ipairs(P.compute(rules, { line }, 0)) do
        out[#out + 1] = line:sub(s.col + 1, s.end_col)
      end
      return out
    end

    it("http-client env json string values", function()
      assert.are.same({ "abc123" }, apply("/p/http-client.private.env.json", '    "token": "abc123",'))
      local spaced = '{"token" : "abc123","other"\t:\t"xyz"}'
      assert.are.same({ "abc123", "xyz" }, apply("/p/http-client.private.env.json", spaced))
      assert.are.same({ "localhost" }, apply("/p/http-client.env.json", '"host": "localhost"'))
      assert.are.same({}, apply("/p/http-client.env.json", '  "dev": {'))
      -- an escaped quote does not end the masked value
      assert.are.same({ 'has\\"quote"' }, apply("/p/http-client.private.env.json", '  "password": "has\\"quote",'))
      assert.are.same({ [[a\"tail\\"]], "ok" }, apply("/p/http-client.env.json", [[{"x":"a\"tail\\","y":"ok"}]]))
    end)

    it(".npmrc / .netrc / aws credentials", function()
      assert.are.same({ '"user:pass"' }, apply("/h/.yarnrc.yml", 'npmAuthIdent: "user:pass"'))
      assert.are.same({ "npm_XYZ" }, apply("/h/.npmrc", "//registry.npmjs.org/:_authToken=npm_XYZ"))
      assert.are.same({ "s3cr3t" }, apply("/h/.netrc", "machine x login me password s3cr3t"))
      assert.are.same({ "wJalr" }, apply("/h/.aws/credentials", "aws_secret_access_key = wJalr"))
      assert.are.same({}, apply("/h/notaws/credentials.txt", "aws_secret_access_key = wJalr"))
    end)

    it(".nvim/state files are masked entirely", function()
      assert.are.same(
        { "example.com\tFALSE\t/\tsid\tabc" },
        apply("/p/.nvim/state/rest/cookies.txt", "  example.com\tFALSE\t/\tsid\tabc")
      )
    end)

    it(".http Authorization / Cookie header values and token vars", function()
      assert.are.same({ "xyz.abc" }, apply("/p/api.http", "Authorization: Bearer xyz.abc"))
      assert.are.same({ "{{token}}" }, apply("/p/api.http", "Authorization: {{token}}"))
      assert.are.same({ "sid=1; a=2" }, apply("/p/api.rest", "Cookie: sid=1; a=2"))
      assert.are.same({ "k" }, apply("/p/api.http", "X-API-Key: k"))
      assert.are.same({ "abc" }, apply("/p/api.http", "@auth_token = abc"))
      assert.are.same({}, apply("/p/api.http", "GET https://example.com/auth"))
      assert.are.same({}, apply("/p/api.http", "Content-Type: application/json"))
    end)

    it(".http: secret-ish variables, case-insensitive headers, query/form values, JSON bodies", function()
      local cases = {
        ["@password = hunter2"] = "hunter2",
        ["@api_key = abc123"] = "abc123",
        ["@client_secret = s3cr3t"] = "s3cr3t",
        ["@apiKey=xyz"] = "xyz",
        ["AUTHORIZATION: Bearer abc.def"] = "abc.def",
        ["Proxy-Authorization: Basic dXNlcg=="] = "dXNlcg==",
        ["X-Auth-Token: abc123"] = "abc123",
        ["Api-Key: abc123"] = "abc123",
        ["GET https://x/y?api_key=abc&page=2 HTTP/1.1"] = "abc",
        ["user=me&password=hunter2"] = "hunter2",
        ['  "password": "hunter2",'] = 'hunter2"',
      }
      for line, want in pairs(cases) do
        assert.are.same({ want }, apply("/p/api.rest", line), line)
      end
      for _, line in ipairs({ "Host: example.com", "Accept: */*", "@baseUrl = https://example.com", "GET /users" }) do
        assert.are.same({}, apply("/p/api.http", line), line)
      end
    end)

    it(".http JSON bodies: a value is masked up to ITS closing quote, the fields after it stay", function()
      local cases = {
        ['{"apiKey":"abc","n":1}'] = { 'abc"' },
        ['{"password": "hunter2", "user": "bob", "note": "x"}'] = { 'hunter2"' },
        ['{"user": "bob", "token": "t1", "page": "2", "secret": "s2"}'] = { 't1"', 's2"' },
        -- escapes: \" and \\ belong to the value, also right before its closing quote
        ['{"password": "a\\"b", "user": "bob"}'] = { 'a\\"b"' },
        ['{"password": "a\\"b\\"c", "user": "bob"}'] = { 'a\\"b\\"c"' },
        ['{"password": "ends\\\\", "user": "bob"}'] = { 'ends\\\\"' },
        ['{"password": "q\\"", "user": "bob"}'] = { 'q\\""' },
        ['{"token": "l1\\nl2\\nl3\\nl4\\n", "user": "bob"}'] = { 'l1\\nl2\\nl3\\nl4\\n"' },
        ['{"token": "a\\"b\\"c\\"d\\"", "user": "bob"}'] = { 'a\\"b\\"c\\"d\\""' },
        [ [[{"token":"a\"b\"c\"d\\","user":"bob"}]] ] = { [[a\"b\"c\"d\\"]] },
        [ [[{"token":"abc\"still open\]] ] = { [[abc\"still open\]] },
        ['{"user":"bob", "password":"partial'] = { "partial" },
        -- one character, and nothing to hide
        ['{"key": "k", "user": "bob"}'] = { 'k"' },
        ['{"password": "", "user": "bob"}'] = {},
        ['{"token": 12345, "user": "bob"}'] = {},
        ['{"note": "token", "user": "bob"}'] = {},
      }
      for line, want in pairs(cases) do
        assert.are.same(want, apply("/p/api.http", line), line)
      end
    end)

    it("scans long HTTP bodies once per field, including mixed key names", function()
      local fields, expected = {}, {}
      for i = 1, 400 do
        local value = ("a"):rep(32) .. i
        fields[i] = ('"%s":"%s"'):format(i % 2 == 0 and "secret" or "password", value)
        expected[i] = value .. '"'
      end
      local line = "{" .. table.concat(fields, ",") .. "}"
      local result, _, n = count_searches(line, apply, "/p/api.http", line)
      assert.are.same(expected, result)
      assert.truthy(n <= 3 * #fields, n .. " searches")
    end)

    it("protects only credential assignments in shell configuration and scripts", function()
      local values = {
        ["export SOME_KEY_KEY=some-value-value"] = { "some-value-value" },
        ['export "MY_KEY=x"'] = { "x" },
        [ [[local 'PGPASSWORD=one two' "API_KEYS=abc" PATH=/bin]] ] = { "one two", "abc" },
        [ [[declare -rx "TOKEN=one \" two" 'NORMAL=ok']] ] = { [[one \" two]] },
        [ [[typeset -gx 'DB_PASS=one' "MY_KEY=two"; echo "KEY=sample"]] ] = { "one", "two" },
        [ [[readonly "API_KEY=unfinished value]] ] = { "unfinished value" },
        [ [[export "MY_KEY=first"suffix]] ] = { [[first"suffix]] },
        [ [[export "PATH=/bin" "KEYBOARD=uk" "MONKEYS=two"]] ] = {},
        [ [[API_KEYS[0]=abc API_KEYS[dev]+=xyz]] ] = { "abc", "xyz" },
        [ [[API_KEYS+=(one "a ) b" 'three' four\ five) # public]] ] = { [[(one "a ) b" 'three' four\ five)]] },
        [ [[declare -a COLORS=(red blue) PGPASSWORD=value]] ] = { "value" },
        ["  export API_TOKEN = 'a # b'  # keep"] = { "a # b" },
        [ [[DB_PASSWORD="a \" b" ; echo ok]] ] = { [[a \" b]] },
        [ [[export TOKEN=$'abc\' def' # comment]] ] = { [[$'abc\' def']] },
        ["export API_SECRET = abcde== # keep"] = { "abcde==" },
        [ [[export EMPTY= SECRET=foo\ bar USER=public]] ] = { [[foo\ bar]] },
        ["# export AWS_SECRET_ACCESS_KEY=demo123"] = { "demo123" },
        ["local clientSecret='several words"] = { "several words" },
        ['typeset -gx KEY="one" TOKEN=two; export USER=me'] = { "one", "two" },
        ["export PATH=$HOME/bin:$PATH LANG=C KEYBOARD=us MONKEY=banana"] = {},
        ["PWD=/tmp SSH_AUTH_SOCK=/tmp/socket EDITOR=nvim"] = {},
        [ [[echo "export KEY=fake" # ordinary text]] ] = {},
        [ [[PASSWORD=$(printf '%s' "synthetic input") # public]] ] = { [[$(printf '%s' "synthetic input")]] },
      }
      for line, expected in pairs(values) do
        assert.are.same(expected, apply("/p/.zshrc", line), line)
      end
      for _, path in ipairs({
        ".zshenv",
        ".zprofile",
        ".zlogin",
        ".bashrc",
        ".bash_profile",
        ".profile",
        ".kshrc",
        "/etc/zsh/zshrc",
        "/etc/bash.bashrc",
        "run.sh",
        "run.bash",
        "run.zsh",
      }) do
        assert.are.same({ "value" }, apply(path, "export MY_CREDENTIALS=value"), path)
      end
      assert.are.same({}, apply("ordinary.txt", "export PASSWORD=visible"))
    end)
  end)
end)
