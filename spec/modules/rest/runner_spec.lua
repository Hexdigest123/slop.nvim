local h = require("helpers")

local FILES = { headers = "/t/h", body = "/t/b" }

local function base(over)
  return vim.tbl_extend("force", {
    method = "GET",
    url = "http://x.test/a",
    headers = {},
    timeout = 30000,
    follow = false,
  }, over or {})
end

describe("rest runner", function()
  local runner
  before_each(function()
    h.reset()
    vim.notify = function() end
    require("slop").setup({})
    runner = require("slop.modules.rest.runner")
  end)

  describe("build_args()", function()
    local tail = { "-D", "/t/h", "-o", "/t/b", "-w", "%{json}", "--url" }
    -- GET without body / POST with body carry no -X: with -L, -X would keep the method on 301/302/303 hops
    local cases = {
      {
        "plain GET",
        base(),
        { "-sS", "--globoff", "--max-time", "30" },
        nil,
      },
      {
        "long timeouts keep milliseconds beyond six significant digits",
        base({ timeout = 1000001 }),
        { "-sS", "--globoff", "--max-time", "1000.001" },
        nil,
      },
      {
        "POST body on stdin, headers in order",
        base({ method = "POST", headers = { { "A", "1" }, { "A", "2" }, { "Empty", "" } }, body = "{}" }),
        {
          "-sS",
          "--globoff",
          "-H",
          "A: 1",
          "-H",
          "A: 2",
          "-H",
          "Empty;",
          "--data-binary",
          "@-",
          "--max-time",
          "30",
        },
        "{}",
      },
      {
        "HEAD uses --head and never sends a body",
        base({ method = "HEAD", body = "x" }),
        { "-sS", "--globoff", "--head", "--max-time", "30" },
        nil,
      },
      {
        "redirects, timeout, insecure, http2",
        base({ follow = true, timeout = 2500, insecure = true, version = "HTTP/2" }),
        { "-sS", "--globoff", "-L", "--max-redirs", "10", "--max-time", "2.5", "-k", "--http2" },
        nil,
        { follow = "--follow" },
      },
      {
        "cookie jar -b/-c",
        base({ cookie_jar = "/j.txt", version = "HTTP/1.1" }),
        { "-sS", "--globoff", "--max-time", "30", "-b", "/j.txt", "-c", "/j.txt", "--http1.1" },
        nil,
      },
      {
        "explicit Cookie header leaves the jar untouched",
        base({ cookie_jar = "/j.txt", headers = { { "Cookie", "a=b" } } }),
        { "-sS", "--globoff", "-H", "Cookie: a=b", "--max-time", "30" },
        nil,
      },
      {
        "custom methods keep -X and follow redirects with the given flag",
        base({ method = "PUT", body = "{}", follow = true }),
        {
          "-sS",
          "--globoff",
          "-X",
          "PUT",
          "--data-binary",
          "@-",
          "--follow",
          "--max-redirs",
          "10",
          "--max-time",
          "30",
        },
        "{}",
        { follow = "--follow" },
      },
      {
        "custom method without a follow flag falls back to -L",
        base({ method = "DELETE", follow = true }),
        { "-sS", "--globoff", "-X", "DELETE", "-L", "--max-redirs", "10", "--max-time", "30" },
        nil,
      },
      {
        -- (and says so: without data curl sends no Content-Length at all, servers answer 411 Length Required)
        "POST without a body keeps -X POST and sends Content-Length: 0",
        base({ method = "POST" }),
        { "-sS", "--globoff", "-X", "POST", "-H", "Content-Length: 0", "--max-time", "30" },
        nil,
      },
      {
        "PUT without a body: Content-Length: 0 unless the request sets one",
        base({ method = "PUT", headers = { { "content-length", "0" } } }),
        { "-sS", "--globoff", "-X", "PUT", "-H", "content-length: 0", "--max-time", "30" },
        nil,
      },
      {
        "DELETE without a body: no Content-Length",
        base({ method = "DELETE" }),
        { "-sS", "--globoff", "-X", "DELETE", "--max-time", "30" },
        nil,
      },
      {
        -- curl takes a -b argument with "=" as cookie data: the path would be SENT as a Cookie header
        "a jar whose name has a '=' is never a -b argument",
        base({ cookie_jar = "/p/env=dev/j.txt" }),
        { "-sS", "--globoff", "--max-time", "30", "-c", "/p/env=dev/j.txt" },
        nil,
      },
      {
        "the jar argument can be given (relative to curl's cwd)",
        base({ cookie_jar = "/p/env=dev/j.txt" }),
        { "-sS", "--globoff", "--max-time", "30", "-b", "j.txt", "-c", "j.txt" },
        nil,
        { jar = "j.txt" },
      },
      {
        "GET with a body keeps -X GET",
        base({ body = "q" }),
        { "-sS", "--globoff", "-X", "GET", "--data-binary", "@-", "--max-time", "30" },
        "q",
      },
      {
        "Accept-Encoding makes curl decode the body (--compressed)",
        base({ headers = { { "accept-encoding", "gzip" } } }),
        { "-sS", "--globoff", "-H", "accept-encoding: gzip", "--compressed", "--max-time", "30" },
        nil,
      },
      {
        "@timeout 0: no --max-time",
        base({ timeout = 0 }),
        { "-sS", "--globoff" },
        nil,
      },
    }
    for _, c in ipairs(cases) do
      it(c[1], function()
        local args, stdin = runner.build_args(c[2], FILES, c[5])
        local want = vim.list_extend(vim.deepcopy(c[3]), tail)
        want[#want + 1] = c[2].url
        assert.are.same(want, args)
        assert.equal(c[4], stdin)
      end)
    end
  end)

  describe("resolve()", function()
    local parser = require("slop.modules.rest.parser")
    local function req(text, file)
      return parser.parse(vim.split(text, "\n", { plain = true }), file or "/nowhere/a.http").requests[1]
    end
    local function opts(ctx, over)
      return vim.tbl_extend("force", {
        ctx = ctx or { process = false },
        timeout = 30000,
        follow_redirects = true,
        cookie_jar = "/jar",
      }, over or {})
    end

    it("expands url/headers/body, encodes spaces, applies defaults and directives", function()
      local r = req('# @no-redirect\n# @timeout 3s\nPOST {{base}}/a b\nX-T: {{t}}\n\n{"t": "{{t}}"}')
      local out = assert(runner.resolve(r, opts({ file = { base = "http://h", t = "v" } }, { headers = { UA = "x" } })))
      assert.equal("http://h/a%20b", out.url)
      -- (the last one: a JSON body without a Content-Type, see below)
      assert.are.same({ { "X-T", "v" }, { "UA", "x" }, { "Content-Type", "application/json" } }, out.headers)
      assert.equal('{"t": "v"}', out.body)
      assert.equal(3000, out.timeout)
      assert.is_false(out.follow)
      assert.equal("/jar", out.cookie_jar)
    end)

    it("a variable has one value per request: a {{$uuid}} inside a file variable is generated once", function()
      local r = req('PUT /orders/{{id}}\nX-Id: {{id}}\n\n{"id": "{{id}}", "other": "{{$uuid}}"}')
      local out = assert(runner.resolve(r, opts({ file = { id = "{{$uuid}}", ref = "{{id}}" }, process = false })))
      local id = out.url:match("/orders/(.+)$")
      assert.matches("^%x+%-%x+%-4", id)
      assert.are.same({ "X-Id", id }, out.headers[1])
      local body = vim.json.decode(out.body)
      assert.equal(id, body.id)
      assert.not_equal(id, body.other) -- a {{$uuid}} written in the request itself is new at each place
      -- a file variable referencing it sees the same value too
      local r2 = req("GET /a/{{id}}/{{ref}}")
      local o2 = assert(runner.resolve(r2, opts({ file = { id = "{{$uuid}}", ref = "{{id}}" }, process = false })))
      local a, b = o2.url:match("^/a/(.-)/(.-)$")
      assert.equal(a, b)
    end)

    it("@no-cookie-jar and cookies=false drop the jar", function()
      assert.is_nil(runner.resolve(req("# @no-cookie-jar\nGET /a"), opts()).cookie_jar)
      assert.is_nil(runner.resolve(req("GET /a"), opts(nil, { cookie_jar = false })).cookie_jar)
    end)

    it("blocks on unresolved variables and names them", function()
      local out, err, missing = runner.resolve(req("GET {{base}}/{{id}}\nAuthorization: Bearer {{token}}"), opts())
      assert.is_nil(out)
      assert.equal("unresolved variables: {{base}}, {{id}}, {{token}}", err)
      assert.are.same({ "base", "id", "token" }, missing)
    end)

    it("Basic auth shorthand is base64-encoded after expansion", function()
      local out =
        runner.resolve(req("GET /a\nAuthorization: Basic {{u}}:{{p}}"), opts({ file = { u = "ann", p = "pw" } }))
      assert.are.same({ { "Authorization", "Basic " .. vim.base64.encode("ann:pw") } }, out.headers)
      assert.equal("Basic " .. vim.base64.encode("a:b c"), runner.basic_auth("Basic a:b c"))
      assert.equal("Basic " .. vim.base64.encode("user:pass"), runner.basic_auth("Basic user pass"))
      assert.equal("Basic YWxhZGRpbjpvcGVu", runner.basic_auth("Basic YWxhZGRpbjpvcGVu"))
      assert.equal("Bearer x:y", runner.basic_auth("Bearer x:y"))
    end)

    it("splices < includes raw (no variable expansion) relative to the .http file", function()
      local dir = h.tmpdir("inc") .. "/$HOME"
      h.write(dir .. "/data/p.json", '{"raw": "{{notexpanded}}"}\n')
      local r = req("POST /a\n\n{{pre}}\n< ./data/p.json", dir .. "/a.http")
      local out = assert(runner.resolve(r, opts({ file = { pre = "first" } })))
      assert.equal('first\n{"raw": "{{notexpanded}}"}', out.body)
      h.write(dir .. "/data/p.json", '{"value":1}\r\n')
      assert.equal('first\n{"value":1}', runner.resolve(r, opts({ file = { pre = "first" } })).body)
      local missing = req("POST /a\n\n< ./nope.json", dir .. "/a.http")
      local o2, err = runner.resolve(missing, opts())
      assert.is_nil(o2)
      assert.matches("body include not found", err)
    end)

    it("a JSON body without a Content-Type is sent as application/json (curl would say form-urlencoded)", function()
      local function ctype(text, over)
        local out = assert(runner.resolve(req(text), opts(nil, over)))
        for _, hd in ipairs(out.headers) do
          if hd[1]:lower() == "content-type" then
            return hd[2]
          end
        end
      end
      assert.equal("application/json", ctype('POST /a\n\n{"a": 1}'))
      assert.equal("application/json", ctype("POST /a\n\n[\n  1,\n  2\n]"))
      assert.equal("application/json", ctype('POST /a\n\n{\n  "a": 1,\n}')) -- (a syntax error is still JSON)
      -- what the request (or the default headers) says is kept; a form body and a GraphQL query get no label
      assert.equal("text/plain", ctype('POST /a\nContent-Type: text/plain\n\n{"a": 1}'))
      local defaults = { headers = { ["content-type"] = "application/vnd.api+json" } }
      assert.equal("application/vnd.api+json", ctype('POST /a\n\n{"a": 1}', defaults))
      assert.is_nil(ctype("POST /a\n\na=1&b=2"))
      assert.is_nil(ctype("POST /a\n\n{ user { id } }"))
      assert.is_nil(ctype("GET /a"))
    end)

    it("a multipart body goes out with CRLF line endings, included files byte for byte", function()
      local dir = h.tmpdir("multipart")
      h.write(dir .. "/f.bin", "\1\2\n\3\n") -- (ends with a newline byte of its own)
      local r = req(
        table.concat({
          "POST /up",
          "Content-Type: multipart/form-data; boundary=B",
          "",
          "--B",
          'Content-Disposition: form-data; name="title"',
          "",
          "{{t}}",
          "--B",
          'Content-Disposition: form-data; name="file"; filename="f.bin"',
          "",
          "< ./f.bin",
          "--B--",
        }, "\r\n"), -- a CRLF file: the parser drops the CRs, the runner must put them back
        dir .. "/a.http"
      )
      local out = assert(runner.resolve(r, opts({ file = { t = "hello" } })))
      assert.equal(
        table.concat({
          "--B",
          'Content-Disposition: form-data; name="title"',
          "",
          "hello",
          "--B",
          'Content-Disposition: form-data; name="file"; filename="f.bin"',
          "",
          "\1\2\n\3\n",
          "--B--",
          "",
        }, "\r\n"),
        out.body
      )
      -- any other body: LF between its lines, and the final newline of an included text file is dropped
      h.write(dir .. "/p.json", '{"a": 1}\n')
      local plain = assert(runner.resolve(req("POST /a\r\n\r\nl1\r\n< ./p.json\r\nl3", dir .. "/a.http"), opts()))
      assert.equal('l1\n{"a": 1}\nl3', plain.body)
    end)
  end)

  it("parse_headers() takes the last hop", function()
    local status, reason, version, headers = runner.parse_headers(
      "HTTP/1.1 302 Found\r\nLocation: /b\r\n\r\nHTTP/2 200 \r\nContent-Type: application/json\r\nX-A: 1\r\n\r\n"
    )
    assert.equal(200, status)
    assert.is_nil(reason)
    assert.equal("2", version)
    assert.are.same({ { "Content-Type", "application/json" }, { "X-A", "1" } }, headers)
    assert.equal(0, (runner.parse_headers("")))
  end)

  describe("execute() against a mock server (real curl)", function()
    local mock, srv
    before_each(function()
      mock = require("services.ai.mock_server")
    end)
    after_each(function()
      if srv then
        srv:stop()
        srv = nil
      end
    end)

    local function run(r)
      local got
      runner.execute(r, function(res, err)
        got = { res = res, err = err }
      end)
      assert.is_true(vim.wait(10000, function()
        return got ~= nil
      end, 10))
      return got.res, got.err
    end

    it("sends method, headers, body via stdin and returns status/headers/body/meta", function()
      srv = mock.start(function(req, res)
        res.send(201, vim.json.encode({ got = req.body, ct = req.headers["content-type"] }), {
          ["Content-Type"] = "application/json",
          ["X-Test"] = "yes",
        })
      end)
      local res, err = run(base({
        method = "POST",
        url = srv.url .. "/items?ids[]=1",
        headers = { { "Content-Type", "application/json" } },
        body = '{"a": 1}',
      }))
      assert.is_nil(err)
      assert.equal(201, res.status)
      assert.equal("Created", res.reason)
      assert.equal("application/json", res.content_type)
      assert.are.same({ got = '{"a": 1}', ct = "application/json" }, vim.json.decode(res.body))
      assert.equal("POST", srv.requests[1].method)
      assert.equal("ids[]=1", srv.requests[1].query)
      local found = false
      for _, hd in ipairs(res.headers) do
        found = found or (hd[1]:lower() == "x-test" and hd[2] == "yes")
      end
      assert.is_true(found)
      assert.truthy(res.time_ms >= 0)
      assert.equal(#res.body, res.size)
    end)

    it("HEAD has an empty body (curl --head also writes the headers to the body file)", function()
      srv = mock.start(function(_, res)
        res.send(200, "", { ["Content-Type"] = "application/json", ["X-Head"] = "yes" })
      end)
      local res, err = run(base({ method = "HEAD", url = srv.url .. "/h" }))
      assert.is_nil(err)
      assert.equal("HEAD", srv.requests[1].method)
      assert.equal(200, res.status)
      assert.equal("", res.body)
      assert.equal(0, res.size)
      assert.truthy(vim.iter(res.headers):any(function(hd)
        return hd[1] == "X-Head" and hd[2] == "yes"
      end))
    end)

    it("uses the cookie jar across requests", function()
      srv = mock.start(function(req, res)
        if req.path == "/login" then
          res.send(200, "ok", { ["Set-Cookie"] = "sid=abc123; Path=/" })
        else
          res.send(200, req.headers.cookie or "none")
        end
      end)
      local jar = h.tmpdir("jar") .. "/cookies.txt"
      run(base({ url = srv.url .. "/login", cookie_jar = jar }))
      local res = run(base({ url = srv.url .. "/me", cookie_jar = jar }))
      assert.equal("sid=abc123", res.body)
      assert.truthy(h.read(jar):find("abc123", 1, true))
    end)

    it("reports connection errors from %{json} errormsg", function()
      local res, err = run(base({ url = "http://127.0.0.1:1/x", timeout = 3000 }))
      assert.is_nil(res)
      assert.equal("curl", err.kind)
      assert.matches("onnect", err.message)
    end)

    local function see_other(req, res)
      if req.path == "/form" then
        res.send(303, "", { Location = "/done" })
      else
        res.send(200, req.method)
      end
    end

    it("follows a 303 after a POST with a GET (like a browser)", function()
      srv = mock.start(see_other)
      local res, err = run(base({ method = "POST", url = srv.url .. "/form", body = "a=1", follow = true }))
      assert.is_nil(err)
      assert.equal("GET", res.body)
      assert.are.same({ "POST", "GET" }, { srv.requests[1].method, srv.requests[2].method })
    end)

    it("follows a 303 after a PUT with a GET when curl has --follow (8.16+)", function()
      if runner.follow_flag() ~= "--follow" then
        return -- older curl keeps the custom method on every hop (documented)
      end
      srv = mock.start(see_other)
      local res, err = run(base({ method = "PUT", url = srv.url .. "/form", body = "{}", follow = true }))
      assert.is_nil(err)
      assert.equal("GET", res.body)
    end)

    it("decodes a compressed response when the request sets Accept-Encoding", function()
      local json = '{"token": "abc"}'
      local ok, gz = pcall(function()
        return vim.system({ "gzip", "-c", "-n" }, { stdin = json }):wait().stdout
      end)
      if not ok or not gz or gz == "" then
        return -- no gzip binary to build the fixture
      end
      srv = mock.start(function(_, res)
        res.send(200, gz, { ["Content-Type"] = "application/json", ["Content-Encoding"] = "gzip" })
      end)
      local res, err = run(base({ url = srv.url .. "/gz", headers = { { "Accept-Encoding", "gzip" } } }))
      assert.is_nil(err)
      assert.equal(json, res.body)
    end)

    it("keeps the cookie jar private (0600)", function()
      srv = mock.start(function(_, res)
        res.send(200, "ok", { ["Set-Cookie"] = "sid=abc; Path=/" })
      end)
      local jar = h.tmpdir("jarmode") .. "/cookies.txt"
      run(base({ url = srv.url .. "/login", cookie_jar = jar }))
      assert.equal(384, vim.uv.fs_stat(jar).mode % 512)
    end)

    it("a jar below a directory with '=' in its name works, and its path is not sent as a cookie", function()
      srv = mock.start(function(req, res)
        if req.path == "/login" then
          res.send(200, "ok", { ["Set-Cookie"] = "sid=abc123; Path=/" })
        else
          res.send(200, req.headers.cookie or "none")
        end
      end)
      local dir = h.tmpdir("jar") .. "/env=staging"
      vim.fn.mkdir(dir, "p")
      local jar = dir .. "/cookies.txt"
      run(base({ url = srv.url .. "/login", cookie_jar = jar }))
      assert.is_nil(srv.requests[1].headers.cookie)
      local res = run(base({ url = srv.url .. "/me", cookie_jar = jar }))
      assert.equal("sid=abc123", res.body)
      assert.truthy(h.read(jar):find("abc123", 1, true))
    end)

    it("never chmods through a jar that is a symbolic link", function()
      srv = mock.start(function(_, res)
        res.send(200, "ok")
      end)
      local dir = h.tmpdir("jarlink")
      vim.fn.mkdir(dir .. "/target", "p")
      vim.uv.fs_chmod(dir .. "/target", 493) -- 0755
      vim.uv.fs_symlink(dir .. "/target", dir .. "/cookies.txt")
      run(base({ url = srv.url .. "/x", cookie_jar = dir .. "/cookies.txt" }))
      assert.equal(493, vim.uv.fs_stat(dir .. "/target").mode % 512)
    end)

    it("a POST without a body says Content-Length: 0", function()
      srv = mock.start(function(_, res)
        res.send(200, "ok")
      end)
      run(base({ method = "POST", url = srv.url .. "/ping" }))
      assert.equal("POST", srv.requests[1].method)
      assert.equal("0", srv.requests[1].headers["content-length"])
    end)

    it("a transfer that fails after a status line is an error; what arrived comes with it", function()
      -- the redirect leads to a dead port: curl exits 7 with the 302 in its header dump
      srv = mock.start(function(_, res)
        res.send(302, "", { Location = "http://127.0.0.1:1/gone" })
      end)
      local res, err = run(base({ url = srv.url .. "/moved", follow = true, timeout = 3000 }))
      assert.not_nil(err, "a redirect to a dead host must not pass as a response")
      assert.equal("curl", err.kind)
      assert.matches("onnect", err.message)
      assert.equal(302, res.status) -- (to look at: the Location header says where it went)
      assert.truthy(vim.iter(res.headers):any(function(hd)
        return hd[1] == "Location"
      end))
    end)

    it("TLS failing behind a proxy is an error without a response (the proxy's 200 is not one)", function()
      -- the mock is the proxy: it answers CONNECT with 200 and closes, so the TLS handshake in the tunnel fails
      srv = mock.start(function(_, res)
        res.send(200, "")
      end)
      local saved = {}
      for _, k in ipairs({ "https_proxy", "HTTPS_PROXY", "no_proxy", "NO_PROXY", "all_proxy", "ALL_PROXY" }) do
        saved[k] = vim.env[k]
        vim.env[k] = nil
      end
      vim.env.https_proxy = srv.url
      local ok, res, err = pcall(run, base({ url = "https://127.0.0.1:9/secure", timeout = 3000 }))
      for _, k in ipairs({ "https_proxy", "HTTPS_PROXY", "no_proxy", "NO_PROXY", "all_proxy", "ALL_PROXY" }) do
        vim.env[k] = saved[k]
      end
      assert.is_true(ok, tostring(res))
      assert.equal("CONNECT", srv.requests[1] and srv.requests[1].method)
      assert.is_nil(res)
      assert.equal("curl", err.kind)
    end)
  end)

  it(
    "config: default headers map names to strings, dynamic maps names to functions (else every run crashed)",
    function()
      local config = require("slop.config")
      for _, bad in ipairs({ { headers = { "X-Api: 1" } }, { headers = { ["X-Retry"] = 3 } } }) do
        require("slop").setup({ rest = bad })
        local errs = config.errors("rest")
        assert.equal(1, #errs, vim.inspect(errs))
        assert.matches("^rest%.headers: expected table of name = string", errs[1])
      end
      require("slop").setup({ rest = { dynamic = { now = "x" } } })
      assert.matches("^rest%.dynamic: expected table of name = function", config.errors("rest")[1])
      require("slop").setup({
        rest = {
          headers = { ["X-Api"] = "1" },
          dynamic = {
            now = function()
              return "x"
            end,
          },
        },
      })
      assert.are.same({}, config.errors("rest"))
    end
  )

  it("execute() keeps the URL (query strings carry API keys) off the argv of the curl it runs", function()
    -- a stand-in curl on $PATH records its argv and the config files (-K) it was given
    local dir = h.tmpdir("fakecurl")
    local out = dir .. "/argv"
    h.write(
      dir .. "/curl",
      table.concat({
        "#!/bin/sh",
        'printf "%s\\n" "$@" > "' .. out .. '"',
        'while [ $# -gt 0 ]; do [ "$1" = "-K" ] && cat "$2" >> "' .. out .. '.k"; shift; done',
        "exit 7",
      }, "\n")
    )
    vim.fn.setfperm(dir .. "/curl", "rwx------")
    local path = vim.env.PATH
    vim.env.PATH = dir .. ":" .. path
    local got
    local ok, err = pcall(runner.execute, base({ url = "http://x.test/a?api_key=SECRET" }), function(res, e)
      got = { res = res, err = e }
    end)
    vim.env.PATH = path
    assert(ok, err)
    assert.truthy(vim.wait(5000, function()
      return got ~= nil
    end))
    assert.truthy(got.err, "the stand-in curl fails the request")
    local argv = assert(h.read(out))
    assert.falsy(argv:find("SECRET", 1, true), argv)
    assert.matches('url = "http://x.test/a%?api_key=SECRET"', assert(h.read(out .. ".k")))
  end)

  it("execute(): curl killed by a signal (luv reports code 0) is an error, not a status-0 success", function()
    local real = package.loaded["slop.core.http"]
    package.loaded["slop.core.http"] = {
      curl = function(_, o)
        vim.schedule(function()
          o.on_exit(0, "", "", 9)
        end)
        return {
          cancel = function() end,
          is_active = function()
            return true
          end,
        }
      end,
    }
    local got
    runner.execute(base(), function(res, err)
      got = { res = res, err = err }
    end)
    package.loaded["slop.core.http"] = real
    assert.is_true(vim.wait(1000, function()
      return got ~= nil
    end))
    assert.is_nil(got.res)
    assert.equal("curl", got.err.kind)
    assert.matches("killed by signal 9", got.err.message)
  end)

  it("@timeout 0 runs curl without the backstop timeout", function()
    local real = package.loaded["slop.core.http"]
    local seen = {}
    package.loaded["slop.core.http"] = {
      curl = function(_, o)
        seen[#seen + 1] = { timeout = o.timeout }
        return {
          cancel = function() end,
          is_active = function()
            return true
          end,
        }
      end,
    }
    runner.execute(base({ timeout = 0 }), function() end)
    runner.execute(base({ timeout = 2500 }), function() end)
    package.loaded["slop.core.http"] = real
    assert.is_nil(seen[1].timeout)
    assert.equal(7500, seen[2].timeout)
  end)
end)
