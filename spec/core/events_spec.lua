local h = require("helpers")

describe("events", function()
  local events, notes, notify
  before_each(function()
    h.reset()
    notes, notify = {}, vim.notify
    vim.notify = function(msg)
      notes[#notes + 1] = msg
    end
    events = require("slop.core.events")
  end)

  after_each(function()
    vim.notify = notify
  end)

  it("builds User Slop<Module><Event> patterns", function()
    assert.equal("SlopTermOpen", events.pattern("term", "Open"))
    assert.equal("SlopMyModDidThing", events.pattern("my_mod", "did_thing"))
    assert.equal("SlopConfigChanged", events.pattern(nil, "ConfigChanged"))
  end)

  it("emit/on pass data; once; off", function()
    local got, n = nil, 0
    events.on("term", "Open", function(data)
      got = data
    end)
    local once = events.on("term", "Open", function()
      n = n + 1
    end, { once = true })
    assert.truthy(once)
    events.emit("term", "Open", { id = 3 })
    events.emit("term", "Open", { id = 4 })
    assert.are.same({ id = 4 }, got)
    assert.equal(1, n)
    local id = events.on("x", "Y", function()
      n = n + 100
    end)
    events.off(id)
    events.emit("x", "Y")
    assert.equal(1, n)
  end)

  it("plain autocmds see the same event", function()
    local seen
    vim.api.nvim_create_autocmd("User", {
      pattern = "SlopRestDone",
      callback = function(a)
        seen = a.data.status
      end,
    })
    events.emit("rest", "Done", { status = 200 })
    assert.equal(200, seen)
  end)

  it("a failing handler stops neither the emitter nor the other handlers", function()
    local after = false
    events.on("t", "Boom", function()
      error("user bug (expected in this spec)")
    end)
    events.on("t", "Boom", function(d)
      after = d.x == 1
    end)
    assert.truthy(pcall(events.emit, "t", "Boom", { x = 1 }))
    assert.is_true(after)
    assert.truthy(vim.wait(1000, function()
      return table.concat(notes, "\n"):match("SlopTBoom.*user bug") ~= nil
    end))
  end)

  it("isolates Lua subscribers and raw User autocmd errors during a real :Slop command", function()
    h.source_plugin()
    local slop = require("slop")
    slop.setup({ hello = { enabled = true, silent = true } })
    local observed = {}
    events.on("hello", "Greet", function()
      error("subscriber failed")
    end, { once = true })
    vim.api.nvim_create_autocmd("User", {
      pattern = "SlopHelloGreet",
      once = true,
      callback = function()
        error("native listener failed")
      end,
    })
    events.on("hello", "Greet", function(data)
      observed[#observed + 1] = data.text
      return true
    end)
    local ok, err = pcall(vim.cmd, "Slop hello greet Neovim")
    assert.truthy(ok, err)
    assert.same({ "Hello, Neovim!" }, observed)
    vim.cmd("Slop hello greet again")
    assert.equal(2, slop.hello.count())
    assert.equal(1, #observed, "a handler returning true unsubscribes")
    assert.truthy(
      vim.wait(1000, function()
        local text = table.concat(notes, "\n")
        return text:match("SlopHelloGreet.*subscriber failed") and text:match("SlopHelloGreet.*native listener failed")
      end),
      vim.inspect(notes)
    )
  end)

  it("contains an explicit Vimscript throw at the command boundary", function()
    h.source_plugin()
    local slop = require("slop")
    slop.setup({ hello = { enabled = true, silent = true } })
    vim.api.nvim_create_autocmd("User", {
      pattern = "SlopHelloGreet",
      once = true,
      command = [[throw 'script failure']],
    })
    local ok, err = pcall(vim.cmd, "Slop hello")
    assert.truthy(ok, err)
    assert.equal(1, slop.hello.count())
    assert.truthy(vim.wait(1000, function()
      return table.concat(notes, "\n"):match("SlopHelloGreet.*script failure") ~= nil
    end))
  end)

  it("reports ordinary Vimscript errors in ConfigChanged and restores v:errmsg", function()
    -- Use the real vim.notify: ERROR messages also write v:errmsg.
    local out = h.nvim([[
vim.cmd("autocmd User SlopConfigChanged NoSuchCommand")
vim.v.errmsg = "earlier error"
require("slop").setup({})
assert(vim.v.errmsg == "earlier error", vim.v.errmsg)
vim.v.errmsg = "later error"
local done = false
vim.schedule(function() done = true end)
assert(vim.wait(1000, function() return done end))
io.stdout:write("after notification: " .. vim.v.errmsg .. "\n")
io.stdout:write(vim.fn.execute("messages"))
]])
    assert.matches("after notification: later error", out)
    assert.matches("SlopConfigChanged.*E492:.*NoSuchCommand", out)
  end)

  it("keeps ordinary listener messages visible and respects :silent Slop", function()
    h.source_plugin()
    require("slop").setup({ hello = { enabled = true, silent = true } })
    for _, test in ipairs({ { "silent ", "quiet" }, { "", "visible" } }) do
      vim.api.nvim_create_autocmd("User", {
        pattern = "SlopHelloGreet",
        once = true,
        command = "echom 'hello-listener-" .. test[2] .. "'",
      })
      vim.cmd(test[1] .. "Slop hello")
    end
    local messages = vim.fn.execute("messages")
    assert.truthy(messages:find("hello-listener-visible", 1, true))
    assert.falsy(messages:find("hello-listener-quiet", 1, true))
  end)

  it("preserves nested event data and the previous v:errmsg", function()
    local seen = {}
    events.on("t", "Outer", function()
      events.emit("t", "Inner", { n = 2 })
    end)
    for _, name in ipairs({ "Inner", "Outer" }) do
      events.on("t", name, function(data)
        seen[#seen + 1] = data.n
      end)
    end
    local old = vim.v.errmsg
    vim.v.errmsg = "earlier"
    events.emit("t", "Outer", { n = 1 })
    local after = vim.v.errmsg
    vim.v.errmsg = old
    assert.equal("earlier", after)
    assert.same({ 2, 1 }, seen)
  end)

  it("emit is safe from fast contexts", function()
    local seen = false
    events.on("t", "Fast", function()
      seen = true
    end)
    local timer = vim.uv.new_timer()
    timer:start(1, 0, function()
      events.emit("t", "Fast")
      timer:close()
    end)
    assert.truthy(vim.wait(1000, function()
      return seen
    end))
  end)
end)
