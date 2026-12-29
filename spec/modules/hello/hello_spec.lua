local h = require("helpers")

describe("hello module (full contract)", function()
  before_each(function()
    h.reset()
    vim.notify = function() end
    h.source_plugin()
    require("slop").setup({ hello = { enabled = true, greeting = "Hi", silent = true } })
  end)

  it("is not loaded until used", function()
    assert.is_false(require("slop.core.registry").is_loaded("hello"))
  end)

  it("completes only the first target without loading hello", function()
    assert.same({ "world" }, vim.fn.getcompletion("Slop hello greet w", "cmdline"))
    assert.same({}, vim.fn.getcompletion("Slop hello greet world n", "cmdline"))
    assert.same({}, vim.fn.getcompletion([[Slop hello greet two\ words ]], "cmdline"))
    assert.is_false(require("slop.core.registry").is_loaded("hello"))
  end)

  it("api via require('slop').hello, setup exactly once, event emitted", function()
    local ev
    require("slop.core.events").on("hello", "Greet", function(d)
      ev = d
    end)
    local hello = require("slop").hello
    assert.equal("Hi, slop!", hello.greet("slop"))
    assert.are.same({ text = "Hi, slop!", count = 1 }, ev)
    assert.equal("Hi, world!", require("slop").hello.greet())
    assert.equal(1, hello.setups())
  end)

  it("keeps the greeting's event count if a notification disables hello", function()
    local slop = require("slop")
    slop.setup({ hello = { enabled = true } })
    local hello = slop.hello
    local event
    require("slop.core.events").on("hello", "Greet", function(data)
      event = data
    end)
    vim.notify = function()
      slop.setup({ hello = false })
    end
    vim.cmd("Slop hello greet Ada")
    assert.same({ text = "Hello, Ada!", count = 1 }, event)
    assert.equal(0, hello.count())
  end)

  it("a later setup() takes effect without a second module setup", function()
    local hello = require("slop").hello
    assert.equal("Hi, world!", hello.greet())
    require("slop").setup({ hello = { enabled = true, greeting = "Yo", target = "you", silent = true } })
    assert.equal("Yo, you!", hello.greet())
    assert.equal(1, hello.setups())
  end)

  it("tears down through setup and :Slop, including a caller keeping the old API", function()
    local slop = require("slop")
    local reg = require("slop.core.registry")
    local hello = slop.hello
    local greetings = 0
    require("slop.core.events").on("hello", "Greet", function()
      greetings = greetings + 1
    end)
    local function disabled()
      local before = greetings
      assert.equal("disabled", reg.status("hello"))
      assert.is_false(reg.is_loaded("hello"))
      assert.is_nil(slop.load("hello"))
      assert.has_error(function()
        slop.hello.greet()
      end, "unavailable")
      local text, err = hello.greet()
      assert.is_nil(text)
      assert.equal("disabled", err)
      assert.equal("", vim.fn.maparg(" sH", "n"))
      h.feed("<Plug>(slop-hello-greet)")
      assert.equal(before, greetings)
    end
    hello.greet()
    slop.setup({ hello = false })
    disabled()
    slop.setup({ hello = { enabled = true, silent = true } })
    assert.equal(2, slop.hello.setups())
    assert.equal(0, slop.hello.count())
    h.feed(" sH")
    assert.equal(2, greetings)
    vim.cmd("Slop modules disable hello")
    disabled()
    vim.cmd("Slop modules enable hello")
    assert.equal(3, slop.hello.setups())
    assert.equal(0, slop.hello.count())
    vim.cmd("Slop hello")
    assert.equal(3, greetings)
  end)

  it("suspends greetings from the API, command and key on invalid live options until corrected", function()
    local slop = require("slop")
    local hello = slop.hello
    local got = {}
    require("slop.core.events").on("hello", "Greet", function(d)
      got[#got + 1] = d.text
    end)
    slop.setup({ hello = { enabled = true, greeting = 42 } })
    local text, err = hello.greet()
    assert.is_nil(text)
    assert.equal("invalid config", err)
    vim.cmd("Slop hello")
    h.feed(" sH")
    assert.equal(0, hello.count())
    assert.same({}, got)
    for _, entry in ipairs(require("slop.core.log").entries()) do
      assert.falsy(entry.msg:find("42", 1, true), entry.msg)
    end
    slop.setup({ hello = { enabled = true, greeting = "Hey", silent = true } })
    assert.equal("Hey, api!", hello.greet("api"))
    vim.cmd("Slop hello cmd")
    h.feed(" sH")
    assert.same({ "Hey, api!", "Hey, cmd!", "Hey, world!" }, got)
    assert.equal(1, hello.setups())
  end)

  it("command, keymap and highlight", function()
    vim.cmd("Slop hello greet x")
    h.feed(" sH")
    local hello = require("slop").hello
    assert.equal(2, hello.count())
    assert.equal("Title", vim.api.nvim_get_hl(0, { name = "SlopHelloGreeting" }).link)
  end)

  it("reports the greeting count in :checkhealth slop without loading hello", function()
    local report = h.checkhealth('require("slop").setup({ hello = { enabled = true } })')
    assert.matches("hello: available", report)
    assert.matches("slop: hello", report)
    assert.matches("hello greets 0 time%(s%) so far", report)
  end)
end)
