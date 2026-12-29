local h = require("helpers")

local api = vim.api

describe("core.ui.input", function()
  local input, src
  before_each(function()
    h.reset()
    vim.cmd("silent! %bwipeout!")
    vim.cmd.cd(h.tmpdir("input"))
    input = require("slop.core.ui.input")
    src = api.nvim_get_current_win()
    vim.cmd.stopinsert()
  end)

  it("opens a bordered float in insert mode and submits with <C-s>", function()
    local got
    local hd = input.open({
      title = "Edit",
      on_submit = function(t)
        got = t
      end,
    })
    assert.equal(hd.win, api.nvim_get_current_win())
    local cfg = api.nvim_win_get_config(hd.win)
    assert.equal("editor", cfg.relative)
    assert.truthy(cfg.border and #cfg.border > 0)
    assert.equal("slopprompt", vim.bo[hd.buf].filetype)
    hd:set_text({ "make it", "faster" })
    h.feed("<C-s>")
    assert.equal("make it\nfaster", got)
    assert.is_false(api.nvim_win_is_valid(hd.win))
    assert.equal(src, api.nvim_get_current_win())
  end)

  it("accepts empty lists and embedded line breaks in prompt text", function()
    local hd = input.open({ default = {}, on_submit = function() end })
    assert.equal("", hd:text())
    hd:set_text({ "a\nb", "" })
    assert.equal("a\nb\n", hd:text())
    assert.same({ 3, 0 }, api.nvim_win_get_cursor(hd.win))
    hd:set_text({})
    assert.equal("", hd:text())
    assert.same({ 1, 0 }, api.nvim_win_get_cursor(hd.win))
    hd:close()
    assert.equal(src, api.nvim_get_current_win())
  end)

  it("<CR> in normal mode submits, <Esc>/q cancel, empty cancels", function()
    local events = {}
    local function open()
      return input.open({
        default = "x",
        on_submit = function(t)
          events[#events + 1] = "submit:" .. t
        end,
        on_cancel = function()
          events[#events + 1] = "cancel"
        end,
      })
    end
    open()
    vim.cmd.stopinsert()
    h.feed("<CR>")
    open()
    h.feed("<Esc>")
    h.feed("<Esc>")
    open()
    h.feed("<Esc>q")
    local hd = open()
    hd:set_text("   ")
    h.feed("<C-s>")
    assert.same({ "submit:x", "cancel", "cancel", "cancel" }, events)
  end)

  it("leaving the window cancels exactly once", function()
    local n = 0
    local hd = input.open({
      on_submit = function() end,
      on_cancel = function()
        n = n + 1
      end,
    })
    api.nvim_set_current_win(src)
    vim.wait(100, function()
      return n > 0
    end)
    assert.equal(1, n)
    assert.is_false(api.nvim_win_is_valid(hd.win))
    hd:close()
    assert.equal(1, n)
  end)

  it("submitting or cancelling from Insert mode leaves the source window's cursor where it was", function()
    api.nvim_buf_set_lines(0, 0, -1, false, { "hello wörld foo" })
    for _, key in ipairs({ "<C-s>", "<C-c>" }) do
      api.nvim_win_set_cursor(src, { 1, 7 }) -- on "ö" (2 bytes)
      local hd = input.open({ on_submit = function() end })
      hd:set_text("x")
      -- (feedkeys runs before startinsert! takes effect: enter Insert mode by hand, as a user would be in it)
      h.feed("A" .. key)
      assert.equal(src, api.nvim_get_current_win())
      assert.equal("n", api.nvim_get_mode().mode)
      assert.same({ 1, 7 }, api.nvim_win_get_cursor(src), key)
    end
  end)

  it("leaving for another window cancels without pulling the focus back", function()
    vim.cmd("vsplit")
    local other = api.nvim_get_current_win()
    api.nvim_set_current_win(src)
    local n = 0
    input.open({
      on_submit = function() end,
      on_cancel = function()
        n = n + 1
      end,
    })
    api.nvim_set_current_win(other) -- the user goes there on purpose (<C-w>w, mouse)
    vim.wait(200, function()
      return n > 0
    end)
    assert.equal(1, n)
    assert.equal(other, api.nvim_get_current_win())
    vim.cmd("only")
  end)

  it("sizes the float for a long, wrapping default right away", function()
    vim.o.columns = 100
    local hd = input.open({ default = string.rep("word ", 60), on_submit = function() end })
    local rows = api.nvim_win_text_height(hd.win, {}).all
    assert.is_true(rows > 1)
    assert.equal(rows, api.nvim_win_get_height(hd.win))
    hd:close()
  end)

  it("anchors below a buffer region", function()
    local buf = api.nvim_get_current_buf()
    api.nvim_buf_set_lines(buf, 0, -1, false, { "a", "b", "c", "d" })
    local hd = input.open({ anchor = { buf = buf, row = 1, end_row = 2 }, on_submit = function() end })
    local cfg = api.nvim_win_get_config(hd.win)
    assert.equal("win", cfg.relative)
    assert.equal(src, cfg.win)
    hd:close()
  end)

  it("grows with its content", function()
    local hd = input.open({ on_submit = function() end })
    assert.equal(1, api.nvim_win_get_height(hd.win))
    api.nvim_buf_set_lines(hd.buf, 0, -1, false, { "1", "2", "3", "4" })
    api.nvim_exec_autocmds("TextChanged", { buffer = hd.buf })
    assert.equal(4, api.nvim_win_get_height(hd.win))
    hd:close()
  end)

  it("does not import prompt history from a linked directory", function()
    local outside = h.tmpdir("history")
    local path = outside .. "/ui/input_history.json"
    h.write(path, '{"edit":["outside"]}')
    vim.fn.mkdir(".nvim", "p")
    assert.truthy(vim.uv.fs_symlink(outside, ".nvim/state"))
    assert.same({}, input.history("edit"))
    local hd = input.open({ history = "edit", on_submit = function() end })
    hd:set_text("inside")
    h.feed("<C-s>")
    assert.equal('{"edit":["outside"]}', h.read(path))
  end)

  it("keeps a per-key history, persisted per project, navigable with <Up>/<Down>", function()
    for _, t in ipairs({ "first", "second" }) do
      local hd = input.open({ history = "test", on_submit = function() end })
      hd:set_text(t)
      h.feed("<C-s>")
    end
    assert.same({ "second", "first" }, input.history("test"))
    local path = require("slop.core.project").dir("state", "ui", "input_history.json")
    assert.truthy(vim.uv.fs_stat(path))
    local hd = input.open({ history = "test", on_submit = function() end })
    vim.cmd.stopinsert()
    h.feed("<Up>")
    assert.equal("second", hd:text())
    h.feed("<Up>")
    assert.equal("first", hd:text())
    h.feed("<Down><Down>")
    assert.equal("", hd:text())
    hd:close()
  end)

  it("completes trigger tokens via the hook and completefunc", function()
    local calls = {}
    local hd = input.open({
      on_submit = function() end,
      complete = function(lead, line)
        calls[#calls + 1] = { lead, line }
        return { "#explain", "#fix" }
      end,
    })
    assert.equal("v:lua.require'slop.core.ui.input'._completefunc", vim.bo[hd.buf].completefunc)
    api.nvim_buf_set_lines(hd.buf, 0, -1, false, { "#e" })
    api.nvim_win_set_cursor(hd.win, { 1, 2 })
    api.nvim_exec_autocmds("TextChangedI", { buffer = hd.buf })
    assert.same({ { "#e", "#e" } }, calls)
    api.nvim_buf_set_lines(hd.buf, 0, -1, false, { "do @fi" })
    api.nvim_win_set_cursor(hd.win, { 1, 6 })
    assert.equal(3, input._completefunc(1, ""))
    assert.same({ "#explain", "#fix" }, input._completefunc(0, "@fi"))
    api.nvim_exec_autocmds("TextChanged", { buffer = hd.buf })
    local marks = api.nvim_buf_get_extmarks(hd.buf, require("slop.core.util").ns("input"), 0, -1, {})
    assert.equal(1, #marks)
    hd:close()
  end)

  it("completes and highlights a multibyte trigger at its byte offset", function()
    local hd = input.open({ triggers = { "λ" }, default = "λ use λcode ", on_submit = function() end })
    api.nvim_win_set_cursor(hd.win, { 1, #"λ use λcode" })
    assert.equal(#"λ use ", input._completefunc(1, ""))
    local marks = api.nvim_buf_get_extmarks(hd.buf, require("slop.core.util").ns("input"), 0, -1, { details = true })
    assert.equal(1, #marks)
    assert.equal(#"λ use ", marks[1][3])
    assert.equal(#"λ use λcode", marks[1][4].end_col)
    hd:close()
  end)

  it("keeps its buffer: a command that would edit another buffer in the prompt window fails", function()
    local events = {}
    local other = api.nvim_create_buf(true, false)
    local hd = input.open({
      on_submit = function(t)
        events[#events + 1] = "submit:" .. t
      end,
      on_cancel = function()
        events[#events + 1] = "cancel"
      end,
    })
    hd:set_text("make it @faster")
    vim.cmd.stopinsert()
    -- (gf on an @file token, <C-^>, <C-o> and :bnext end in the same place)
    for _, cmd in ipairs({ "enew", "buffer " .. other, "bnext" }) do
      local ok, err = pcall(vim.cmd, cmd)
      assert.is_false(ok, cmd)
      assert.matches("E1513", err)
    end
    assert.equal(hd.buf, api.nvim_win_get_buf(hd.win))
    assert.equal("make it @faster", hd:text())
    assert.same({}, events)
    h.feed("<C-s>") -- and its keys still work
    assert.same({ "submit:make it @faster" }, events)
  end)

  it("a history file with entries of the wrong type does not break the prompt", function()
    local path = require("slop.core.project").state("ui", "input_history.json")
    h.write(path, '{"bad": "not a list", "obj": {"a": 1}, "mixed": [1, "kept", {"x": 1}, null, "too"]}')
    assert.same({}, input.history("bad"))
    assert.same({}, input.history("obj"))
    assert.same({ "kept", "too" }, input.history("mixed"))
    local got
    local hd = input.open({
      history = "bad",
      on_submit = function(t)
        got = t
      end,
    })
    hd:set_text("first")
    h.feed("<C-s>") -- (adding to a history that was a string threw, and on_submit never ran)
    assert.equal("first", got)
    assert.same({ "first" }, input.history("bad"))
    hd = input.open({ history = "mixed", on_submit = function() end })
    vim.cmd.stopinsert()
    h.feed("<Up>")
    assert.equal("kept", hd:text())
    h.feed("<Up>")
    assert.equal("too", hd:text())
    hd:close()
    assert.same({ "kept", "too" }, vim.json.decode(h.read(path)).mixed) -- written back clean
  end)
end)
