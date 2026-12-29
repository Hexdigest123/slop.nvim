local h = require("helpers")
local api = vim.api
local path = vim.fs.joinpath(vim.fn.stdpath("state"), "slop", "learn.json")

require("module_contract")("learn", { config = { save = false } })

local function feedback()
  local ns = api.nvim_get_namespaces()["slop.learn.feedback"]
  local sign, text
  for _, mark in ipairs(api.nvim_buf_get_extmarks(0, ns, 0, -1, { details = true })) do
    local opts = mark[4]
    sign = opts.sign_text or sign
    if opts.virt_lines then
      text = opts.virt_lines[2][1][1]
    end
  end
  return vim.trim(sign), text
end

local function setup(opts)
  require("slop").setup({ ai = false, learn = opts or { save = false } })
  h.source_plugin()
end

describe("Slop learn", function()
  local notify
  before_each(function()
    h.reset()
    notify = vim.notify
    vim.fn.delete(path)
  end)

  after_each(function()
    local view = package.loaded["slop.modules.learn.workbook"]
    if view then
      view.close()
    end
    vim.notify = notify
    package.loaded.learn_test_course = nil
    h.reset()
  end)

  it("completes topics for every module without opening the workbook", function()
    setup()
    local topics = vim.fn.getcompletion("Slop learn ", "cmdline")
    for name in pairs(require("slop.manifest")) do
      assert.truthy(vim.tbl_contains(topics, name), name)
    end
    assert.same({ "marks" }, vim.fn.getcompletion("Slop learn open marks", "cmdline"))
    assert.is_nil(package.loaded["slop.modules.learn.workbook"])
    assert.is_false(require("slop.core.registry").is_loaded("learn"))
    assert.is_nil(h.read(path))
  end)

  it("uses a single scratch tab and leaves the original edits and cursor alone", function()
    setup()
    vim.cmd.enew()
    api.nvim_buf_set_lines(0, 0, -1, false, { "work in progress" })
    api.nvim_win_set_cursor(0, { 1, 3 })
    local source, tabs = api.nvim_get_current_buf(), #api.nvim_list_tabpages()
    vim.cmd("Slop learn")
    local buf = api.nvim_get_current_buf()
    assert.equal("nofile", vim.bo.buftype)
    assert.equal("slop-learn", vim.bo.filetype)
    assert.is_false(vim.bo.buflisted)
    assert.is_false(vim.bo.swapfile)
    assert.is_false(vim.b.slop_complete)
    vim.cmd("Slop learn")
    assert.equal(tabs + 1, #api.nvim_list_tabpages())
    assert.equal(buf, api.nvim_get_current_buf())
    h.feed("q")
    assert.is_false(api.nvim_buf_is_valid(buf))
    assert.equal(tabs, #api.nvim_list_tabpages())
    assert.equal(source, api.nvim_get_current_buf())
    assert.same({ 1, 3 }, api.nvim_win_get_cursor(0))
    assert.equal("work in progress", api.nvim_get_current_line())
    assert.is_true(vim.bo.modified)
    assert.is_nil(h.read(path))
    vim.cmd("enew!")
  end)

  it("checks real edits, shows a hint, retries and checks cursor movement", function()
    setup()
    vim.cmd("Slop learn")
    h.feed("lxx?")
    local sign, text = feedback()
    assert.equal("✗", sign)
    assert.matches("last p", text)
    h.feed("R")
    assert.equal("Slopp is ready.", api.nvim_get_current_line())
    h.feed("x")
    api.nvim_exec_autocmds("TextChanged", { buffer = 0 })
    assert.equal("✓", feedback())
    h.feed("<CR>")
    assert.equal("tea", api.nvim_get_current_line())
    h.feed("j<CR>")
    assert.equal("✗", feedback())
    h.feed("j<CR>")
    assert.equal("✓", feedback())
    h.feed("<CR>ihot <Esc>")
    assert.equal("Make hot tea.", api.nvim_get_current_line())
    assert.equal("✓", feedback())
    h.feed("m")
    assert.matches("3 of", vim.fn.getline(1))
    h.feed("j<CR>")
    assert.matches("Try a command", vim.fn.getline(2))
    h.feed("<Left>")
    assert.equal("Make tea.", api.nvim_get_current_line())
  end)

  it("checks a practice command without running any Ex input", function()
    setup()
    vim.cmd("Slop learn learn")
    h.feed(":let g:learn_executed = 1<CR>")
    assert.is_nil(vim.g.learn_executed)
    local sign, message = feedback()
    assert.equal("✗", sign)
    assert.matches("Try again", message)
    h.feed(":Slop modulez<BS>s<CR>")
    assert.matches("2/3", vim.fn.getline(6))
    h.feed(":help slop<CR>:Tutor<CR>")
    assert.equal("✓", feedback())
    h.feed(":Slop learn marks<CR>")
    assert.matches("Keep a file close", vim.fn.getline(2))
    h.feed(":q<CR>")
    assert.not_equal("slop-learn", vim.bo.filetype)
  end)

  it("blocks real mappings even when a whole sequence arrives at once", function()
    local calls = 0
    local function hit()
      calls = calls + 1
    end
    vim.keymap.set("n", "<leader>h", hit)
    vim.keymap.set("n", "<leader>GP", hit)
    setup()
    vim.cmd("Slop learn marks")
    h.feed("<leader>GP")
    assert.equal(0, calls)
    h.feed("R<leader>h<C-e><C-e><leader>1")
    assert.equal(0, calls)
    assert.equal("✓", feedback())
    h.feed("q<leader>h")
    assert.equal(1, calls)
    vim.keymap.del("n", "<leader>h")
    vim.keymap.del("n", "<leader>GP")
  end)

  it("stores progress only, reopens it and resets it", function()
    setup({ save = true })
    vim.cmd("Slop learn move")
    h.feed("jj<CR><Right>iunsaved text<Esc>q")
    local data = vim.json.decode(h.read(path))
    assert.same({ topic = "write", done = { move = true } }, data)
    vim.cmd("Slop learn")
    assert.equal("Make tea.", api.nvim_get_current_line())
    vim.cmd("Slop learn list")
    assert.matches("1 of", vim.fn.getline(1))
    vim.cmd("Slop learn reset")
    assert.equal("Slopp is ready.", api.nvim_get_current_line())
    assert.same({}, vim.json.decode(h.read(path)).done)
    h.feed("q")
    h.write(path, "{bad json")
    vim.cmd("Slop learn")
    assert.equal("Slopp is ready.", api.nvim_get_current_line())
  end)

  it("closes on teardown and rejects an unknown topic without opening a tab", function()
    setup()
    local warning
    vim.notify = function(msg)
      warning = msg
    end
    local source = api.nvim_get_current_buf()
    vim.cmd("Slop learn nope")
    assert.matches("Slop learn list", warning)
    assert.equal(source, api.nvim_get_current_buf())
    vim.cmd("Slop learn marks")
    local buf = api.nvim_get_current_buf()
    vim.cmd("Slop modules disable learn")
    assert.is_false(api.nvim_buf_is_valid(buf))
    assert.equal(source, api.nvim_get_current_buf())
    assert.same({}, vim.fn.getcompletion("Slop learn ", "cmdline"))
  end)

  it("adds a personal course to completion and rolls back a broken course", function()
    package.loaded.learn_test_course = function(t)
      t.section("Local")
      t.keys("my-key", "Local key", "A test.", { { "abc", "Press abc.", "OK" } })
    end
    setup({ save = false, course = "learn_test_course" })
    assert.same({ "my-key" }, vim.fn.getcompletion("Slop learn my-", "cmdline"))
    vim.cmd("Slop learn")
    local _, hint = feedback()
    assert.matches("Slop learn my%-key", hint)
    h.feed("x<CR>")
    assert.equal("tea", api.nvim_get_current_line())
    vim.cmd("Slop learn my-key")
    h.feed("abc")
    assert.equal("✓", feedback())
    h.feed("<CR>")
    assert.matches("done", vim.fn.getline(1))
    local add = package.loaded.learn_test_course
    package.loaded.learn_test_course = function(t)
      add(t)
      t.keys("marks", "Duplicate", "Must fail.", {})
    end
    vim.notify = function() end
    local book = require("slop.modules.learn.book").build()
    assert.is_nil(book.index["my-key"])
    assert.truthy(book.index.marks)
  end)

  it("can finish every built-in page with AI disabled", function()
    setup()
    local keys = require("slop.modules.learn.keys")
    local book = require("slop.modules.learn.book").build()
    local edits = {
      start = "x",
      write = "ihot <Esc>",
      options = "ciwtrue<Esc>",
      remap = "rs",
      ["sort-marks"] = "ddp",
      todo = "i:<Esc>",
      color = "r0lrf",
      arguments = "A}<Esc>",
      rest = "C{{drink}}<Esc>",
      offline = "ciwfalse<Esc>",
    }
    vim.cmd("Slop learn")
    for _, page in ipairs(book.pages) do
      assert.equal(page.title, vim.trim(vim.fn.getline(2)), page.id)
      if page.steps then
        for i, step in ipairs(page.steps) do
          assert.matches(i .. "/" .. #page.steps, vim.fn.getline(6), page.id)
          local seq = keys.resolve(step[1])
          h.feed(seq .. (seq:sub(1, 1) == ":" and "<CR>" or ""))
        end
      elseif page.row then
        h.feed(string.rep("j", page.row - 1) .. "<CR>")
      else
        assert.truthy(edits[page.id], "Need keys for " .. page.id)
        h.feed(edits[page.id])
        api.nvim_exec_autocmds("TextChanged", { buffer = 0 })
      end
      local sign, msg = feedback()
      assert.equal("✓", sign, page.id .. ": " .. msg)
      h.feed("<CR>")
    end
    assert.matches(#book.pages .. " of " .. #book.pages .. " done", vim.fn.getline(1))
    for _, name in ipairs({ "term", "command", "rest", "ask", "edit", "commit", "review", "marks", "hello" }) do
      assert.is_false(require("slop.core.registry").is_loaded(name), name)
    end
  end)
end)
