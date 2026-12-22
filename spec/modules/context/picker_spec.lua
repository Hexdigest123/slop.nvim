local h = require("helpers")
local api = vim.api

describe("context picker", function()
  local ctx, buf, win, select_before, fzf_before
  local start = { 24, 6 }

  before_each(function()
    h.reset()
    vim.notify = function() end
    vim.cmd("silent! %bwipe!")
    vim.cmd("silent! only")
    select_before = vim.ui.select
    fzf_before = package.loaded["fzf-lua"]
    require("slop").setup({
      ai = false,
      ui = { picker = "builtin" },
      context = { max_lines = 1 },
      cloak = { patterns = { { file_pattern = "*.lua", cloak_pattern = "(token=).+", replace = "%1" } } },
    })
    h.source_plugin()
    local lines = { "local function outer(x) -- token=TESTVALUE", "  if x then", "    for i = 1, x do" }
    for i = 1, 40 do
      lines[#lines + 1] = "      work(" .. i .. ")"
    end
    vim.list_extend(lines, { "    end", "  end", "end" })
    local path = h.tmpdir("context-pick") .. "/sample.lua"
    h.write(path, table.concat(lines, "\n"))
    vim.cmd.edit(vim.fn.fnameescape(path))
    vim.bo.filetype = "lua"
    win, buf = api.nvim_get_current_win(), api.nvim_get_current_buf()
    vim.fn.winrestview({ topline = 14, lnum = start[1], col = start[2] })
    ctx = require("slop").context
    ctx.refresh()
  end)

  after_each(function()
    vim.ui.select = select_before
    package.loaded["fzf-lua"] = fzf_before
    vim.cmd("stopinsert")
    require("slop.core.registry").disable("context")
    require("slop.core.registry").disable("cloak")
    vim.cmd("silent! %bwipe!")
  end)

  it("lists all parents inside out, filters by redacted header and jumps back with ``", function()
    assert.same({ { row = 2, col = 4, rows = 1 } }, ctx.contexts())
    require("slop").cloak.disable("global")
    local picker = assert(ctx.pick())
    local items = picker._state.items
    assert.equal(3, #items)
    assert.falsy(vim.inspect(items):find("TESTVALUE", 1, true), "no raw values in the picker payload")
    local lines = api.nvim_buf_get_lines(picker._bufs.list, 0, -1, false)
    assert.same({ "3  for i = 1, x do", "2  if x then", "1  local function outer(x) -- token=<redacted>" }, lines)
    h.feed("iouter<CR>")
    assert.is_true(vim.wait(500, function()
      return api.nvim_get_current_win() == win and api.nvim_win_get_cursor(win)[1] == 1
    end, 10))
    assert.same({ 1, 0 }, api.nvim_win_get_cursor(win))
    vim.cmd("normal! ``")
    assert.same(start, api.nvim_win_get_cursor(win))
  end)

  it("the command uses the configured backend and opens a fold over the selected scope", function()
    require("slop").setup({ ai = false, ui = { picker = "select" } })
    vim.b[buf].slop_secret_path = ".env.lua"
    vim.wo.foldmethod = "manual"
    vim.cmd("1,4fold")
    api.nvim_win_set_cursor(win, start)
    local labels = {}
    vim.ui.select = function(items, opts, accept)
      for i, item in ipairs(items) do
        labels[i] = opts.format_item(item)
      end
      accept(items[2])
    end
    vim.cmd("Slop context pick")
    assert.same({ "3  <redacted>", "2  <redacted>", "1  <redacted>" }, labels)
    assert.is_true(vim.wait(500, function()
      return vim.fn.line(".") == 2
    end, 10))
    assert.same({ 2, 2 }, api.nvim_win_get_cursor(win))
    assert.equal(-1, vim.fn.foldclosed(2))
  end)

  it("cancellation, stale selections and replaced pickers never jump or change the jump mark", function()
    local choose
    package.loaded["slop.core.ui.picker"] = {
      pick = function(items, opts)
        choose = function(index)
          opts.on_select(items[index])
        end
      end,
    }
    local function expect_no_jump(fn)
      local before, mark = api.nvim_win_get_cursor(0), vim.fn.getpos("''")
      fn()
      assert.same(before, api.nvim_win_get_cursor(0))
      assert.same(mark, vim.fn.getpos("''"))
    end
    ctx.pick()
    expect_no_jump(choose)
    ctx.pick()
    local stale = choose
    ctx.pick()
    expect_no_jump(function()
      stale(1)
    end)
    api.nvim_buf_set_lines(buf, 0, 1, false, { "local function changed(x)" })
    expect_no_jump(function()
      choose(2)
    end)
    ctx.pick()
    api.nvim_win_set_cursor(win, { 23, 6 })
    expect_no_jump(function()
      choose(2)
    end)
    ctx.pick()
    vim.cmd("vsplit")
    expect_no_jump(function()
      choose(2)
    end)
    assert.same({ 23, 6 }, api.nvim_win_get_cursor(win))
    vim.cmd("close")
    ctx.pick()
    vim.cmd("enew!")
    expect_no_jump(function()
      choose(1)
    end)
  end)

  it("fzf-lua can resume a cancelled pick, with the original source checks still in force", function()
    require("slop").setup({ ai = false, ui = { picker = "fzf" } })
    vim.b[buf].slop_secret_path = ".env.lua"
    local contents, opts
    package.loaded["fzf-lua"] = {
      fzf_exec = function(entries, config)
        contents, opts = entries, config
      end,
    }
    local function finish(key)
      opts.winopts.on_create()
      opts.fn_selected({ key, contents[2] })
      local done = false
      vim.schedule(function()
        done = true
      end)
      assert.is_true(vim.wait(500, function()
        return done
      end, 10))
    end
    vim.cmd("Slop context pick")
    assert.falsy(vim.inspect(contents):find("TESTVALUE", 1, true))
    finish("esc")
    assert.same(start, api.nvim_win_get_cursor(win))
    finish("enter")
    assert.same({ 2, 2 }, api.nvim_win_get_cursor(win))
    vim.cmd("normal! ``")
    assert.same(start, api.nvim_win_get_cursor(win))
    ctx.pick()
    finish("esc")
    api.nvim_buf_set_lines(buf, 1, 2, false, { "  if not x then" })
    finish("enter")
    assert.same(start, api.nvim_win_get_cursor(win), "a resumed pick cannot jump after an edit")
  end)

  it("does not open a picker without a parser or enclosing scope", function()
    local calls = 0
    package.loaded["slop.core.ui.picker"] = {
      pick = function()
        calls = calls + 1
      end,
    }
    api.nvim_win_set_cursor(win, { 1, 0 })
    ctx.pick()
    vim.cmd("enew")
    vim.cmd("Slop context pick")
    assert.equal(0, calls)
  end)
end)
