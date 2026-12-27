local h = require("helpers")
local agent = require("services.ai.acp.mock")
local http = require("services.ai.mock_server")

describe("services.ai.usage", function()
  local usage
  before_each(function()
    h.reset()
    usage = require("slop.services.ai.usage")
  end)

  it("reads the counts of every dialect: cached tokens are input, thinking is output", function()
    -- openai
    assert.same(
      { input = 100, output = 40, cached = 60 },
      usage.read({
        usage = {
          prompt_tokens = 100,
          completion_tokens = 40,
          total_tokens = 140,
          prompt_tokens_details = { cached_tokens = 60 },
          completion_tokens_details = { reasoning_tokens = 30 },
        },
      })
    )
    -- openrouter names the price
    assert.same(
      { input = 10, output = 5, cost = 0.00042, currency = "USD" },
      usage.read({ usage = { prompt_tokens = 10, completion_tokens = 5, total_tokens = 15, cost = 0.00042 } })
    )
    -- deepseek
    assert.same(
      { input = 10, output = 5, cached = 8 },
      usage.read({ usage = { prompt_tokens = 10, completion_tokens = 5, prompt_cache_hit_tokens = 8 } })
    )
    -- thinking that only shows in the total
    assert.same(
      { input = 10, output = 35 },
      usage.read({ usage = { prompt_tokens = 10, completion_tokens = 5, total_tokens = 45 } })
    )
    -- anthropic: cached tokens beside input_tokens
    assert.same(
      { input = 1110, output = 7, cached = 1000 },
      usage.read({
        usage = {
          input_tokens = 10,
          cache_read_input_tokens = 1000,
          cache_creation_input_tokens = 100,
          output_tokens = 7,
        },
      })
    )
    -- gemini
    assert.same(
      { input = 12, output = 9, cached = 4 },
      usage.read({
        usageMetadata = {
          promptTokenCount = 10,
          toolUsePromptTokenCount = 2,
          candidatesTokenCount = 4,
          thoughtsTokenCount = 5,
          cachedContentTokenCount = 4,
          totalTokenCount = 21,
        },
      })
    )
    -- llama.cpp /infill
    assert.same({ input = 300, output = 20 }, usage.read({ tokens_evaluated = 300, tokens_predicted = 20 }))
  end)

  it("ignores answers without counts and values that are none", function()
    for _, body in ipairs({
      {},
      { usage = vim.NIL },
      { usage = "12" },
      { usage = {} },
      { usage = { prompt_tokens = "12", completion_tokens = -1 } },
      { usage = { prompt_tokens = math.huge } },
      { message = "an error" },
      { message = { content = "text" } },
    }) do
      assert.is_nil(usage.read(body), vim.inspect(body))
    end
    assert.is_nil(usage.read(nil))
    assert.is_nil(usage.read("text"))
  end)

  it("finds them in stream events without decoding the others", function()
    local decode, decoded = vim.json.decode, 0
    vim.json.decode = function(...)
      decoded = decoded + 1
      return decode(...)
    end
    local function event(data)
      return usage.event({ data = data })
    end
    assert.is_nil(event('{"choices":[{"delta":{"content":"a"}}],"usage":null}'))
    assert.is_nil(event([[{"choices":[{"delta":{"content":"\"usage\":{\"prompt_tokens\":9}"}}]}]]))
    assert.is_nil(event("[DONE]"))
    assert.is_nil(event('{"content":"a","stop":false,"tokens_evaluated":5,"tokens_predicted":1}'))
    assert.equal(0, decoded)
    local got = event('{"choices":[],"usage": {"prompt_tokens":3,"completion_tokens":2}}')
    local start = event('{"type":"message_start","message":{"usage":{"input_tokens":4,"output_tokens":1}}}')
    local infill = event('{"content":"","stop":true,"tokens_evaluated":5,"tokens_predicted":6}')
    local broken = event('{"usage":{"prompt_tokens":3')
    vim.json.decode = decode
    assert.same({ input = 3, output = 2 }, got)
    assert.same({ input = 4, output = 1 }, start)
    assert.same({ input = 5, output = 6 }, infill)
    assert.is_nil(broken)
    -- NDJSON arrives decoded, a raw stream as text
    assert.same({ input = 3, output = 2 }, usage.event({ usage = { prompt_tokens = 3, completion_tokens = 2 } }))
    assert.same({ input = 3, output = 2 }, usage.event('{"usage":{"prompt_tokens":3,"completion_tokens":2}}'))
  end)

  it("keeps the highest of repeated counts", function()
    local total = usage.merge(nil, { input = 15, output = 1, cached = 5 })
    total = usage.merge(total, nil)
    total = usage.merge(total, { output = 20 })
    total = usage.merge(total, { input = 0, output = 42 })
    assert.same({ input = 15, output = 42, cached = 5 }, total)
    assert.same({ input = 1, cost = 2, currency = "USD" }, usage.merge({ input = 1 }, { cost = 2, currency = "USD" }))
  end)

  it("tells from an agent's total whether it counts cached and thinking tokens separately", function()
    local function acp(total)
      local got = usage.acp({
        usage = {
          inputTokens = 100,
          outputTokens = 20,
          cachedReadTokens = 50,
          cachedWriteTokens = 10,
          thoughtTokens = 7,
          totalTokens = total,
        },
      })
      assert.equal(50, got.cached)
      return { got.input, got.output }
    end
    assert.same({ 160, 27 }, acp(187)) -- the schema: the sum of all of them
    assert.same({ 160, 27 }, acp(nil))
    assert.same({ 100, 20 }, acp(120)) -- both inside
    assert.same({ 160, 20 }, acp(180))
    assert.same({ 100, 27 }, acp(127))
    assert.same({ cost = 0.5, currency = "EUR" }, usage.acp({}, 0.5, "EUR"))
    assert.is_nil(usage.acp(nil))
    assert.is_nil(usage.acp({ stopReason = "end_turn" }, nil, "USD"))
    assert.is_nil(usage.acp({}, -1, "USD"))
  end)

  describe("in SlopAiRequestFinished", function()
    local ai, srv, seen
    local function finished()
      assert(http.wait(function()
        return #seen > 0
      end))
      return table.remove(seen, 1)
    end
    local function chat(provider, opts)
      return ai.chat(vim.tbl_extend("force", {
        provider = vim.tbl_extend("keep", provider, { kind = "chat", url = srv.url, model = "m", api_key = false }),
        source = "ask",
        messages = { { role = "user", content = "q" } },
        on_done = function() end,
      }, opts or {}))
    end

    before_each(function()
      vim.notify = function() end
      seen = {}
    end)
    after_each(function()
      if srv then
        srv.stop()
        srv = nil
      end
      if package.loaded["slop.services.ai.acp"] then
        require("slop.services.ai.acp").stop_all()
      end
    end)
    local function setup(opts)
      require("slop").setup(opts or {})
      ai = require("slop.core.registry").service("ai")
      require("slop.core.events").on("ai", "RequestFinished", function(data)
        seen[#seen + 1] = data
      end)
    end

    it("reports the counts, model and service of plain and streamed answers", function()
      srv = http.start(function(req, res)
        local body = vim.json.decode(req.body)
        if not body.stream then
          return res.json(200, {
            choices = { { message = { content = "hi" }, finish_reason = "stop" } },
            usage = { prompt_tokens = 9, completion_tokens = 2 },
          })
        end
        res.stream(200, {
          http.sse('{"choices":[{"index":0,"delta":{"content":"hi"}}],"usage":null}'),
          http.sse('{"choices":[{"index":0,"delta":{},"finish_reason":"stop"}],"usage":null}'),
          http.sse('{"choices":[],"usage":{"prompt_tokens":9,"completion_tokens":3}}'),
          http.sse("[DONE]"),
        })
      end)
      setup()
      chat({ service = "ollama" })
      local plain = finished()
      assert.same({ input = 9, output = 2 }, plain.usage)
      assert.equal("m", plain.model)
      assert.equal("ollama", plain.service)
      local text
      chat({ service = "ollama" }, {
        stream = true,
        on_done = function(t)
          text = t
        end,
      })
      assert.same({ input = 9, output = 3 }, finished().usage)
      assert.equal("hi", text)
    end)

    it("asks for the counts of a stream only where the service documents that", function()
      srv = http.start(function(_, res)
        res.stream(200, { http.sse('{"choices":[{"delta":{"content":"x"},"finish_reason":"stop"}]}') })
      end)
      setup()
      local function options(provider, opts)
        chat(provider, vim.tbl_extend("force", { stream = true }, opts or {}))
        finished()
        return vim.json.decode(srv.requests[#srv.requests].body).stream_options
      end
      for _, service in ipairs({ "openai", "groq", "ollama", "lmstudio", "llamacpp" }) do
        assert.same({ include_usage = true }, options({ service = service }), service)
      end
      for _, service in ipairs({ "mistral", "openrouter", "deepseek", "somewhere" }) do
        assert.is_nil(options({ service = service }), service)
      end
      assert.is_nil(options({}))
      assert.is_nil(options({ service = "openai" }, { stream = false }))
      assert.is_nil(options({ service = "openai", params = { stream_options = vim.NIL } }))
    end)

    it("keeps what a cancelled stream already said", function()
      srv = http.start(function(_, res)
        res.stream(200, {
          'event: message_start\ndata: {"type":"message_start","message":{"usage":{"input_tokens":80,"output_tokens":1}}}\n\n',
          'event: content_block_delta\ndata: {"type":"content_block_delta","delta":{"type":"text_delta","text":"a"}}\n\n',
        }, { hang = true })
      end)
      setup()
      local handle, text
      handle = chat({ service = "anthropic" }, {
        stream = true,
        on_chunk = function(_, t)
          text = t
        end,
      })
      assert(http.wait(function()
        return text ~= nil
      end))
      handle:cancel()
      local data = finished()
      assert.equal("cancelled", data.error)
      assert.same({ input = 80, output = 1 }, data.usage)
    end)

    it("reports the model, counts and price of an agent's turn", function()
      local model = {
        id = "model",
        category = "model",
        type = "select",
        currentValue = "router/small",
        options = { { value = "router/small", name = "Small" }, { value = "router/large", name = "Large" } },
      }
      local larger = vim.tbl_extend("force", model, { currentValue = "router/large" })
      local function cost(amount)
        return {
          update = { sessionUpdate = "usage_update", used = 9, size = 99, cost = { amount = amount, currency = "USD" } },
        }
      end
      local counts = { totalTokens = 30, inputTokens = 10, outputTokens = 5, cachedReadTokens = 15 }
      agent.setup({
        session_new = { configOptions = { model } },
        turns = {
          { cost(0.25), { chunk = "one" }, { stop = "end_turn", usage = counts } },
          {
            { update = { sessionUpdate = "config_option_update", configOptions = { larger } } },
            cost(0.75),
            { chunk = "two" },
          },
          { { wait_cancel = true } },
        },
      })
      ai = require("slop.core.registry").service("ai")
      require("slop.core.events").on("ai", "RequestFinished", function(data)
        seen[#seen + 1] = data
      end)
      local client = require("slop.services.ai.acp").client("mock")
      local session
      client:new_session({}, function(s)
        session = s
      end)
      assert(agent.wait(function()
        return session ~= nil
      end))
      assert.equal("router/small", session.model)
      local function turn()
        local got
        session:prompt({ { type = "text", text = "go" } }, {
          on_done = function(stop, _, usage)
            got = { stop = stop, usage = usage }
          end,
        })
        assert(agent.wait(function()
          return got ~= nil
        end))
        return got
      end
      assert.same(
        { stop = "end_turn", usage = { input = 25, output = 5, cached = 15, cost = 0.25, currency = "USD" } },
        turn()
      )
      -- a session adds its costs up: the second turn is what it went up by
      assert.same({ stop = "end_turn", usage = { cost = 0.5, currency = "USD" } }, turn())
      assert.equal("router/large", session.model)

      -- a one-shot turn, cancelled: no counts, but its model is known
      local backend = require("slop.services.ai.backend")
      local route = { provider = "acp", agent = "mock", label = "mock" }
      local handle = backend.request("ask", require("slop.config").get("ask"), {
        messages = { { role = "user", content = "q" } },
        on_done = function() end,
      }, vim.tbl_extend("force", route, { acp = require("slop.services.ai").agent("mock") }))
      assert(agent.wait(function()
        return next(client.sessions) ~= nil and vim.tbl_count(client.sessions) == 2
      end))
      handle:cancel()
      local data = finished()
      assert.equal("router/small", data.model)
      assert.equal("mock", data.provider)
      assert.is_nil(data.usage)
      assert.equal("cancelled", data.error)
    end)
  end)
end)
