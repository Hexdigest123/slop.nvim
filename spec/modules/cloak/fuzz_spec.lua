local check = require("fuzz").check
local api = vim.api
local cloak = require("slop.modules.cloak")
local render = require("slop.modules.cloak.render")
local ns = require("slop.core.util").ns("cloak.conceal")

local function start(mode)
  cloak.setup(vim.tbl_extend("force", cloak.defaults, {
    render = mode,
    builtin_patterns = false,
    disable_completion = false,
    highlight_group = "Comment",
    patterns = { { file_pattern = "*.tiles", cloak_pattern = "@[^|]+" } },
  }))
  cloak.api.attach(0, "drawing.tiles")
end

local glyphs = { "x", "界", "é", "Ω", "🌻", " ", "\t" }
local function sample(rand)
  local t = {}
  for i = 1, rand(4) do
    t[i] = glyphs[rand(#glyphs)]
  end
  return table.concat(t)
end

local function marks()
  local out = {}
  for _, m in ipairs(api.nvim_buf_get_extmarks(0, ns, 0, -1, { details = true })) do
    local d = assert(m[4])
    assert.equal(m[2], d.end_row)
    out[#out + 1] = { m[2], m[3], d.end_col, d.virt_text_pos, d.virt_text }
  end
  return out
end

local function options(win)
  local o = vim.wo[win or 0]
  return { o.wrap, o.foldtext, o.conceallevel, o.concealcursor }
end

local function buffer_options(buf)
  return { vim.bo[buf].buflisted, vim.b[buf].completion, vim.bo[buf].autocomplete }
end

local function screen_row(win, row, width)
  local pos, cells = api.nvim_win_get_position(win), {}
  for i = 1, width do
    cells[i] = vim.fn.screenstring(pos[1] + row, pos[2] + i)
  end
  return table.concat(cells)
end

describe("cloak display properties", function()
  after_each(function()
    if render._state.active then
      cloak.teardown()
    end
    vim.cmd("silent! tabonly!")
    vim.cmd("silent! only!")
    vim.cmd("silent! %bwipe!")
    vim.cmd("set ambiwidth& display&")
  end)

  it("fits overlays to the screen cells between delimiters across option changes without edits", function()
    start("overlay")
    vim.wo[0][0].listchars = "eol:$"
    check(61293, 24, function(rand)
      vim.bo.tabstop = rand(2, 7)
      vim.bo.vartabstop = ({ "", "0", "3,5", "2,3,4" })[rand(4)]
      vim.wo[0][0].list = rand(2) == 1
      local head, item = sample(rand) .. "@", sample(rand) .. "\tΩ\1"
      api.nvim_set_current_line(head .. item .. "|ok")
      local function verify()
        vim.cmd("redraw!")
        local col = vim.fn.strdisplaywidth(head)
        local width = vim.fn.strdisplaywidth(item, col)
        local cells = {}
        for i = 1, width + 3 do
          cells[i] = vim.fn.screenstring(1, col + i)
        end
        assert.equal(("*"):rep(width) .. "|ok", table.concat(cells))
      end
      vim.o.ambiwidth, vim.o.display = "double", "uhex"
      verify()
      vim.o.ambiwidth = "single"
      verify()
      vim.o.display = ""
      verify()
    end)
  end)

  it("positions inline marks by byte and sizes them by cell after edits and line previews", function()
    start("conceal")
    vim.bo.tabstop = 3
    check(10319, 30, function(rand)
      local lines, expected = {}, {}
      for row = 0, rand(5) - 1 do
        local line = sample(rand)
        for _ = 1, rand(0, 3) do
          line = line .. "@"
          local item = sample(rand)
          local width = vim.fn.strdisplaywidth(item, vim.fn.strdisplaywidth(line))
          expected[#expected + 1] = { row, #line, #line + #item, "inline", { { ("*"):rep(width), "Comment" } } }
          line = line .. item .. "|"
        end
        lines[row + 1] = line
      end
      api.nvim_buf_set_lines(0, 0, -1, false, lines)
      vim.cmd("redraw")
      assert.same(expected, marks())
      local first, count = rand(#lines) - 1, rand(3)
      api.nvim_win_set_cursor(0, { first + 1, 0 })
      assert.is_true(cloak.api.preview_line(count))
      vim.cmd("redraw")
      local remaining = vim.tbl_filter(function(m)
        return m[1] < first or m[1] >= first + count
      end, expected)
      assert.same(remaining, marks())
    end)
  end)

  it("restores window options and clears inline marks on toggles and teardown while hidden", function()
    local buf, other = api.nvim_get_current_buf(), api.nvim_create_buf(false, true)
    api.nvim_set_current_line("tile@" .. ("dots"):rep(32) .. "|ok")
    check(78012, 12, function(rand)
      vim.wo[0][0].conceallevel = rand(0, 1)
      local original = options()
      local mode = rand(2) == 1 and "overlay" or "conceal"
      start(mode)
      vim.cmd("redraw!")
      local active = options()
      assert.equal(mode == "conceal" and 1 or 0, #marks())
      cloak.api.disable("buffer")
      assert.same(original, options())
      assert.same({}, marks())
      cloak.api.enable()
      vim.cmd("redraw!")
      local win = api.nvim_get_current_win()
      local close = rand(2) == 1
      if close then
        vim.cmd("split")
      end
      api.nvim_set_current_buf(other)
      if close then
        -- Changing focus leaves the first window on screen with its options and scroll position.
        vim.cmd("wincmd p")
        local left = mode == "overlay" and 24 or 0
        vim.fn.winrestview({ col = left + 1, leftcol = left })
        vim.cmd("wincmd p")
        assert.same(active, options(win))
        assert.equal(left, vim.fn.getwininfo(win)[1].leftcol)
        api.nvim_win_close(win, true)
      end
      cloak.teardown()
      api.nvim_set_current_buf(buf)
      assert.same(original, options())
      assert.same({}, marks())
    end)
  end)

  it("restores each view's own options, including values that already match the mask", function()
    local buf, other = api.nvim_get_current_buf(), api.nvim_create_buf(false, true)
    api.nvim_set_current_line("drawing@tile|ok")
    vim.cmd("vsplit")
    local wins = api.nvim_list_wins()
    check(27041, 12, function(rand)
      local original = {}
      vim.bo[buf].buflisted = rand(2) == 1
      vim.b[buf].completion = ({ true, false })[rand(3)]
      vim.bo[buf].autocomplete = ({ true, false })[rand(3)]
      local before = buffer_options(buf)
      for i, win in ipairs(wins) do
        local o = vim.wo[win][0]
        o.wrap, o.foldtext = i == 1, i == 1 and "foldtext()" or ""
        o.conceallevel, o.concealcursor = i == 1 and rand(0, 1) or 2, i == 1 and "n" or "nvic"
        original[win] = options(win)
      end
      local mode = rand(2) == 1 and "overlay" or "conceal"
      start(mode)
      local src = wins[rand(2)]
      local copy
      if rand(3) == 1 then
        api.nvim_set_current_win(src == wins[1] and wins[2] or wins[1])
        copy = api.nvim_open_win(buf, false, { split = "below", win = src })
      else
        api.nvim_set_current_win(src)
        vim.cmd(rand(2) == 1 and "split" or "tab split")
        copy = api.nvim_get_current_win()
      end
      original[copy] = original[src]
      api.nvim_win_set_buf(src, other)
      api.nvim_win_set_buf(src, buf)
      cloak.api.disable("buffer")
      for win, opts in pairs(original) do
        assert.same(opts, options(win), mode .. " disable " .. win)
      end
      -- While disabled, Neovim saves the second view's own nowrap/foldtext values.
      api.nvim_win_set_buf(wins[2], other)
      cloak.api.enable()
      api.nvim_win_set_buf(wins[2], buf)
      local next_mode = mode == "overlay" and "conceal" or "overlay"
      render.reconfigure(vim.tbl_extend("force", render._state.cfg, {
        render = next_mode,
        disable_completion = true,
        nobuflisted = true,
      }))
      assert.same({ false, false, false }, buffer_options(buf))
      cloak.teardown()
      assert.same(before, buffer_options(buf))
      for win, opts in pairs(original) do
        assert.same(opts, options(win), next_mode .. " teardown " .. win)
      end
      api.nvim_win_close(copy, true)
    end)
  end)

  it("redraws scrolled overlays and previews independently in splits with different tab widths", function()
    local first = api.nvim_get_current_win()
    vim.cmd("vsplit")
    local second = api.nvim_get_current_win()
    vim.wo[second][0].listchars, vim.wo[second][0].list = "eol:$", true
    start("overlay")
    check(93173, 20, function(rand)
      local body = ("x"):rep(rand(20, 32)) .. "\t" .. ("y"):rep(rand(6, 12))
      vim.bo.tabstop = rand(3, 8)
      api.nvim_set_current_line("tile@" .. body .. "|ok")
      local expected = {}
      for _, win in ipairs({ first, second }) do
        local left = rand(6, 18)
        api.nvim_win_call(win, function()
          vim.fn.winrestview({ col = left + 1, leftcol = left })
          local width = vim.fn.strdisplaywidth(body, 5)
          expected[win] = ("tile@" .. ("*"):rep(width) .. "|ok"):sub(left + 1, left + api.nvim_win_get_width(win))
        end)
      end
      local function verify()
        vim.cmd("redraw")
        for win, text in pairs(expected) do
          assert.equal(text, screen_row(win, 1, #text))
        end
      end
      verify()
      assert.is_true(cloak.api.preview_line())
      vim.cmd("redraw")
      local peer = api.nvim_get_current_win() == first and second or first
      assert.equal(expected[peer], screen_row(peer, 1, #expected[peer]))
      assert.equal("x", screen_row(0, 1, 1))
      if rand(2) == 1 then
        api.nvim_set_current_win(peer)
      else
        vim.cmd("noautocmd wincmd w")
      end
      verify()
    end)
  end)

  it("keeps a second view masked before it has the conceal options of the first", function()
    local first = api.nvim_get_current_win()
    api.nvim_set_current_line("drawing@tile|ok")
    vim.wo[first][0].concealcursor, vim.wo[first][0].conceallevel = "i", 1
    start("conceal")
    vim.cmd("redraw")
    vim.cmd("noautocmd vsplit")
    local second = api.nvim_get_current_win()
    for level = 0, 2 do
      vim.cmd("noautocmd setlocal conceallevel=" .. level .. " concealcursor=")
      vim.cmd("redraw")
      assert.equal("drawing@****|ok", screen_row(0, 1, 15))
      assert.equal("drawing@****|ok", screen_row(first, 1, 15))
    end
    assert(vim.wait(200, function()
      return vim.wo[second].concealcursor == "nvic"
    end, 2))
    vim.cmd("redraw")
    local buf = api.nvim_get_current_buf()
    assert.is_true(cloak.api.preview_line())
    api.nvim_win_set_buf(first, api.nvim_create_buf(false, true))
    vim.cmd("redraw")
    assert.equal("drawing@tile|ok", screen_row(0, 1, 15))
    api.nvim_win_set_buf(first, buf)
    vim.cmd("noautocmd wincmd w")
    vim.cmd("redraw")
    assert.equal("drawing@****|ok", screen_row(first, 1, 15))
    cloak.teardown()
    assert.same({ true, "foldtext()", 1, "i" }, options(first))
    assert.same({ true, "foldtext()", 0, "" }, options(second))
  end)

  it("restores inherited options when a split skips WinNew or BufLeave", function()
    local buf, other = api.nvim_get_current_buf(), api.nvim_create_buf(false, true)
    api.nvim_set_current_line("drawing@tile|ok")
    local original = options()
    start("overlay")
    -- The API split briefly displays buf before installing other, without a BufLeave.
    local background = api.nvim_open_win(other, false, { split = "right" })
    local source = api.nvim_get_current_win()
    vim.cmd("noautocmd split")
    vim.cmd("redraw")
    api.nvim_win_set_buf(source, other)
    local copy = api.nvim_get_current_win()
    vim.cmd("noautocmd split") -- the last focused window is no longer showing buf
    api.nvim_win_close(copy, true) -- the source disappears before the new window's first frame
    cloak.teardown()
    assert.same(original, options())
    api.nvim_win_set_buf(background, buf)
    assert.same(original, options(background))
  end)

  it("draws a closed fold with its mask on the first frame of a background split", function()
    api.nvim_buf_set_lines(0, 0, -1, false, { "drawing@tile|ok", "end" })
    start("overlay")
    vim.cmd("1,2fold")
    local other = api.nvim_open_win(0, false, { split = "right" })
    vim.cmd("redraw")
    assert.equal("drawing@****|ok", screen_row(other, 1, 15))
  end)
end)
