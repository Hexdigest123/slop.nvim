local h = require("helpers")

describe("util", function()
  local util
  before_each(function()
    h.reset()
    util = require("slop.core.util")
  end)

  it("debounce keeps the last call and supports cancel/flush", function()
    local calls = {}
    local d = util.debounce(function(x)
      calls[#calls + 1] = x
    end, 20)
    d(1)
    d(2)
    d(3)
    vim.wait(200, function()
      return #calls > 0
    end)
    assert.are.same({ 3 }, calls)
    d(4)
    d:cancel()
    vim.wait(60)
    assert.are.same({ 3 }, calls)
    d(5)
    assert.is_true(d:pending())
    d:flush()
    assert.are.same({ 3, 5 }, calls)
    d:close()
  end)

  it("a timer already queued on the main loop cannot flush the next debounce early", function()
    local queued, calls = {}, {}
    local new_timer = vim.uv.new_timer
    vim.uv.new_timer = function()
      return {
        start = function(_, _, _, cb)
          queued[#queued + 1] = cb
        end,
        stop = function() end,
      }
    end
    local d = util.debounce(function(x)
      calls[#calls + 1] = x
    end, 100)
    vim.uv.new_timer = new_timer
    d(1)
    queued[1]() -- timer fired; its scheduled callback hasn't run yet
    d(2)
    local drained = false
    vim.schedule(function()
      drained = true
    end)
    assert(vim.wait(1000, function()
      return drained
    end))
    assert.same({}, calls)
    assert.is_true(d:pending())
    d:flush()
    assert.same({ 2 }, calls)
  end)

  it("table helpers", function()
    local t = {}
    util.tbl_set(t, "a.b.c", 1)
    assert.equal(1, util.tbl_get(t, "a.b.c"))
    assert.equal(1, util.tbl_get(t, "a", "b", "c"))
    assert.is_nil(util.tbl_get(t, "a.x.c"))
    assert.are.same({ "ab", "ac" }, util.complete_prefix({ "ac", "b", "ab" }, "a"))
    assert.are.same({ 1, 2 }, util.uniq({ 1, 2, 1 }))
    assert.are.same(
      { a = { b = 2, c = 1 }, l = { 9 } },
      util.merge({ a = { c = 1 }, l = { 1, 2 } }, { a = { b = 2 }, l = { 9 } })
    )
  end)

  it("prefers the previous ordinary file window and keeps a fixed window intact", function()
    local a = vim.api
    local file = a.nvim_get_current_win()
    vim.cmd("vnew")
    local fixed, buf = a.nvim_get_current_win(), a.nvim_get_current_buf()
    vim.wo.winfixbuf = true
    assert.is_true(util.focus_file_window())
    assert.equal(file, a.nvim_get_current_win())
    assert.equal(buf, a.nvim_win_get_buf(fixed))
    assert.is_true(vim.wo[fixed].winfixbuf)
    a.nvim_win_close(fixed, true)
  end)

  it("reuses a directory browser, but never replaces a Slop result with a file", function()
    local a = vim.api
    local file = a.nvim_get_current_win()
    vim.cmd("vnew")
    local browser = a.nvim_get_current_win()
    vim.bo.buftype = "acwrite"
    a.nvim_buf_set_name(0, "oil:///test/")
    assert.is_true(util.focus_file_window())
    assert.equal(browser, a.nvim_get_current_win())
    vim.bo.buftype = "nofile"
    a.nvim_buf_set_name(0, "slop://test/result")
    assert.is_true(util.focus_file_window())
    assert.equal(file, a.nvim_get_current_win())
    a.nvim_win_close(browser, true)
  end)

  it("region marks track edits; tick_guard detects changes", function()
    local buf = vim.api.nvim_create_buf(false, true)
    vim.api.nvim_buf_set_lines(buf, 0, -1, false, { "a", "b", "c", "d" })
    local ns = util.ns("test")
    local id = util.region_mark(buf, ns, { 1, 0, 2, 1 })
    local guard = util.tick_guard(buf)
    assert.is_true(guard())
    vim.api.nvim_buf_set_lines(buf, 0, 0, false, { "new" })
    assert.is_false(guard())
    assert.are.same({ 2, 0, 3, 1 }, util.mark_range(buf, ns, id))
    assert.are.same({ "b", "c" }, util.range_text(buf, util.mark_range(buf, ns, id)))
    assert.is_true(util.mark_valid(buf, ns, id))
    vim.api.nvim_buf_del_extmark(buf, ns, id)
    assert.is_false(util.mark_valid(buf, ns, id))
  end)

  it("hl() defines default links that survive :colorscheme", function()
    util.hl({ SlopTestThing = { link = "Title" } })
    assert.equal("Title", vim.api.nvim_get_hl(0, { name = "SlopTestThing" }).link)
    h.source_plugin()
    vim.cmd("hi clear")
    vim.api.nvim_exec_autocmds("ColorScheme", {})
    assert.equal("Title", vim.api.nvim_get_hl(0, { name = "SlopTestThing" }).link)
    assert.equal("FloatBorder", vim.api.nvim_get_hl(0, { name = "SlopBorder" }).link)
  end)

  it("visual_range() follows 'selection' and covers whole multibyte characters", function()
    local buf = vim.api.nvim_create_buf(true, false)
    vim.api.nvim_set_current_buf(buf)
    vim.api.nvim_buf_set_lines(buf, 0, -1, false, { "abc héllo wörld", "xé̃y", "", "end" })
    local got
    vim.keymap.set("x", "<F9>", function()
      got = util.range_text(buf, util.visual_range(buf))
    end)
    local function sel(pos, keys)
      vim.api.nvim_win_set_cursor(0, pos)
      h.feed(keys .. "<F9><Esc>")
      return table.concat(got, "\n")
    end
    local saved = vim.o.selection
    vim.o.selection = "inclusive"
    assert.equal("abc", sel({ 1, 0 }, "ve"))
    assert.equal("hé", sel({ 1, 0 }, "wvl"))
    assert.equal("abc héllo wörld", sel({ 1, 0 }, "v$"))
    assert.equal("xé̃", sel({ 2, 0 }, "vl"))
    assert.equal("héllo wörld\nx", sel({ 1, 4 }, "vj0"))
    assert.equal("y\n", sel({ 2, 5 }, "vj"))
    assert.equal("abc héllo wörld\nxé̃y", sel({ 1, 0 }, "Vj"))
    assert.equal("abc héllo wörld\nxé̃", sel({ 1, 0 }, "<C-v>jl"), "a block counts as its charwise span")
    vim.o.selection = "exclusive"
    assert.equal("abc", sel({ 1, 0 }, "ve"))
    assert.equal("hél", sel({ 1, 0 }, "wvlll"))
    assert.equal("abc héllo wörld", sel({ 1, 0 }, "v$"))
    assert.equal("héllo wörld\n", sel({ 1, 4 }, "vj0"), "ends before the first column: keeps the line break")
    assert.equal("a", sel({ 1, 0 }, "v"), "an empty exclusive selection is one character, like Visual mode")
    -- from the '< '> marks after Visual mode ended
    vim.api.nvim_win_set_cursor(0, { 1, 0 })
    h.feed("ve<Esc>")
    assert.equal("abc", table.concat(util.range_text(buf, util.visual_range(buf)), "\n"))
    vim.o.selection = saved
  end)

  it("excludes a final blank line with selection=old, keeping native linewise indentation", function()
    local saved = vim.o.selection
    vim.o.selection = "old"
    vim.api.nvim_buf_set_lines(0, 0, -1, false, { "  hello", "", "after" })
    vim.cmd("normal! gg^vj0")
    assert.same({ { 0, 0, 0, 7 }, true }, { util.take_visual_region(0) })
    vim.cmd("normal! gg^lvj0")
    assert.same({ { 0, 3, 0, 7 }, false }, { util.take_visual_region(0) })
    vim.o.selection = saved
  end)

  it("utf8() replaces every byte that is not part of a character", function()
    assert.equal("abc", util.utf8("abc"))
    -- truncated sequence (one mark per stray byte), overlong form, surrogate, lone continuation byte
    assert.equal("a\239\191\189\239\191\189", util.utf8("a\226\156"))
    assert.equal("\239\191\189\239\191\189", util.utf8("\192\175"))
    assert.equal("\239\191\189\239\191\189\239\191\189", util.utf8("\237\160\128"))
    assert.equal("\239\191\189x", util.utf8("\128x"))
    assert.equal("\240\159\152\128", util.utf8("\240\159\152\128"))
  end)

  it("augroup() is named slop.<module> and not cleared by default", function()
    local g = util.augroup("x")
    vim.api.nvim_create_autocmd("User", { group = g, pattern = "Nope", callback = function() end })
    util.augroup("x")
    assert.equal(1, #vim.api.nvim_get_autocmds({ group = "slop.x" }))
  end)
end)
