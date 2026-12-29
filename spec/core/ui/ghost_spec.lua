local h = require("helpers")

describe("core.ui.ghost", function()
  local ghost, buf, ns
  local api = vim.api

  local function marks()
    return api.nvim_buf_get_extmarks(buf, ns, 0, -1, { details = true })
  end

  local function lines()
    return api.nvim_buf_get_lines(buf, 0, -1, false)
  end

  before_each(function()
    h.reset()
    vim.notify = function() end
    ghost = require("slop.core.ui.ghost")
    ns = require("slop.core.util").ns("ghost")
    vim.cmd("enew!")
    buf = api.nvim_get_current_buf()
    vim.bo[buf].undolevels = 1000
    vim.keymap.set("i", "<F2>", function()
      ghost.accept()
    end)
    vim.keymap.set("i", "<F3>", function()
      ghost.accept_word()
    end)
    vim.keymap.set("i", "<F4>", function()
      ghost.accept_line()
    end)
    vim.keymap.set("i", "<F5>", function()
      ghost.accept_n_lines(2)
    end)
  end)

  it("renders inline virt_text + virt_lines with hl_mode combine and a counter", function()
    api.nvim_buf_set_lines(buf, 0, -1, false, { "local x = ", "" })
    ghost.show(buf, 0, 10, "foo(\n\tbar)\nbaz", { counter = { 1, 3 }, id = "t1" })
    local m = marks()
    assert.equal(1, #m)
    local d = m[1][4]
    assert.equal(0, m[1][2])
    assert.equal(10, m[1][3])
    assert.equal("inline", d.virt_text_pos)
    assert.equal("combine", d.hl_mode)
    assert.equal("foo(", d.virt_text[1][1])
    assert.equal("SlopGhost", d.virt_text[1][2])
    assert.equal(2, #d.virt_lines)
    assert.equal(string.rep(" ", vim.bo[buf].tabstop) .. "bar)", d.virt_lines[1][1][1])
    assert.equal(" (1/3)", d.virt_lines[2][2][1])
    assert.equal("SlopGhostCounter", d.virt_lines[2][2][2])
    local st = ghost.get(buf)
    assert.equal("t1", st.id)
    assert.equal("foo(\n\tbar)\nbaz", st.text)
    assert.is_true(ghost.is_visible(buf))
    -- replacing keeps one mark
    ghost.show(buf, 0, 10, "zzz", { counter = "[x]", loading = true })
    assert.equal(1, #marks())
    assert.equal(" [x] …", marks()[1][4].virt_text[2][1])
  end)

  it("clear removes the mark and calls on_clear once", function()
    api.nvim_buf_set_lines(buf, 0, -1, false, { "a" })
    local reasons = {}
    ghost.show(buf, 0, 1, "bc", {
      on_clear = function(r)
        reasons[#reasons + 1] = r
      end,
    })
    ghost.clear(buf)
    ghost.clear(buf)
    assert.equal(0, #marks())
    assert.is_false(ghost.is_visible(buf))
    assert.are.same({ "clear" }, reasons)
    assert.is_false(ghost.accept(buf))
    assert.is_false(ghost.accept_word(buf))
  end)

  it("releases a lost suggestion once, even after a failed replacement or buffer unload", function()
    local reasons = {}
    local function show()
      ghost.show(buf, 0, 0, "one", {
        id = 1,
        on_clear = function(reason)
          reasons[#reasons + 1] = reason
        end,
      })
    end
    show()
    ghost.show(buf, 100, 0, "two", { id = 2 })
    assert.same({ "clear" }, reasons)
    show()
    api.nvim_buf_delete(buf, { force = true })
    assert.same({ "clear", "clear" }, reasons)
    assert.is_false(ghost.accept(buf))
  end)

  it("lets a key fall through after the line holding the suggestion was deleted at EOF", function()
    api.nvim_buf_set_lines(buf, 0, -1, false, { "a", "b" })
    ghost.show(buf, 1, 1, "c")
    api.nvim_buf_set_lines(buf, 1, -1, false, {})
    assert.is_false(ghost.accept(buf))
    assert.same({ "a" }, lines())
    assert.same({}, marks())
  end)

  it("position follows edits before the mark", function()
    api.nvim_buf_set_lines(buf, 0, -1, false, { "one", "two" })
    ghost.show(buf, 1, 3, "!")
    api.nvim_buf_set_lines(buf, 0, 0, false, { "zero" })
    local st = ghost.get(buf)
    assert.equal(2, st.row)
    assert.equal(3, st.col)
  end)

  it("split_len: word / line / lines", function()
    assert.equal(4, ghost.split_len("foo bar", "word"))
    assert.equal(6, ghost.split_len("  .foo\n bar", "word"))
    assert.equal(3, ghost.split_len("foo\nbar", "lines", 1))
    assert.equal(4, ghost.split_len("\nbar\nbaz", "lines", 1))
    assert.equal(7, ghost.split_len("foo\nbar\nbaz", "lines", 2))
    assert.equal(11, ghost.split_len("foo\nbar\nbaz", "lines", 9))
    assert.equal(5, ghost.split_len("hello", "all"))
  end)

  it("accept (insert mode) inserts at the mark, moves the cursor, is one undo step", function()
    api.nvim_buf_set_lines(buf, 0, -1, false, { "foo)" })
    api.nvim_win_set_cursor(0, { 1, 3 })
    local accepted
    vim.keymap.set("i", "<F6>", function()
      ghost.show(buf, 0, vim.fn.col(".") - 1, "(a,\n  b", {
        on_accept = function(text, kind)
          accepted = { text, kind, vim.fn.mode() }
        end,
      })
    end)
    h.feed("i x<BS><F6><F2>Z<Esc>")
    assert.are.same({ "foo (a,", "  bZ)" }, lines())
    assert.are.same({ "(a,\n  b", "all", "i" }, accepted)
    assert.is_false(ghost.is_visible(buf))
    vim.cmd("normal! u")
    assert.are.same({ "foo )" }, lines())
  end)

  it("partial accepts keep the remainder at the cursor", function()
    api.nvim_buf_set_lines(buf, 0, -1, false, { "" })
    local snaps = {}
    vim.keymap.set("i", "<F6>", function()
      ghost.show(buf, 0, 0, "local foo = 1\nlocal bar = 2\nreturn foo", {})
    end)
    vim.keymap.set("i", "<F9>", function()
      local st = ghost.get(buf)
      snaps[#snaps + 1] = { lines(), st and st.text or false, api.nvim_win_get_cursor(0) }
    end)
    h.feed("i<F6><F3><F3><F9><F4><F9><F4><F9><F5><F9><Esc>")
    assert.are.same({ { "local foo " }, "= 1\nlocal bar = 2\nreturn foo", { 1, 10 } }, snaps[1])
    assert.are.same({ { "local foo = 1" }, "\nlocal bar = 2\nreturn foo", { 1, 13 } }, snaps[2])
    assert.are.same({ { "local foo = 1", "local bar = 2" }, "\nreturn foo", { 2, 13 } }, snaps[3])
    assert.are.same({ { "local foo = 1", "local bar = 2", "return foo" }, false, { 3, 10 } }, snaps[4])
  end)

  it("accepts in normal mode (commit message at line 1)", function()
    api.nvim_buf_set_lines(buf, 0, -1, false, { "", "# comment" })
    api.nvim_win_set_cursor(0, { 1, 0 })
    ghost.show(buf, 0, 0, { "feat: x", "", "body" }, { id = "commit" })
    assert.is_true(ghost.accept(buf))
    assert.are.same({ "feat: x", "", "body", "# comment" }, lines())
    assert.same({ 3, 3 }, api.nvim_win_get_cursor(0))
    vim.cmd("normal! u")
    assert.are.same({ "", "# comment" }, lines())
  end)

  it("a Normal-mode accept puts the cursor on the first byte of a multibyte last character", function()
    for _, case in ipairs({
      { "feat: café", 9 }, -- "é" is bytes 9-10
      { "fix: cafe\204\129", 8 }, -- "e" + U+0301 COMBINING ACUTE ACCENT: one character, bytes 8-10
    }) do
      api.nvim_buf_set_lines(buf, 0, -1, false, { "" })
      api.nvim_win_set_cursor(0, { 1, 0 })
      ghost.show(buf, 0, 0, case[1])
      assert.is_true(ghost.accept(buf))
      assert.same({ 1, case[2] }, api.nvim_win_get_cursor(0), case[1])
    end
    -- typing there must not split the character
    h.feed("iX<Esc>", "nx")
    assert.are.same({ "fix: cafXe\204\129" }, lines())
  end)

  it("expands tabs to the next tab stop, as the accepted text will be shown", function()
    vim.bo[buf].tabstop = 8
    api.nvim_buf_set_lines(buf, 0, -1, false, { "\tab", "" })
    ghost.show(buf, 0, 3, "c\td\nx\ty\n\tz")
    local d = marks()[1][4]
    -- "\tab" is 10 cells wide: "c" ends at cell 11, its tab reaches the stop at 16
    assert.equal("c     d", d.virt_text[1][1])
    assert.equal("x       y", d.virt_lines[1][1][1])
    assert.equal("        z", d.virt_lines[2][1][1])
    assert.is_true(ghost.accept(buf))
    assert.are.same({ "\tabc\td", "x\ty", "\tz", "" }, lines())
  end)

  it("accept keeps a buffer-local 'undolevels' local and leaves the global one alone", function()
    local global = vim.go.undolevels
    vim.bo[buf].undolevels = -1 -- e.g. a big-file helper; slop's own scratch buffers do the same
    api.nvim_buf_set_lines(buf, 0, -1, false, { "x = " })
    ghost.show(buf, 0, 4, "1")
    assert.is_true(ghost.accept(buf))
    assert.are.same({ "x = 1" }, lines())
    assert.equal(global, vim.go.undolevels)
    assert.equal(-1, vim.bo[buf].undolevels)
  end)

  it("accepting with the popup menu open ends its completion: <C-e>, <C-n>, <C-p> keep the accepted text", function()
    local saved = vim.o.completeopt
    vim.o.completeopt = "menu,noselect"
    for _, key in ipairs({ "<C-e>", "<C-n>", "<C-p>" }) do
      api.nvim_buf_set_lines(buf, 0, -1, false, { "x = " })
      local modes = {}
      vim.keymap.set("i", "<F6>", function()
        ghost.show(buf, 0, 4, "foo(bar)")
        vim.fn.complete(vim.fn.col("."), { "alpha", "beta" }) -- the menu, nothing selected
      end)
      vim.keymap.set("i", "<F7>", function()
        modes[#modes + 1] = api.nvim_get_mode().mode .. vim.fn.pumvisible()
      end)
      -- (the empty completion that closes the menu stayed active: the next menu key went back to "x = ")
      h.feed("A<F6><F7><F2><F7>" .. key .. "<Esc>")
      assert.are.same({ "x = foo(bar)" }, lines(), key)
      assert.are.same({ "ic1", "i0" }, modes, key)
    end
    vim.o.completeopt = saved
  end)

  it("accept under textlock (an <expr> mapping) inserts right after it, before the keys typed since", function()
    api.nvim_buf_set_lines(buf, 0, -1, false, { "x = " })
    local ret, accepted
    vim.keymap.set("i", "<F6>", function()
      ghost.show(buf, 0, 4, "foo(bar)\nmore", {
        on_accept = function(text, kind)
          accepted = { text, kind }
        end,
      })
    end)
    vim.keymap.set("i", "<F7>", function()
      ret = ghost.accept_line() -- E565 here: the text cannot be changed while the mapping is evaluated
      return ""
    end, { expr = true })
    h.feed("A<F6><F7>;<Esc>")
    assert.is_true(ret)
    assert.are.same({ "x = foo(bar);" }, lines())
    assert.are.same({ "foo(bar)", "line" }, accepted)
    assert.equal("\nmore", ghost.get(buf).text)
  end)

  it("a suggestion that cannot be inserted stays", function()
    api.nvim_buf_set_lines(buf, 0, -1, false, { "x = " })
    ghost.show(buf, 0, 4, "1")
    vim.bo[buf].modifiable = false
    assert.is_true(ghost.accept(buf)) -- (the error is logged)
    assert.are.same({ "x = " }, lines())
    assert.equal("1", ghost.get(buf).text)
    assert.equal(1, #marks())
    vim.bo[buf].modifiable = true
    assert.is_true(ghost.accept(buf))
    assert.are.same({ "x = 1" }, lines())
    assert.is_false(ghost.is_visible(buf))
  end)

  it("above = true draws every line above the row, nothing inline, and inserts at (row, col) all the same", function()
    api.nvim_buf_set_lines(buf, 0, -1, false, { "old subject", "# comment" })
    ghost.show(buf, 0, 0, { "feat: x", "", "\tbody" }, { above = true, counter = { 1, 2 }, id = "c" })
    local m = marks()
    assert.equal(1, #m)
    assert.are.same({ 0, 0 }, { m[1][2], m[1][3] })
    local d = m[1][4]
    assert.is_true(d.virt_lines_above)
    assert.is_nil(d.virt_text)
    assert.equal(3, #d.virt_lines)
    assert.equal("feat: x", d.virt_lines[1][1][1])
    assert.equal(string.rep(" ", vim.bo[buf].tabstop) .. "body", d.virt_lines[3][1][1])
    assert.equal(" (1/2)", d.virt_lines[3][2][1])
    -- lines above the first buffer line are filler lines: a window with line 1 at its top needs 'topfill' for them
    assert.equal(3, vim.fn.winsaveview().topfill)
    assert.equal("feat: x\n\n\tbody", ghost.get(buf).text)
    -- partial accept: the first line goes to (row, col), the rest stays above
    assert.is_true(ghost.accept_line(buf))
    assert.are.same({ "feat: xold subject", "# comment" }, lines())
    assert.equal("\n\n\tbody", ghost.get(buf).text)
    assert.is_true(marks()[1][4].virt_lines_above)
    assert.is_true(ghost.accept(buf))
    assert.are.same({ "feat: x", "", "\tbodyold subject", "# comment" }, lines())
    assert.equal(0, #marks())
    -- not at the first line: no 'topfill' is needed (nor set)
    api.nvim_buf_set_lines(buf, 0, -1, false, { "one", "two" })
    vim.fn.winrestview({ topline = 1, topfill = 0 })
    ghost.show(buf, 1, 0, "above two", { above = true })
    assert.is_true(marks()[1][4].virt_lines_above)
    assert.equal(1, marks()[1][2])
    assert.equal(0, vim.fn.winsaveview().topfill)
  end)

  it("empty text clears; invalid buffers are ignored", function()
    api.nvim_buf_set_lines(buf, 0, -1, false, { "x" })
    ghost.show(buf, 0, 1, "y")
    ghost.show(buf, 0, 1, "")
    assert.is_false(ghost.is_visible(buf))
    local other = api.nvim_create_buf(false, true)
    ghost.show(other, 0, 0, "q")
    api.nvim_buf_delete(other, { force = true })
    assert.is_false(ghost.is_visible(other))
    ghost.show(other, 0, 0, "q")
  end)
end)
