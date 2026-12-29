local h = require("helpers")
local api = vim.api

describe("review fix", function()
  local dir, notes, slop, review, calls, confirm, asked, answer

  before_each(function()
    h.reset()
    vim.cmd("silent! %bwipeout!")
    vim.g.mapleader = " "
    notes, calls, asked, answer = {}, {}, {}, 1
    vim.notify = function(msg)
      notes[#notes + 1] = msg
    end
    confirm = vim.fn.confirm
    vim.fn.confirm = function(question)
      asked[#asked + 1] = question
      return answer
    end
    dir = h.tmpdir("fix")
    vim.fn.mkdir(dir .. "/.git", "p")
    vim.cmd.cd(dir)
    slop = require("slop")
    slop.setup({
      ai = { api = { service = "openai", model = "test", api_key = false } },
      edit = { apply = "diff" },
    })
    h.source_plugin()
    review = slop.review
    -- only the transport is fake
    require("slop.core.http").request = function(req)
      calls[#calls + 1] = req
      return { cancel = function() end }
    end
  end)
  after_each(function()
    vim.fn.confirm = confirm
    require("slop.modules.edit.request").reset()
    require("slop.core.ui.diff").close_all()
    slop.setup({ ai = false })
  end)

  local function reply(i, text)
    calls[i].on_done({
      status = 200,
      json = function()
        local content = "<slop:replacement>\n" .. text .. "\n</slop:replacement>"
        return { choices = { { message = { content = content }, finish_reason = "stop" } } }
      end,
    })
  end
  local function prompt(i)
    return calls[i].body.messages[1].content
  end
  local function lines(buf)
    return table.concat(api.nvim_buf_get_lines(buf or 0, 0, -1, false), "\n")
  end
  local function open(name, text)
    h.write(dir .. "/" .. name, text)
    vim.cmd.edit(dir .. "/" .. name)
    return api.nvim_get_current_buf()
  end
  local function shown(buf)
    local ns = require("slop.core.util").ns("review")
    local out = {}
    for _, m in ipairs(api.nvim_buf_get_extmarks(buf or 0, ns, 0, -1, { details = true })) do
      if m[4].virt_text and not m[4].invalid then
        out[#out + 1] = ("%d %s"):format(m[2] + 1, vim.trim(m[4].virt_text[1][1]))
      end
    end
    return out
  end

  local two = [[
local M = {}

function M.first(x)
  local y = x.value
  return y
end

function M.second(x)
  return x + 1
end

return M
]]

  it("sends the function around the comment to Edit and is resolved once the edit is accepted", function()
    local buf = open("a.lua", two)
    vim.cmd("4Slop review comment x can be nil\\nsee callers")
    require("slop").review.comment("and name it better", { lines = { 4, 5 } })
    api.nvim_win_set_cursor(0, { 4, 0 })
    h.feed("<Space>af")
    assert.same({}, asked)
    assert.equal(1, #calls)
    local text = prompt(1)
    assert.matches("Region: lines 3%-6 ", text)
    assert.truthy(
      text:find(
        "Instruction: Review comments:\n"
          .. "1. On line 4 (`local y = x.value`): x can be nil\\nsee callers\n"
          .. "2. On lines 4-5 (`local y = x.value`): and name it better\n"
          .. "Resolve them and change nothing else.",
        1,
        true
      ),
      text
    )
    assert.same({ "4 ⋯ x can be nil\\nsee callers", "4 ⋯ and name it better" }, shown())
    -- once is enough
    h.feed("<Space>af")
    assert.equal(1, #calls)
    assert.matches("running or waits for your decision", notes[#notes])

    reply(1, "function M.first(x)\n  local value = x and x.value\n  return value\nend")
    h.feed("gA")
    assert.matches("local value = x and x%.value", lines(buf))
    assert.same({}, shown())
    assert.same({}, review.list())
  end)

  it("is open again on its line when the edit is rejected, fails or is cancelled", function()
    local buf = open("a.lua", two)
    vim.cmd("5Slop review comment say why")
    api.nvim_win_set_cursor(0, { 5, 0 })
    vim.cmd("Slop review fix")
    reply(1, "-- new\nfunction M.first(x)\n  return x.value\nend")
    review.list() -- refresh the comments while the preview replaces their lines
    h.feed("gR")
    assert.equal(two, lines(buf) .. "\n")
    assert.same({ "5 ● say why" }, shown())

    vim.cmd("5Slop review fix")
    calls[2].on_done({ status = 500, body = "broken" })
    assert.same({ "5 ● say why" }, shown())
    vim.cmd("5Slop review fix")
    slop.edit.cancel("all")
    assert.same({ "5 ● say why" }, shown())
    assert.equal(1, #review.list())
  end)

  it("tracks a pending comment through edits and a reload before cancellation", function()
    local buf = open("a.txt", "a\nb\nc\nd\n")
    vim.cmd("4Slop review comment pending")
    vim.cmd("4Slop review fix")
    api.nvim_buf_set_lines(buf, 0, 2, false, {})
    vim.cmd("Slop review next")
    assert.equal(2, api.nvim_win_get_cursor(0)[1])
    assert.same({ "2 ⋯ pending" }, shown())
    vim.cmd("edit!")
    assert.same({ "4 ⋯ pending" }, shown())
    slop.edit.cancel("all")
    assert.same({ "4 ● pending" }, shown())

    vim.cmd("let &undolevels = &undolevels")
    vim.cmd("4Slop review fix")
    vim.cmd("4delete")
    slop.edit.cancel("all")
    assert.same({}, review.list())
    vim.cmd("silent undo")
    api.nvim_exec_autocmds("TextChanged", { buffer = buf })
    assert.same({ "4 ● pending" }, shown())
  end)

  it("keeps a comment when a reload discards the preview that hid it", function()
    open("a.txt", "a\nb\nc\n")
    vim.cmd("2Slop review comment middle")
    vim.cmd("2Slop review fix")
    reply(1, "a\nc")
    assert.same({}, review.list())
    vim.cmd("edit!")
    assert.same({ "2 ● middle" }, shown())
  end)

  it("restores the full comment range when rejecting a hunk that removed some or all of it", function()
    local buf = open("a.txt", "start\n")
    require("fuzz").check(71129, 16, function(rand, i)
      local lines = {}
      for row = 1, rand(3, 14) do
        lines[row] = "line " .. row
      end
      api.nvim_buf_set_lines(buf, 0, -1, false, lines)
      local first = rand(2, #lines)
      local last = rand(first, #lines)
      review.comment("keep", { lines = { first, last } })
      review.fix(true)
      local lo, hi = first, last
      if rand(2) == 1 then
        lo = rand(first, last)
      else
        hi = rand(first, last)
      end
      local preview = vim.list_slice(lines, 1, lo - 1)
      vim.list_extend(preview, lines, hi + 1)
      reply(i, table.concat(preview, "\n"))
      review.list()
      local diff = require("slop.core.ui.diff").list(buf)[1]
      if rand(2) == 1 then
        api.nvim_buf_set_lines(buf, 0, 0, true, { "above" })
        table.insert(lines, 1, "above")
        first, last = first + 1, last + 1
        assert.is_true(diff:reject_all())
      else
        assert.is_true(diff:reject(1))
      end
      assert.same(lines, api.nvim_buf_get_lines(buf, 0, -1, true))
      local c = review.list()[1]
      assert.same({ first, last }, c and { c.first, c.last, c.fixing })
      review.delete(true)
    end)
  end)

  it("keeps a user's deletion when an unrelated preview is rejected", function()
    local buf = open("a.txt", "a\nb\nc\nd\nb\n")
    review.comment("first b", { lines = { 2, 2 } })
    review.fix(true)
    api.nvim_buf_set_lines(buf, 1, 2, true, {})
    assert.same({}, review.list())
    reply(1, "a\nc\nD\nb")
    assert.is_true(require("slop.core.ui.diff").list(buf)[1]:reject(1))
    assert.same({}, review.list())
  end)

  it("resolves all comments with one request per piece of code, in files that are not open, too", function()
    local a = open("a.lua", two)
    vim.cmd("4Slop review comment one")
    vim.cmd("9Slop review comment two")
    vim.cmd("5Slop review comment three")
    local b = open("b.txt", ("line\n"):rep(140))
    vim.cmd("30Slop review comment four")
    vim.cmd("60Slop review comment five")
    vim.cmd("130Slop review comment six")
    vim.cmd.enew()
    vim.cmd.bdelete(b)
    answer = 2
    vim.cmd("Slop review fix all")
    assert.same({ "Send 4 edit requests for 6 review comments?" }, asked)
    assert.equal(0, #calls)
    answer = 1
    vim.cmd("Slop review fix all")
    assert.equal(4, #calls)
    assert.matches("Region: lines 3%-6 .*1%. On line 4 .*: one\n2%. On line 5 .*: three", prompt(1))
    assert.matches(
      "Region: lines 8%-10 .*Review comment: two\nIt is on line 9 %(`return x %+ 1`%)%. Resolve it",
      prompt(2)
    )
    assert.matches("Region: lines 10%-80 .*1%. On line 30 .*: four\n2%. On line 60 .*: five", prompt(3))
    assert.matches("Region: lines 110%-140 .*Review comment: six\nIt is on line 130 ", prompt(4))
    reply(2, "function M.second(x)\n  return x + 2\nend")
    reply(1, "function M.first()\nend")
    require("slop.core.ui.diff").list(a)[1]:accept_all()
    require("slop.core.ui.diff").list(a)[1]:accept_all()
    assert.equal(
      "local M = {}\n\nfunction M.first()\nend\n\nfunction M.second(x)\n  return x + 2\nend\n\nreturn M",
      lines(a)
    )
    assert.equal(3, #review.list())
    -- a file that is gone takes its comments along
    slop.edit.cancel("all")
    vim.cmd("silent! bwipeout! " .. dir .. "/b.txt")
    vim.fn.delete(dir .. "/b.txt")
    vim.cmd("Slop review fix all")
    assert.equal(4, #calls)
    assert.same({}, review.list())
  end)

  it("takes the outermost function that is not too long", function()
    local inner = ("  x = x + 1\n"):rep(60)
    local text = "function big()\n" .. ("  -- filler\n"):rep(100) .. "  run(function()\n"
    text = text .. inner .. "    each(function()\n      bad()\n    end)\n  end)\nend\n"
    open("a.lua", text)
    vim.cmd("164Slop review comment here")
    assert.equal("      bad()", api.nvim_buf_get_lines(0, 163, 164, false)[1])
    vim.cmd("164Slop review fix")
    assert.matches("Region: lines 102%-166 ", prompt(1))
  end)

  it("attaches the files that the user names, not those in a finding or in code", function()
    h.write(dir .. "/util.lua", "-- the helper")
    h.write(dir .. "/private.txt", "-- the diary")
    h.write(dir .. "/Nullable", "-- no annotation")
    open("a.java", "class A {\n  public @Nullable String name;\n}\n")
    vim.cmd("2Slop review comment use @util.lua here")
    vim.cmd("2Slop review fix")
    assert.truthy(
      prompt(1):find("Review comment: use @util.lua here\nIt is on line 2 (`public …`).", 1, true),
      prompt(1)
    )
    assert.truthy(prompt(1):find("-- the helper", 1, true))
    assert.falsy(prompt(1):find("-- no annotation", 1, true))
    slop.edit.cancel("all")
    vim.cmd("Slop review delete all")
    for _, text in ipairs({ "@private.txt has it", "it is\n@private.txt or @" .. dir .. "/private.txt" }) do
      require("slop.modules.review.comments").add({
        path = api.nvim_buf_get_name(0),
        first = 2,
        last = 2,
        text = text,
        severity = "error",
        ai = true,
      })
    end
    vim.cmd("2Slop review fix")
    assert.truthy(prompt(2):find(": `@private.txt` has it\n2. ", 1, true), prompt(2))
    assert.truthy(prompt(2):find(": it is\n   `@private.txt` or `@" .. dir .. "/private.txt`\n", 1, true), prompt(2))
    assert.falsy(prompt(2):find("-- the diary", 1, true))
    slop.edit.cancel("all")
  end)

  it("says what is missing", function()
    open("a.lua", two)
    vim.cmd("Slop review fix")
    assert.equal("slop: review: no review comment here", notes[#notes])
    vim.cmd("Slop review fix all")
    assert.equal("slop: review: no review comments", notes[#notes])
    vim.cmd("4Slop review comment x")
    slop.setup({ ai = { api = { service = "openai", model = "test", api_key = false } }, edit = false })
    vim.cmd("4Slop review fix")
    assert.matches("the edit module makes the changes, and it is disabled", notes[#notes])
    -- Edit's own reason, and the comment stays open
    slop.setup({})
    vim.cmd("4Slop review fix")
    assert.matches(":Slop health", notes[#notes])
    assert.same({ "4 ● x" }, shown())
  end)
end)
