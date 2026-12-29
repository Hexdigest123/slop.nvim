local h = require("helpers")
local fuzz = require("fuzz")

it("practises remapped keys, then releases the keys when returning to the lesson list", function()
  local slop = require("slop")
  local api = vim.api
  local source = api.nvim_get_current_buf()
  local choices = { "<Left>", "<Right>", "g<Left>", "<F5>", "<leader>h", "q", "m", "R", "?", "文", "一k" }
  local hits = 0
  package.preload.slop_test_drills = function()
    return function(t)
      t.section("Practice")
      t.keys("practice", "Keys", "Try a key", {
        { "@marks.add", "Add", "Added" },
        { "x", "Continue", "Finished" },
      })
      t.find("next-page", "Next page", "Move", "Find", "one\ntwo", 2, "Down")
    end
  end
  fuzz.check(391237, 12, function(rand)
    local lhs = choices[rand(#choices)]
    slop.setup({
      ai = false,
      learn = { save = false, course = "slop_test_drills" },
      marks = { keymaps = { add = lhs } },
    })
    vim.keymap.set("n", lhs, function()
      hits = hits + 1
    end)
    local buf = slop.learn.open("practice")
    h.feed(lhs)
    assert.equal(0, hits)
    assert.equal(buf, api.nvim_get_current_buf())
    assert.matches("2/2", api.nvim_buf_get_lines(buf, 5, 6, false)[1])
    h.feed("<Right>")
    assert.matches("Next page", api.nvim_buf_get_lines(buf, 1, 2, false)[1])
    h.feed("<Left>")
    h.feed(lhs) -- the first step can itself be "m"
    h.feed("m")
    assert.equal(0, hits)
    assert.matches("done", api.nvim_buf_get_lines(buf, 0, 1, false)[1])
    assert.equal(3, #api.nvim_buf_get_keymap(buf, "n"))
    slop.learn.close()
    assert.equal(source, api.nvim_get_current_buf())
    vim.keymap.del("n", lhs)
  end)
end)

it("captures remaps on reopening a drill and between steps of an open drill", function()
  local slop = require("slop")
  local choices = { "<F5>", "<F7>q", "文", "一k", "<Right>", "<M-n>", "<S-Tab>", ":", ":h", ":<F8>" }
  local hits = 0
  for _, lhs in ipairs(choices) do
    vim.keymap.set("n", lhs, function()
      hits = hits + 1
    end)
  end
  slop.setup({ ai = false, learn = { save = false } })
  local buf = slop.learn.open("marks")
  fuzz.check(58197, 12, function(rand)
    local add, menu = choices[rand(#choices)], choices[rand(#choices)]
    local opts = { ai = false, learn = { save = false }, marks = { keymaps = { add = add } } }
    slop.setup(opts)
    assert.equal(buf, slop.learn.open("marks"))
    opts.marks.keymaps.menu = menu
    slop.setup(opts)
    h.feed(add)
    assert.matches("2/4", vim.fn.getline(6))
    h.feed(menu)
    assert.equal(0, hits)
    assert.matches("3/4", vim.fn.getline(6))
  end)
  slop.learn.close()
  for _, lhs in ipairs(choices) do
    vim.keymap.del("n", lhs)
  end
end)

it("follows both leaders between steps and distinguishes colon keys from practice commands", function()
  local slop = require("slop")
  local leader, localleader = vim.g.mapleader, vim.g.maplocalleader
  vim.g.mapleader, vim.g.maplocalleader = ":", ","
  slop.setup({
    ai = false,
    learn = { save = false },
    marks = { keymaps = { add = "<LEADER>h", menu = "<LocalLeader>m" } },
  })
  slop.learn.open("marks")
  assert.matches("Press  : h$", vim.fn.getline(7))
  vim.g.maplocalleader = "λ"
  h.feed(":h")
  assert.matches("2/4", vim.fn.getline(6))
  assert.matches("Press  λ m$", vim.fn.getline(7))
  h.feed("λm")
  assert.matches("3/4", vim.fn.getline(6))
  vim.g.mapleader = "文"
  h.feed("λm文1<CR>")
  assert.matches("Put the test first", vim.fn.getline(2))
  slop.learn.open("learn")
  h.feed(":Slop modules")
  assert.matches("1/3", vim.fn.getline(6))
  h.feed("<CR>")
  assert.matches("2/3", vim.fn.getline(6))
  slop.learn.close()
  vim.g.mapleader, vim.g.maplocalleader = leader, localleader
end)

it("shows whitespace keys in a hint without changing the words of a text drill", function()
  local label = require("slop.modules.learn.keys").label
  assert.equal("Space", label(" "))
  assert.equal("Space h", label(" h"))
  assert.equal("Space h", label("<space>h"))
  assert.equal("Tab h Space", label("\th "))
  assert.equal("a Space Space b", label("a  b"))
  assert.equal("Why tea? Enter", label("Why tea?<CR>"))
end)

it("handles multibyte practice commands and releases only workbook mappings", function()
  local slop = require("slop")
  package.loaded.slop_test_unicode = function(t)
    t.section("Practice")
    t.keys("unicode", "Keys", "Try a command", {
      { ":Slop ask café 一", "Type", "OK" },
      { "x", "Continue", "Finished" },
    })
  end
  slop.setup({ ai = false, learn = { save = false, course = "slop_test_unicode" } })
  local buf = slop.learn.open("unicode")
  h.feed(":Slop ask caféé<BS> 一<CR>")
  assert.matches("2/2", vim.fn.getline(6))
  vim.keymap.del("n", "é", { buffer = buf })
  vim.keymap.set("n", "一", "zz", { buffer = buf })
  h.feed("m")
  assert.matches("done", vim.fn.getline(1))
  assert.equal("zz", vim.fn.maparg("一", "n"))
  slop.learn.close()
end)

it("keeps navigation available if an optional practice key disappears", function()
  local slop = require("slop")
  package.loaded.slop_test_optional = function(t)
    t.section("Practice")
    t.keys("optional", "Keys", "Optional binding", {
      { "x", "Continue", "OK" },
      { "@color.toggle", "Toggle", "Finished", true },
    })
  end
  local opts = { ai = false, learn = { save = false, course = "slop_test_optional" } }
  opts.color = { keymaps = { toggle = "<F5>" } }
  slop.setup(opts)
  slop.learn.open("optional")
  opts.color = nil
  slop.setup(opts)
  h.feed("x")
  assert.matches("No key assigned", vim.fn.getline(7))
  h.feed("<Right>")
  assert.matches("done", vim.fn.getline(1))
  slop.learn.close()
end)

it("honors disabled mapping groups and a change to save while a lesson is open", function()
  local slop = require("slop")
  local path = vim.fs.joinpath(vim.fn.stdpath("state"), "slop", "learn.json")
  slop.setup({ learn = { save = true }, edit = { keymaps = { diff = false } } })
  local keys = require("slop.modules.learn.keys")
  assert.is_nil(keys.resolve("@missing.action"))
  assert.same({ "ga", true }, { keys.resolve("@edit.diff.accept") })
  slop.learn.open("start")
  local first = assert(h.read(path))
  slop.setup({ learn = { save = false } })
  slop.learn.open("move")
  h.feed("jj<CR>")
  assert.equal(first, h.read(path))
  slop.learn.close()
  slop.learn.open("move")
  slop.setup({ learn = { save = true } })
  h.feed("jj<CR>")
  assert.equal(first, h.read(path))
  slop.learn.close()
end)
