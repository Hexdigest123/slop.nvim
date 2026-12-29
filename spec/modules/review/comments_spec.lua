local h = require("helpers")
local api = vim.api

require("module_contract")("review", {
  keymap = "next",
  config = { api = { url = "http://127.0.0.1:9", model = "m", api_key = false } },
  exercise = function(review)
    local path = h.tmpdir("contract") .. "/a.txt"
    h.write(path, "one\n")
    vim.cmd.edit(path)
    assert.equal("number", type(review.comment("look at this")))
    assert.equal(1, #review.list())
  end,
})

describe("review comments", function()
  local dir, notes, slop, review, ns

  before_each(function()
    h.reset()
    vim.cmd("silent! %bwipeout!")
    vim.g.mapleader = " "
    notes = {}
    vim.notify = function(msg)
      notes[#notes + 1] = msg
    end
    dir = h.tmpdir("review")
    slop = require("slop")
    slop.setup({ ai = h.mock_api() })
    h.source_plugin()
    review = slop.review
    ns = require("slop.core.util").ns("review")
  end)
  after_each(function()
    slop.setup({ ai = false })
    vim.cmd("silent! %bwipeout!")
  end)

  local function open(name, lines)
    local path = dir .. "/" .. name
    if lines then
      h.write(path, table.concat(lines, "\n") .. "\n")
    end
    vim.cmd.edit(path)
    return api.nvim_get_current_buf(), path
  end
  --- What is shown in the buffer: "<first line>-<last line> <text>", without comments that are hidden.
  local function shown(buf)
    local out = {}
    for _, m in ipairs(api.nvim_buf_get_extmarks(buf or 0, ns, 0, -1, { details = true })) do
      if m[4].sign_text and not m[4].invalid then
        assert.equal("▎", vim.trim(m[4].sign_text))
        assert.equal("eol", m[4].virt_text_pos)
        out[#out + 1] = ("%d-%d %s"):format(m[2] + 1, m[4].end_row + 1, vim.trim(m[4].virt_text[1][1]))
      end
    end
    table.sort(out)
    return out
  end
  local function listed()
    return vim.tbl_map(function(c)
      return ("%s:%d-%d %s"):format(vim.fs.basename(c.path), c.first, c.last, c.text)
    end, review.list())
  end

  it("are added on the cursor line, a range or a selection, with a prompt or without", function()
    open("a.txt", { "one", "two", "three", "four" })
    api.nvim_win_set_cursor(0, { 2, 1 })
    vim.cmd("Slop review comment why two?")
    vim.cmd("3,4Slop review comment these |both")
    h.feed("ggVj<Space>ar")
    assert.equal("slopprompt", vim.bo.filetype)
    h.feed("ifirst line<CR>", "tx")
    assert.same({ "1-2 ● first line", "2-2 ● why two?", "3-4 ● these |both" }, shown())
    assert.same({ "a.txt:1-2 first line", "a.txt:2-2 why two?", "a.txt:3-4 these |both" }, listed())
    -- a comment of several lines shows its first one
    review.comment("a\tb\nc", { lines = { 4, 4 } })
    assert.equal("4-4 ● a b …", shown()[4])
    -- a cancelled prompt leaves nothing behind
    h.feed("<Space>ar")
    h.feed("<Esc><Esc>", "tx")
    assert.equal(4, #review.list())
    assert.same({}, api.nvim_buf_get_extmarks(0, require("slop.core.util").ns("review.prompt"), 0, -1, {}))
  end)

  it("open again in the prompt on their line, and are deleted there or all at once", function()
    open("a.txt", { "one", "two", "three" })
    vim.cmd("1,2Slop review comment old text")
    vim.cmd("3Slop review comment other")
    api.nvim_win_set_cursor(0, { 2, 0 })
    h.feed("<Space>ar")
    assert.same({ "old text" }, api.nvim_buf_get_lines(0, 0, -1, false))
    h.feed("ccnew text<CR>", "tx")
    assert.same({ "1-2 ● new text", "3-3 ● other" }, shown())
    vim.cmd("Slop review delete")
    assert.same({ "3-3 ● other" }, shown())
    vim.cmd("1Slop review delete")
    assert.matches("no review comment here %(1 elsewhere", notes[#notes])
    vim.cmd("Slop review delete everything")
    assert.matches("expected `all`", notes[#notes])
    vim.cmd("Slop review delete all")
    assert.same({}, shown())
    vim.cmd("Slop review list")
    assert.matches("no review comments", notes[#notes])
  end)

  it("exclude the untouched line after a characterwise exclusive selection", function()
    open("a.txt", { "one", "", "three" })
    local selection = vim.o.selection
    vim.o.selection = "exclusive"
    vim.cmd("normal! ggvj0")
    review.comment("first")
    vim.cmd("normal! ggVj")
    review.comment("both")
    vim.o.selection = selection
    assert.same({ "1-1 ● first", "1-2 ● both" }, shown())
  end)

  it("track the source while the comment prompt is open", function()
    local buf = open("a.txt", { "one", "two", "three" })
    review.comment(nil, { lines = { 2, 3 } })
    api.nvim_buf_set_lines(buf, 1, 1, false, { "above" })
    h.feed("inew<CR>", "tx")
    assert.same({ "3-4 ● new" }, shown())

    api.nvim_win_set_cursor(0, { 3, 0 })
    review.comment(nil, { buf = 0 })
    api.nvim_buf_set_lines(buf, 0, 0, false, { "zero" })
    h.feed("ccedited<CR>", "tx")
    assert.same({ "4-5 ● edited" }, shown())

    api.nvim_win_set_cursor(0, { 4, 0 })
    review.comment()
    review.delete(true)
    h.feed("cctoo late<CR>", "tx")
    assert.same({}, shown())

    review.comment(nil, { lines = { 4, 5 } })
    api.nvim_buf_set_lines(buf, 0, -1, false, { "one", "  two", "  three" })
    h.feed("iformatted<CR>", "tx")
    assert.same({ "2-3 ● formatted" }, shown())
  end)

  it("find draft lines after a reload and skip them if they disappeared", function()
    local buf, path = open("a.txt", { "one", "two", "three" })
    local function reload(text)
      review.comment(nil, { lines = { 1, 1 } })
      h.write(path, text)
      api.nvim_buf_call(buf, function()
        vim.cmd("edit!")
      end)
      h.feed("ireloaded<CR>", "tx")
    end
    reload("zero\none\ntwo\nthree\n")
    assert.same({ "2-2 ● reloaded" }, shown())
    reload("one\ntwo\nthree\n")
    assert.matches("lines to comment on were removed", notes[#notes])
    assert.same({ "1-1 ● reloaded" }, shown())

    review.comment(nil, { lines = { 2, 3 } })
    api.nvim_buf_set_lines(buf, 1, 3, true, {})
    api.nvim_buf_set_lines(buf, 1, 1, true, { "unrelated" })
    h.feed("igone<CR>", "tx")
    assert.same({ "1-1 ● reloaded" }, shown())
  end)

  it("go on files only", function()
    vim.cmd.enew()
    vim.cmd("Slop review comment x")
    assert.matches("comments go on files", notes[#notes])
    api.nvim_buf_set_name(0, "diffview:///repo/.git/abc/a.txt")
    vim.cmd("Slop review comment x")
    assert.matches("comments go on files", notes[#notes])
    open("a.txt", { "one" })
    review.comment("x", { lines = { 1, 2 } })
    assert.matches("no such lines", notes[#notes])
    assert.same({}, review.list())
  end)

  it("stay with their lines while the text around and in them changes, and come back with an undo", function()
    local buf = open("a.txt", { "one", "two", "three", "four", "five" })
    vim.cmd("2,3Slop review comment middle")
    vim.cmd("5Slop review comment last")
    api.nvim_win_set_cursor(0, { 2, 0 })
    h.feed("Oabove<Esc>")
    h.feed("jjobelow<Esc>")
    assert.same({ "3-4 ● middle", "7-7 ● last" }, shown())
    -- a line that is typed anew is still the one that was commented on
    api.nvim_win_set_cursor(0, { 7, 0 })
    h.feed("ccfive<Esc>")
    assert.same({ "3-4 ● middle", "7-7 ● last" }, shown())
    -- replaced as a whole, as formatters do it
    api.nvim_buf_set_lines(buf, 2, 4, false, { "  two", "  three", "  and more" })
    vim.cmd("let &undolevels = &undolevels") -- an undo step of its own
    api.nvim_exec_autocmds("TextChanged", { buffer = buf })
    assert.same({ "a.txt:3-4 middle", "a.txt:8-8 last" }, listed())
    assert.same({ "3-4 ● middle", "8-8 ● last" }, shown())
    -- deleted: gone, until the lines are back
    vim.cmd("3,4delete")
    api.nvim_exec_autocmds("TextChanged", { buffer = buf })
    assert.same({ "a.txt:6-6 last" }, listed())
    vim.cmd("silent undo")
    api.nvim_exec_autocmds("TextChanged", { buffer = buf })
    assert.same({ "a.txt:3-4 middle", "a.txt:8-8 last" }, listed())
    vim.cmd("silent %delete")
    assert.same({}, listed())
    vim.cmd("silent undo")
    assert.same({ "a.txt:3-4 middle", "a.txt:8-8 last" }, listed())
  end)

  it("find their lines again when the file was changed elsewhere, closed or renamed", function()
    local buf, path = open("a.txt", { "one", "two", "three", "two" })
    vim.cmd("2,3Slop review comment middle")
    vim.cmd("4Slop review comment second two")
    h.write(path, "zero\nzero\none\n\ttwo\nthree\ntwo\n")
    vim.cmd("edit!")
    assert.same({ "4-5 ● middle", "6-6 ● second two" }, shown())
    h.write(path, "one\ntwo\nthree\ntwo\n")
    vim.uv.fs_utime(path, os.time() + 10, os.time() + 10)
    vim.o.autoread = true
    vim.cmd("checktime")
    assert.same({ "2-3 ● middle", "4-4 ● second two" }, shown())
    -- closed, changed and opened again; a line that is gone leaves its comment where it was
    vim.cmd.enew()
    vim.cmd.bdelete(buf)
    assert.same({ "a.txt:2-3 middle", "a.txt:4-4 second two" }, listed())
    h.write(path, "two\nthree\nfour\nfive\n")
    open("a.txt")
    assert.same({ "1-1 ● second two", "1-2 ● middle" }, shown())
    vim.cmd("silent saveas " .. dir .. "/b.txt")
    assert.same({ "b.txt:1-2 middle", "b.txt:1-1 second two" }, listed())
    -- a comment on a deleted line does not outlive its buffer
    vim.cmd("silent 1,2delete")
    vim.cmd("bdelete!")
    assert.same({}, listed())
  end)

  it("keep the first occurrence of repeated lines on reload and recover after undoing the reload", function()
    local buf = open("a.txt", { "same", "x", "", "same", "x", "end" })
    vim.cmd("1Slop review comment first")
    vim.cmd("6Slop review comment last")
    vim.cmd("edit!")
    assert.same({ "1-1 ● first", "6-6 ● last" }, shown())
    api.nvim_buf_set_lines(buf, 1, 5, false, {})
    assert.same({ "a.txt:1-1 first", "a.txt:2-2 last" }, listed())
    vim.cmd("edit!")
    assert.same({ "1-1 ● first", "6-6 ● last" }, shown())
    vim.cmd("silent undo")
    assert.same({ "a.txt:1-1 first", "a.txt:2-2 last" }, listed())
  end)

  it("are reached with ]r and [r and listed in quickfix, across files", function()
    open("b.txt", { "one", "two", "three" })
    vim.cmd("1Slop review comment b1")
    vim.cmd("3Slop review comment b3")
    open("a.txt", { "one" })
    h.feed("]r")
    assert.matches("no review comment in this file %(:Slop review list has 2%)", notes[#notes])
    vim.cmd("1Slop review comment a1")
    open("b.txt")
    api.nvim_win_set_cursor(0, { 2, 0 })
    local function go(keys)
      h.feed(keys)
      return api.nvim_win_get_cursor(0)[1]
    end
    assert.equal(3, go("]r"))
    assert.equal(1, go("]r"))
    assert.equal(3, go("[r"))
    vim.cmd("Slop review list")
    assert.equal("quickfix", vim.bo.buftype)
    local list = vim.tbl_map(function(item)
      return { vim.fs.basename(api.nvim_buf_get_name(item.bufnr)), item.lnum, item.text }
    end, vim.fn.getqflist())
    assert.same({ { "a.txt", 1, "a1" }, { "b.txt", 1, "b1" }, { "b.txt", 3, "b3" } }, list)
  end)

  it("leave ]r and [r to Neovim's rare words in a file without any", function()
    open("a.txt", { "one", "two slopword", "three" })
    vim.wo.spell = true
    vim.cmd("silent spellrare! slopword")
    local function go(keys)
      h.feed(keys)
      return api.nvim_win_get_cursor(0)
    end
    assert.same({ 2, 4 }, go("]r"))
    api.nvim_win_set_cursor(0, { 3, 0 })
    assert.same({ 2, 4 }, go("[r"))
    vim.cmd("3Slop review comment x")
    assert.same({ 3, 0 }, go("]r"))
    assert.same({}, notes)
    vim.cmd("Slop review delete all")
    vim.cmd("Slop review next")
    assert.matches("no review comment in this file", notes[#notes])
    vim.wo.spell = false
  end)

  it("survive a new setup() and a switch of the provider, but not the end of the module", function()
    local profiles = { other = { api = { url = "http://127.0.0.1:9", model = "o", api_key = false } } }
    open("a.txt", { "one" })
    vim.cmd("Slop review comment keep me")
    slop.setup({ ai = vim.tbl_extend("force", h.mock_api(), { profiles = profiles }) })
    slop.provider.switch("other")
    assert.same({ "1-1 ● keep me" }, shown())
    require("slop.core.registry").disable("review")
    assert.same({}, shown())
    slop.config.set_enabled("review", nil)
  end)
end)
