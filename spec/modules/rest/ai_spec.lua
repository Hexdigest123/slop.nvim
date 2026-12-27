local h = require("helpers")

local ANSWER = "Here you go:\n```http\n### List users\n# @name listUsers\nGET {{baseUrl}}/users\n```\nBye"

describe("rest ai (pure helpers)", function()
  local ai
  before_each(function()
    h.reset()
    require("slop").setup({})
    ai = require("slop.modules.rest.ai")
  end)

  it("sensitive() names", function()
    for _, n in ipairs({ "Authorization", "Cookie", "Set-Cookie", "X-Api-Key", "apiKey", "access_token", "password" }) do
      assert.is_true(ai.sensitive(n), n)
    end
    for _, n in ipairs({ "Content-Type", "Accept", "baseUrl", "keyboard" }) do
      assert.is_false(ai.sensitive(n), n)
    end
  end)

  it("mask_headers() keeps {{var}}-only values", function()
    assert.are.same(
      { "Authorization: <redacted>", "Authorization: Bearer {{token}}", "Accept: */*" },
      ai.mask_headers({
        { "Authorization", "Bearer abc" },
        { "Authorization", "Bearer {{token}}" },
        { "Accept", "*/*" },
      })
    )
    -- a literal token is no scheme word: with a variable behind it, it is still a secret
    assert.are.same(
      { "Authorization: <redacted>", "X-Api-Key: <redacted>", "X-Api-Key: {{key}}" },
      ai.mask_headers({
        { "Authorization", "Bearer abc123 {{suffix}}" },
        { "X-Api-Key", "literalKEY{{n}}" },
        { "X-Api-Key", "{{key}}" },
      })
    )
    assert.equal("Authorization: <redacted>", ai.mask_text("Authorization: Bearer abc123 {{suffix}}"))
    assert.is_true(ai.sensitive("cvv"))
    assert.is_true(ai.sensitive("cardCvc"))
  end)

  it("mask_text() masks JSON fields, header lines and file vars", function()
    local text = table.concat({
      "@token = abc123",
      "@ref = {{login.response.body.$.token}}",
      "@baseUrl = http://h",
      "Cookie: sid=zzz",
      "X-Api-Key: {{API_KEY}}",
      '{"password": "hunter2", "name": "ann", "accessToken": "{{t}}"}',
    }, "\n")
    local out = ai.mask_text(text)
    assert.falsy(out:find("abc123", 1, true))
    assert.falsy(out:find("zzz", 1, true))
    assert.falsy(out:find("hunter2", 1, true))
    assert.truthy(out:find("@ref = {{login.response.body.$.token}}", 1, true))
    assert.truthy(out:find("@baseUrl = http://h", 1, true))
    assert.truthy(out:find("X-Api-Key: {{API_KEY}}", 1, true))
    assert.truthy(out:find('"name": "ann"', 1, true))
    assert.truthy(out:find('"accessToken": "{{t}}"', 1, true))
    assert.equal("X.Auth : <redacted>", ai.mask_text("X.Auth : example"))
    assert.equal("// X_TOKEN: <redacted>", ai.mask_text("// X_TOKEN: example"))
  end)

  it("sensitive(): short words only as a whole part of the name", function()
    for _, n in ipairs({ "X-Auth", "db_pass", "userPwd", "pw", "card-pin", "otp", "jwt", "client_secret", "Bearer" }) do
      assert.is_true(ai.sensitive(n), n)
    end
    for _, n in ipairs({ "author", "passenger", "spinner", "keyboard", "options" }) do
      assert.is_false(ai.sensitive(n), n)
    end
  end)

  it("mask_text() masks query strings, form bodies, X-Auth, pass/pwd/jwt keys, escaped quotes", function()
    local text = table.concat({
      "POST https://api.x/oauth/token?client_id=web&api_key=QUERY-SECRET",
      "X-Auth: hdr-secret",
      "",
      "grant_type=password&username=ann&password=FORM-SECRET",
      "access_token=RESPONSE-SECRET&scope=repo&token_type=bearer",
      '{"pass": "p1", "pwd": "p2", "jwt": "p3", "password": "esc\\"TAIL-SECRET", "name": "ann"}',
      "GET /a?token={{token}}",
    }, "\n")
    local out = ai.mask_text(text)
    for _, s in ipairs({ "QUERY-SECRET", "hdr-secret", "FORM-SECRET", "RESPONSE-SECRET", "p1", "p2", "p3", "TAIL" }) do
      assert.falsy(out:find(s, 1, true), s .. " leaked:\n" .. out)
    end
    assert.truthy(out:find("client_id=web&api_key=<redacted>", 1, true))
    assert.truthy(out:find("grant_type=password&username=ann&password=<redacted>", 1, true))
    assert.truthy(out:find('"password": "<redacted>", "name": "ann"', 1, true))
    assert.truthy(out:find("GET /a?token={{token}}", 1, true))
  end)

  local hints = {
    { "/r/src/routes/api/users/+server.ts", "/api/users" },
    { "/r/src/routes/(app)/api/items/[id]/+server.js", "/api/items/{id}" },
    { "/r/app/api/orders/route.ts", "/api/orders" },
    { "/r/pages/api/hello.ts", "/api/hello" },
    { "/r/pages/api/things/index.ts", "/api/things" },
  }
  for _, c in ipairs(hints) do
    it("route_hint(" .. c[1] .. ")", function()
      assert.matches(vim.pesc(c[2]), ai.route_hint(c[1]))
    end)
  end
  it("route_hint() is nil for other files", function()
    assert.is_nil(ai.route_hint("/r/lib/x.ts"))
  end)

  it("extract() takes the first http fence (or the whole text)", function()
    assert.are.same({ "### List users", "# @name listUsers", "GET {{baseUrl}}/users" }, ai.extract(ANSWER))
    assert.are.same({ "GET /a" }, ai.extract("```\nGET /a\n```"))
    assert.are.same({ "GET /x" }, ai.extract("<slop:http>\nGET /x\n</slop:http>"))
    assert.are.same({ "GET /plain" }, ai.extract("\nGET /plain\n\n"))
    assert.are.same({}, ai.extract("```http\nGET /incomplete"))
    assert.are.same({}, ai.extract("Here is a request:\n```http\nGET /incomplete"))
    assert.are.same({}, ai.extract("Here is a request: ```http\nGET /incomplete"))
    assert.are.same(ai.extract(ANSWER), ai.extract(ANSWER .. "\nRun with ```:Slop rest run listUsers```."))
    assert.are.same({}, ai.extract("Here:\n```http title=login\nPOST /incomplete"))
    assert.are.same({}, ai.extract(ANSWER .. "\n```rest\nPOST /missing"))
    assert.are.same({}, ai.extract("Here:\n````http\nGET /incomplete\n```"))
    assert.are.same({ "GET /ready" }, ai.extract("Here:\n  ```http\nGET /ready\n  ```\n"))
    assert.are.same({}, ai.extract("<slop:http>\nGET /incomplete"))
  end)

  it("mask_text() masks numbers, and every value inside an array or object, of sensitive JSON keys", function()
    local out = ai.mask_text(
      '{"amount": 100, "card": {"pin": 4321, "otp": 987654}, "tokens": ["tok-A", "tok-B"], '
        .. '"token": {"value": "tok-C", "ttl": 60, "scopes": ["read"]}, "name": "ann", "retries": 3}'
    )
    for _, s in ipairs({ "4321", "987654", "tok-A", "tok-B", "tok-C", "60", "read" }) do
      assert.falsy(out:find(s, 1, true), s .. " leaked:\n" .. out)
    end
    -- (a number travels as a quoted placeholder: the JSON the AI reads stays JSON)
    assert.truthy(out:find('"card": {"pin": "<redacted>", "otp": "<redacted>"}', 1, true), out)
    assert.truthy(out:find('"tokens": ["<redacted>", "<redacted>"]', 1, true), out)
    assert.truthy(out:find('"token": {"value": "<redacted>", "ttl": "<redacted>", "scopes": ["<redacted>"]}', 1, true))
    assert.truthy(out:find('{"amount": 100, ', 1, true), out)
    assert.truthy(out:find('"name": "ann", "retries": 3}', 1, true), out)
    -- pretty-printed: the container spans lines, every line stays a line
    local pretty = '{\n  "credentials": {\n    "user": "ann",\n    "code": "s3cr3t"\n  },\n  "page": 2\n}'
    assert.equal(
      '{\n  "credentials": {\n    "user": "<redacted>",\n    "code": "<redacted>"\n  },\n  "page": 2\n}',
      ai.mask_text(pretty)
    )
    -- {{variables}} reveal nothing, wherever they are (a literal between two of them does)
    local tpl = '{"pin": {{pin}}, "token": {"value": "{{t}}", "n": {{$randomInt 1 9}}}, "password": "{{pw}}"}'
    assert.equal(tpl, ai.mask_text(tpl))
    assert.equal('{"password": "<redacted>"}', ai.mask_text('{"password": "{{a}}hunter2{{b}}"}'))
    -- schemas and code (OpenAPI files, handlers): an object under a sensitive name describes the field
    local schema = '"password": {"type": "string", "minLength": 8}, "pin": 1234'
    assert.equal(
      '"password": {"type": "string", "minLength": 8}, "pin": "<redacted>"',
      ai.mask_text(schema, { shallow = true })
    )
  end)

  it("mask_text() masks XML elements, quoted pairs, indented name: value lines and multipart fields", function()
    local text = table.concat({
      '<login><user>ann</user><wsse:Password Type="t">hunter2-xml</wsse:Password><token>{{t}}</token></login>',
      "Set-Cookie-Like: a=1; password=\"hunter2-q\"; token='tok-q'",
      "auth:",
      "  password: hunter2-yaml",
      "  user: ann",
      "--B",
      'Content-Disposition: form-data; name="password"',
      "",
      "hunter2-multipart",
      "--B",
      'Content-Disposition: form-data; name="comment"',
      "",
      "hello",
      "--B--",
    }, "\n")
    local out = ai.mask_text(text)
    for _, s in ipairs({ "hunter2-xml", "hunter2-q", "tok-q", "hunter2-yaml", "hunter2-multipart" }) do
      assert.falsy(out:find(s, 1, true), s .. " leaked:\n" .. out)
    end
    local lines = vim.split(out, "\n", { plain = true })
    assert.equal(14, #lines)
    assert.equal(
      '<login><user>ann</user><wsse:Password Type="t"><redacted></wsse:Password><token>{{t}}</token></login>',
      lines[1]
    )
    assert.equal("  password: <redacted>", lines[4])
    assert.equal("  user: ann", lines[5])
    assert.equal("<redacted>", lines[9])
    assert.equal("hello", lines[13])
  end)

  it("masking keeps a line a line: an unterminated string ends with its line, layers cannot merge lines", function()
    -- a missing closing quote (the very typo `fix` is asked about)
    local typo = '{\n  "password": "hunter2,\n  "user": "ann"\n}'
    assert.equal('{\n  "password": "<redacted>\n  "user": "ann"\n}', ai.mask_text(typo))
    -- a secrets provider that masks through the closing quote: its span and the JSON rule's are merged per line
    local secrets = require("slop.core.secrets")
    secrets.register({
      name = "greedy",
      spans = function(_, lines, first_row)
        local out = {}
        for i, l in ipairs(lines) do
          local _, e = l:find('"password": "', 1, true)
          if e then
            out[#out + 1] = { row = first_row + i - 1, col = e, end_col = #l }
          end
        end
        return out
      end,
    })
    local body = table.concat({
      "{",
      '  "email": "ann@example.com",',
      '  "password": "hunter2",',
      '  "remember": true,',
      '  "device": "laptop"',
      "}",
    }, "\n")
    local out = ai.redact(body, "/nowhere/login.http")
    secrets.unregister("greedy")
    assert.are.same({
      "{",
      '  "email": "ann@example.com",',
      '  "password": "<redacted>',
      '  "remember": true,',
      '  "device": "laptop"',
      "}",
    }, vim.split(out, "\n", { plain = true }))
  end)

  it("restore() puts the masked values back into an answer", function()
    local block = {
      "POST http://x/pay?api_key=QUERYKEY",
      "Authorization: Bearer abc.def",
      "X-Api-Key: k-123",
      "",
      '{"amount": 100, "pin": 4321, "tokens": ["t-1", "t-2"], "password": "hunter2",}',
    }
    local masked, values = ai.mask_lines(block)
    for _, l in ipairs(masked) do
      for _, s in ipairs({ "QUERYKEY", "abc.def", "k-123", "4321", "t-1", "t-2", "hunter2" }) do
        assert.falsy(l:find(s, 1, true), s .. " in " .. l)
      end
    end
    -- the answer: the block as the AI saw it, with a changed URL and without the trailing comma
    local answer = vim.deepcopy(masked)
    answer[1] = "POST http://x/payments?api_key=<redacted>"
    answer[5] = (answer[5]:gsub(",}", "}"))
    local out, lost = ai.restore(answer, block, masked, values)
    assert.equal(0, lost)
    assert.are.same({
      "POST http://x/payments?api_key=QUERYKEY",
      "Authorization: Bearer abc.def", -- (a line that came back as it was sent is the original line)
      "X-Api-Key: k-123",
      "",
      '{"amount": 100, "pin": 4321, "tokens": ["t-1", "t-2"], "password": "hunter2"}',
    }, out)
    -- the AI quoted or unquoted a number's placeholder, or repeats a header in a request it added
    local odd = { '{"pin": <redacted>}', "Authorization: <redacted>", "Authorization: <redacted>" }
    assert.are.same(
      { '{"pin": 4321}', "Authorization: Bearer abc.def", "Authorization: Bearer abc.def" },
      (ai.restore(odd, block, masked, values))
    )
    -- a placeholder the block never had stays as it is, and is counted
    local kept, n = ai.restore({ "X-New-Token: <redacted>" }, block, masked, values)
    assert.are.same({ "X-New-Token: <redacted>" }, kept)
    assert.equal(1, n)
  end)
end)

describe("rest ai gen/fix", function()
  local root, chat_reqs, answer, diff_calls, notes

  before_each(function()
    h.reset()
    notes = {}
    vim.notify = function(msg, level)
      notes[#notes + 1] = { msg = msg, level = level }
    end
    vim.cmd("silent! tabonly | silent! only | enew!")
    root = h.tmpdir("airoot")
    vim.fn.mkdir(root .. "/.git", "p")
    vim.cmd.cd(root)
    vim.g.slop = { ai = h.mock_api() }
    h.source_plugin()
    require("slop").setup({})
    chat_reqs, diff_calls, answer = {}, {}, ANSWER
    local registry = require("slop.core.registry")
    registry.service = function(name)
      assert.equal("ai", name)
      return {
        chat = function(req)
          chat_reqs[#chat_reqs + 1] = req
          vim.schedule(function()
            req.on_done(answer, nil)
          end)
          return { cancel = function() end }
        end,
      }
    end
    package.loaded["slop.core.ui.diff"] = {
      show = function(buf, range, lines, opts)
        diff_calls[#diff_calls + 1] = { buf = buf, range = range, lines = lines, opts = opts }
        return {}
      end,
      list = function()
        return {}
      end,
    }
    require("slop").rest.status() -- load the module
  end)

  local function wait_diff(n)
    assert.is_true(vim.wait(3000, function()
      return #diff_calls >= (n or 1)
    end, 10))
  end

  it("gen (description) appends to the current .http buffer, context redacted", function()
    h.write(root .. "/.env", "SECRET_VALUE=supersecret\n")
    h.write(root .. "/http-client.env.json", vim.json.encode({ dev = { apiKey = "envsecret", baseUrl = "http://e" } }))
    h.write(
      root .. "/api.http",
      "@baseUrl = http://localhost:3000\n@token = abc123\n\n### Me\n# @name me\nGET {{baseUrl}}/me\n"
        .. "Authorization: Bearer literalsecret\nX-S: {{SECRET_VALUE}}\n"
    )
    vim.cmd.edit(root .. "/api.http")
    local buf = vim.api.nvim_get_current_buf()
    require("slop").rest.gen({ mode = "desc", text = "list users" })
    wait_diff()
    assert.equal(60000, chat_reqs[1].timeout)
    assert.equal(4096, chat_reqs[1].max_tokens)
    local msg = chat_reqs[1].messages[1].content
    assert.equal("user", chat_reqs[1].messages[1].role)
    assert.matches("list users", msg)
    assert.matches("baseUrl", msg)
    assert.matches("apiKey", msg) -- env var NAMES are sent
    for _, secret in ipairs({ "abc123", "supersecret", "envsecret" }) do
      assert.falsy(msg:find(secret, 1, true), secret .. " leaked")
    end
    assert.matches("syntax", chat_reqs[1].system)
    local d = diff_calls[1]
    assert.equal(buf, d.buf)
    local n = vim.api.nvim_buf_line_count(buf)
    assert.are.same({ n, n }, d.range)
    assert.are.same({ "", "### List users", "# @name listUsers", "GET {{baseUrl}}/users" }, d.lines)
  end)

  it("gen (code) uses the handler under the cursor, the route hint, and targets <root>/requests.http", function()
    local path = root .. "/src/routes/api/users/+server.ts"
    h.write(path, "export async function GET() {\n  return json(await db.users())\n}\n")
    vim.cmd.edit(path)
    require("slop").rest.gen()
    wait_diff()
    local msg = chat_reqs[1].messages[1].content
    assert.matches("/api/users", msg)
    assert.matches("db%.users", msg)
    local d = diff_calls[1]
    assert.equal(root .. "/requests.http", vim.api.nvim_buf_get_name(d.buf))
    assert.equal("http", vim.bo[d.buf].filetype)
    assert.are.same({ 0, 1 }, d.range)
    assert.equal(d.buf, vim.api.nvim_get_current_buf())
  end)

  it("redacts extra instructions for code and OpenAPI like descriptions", function()
    local path = root .. "/openapi.json"
    h.write(path, '{"openapi":"3.1.0"}')
    vim.cmd.edit(path)
    local ai = require("slop.modules.rest.ai")
    local token = "ghp_" .. ("x"):rep(36)
    for _, mode in ipairs({ "desc", "openapi", "code" }) do
      local msg = ai.gen_message({ mode = mode, text = "Replace " .. token }, 0, 0, root)
      assert.matches("Replace <redacted>", msg)
      assert.falsy(msg:find(token, 1, true))
    end
  end)

  it("a failed gen leaves no empty requests.http buffer behind (an existing one stays)", function()
    local registry = require("slop.core.registry")
    registry.service = function()
      return {
        chat = function(req)
          vim.schedule(function()
            req.on_done(nil, { message = "boom" })
          end)
          return { cancel = function() end }
        end,
      }
    end
    local path = root .. "/src/api.ts"
    h.write(path, "export async function GET() {\n  return 1\n}\n")
    vim.cmd.edit(path)
    local target = root .. "/requests.http"
    local function failed_gen()
      notes = {}
      require("slop").rest.gen({ mode = "code" })
      assert.is_true(vim.wait(2000, function()
        return vim.iter(notes):any(function(n)
          return n.msg:find("boom", 1, true) ~= nil
        end)
      end))
    end
    failed_gen()
    assert.equal(-1, vim.fn.bufnr(target), "the buffer made for the missing file is gone")
    -- an existing file's buffer is the user's: it stays
    h.write(target, "GET http://x/\n")
    failed_gen()
    assert.truthy(vim.fn.bufnr(target) > 0)
  end)

  it("gen refuses blocked files", function()
    h.write(root .. "/.env.local", "A=1\n")
    vim.cmd.edit(root .. "/.env.local")
    vim.bo.filetype = "sh"
    require("slop").rest.gen({ mode = "code" })
    vim.wait(100)
    assert.equal(0, #chat_reqs)
    assert.truthy(vim.iter(notes):any(function(n)
      return n.msg:find("blocked", 1, true) ~= nil
    end))
  end)

  it("gen (openapi) sends the spec text", function()
    h.write(root .. "/openapi.yaml", "openapi: 3.0.0\npaths:\n  /pets:\n    get: {}\n")
    vim.cmd.edit(root .. "/openapi.yaml")
    require("slop").rest.gen()
    wait_diff()
    assert.matches("OpenAPI specification", chat_reqs[1].messages[1].content)
    assert.matches("/pets", chat_reqs[1].messages[1].content)
  end)

  it("invalid AI output is shown raw, no diff", function()
    answer = "I cannot do that."
    h.write(root .. "/x.http", "GET http://x/\n")
    vim.cmd.edit(root .. "/x.http")
    require("slop").rest.gen({ mode = "desc", text = "x" })
    assert.is_true(vim.wait(2000, function()
      return require("slop.core.ui.scratch").find("rest/ai-output") ~= nil
    end))
    assert.equal(0, #diff_calls)
    local b = require("slop.core.ui.scratch").find("rest/ai-output")
    assert.are.same({ "I cannot do that." }, vim.api.nvim_buf_get_lines(b, 0, -1, false))
  end)

  it("never previews a truncated generation after an introduction without a stop reason", function()
    local path = root .. "/incomplete.http"
    h.write(path, "GET https://one.test/existing\n")
    vim.cmd.edit(path)
    local buf = vim.api.nvim_get_current_buf()
    answer = "Here are the requests:\n```http\n### One\nGET https://one.test/\n### Two\nPOST https://one.test/tw"
    require("slop").rest.gen({ mode = "desc", text = "list actions" })
    assert.is_true(vim.wait(1000, function()
      return vim.iter(notes):any(function(n)
        return n.msg:find("raw output shown", 1, true) ~= nil
      end)
    end))
    assert.equal(0, #diff_calls)
    assert.same({ "GET https://one.test/existing" }, vim.api.nvim_buf_get_lines(buf, 0, -1, false))
  end)

  it("fix replaces the failed request block, response context masked", function()
    local f = root .. "/f.http"
    h.write(f, '@b = http://x\n\n### Create\n# @name create\nPOST {{b}}/items\n\n{"a": 1,}\n\n### Other\nGET /o\n')
    local parsed = require("slop.modules.rest.discover").parse(f)
    local req = parsed.requests[1]
    local S = require("slop.modules.rest.api")._state
    S.failed[root] = {
      req = req,
      res = {
        status = 400,
        reason = "Bad Request",
        headers = { { "Set-Cookie", "sid=secretcookie" }, { "Content-Type", "application/json" } },
        body = '{"error": "invalid json", "password": "hunter2"}',
      },
    }
    answer = '```http\n### Create\n# @name create\nPOST {{b}}/items\nContent-Type: application/json\n\n{"a": 1}\n```'
    require("slop").rest.fix()
    wait_diff()
    local msg = chat_reqs[1].messages[1].content
    assert.matches("400 Bad Request", msg)
    assert.matches("invalid json", msg)
    assert.matches('{"a": 1,}', msg, 1)
    assert.falsy(msg:find("secretcookie", 1, true))
    assert.falsy(msg:find("hunter2", 1, true))
    local d = diff_calls[1]
    assert.equal(f, vim.api.nvim_buf_get_name(d.buf))
    assert.are.same({ 2, 7 }, d.range)
    assert.equal("Content-Type: application/json", d.lines[4])
  end)

  local FIX_FILE = '@b = http://x\n\n### Create\n# @name create\nPOST {{b}}/items\n\n{"a": 1,}\n\n### Other\nGET /o\n'
  local FIX_ANSWER = '```http\n### Create\n# @name create\nPOST {{b}}/items\n\n{"a": 1}\n```'

  local function fail_create(f)
    h.write(f, FIX_FILE)
    local req = require("slop.modules.rest.discover").parse(f).requests[1]
    require("slop.modules.rest.api")._state.failed[root] = { req = req, err = "HTTP 400" }
    answer = FIX_ANSWER
  end

  it("fix never sends .env / private env values, also when the response echoes them", function()
    h.write(root .. "/.env", "DB_PASS=hunter2\nAPI_BASE=http://dotenv-host:9000\nPORT=400\nDEBUG=true\n")
    h.write(root .. "/http-client.private.env.json", vim.json.encode({ dev = { apiKey = "private-env-key" } }))
    local f = root .. "/echo.http"
    h.write(f, '### Create\n# @name create\nPOST {{API_BASE}}/items?k={{apiKey}}\n\n{"p": "{{DB_PASS}}",}\n')
    local req = require("slop.modules.rest.discover").parse(f).requests[1]
    require("slop.modules.rest.api")._state.failed[root] = {
      req = req,
      res = {
        status = 400,
        reason = "Bad Request",
        headers = { { "X-Echo", "private-env-key" } },
        -- a validation error quoting the raw body, the query and the host
        body = '{"error": "invalid json", "body": "{\\"p\\": \\"hunter2\\",}", "query": "k=private-env-key", '
          .. '"host": "http://dotenv-host:9000", "debug": true}',
      },
    }
    answer = FIX_ANSWER
    require("slop").rest.fix()
    wait_diff()
    local msg = chat_reqs[1].messages[1].content
    assert.matches("invalid json", msg)
    for _, secret in ipairs({ "hunter2", "private-env-key", "dotenv-host" }) do
      assert.falsy(msg:find(secret, 1, true), secret .. " leaked:\n" .. msg)
    end
    -- short values of names that are not sensitive (true, 400) are not secrets: the context stays readable
    assert.matches("400 Bad Request", msg)
    assert.matches('"debug": true', msg)
  end)

  it("fix keeps targeting the block when lines are added above it while the AI answers", function()
    local f = root .. "/moved.http"
    fail_create(f)
    require("slop").rest.fix()
    -- the answer arrives asynchronously; meanwhile the user edits above the block
    local buf = vim.fn.bufadd(f)
    vim.api.nvim_buf_set_lines(buf, 0, 0, false, { "@extra = 1", "" })
    wait_diff()
    assert.are.same({ 4, 9 }, diff_calls[1].range)
    assert.equal("### Create", vim.api.nvim_buf_get_lines(buf, 4, 5, false)[1])
  end)

  it("fix masks prompt and process values echoed by a failed request, including in the real review", function()
    local f = root .. "/prompt.http"
    local old = "Authorization: Bearer example-literal"
    h.write(f, "### Test\n# @prompt who\nGET http://x/{{who}}\n" .. old .. "\nX-User: {{USER_TEST}}\n")
    vim.cmd.edit(f)
    vim.env.USER_TEST = "process-value"
    local input = vim.ui.input
    vim.ui.input = function(_, cb)
      cb("prompt-value")
    end
    local runner = require("slop.modules.rest.runner")
    runner.execute = function(r, cb)
      vim.schedule(function()
        cb({ status = 400, headers = { { "X-Echo", r.headers[2][2] } }, body = "invalid: " .. r.url })
      end)
      return {
        is_active = function()
          return false
        end,
      }
    end
    local api = require("slop.modules.rest.api")
    api.run(api.request_at_cursor(), { show = false })
    local finished = vim.wait(2000, function()
      return api.results() ~= nil
    end)
    vim.ui.input, vim.env.USER_TEST = input, nil
    assert.is_true(finished)
    package.loaded["slop.core.ui.diff"] = nil
    local diff = require("slop.core.ui.diff")
    answer = "### Test\n# @prompt who\nGET http://x/{{who}}\nX-User: {{USER_TEST}}"
    require("slop").rest.fix()
    assert.is_true(vim.wait(2000, function()
      return #diff.list(0) == 1
    end))
    local msg = chat_reqs[1].messages[1].content
    assert.matches("invalid:", msg)
    for _, value in ipairs({ "example-literal", "prompt-value", "process-value" }) do
      assert.falsy(msg:find(value, 1, true))
    end
    local ns = require("slop.core.util").ns("diff")
    local decor = vim.inspect(vim.api.nvim_buf_get_extmarks(0, ns, 0, -1, { details = true }))
    assert.matches("Bearer <redacted>", decor)
    assert.falsy(decor:find("example-literal", 1, true))
    assert.is_true(diff.list(0)[1]:reject_all())
    assert.equal(old, vim.fn.getline(4))
  end)

  it("fix shows the answer raw when the block was deleted while the AI answered", function()
    local f = root .. "/gone.http"
    fail_create(f)
    require("slop").rest.fix()
    vim.api.nvim_buf_set_lines(vim.fn.bufadd(f), 2, 8, false, {})
    assert.is_true(vim.wait(2000, function()
      return vim.iter(notes):any(function(n)
        return n.msg:find("the request block was deleted", 1, true) ~= nil
      end)
    end, 10))
    assert.equal(0, #diff_calls)
    assert.truthy(require("slop.core.ui.scratch").find("rest/ai-output"))
  end)

  it("fix refuses a request file blocked by core.secrets (like gen)", function()
    fail_create(root .. "/credentials.http") -- default block glob *credential*
    require("slop").rest.fix()
    vim.wait(100)
    assert.equal(0, #chat_reqs)
    assert.equal(0, #diff_calls)
    assert.truthy(vim.iter(notes):any(function(n)
      return n.msg:find("blocked by core.secrets", 1, true) ~= nil
    end))
  end)

  it("fix with untitled requests fixes the one under the cursor, not the last failed one", function()
    local f = root .. "/untitled.http"
    h.write(f, "###\nGET http://x/nope\n\n###\nDELETE http://x/other\n")
    vim.cmd.edit(f)
    local first = require("slop.modules.rest.api").request_at_cursor(0)
    require("slop.modules.rest.api")._state.failed[root] = { req = first, err = "HTTP 404" }
    vim.api.nvim_win_set_cursor(0, { 5, 0 })
    answer = "```http\n###\nDELETE http://x/other/fixed\n```"
    require("slop").rest.fix()
    wait_diff()
    local msg = chat_reqs[1].messages[1].content
    assert.matches("DELETE http://x/other", msg)
    assert.falsy(msg:find("/nope", 1, true))
    assert.are.same({ 3, 5 }, diff_calls[1].range)
  end)

  it("gen detects a minified OpenAPI JSON file and caps every context at MAX_CONTEXT", function()
    local ai = require("slop.modules.rest.ai")
    local paths = {}
    for i = 1, 3000 do
      paths[i] = ('"/items/%d":{"get":{"summary":"Get item %d"}}'):format(i, i)
    end
    h.write(root .. "/openapi.json", '{"openapi":"3.1.0","paths":{' .. table.concat(paths, ",") .. "}}\n")
    vim.cmd.edit(root .. "/openapi.json")
    assert.is_true(ai.is_openapi(0))
    require("slop").rest.gen()
    wait_diff()
    local msg = chat_reqs[1].messages[1].content
    assert.matches("OpenAPI specification", msg)
    assert.truthy(#msg < ai.MAX_CONTEXT + 4096, #msg)
    -- a minified bundle in code mode: the ±50 lines window is a single huge line
    h.write(root .. "/bundle.js", "function GET(){" .. string.rep("x();", 50000) .. "}\n")
    vim.cmd.edit(root .. "/bundle.js")
    assert.is_false(ai.is_openapi(0))
    require("slop").rest.gen({ mode = "code" })
    wait_diff(2)
    msg = chat_reqs[2].messages[1].content
    assert.matches("truncated", msg)
    assert.truthy(#msg < ai.MAX_CONTEXT + 4096, #msg)
  end)

  --- An AI that returns the request block exactly as it got it, changed by `edit`.
  local function echo_ai(edit)
    require("slop.core.registry").service = function()
      return {
        chat = function(req)
          chat_reqs[#chat_reqs + 1] = req
          local block = req.messages[1].content:match("```http\n(.-)\n```")
          vim.schedule(function()
            req.on_done("```http\n" .. edit(block) .. "\n```", nil)
          end)
          return { cancel = function() end }
        end,
      }
    end
  end

  it("fix: the placeholders of the answer become the user's values again (never `<redacted>` in the file)", function()
    local f = root .. "/pay.http"
    h.write(
      f,
      table.concat({
        "@apiToken = tok_live_9f8e7d",
        "",
        "### Pay",
        "# @name pay",
        "POST http://x/pay?api_key=QUERYKEY123",
        "Authorization: Bearer literal-token",
        "Content-Type: application/json",
        "",
        '{"amount": 100, "card": {"pin": 4321, "otp": 987654}, "password": "hunter2",}',
        "",
      }, "\n")
    )
    local req = require("slop.modules.rest.discover").parse(f).requests[1]
    require("slop.modules.rest.api")._state.failed[root] = { req = req, err = "HTTP 400" }
    echo_ai(function(block)
      return (block:gsub(",}", "}"))
    end)
    require("slop").rest.fix()
    wait_diff()
    local msg = chat_reqs[1].messages[1].content
    for _, secret in ipairs({ "QUERYKEY123", "literal-token", "4321", "987654", "hunter2" }) do
      assert.falsy(msg:find(secret, 1, true), secret .. " leaked:\n" .. msg)
    end
    assert.truthy(chat_reqs[1].system:find("keep every `<redacted>` exactly where it is", 1, true))
    -- what is previewed: the block with the user's values, and the one real change
    assert.are.same({
      "### Pay",
      "# @name pay",
      "POST http://x/pay?api_key=QUERYKEY123",
      "Authorization: Bearer literal-token",
      "Content-Type: application/json",
      "",
      '{"amount": 100, "card": {"pin": 4321, "otp": 987654}, "password": "hunter2"}',
    }, diff_calls[1].lines)
    assert.falsy(vim.iter(notes):any(function(n)
      return n.msg:find("could not be mapped back", 1, true) ~= nil
    end))
  end)

  it("fix masks compact and spaced arrays of objects on both sides, then restores the request", function()
    local file = root .. "/array.http"
    local body = '{"credentials":[{"value":"request-only"}],"tokens":[ {"value":"another-value"} ]}'
    h.write(file, "### login\nPOST https://one.test/login\n\n" .. body)
    vim.cmd.edit(file)
    local rest = require("slop.modules.rest.api")
    rest._state.failed[root] = {
      req = rest.request_at_cursor(),
      res = {
        status = 400,
        headers = {},
        body = '{"tokens":[{"value":"response-only"}],"credentials":[ {"value":"last-value"} ]}',
      },
    }
    echo_ai(function(block)
      return (block:gsub("/login", "/login/v2"))
    end)
    require("slop").rest.fix()
    wait_diff()
    local msg = chat_reqs[1].messages[1].content
    for _, value in ipairs({ "request-only", "another-value", "response-only", "last-value" }) do
      assert.falsy(msg:find(value, 1, true))
    end
    assert.equal(4, select(2, msg:gsub("<redacted>", "")))
    assert.equal(body, diff_calls[1].lines[4])
  end)

  it("fix masks raw request secrets echoed as a JSON string and keeps the originals for review", function()
    local path = root .. "/echo-string.http"
    local body = vim.json.encode({
      password = 'escaped-marker"quote\\backslash',
      tokens = { { value = "array-marker" } },
      passphrase = "phrase-marker",
      totp = "654321",
      user = "visible",
    })
    h.write(path, "### login\nPOST https://one.test/login\n\n" .. body .. "\n")
    vim.cmd.edit(path)
    local api = require("slop.modules.rest.api")
    api._state.failed[root] = {
      req = api.request_at_cursor(),
      res = {
        status = 422,
        headers = { { "X-Echo", "phrase-marker" } },
        body = vim.json.encode({ data = body, echo = "array-marker", ok = false }),
      },
    }
    echo_ai(function(block)
      return (block:gsub("/login", "/other"))
    end)
    require("slop").rest.fix()
    wait_diff()
    local msg = chat_reqs[1].messages[1].content
    assert.matches("Response body:.*visible", msg)
    for _, v in ipairs({ "escaped-marker", "backslash", "array-marker", "phrase-marker", "654321" }) do
      assert.falsy(msg:find(v, 1, true), v .. " in " .. msg)
    end
    assert.equal(body, diff_calls[1].lines[4])
  end)

  it("fix masks escaped slashes and bearer values quoted without their authorization scheme", function()
    local path = root .. "/variant.http"
    local auth = "Authorization: bEaReR isolated-marker"
    local body = '{"password":"slash-marker/ab+cd"}'
    h.write(path, "### login\nPOST https://one.test/login\n" .. auth .. "\n\n" .. body .. "\n")
    vim.cmd.edit(path)
    local api = require("slop.modules.rest.api")
    api._state.failed[root] = {
      req = api.request_at_cursor(),
      res = {
        status = 422,
        headers = { { "X-Message", "token isolated-marker invalid" } },
        body = [[{"data":"{\"password\":\"slash-marker\/ab+cd\"}","message":"invalid token isolated-marker"}]],
      },
    }
    echo_ai(function(block)
      return (block:gsub("/login", "/other"))
    end)
    require("slop").rest.fix()
    wait_diff()
    local msg = chat_reqs[1].messages[1].content
    assert.matches("invalid token <redacted>", msg)
    for _, value in ipairs({ "isolated-marker", "slash-marker", "ab+cd" }) do
      assert.falsy(msg:find(value, 1, true), msg)
    end
    assert.equal(auth, diff_calls[1].lines[3])
    assert.equal(body, diff_calls[1].lines[5])
  end)

  it("fix: the block sent for an ordinary login request keeps its lines and fields", function()
    local f = root .. "/login.http"
    local body = {
      "{",
      '  "email": "ann@example.com",',
      '  "password": "hunter2",',
      '  "remember": true,',
      '  "device": "laptop"',
      "}",
    }
    h.write(f, "### Login\n# @name login\nPOST http://x/login\n\n" .. table.concat(body, "\n") .. "\n")
    local req = require("slop.modules.rest.discover").parse(f).requests[1]
    require("slop.modules.rest.api")._state.failed[root] = { req = req, err = "HTTP 404" }
    echo_ai(function(block)
      return (block:gsub("/login", "/api/login"))
    end)
    require("slop").rest.fix()
    wait_diff()
    local sent = vim.split(chat_reqs[1].messages[1].content:match("```http\n(.-)\n```"), "\n", { plain = true })
    assert.equal(10, #sent) -- ###, @name, request line, blank, 6 body lines: no line merged, none dropped
    assert.falsy(table.concat(sent, "\n"):find("hunter2", 1, true))
    assert.equal('  "password": "<redacted>",', sent[7]) -- (the closing quote is no part of the secret)
    assert.equal('  "remember": true,', sent[8])
    assert.equal('  "device": "laptop"', sent[9])
    assert.equal("}", sent[10])
    assert.equal('  "password": "hunter2",', diff_calls[1].lines[7])
    assert.equal("POST http://x/api/login", diff_calls[1].lines[3])
  end)

  it("fix under the cursor works from the request's latest run, not from a failure it recovered from", function()
    local f = root .. "/again.http"
    h.write(f, '### Order\n# @name order\nPOST http://x/orders\n\n{"qty": 2}\n')
    vim.cmd.edit(f)
    vim.api.nvim_win_set_cursor(0, { 3, 0 })
    local S = require("slop.modules.rest.api")._state
    local req = require("slop.modules.rest.api").request_at_cursor(0)
    local old = { status = 400, reason = "Bad Request", headers = {}, body = "qty must be a number" }
    S.failed[root] = { req = req, res = old }
    S.results[root] = { req = req, res = { status = 201, reason = "Created", headers = {}, body = '{"id": 7}' } }
    answer = '```http\n### Order\n# @name order\nPOST http://x/orders\n\n{"qty": 3}\n```'
    require("slop").rest.fix()
    wait_diff()
    local msg = chat_reqs[1].messages[1].content
    assert.matches("201 Created", msg)
    assert.falsy(msg:find("qty must be a number", 1, true), msg)
  end)

  it("fix does not touch the lines another request has moved to (the failed one was edited away)", function()
    local f = root .. "/moved.http"
    h.write(f, "###\nGET http://x/broken\n\n###\nDELETE http://x/other\n")
    local req = require("slop.modules.rest.discover").parse(f).requests[1]
    local api = require("slop.modules.rest.api")
    api._state.failed[root] =
      { req = req, err = "HTTP 404", fp = require("slop.modules.rest.history").fingerprint(req, { req }) }
    -- the failed request is deleted: the DELETE block is now where it was
    h.write(f, "###\nDELETE http://x/other\n\n###\nPUT http://x/more\n")
    require("slop").rest.fix()
    vim.wait(100)
    assert.equal(0, #chat_reqs)
    assert.truthy(vim.iter(notes):any(function(n)
      return n.msg:find("no longer in moved.http", 1, true) ~= nil
    end))
  end)

  it("fix_message() masks the response body before it cuts it: no first half of a secret is sent", function()
    local ai = require("slop.modules.rest.ai")
    local secret = "S3CR3T-" .. string.rep("z", 40) .. "-END"
    local body = string.rep("x", ai.MAX_BODY - 20) .. " echo:" .. secret .. string.rep("y", 500)
    local entry = {
      req = { warnings = {}, file = root .. "/x.http" },
      res = { status = 400, headers = {}, body = body },
    }
    local msg, mask = ai.fix_message(entry, { "GET http://x/a?k=" .. secret }, { secret })
    assert.falsy(msg:find("S3CR3T", 1, true))
    assert.matches("truncated", msg)
    -- (the block: masked line by line, with what each placeholder stands for)
    assert.are.same({ "GET http://x/a?k=<redacted>" }, mask.lines)
    assert.equal(secret, mask.values[1][1].text)
  end)

  --- An AI that answers when `answer_now()` is called.
  local function slow_ai()
    local pending
    require("slop.core.registry").service = function()
      return {
        chat = function(req)
          pending = function()
            req.on_done(ANSWER, nil)
          end
          return { cancel = function() end }
        end,
      }
    end
    return function()
      assert(pending, "no AI request was made")()
    end
  end

  it("fix leaves an edited block intact and offers the answer separately", function()
    local pending = slow_ai()
    local path = root .. "/change.http"
    fail_create(path)
    vim.cmd.edit(path)
    vim.api.nvim_win_set_cursor(0, { 5, 0 })
    require("slop").rest.fix()
    vim.api.nvim_buf_set_lines(0, 6, 7, false, { '{"user":"new text"}' })
    pending()
    assert.equal(0, #diff_calls)
    assert.equal('{"user":"new text"}', vim.fn.getline(7))
    assert.truthy(require("slop.core.ui.scratch").find("rest/ai-output"))
  end)

  it("dropping AI cancels pending generation while HTTP stays available", function()
    local path = root .. "/alive.http"
    h.write(path, "GET https://one.test/items\n")
    vim.cmd.edit(path)
    local late, cancelled
    require("slop.core.registry").service = function()
      return {
        chat = function(req)
          late = req.on_done
          return {
            cancel = function()
              cancelled = true
            end,
          }
        end,
      }
    end
    local slop = require("slop")
    slop.rest.gen({ mode = "desc", text = "list" })
    slop.setup({ ai = false })
    assert.is_true(cancelled)
    assert.matches("GET", slop.rest.plan()[1])
    slop.setup({})
    late(ANSWER)
    assert.equal(0, #diff_calls)
  end)

  it("honours generation budgets and allows the initial Progress event to cancel before dispatch", function()
    local slop = require("slop")
    slop.setup({ rest = { ai = { timeout = 120000, max_tokens = 8192 } } })
    local path = root .. "/budget.http"
    h.write(path, "GET http://localhost/\n")
    vim.cmd.edit(path)
    local spinner = require("slop.core.ui.spinner")
    local id, cancelled
    vim.api.nvim_create_autocmd("Progress", {
      once = true,
      pattern = "slop",
      callback = function(ev)
        id = ev.data.id
        cancelled = spinner.cancel(id)
      end,
    })
    slop.rest.gen({ mode = "desc", text = "cancel me" })
    assert.is_true(cancelled)
    assert.is_false(spinner.is_active(id))
    assert.same({}, chat_reqs)
    slop.rest.gen({ mode = "desc", text = "list" })
    wait_diff()
    assert.equal(120000, chat_reqs[1].timeout)
    assert.equal(8192, chat_reqs[1].max_tokens)
  end)

  it("reports Gen and Fix cancellations as INFO and cancel progress, preserving both drafts", function()
    local path = root .. "/draft.http"
    fail_create(path)
    vim.cmd.edit(path)
    vim.api.nvim_win_set_cursor(0, { 5, 0 })
    local spinner = require("slop.core.ui.spinner")
    local start = spinner.progress
    local statuses, ids = {}, {}
    spinner.progress = function(opts)
      local p = start(opts)
      local finish = p.finish
      function p:finish(status, msg)
        statuses[#statuses + 1] = status
        finish(self, status, msg)
      end
      return p
    end
    local pending, cancels = {}, 0
    require("slop.core.registry").service = function()
      return {
        chat = function(req)
          ids[#ids + 1] = req.progress_id
          pending[#pending + 1] = req.on_done
          return {
            cancel = function()
              cancels = cancels + 1
              vim.schedule(function()
                req.on_done(nil, { kind = "cancelled", message = "aborted" })
              end)
            end,
          }
        end,
      }
    end
    local rest = require("slop").rest
    rest.gen({ mode = "desc", text = "list" })
    rest.fix()
    vim.api.nvim_buf_set_lines(0, 6, 7, false, { '{"draft":"still here"}' })
    local draft = vim.api.nvim_buf_get_lines(0, 0, -1, false)
    notes = {}
    assert.is_true(spinner.cancel(ids[1]))
    assert.is_false(spinner.cancel(ids[1]))
    assert.equal(1, cancels)
    assert.is_true(vim.wait(1000, function()
      return #statuses == 1
    end))
    assert.is_true(spinner.is_active(ids[2]))
    pending[2](ANSWER, { kind = "cancelled", message = "stopped by user" })
    assert.same({ "cancel", "cancel" }, statuses)
    assert.is_false(spinner.is_active(ids[2]))
    assert.equal(2, #notes)
    for _, n in ipairs(notes) do
      assert.equal(vim.log.levels.INFO, n.level)
      assert.matches("cancelled", n.msg)
    end
    pending[1](ANSWER)
    pending[2](ANSWER)
    assert.same(draft, vim.api.nvim_buf_get_lines(0, 0, -1, false))
    assert.is_true(vim.bo.modified)
    assert.equal(0, #diff_calls)
    local ns = require("slop.core.util").ns("rest.fix")
    assert.same({}, vim.api.nvim_buf_get_extmarks(0, ns, 0, -1, {}))
  end)

  it("disabling cancels AI jobs and pending previews, and ignores old replies after re-enable", function()
    require("slop.core.ui.scratch").delete("rest/ai-output")
    local callbacks, cancelled = {}, 0
    require("slop.core.registry").service = function()
      return {
        chat = function(req)
          callbacks[#callbacks + 1] = req.on_done
          return {
            cancel = function()
              cancelled = cancelled + 1
            end,
          }
        end,
      }
    end
    local path = root .. "/late.http"
    fail_create(path)
    vim.cmd.edit(path)
    vim.api.nvim_win_set_cursor(0, { 5, 0 })
    local rest = require("slop").rest
    rest.fix()
    rest.gen({ mode = "desc", text = "list" })
    local get_mode = vim.api.nvim_get_mode
    vim.api.nvim_get_mode = function()
      return { mode = "i" }
    end
    local ok, err = pcall(callbacks[2], ANSWER)
    vim.api.nvim_get_mode = get_mode
    assert(ok, err)
    vim.cmd("Slop modules disable rest")
    assert.equal(1, cancelled)
    local ns = require("slop.core.util").ns("rest.fix")
    assert.same({}, vim.api.nvim_buf_get_extmarks(0, ns, 0, -1, {}))
    vim.cmd("Slop modules enable rest")
    callbacks[1](ANSWER)
    vim.api.nvim_exec_autocmds("ModeChanged", { pattern = "i:n" })
    local flushed = false
    vim.schedule(function()
      flushed = true
    end)
    assert.is_true(vim.wait(1000, function()
      return flushed
    end))
    assert.equal(0, #diff_calls)
    assert.is_nil(require("slop.core.ui.scratch").find("rest/ai-output"))
  end)

  it("reports a capped Anthropic OpenAPI generation, correlates progress and never reviews a partial block", function()
    local file = root .. "/openapi.yaml"
    h.write(file, "openapi: 3.0.0\npaths:\n" .. ("  /items:\n    get: {}\n"):rep(300))
    vim.cmd.edit(file)
    local slop = require("slop")
    slop.setup({
      rest = {
        api = { service = "anthropic", url = "http://127.0.0.1:1", model = "capped", api_key = false, max_tokens = 20 },
        ai = { max_tokens = 10 }, -- the provider's 20-token floor still applies
      },
    })
    local real = require("slop.services.ai")
    require("slop.core.registry").service = function()
      return real
    end
    local progress, sent
    local spinner = require("slop.core.ui.spinner")
    local start = spinner.progress
    spinner.progress = function(opts)
      progress = start(opts)
      return progress
    end
    local backend = require("slop.services.ai.backend")
    local request = backend.request
    backend.request = function(task, cfg, req)
      sent = req
      return request(task, cfg, req)
    end
    local limit
    require("slop.core.http").request = function(r)
      limit = r.body.max_tokens
      vim.schedule(function()
        r.on_done({
          status = 200,
          json = function()
            return {
              stop_reason = "max_tokens",
              content = { { type = "text", text = "```http\n### List\nGET /items\n### Incomplete\nPOST /" } },
            }
          end,
        })
      end)
      return { cancel = function() end }
    end
    slop.rest.gen()
    assert.is_true(
      vim.wait(1000, function()
        return vim.iter(notes):any(function(n)
          return n.msg:find("max_tokens", 1, true) ~= nil
        end)
      end),
      vim.inspect(notes)
    )
    assert.equal(20, limit)
    assert.equal("rest", sent.source)
    assert.equal(progress.id, sent.progress_id)
    assert.is_true(progress:is_done())
    assert.equal(0, #diff_calls)
    assert.equal(-1, vim.fn.bufnr(root .. "/requests.http"))
  end)

  it("gen: an answer that arrives after the user moved on does not take their window", function()
    local answer_now = slow_ai()
    local path = root .. "/src/api.ts"
    h.write(path, "export async function GET() {\n  return 1\n}\n")
    vim.cmd.edit(path)
    local srcwin = vim.api.nvim_get_current_win()
    require("slop").rest.gen({ mode = "code" })
    -- meanwhile the user works in another file, in a split
    h.write(root .. "/notes.md", "notes\n")
    vim.cmd("split " .. vim.fn.fnameescape(root .. "/notes.md"))
    local win, buf = vim.api.nvim_get_current_win(), vim.api.nvim_get_current_buf()
    answer_now()
    wait_diff()
    assert.equal(win, vim.api.nvim_get_current_win())
    assert.equal(buf, vim.api.nvim_win_get_buf(win))
    assert.equal(path, vim.api.nvim_buf_get_name(vim.api.nvim_win_get_buf(srcwin)))
    -- the preview is shown beside, and said to be
    local target = diff_calls[1].buf
    assert.equal(root .. "/requests.http", vim.api.nvim_buf_get_name(target))
    assert.not_equal(-1, vim.fn.bufwinid(target))
    assert.truthy(vim.iter(notes):any(function(n)
      return n.msg:find("the preview is in requests.http", 1, true) ~= nil
    end))
  end)

  it("gen: an answer that arrives while the user types waits for normal mode", function()
    local answer_now = slow_ai()
    local path = root .. "/src/api.ts"
    h.write(path, "export async function GET() {\n  return 1\n}\n")
    vim.cmd.edit(path)
    require("slop").rest.gen({ mode = "code" })
    -- (insert mode cannot be held in a headless spec: the mode the module asks for is what counts)
    local get_mode = vim.api.nvim_get_mode
    vim.api.nvim_get_mode = function()
      return { mode = "i", blocking = false }
    end
    local ok, err = pcall(function()
      answer_now()
      vim.wait(100)
      assert.equal(0, #diff_calls)
      assert.equal(path, vim.api.nvim_buf_get_name(0)) -- the keys still to come stay in this buffer
    end)
    vim.api.nvim_get_mode = get_mode
    assert(ok, err)
    vim.api.nvim_exec_autocmds("ModeChanged", { pattern = "i:n" })
    wait_diff()
    assert.equal(root .. "/requests.http", vim.api.nvim_buf_get_name(0))
    vim.api.nvim_exec_autocmds("ModeChanged", { pattern = "n:t" })
    vim.api.nvim_exec_autocmds("ModeChanged", { pattern = "t:nt" })
    local flushed = false
    vim.schedule(function()
      flushed = true
    end)
    assert.is_true(vim.wait(1000, function()
      return flushed
    end))
    assert.equal(1, #diff_calls)
  end)

  it("fix without any failure warns", function()
    require("slop").rest.fix()
    assert.truthy(vim.iter(notes):any(function(n)
      return n.msg:find("no failed request", 1, true) ~= nil
    end))
  end)

  it("acp backend collects agent message chunks", function()
    require("slop").setup({ rest = { ai = { backend = "acp", agent = "fake" } } })
    local prompted
    package.loaded["slop.services.ai.acp"] = {
      text = function(t)
        return { type = "text", text = t }
      end,
      block_text = function(b)
        return b.text
      end,
      client = function(o)
        assert.equal("fake", o.agent)
        return {
          new_session = function(_, _, cb)
            cb({
              prompt = function(_, blocks, handlers)
                prompted = blocks[1].text
                vim.schedule(function()
                  handlers.on_update({
                    sessionUpdate = "agent_message_chunk",
                    content = { type = "text", text = "```http\n" },
                  })
                  handlers.on_update({
                    sessionUpdate = "agent_message_chunk",
                    content = { type = "text", text = "GET /from-agent\n```" },
                  })
                  handlers.on_done("end_turn")
                end)
              end,
              close = function() end,
            })
          end,
        }
      end,
    }
    h.write(root .. "/y.http", "GET http://y/\n")
    vim.cmd.edit(root .. "/y.http")
    require("slop").rest.gen({ mode = "desc", text = "agent please" })
    wait_diff()
    assert.equal(0, #chat_reqs)
    assert.matches("agent please", prompted)
    assert.are.same({ "", "GET /from-agent" }, diff_calls[1].lines)
  end)
end)

describe("rest ai with the real core.ui.diff", function()
  it("previews the generated request in the buffer and withdraws it when AI is disabled", function()
    h.reset()
    vim.notify = function() end
    local root = h.tmpdir("realdiff")
    vim.fn.mkdir(root .. "/.git", "p")
    vim.cmd.cd(root)
    h.source_plugin()
    require("slop").setup({ ai = h.mock_api() })
    require("slop.core.registry").service = function()
      return {
        chat = function(req)
          vim.schedule(function()
            req.on_done(ANSWER)
          end)
        end,
      }
    end
    local ok_diff = pcall(require("slop.core.ui.diff").compute, { "a" }, { "b" })
    if not ok_diff then
      return -- diff not implemented in this tree
    end
    h.write(root .. "/z.http", "GET http://z/\n")
    vim.cmd.edit(root .. "/z.http")
    require("slop").rest.gen({ mode = "desc", text = "x" })
    assert.is_true(vim.wait(3000, function()
      return #require("slop.core.ui.diff").list(0) > 0
    end))
    local lines = vim.api.nvim_buf_get_lines(0, 0, -1, false)
    assert.are.same({ "GET http://z/", "", "### List users", "# @name listUsers", "GET {{baseUrl}}/users" }, lines)
    require("slop").setup({ ai = false })
    assert.same({}, require("slop.core.ui.diff").list(0))
    assert.is_false(vim.bo.modified)
    assert.are.same({ "GET http://z/" }, vim.api.nvim_buf_get_lines(0, 0, -1, false))
  end)
end)
