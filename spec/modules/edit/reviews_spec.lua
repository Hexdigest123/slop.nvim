local h = require("helpers")
local api = vim.api

describe("edit review navigation", function()
  local edit, diff, notes, dir, hidden, select

  local function buffer(name, lines)
    local b = api.nvim_create_buf(true, false)
    api.nvim_buf_set_name(b, dir .. "/" .. name)
    api.nvim_buf_set_lines(b, 0, -1, false, lines)
    vim.bo[b].modified = false
    return b
  end

  before_each(function()
    h.reset()
    vim.cmd("silent! %bwipeout!")
    dir = h.tmpdir("edit-reviews")
    vim.cmd.cd(dir)
    hidden, select = vim.o.hidden, vim.ui.select
    notes = {}
    vim.notify = function(msg)
      notes[#notes + 1] = msg
    end
    require("slop").setup({ ui = { picker = "builtin" } })
    h.source_plugin()
    edit = require("slop").edit
    diff = require("slop.core.ui.diff")
  end)

  after_each(function()
    vim.o.hidden, vim.ui.select = hidden, select
    vim.cmd.stopinsert()
    diff.close_all()
  end)

  it("lists reviews from outside Edit and jumps to the first live pending hunk", function()
    local a = buffer("one.lua", { "a" })
    local b = buffer("two.lua", { "before", "b", "between", "c" })
    local first = diff.show(a, { 0, 1 }, { "A" })
    local second = diff.show(b, { 0, 4 }, { "before", "B", "between", "C" })
    assert.same({}, edit.requests())
    local list = edit.reviews()
    assert.equal(2, #list)
    assert.same({ id = second.id, buf = b, name = "two.lua", range = { 0, 4 }, line = 1, count = 2 }, list[2])
    assert.truthy(vim.tbl_contains(vim.fn.getcompletion("Slop edit ", "cmdline"), "reviews"))
    vim.cmd("Slop edit reviews")
    -- Decide a hunk and move the other one while the builtin picker is open.
    assert.is_true(second:accept(1))
    api.nvim_buf_set_lines(b, 0, 0, false, { "added" })
    h.feed("<C-n><CR>")
    assert.truthy(vim.wait(1000, function()
      return api.nvim_get_current_buf() == b
    end))
    assert.same({ 5, 0 }, api.nvim_win_get_cursor(0))
    assert.equal(1, edit.reviews()[2].count)
    assert.is_true(edit.jump_review(first.id))
    assert.equal(a, api.nvim_get_current_buf())
    assert.same({ 1, 0 }, api.nvim_win_get_cursor(0))
    assert.is_true(first:is_active())
    assert.is_true(second:is_active())
  end)

  it("keeps titles, source lines, blocked names and tokens out of picker items", function()
    local token = "ghp_" .. ("x"):rep(36)
    for _, name in ipairs({ ".env", token .. ".lua", "safe.lua" }) do
      local b = buffer(name, { "private-source" })
      diff.show(b, { 0, 1 }, { "private-proposal" }, { title = "private-instruction" })
    end
    local picker = edit.pick_review()
    local display = api.nvim_buf_get_lines(picker._bufs.list, 0, -1, false)
    local items = vim.inspect({ edit.reviews(), picker._state.matches, display })
    assert.falsy(items:find("private-", 1, true))
    assert.falsy(items:find(".env", 1, true))
    assert.falsy(items:find(token, 1, true))
    assert.matches("protected buffer", display[1])
    assert.matches("safe%.lua:1 · 1 hunk", display[3])
    picker.close()
    assert.equal(3, #edit.reviews())
  end)

  it("keeps the current split when both windows show the selected review", function()
    local b = buffer("split.lua", { "a", "b", "c" })
    api.nvim_set_current_buf(b)
    local above = api.nvim_get_current_win()
    diff.show(b, { 1, 2 }, { "B" })
    api.nvim_win_set_cursor(above, { 1, 0 })
    vim.cmd("belowright split")
    local here = api.nvim_get_current_win()
    api.nvim_win_set_cursor(here, { 3, 0 })
    edit.pick_review()._accept()
    assert.truthy(vim.wait(1000, function()
      return api.nvim_get_current_buf() == b and api.nvim_win_get_cursor(0)[1] == 2
    end))
    assert.equal(here, api.nvim_get_current_win())
    assert.same({ 1, 0 }, api.nvim_win_get_cursor(above))
  end)

  it("declines a stale choice even when another review occupies the same rows", function()
    local current = api.nvim_get_current_buf()
    local b = buffer("a.lua", { "before", "old" })
    local old = diff.show(b, { 1, 2 }, { "first" })
    local picker = edit.pick_review()
    old:accept_all()
    local new = diff.show(b, { 1, 2 }, { "second" })
    picker._accept()
    assert.truthy(vim.wait(1000, function()
      return (notes[#notes] or ""):find("no longer pending") ~= nil
    end))
    assert.equal(current, api.nvim_get_current_buf())
    assert.is_true(new:is_active())
    assert.is_false(edit.jump_review(old.id))
    new:accept_all()
    assert.is_nil(edit.pick_review())
    assert.matches("No pending", notes[#notes])
  end)

  it("can format a wiped choice and never reloads its old buffer", function()
    require("slop").setup({ ui = { picker = "select" } })
    local current = api.nvim_get_current_buf()
    local b = buffer("wiped.lua", { "one" })
    diff.show(b, { 0, 1 }, { "two" })
    local entries, format, choose
    vim.ui.select = function(items, opts, cb)
      entries, format, choose = items, opts.format_item, cb
    end
    edit.pick_review()
    api.nvim_buf_delete(b, { force = true })
    assert.matches("wiped%.lua", format(entries[1]))
    choose(entries[1])
    assert.truthy(vim.wait(1000, function()
      return (notes[#notes] or ""):find("no longer pending") ~= nil
    end))
    assert.equal(current, api.nvim_get_current_buf())
    assert.is_false(api.nvim_buf_is_valid(b))
  end)

  it("preserves a modified nohidden buffer and finds EOF deletions even without a range", function()
    local current = api.nvim_get_current_buf()
    api.nvim_set_current_line("unsaved")
    vim.o.hidden = false
    local b = buffer("eof.lua", { "a", "b", "c" })
    local hd = diff.show(b, { 2, 3 }, {})
    hd.range = function()
      return nil
    end
    local picker = edit.pick_review()
    assert.matches("eof%.lua:%?", api.nvim_buf_get_lines(picker._bufs.list, 0, 1, false)[1])
    picker._accept()
    assert.truthy(vim.wait(1000, function()
      return api.nvim_get_current_buf() == b
    end))
    assert.same({ 2, 0 }, api.nvim_win_get_cursor(0))
    assert.equal("unsaved", api.nvim_buf_get_lines(current, 0, 1, false)[1])
    assert.is_true(vim.bo[current].modified)
    hd.range = nil
  end)

  it("reports an unavailable file window without applying or dropping the review", function()
    local current = api.nvim_get_current_buf()
    local b = buffer("elsewhere.lua", { "one" })
    local hd = diff.show(b, { 0, 1 }, { "two" })
    require("slop.core.util").focus_file_window = function()
      return false, "E36: no space"
    end
    assert.is_false(edit.jump_review(hd.id))
    assert.matches("E36", notes[#notes])
    assert.equal(current, api.nvim_get_current_buf())
    assert.is_true(hd:is_active())
  end)
end)
