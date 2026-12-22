local h = require("helpers")
local mock = require("services.ai.mock_server")

describe("services.ai providers", function()
  local ai, srv
  local api_key = "TEST_KEY_VAR"

  local function setup(providers)
    require("slop.config").setup({ ai = { providers = providers } })
    ai = require("slop.core.registry").service("ai")
  end

  local function wait_done(fn)
    local out = {}
    fn(function(a, b)
      out.n = (out.n or 0) + 1
      out.value, out.err = a, b
    end, out)
    assert.is_true(
      mock.wait(function()
        return out.n ~= nil
      end, 6000),
      "no on_done"
    )
    vim.wait(20)
    assert.equal(1, out.n)
    return out
  end

  before_each(function()
    h.reset()
    vim.notify = function() end
    vim.uv.os_setenv(api_key, "sekret")
  end)
  after_each(function()
    if srv then
      srv.stop()
      srv = nil
    end
  end)

  it("codestral FIM (mistral): body, auth, non-streamed parse", function()
    srv = mock.start(function(_, res)
      res.json(200, { choices = { { message = { content = "x + 1" } } } })
    end)
    setup({
      cs = {
        kind = "fim",
        service = "mistral",
        url = srv.url .. "/v1/fim/completions",
        model = "codestral-latest",
        api_key = api_key,
      },
    })
    local out = wait_done(function(done)
      ai.complete_fim({
        provider = "cs",
        prompt = "a = ",
        suffix = "\n",
        max_tokens = 64,
        stop = { "\n\n" },
        stream = false,
        on_done = done,
      })
    end)
    assert.is_nil(out.err)
    assert.are.same({ "x + 1" }, out.value)
    local req = srv.requests[1]
    assert.equal("/v1/fim/completions", req.path)
    assert.equal("Bearer sekret", req.headers.authorization)
    local body = vim.json.decode(req.body)
    assert.equal("codestral-latest", body.model)
    assert.equal("a = ", body.prompt)
    assert.equal("\n", body.suffix)
    assert.equal(64, body.max_tokens)
    assert.are.same({ "\n\n" }, body.stop)
    assert.is_false(body.stream)
  end)

  it("provider timeout and max_tokens are floors for every request", function()
    srv = mock.start(function(_, res)
      res.json(200, { choices = { { message = { content = "ok" } } } })
    end)
    setup({
      slow = {
        kind = "chat",
        service = "mistral",
        url = srv.url .. "/v1/chat/completions",
        model = "thinker",
        api_key = api_key,
        timeout = 120000,
        max_tokens = 8192,
      },
    })
    local http = require("slop.core.http")
    local orig, timeouts = http.request, {}
    http.request = function(r)
      timeouts[#timeouts + 1] = r.timeout
      return orig(r)
    end
    local ok, err = pcall(function()
      for _, req in ipairs({ { max_tokens = 1024, timeout = 30000 }, { max_tokens = 16000, timeout = 200000 } }) do
        wait_done(function(done)
          ai.chat({
            provider = "slow",
            messages = { { role = "user", content = "hi" } },
            max_tokens = req.max_tokens,
            timeout = req.timeout,
            stream = false,
            on_done = done,
          })
        end)
      end
    end)
    http.request = orig
    assert(ok, err)
    assert.are.same({ 120000, 200000 }, timeouts)
    assert.equal(8192, vim.json.decode(srv.requests[1].body).max_tokens)
    assert.equal(16000, vim.json.decode(srv.requests[2].body).max_tokens)
  end)

  it("codestral FIM streams deltas (SSE) incrementally", function()
    srv = mock.start(function(_, res)
      res.stream(200, {
        mock.sse({ choices = { { delta = { content = "foo" } } } }),
        mock.sse({ choices = { { delta = { content = "(bar)" }, finish_reason = "stop" } } }),
        mock.sse("[DONE]"),
      })
    end)
    setup({ cs = { kind = "fim", service = "mistral", url = srv.url, model = "m", api_key = api_key } })
    local deltas = {}
    local out = wait_done(function(done)
      ai.complete_fim({
        provider = "cs",
        prompt = "p",
        suffix = "s",
        on_chunk = function(d, all)
          deltas[#deltas + 1] = { d, all }
        end,
        on_done = done,
      })
    end)
    assert.is_nil(out.err)
    assert.are.same({ "foo(bar)" }, out.value)
    assert.are.same({ { "foo", "foo" }, { "(bar)", "foo(bar)" } }, deltas)
    assert.is_true(vim.json.decode(srv.requests[1].body).stream)
  end)

  it("openai-compatible FIM (ollama/deepseek): choices[].text, n, keyless, params, headers, transform", function()
    srv = mock.start(function(_, res)
      res.json(200, { choices = { { text = "one" }, { text = "two" } } })
    end)
    setup({
      local_fim = {
        kind = "fim",
        service = "ollama",
        url = srv.url .. "/v1/completions",
        model = "qwen2.5-coder",
        api_key = false,
        params = { top_p = 0.9, options = { num_ctx = 4096 } },
        headers = { ["X-Extra"] = "1" },
        transform = function(r, info)
          r.body.transformed = info.kind
          return r
        end,
      },
    })
    local out = wait_done(function(done)
      ai.complete_fim({ provider = "local_fim", prompt = "p", suffix = "s", n = 2, stream = false, on_done = done })
    end)
    assert.are.same({ "one", "two" }, out.value)
    local req = srv.requests[1]
    assert.is_nil(req.headers.authorization)
    assert.equal("1", req.headers["x-extra"])
    local body = vim.json.decode(req.body)
    assert.equal(2, body.n)
    assert.equal(0.9, body.top_p)
    assert.equal(4096, body.options.num_ctx)
    assert.equal("fim", body.transformed)
  end)

  it("openai-compatible FIM with n > 1 streams the first candidate only, never a mix of all", function()
    srv = mock.start(function(_, res)
      res.stream(200, {
        mock.sse({ choices = { { index = 0, text = "foo" } } }),
        mock.sse({ choices = { { index = 1, text = "BAR" } } }),
        mock.sse({ choices = { { index = 0, text = "(x)", finish_reason = "stop" } } }),
        mock.sse({ choices = { { index = 1, text = "BAZ", finish_reason = "stop" } } }),
        mock.sse("[DONE]"),
      })
    end)
    setup({ d = { kind = "fim", service = "deepseek", url = srv.url, model = "m", api_key = api_key } })
    local shown = {}
    local out = wait_done(function(done)
      ai.complete_fim({
        provider = "d",
        prompt = "p",
        suffix = "s",
        n = 2,
        on_chunk = function(_, text)
          shown[#shown + 1] = text
        end,
        on_done = done,
      })
    end)
    assert.equal(2, vim.json.decode(srv.requests[1].body).n)
    assert.are.same({ "foo(x)" }, out.value)
    assert.are.same({ "foo", "foo(x)" }, shown)
  end)

  it("fim_template puts special tokens in the prompt and omits suffix (llama.cpp /v1/completions)", function()
    srv = mock.start(function(_, res)
      res.json(200, { choices = { { text = "mid" } } })
    end)
    setup({
      q = { kind = "fim", service = "ollama", url = srv.url, model = "x", api_key = false, fim_template = "qwen" },
    })
    wait_done(function(done)
      ai.complete_fim({ provider = "q", prompt = "P", suffix = "S", stream = false, on_done = done })
    end)
    local body = vim.json.decode(srv.requests[1].body)
    assert.equal("<|fim_prefix|>P<|fim_suffix|>S<|fim_middle|>", body.prompt)
    assert.is_nil(body.suffix)
  end)

  it("llama.cpp /infill dialect (stream)", function()
    srv = mock.start(function(_, res)
      res.stream(200, { mock.sse({ content = "ab" }), mock.sse({ content = "c", stop = true }) })
    end)
    setup({ l = { kind = "fim", service = "llamacpp", url = srv.url .. "/infill", model = "x", api_key = false } })
    local out = wait_done(function(done)
      ai.complete_fim({ provider = "l", prompt = "P", suffix = "S", max_tokens = 9, on_done = done })
    end)
    assert.are.same({ "abc" }, out.value)
    local body = vim.json.decode(srv.requests[1].body)
    assert.equal("P", body.input_prefix)
    assert.equal("S", body.input_suffix)
    assert.equal(9, body.n_predict)
  end)

  it("openai chat: system message, streamed text", function()
    srv = mock.start(function(_, res)
      res.stream(200, {
        mock.sse({ choices = { { delta = { role = "assistant" } } } }),
        mock.sse({ choices = { { delta = { content = "Hel" } } } }),
        mock.sse({ choices = { { delta = { content = "lo" } } } }),
        mock.sse("[DONE]"),
      })
    end)
    setup({ oa = { kind = "chat", service = "openai", url = srv.url, model = "gpt", api_key = api_key } })
    local chunks = {}
    local out = wait_done(function(done)
      ai.chat({
        provider = "oa",
        system = "be brief",
        messages = { { role = "user", content = "hi" } },
        temperature = 0.2,
        on_chunk = function(d)
          chunks[#chunks + 1] = d
        end,
        on_done = done,
      })
    end)
    assert.equal("Hello", out.value)
    assert.are.same({ "Hel", "lo" }, chunks)
    local body = vim.json.decode(srv.requests[1].body)
    assert.are.same({ { role = "system", content = "be brief" }, { role = "user", content = "hi" } }, body.messages)
    assert.is_nil(body.temperature) -- api.openai.com reasoning models reject it
    assert.is_true(body.stream)
  end)

  it("mistral chat non-streamed (default without on_chunk)", function()
    srv = mock.start(function(_, res)
      res.json(200, { choices = { { message = { content = "feat: x" } } } })
    end)
    setup({ mc = { kind = "chat", service = "mistral", url = srv.url, model = "m", api_key = api_key } })
    local out = wait_done(function(done)
      ai.chat({ provider = "mc", messages = { { role = "user", content = "diff" } }, on_done = done })
    end)
    assert.equal("feat: x", out.value)
    assert.is_false(vim.json.decode(srv.requests[1].body).stream)
  end)

  it("anthropic: headers, top-level system, max_tokens, SSE events", function()
    srv = mock.start(function(_, res)
      res.stream(200, {
        'event: message_start\ndata: {"type":"message_start"}\n\n',
        'event: content_block_delta\ndata: {"type":"content_block_delta","delta":{"type":"text_delta","text":"Hi"}}\n\n',
        'event: content_block_delta\ndata: {"type":"content_block_delta","delta":{"type":"text_delta","text":"!"}}\n\n',
        'event: message_stop\ndata: {"type":"message_stop"}\n\n',
      })
    end)
    setup({
      cl = {
        kind = "chat",
        service = "anthropic",
        url = srv.url .. "/v1/messages",
        model = "claude",
        api_key = api_key,
      },
    })
    local out = wait_done(function(done)
      ai.chat({
        provider = "cl",
        stream = true,
        temperature = 0.2,
        stop = { "END" },
        messages = { { role = "system", content = "sys" }, { role = "user", content = "q" } },
        on_done = done,
      })
    end)
    assert.equal("Hi!", out.value)
    local req = srv.requests[1]
    assert.equal("sekret", req.headers["x-api-key"])
    assert.equal("2023-06-01", req.headers["anthropic-version"])
    local body = vim.json.decode(req.body)
    assert.equal("sys", body.system)
    assert.are.same({ { role = "user", content = "q" } }, body.messages)
    assert.equal(1024, body.max_tokens)
    assert.is_nil(body.temperature) -- HTTP 400 on current models
    assert.are.same({ "END" }, body.stop_sequences)
  end)

  it("anthropic non-streamed content blocks", function()
    srv = mock.start(function(_, res)
      res.json(200, { content = { { type = "text", text = "a" }, { type = "text", text = "b" } } })
    end)
    setup({ cl = { kind = "chat", service = "anthropic", url = srv.url, model = "c", api_key = api_key } })
    local out = wait_done(function(done)
      ai.chat({ provider = "cl", messages = { { role = "user", content = "q" } }, on_done = done })
    end)
    assert.equal("ab", out.value)
  end)

  it("gemini: url, key header, roles, systemInstruction, streamed", function()
    srv = mock.start(function(_, res)
      res.stream(200, {
        mock.sse({ candidates = { { content = { parts = { { text = "G" } }, role = "model" } } } }),
        mock.sse({ candidates = { { content = { parts = { { text = "o" } } }, finishReason = "STOP" } } }),
      })
    end)
    setup({
      gm = {
        kind = "chat",
        service = "gemini",
        url = srv.url .. "/v1beta/models",
        model = "gemini-x",
        api_key = api_key,
      },
    })
    local out = wait_done(function(done)
      ai.chat({
        provider = "gm",
        stream = true,
        system = "S",
        max_tokens = 50,
        messages = {
          { role = "user", content = "u" },
          { role = "assistant", content = "a" },
          { role = "user", content = "v" },
        },
        on_done = done,
      })
    end)
    assert.equal("Go", out.value)
    local req = srv.requests[1]
    assert.equal("/v1beta/models/gemini-x:streamGenerateContent", req.path)
    assert.equal("alt=sse", req.query)
    assert.equal("sekret", req.headers["x-goog-api-key"])
    local body = vim.json.decode(req.body)
    assert.equal("S", body.systemInstruction.parts[1].text)
    assert.are.same(
      { "user", "model", "user" },
      vim.tbl_map(function(c)
        return c.role
      end, body.contents)
    )
    assert.equal(50, body.generationConfig.maxOutputTokens)
  end)

  it("vertex: x-goog-api-key, mistral FIM body, the method follows the request's stream mode", function()
    -- like the real API: :streamRawPredict answers SSE, :rawPredict one JSON object
    srv = mock.start(function(req, res)
      if req.path:find(":streamRawPredict$") then
        res.stream(200, {
          mock.sse({ choices = { { index = 0, delta = { content = "x + " } } } }),
          mock.sse({ choices = { { index = 0, delta = { content = "1" }, finish_reason = "stop" } } }),
          mock.sse("[DONE]"),
        })
      elseif req.path:find(":rawPredict$") then
        res.json(200, { choices = { { index = 0, message = { content = "x + 1" } } } })
      else
        res.json(404, { error = { code = 404, message = "unexpected " .. req.target, status = "NOT_FOUND" } })
      end
    end)
    local models = srv.url .. "/v1/projects/p1/locations/europe-west4/publishers/mistralai/models"
    setup({
      full = {
        kind = "fim",
        service = "vertex",
        url = models .. "/codestral-2@001:rawPredict",
        model = "codestral-2@001",
        api_key = api_key,
      },
      base = { kind = "fim", service = "vertex", url = models .. "/", model = "codestral-2", api_key = api_key },
    })
    for _, name in ipairs({ "full", "base" }) do
      for _, stream in ipairs({ true, false }) do
        local out = wait_done(function(done)
          ai.complete_fim({ provider = name, prompt = "a = ", suffix = "\n", stream = stream, on_done = done })
        end)
        local label = ("%s, stream = %s"):format(name, tostring(stream))
        assert.is_nil(out.err and out.err.message, label)
        assert.are.same({ "x + 1" }, out.value, label)
      end
    end
    local req = srv.requests[1]
    assert.equal(
      "/v1/projects/p1/locations/europe-west4/publishers/mistralai/models/codestral-2@001:streamRawPredict",
      req.path
    )
    assert.equal("sekret", req.headers["x-goog-api-key"])
    assert.is_nil(req.headers.authorization)
    local body = vim.json.decode(req.body)
    assert.equal("codestral-2", body.model) -- never the @version
    assert.equal("a = ", body.prompt)
    assert.equal("\n", body.suffix)
    assert.is_true(body.stream)
    assert.is_false(vim.json.decode(srv.requests[2].body).stream)
    assert.equal(
      "/v1/projects/p1/locations/europe-west4/publishers/mistralai/models/codestral-2:rawPredict",
      srv.requests[4].path
    )
  end)

  it("vertex: OAuth token as Bearer, Google error messages, an url without a project is a config error", function()
    srv = mock.start(function(_, res)
      res.json(403, { { error = { code = 403, message = "Permission denied", status = "PERMISSION_DENIED" } } })
    end)
    vim.uv.os_setenv("TEST_VERTEX_TOKEN", "ya29.token")
    setup({
      chat = {
        kind = "chat",
        service = "vertex",
        url = srv.url,
        model = "mistral-small",
        api_key = "TEST_VERTEX_TOKEN",
      },
      noproj = {
        kind = "fim",
        service = "vertex",
        url = srv.url .. "/v1/projects//locations/europe-west4/publishers/mistralai/models/codestral-2:rawPredict",
        model = "codestral-2",
        api_key = api_key,
      },
    })
    local out = wait_done(function(done)
      ai.chat({ provider = "chat", messages = { { role = "user", content = "q" } }, on_done = done })
    end)
    assert.equal("http", out.err.kind)
    assert.matches("HTTP 403: Permission denied", out.err.message)
    local req = srv.requests[1]
    assert.equal("/mistral-small:rawPredict", req.path)
    assert.equal("Bearer ya29.token", req.headers.authorization)
    assert.is_nil(req.headers["x-goog-api-key"])
    assert.equal("q", vim.json.decode(req.body).messages[1].content)
    out = wait_done(function(done)
      ai.complete_fim({ provider = "noproj", prompt = "p", suffix = "s", on_done = done })
    end)
    assert.equal("config", out.err.kind)
    assert.matches("no project id", out.err.message)
    assert.equal(1, #srv.requests)
  end)

  it("chat-FIM: a chat provider serves complete_fim with <END>-separated alternatives", function()
    srv = mock.start(function(_, res)
      res.stream(200, {
        mock.sse({ choices = { { delta = { content = "radius ** 2\n<E" } } } }),
        mock.sse({ choices = { { delta = { content = "ND>\nr * r" } } } }),
        mock.sse("[DONE]"),
      })
    end)
    setup({ oc = { kind = "chat", service = "openrouter", url = srv.url, model = "m", api_key = api_key } })
    local shown = {}
    local out = wait_done(function(done)
      ai.complete_fim({
        provider = "oc",
        prompt = "return math.pi * ",
        suffix = "\n",
        n = 2,
        filetype = "python",
        on_chunk = function(_, text)
          shown[#shown + 1] = text
        end,
        on_done = done,
      })
    end)
    assert.are.same({ "radius ** 2", "r * r" }, out.value)
    assert.are.same({ "radius ** 2" }, shown)
    local body = vim.json.decode(srv.requests[1].body)
    assert.equal("system", body.messages[1].role)
    assert.matches("up to 2 different alternatives", body.messages[1].content)
    local last = body.messages[#body.messages].content
    assert.matches("Language: python", last)
    assert.matches("return math%.pi %* </before_cursor>", last)
  end)

  it("errors: unknown provider, missing key (never throws), HTTP error message enrichment", function()
    srv = mock.start(function(_, res)
      res.json(401, { message = "Unauthorized: bad key" })
    end)
    vim.uv.os_unsetenv("MISTRAL_API_KEY")
    setup({
      cs = { kind = "fim", service = "mistral", url = srv.url, model = "m", api_key = api_key },
      nokey = { kind = "fim", service = "mistral", url = srv.url, model = "m" },
    })
    local out = wait_done(function(done)
      ai.complete_fim({ provider = "nope", prompt = "", suffix = "", on_done = done })
    end)
    assert.equal("config", out.err.kind)
    out = wait_done(function(done)
      ai.complete_fim({ provider = "nokey", prompt = "", suffix = "", on_done = done })
    end)
    assert.equal("config", out.err.kind)
    assert.matches("MISTRAL_API_KEY is not set", out.err.message)
    assert.equal(0, #srv.requests)
    out = wait_done(function(done)
      ai.complete_fim({ provider = "cs", prompt = "", suffix = "", on_done = done })
    end)
    assert.equal("http", out.err.kind)
    assert.equal(401, out.err.code)
    assert.matches("HTTP 401: Unauthorized: bad key", out.err.message)
  end)

  it("cancel via the returned handle", function()
    srv = mock.start(function(_, res)
      res.hang()
    end)
    setup({ cs = { kind = "fim", service = "mistral", url = srv.url, model = "m", api_key = api_key } })
    local out = wait_done(function(done)
      local handle = ai.complete_fim({ provider = "cs", prompt = "", suffix = "", on_done = done })
      vim.defer_fn(function()
        handle:cancel()
      end, 50)
    end)
    assert.equal("cancelled", out.err.kind)
  end)

  it("schema validates the new provider fields", function()
    require("slop.config").setup({
      ai = { providers = { x = { kind = "fim", url = "u", model = "m", fim_template = "nope", params = 1 } } },
    })
    local errs = table.concat(require("slop.config").errors("ai"), "\n")
    assert.matches("ai%.providers%.x%.fim_template", errs)
    assert.matches("ai%.providers%.x%.params", errs)
  end)

  it("providers() lists names, optionally by kind", function()
    setup({ native = { kind = "fim", service = "ollama", model = "local", url = "http://localhost", api_key = false } })
    assert.are.same({ "native" }, ai.providers())
    assert.are.same({ "native" }, ai.providers("fim"))
    assert.are.same({}, ai.providers("chat"))
  end)

  it("has no named providers or agents on a fresh install and refuses unconfigured requests", function()
    setup({})
    assert.same({}, ai.providers())
    assert.is_nil(ai.provider("chat"))
    assert.is_nil(ai.provider("fim"))
    for _, name in ipairs({ "vibe", "opencode", "claude" }) do
      assert.is_nil(ai.agent(name))
    end
    for _, method in ipairs({ "chat", "complete_fim" }) do
      local result = wait_done(function(done)
        ai[method]({ prompt = "hello", suffix = "", messages = {}, on_done = done })
      end)
      assert.equal("config", result.err.kind)
      assert.matches(":Slop health", result.err.message)
      assert.is_nil(result.value)
    end
  end)

  it("uses an explicitly chosen chat model for both chat and completion", function()
    srv = mock.start(function(_, res)
      res.json(200, { choices = { { message = { content = "answer" }, finish_reason = "stop" } } })
    end)
    local p = { kind = "chat", service = "mistral", url = srv.url, model = "test-chat", api_key = false }
    setup({ chat = p, fim = p })
    local text = wait_done(function(done)
      ai.chat({ provider = "chat", messages = { { role = "user", content = "question" } }, on_done = done })
    end)
    assert.equal("answer", text.value)
    local items = wait_done(function(done)
      ai.complete_fim({ provider = "fim", prompt = "a = ", suffix = ";", stream = false, on_done = done })
    end)
    assert.same({ "answer" }, items.value)
    local body = vim.json.decode(srv.requests[2].body)
    assert.equal("test-chat", body.model)
    assert.matches("a = </before_cursor>", body.messages[#body.messages].content)
    assert.matches("<after_cursor>;", body.messages[#body.messages].content)
  end)

  it("preserves native request bodies for existing named fim URL overrides", function()
    srv = mock.start(function(_, res)
      res.json(200, { choices = { { text = "value" } } })
    end)
    setup({ fim = { service = "ollama", model = "old-local", url = srv.url, api_key = false } })
    local out = wait_done(function(done)
      ai.complete_fim({ provider = "fim", prompt = "a = ", suffix = ";", stream = false, on_done = done })
    end)
    assert.is_nil(out.err)
    assert.same({ "value" }, out.value)
    local body = vim.json.decode(srv.requests[1].body)
    assert.equal("a = ", body.prompt)
    assert.equal(";", body.suffix)
    assert.is_nil(body.messages)
  end)

  it("rejects partial chat responses for both JSON and SSE, including a separate final event", function()
    local body, chunks
    srv = mock.start(function(_, res)
      if chunks then
        res.stream(200, chunks)
      else
        res.json(200, body)
      end
    end)
    setup({})
    for _, case in ipairs({
      { "openai", { choices = { { message = { content = "partial" }, finish_reason = "length" } } } },
      { "mistral", { choices = { { text = "partial", finish_reason = "length" } } } },
      { "gemini", { candidates = { { content = { parts = { { text = "x" } } }, finishReason = "MAX_TOKENS" } } } },
      { "anthropic", { content = { { type = "text", text = "partial" } }, stop_reason = "max_tokens" } },
      {
        "anthropic",
        { content = { { type = "text", text = "partial" } }, stop_reason = "model_context_window_exceeded" },
        "truncated",
        "context window",
      },
      { "openai", { choices = { { text = "partial", finish_reason = "content_filter" } } }, "incomplete" },
      { "openai", { choices = { { message = { content = "partial", refusal = "refused" } } } }, "incomplete" },
      { "openai", { choices = { { text = "partial", finish_reason = "unknown" } } }, "incomplete" },
      { "anthropic", { content = { { type = "text", text = "partial" } }, stop_reason = "refusal" }, "incomplete" },
      {
        "gemini",
        { candidates = { { content = { parts = { { text = "x" } } }, finishReason = "SAFETY" } } },
        "incomplete",
      },
    }) do
      local p = { kind = "chat", service = case[1], url = srv.url, model = "test", api_key = false }
      for _, stream in ipairs({ false, true }) do
        body, chunks = case[2], nil
        if stream and case[1] == "anthropic" then
          chunks = {
            mock.sse({ type = "content_block_delta", delta = { text = "partial" } }),
            mock.sse({ type = "message_delta", delta = { stop_reason = body.stop_reason } }),
            mock.sse({ type = "message_stop" }),
          }
        elseif stream then
          chunks = { mock.sse(body), mock.sse("[DONE]") }
        end
        local out = wait_done(function(done)
          ai.chat({ messages = {}, provider = p, stream = stream, on_done = done, source = "edit" })
        end)
        assert.is_nil(out.value)
        assert.equal(case[3] or "truncated", out.err and out.err.kind, case[1] .. " stream=" .. tostring(stream))
        assert.matches(case[4] or (case[3] and "complete answer" or "max_tokens"), out.err.message)
        if case[4] then
          assert.equal("partial", out.err.partial)
        end
      end
    end
  end)

  it("allows Ask to display a truncated JSON answer, but never a filtered one", function()
    local reason = "length"
    srv = mock.start(function(_, res)
      res.json(200, { choices = { { message = { content = "partial" }, finish_reason = reason } } })
    end)
    setup({ ask = { kind = "chat", service = "openai", url = srv.url, model = "test", api_key = false } })
    local function request(done)
      ai.chat({ messages = {}, provider = "ask", stream = false, source = "ask", on_done = done })
    end
    local partial = wait_done(request)
    assert.equal("truncated", partial.err.kind)
    assert.equal("partial", partial.value)
    reason = "content_filter"
    local filtered = wait_done(request)
    assert.equal("incomplete", filtered.err.kind)
    assert.is_nil(filtered.value)
  end)

  it("ignores an empty interim finish reason but honors the final status", function()
    local final = "stop"
    srv = mock.start(function(_, res)
      res.stream(200, {
        mock.sse({ choices = { { delta = { content = "answer" }, finish_reason = "" } } }),
        mock.sse({ choices = { { delta = {}, finish_reason = final } } }),
        mock.sse("[DONE]"),
      })
    end)
    setup({ streamed = { kind = "chat", service = "openai", url = srv.url, model = "test", api_key = false } })
    local function request(done)
      ai.chat({ messages = {}, provider = "streamed", stream = true, source = "commit", on_done = done })
    end
    local ok = wait_done(request)
    assert.is_nil(ok.err)
    assert.equal("answer", ok.value)
    final = "content_filter"
    local rejected = wait_done(request)
    assert.is_nil(rejected.value)
    assert.equal("incomplete", rejected.err.kind)
  end)

  it("cancels the request identified by the AI event and preserves its native progress id", function()
    setup({})
    local seen, done, calls = {}, nil, 0
    for _, event in ipairs({ "RequestStarted", "RequestFinished" }) do
      require("slop.core.events").on("ai", event, function(data)
        seen[#seen + 1] = data
      end)
    end
    ai.dispatch("chat", { source = "doc", progress_id = "spinner-test" }, "mock", "model", function(_, _, err)
      done = err.kind
    end, function(finish)
      return {
        cancel = function()
          calls = calls + 1
          finish(nil, nil, { kind = "cancelled" })
        end,
      }
    end)
    assert.is_false(ai.cancel(-1))
    assert.is_true(ai.cancel(seen[1].id))
    assert.is_false(ai.cancel(seen[1].id))
    assert.equal(1, calls)
    assert.equal("cancelled", done)
    assert.equal("spinner-test", seen[1].progress_id)
    assert.equal("spinner-test", seen[2].progress_id)
  end)

  it("chat_fim.parse handles fences and separators", function()
    local cf = require("slop.services.ai.chat_fim")
    assert.are.same({ "a", "b\nc" }, cf.parse("```lua\na\n```\n<END>\nb\nc\n"))
    assert.are.same({}, cf.parse("  \n"))
    assert.equal("x", cf.first_partial("x\n<EN"))
  end)
  it("reasoning models: content chunks keep only the text (non-streamed and streamed)", function()
    local oa = require("slop.services.ai.providers.openai")
    local body = {
      choices = {
        {
          message = {
            role = "assistant",
            content = {
              { type = "thinking", thinking = { { type = "text", text = "hmm" } }, closed = true },
              { type = "text", text = "feat: " },
              { type = "text", text = "add x" },
            },
          },
        },
      },
    }
    assert.equal("feat: add x", oa.parse_chat(body))
    assert.equal("", oa.parse_chat({ choices = { { message = { content = { { type = "thinking" } } } } } }))
    local think = vim.json.encode({
      choices = { { delta = { content = { { type = "thinking", thinking = { { type = "text", text = "x" } } } } } } },
    })
    assert.is_nil((oa.delta({ data = think })))
    local text = vim.json.encode({ choices = { { delta = { content = { { type = "text", text = "OK" } } } } } })
    assert.equal("OK", (oa.delta({ data = text })))
    assert.equal("OK", (oa.delta({ data = vim.json.encode({ choices = { { delta = { content = "OK" } } } }) })))
  end)

  it(
    "openai: max_completion_tokens, no temperature/stop (reasoning models reject them); compatible services keep all",
    function()
      srv = mock.start(function(_, res)
        res.json(200, { choices = { { message = { content = "ok" } } } })
      end)
      setup({
        oa = { kind = "chat", service = "openai", url = srv.url, model = "o3", api_key = api_key },
        orr = { kind = "chat", service = "openrouter", url = srv.url, model = "x", api_key = api_key },
      })
      for _, name in ipairs({ "oa", "orr" }) do
        wait_done(function(done)
          ai.chat({
            provider = name,
            max_tokens = 100,
            temperature = 0.3,
            stop = { "END" },
            messages = { { role = "user", content = "hi" } },
            on_done = done,
          })
        end)
      end
      local oa, orr = vim.json.decode(srv.requests[1].body), vim.json.decode(srv.requests[2].body)
      assert.equal(100, oa.max_completion_tokens)
      assert.is_nil(oa.max_tokens)
      assert.is_nil(oa.temperature)
      assert.is_nil(oa.stop)
      assert.equal(100, orr.max_tokens)
      assert.is_nil(orr.max_completion_tokens)
      assert.equal(0.3, orr.temperature)
      assert.are.same({ "END" }, orr.stop)
    end
  )

  it("params: a vim.NIL value removes the field from the request body (also nested)", function()
    srv = mock.start(function(_, res)
      res.json(200, { candidates = { { content = { parts = { { text = "ok" } } } } } })
    end)
    setup({
      oa = {
        kind = "chat",
        service = "openai",
        url = srv.url,
        model = "o3",
        api_key = api_key,
        params = { temperature = vim.NIL, reasoning_effort = "low" },
      },
      gm = {
        kind = "chat",
        service = "gemini",
        url = srv.url,
        model = "g",
        api_key = api_key,
        params = { generationConfig = { temperature = vim.NIL } },
      },
    })
    for _, name in ipairs({ "oa", "gm" }) do
      wait_done(function(done)
        ai.chat({
          provider = name,
          temperature = 0.4,
          stream = false,
          messages = { { role = "user", content = "hi" } },
          on_done = done,
        })
      end)
    end
    local oa, gm = vim.json.decode(srv.requests[1].body), vim.json.decode(srv.requests[2].body)
    assert.is_nil(oa.temperature)
    assert.equal("low", oa.reasoning_effort)
    assert.is_nil((gm.generationConfig or {}).temperature) -- emptied by the removal: left out, not sent as []
    assert.equal("hi", gm.contents[1].parts[1].text)
  end)

  it("a request that cannot be built never throws: on_done once with a config error, events paired", function()
    setup({ nourl = { kind = "chat", service = "openai", model = "m", api_key = false } })
    local seen = {}
    for _, ev in ipairs({ "RequestStarted", "RequestFinished" }) do
      require("slop.core.events").on("ai", ev, function(d)
        seen[#seen + 1] = ev .. "#" .. d.id
      end)
    end
    local out = wait_done(function(done)
      local ok, err =
        pcall(ai.chat, { provider = "nourl", messages = { { role = "user", content = "x" } }, on_done = done })
      assert(ok, err)
    end)
    assert.equal("config", out.err.kind)
    assert.matches("invalid request", out.err.message)
    assert.are.same({ "RequestStarted#1", "RequestFinished#1" }, seen)
  end)

  it("gemini: a full method url follows the request's stream mode", function()
    -- like the real API: :streamGenerateContent?alt=sse answers SSE, :generateContent one JSON object
    srv = mock.start(function(req, res)
      local cand = { candidates = { { content = { parts = { { text = "Go" } } }, finishReason = "STOP" } } }
      if req.path:find(":streamGenerateContent$") and req.query:find("alt=sse", 1, true) then
        res.stream(200, { mock.sse(cand) })
      elseif req.path:find(":generateContent$") and not req.query:find("alt=sse", 1, true) then
        res.json(200, cand)
      else
        res.json(400, { error = { message = "unexpected " .. req.target } })
      end
    end)
    local base = srv.url .. "/v1beta/models/gemini-x"
    setup({
      gen = {
        kind = "chat",
        service = "gemini",
        url = base .. ":generateContent",
        model = "gemini-x",
        api_key = api_key,
      },
      sse = {
        kind = "chat",
        service = "gemini",
        url = base .. ":streamGenerateContent?alt=sse",
        model = "gemini-x",
        api_key = api_key,
      },
    })
    for _, name in ipairs({ "gen", "sse" }) do
      for _, stream in ipairs({ true, false }) do
        local out = wait_done(function(done)
          ai.chat({ provider = name, stream = stream, messages = { { role = "user", content = "q" } }, on_done = done })
        end)
        local label = ("%s, stream = %s"):format(name, tostring(stream))
        assert.is_nil(out.err and out.err.message, label)
        assert.equal("Go", out.value, label)
      end
    end
  end)

  it("params: removals never change the provider config and never leave an empty object ([]) behind", function()
    srv = mock.start(function(_, res)
      res.json(200, { candidates = { { content = { parts = { { text = "ok" } } } } } })
    end)
    setup({
      gm = {
        kind = "chat",
        service = "gemini",
        url = srv.url,
        model = "g",
        api_key = api_key,
        params = { generationConfig = { temperature = vim.NIL } },
      },
    })
    -- 1st: no generation settings at all (generationConfig comes from params alone); 2nd: temperature only
    for _, temperature in ipairs({ false, 0.4 }) do
      wait_done(function(done)
        ai.chat({
          provider = "gm",
          temperature = temperature or nil,
          stream = false,
          messages = { { role = "user", content = "hi" } },
          on_done = done,
        })
      end)
    end
    assert.equal(vim.NIL, ai.provider("gm").params.generationConfig.temperature)
    for i, req in ipairs(srv.requests) do
      assert.is_nil(req.body:find('"temperature"', 1, true), "request " .. i .. ": " .. req.body)
      assert.is_nil(req.body:find("[]", 1, true), "request " .. i .. ": " .. req.body)
    end
  end)

  it("a response of an unexpected shape fails the request: on_done once, with an error", function()
    srv = mock.start(function(_, res)
      -- e.g. a provider pointed at another server's endpoint (llama.cpp /completion answers {content = "..."})
      res.json(200, { content = "plain", choices = 5, candidates = { { content = { parts = "x" } } } })
    end)
    setup({
      cl = { kind = "chat", service = "anthropic", url = srv.url, model = "c", api_key = api_key },
      oa = { kind = "chat", service = "openai", url = srv.url, model = "o", api_key = api_key },
      fim = { kind = "fim", service = "ollama", url = srv.url, model = "q", api_key = false },
      gm = { kind = "chat", service = "gemini", url = srv.url, model = "g", api_key = api_key },
    })
    for _, name in ipairs({ "cl", "oa", "fim", "gm" }) do
      local out = wait_done(function(done)
        local req = { provider = name, stream = false, on_done = done }
        if name == "fim" then
          req.prompt, req.suffix = "p", "s"
          ai.complete_fim(req)
        else
          req.messages = { { role = "user", content = "q" } }
          ai.chat(req)
        end
      end)
      assert.equal("decode", out.err and out.err.kind, name)
    end
  end)

  it("a provider function that fails (fim_template, chat_fim) is a config error, never thrown at the caller", function()
    setup({
      tpl = {
        kind = "fim",
        service = "ollama",
        url = "http://127.0.0.1:9/v1/completions",
        model = "m",
        api_key = false,
        fim_template = function()
          error("template boom")
        end,
      },
      shots = {
        kind = "chat",
        service = "openrouter",
        url = "http://127.0.0.1:9/v1/chat/completions",
        model = "m",
        api_key = false,
        chat_fim = {
          few_shots = function()
            error("few_shots boom")
          end,
        },
      },
    })
    local seen = {}
    for _, ev in ipairs({ "RequestStarted", "RequestFinished" }) do
      require("slop.core.events").on("ai", ev, function()
        seen[#seen + 1] = ev
      end)
    end
    for _, name in ipairs({ "tpl", "shots" }) do
      local out = wait_done(function(done)
        local ok, err = pcall(ai.complete_fim, { provider = name, prompt = "p", suffix = "s", on_done = done })
        assert(ok, err)
      end)
      assert.equal("config", out.err.kind, name)
      assert.matches("boom", out.err.message)
    end
    assert.equal(0, #seen) -- like every other request that cannot be built: no events
  end)

  it("chat-FIM: inline <think> reasoning is dropped; a streaming fence never freezes the live preview", function()
    local cf = require("slop.services.ai.chat_fim")
    assert.are.same(
      { "radius ** 2", "r * r" },
      cf.parse("<think>\nThe area: radius squared.\n</think>\n\nradius ** 2\n<END>\nr * r")
    )
    assert.are.same({ "    return 1" }, cf.parse("<think>x</think>\n    return 1"))
    assert.equal("", cf.first_partial("<think>\nstill thinking"))
    assert.equal("x = 1", cf.first_partial("<think>a</think>\nx = 1"))
    assert.equal("", cf.first_partial("``"))
    assert.equal("", cf.first_partial("```lu"))
    assert.equal("foo", cf.first_partial("```lua\nfoo"))
    assert.equal("foo", cf.first_partial("```lua\nfoo\n``"))

    local chunks = { "``", "`lua", "\n", "radius", " ** 2", "\n```" }
    srv = mock.start(function(_, res)
      res.stream(
        200,
        vim.tbl_map(function(t)
          return mock.sse({ choices = { { delta = { content = t } } } })
        end, chunks)
      )
    end)
    setup({ oc = { kind = "chat", service = "openrouter", url = srv.url, model = "m", api_key = api_key } })
    local shown = {}
    local out = wait_done(function(done)
      ai.complete_fim({
        provider = "oc",
        prompt = "return math.pi * ",
        suffix = "\n",
        on_chunk = function(_, t)
          shown[#shown + 1] = t
        end,
        on_done = done,
      })
    end)
    assert.are.same({ "radius ** 2" }, out.value)
    assert.equal("radius ** 2", shown[#shown])
    for _, t in ipairs(shown) do
      assert.is_nil(t:find("`", 1, true), t)
    end
  end)

  --- One request to `name` (FIM or chat by the provider's kind); streamed when `stream`.
  local function ask(name, stream)
    return wait_done(function(done)
      local req = { provider = name, stream = stream, timeout = 3000, on_done = done }
      req.on_chunk = stream and function() end or nil
      if ai.provider(name).kind == "fim" then
        req.prompt, req.suffix = "local x = ", "\n"
        ai.complete_fim(req)
      else
        req.messages = { { role = "user", content = "q" } }
        ai.chat(req)
      end
    end)
  end

  it("an answer that is no answer is an error, streamed or not: redirect, error body with status 200", function()
    local handler
    srv = mock.start(function(req, res)
      handler(req, res)
    end)
    setup({
      fim = { kind = "fim", service = "ollama", url = srv.url .. "/v1/completions/", model = "m", api_key = false },
      chat = { kind = "chat", service = "openrouter", url = srv.url, model = "m", api_key = false },
    })
    -- a redirect is not followed (the key headers would go where it points) and must not pass as an empty success
    handler = function(_, res)
      res.send(307, "", { Location = "/v1/completions?token=tok-SECRET" })
    end
    for _, name in ipairs({ "fim", "chat" }) do
      for _, stream in ipairs({ true, false }) do
        local out = ask(name, stream)
        local label = ("%s, stream = %s"):format(name, tostring(stream))
        assert.is_nil(out.value, label)
        assert.equal("http", out.err.kind, label)
        assert.equal(307, out.err.code, label)
        assert.matches("redirects to /v1/completions ", out.err.message)
        assert.falsy(out.err.message:find("tok-SECRET", 1, true), "the query of a Location is not shown")
      end
    end
    handler = function(_, res)
      res.json(200, { error = { message = "model 'm' not found" } })
    end
    for _, name in ipairs({ "fim", "chat" }) do
      for _, stream in ipairs({ true, false }) do
        local out = ask(name, stream)
        assert.is_nil(out.value)
        assert.equal("http", out.err.kind)
        assert.matches("model 'm' not found", out.err.message)
      end
    end
  end)

  it("a streamed request answered without any event: a JSON answer is used, anything else is an error", function()
    local handler
    srv = mock.start(function(req, res)
      handler(req, res)
    end)
    setup({
      fim = { kind = "fim", service = "ollama", url = srv.url, model = "m", api_key = false },
      chat = { kind = "chat", service = "openrouter", url = srv.url, model = "m", api_key = false },
    })
    -- a server that ignores `stream`
    handler = function(_, res)
      res.json(200, { choices = { { text = "42", message = { content = "42" } } } })
    end
    assert.are.same({ "42" }, ask("fim", true).value)
    assert.equal("42", ask("chat", true).value)
    local bodies = {
      { "<html><body>Sign in to the network</body></html>", { ["Content-Type"] = "text/html" }, "text/html" },
      { "", nil, "0 bytes" },
      { '{"choices":[]}', { ["Content-Type"] = "application/json" }, "no event stream" },
    }
    for _, b in ipairs(bodies) do
      handler = function(_, res)
        res.send(200, b[1], b[2])
      end
      for _, name in ipairs({ "fim", "chat" }) do
        local out = ask(name, true)
        assert.is_nil(out.value, b[1])
        assert.equal("decode", out.err and out.err.kind, b[1])
        assert.truthy(out.err.message:find(b[3], 1, true), out.err.message)
      end
    end
  end)

  it("an error in the middle of a stream is an error in every shape, never the text so far", function()
    local chunks
    srv = mock.start(function(_, res)
      res.stream(200, chunks)
    end)
    local function p(service, kind)
      return { kind = kind, service = service, url = srv.url .. "/v1/x", model = "m", api_key = false }
    end
    setup({
      openai = p("openrouter", "chat"),
      mistral = p("mistral", "fim"),
      gemini = p("gemini", "chat"),
      llamacpp = p("llamacpp", "fim"),
      anthropic = p("anthropic", "chat"),
    })
    local text = mock.sse({ choices = { { index = 0, delta = { content = "local x" } } } })
    local cases = {
      { "openai", { text, mock.sse({ error = { code = 502, type = "upstream_error" } }) }, "upstream_error" },
      { "openai", { text, 'event: error\ndata: {"message":"rate limited","code":429}\n\n' }, "rate limited" },
      { "openai", { text, "event: error\ndata: upstream timed out\n\n" }, "upstream timed out" },
      -- the body shape of mistral's HTTP errors (also FastChat, older vLLM)
      { "mistral", { text, mock.sse({ object = "error", message = "capacity exceeded", code = "3505" }) }, "capacity" },
      { "mistral", { mock.sse({ error = true }) }, "error" },
      { "gemini", { mock.sse({ error = { code = 500, status = "INTERNAL" } }) }, "INTERNAL" },
      { "llamacpp", { mock.sse({ content = "ab" }), mock.sse({ error = { code = 500 } }) }, "500" },
      { "anthropic", { 'event: error\ndata: {"type":"error","error":{"type":"overloaded_error"}}\n\n' }, "overloaded" },
    }
    for i, c in ipairs(cases) do
      chunks = c[2]
      local out = ask(c[1], true)
      assert.is_nil(out.value, "case " .. i)
      assert.equal("http", out.err and out.err.kind, "case " .. i)
      assert.truthy(out.err.message:find(c[3], 1, true), out.err.message)
    end
    -- no error: a chunk that says `"error": null` (or false) beside its text
    chunks = { 'data: {"error":null,"choices":[{"delta":{"content":"ok"}}]}\n\n', mock.sse("[DONE]") }
    assert.equal("ok", ask("openai", true).value)
  end)

  it("a transform that returns something that is no request is a config error, never thrown at the caller", function()
    local function p(transform)
      local url = "http://127.0.0.1:9/"
      return { kind = "chat", service = "openrouter", url = url, model = "m", api_key = false, transform = transform }
    end
    setup({
      returns_true = p(function(r)
        r.body.x = 1
        return true
      end),
      returns_url = p(function(r)
        return r.url
      end),
    })
    for _, name in ipairs({ "returns_true", "returns_url" }) do
      local out = wait_done(function(done)
        local messages = { { role = "user", content = "x" } }
        local ok, err = pcall(ai.chat, { provider = name, messages = messages, on_done = done })
        assert(ok, err)
      end)
      assert.equal("config", out.err.kind)
      assert.matches("transform returned a %a+, not a request", out.err.message)
    end
  end)

  it("a key read from a command arrives as the key: no line end in the header, a whole entry is refused", function()
    srv = mock.start(function(_, res)
      res.json(200, { choices = { { message = { content = "ok" } } } })
    end)
    vim.uv.os_setenv("KEY_CRLF", "sk-from-a-crlf-file\r")
    local function p(service, key)
      return { kind = "chat", service = service, url = srv.url, model = "m", api_key = key }
    end
    local one_line = function()
      return "sk-one-line\n" -- vim.fn.system({ "pass", "show", "x" })
    end
    setup({
      bearer = p("openrouter", one_line),
      anthropic = p("anthropic", one_line),
      gemini = p("gemini", one_line),
      crlf = p("openrouter", "KEY_CRLF"),
      entry = p("openrouter", function()
        return "sk-first-line\nlogin: bob\notpauth://totp/x?secret=JBSWY3DP\n"
      end),
    })
    local function header(name)
      local n = #srv.requests
      local out = wait_done(function(done)
        ai.chat({ provider = name, stream = false, messages = { { role = "user", content = "hi" } }, on_done = done })
      end)
      local headers = #srv.requests > n and srv.requests[#srv.requests].headers or {}
      return headers.authorization or headers["x-api-key"] or headers["x-goog-api-key"], out
    end
    assert.equal("Bearer sk-one-line", (header("bearer")))
    assert.equal("sk-one-line", (header("anthropic")))
    assert.equal("sk-one-line", (header("gemini")))
    assert.equal("Bearer sk-from-a-crlf-file", (header("crlf")))
    local sent, out = header("entry")
    assert.is_nil(sent, "nothing of a multi-line value is sent")
    assert.equal("config", out.err.kind)
    assert.matches("more than a key", out.err.message)
    assert.falsy(out.err.message:find("JBSWY3DP", 1, true) or out.err.message:find("sk-first", 1, true))
  end)

  it("gemini: the query of a models base url stays the query of the method url", function()
    local g = require("slop.services.ai.providers.gemini")
    local p = { url = "https://g.test/v1beta/models/?key=K&alt=json", model = "gemini-x" }
    assert.equal("https://g.test/v1beta/models/gemini-x:streamGenerateContent?alt=sse&key=K", g.endpoint(p, true))
    assert.equal("https://g.test/v1beta/models/gemini-x:generateContent?key=K", g.endpoint(p, false))
  end)

  it("chat-FIM: parsing takes linear time in a run of white space; CRLF never shows in the preview", function()
    local cf = require("slop.services.ai.chat_fim")
    local run = string.rep(" \n", 40000) -- (the old patterns needed seconds for a tenth of this)
    local t0 = vim.uv.hrtime()
    local items = cf.parse("foo(" .. run .. ")" .. run .. "<END>\nbar" .. run)
    local first = cf.first_partial("foo(" .. run .. ")" .. run .. "<EN")
    assert.truthy((vim.uv.hrtime() - t0) / 1e6 < 1000, "parse / first_partial are quadratic again")
    -- (is_true, not equal: a failure would print 80000 characters)
    assert.is_true(#items == 2 and items[1] == "foo(" .. run .. ")" and items[2] == "bar")
    assert.is_true(first == "foo(" .. run .. ") ", "up to the first line break of the white space at the end")
    assert.are.same({ "a  b", "  c" }, cf.parse("a  b  \n\n<END>\n  c\n \n"))
    assert.equal("a\nb", cf.first_partial("a\r\nb\r"))
    assert.equal("a", cf.first_partial("a\r\n<END>\r\nb"))
    assert.equal("x\n  y ", cf.first_partial("x\n  y \n \n<E"))
  end)
end)
