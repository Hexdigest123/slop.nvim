local h = require("helpers")
local vars = require("slop.modules.rest.vars")

describe("rest vars", function()
  describe("precedence: prompt > file > env > .env > process", function()
    local cases = {
      { "prompt wins", { prompt = { x = "P" }, file = { x = "F" }, env = { x = "E" }, dotenv = { x = "D" } }, "P" },
      { "file over env", { file = { x = "F" }, env = { x = "E" }, dotenv = { x = "D" } }, "F" },
      { "env over .env", { env = { x = "E" }, dotenv = { x = "D" } }, "E" },
      {
        ".env over process",
        {
          dotenv = { x = "D" },
          process = function()
            return "PROC"
          end,
        },
        "D",
      },
      {
        "process last",
        {
          process = function(n)
            return n == "x" and "PROC" or nil
          end,
        },
        "PROC",
      },
    }
    for _, c in ipairs(cases) do
      it(c[1], function()
        local out, missing = vars.expand("{{x}}", c[2])
        assert.equal(c[3], out)
        assert.are.same({}, missing)
      end)
    end

    it("process env can be disabled", function()
      vim.env.SLOP_REST_TEST_VAR = "yes"
      assert.equal("yes", (vars.expand("{{SLOP_REST_TEST_VAR}}", {})))
      local out, missing = vars.expand("{{SLOP_REST_TEST_VAR}}", { process = false })
      assert.equal("{{SLOP_REST_TEST_VAR}}", out)
      assert.are.same({ "SLOP_REST_TEST_VAR" }, missing)
    end)
  end)

  it("expands nested file vars (file var referencing env), whitespace inside braces", function()
    local ctx = { file = { base = "{{HOST}}/api", url = "{{ base }}/users" }, env = { HOST = "http://h" } }
    assert.equal("http://h/api/users?x=1", (vars.expand("{{url}}?x=1", ctx)))
  end)

  it("reports every unresolved variable once and keeps the text", function()
    local out, missing = vars.expand("{{a}}/{{b}}/{{a}}/{{ok}}", { file = { ok = "1" }, process = false })
    assert.equal("{{a}}/{{b}}/{{a}}/1", out)
    assert.are.same({ "a", "b" }, missing)
    assert.equal("unresolved variables: {{a}}, {{b}}", vars.unresolved_message(missing))
    assert.equal("unresolved variable: {{a}}", vars.unresolved_message({ "a" }))
  end)

  it("detects cycles instead of looping", function()
    local _, missing = vars.expand("{{a}}", { file = { a = "{{b}}", b = "{{a}}" }, process = false })
    assert.are.same({ "a" }, missing)
  end)

  it("prompt answers are not re-expanded", function()
    assert.equal("{{raw}}", (vars.expand("{{p}}", { prompt = { p = "{{raw}}" } })))
  end)

  describe("dynamic variables", function()
    it("$uuid / $random.uuid", function()
      local a = vars.expand("{{$uuid}}", {})
      local b = vars.expand("{{$random.uuid}}", {})
      assert.matches("^%x%x%x%x%x%x%x%x%-%x%x%x%x%-4%x%x%x%-[89ab]%x%x%x%-%x%x%x%x%x%x%x%x%x%x%x%x$", a)
      assert.not_equal(a, b)
    end)
    it("$timestamp / $isoTimestamp", function()
      local ts = tonumber((vars.expand("{{$timestamp}}", {})))
      assert.truthy(ts and math.abs(ts - os.time()) < 5)
      assert.matches("^%d%d%d%d%-%d%d%-%d%dT%d%d:%d%d:%d%dZ$", (vars.expand("{{$isoTimestamp}}", {})))
    end)
    it("$randomInt [min max]", function()
      for _ = 1, 20 do
        local n = tonumber((vars.expand("{{$randomInt 5 7}}", {})))
        assert.truthy(n >= 5 and n <= 7)
      end
      local d = tonumber((vars.expand("{{$randomInt}}", {})))
      assert.truthy(d >= 0 and d <= 1000)
    end)
    it("$processEnv / $dotenv", function()
      vim.env.SLOP_REST_PE = "pe"
      assert.equal("pe", (vars.expand("{{$processEnv SLOP_REST_PE}}", {})))
      assert.equal("dv", (vars.expand("{{$dotenv K}}", { dotenv = { K = "dv" } })))
      local _, missing = vars.expand("{{$dotenv MISSING}}", { dotenv = {} })
      assert.are.same({ "$dotenv MISSING" }, missing)
    end)
    it("user dynamic functions and unknown names", function()
      local ctx = {
        dynamic = {
          hello = function(args)
            return "hi " .. args
          end,
        },
      }
      assert.equal("hi bob", (vars.expand("{{$hello bob}}", ctx)))
      local _, missing = vars.expand("{{$nope}}", ctx)
      assert.are.same({ "$nope" }, missing)
    end)
  end)

  describe("chaining", function()
    local res = {
      status = 200,
      headers = { { "Content-Type", "application/json" }, { "X-Request-Id", "rid-1" } },
      body = vim.json.encode({ token = "tok", user = { id = 7, tags = { "a", "b" } }, ["odd key"] = true }),
    }
    local ctx = {
      response = function(name)
        return name == "login" and res or nil
      end,
    }
    local cases = {
      { "{{login.response.body.$.token}}", "tok" },
      { "{{login.response.body.$.user.id}}", "7" },
      { "{{login.response.body.$.user.tags[1]}}", "b" },
      { "{{login.response.body.$['odd key']}}", "true" },
      { "{{login.response.body.$.user.tags}}", '["a","b"]' },
      { "{{login.response.headers.x-request-id}}", "rid-1" },
    }
    for _, c in ipairs(cases) do
      it(c[1], function()
        local out, missing = vars.expand(c[1], ctx)
        assert.are.same({}, missing)
        assert.equal(c[2], out)
      end)
    end
    it("raw body with * and missing paths/responses are unresolved", function()
      assert.equal(res.body, (vars.expand("{{login.response.body.*}}", ctx)))
      local _, m1 = vars.expand("{{login.response.body.$.nope}}", ctx)
      local _, m2 = vars.expand("{{other.response.body.$.x}}", ctx)
      assert.equal(1, #m1)
      assert.equal(1, #m2)
    end)
    it("numbers keep every digit (no %.14g), JSON null is null", function()
      local nums = {
        status = 200,
        headers = {},
        body = '{"id": 100000000000001, "neg": -42, "pi": 3.141592653589793, "half": 0.5, "n": {"id": 123456789012345}}',
      }
      local nctx = {
        response = function(name)
          return name == "c" and nums or (name == "nul" and { status = 200, headers = {}, body = "null" }) or nil
        end,
      }
      for path, want in pairs({
        ["$.id"] = "100000000000001",
        ["$.neg"] = "-42",
        ["$.pi"] = "3.141592653589793",
        ["$.half"] = "0.5",
        ["$.n"] = '{"id":123456789012345}',
      }) do
        assert.equal(want, (vars.expand("{{c.response.body." .. path .. "}}", nctx)), path)
      end
      assert.equal("null", (vars.expand("{{nul.response.body.$}}", nctx)))
      assert.equal("/orders/8080", (vars.expand("/orders/{{port}}", { env = { port = 8080 }, process = false })))
    end)

    it("numbers of 16+ digits keep every digit (no double holds them), alone and in arrays and objects", function()
      local body = '{"id": 1234567890123456789, "max": 9223372036854775807, "u64": 18446744073709551615, '
        .. '"neg": -1234567890123456789, "dec": 0.12345678901234567890, "exp": 1234567890123456789e3, '
        .. '"s": "1234567890123456789 \\" in a string", "small": 42, '
        .. '"n": {"id": 1234567890123456789, "p": 19.99}, "l": [1234567890123456789, 2.5]}'
      local nctx = {
        response = function()
          return { status = 200, headers = {}, body = body }
        end,
        process = false,
      }
      for path, want in pairs({
        ["$.id"] = "1234567890123456789", -- (was ...768: the nearest double)
        ["$.max"] = "9223372036854775807", -- (was 9.223372036854776e+18)
        ["$.u64"] = "18446744073709551615",
        ["$.neg"] = "-1234567890123456789",
        ["$.dec"] = "0.12345678901234567890",
        ["$.exp"] = "1234567890123456789e3",
        ["$.s"] = '1234567890123456789 " in a string',
        ["$.small"] = "42",
        ["$.l[0]"] = "1234567890123456789",
        ["$.l"] = "[1234567890123456789,2.5]",
      }) do
        local out, missing = vars.expand("{{c.response.body." .. path .. "}}", nctx)
        assert.are.same({}, missing, path)
        assert.equal(want, out, path)
      end
      local nested = vars.expand("{{c.response.body.$.n}}", nctx)
      assert.truthy(nested:find('"id":1234567890123456789', 1, true), nested)
      assert.truthy(nested:find('"p":19.99', 1, true), nested)
      -- the helpers: decode marks them, encode writes them back, invalid JSON fails with its own positions
      local long = vars.long_numbers('{"a": 1234567890123456789, "b": "1234567890123456789"}')
      assert.are.same({ "1234567890123456789" }, long)
      assert.equal("1234567890123456789", vars.number(vars.json_decode("[1234567890123456789]")[1]))
      assert.is_nil(vars.number("1234567890123456789"))
      local again = vars.json_encode(vars.json_decode('[12345678901234567890, "x", 1.5]'))
      assert.equal('[12345678901234567890,"x",1.5]', again)
      local ok, err = pcall(vars.json_decode, '{"a": 12345678901234567890,}')
      assert.is_false(ok)
      assert.matches("character 28", err)
    end)

    it("a JSON null inside the body is null (not unresolved); objects and arrays keep their nulls", function()
      local body = '{"deletedAt": null, "list": [1, null, 3], "o": {"x": null, "y": 1}}'
      local nctx = {
        response = function()
          return { status = 200, headers = {}, body = body }
        end,
        process = false,
      }
      local function get(path)
        return vars.expand("{{r.response.body." .. path .. "}}", nctx)
      end
      local out, missing = get("$.deletedAt")
      assert.are.same({}, missing)
      assert.equal("null", out)
      assert.equal("null", (get("$.list[1]")))
      assert.equal("[1,null,3]", (get("$.list")))
      assert.are.same({ x = vim.NIL, y = 1 }, vim.json.decode((get("$.o"))))
      -- a null has no members: walking into it is unresolved
      local _, m = get("$.deletedAt.x")
      assert.are.same({ "r.response.body.$.deletedAt.x" }, m)
    end)

    it("chain_ref() and refs()", function()
      assert.are.same({ "a.b", "login", "body", "$.x" }, {
        "a.b",
        vars.chain_ref("login.response.body.$.x"),
      })
      local n, k, p = vars.chain_ref("my req.response.headers.Location")
      assert.are.same({ "my req", "headers", "Location" }, { n, k, p })
      assert.is_nil(vars.chain_ref("x.response.cookies.a"))
      assert.are.same({ "a", "b.response.body.*" }, vars.refs("{{ a }} {{b.response.body.*}}"))
    end)
  end)

  it("parse_dotenv()", function()
    local env = vars.parse_dotenv(table.concat({
      "# comment",
      "A=1",
      "export B = two ",
      'C="quoted # not comment"',
      "D='single'",
      "E=value # trailing comment",
      'F="multi\\nline"',
      "G=  # empty",
      "H=#literal",
      "",
      "garbage line",
    }, "\n"))
    assert.are.same({
      A = "1",
      B = "two",
      C = "quoted # not comment",
      D = "single",
      E = "value",
      F = "multi\nline",
      G = "",
      H = "#literal",
    }, env)
  end)
end)

describe("rest vars: .env and secret sources", function()
  it("parse_dotenv(): escaped quotes, values over several lines, a BOM, a quote that is never closed", function()
    local env = vars.parse_dotenv(table.concat({
      "\239\187\191FIRST=bom",
      'PW="pa\\"ss\\\\word" # the password has a quote in it',
      'KEY="-----BEGIN KEY-----',
      "Zm9vYmFy",
      "Zm9v==",
      '-----END KEY-----"',
      'OPEN="never closed',
      "AFTER=ok",
      "SINGLE='it is \\n literal'",
      'TABS="a\\tb"',
      "export EXP=1",
    }, "\r\n"))
    assert.are.same({
      FIRST = "bom",
      PW = 'pa"ss\\word', -- (was `pa\`: cut at the escaped quote)
      KEY = "-----BEGIN KEY-----\nZm9vYmFy\nZm9v==\n-----END KEY-----",
      OPEN = '"never closed', -- (it must not swallow the lines below it)
      AFTER = "ok",
      SINGLE = "it is \\n literal",
      TABS = "a\tb",
      EXP = "1",
    }, env)
  end)

  it("expand() notes the values that came from secret sources (callers keep them off the screen)", function()
    local ctx = {
      secrets = {},
      prompt = { otp = "123456" },
      file = { base = "http://h", x = "X" },
      env = { pw = "P{{x}}", page = 2 },
      private = { pw = true },
      dotenv = { KEY = "dotenv-key" },
      process = function(name)
        return name == "HOME_DIR" and "/home/ann" or nil
      end,
    }
    local out = vars.expand("{{base}}/{{page}}?otp={{otp}}&pw={{pw}}&k={{KEY}}&k2={{$dotenv KEY}}&h={{HOME_DIR}}", ctx)
    assert.equal("http://h/2?otp=123456&pw=PX&k=dotenv-key&k2=dotenv-key&h=/home/ann", out)
    local seen = {}
    for _, s in ipairs(ctx.secrets) do
      seen[#seen + 1] = ("%s %s=%s"):format(s.source, s.name, s.value)
    end
    -- (file variables and the public env file are not secret sources; a private value is noted as it is used)
    assert.are.same({
      "prompt otp=123456",
      "env pw=PX",
      "dotenv KEY=dotenv-key",
      "dotenv KEY=dotenv-key",
      "process HOME_DIR=/home/ann",
    }, seen)
  end)
end)

describe("rest env files", function()
  local env
  before_each(function()
    h.reset()
    require("slop").setup({})
    env = require("slop.modules.rest.env")
  end)

  it("merges $shared and the env, closest file and private file win", function()
    local root = h.tmpdir("envroot")
    h.write(
      root .. "/http-client.env.json",
      vim.json.encode({ ["$shared"] = { s = "root-shared", a = "shared" }, dev = { a = "root-dev", b = "root-b" } })
    )
    h.write(root .. "/http-client.private.env.json", vim.json.encode({ dev = { secret = "root-private" } }))
    h.write(root .. "/api/http-client.env.json", vim.json.encode({ dev = { b = "api-b" }, prod = { a = "p" } }))
    h.write(root .. "/api/x.http", "GET /")
    local v, files = env.load(root .. "/api/x.http", root, "dev")
    assert.are.same({ s = "root-shared", a = "root-dev", b = "api-b", secret = "root-private" }, v)
    assert.equal(3, #files)
    local none = env.load(root .. "/api/x.http", root, nil)
    assert.are.same({ s = "root-shared", a = "shared" }, none)
    assert.are.same({ "dev", "prod" }, env.names(files))
  end)

  it("$shared stays below the named env, also when it comes from the private file", function()
    local root = h.tmpdir("sharedroot")
    h.write(root .. "/http-client.env.json", vim.json.encode({ dev = { host = "dev-host" } }))
    h.write(
      root .. "/http-client.private.env.json",
      vim.json.encode({ ["$shared"] = { host = "shared-host", token = "t" }, dev = { secret = "s" } })
    )
    h.write(root .. "/x.http", "GET /")
    assert.are.same({ host = "dev-host", token = "t", secret = "s" }, (env.load(root .. "/x.http", root, "dev")))
    assert.are.same({ host = "shared-host", token = "t" }, (env.load(root .. "/x.http", root, nil)))
  end)

  it("reports an env file with invalid JSON once (instead of silently ignoring it)", function()
    local notes = {}
    vim.notify = function(msg)
      notes[#notes + 1] = msg
    end
    local root = h.tmpdir("badenv")
    h.write(root .. "/http-client.env.json", '{ "dev": { "base": "http://h", }, }')
    h.write(root .. "/x.http", "GET {{base}}/")
    local v, files = env.load(root .. "/x.http", root, "dev")
    assert.are.same({}, v)
    assert.are.same({}, files)
    env.names({ root .. "/http-client.env.json" })
    env.load(root .. "/x.http", root, "dev")
    assert.equal(1, #notes)
    assert.matches("env file ignored: invalid json in " .. vim.pesc(root .. "/http-client.env.json"), notes[1])
  end)

  it("numbers of an env file keep their digits; load() says which names come from a private file", function()
    local root = h.tmpdir("bigenv")
    h.write(root .. "/http-client.env.json", '{"dev": {"id": 1234567890123456789, "port": 8080, "host": "public"}}')
    h.write(root .. "/http-client.private.env.json", '{"dev": {"key": "k-private", "host": "private"}}')
    h.write(root .. "/x.http", "GET /")
    local v, _, private = env.load(root .. "/x.http", root, "dev")
    local url = vars.expand("/orders/{{id}}:{{port}}", { env = v, process = false })
    assert.equal("/orders/1234567890123456789:8080", url)
    assert.are.same({ key = true, host = true }, private)
  end)

  it("interpolates JSON null in env variables, objects and trailing array elements", function()
    local root = h.tmpdir("nullenv")
    h.write(root .. "/http-client.env.json", '{"dev":{"n":null,"list":[1,null],"obj":{"id":null}}}')
    local values = env.load(root .. "/a.http", root, "dev")
    local text, missing = vars.expand("{{n}}|{{list}}|{{obj}}", { env = values, process = false })
    assert.same({}, missing)
    assert.equal('null|[1,null]|{"id":null}', text)
  end)

  it("nearest .env upward to the root", function()
    local root = h.tmpdir("dotroot")
    h.write(root .. "/.env", "A=root\n")
    h.write(root .. "/sub/deeper/x.http", "GET /")
    local v, path = env.dotenv(root .. "/sub/deeper/x.http", root, ".env")
    assert.are.same({ A = "root" }, v)
    assert.equal(root .. "/.env", path)
    h.write(root .. "/sub/.env", "A=sub\n")
    assert.are.same({ A = "sub" }, (env.dotenv(root .. "/sub/deeper/x.http", root, ".env")))
    assert.are.same({}, (env.dotenv(root .. "/sub/deeper/x.http", root, false)))
  end)
end)
