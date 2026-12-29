it("keeps greetings, events and notifications in sync across setup and teardown", function()
  local slop = require("slop")
  local events, notices = {}, {}
  require("slop.core.events").on("hello", "Greet", function(data)
    events[#events + 1] = data
  end)
  vim.notify = function(text)
    notices[#notices + 1] = text
  end

  local words = { "", "Hi", "世界", "100% %s", "  two words  " }
  local count, setups = 0, 1
  require("fuzz").check(4321, 48, function(rand)
    local function word()
      return words[rand(0, #words)] -- zero omits the option or argument
    end
    local greeting, target, silent = word(), word(), rand(2) == 1
    slop.setup({ hello = { enabled = true, greeting = greeting, target = target, silent = silent } })
    local hello = slop.hello
    assert.equal(setups, hello.setups())
    for _ = 1, rand(1, 4) do
      local override = word()
      local text = (greeting or "Hello") .. ", " .. (override or target or "world") .. "!"
      count = count + 1
      assert.equal(text, hello.greet(override))
      assert.equal(count, hello.count())
      assert.same({ { text = text, count = count } }, events)
      assert.same(silent and {} or { "slop: hello: " .. text }, notices)
      events, notices = {}, {}
    end

    if rand(4) == 1 then
      slop.setup({ hello = false })
      local text, err = hello.greet(word())
      assert.is_nil(text)
      assert.equal("disabled", err)
      assert.equal(0, hello.count())
      assert.same({}, events)
      assert.same({}, notices)
      count, setups = 0, setups + 1
    end
  end)
end)
