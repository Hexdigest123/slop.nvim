-- context floats: what is shown, gutter, highlights, leftcol, lifecycle, commands, go_to_context.
local h = require("helpers")

local api = vim.api

local function screen_row(r, cols)
  local t = {}
  for c = 1, cols or 40 do
    t[#t + 1] = vim.fn.screenstring(r, c)
  end
  return (table.concat(t):gsub("%s+$", ""))
end

local function redraw()
  vim.cmd("redraw!")
  vim.cmd("redraw")
end

-- 1 local M = {} / 3-4 two-row signature / 5 if / 6.. body / for at 30
local LUA = { "local M = {}", "", "function M.outer(a,", "  b)", "  if a then" }
for i = 1, 24 do
  LUA[#LUA + 1] = "    print(" .. i .. ")"
end
vim.list_extend(LUA, { "    for i = 1, 3 do" })
for i = 1, 20 do
  LUA[#LUA + 1] = "      x(" .. i .. ")"
end
vim.list_extend(LUA, { "    end", "  end", "end", "return M" })

describe("context render", function()
  local dir, ctx
  before_each(function()
    h.reset()
    vim.notify = function() end
    vim.cmd("silent! %bwipe!")
    vim.cmd("silent! only")
    vim.g.slop = { ai = false }
    h.source_plugin()
    dir = h.tmpdir("context")
  end)
  after_each(function()
    pcall(function()
      require("slop.core.registry").disable("context")
    end)
    vim.cmd("silent! %bwipe!")
  end)

  local function open(lines, ft, opts)
    require("slop").setup({ context = opts or {} })
    local path = dir .. "/f." .. (ft == "lua" and "lua" or ft)
    h.write(path, table.concat(lines, "\n") .. "\n")
    vim.cmd.edit(vim.fn.fnameescape(path))
    local buf = api.nvim_get_current_buf()
    vim.bo[buf].filetype = ft
    if ft ~= "" then
      vim.treesitter.start(buf, ft)
    end
    vim.wo.number = true
    vim.wo.relativenumber = false
    vim.wo.signcolumn = "no"
    vim.wo.wrap = false
    ctx = require("slop").context
    return buf
  end

  --- Scroll so `top` is the first line, put the cursor on `lnum`, refresh.
  local function view(top, lnum, col)
    vim.fn.winrestview({ topline = top, lnum = lnum, col = col or 0, leftcol = 0 })
    ctx.refresh()
    redraw()
  end

  local function wstate()
    return require("slop.modules.context.render")._state.wins[api.nvim_get_current_win()]
  end

  local function float_lines()
    local st = wstate()
    if not st or not st.fwin or not api.nvim_win_is_valid(st.fwin) then
      return {}
    end
    return api.nvim_buf_get_lines(st.buf, 0, -1, false)
  end

  local function gutter_lines()
    local st = wstate()
    return api.nvim_buf_get_lines(st.gbuf, 0, -1, false)
  end

  it("shows the hidden scope headers over the text area, numbers over the gutter", function()
    open(LUA, "lua")
    view(15, 25, 4)
    assert.are.same({ "function M.outer(a,", "  b)", "  if a then" }, float_lines())
    assert.are.same({ { row = 2, col = 0, rows = 2 }, { row = 4, col = 2, rows = 1 } }, ctx.contexts())
    assert.are.same({ "  3 function M.outer(a,", "  4   b)", "  5   if a then", " 18     print(13)" }, {
      screen_row(1),
      screen_row(2),
      screen_row(3),
      screen_row(4),
    })
    local st = wstate()
    local cfg = api.nvim_win_get_config(st.fwin)
    assert.equal("win", cfg.relative)
    assert.equal(api.nvim_get_current_win(), cfg.win)
    assert.equal(4, cfg.col)
    assert.equal(3, cfg.height)
    assert.equal(20, cfg.zindex)
    assert.is_false(cfg.focusable)
    assert.equal(4, api.nvim_win_get_config(st.gwin).width)
    assert.are.same({ "  3 ", "  4 ", "  5 " }, gutter_lines())
    assert.equal(dir .. "/f.lua", vim.b[st.buf].slop_secret_path)
  end)

  it("nothing while the scope starts are visible; never covers the cursor line", function()
    open(LUA, "lua")
    view(1, 10)
    assert.are.same({}, float_lines())
    view(15, 15) -- cursor on the topline
    assert.are.same({}, float_lines())
    view(15, 16) -- one row above the cursor
    assert.are.same({ "  if a then" }, float_lines())
  end)

  it("max_lines + trim_scope, multiline_threshold", function()
    open(LUA, "lua")
    view(40, 45, 6)
    assert.are.same({ "  if a then", "    for i = 1, 3 do" }, float_lines(), "whole outer scope dropped")
    require("slop").setup({ context = { trim_scope = "inner" } })
    view(40, 45, 6)
    assert.are.same({ "function M.outer(a,", "  b)", "  if a then" }, float_lines())
    require("slop").setup({ context = { max_lines = 0, multiline_threshold = 1 } })
    view(40, 45, 6)
    assert.are.same({ "function M.outer(a,", "  if a then", "    for i = 1, 3 do" }, float_lines())
    require("slop").setup({ context = { max_lines = 0 } })
    view(40, 45, 6)
    assert.equal(4, #float_lines())
  end)

  it("topline mode follows the first line below the float, not the cursor", function()
    open(LUA, "lua", { mode = "topline" })
    view(32, 50, 0) -- top inside the for loop, cursor far below
    assert.are.same({ "  if a then", "    for i = 1, 3 do" }, float_lines())
    require("slop").setup({ context = { mode = "topline", max_lines = 0 } })
    view(32, 50, 0)
    assert.are.same({ "function M.outer(a,", "  b)", "  if a then", "    for i = 1, 3 do" }, float_lines())
    view(1, 10)
    assert.are.same({}, float_lines())
  end)

  it("copies treesitter captures and extmark highlights; underline on the last row", function()
    local buf = open(LUA, "lua")
    local mine = api.nvim_create_namespace("context-spec")
    api.nvim_buf_set_extmark(buf, mine, 4, 5, { end_col = 6, hl_group = "ErrorMsg", priority = 300 })
    view(15, 25, 4)
    local st = wstate()
    local marks = api.nvim_buf_get_extmarks(st.buf, -1, 0, -1, { details = true })
    local found = {}
    for _, m in ipairs(marks) do
      found[("%d:%d-%d %s"):format(m[2], m[3], m[4].end_col or -1, m[4].hl_group)] = m[4]
    end
    assert.truthy(found["0:0-8 @keyword.function.lua"] or found["0:0-8 @keyword.lua"], vim.inspect(vim.tbl_keys(found)))
    assert.truthy(found["2:5-6 ErrorMsg"], "extmark highlight of the source row copied")
    local bottom = found["2:0-0 SlopContextBottom"]
    assert.truthy(bottom)
    assert.is_true(bottom.hl_eol)
    -- priorities are re-ranked but keep their order: ErrorMsg (300) above treesitter (100)
    local kw = found["0:0-8 @keyword.function.lua"] or found["0:0-8 @keyword.lua"]
    assert.truthy(found["2:5-6 ErrorMsg"].priority > kw.priority)
    -- the float buffer is never parsed
    assert.is_nil(vim.treesitter.highlighter.active[st.buf])
    assert.equal("", vim.bo[st.buf].filetype)
  end)

  it("separator: bottom-only border on both floats, no underline", function()
    open(LUA, "lua", { separator = "─" })
    view(15, 25, 4)
    local st = wstate()
    local b = api.nvim_win_get_config(st.fwin).border
    assert.are.same({ "", "", "", "", "─", "─", "─", "" }, b)
    assert.are.same(b, api.nvim_win_get_config(st.gwin).border)
    for _, m in ipairs(api.nvim_buf_get_extmarks(st.buf, -1, 0, -1, { details = true })) do
      assert.not_equal("SlopContextBottom", m[4].hl_group)
    end
    assert.equal("──────", screen_row(4):sub(1, #"──────"))
    -- the separator line takes a row too: it never lands on the cursor line (4th screen row here)
    view(15, 18, 4)
    assert.are.same({ "  if a then" }, float_lines())
    assert.equal(" 18     print(13)", screen_row(4))
  end)

  it("a separator hiding a nested scope start brings that header into the context", function()
    local lines = vim.deepcopy(LUA)
    lines[3], lines[4] = "function M.outer(a, b)", "  print(a)"
    open(lines, "lua", { separator = "─" })
    for _, mode in ipairs({ "cursor", "topline" }) do
      require("slop").setup({ context = { mode = mode, separator = "─" } })
      view(4, 16, 4)
      assert.same({ "function M.outer(a, b)", "  if a then" }, float_lines(), mode)
      assert.equal("  5   if a then", screen_row(2))
    end
  end)

  it("gutter: relativenumber, signcolumn width, statuscolumn, line_numbers = false", function()
    open(LUA, "lua")
    vim.wo.relativenumber = true
    vim.wo.signcolumn = "yes:1"
    view(15, 25, 4)
    assert.are.same({ "   22 ", "   21 ", "   20 " }, gutter_lines())
    vim.wo.relativenumber = false
    vim.wo.statuscolumn = "%l|"
    view(15, 25, 4)
    assert.are.same({ "3|", "4|", "5|" }, vim.tbl_map(vim.trim, gutter_lines()))
    vim.wo.statuscolumn = ""
    require("slop").setup({ context = { line_numbers = false } })
    view(15, 25, 4)
    local st = wstate()
    assert.falsy(st.gwin and api.nvim_win_is_valid(st.gwin))
    assert.equal(3, #float_lines())
  end)

  it("mirrors the window's leftcol", function()
    local lines = vim.deepcopy(LUA)
    lines[5] = "  if a and " .. ("x"):rep(100) .. " then"
    lines[25] = "    print(" .. ("y"):rep(100) .. ")"
    open(lines, "lua")
    vim.fn.winrestview({ topline = 15, lnum = 25, col = 60, leftcol = 30 })
    ctx.refresh()
    redraw()
    local st = wstate()
    local lc = api.nvim_win_call(st.fwin, function()
      return vim.fn.winsaveview().leftcol
    end)
    assert.equal(30, lc)
    assert.equal(("x"):rep(36), screen_row(3, 40):sub(5))
  end)

  it("C: function, if and else-if headers", function()
    local lines = { "int f(int a, int b) {", "  if (a) {", "    a++;", "  } else if (b) {" }
    for i = 1, 30 do
      lines[#lines + 1] = "    b += " .. i .. ";"
    end
    vim.list_extend(lines, { "  }", "  return a;", "}" })
    open(lines, "c")
    view(20, 25, 4)
    assert.are.same({ "int f(int a, int b) {", "  if (a) {", "  } else if (b) {" }, float_lines())
  end)

  it("pins and jumps to a C signature below attributes, even with a one-row limit", function()
    local lines = {
      "__attribute__((always_inline))",
      "__attribute__((hot))",
      "[[nodiscard]]",
      "static inline int add(int a,",
      "                      int b) {",
    }
    for _ = 1, 35 do
      lines[#lines + 1] = "  a += b;"
    end
    vim.list_extend(lines, { "  return a;", "}" })
    open(lines, "c", { max_lines = 1 })
    view(10, 20, 2)
    assert.same({ lines[4] }, float_lines())
    assert.is_true(ctx.go_to_context())
    assert.same({ 4, 0 }, api.nvim_win_get_cursor(0))
    assert.is_false(ctx.go_to_context(), "the annotations aren't an enclosing scope")
    require("slop").setup({ context = {} })
    view(10, 20, 2)
    assert.same({ lines[4], lines[5] }, float_lines())
    assert.same({}, require("slop.modules.context.scopes").candidates(api.nvim_get_current_buf(), 1, 2))
  end)

  it("Java: skips annotations but preserves declaration modifiers, header rows and jump columns", function()
    vim.opt.rtp:append(vim.fn.expand("~/.local/share/nvim/site"))
    if not vim.treesitter.language.add("java") then
      return pending("no java parser installed")
    end
    local lines = {
      "@Service",
      "class Sample {",
      "  @Override",
      "  @Deprecated",
      '  @SuppressWarnings("unused")',
      "  public static void run(",
      "      int arg) {",
    }
    for _ = 1, 35 do
      lines[#lines + 1] = "    work(arg);"
    end
    vim.list_extend(lines, { "  }", "}" })
    open(lines, "java")
    view(10, 20, 4)
    assert.same({ lines[2], lines[6], lines[7] }, float_lines())
    vim.cmd("Slop context goto")
    assert.same({ 6, 2 }, api.nvim_win_get_cursor(0))
    assert.is_true(ctx.go_to_context())
    assert.same({ 2, 0 }, api.nvim_win_get_cursor(0))
  end)

  it("PHP: pins and jumps to the class and method, skipping their attribute lists", function()
    vim.opt.rtp:append(vim.fn.expand("~/.local/share/nvim/site"))
    if not vim.treesitter.language.add("php") then
      return pending("no php parser installed")
    end
    local lines = {
      "<?php",
      "#[Service]",
      "class Controller {",
      "    #[Route('/x')]",
      "    #[IsGranted('ADMIN')]",
      "    #[Cache(60)]",
      "    public function show(int $id): Response {",
    }
    for _ = 1, 35 do
      lines[#lines + 1] = "        $this->log($id);"
    end
    vim.list_extend(lines, { "    }", "}" })
    open(lines, "php")
    view(15, 25, 8)
    assert.same({ lines[3], lines[7] }, float_lines())
    assert.is_true(ctx.go_to_context())
    assert.same({ 7, 4 }, api.nvim_win_get_cursor(0))
    assert.is_true(ctx.go_to_context())
    assert.same({ 3, 0 }, api.nvim_win_get_cursor(0))
  end)

  it("keeps scrollbind and cursorbind local to the source, off on both pinned windows", function()
    open(LUA, "lua")
    vim.cmd("setlocal scrollbind cursorbind")
    view(15, 25, 4)
    local st = wstate()
    for _, opt in ipairs({ "scrollbind", "cursorbind" }) do
      assert.is_true(vim.wo[opt])
      assert.is_false(vim.wo[st.fwin][opt])
      assert.is_false(vim.wo[st.gwin][opt])
    end
    vim.cmd("setlocal noscrollbind nocursorbind")
  end)

  it("hidden: no parser, special buftype, float, small window, vim.b.slop_context, WinLeave", function()
    local buf = open(LUA, "lua")
    view(15, 25, 4)
    assert.equal(3, #float_lines())
    vim.b[buf].slop_context = false
    view(15, 25, 4)
    assert.are.same({}, float_lines())
    vim.b[buf].slop_context = nil
    view(15, 25, 4)
    assert.equal(3, #float_lines())
    -- WinLeave closes, WinClosed frees
    local win = api.nvim_get_current_win()
    vim.cmd("new")
    local R = require("slop.modules.context.render")
    assert.falsy(R._state.wins[win].fwin, "closed on WinLeave")
    vim.bo.buftype = "nofile"
    assert.equal("buftype nofile", R.hidden(api.nvim_get_current_win()))
    vim.cmd("close")
    assert.equal(win, api.nvim_get_current_win())
    vim.cmd("vsplit")
    local other = api.nvim_get_current_win()
    view(15, 25, 4)
    assert.equal(3, #float_lines())
    vim.cmd("close")
    assert.is_nil(R._state.wins[other], "freed on WinClosed")
    -- min_window_height
    require("slop").setup({ context = { min_window_height = 100 } })
    view(15, 25, 4)
    assert.are.same({}, float_lines())
    assert.equal("window too small", R.hidden(win))
    require("slop").setup({ context = {} })
    -- floats never get one
    local fb = api.nvim_create_buf(false, true)
    local fw = api.nvim_open_win(fb, false, { relative = "editor", row = 1, col = 1, width = 10, height = 5 })
    assert.equal("floating window", R.hidden(fw))
    api.nvim_win_close(fw, true)
    -- no parser
    open({ "a", "b", "c" }, "")
    for i = 1, 60 do
      api.nvim_buf_set_lines(0, -1, -1, false, { "line " .. i })
    end
    view(30, 35)
    assert.are.same({}, float_lines())
  end)

  it("updates from autocmds (scrolling) and toggles via :Slop context", function()
    open(LUA, "lua")
    ctx.refresh()
    vim.fn.winrestview({ topline = 15, lnum = 25, col = 4 })
    vim.api.nvim_exec_autocmds("WinScrolled", { pattern = tostring(api.nvim_get_current_win()) })
    vim.wait(200, function()
      return #float_lines() > 0
    end)
    assert.equal(3, #float_lines())
    vim.cmd("Slop context toggle")
    assert.is_false(ctx.is_enabled())
    assert.are.same({}, float_lines())
    vim.cmd("Slop context enable")
    assert.is_true(ctx.is_enabled())
    assert.equal(3, #float_lines())
    vim.cmd("Slop context disable")
    assert.are.same({}, float_lines())
    vim.cmd("Slop context")
    assert.equal(3, #float_lines())
    -- teardown closes everything
    local fwin = wstate().fwin
    require("slop.core.registry").disable("context")
    assert.is_false(api.nvim_win_is_valid(fwin))
  end)

  it("its own option writes do not retrigger it (OptionSet loop), the user's still do", function()
    open(LUA, "lua")
    view(15, 25, 4)
    assert.equal(3, #float_lines())
    local R = require("slop.modules.context.render")
    local orig, n = R.update, 0
    R.update = function(...)
      n = n + 1
      if n > 50 then
        return -- the loop: stop drawing so vim.wait() can return and the spec fails instead of hanging
      end
      return orig(...)
    end
    local ok, err = pcall(function()
      vim.wait(100) -- run what open() queued (FileType, number/wrap OptionSet, WinScrolled)
      n = 0
      vim.wait(300) -- a looping redraw keeps rescheduling itself here
      assert.equal(0, n, "redraws while nothing changed")
      local fw = api.nvim_open_win(api.nvim_create_buf(false, true), false, {
        relative = "editor",
        row = 1,
        col = 1,
        width = 10,
        height = 2,
      })
      vim.wait(100)
      n = 0
      vim.wo[fw].wrap = false -- another plugin's float (progress, picker): not ours to redraw for
      vim.wait(100)
      assert.equal(0, n, "redraws after a float's option change")
      api.nvim_win_close(fw, true)
      vim.wait(100)
      n = 0
      vim.bo.tabstop = 3
      vim.wait(300)
      assert.truthy(n >= 1 and n <= 2, "user tabstop change redraws once, got " .. n)
    end)
    R.update = orig
    assert.is_true(ok, err)
  end)

  it("a closed fold between the topline and the cursor: the context never covers the cursor line", function()
    open(LUA, "lua")
    vim.wo.foldmethod = "manual"
    vim.cmd("7,28fold") -- closed: lines 7-28 take one screen row
    view(6, 29, 4) -- screen rows: 6, the fold, 29 (cursor)
    assert.are.same({ "  if a then" }, float_lines(), "two rows above the cursor: the outer scope is trimmed")
    assert.equal(" 29     print(24)", screen_row(3))
  end)

  it("zM, zR and zE update cursor clearance and relative numbers without a refresh", function()
    open(LUA, "lua")
    vim.wo.foldmethod = "manual"
    vim.wo.relativenumber = true
    vim.cmd("15,24fold")
    vim.cmd("normal! zR")
    view(15, 25, 4)
    vim.wait(100)
    local function fold(key, lines, relative)
      vim.cmd("normal! " .. key)
      assert.is_true(
        vim.wait(500, function()
          return #float_lines() == lines and vim.trim(gutter_lines()[1]) == tostring(relative)
        end, 10),
        key
      )
      redraw()
      assert.matches("print%(20%)", screen_row(vim.fn.screenpos(0, 25, 5).row), "cursor line under " .. key)
    end
    fold("zM", 1, 11)
    fold("zR", 3, 22)
    fold("zM", 1, 11)
    fold("zE", 3, 22)
    -- This fold changes neither topline nor cursor screen position. The gutter alone must change.
    vim.cmd("8,12fold")
    view(15, 25, 4)
    fold("zR", 3, 22)
    fold("zM", 3, 18)
    fold("zE", 3, 22)
  end)

  it("SafeState catches fold commands without keys or option changes and leaves an idle view alone", function()
    local buf = open(LUA, "lua")
    vim.wo.foldmethod = "manual"
    vim.wo.relativenumber = true
    vim.cmd("7,10fold")
    vim.cmd("12,19fold")
    vim.cmd("normal! zR")
    view(12, 20, 4)
    vim.wait(100)
    local R = require("slop.modules.context.render")
    local updates, original = 0, R.update
    R.update = function(...)
      updates = updates + 1
      return original(...)
    end
    local function idle()
      -- `nvim -l` does not return to the input loop between commands.
      for _ = 1, 10 do
        api.nvim_exec_autocmds("SafeState", { group = "slop.context", buffer = buf })
      end
    end
    local ok, err = pcall(function()
      assert.equal(3, #float_lines())
      vim.cmd("12foldclose")
      idle()
      assert.is_true(vim.wait(500, function()
        return #float_lines() == 1
      end, 10))
      redraw()
      assert.equal(2, vim.fn.winline())
      assert.matches("print%(15%)", screen_row(2))
      vim.cmd("12foldopen")
      idle()
      assert.is_true(vim.wait(500, function()
        return #float_lines() == 3
      end, 10))
      local tick = api.nvim_buf_get_changedtick(wstate().buf)
      vim.cmd("7foldclose") -- above the topline: only the relative numbers change
      idle()
      assert.is_true(vim.wait(500, function()
        return vim.trim(gutter_lines()[1]) == "14"
      end, 10))
      idle()
      vim.wait(80)
      assert.equal(3, updates, "one update per change")
      assert.equal(tick, api.nvim_buf_get_changedtick(wstate().buf), "only the gutter was rewritten")
      vim.cmd("7foldopen")
      R.update() -- an ordinary update before SafeState must not cache the old gutter
      assert.equal("17", vim.trim(gutter_lines()[1]))
      require("slop").setup({ context = { separator = "─" } })
      vim.cmd("12foldclose")
      idle()
      assert.is_true(vim.wait(500, function()
        return #float_lines() == 0
      end, 10))
      vim.cmd("12foldopen")
      idle()
      assert.is_true(vim.wait(500, function()
        return #float_lines() == 3
      end, 10))
    end)
    R.update = original
    assert.is_true(ok, err)
  end)

  it("virtual / diff filler lines above the topline: only those on screen (topfill) count as rows", function()
    local buf = open(LUA, "lua")
    local vns = api.nvim_create_namespace("context-spec-virt")
    local function virt_above(row)
      api.nvim_buf_clear_namespace(buf, vns, 0, -1)
      api.nvim_buf_set_extmark(buf, vns, row, 0, {
        virt_lines = { { { "v1" } }, { { "v2" } }, { { "v3" } } },
        virt_lines_above = true,
      })
    end
    local function show(view_)
      vim.fn.winrestview(view_)
      ctx.refresh()
      redraw()
      local v = vim.fn.winsaveview()
      return { v.topline, v.topfill }
    end
    -- scrolled past them (topfill 0): the cursor line 22 is the third screen row, so two rows may be covered
    virt_above(19)
    assert.are.same({ 20, 0 }, show({ topline = 20, topfill = 0, lnum = 22, col = 4 }))
    assert.are.same({ "  if a then" }, float_lines(), "the cursor line stays visible")
    -- all three shown above the topline: the 3-row context covers them, not the text
    assert.are.same({ 20, 3 }, show({ topline = 20, topfill = 3, lnum = 22, col = 4 }))
    assert.are.same({ "function M.outer(a,", "  b)", "  if a then" }, float_lines())
    -- a scope starting on the topline is not hidden while filler lines push it down below the float
    require("slop").setup({ context = { max_lines = 0 } })
    virt_above(4)
    assert.are.same({ 5, 3 }, show({ topline = 5, topfill = 3, lnum = 12, col = 4 }))
    assert.are.same({ { row = 2, col = 0, rows = 2 } }, ctx.contexts(), "`if` (line 5) is visible below the float")
  end)

  it("'smoothscroll': only the visible rows of a partly scrolled-off topline count", function()
    local lines = { "function M.f(a,", "  b,", "  c)", "  local s = '" .. ("x"):rep(300) .. "'" }
    for i = 1, 30 do
      lines[#lines + 1] = "  print(" .. i .. ")"
    end
    lines[#lines + 1] = "end"
    open(lines, "lua")
    vim.wo.wrap = true
    vim.wo.smoothscroll = true
    vim.fn.winrestview({ topline = 4, lnum = 5, col = 2, leftcol = 0 })
    vim.cmd("normal! 4\5") -- scroll 4 screen rows into line 4 (5 rows): one of its rows stays, the cursor is below
    ctx.refresh()
    redraw()
    local ok, err = pcall(function()
      assert.equal(4, vim.fn.line("w0"))
      assert.truthy(vim.fn.winsaveview().skipcol > 0, "smooth-scrolled")
      assert.equal(2, vim.fn.screenpos(0, 5, 3).row, "cursor line on the second screen row")
      assert.are.same({ "function M.f(a," }, float_lines(), "one row: the 3-row signature is cut")
    end)
    vim.wo.smoothscroll = false
    assert.is_true(ok, err)
  end)

  it("topline mode: the first line below the float is a screen row (a closed fold is one)", function()
    local lines = { "local M = {}", "", "function M.outer(a,", "  b)", "  local x = 1", "  local y = 2", "  if a then" }
    for i = 1, 12 do
      lines[#lines + 1] = "    print(" .. i .. ")"
    end
    lines[#lines + 1] = "  end" -- 20
    for i = 1, 20 do
      lines[#lines + 1] = "  local z" .. i .. " = " .. i
    end
    vim.list_extend(lines, { "end", "return M" })
    open(lines, "lua", { mode = "topline" })
    vim.wo.foldmethod = "manual"
    vim.cmd("7,20fold") -- the `if` block
    view(6, 30)
    -- screen rows 6, the fold, 21: below a 2-row float comes line 21, outside the folded `if`
    assert.are.same({ { row = 2, col = 0, rows = 2 } }, ctx.contexts())
  end)

  it("never shows a line that is visible below it: not the cursor row's scope, nor one kept by trimmed rows", function()
    local lines = { "local function f()" }
    for i = 1, 18 do
      lines[#lines + 1] = "  local v" .. i .. " = " .. i
    end
    vim.list_extend(lines, {
      "  for i = 1, 10 do", -- 20
      "    if i > 2 then", -- 21
      "      if i > 5 then", -- 22
      "        print(i)",
      "      end",
      "    end",
      "  end",
      "end",
    })
    for i = 1, 20 do
      lines[#lines + 1] = "-- tail " .. i
    end
    open(lines, "lua")
    -- cursor on 22, two rows below the topline: the `for` on the topline is covered (shown), the cursor's own `if` not
    view(20, 22, 6)
    assert.are.same({ "  for i = 1, 10 do", "    if i > 2 then" }, float_lines())
    assert.equal(" 22       if i > 5 then", screen_row(3))

    lines = { "local function f(a,", "  b,", "  c)" }
    for i = 1, 16 do
      lines[#lines + 1] = "  local v" .. i .. " = " .. i
    end
    vim.list_extend(lines, {
      "  for i = 1, 10 do", -- 20
      "    local w = i", -- 21
      "    if i > 2 then", -- 22
      "      print(1)",
      "      print(2)",
      "      print(3)",
      "      print(i)", -- 26
      "    end",
      "  end",
      "end",
    })
    for i = 1, 20 do
      lines[#lines + 1] = "-- tail " .. i
    end
    vim.cmd("silent! %bwipe!")
    open(lines, "lua")
    -- the 3-row signature (trimmed: max_lines 3) made the `if` on 22 count as hidden; without it 22 is visible
    view(20, 26, 6)
    assert.are.same({ "  for i = 1, 10 do" }, float_lines())
    assert.equal(" 22     if i > 2 then", screen_row(3))
  end)

  it("keeps the injected trees the highlighter parsed (a partial parse dropped them after every edit)", function()
    local lines = { "local M = {}", "function M.setup()" }
    for i = 1, 8 do
      lines[#lines + 1] = ('  vim.cmd("highlight G%d guifg=#%06x")'):format(i, i)
      lines[#lines + 1] = ("  local y%d = %d"):format(i, i)
    end
    vim.list_extend(lines, { "end", "return M" })
    local buf = open(lines, "lua")
    local parser = vim.treesitter.get_parser(buf)
    local function injected()
      local child = parser:children().vim
      local regions, trees = 0, 0
      for _ in pairs(child and child:included_regions() or {}) do
        regions = regions + 1
      end
      for _ in pairs(child and child:trees() or {}) do
        trees = trees + 1
      end
      return { regions, trees }
    end
    vim.fn.winrestview({ topline = 1, lnum = 12, col = 2 })
    -- what the highlighter parses on every redraw (highlighter.lua _on_start): the window's w0-1 .. w$+1
    parser:parse({ { vim.fn.line("w0") - 1, vim.fn.line("w$") + 1 } })
    assert.are.same({ 8, 8 }, injected())
    -- type on a row without an injection; TextChanged(I) runs the context update before the redraw
    local line = api.nvim_buf_get_lines(buf, 11, 12, false)[1]
    api.nvim_buf_set_text(buf, 11, #line, 11, #line, { "0" })
    ctx.refresh()
    assert.are.same({ 8, 8 }, injected(), "the injected vim trees survive")
  end)

  it("diagnostics that change without a text change reach the header", function()
    local buf = open(LUA, "lua")
    view(15, 25, 4)
    local function diag_rows()
      local rows = {}
      for _, m in ipairs(api.nvim_buf_get_extmarks(wstate().buf, -1, 0, -1, { details = true })) do
        if tostring(m[4].hl_group):match("^DiagnosticUnderline") then
          rows[#rows + 1] = m[2]
        end
      end
      return rows
    end
    assert.are.same({}, diag_rows())
    local dns = api.nvim_create_namespace("context-spec-diag")
    vim.diagnostic.set(dns, buf, {
      { lnum = 2, col = 9, end_col = 14, severity = vim.diagnostic.severity.ERROR, message = "bad" },
    })
    assert.truthy(vim.wait(1000, function()
      return #diag_rows() > 0
    end, 10))
    assert.are.same({ 0 }, diag_rows(), "source line 3 is the first header row")
    vim.diagnostic.reset(dns, buf)
    assert.truthy(
      vim.wait(1000, function()
        return #diag_rows() == 0
      end, 10),
      "and gone again"
    )
  end)

  it("statuscolumn gutter keeps stacked highlight groups (a sign's texthl over SignColumn)", function()
    local buf = open(LUA, "lua")
    vim.fn.sign_define("SlopContextSpec", { text = "E>", texthl = "ErrorMsg" })
    vim.fn.sign_place(1, "", "SlopContextSpec", buf, { lnum = 3 })
    vim.wo.signcolumn = "yes:1"
    vim.wo.statuscolumn = "%s%l "
    view(15, 25, 4)
    local gbuf = wstate().gbuf
    local seen, set_extmark = {}, api.nvim_buf_set_extmark
    api.nvim_buf_set_extmark = function(b, n, row, col, o)
      if b == gbuf and row == 0 and col == 0 then
        seen[#seen + 1] = o.hl_group
      end
      return set_extmark(b, n, row, col, o)
    end
    local ok, err = pcall(view, 15, 25, 4)
    api.nvim_buf_set_extmark = set_extmark
    vim.wo.statuscolumn = ""
    assert.is_true(ok, err)
    assert.are.same({ { "SignColumn", "ErrorMsg" } }, seen)
    assert.matches("^E>%s*3%s*$", gutter_lines()[1])
  end)

  it("a host window closed without WinClosed / left without WinLeave does not keep its floats", function()
    open(LUA, "lua")
    local R = require("slop.modules.context.render")
    local first = api.nvim_get_current_win()
    view(15, 25, 4)
    local ffloat = wstate().fwin
    -- left without WinLeave: only the current window shows a context
    vim.cmd("noautocmd vsplit")
    local other = api.nvim_get_current_win()
    assert.is_true(api.nvim_win_is_valid(ffloat), "(no WinLeave: still there)")
    view(15, 25, 4)
    assert.is_false(api.nvim_win_is_valid(ffloat), "the float of the window that was left is closed")
    local st = wstate()
    local fwin, gwin, fbuf, gbuf = st.fwin, st.gwin, st.buf, st.gbuf
    assert.is_true(api.nvim_win_is_valid(fwin) and api.nvim_win_is_valid(gwin))
    -- closed without WinClosed (`:noautocmd`, 'eventignore', a close from inside another plugin's autocmd)
    vim.cmd("noautocmd close")
    assert.equal(first, api.nvim_get_current_win())
    assert.is_true(api.nvim_win_is_valid(fwin), "(nothing told the module yet)")
    vim.fn.winrestview({ topline = 1, lnum = 1 })
    api.nvim_exec_autocmds("WinScrolled", { pattern = tostring(first) })
    vim.wait(200, function()
      return not api.nvim_win_is_valid(fwin)
    end)
    assert.is_false(api.nvim_win_is_valid(fwin), "orphaned text float closed by the next update")
    assert.is_false(api.nvim_win_is_valid(gwin), "orphaned gutter float closed")
    assert.is_false(api.nvim_buf_is_valid(fbuf) or api.nvim_buf_is_valid(gbuf), "their buffers are deleted")
    assert.is_nil(R._state.wins[other], "state of the closed window freed")
  end)

  it("refreshing an inactive split never creates a second pair of floats", function()
    open(LUA, "lua")
    local other = api.nvim_get_current_win()
    view(15, 25, 4)
    local previous = wstate()
    vim.cmd("vsplit")
    view(15, 25, 4)
    local current = wstate()
    ctx.refresh(other)
    assert.same({}, ctx.contexts(other))
    assert.is_nil(previous.fwin)
    assert.is_nil(previous.gwin)
    assert.is_true(api.nvim_win_is_valid(current.fwin))
    assert.is_true(api.nvim_win_is_valid(current.gwin))
  end)

  it("a buffer switch drops stale headers even on a timeout or late parse callback", function()
    local old = open(LUA, "lua")
    local new = api.nvim_create_buf(true, false)
    local lines = vim.deepcopy(LUA)
    lines[3] = "function M.other(a,"
    api.nvim_buf_set_lines(new, 0, -1, false, lines)
    vim.bo[new].filetype = "lua"
    local parser = vim.treesitter.get_parser(new)
    local held
    parser.parse = function(_, _, on_parse)
      held = on_parse or held
    end
    local R = require("slop.modules.context.render")
    view(15, 25, 4)
    local fw, gw = wstate().fwin, wstate().gwin
    vim.cmd("buffer " .. new)
    assert.is_false(api.nvim_win_is_valid(fw) or api.nvim_win_is_valid(gw), "closed at BufLeave")
    vim.fn.winrestview({ topline = 15, lnum = 25 })
    R.update()
    assert.is_not_nil(held)
    held("TIMEOUT")
    assert.same({}, float_lines())
    vim.cmd("buffer " .. old)
    view(15, 25, 4)
    vim.cmd("noautocmd buffer " .. new)
    vim.fn.winrestview({ topline = 15, lnum = 25 })
    R.update()
    assert.same({}, float_lines(), "owner check also works without BufLeave")
    vim.cmd("buffer " .. old)
    view(15, 25, 4)
    parser.parse = nil
    held(nil)
    vim.wait(100)
    assert.equal(LUA[3], float_lines()[1])
  end)

  it("floats closed from outside (:only) come back without a cursor move", function()
    open(LUA, "lua")
    view(15, 25, 4)
    local fwin = wstate().fwin
    vim.wait(100) -- what open() and view() queued
    -- (nothing else may ask for an update here: in a real UI nothing does until the cursor moves)
    vim.o.eventignore = "CursorMoved,WinScrolled,WinResized,BufEnter,WinEnter"
    local ok, err = pcall(function()
      vim.cmd("only") -- closes every other window of the tab page, floats included
      assert.is_false(api.nvim_win_is_valid(fwin))
      assert.is_true(vim.wait(500, function()
        return #float_lines() == 3
      end, 10))
      assert.are.same({ { row = 2, col = 0, rows = 2 }, { row = 4, col = 2, rows = 1 } }, ctx.contexts())
    end)
    vim.o.eventignore = ""
    assert.is_true(ok, err)
  end)

  it("gutter: relative numbers count a closed fold as one line, like `k` does", function()
    open(LUA, "lua")
    vim.wo.relativenumber = true
    vim.wo.foldmethod = "manual"
    vim.cmd("8,17fold") -- ten lines between the headers and the cursor
    view(20, 30, 4)
    assert.are.same({ "function M.outer(a,", "  b)", "  if a then" }, float_lines())
    -- 30 - 3 = 27 lines up, nine of them inside the fold
    assert.are.same({ " 18 ", " 17 ", " 16 " }, gutter_lines())
    vim.cmd("normal! 18k")
    assert.equal(3, api.nvim_win_get_cursor(0)[1])
  end)

  it("typing: one update per key, no synchronous parse, floats untouched while the headers stay the same", function()
    local buf = open(LUA, "lua")
    vim.wo.relativenumber = true
    view(15, 25, 4)
    local R = require("slop.modules.context.render")
    local st = wstate()
    local parser = vim.treesitter.get_parser(buf)
    local parses, orig_parse = {}, parser.parse
    parser.parse = function(self, range, on_parse)
      parses[#parses + 1] = on_parse and "async" or "sync"
      return orig_parse(self, range, on_parse)
    end
    local updates, orig_update = 0, R.update
    R.update = function(...)
      updates = updates + 1
      return orig_update(...)
    end
    local ok, err = pcall(function()
      vim.wait(100) -- what open() and view() queued
      updates, parses = 0, {}
      local text_tick, gutter_tick = api.nvim_buf_get_changedtick(st.buf), api.nvim_buf_get_changedtick(st.gbuf)
      -- a character typed on the cursor line: CursorMovedI and TextChangedI both fire
      api.nvim_buf_set_text(buf, 24, 4, 24, 4, { "x" })
      api.nvim_exec_autocmds("CursorMovedI", {})
      api.nvim_exec_autocmds("TextChangedI", {})
      R._state.recolor:cancel() -- (once typing pauses the captures are copied again: not what is looked at here)
      assert.equal(0, updates, "not at once: the tree is outdated until the redraw that follows")
      vim.wait(R.THROTTLE_MS + 60)
      -- one update for the key (a second one only if the background parse was not done by then)
      assert.truthy(updates == 1 or updates == 2, "updates: " .. updates)
      assert.is_nil(vim.tbl_contains(parses, "sync") or nil, "parsed synchronously: " .. vim.inspect(parses))
      assert.are.same({ "function M.outer(a,", "  b)", "  if a then" }, float_lines())
      assert.equal(text_tick, api.nvim_buf_get_changedtick(st.buf), "the text float was rewritten")
      assert.equal(gutter_tick, api.nvim_buf_get_changedtick(st.gbuf), "the gutter float was rewritten")
      -- a cursor move with 'relativenumber': new numbers, the same text (and no highlights copied again)
      api.nvim_win_set_cursor(0, { 26, 4 })
      api.nvim_exec_autocmds("CursorMoved", {})
      vim.wait(R.THROTTLE_MS + 60)
      assert.are.same({ " 23 ", " 22 ", " 21 " }, gutter_lines())
      assert.equal(text_tick, api.nvim_buf_get_changedtick(st.buf), "the text float was rewritten for a cursor move")
      -- a header line that changes is drawn again
      api.nvim_buf_set_text(buf, 4, 6, 4, 6, { "bc" })
      api.nvim_exec_autocmds("TextChanged", {})
      vim.wait(1000, function()
        return float_lines()[3] == "  if abc then"
      end, 10)
      assert.are.same({ "function M.outer(a,", "  b)", "  if abc then" }, float_lines())
      -- once typing pauses the captures are copied again: text elsewhere can change how a header is highlighted
      R._state.recolor:cancel()
      text_tick = api.nvim_buf_get_changedtick(st.buf)
      api.nvim_buf_set_text(buf, 24, 4, 24, 4, { "y" })
      api.nvim_exec_autocmds("TextChanged", {})
      assert.is_true(R._state.recolor:pending())
      R._state.recolor:flush()
      assert.is_true(vim.wait(1000, function()
        return api.nvim_buf_get_changedtick(st.buf) > text_tick
      end, 10))
    end)
    R.update = orig_update
    parser.parse = nil
    assert.is_true(ok, err)
  end)

  it("after a slow copy of captures a new header is drawn at once, colored later; cached ones keep theirs", function()
    local R = require("slop.modules.context.render")
    R.SLOW_MS, R.SLOW_PAUSE_MS = -1, 300 -- every copy counts as slow (really: a header on a node with 50k children)
    open(LUA, "lua")
    local function captured(row)
      local n = 0
      for _, m in ipairs(api.nvim_buf_get_extmarks(wstate().buf, -1, { row, 0 }, { row, -1 }, { details = true })) do
        n = n + (tostring(m[4].hl_group):sub(1, 1) == "@" and 1 or 0)
      end
      return n
    end
    view(15, 25, 4)
    vim.wait(100) -- what open() queued (FileType, OptionSet: forced, they copy whatever it costs)
    view(15, 25, 4)
    assert.are.same({ "function M.outer(a,", "  b)", "  if a then" }, float_lines())
    assert.truthy(captured(0) > 0 and captured(2) > 0)
    assert.truthy(wstate().slow, "(the copy counted as slow)")
    -- into the `for` loop: one header is new
    vim.fn.winrestview({ topline = 40, lnum = 45, col = 6 })
    R.update()
    assert.are.same({ "  if a then", "    for i = 1, 3 do" }, float_lines())
    assert.truthy(captured(0) > 0, "the header that was copied before keeps its captures")
    assert.equal(0, captured(1), "no second slow copy right away")
    assert.is_true(
      vim.wait(1000, function()
        return captured(1) > 0
      end, 10),
      "its colors follow after the pause"
    )
    vim.wait(R.SLOW_PAUSE_MS + 60)
    -- typing does not copy the captures of slow headers again (only what changed is drawn)
    local tick = api.nvim_buf_get_changedtick(wstate().buf)
    api.nvim_buf_set_text(api.nvim_get_current_buf(), 44, 6, 44, 6, { "x" })
    api.nvim_exec_autocmds("TextChanged", {})
    vim.wait(R.RECOLOR_MS + 150)
    assert.equal(tick, api.nvim_buf_get_changedtick(wstate().buf))
  end)

  it("while the buffer is being parsed the context stays, unless it would cover the cursor line", function()
    local buf = open(LUA, "lua")
    view(15, 25, 4)
    assert.equal(3, #float_lines())
    local R = require("slop.modules.context.render")
    local parser = vim.treesitter.get_parser(buf)
    local held
    parser.parse = function(_, _, on_parse)
      held = on_parse -- a parse that takes longer than its first slice
      return nil
    end
    local ok, err = pcall(function()
      api.nvim_buf_set_text(buf, 24, 4, 24, 4, { "x" }) -- outdates the tree
      R.update()
      assert.is_not_nil(held, "asked to be told when the parse is done")
      assert.equal(3, #float_lines(), "kept as it was")
      -- the cursor line now is the second screen row: three context rows would cover it
      vim.fn.winrestview({ topline = 15, lnum = 16, col = 4 })
      R.update()
      assert.are.same({}, float_lines())
      -- the parse is done
      parser.parse = nil
      parser:parse({ { 14, 40 } })
      held(nil)
      assert.is_true(vim.wait(500, function()
        return #float_lines() == 1
      end, 10))
      assert.are.same({ "  if a then" }, float_lines())
    end)
    parser.parse = nil
    assert.is_true(ok, err)
  end)

  it("keeps unchanged headers through a Lua ERROR during insertion, then reconciles on InsertLeave", function()
    local lines = { "local function demo()" }
    for _ = 1, 35 do
      lines[#lines + 1] = "  print(1)"
    end
    lines[#lines + 1] = "end"
    local buf = open(lines, "lua")
    view(22, 36, 2)
    assert.same({ lines[1] }, float_lines())
    local seen = {}
    vim.keymap.set("i", "<F7>", function()
      ctx.refresh()
      seen[#seen + 1] = float_lines()
    end, { buffer = buf })
    h.feed("oif true then<F7><Esc>")
    assert.same({ { lines[1] } }, seen)
    assert.is_true(
      vim.wait(500, function()
        return #float_lines() == 0
      end, 10),
      "the unfinished function is no longer a valid scope after InsertLeave"
    )
    vim.cmd("undo")
    view(22, 36, 2)
    assert.same({ lines[1] }, float_lines())
    vim.keymap.set("i", "<F8>", function()
      api.nvim_buf_set_lines(buf, 0, 1, false, { "local function renamed()" })
    end, { buffer = buf })
    h.feed("oif true then<F8><F7><Esc>")
    assert.same({}, seen[2], "never keep a header that changed")
  end)

  it("Python: UTF-8, trailing spaces and autoindent keep only the applicable parents", function()
    vim.opt.rtp:append(vim.fn.expand("~/.local/share/nvim/site"))
    if not vim.treesitter.language.add("python") then
      return pending("no python parser installed")
    end
    local lines = { "class Demo:", "    def work(self):" }
    for _ = 1, 35 do
      lines[#lines + 1] = "        pass"
    end
    lines[#lines + 1] = "        return caf"
    local buf = open(lines, "python")
    vim.cmd("setlocal autoindent expandtab shiftwidth=4 indentexpr= nocindent nosmartindent")
    view(22, #lines, 8)
    local seen, cols = {}, {}
    vim.keymap.set("i", "<F7>", function()
      cols[#cols + 1] = api.nvim_win_get_cursor(0)[2]
      ctx.refresh()
      seen[#seen + 1] = float_lines()
    end, { buffer = buf })
    h.feed("Aé<F7>  <F7><CR><F7><C-d><F7><C-d><F7><Esc>")
    local len = #"        return café"
    assert.same({ len, len + 2, 8, 4, 0 }, cols)
    local both = { lines[1], lines[2] }
    assert.same({ both, both, both, { lines[1] }, {} }, seen)
  end)

  it("C: retains a case at trailing blanks, on an indented blank line and while typing its next statement", function()
    local lines = { "int run(int op) {", "  switch (op) {", "  case 1:" }
    for _ = 1, 35 do
      lines[#lines + 1] = "    step();"
    end
    vim.list_extend(lines, { "  case 2:", "    break;", "  }", "}" })
    local buf = open(lines, "c")
    vim.cmd("setlocal autoindent indentexpr= nocindent nosmartindent")
    view(22, 38, 4)
    local seen = {}
    vim.keymap.set("i", "<F7>", function()
      ctx.refresh()
      seen[#seen + 1] = float_lines()
    end, { buffer = buf })
    h.feed("A  <F7><CR><F7>x = a <F7>+ b; <F7><Esc>")
    local headers = { lines[1], lines[2], lines[3] }
    assert.same({ headers, headers, headers, headers }, seen)
  end)

  it("a search typed with 'incsearch' updates the context (CmdlineChanged, CmdlineLeave)", function()
    open(LUA, "lua")
    view(15, 25, 4)
    local R = require("slop.modules.context.render")
    local updates, orig_update = 0, R.update
    R.update = function(...)
      updates = updates + 1
      return orig_update(...)
    end
    local ok, err = pcall(function()
      vim.wait(100)
      for _, ev in ipairs({ { "CmdlineChanged", "/" }, { "CmdlineLeave", "?" } }) do
        updates = 0
        api.nvim_exec_autocmds(ev[1], { pattern = ev[2] })
        vim.wait(R.THROTTLE_MS + 60)
        assert.equal(1, updates, ev[1] .. " " .. ev[2])
      end
      -- other command lines do not ask
      updates = 0
      api.nvim_exec_autocmds("CmdlineChanged", { pattern = ":" })
      vim.wait(R.THROTTLE_MS + 60)
      assert.equal(0, updates)
    end)
    R.update = orig_update
    assert.is_true(ok, err)
  end)

  it("go_to_context climbs scopes (count = depth), with a jumplist entry", function()
    open(LUA, "lua")
    vim.fn.winrestview({ topline = 40, lnum = 45, col = 6 })
    assert.is_true(ctx.go_to_context())
    assert.are.same({ 30, 4 }, api.nvim_win_get_cursor(0))
    assert.is_true(ctx.go_to_context())
    assert.are.same({ 5, 2 }, api.nvim_win_get_cursor(0))
    vim.cmd("normal! ``")
    assert.are.same({ 30, 4 }, api.nvim_win_get_cursor(0))
    api.nvim_win_set_cursor(0, { 45, 6 })
    vim.cmd("Slop context goto 3")
    assert.are.same({ 3, 0 }, api.nvim_win_get_cursor(0))
    assert.is_false(ctx.go_to_context(), "nothing above the outermost scope")
    -- <Plug> mapping exists, no default lhs
    assert.truthy(vim.fn.maparg("<Plug>(slop-context-jump)", "n") ~= "")
    -- a target inside a closed fold: the fold opens ('foldopen' has "block", as for `[{`)
    vim.wo.foldmethod = "manual"
    vim.cmd("28,32fold")
    api.nvim_win_set_cursor(0, { 45, 6 })
    assert.equal(28, vim.fn.foldclosed(30))
    assert.is_true(ctx.go_to_context())
    assert.are.same({ 30, 4 }, api.nvim_win_get_cursor(0))
    assert.equal(-1, vim.fn.foldclosed(30))
  end)

  it("cloak masks the header using the source path and buffer override, including changes while pinned", function()
    local lines = vim.deepcopy(LUA)
    lines[3] = "function M.outer(a, -- token=hunter22"
    open(lines, "lua", {})
    require("slop").setup({
      context = {},
      cloak = {
        cloak_on_leave = true,
        patterns = { { file_pattern = "*.lua", cloak_pattern = "=.+" } },
      },
    })
    require("slop").load("cloak")
    view(15, 25, 4)
    assert.equal("function M.outer(a, -- token=hunter22", float_lines()[1])
    local row = screen_row(1, 60)
    assert.falsy(row:find("hunter22", 1, true), row)
    assert.matches("token=%*+", row)
    local cloak = require("slop").cloak
    assert.equal(api.nvim_get_current_buf(), vim.b[wstate().buf].slop_context_source)
    cloak.disable("buffer")
    redraw()
    assert.matches("token=hunter22", screen_row(1, 60), "the header follows a buffer override in both directions")
    cloak.disable("global")
    redraw()
    assert.matches("token=hunter22", screen_row(1, 60))
    cloak.enable("buffer")
    redraw()
    assert.matches("token=%*+", screen_row(1, 60))
    ctx.refresh()
    redraw()
    assert.falsy(screen_row(1, 60):find("hunter22", 1, true))
    cloak.disable("buffer")
    ctx.disable()
    assert.is_false(cloak.is_enabled(), "closing a float does not trigger cloak_on_leave for its source")
    assert.is_false(cloak.status().global)
    pcall(function()
      require("slop.core.registry").disable("cloak")
    end)
  end)

  it("a rename into a protected path masks the already pinned header on the first redraw", function()
    local lines = vim.deepcopy(LUA)
    lines[3] = "function M.outer(a, -- token=hunter22"
    open(lines, "lua")
    require("slop").load("cloak")
    view(15, 25, 4)
    vim.wait(100)
    assert.matches("token=hunter22", screen_row(1, 60))
    local path = dir .. "/.env.lua"
    api.nvim_buf_set_name(0, path)
    redraw()
    assert.equal(path, vim.b[wstate().buf].slop_secret_path)
    assert.matches("token=%*+", screen_row(1, 60))
    vim.wait(100)
    redraw()
    assert.falsy(screen_row(1, 60):find("hunter22", 1, true))
    require("slop.core.registry").disable("cloak")
  end)

  it("health section", function()
    open(LUA, "lua")
    local out = {}
    local orig = vim.health
    vim.health = setmetatable({}, {
      __index = function(_, k)
        return function(msg)
          out[#out + 1] = k .. ": " .. msg
        end
      end,
    })
    local ok, err = pcall(require("slop.core.registry").spec("context").health)
    vim.health = orig
    assert.is_true(ok, err)
    local text = table.concat(out, "\n")
    assert.matches("ok: parsers with context node types: [^\n]*c, [^\n]*lua", text)
    assert.matches("open filetypes with a parser: lua", text)
  end)
end)
