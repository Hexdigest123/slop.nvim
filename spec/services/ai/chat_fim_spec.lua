local h = require("helpers")
local http = require("services.ai.mock_server")
local mock = require("services.ai.acp.mock")

describe("chat-FIM cursor boundaries", function()
  local server
  before_each(function()
    h.reset()
    vim.notify = function() end
  end)
  after_each(function()
    require("slop").setup({ ai = false })
    if server then
      server.stop()
      server = nil
    end
  end)

  it("removes separator and fence line endings while preserving leading body newlines", function()
    local cf = require("slop.services.ai.chat_fim")
    local body = "\n    return 42"
    assert.same({ body, "second", body }, cf.parse(body .. "\n<END>\nsecond\n<END>\n" .. body))
    assert.same({ body }, cf.parse("```python\r\n\r\n    return 42\r\n```"))
    assert.equal(body, cf.first_partial("\r\n    return 42\r\n<EN"))
    assert.equal(body, cf.first_partial("```python\n" .. body .. "\n``"))
    assert.equal("", cf.first_partial("<thi"))
    assert.equal("", cf.first_partial("<think>reasoning"))
    assert.equal("answer", cf.first_partial("<think>reasoning</think>\nanswer"))
  end)

  it("native FIM, streaming and plain chat, and ACP return the same Python body at def f():", function()
    local body = "\n    return 42"
    local agent = mock.agent({ default_turn = { { chunk = "\n" }, { chunk = "    return" }, { chunk = " 42" } } })
    server = http.start(function(req, res)
      if vim.json.decode(req.body).stream then
        res.stream(200, {
          http.sse({ choices = { { delta = { content = "\n" } } } }),
          http.sse({ choices = { { delta = { content = "    return 42" } } } }),
          http.sse("[DONE]"),
        })
      else
        res.json(200, { choices = { { message = { content = body } } } })
      end
    end)
    local slop = require("slop")
    slop.setup({
      ai = {
        acp = agent,
        providers = {
          native = { kind = "fim", service = "ollama", model = "test", url = server.url, api_key = false },
          via_chat = { kind = "chat", service = "ollama", model = "test", url = server.url, api_key = false },
        },
      },
    })
    local backend = require("slop.services.ai.backend")
    for _, case in ipairs({ { "native", true }, { "via_chat", true }, { "via_chat", false }, { "acp", true } }) do
      local preview, result, failure
      backend.request("complete", { provider_override = case[1] }, {
        prompt = "def f():",
        suffix = "",
        filetype = "python",
        stream = case[2],
        on_chunk = function(_, text)
          preview = text
        end,
        on_done = function(items, err)
          result, failure = items, err
        end,
      })
      assert(mock.wait(function()
        return result or failure
      end))
      assert.is_nil(failure)
      assert.same({ body }, result, case[1])
      assert.equal(case[2] and body or nil, preview, case[1])
    end
  end)
end)
