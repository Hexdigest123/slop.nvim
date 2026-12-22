local h = require("helpers")

describe("ai api key resolution", function()
  local ai
  before_each(function()
    h.reset()
    vim.notify = function() end
    ai = require("slop.core.registry").service("ai")
    vim.uv.os_unsetenv("MISTRAL_API_KEY")
    vim.uv.os_unsetenv("MY_KEY")
  end)

  it("uses <SERVICE>_API_KEY for an explicitly configured service", function()
    require("slop.config").setup({
      ai = { providers = { fim = { kind = "fim", service = "mistral", url = "local", model = "example" } } },
    })
    assert.are.same({ "env", "MISTRAL_API_KEY" }, { ai.api_key_source(ai.provider("fim")) })
    local key, err = ai.api_key("fim")
    assert.is_nil(key)
    assert.matches("MISTRAL_API_KEY is not set", err)
    vim.uv.os_setenv("MISTRAL_API_KEY", "k1")
    assert.equal("k1", ai.api_key("fim"))
  end)

  it("api_key string names another env var; function returns the key; false = none", function()
    vim.uv.os_setenv("MY_KEY", "k2")
    assert.equal("k2", ai.api_key({ service = "mistral", api_key = "MY_KEY" }))
    assert.equal(
      "k3",
      ai.api_key({
        service = "x",
        api_key = function()
          return "k3"
        end,
      })
    )
    assert.is_nil((ai.api_key({ service = "ollama", api_key = false })))
    require("slop.config").setup({
      ai = { providers = { fim = { kind = "fim", url = "local", model = "example", api_key = "MY_KEY" } } },
    })
    assert.equal("k2", ai.api_key("fim"))
  end)

  it("an api_key function is called once and cached (password managers are slow), not on every request", function()
    local calls = 0
    local p = {
      service = "x",
      api_key = function()
        calls = calls + 1
        return "k" .. calls
      end,
    }
    assert.equal("k1", ai.api_key(p))
    assert.equal("k1", ai.api_key(p))
    assert.equal("k1", ai.api_key(p))
    assert.equal(1, calls)
    ai.key_ttl = 0 -- expired
    assert.equal("k2", ai.api_key(p))
    assert.equal(2, calls)
  end)

  it("backs off a failing key helper without caching its exception or blocking retries forever", function()
    local calls = 0
    local p = {
      api_key = function()
        calls = calls + 1
        if calls < 2 then
          error("private helper details")
        end
        return "ok"
      end,
    }
    for _ = 1, 3 do
      local key, err = ai.api_key(p)
      assert.is_nil(key)
      assert.equal("api_key function failed", err)
    end
    assert.equal(1, calls)
    ai.key_failure_ttl = 0
    assert.equal("ok", ai.api_key(p))
    assert.equal(2, calls)
  end)

  it(
    "a provider or agent set to false (an invalid entry, reported as such) breaks neither providers() nor health()",
    function()
      require("slop.config").setup({
        ai = {
          providers = { chat = { kind = "chat", url = "local", model = "example" }, fim = false },
          agents = { vibe = false },
        },
      })
      local errs = table.concat(require("slop.config").errors("ai"), "\n")
      assert.matches("ai%.providers%.fim", errs)
      assert.matches("ai%.agents%.vibe", errs)
      for _, kind in ipairs({ false, "chat" }) do
        local ok, list = pcall(ai.providers, kind or nil)
        assert(ok, list)
        assert.are.same({ "chat" }, list)
      end
      local out, orig = {}, vim.health
      vim.health = setmetatable({}, {
        __index = function(_, kind)
          return function(msg)
            out[#out + 1] = kind .. ": " .. tostring(msg)
          end
        end,
      })
      local hok, herr = pcall(ai.health)
      vim.health = orig
      assert(hok, herr)
      assert.matches("provider `chat`", table.concat(out, "\n"))
    end
  )

  it("a key pasted into api_key is never echoed (errors, health)", function()
    local pasted = { "sk-live-PASTED0123456789abcdef", "aB3dE5fG7hJ9kL1mN3pQ5rS7tU9vW1xY" }
    local _, err = ai.api_key({ service = "x", api_key = pasted[1] })
    assert.equal("api_key takes an environment variable NAME (or a function)", err)
    _, err = ai.api_key({ service = "x", api_key = pasted[2] }) -- looks like a name, but is not shown
    assert.is_nil(err:find(pasted[2], 1, true))
    assert.matches("not set", err)
    _, err = ai.api_key({ service = "x", api_key = "MY_KEY" })
    assert.equal("$MY_KEY is not set", err)

    require("slop.config").setup({
      ai = {
        providers = {
          a = { kind = "fim", url = "u", model = "m", api_key = pasted[1] },
          b = { kind = "fim", url = "u", model = "m", api_key = pasted[2] },
        },
      },
    })
    local out, orig = {}, vim.health
    vim.health = setmetatable({}, {
      __index = function(_, kind)
        return function(msg, advice)
          out[#out + 1] = kind .. ": " .. tostring(msg) .. " " .. vim.inspect(advice)
        end
      end,
    })
    local ok, herr = pcall(ai.health)
    vim.health = orig
    assert(ok, herr)
    local all = table.concat(out, "\n")
    for _, k in ipairs(pasted) do
      assert.is_nil(all:find(k, 1, true), all)
    end
    assert.matches("environment variable NAME", all)
  end)

  it("a key is used without the white space around it; white space inside is no key, and never echoed", function()
    local calls = 0
    local function fn(value)
      return {
        service = "x",
        api_key = function()
          calls = calls + 1
          return value
        end,
      }
    end
    -- what a command prints: vim.fn.system({ "pass", "show", "x" }), a key from a CRLF file
    local p = fn("sk-one-line\n")
    assert.equal("sk-one-line", ai.api_key(p))
    assert.equal("sk-one-line", ai.api_key(p))
    assert.equal(1, calls, "the cleaned key is what is cached")
    assert.equal("sk-padded", ai.api_key(fn("  sk-padded \r\n")))
    vim.uv.os_setenv("MY_KEY", "sk-env\r")
    assert.equal("sk-env", ai.api_key({ service = "x", api_key = "MY_KEY" }))
    -- a whole password entry (or two words): refused, nothing of it shown
    local entry = "sk-first-line\nlogin: bob\notpauth://totp/x?secret=JBSWY3DP\n"
    for _, value in ipairs({ entry, "sk-a sk-b", "sk-a\tb" }) do
      local key, err = ai.api_key(fn(value))
      assert.is_nil(key)
      assert.matches("api_key function returned more than a key", err)
      assert.falsy(err:find("sk-", 1, true) or err:find("JBSWY3DP", 1, true), err)
    end
    vim.uv.os_setenv("MY_KEY", "sk-first-line\nlogin: bob")
    local key, err = ai.api_key({ service = "x", api_key = "MY_KEY" })
    assert.is_nil(key)
    assert.matches("^%$MY_KEY holds more than a key", err)
    assert.falsy(err:find("sk-first", 1, true))
    -- nothing but white space is no key at all
    for _, value in ipairs({ "", " \n", 42 }) do
      key, err = ai.api_key(fn(value))
      assert.is_nil(key)
      assert.equal("api_key function returned no key", err)
    end
    vim.uv.os_setenv("MY_KEY", " \n")
    assert.equal("$MY_KEY is not set", select(2, ai.api_key({ service = "x", api_key = "MY_KEY" })))
  end)

  it("a service whose name gives no variable name says so (not that api_key, which is unset, were no NAME)", function()
    local p = { kind = "chat", service = "302ai", url = "u", model = "m" }
    assert.are.same({ "env", "302AI_API_KEY" }, { ai.api_key_source(p) })
    local key, err = ai.api_key(p)
    assert.is_nil(key)
    assert.matches("service name gives no variable name", err)
    assert.falsy(err:find("environment variable NAME", 1, true), err)
    require("slop.config").setup({ ai = { providers = { digits = p } } })
    vim.uv.os_setenv("MY_KEY", "two words")
    local words = { kind = "chat", service = "x", url = "u", model = "m", api_key = "MY_KEY" }
    require("slop.config").setup({ ai = { providers = { digits = p, words = words } } })
    local out, orig = {}, vim.health
    vim.health = setmetatable({}, {
      __index = function(_, kind)
        return function(msg)
          out[#out + 1] = kind .. ": " .. tostring(msg)
        end
      end,
    })
    local ok, herr = pcall(ai.health)
    vim.health = orig
    assert(ok, herr)
    local all = table.concat(out, "\n")
    assert.matches("error: provider `digits`[^\n]*service name gives no variable name", all)
    assert.matches("error: provider `words`[^\n]*%$MY_KEY holds more than a key", all)
    assert.falsy(all:find("two words", 1, true))
  end)

  it("health of every module reports the key of the provider the user configured for it", function()
    vim.uv.os_unsetenv("TEST_FIM_KEY")
    vim.uv.os_setenv("TEST_CHAT_KEY", "chat-secret")
    require("slop").setup({
      ai = {
        providers = {
          fim = {
            kind = "fim",
            service = "vertex",
            model = "codestral-2",
            api_key = "TEST_FIM_KEY",
            url = "https://europe-west4-aiplatform.googleapis.com/v1/projects/"
              .. "/locations/europe-west4/publishers/mistralai/models",
          },
          chat = { kind = "chat", service = "anthropic", url = "u", model = "claude", api_key = "TEST_CHAT_KEY" },
        },
      },
      commit = { provider = "chat" },
      complete = { provider = "fim" },
      rest = { provider = "chat" },
      doc = { provider = "fim" },
    })
    local reg = require("slop.core.registry")
    local function report(fn)
      local out, orig = {}, vim.health
      vim.health = setmetatable({}, {
        __index = function(_, kind)
          return function(msg)
            out[#out + 1] = kind .. ": " .. tostring(msg)
          end
        end,
      })
      local ok, herr = pcall(fn)
      vim.health = orig
      assert(ok, herr)
      return table.concat(out, "\n")
    end
    local complete = report(reg.spec("complete").health)
    assert.matches("warn: provider `fim`: %$TEST_FIM_KEY is NOT set", complete)
    assert.matches("error: provider `fim`: the url has no Google Cloud project id", complete)
    local commit = report(reg.spec("commit").health)
    assert.matches("ok: provider `chat` %(chat, anthropic, claude%): %$TEST_CHAT_KEY is set", commit)
    assert.is_nil(commit:find("chat-secret", 1, true))
    assert.matches("error: provider `fim` has kind `fim`; doc needs a chat provider", report(reg.spec("doc").health))
    assert.matches("ok: provider `chat` .*TEST_CHAT_KEY is set", report(reg.spec("rest").health))
    local service = report(ai.health)
    assert.matches("warn: provider `fim`: %$TEST_FIM_KEY is NOT set", service)
    assert.matches("ok: provider `chat` .*TEST_CHAT_KEY is set", service)
  end)
end)
