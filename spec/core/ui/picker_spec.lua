local h = require("helpers")

--- Use the real core.ui.float when implemented; otherwise a minimal double (owner: term).
local function ensure_float()
  local float = require("slop.core.ui.float")
  local ok, handle = pcall(float.open, { enter = false, width = 0.3, height = 0.3 })
  if ok then
    handle:close()
    return
  end
  local Handle = {}
  Handle.__index = Handle
  function Handle:is_valid()
    return vim.api.nvim_win_is_valid(self.win)
  end
  function Handle:close()
    if self:is_valid() then
      vim.api.nvim_win_close(self.win, true)
    end
  end
  function Handle:update() end
  package.loaded["slop.core.ui.float"] = {
    border = function()
      return "rounded"
    end,
    open = function(o)
      local buf = o.buf or vim.api.nvim_create_buf(false, true)
      local function size(s, total)
        return type(s) == "function" and s() or (s <= 1 and math.floor(total * s) or s)
      end
      local win = vim.api.nvim_open_win(buf, o.enter ~= false, {
        relative = "editor",
        row = o.row or 1,
        col = o.col or 1,
        width = size(o.width or 0.5, vim.o.columns),
        height = size(o.height or 0.5, vim.o.lines),
        border = "rounded",
      })
      local hd = setmetatable({ buf = buf, win = win }, Handle)
      if o.on_close then
        vim.api.nvim_create_autocmd("WinClosed", { pattern = tostring(win), once = true, callback = o.on_close })
      end
      return hd
    end,
  }
end

local function wait_for(fn)
  assert.is_true(vim.wait(2000, fn, 10), "timed out")
end

describe("core.ui.picker", function()
  local picker
  before_each(function()
    h.reset()
    vim.notify = function() end
    require("slop").setup({})
    ensure_float()
    picker = require("slop.core.ui.picker")
  end)

  describe("pure helpers", function()
    it("text() uses format, item.text or tostring", function()
      assert.equal("abc", picker.text({ text = "abc" }))
      assert.equal("42", picker.text(42))
      assert.equal(
        "GET /x",
        picker.text({}, {
          format = function()
            return { { "GET", "Keyword" }, { " /x" } }
          end,
        })
      )
    end)

    it("filter() keeps order for an empty query and fuzzy-matches otherwise", function()
      local items = { "alpha", "beta", "gamma", "alphabet" }
      local all = picker.filter(items, "")
      assert.equal(4, #all)
      assert.equal("alpha", all[1].item)
      local m = picker.filter(items, "alp")
      local got = vim.tbl_map(function(x)
        return x.item
      end, m)
      table.sort(got)
      assert.are.same({ "alpha", "alphabet" }, got)
      assert.are.same({ 0, 1, 2 }, m[1].positions)
    end)

    it("filter() reports byte positions for multibyte text", function()
      local m = picker.filter({ "é-x" }, "x")
      assert.are.same({ 3 }, m[1].positions)
    end)

    it("filter() positions stay right after combining characters (NFD names)", function()
      local text = "e\204\129cole.txt" -- e + U+0301 COMBINING ACUTE ACCENT
      local m = picker.filter({ text }, "co")
      local got = {}
      for _, p in ipairs(m[1].positions) do
        got[#got + 1] = vim.fn.strcharpart(text:sub(p + 1), 0, 1)
      end
      assert.are.same({ "c", "o" }, got)
    end)

    it("fzf_key() translates vim key notation", function()
      assert.equal("ctrl-v", picker.fzf_key("<C-v>"))
      assert.equal("alt-x", picker.fzf_key("<M-x>"))
      assert.equal("enter", picker.fzf_key("<CR>"))
      assert.equal("ctrl-space", picker.fzf_key("<C-Space>"))
    end)

    it("backend() honours opts/config and falls back to builtin without fzf-lua", function()
      assert.equal("select", picker.backend({ backend = "select" }))
      assert.equal("builtin", picker.backend({ backend = "builtin" }))
      package.loaded["fzf-lua"] = nil
      local saved = package.preload["fzf-lua"]
      assert.equal("builtin", picker.backend({ backend = "auto" }))
      assert.equal("builtin", picker.backend({ backend = "fzf" }))
      package.preload["fzf-lua"] = function()
        return {}
      end
      assert.equal("fzf", picker.backend({ backend = "auto" }))
      package.preload["fzf-lua"] = saved
      package.loaded["fzf-lua"] = nil
      require("slop").setup({ ui = { picker = "select" } })
      assert.equal("select", picker.backend())
    end)
  end)

  describe("builtin backend", function()
    local function open(items, extra)
      local got = { called = 0 }
      local opts = vim.tbl_extend("force", {
        backend = "builtin",
        prompt = "Test",
        on_select = function(item, action)
          got.called = got.called + 1
          got.item, got.action = item, action
        end,
      }, extra or {})
      local hd = picker.pick(items, opts)
      return hd, got
    end

    local function type_query(hd, q)
      vim.api.nvim_buf_set_lines(hd._bufs.prompt, 0, -1, false, { q })
      vim.api.nvim_exec_autocmds("TextChangedI", { buffer = hd._bufs.prompt })
    end

    it("shows items, filters, moves and selects", function()
      local hd, got = open({ "one", "two", "three" })
      assert.equal(3, #hd._state.matches)
      assert.are.same({ "one", "two", "three" }, vim.api.nvim_buf_get_lines(hd._bufs.list, 0, -1, false))
      type_query(hd, "t")
      assert.equal(2, #hd._state.matches)
      hd._move(1)
      local expected = hd._state.matches[2].item
      hd._accept()
      wait_for(function()
        return got.called == 1
      end)
      assert.equal(expected, got.item)
      assert.is_nil(got.action)
      assert.is_false(vim.api.nvim_win_is_valid(hd._handles.prompt.win))
      assert.is_false(vim.api.nvim_win_is_valid(hd._handles.list.win))
    end)

    it("prompt keymaps drive the picker (<C-n>, <CR>) and action keys", function()
      local hd, got = open({ "a", "b" }, { actions = { ["<C-v>"] = "vsplit" } })
      local maps = vim.api.nvim_buf_get_keymap(hd._bufs.prompt, "i")
      local lhs = {}
      for _, m in ipairs(maps) do
        lhs[m.lhs] = true
      end
      assert.truthy(lhs["<C-N>"] and lhs["<CR>"] and lhs["<C-V>"] and lhs["<Esc>"])
      assert.is_nil(lhs["<Tab>"])
      h.feed("<C-n>")
      assert.equal(2, hd._state.sel)
      h.feed("<C-v>")
      wait_for(function()
        return got.called == 1
      end)
      assert.equal("b", got.item)
      assert.equal("vsplit", got.action)
    end)

    it("selecting or cancelling from Insert mode leaves the source window's cursor where it was", function()
      local src = vim.api.nvim_get_current_win()
      vim.api.nvim_buf_set_lines(0, 0, -1, false, { "hello wörld foo" })
      for _, key in ipairs({ "<CR>", "<Esc>", "<C-c>" }) do
        vim.api.nvim_win_set_cursor(src, { 1, 7 }) -- on "ö" (2 bytes)
        local _, got = open({ "a", "b" })
        -- (feedkeys runs before startinsert! takes effect: enter Insert mode by hand, as a user would be in it)
        h.feed("i" .. key)
        wait_for(function()
          return got.called == 1
        end)
        assert.equal(src, vim.api.nvim_get_current_win())
        assert.equal("n", vim.api.nvim_get_mode().mode)
        assert.same({ 1, 7 }, vim.api.nvim_win_get_cursor(src), key)
      end
    end)

    it("closing after the user left the prompt does not end Insert mode in the window they went to", function()
      local src = vim.api.nvim_get_current_win()
      vim.api.nvim_buf_set_lines(0, 0, -1, false, { "abc" })
      vim.api.nvim_win_set_cursor(src, { 1, 1 })
      local hd, got = open({ "a", "b" })
      -- selene: allow(global_usage)
      _G.slop_test_leave = function()
        vim.api.nvim_set_current_win(src) -- still inserting, as after a mouse click into another window
        hd.close()
      end
      -- "X" is typed after the close: inserted when Insert mode survived (a Normal-mode X would delete the "a")
      h.feed("i<Cmd>lua _G.slop_test_leave()<CR>X")
      -- selene: allow(global_usage)
      _G.slop_test_leave = nil
      wait_for(function()
        return got.called == 1
      end)
      assert.is_nil(got.item)
      assert.are.same({ "aXbc" }, vim.api.nvim_buf_get_lines(0, 0, -1, false))
    end)

    it("cancel calls on_select(nil) exactly once", function()
      local hd, got = open({ "a" })
      hd.close()
      hd.close()
      wait_for(function()
        return got.called == 1
      end)
      vim.wait(50)
      assert.equal(1, got.called)
      assert.is_nil(got.item)
    end)

    it("closing a picker window cancels", function()
      local hd, got = open({ "a" })
      vim.api.nvim_win_close(hd._handles.list.win, true)
      wait_for(function()
        return got.called == 1
      end)
      assert.is_nil(got.item)
      assert.is_false(vim.api.nvim_win_is_valid(hd._handles.prompt.win))
    end)

    it("renders the preview (lines + filetype, path + lnum)", function()
      vim.o.columns, vim.o.lines = 160, 50
      local dir = h.tmpdir("pv")
      h.write(dir .. "/x.lua", "local a = 1\nlocal b = 2\nlocal c = 3\n")
      local items = { { text = "lines" }, { text = "file" } }
      local hd = open(items, {
        preview = function(it)
          if it.text == "lines" then
            return { lines = { "{", '  "a": 1', "}" }, filetype = "json" }
          end
          return { path = dir .. "/x.lua", lnum = 2 }
        end,
      })
      assert.not_nil(hd._bufs.preview)
      assert.are.same({ "{", '  "a": 1', "}" }, vim.api.nvim_buf_get_lines(hd._bufs.preview, 0, -1, false))
      assert.equal("json", vim.bo[hd._bufs.preview].filetype)
      hd._move(1)
      assert.equal("local b = 2", vim.api.nvim_buf_get_lines(hd._bufs.preview, 1, 2, false)[1])
      assert.equal(2, vim.api.nvim_win_get_cursor(hd._handles.preview.win)[1])
      assert.equal("lua", vim.bo[hd._bufs.preview].filetype)
      assert.equal(dir .. "/x.lua", vim.b[hd._bufs.preview].slop_secret_path)
      hd.close()
    end)

    it("lines previews of a file are tagged with its path, so cloak masks them like the file", function()
      vim.o.columns, vim.o.lines = 160, 50
      local items = { { text = "req" }, { text = "plain" } }
      local hd = open(items, {
        preview = function(it)
          if it.text == "req" then
            -- e.g. rest: one request block of an .http file
            return { lines = { "GET https://x", "Authorization: Bearer abc" }, path = "/p/api.http" }
          end
          return { lines = { "nothing secret" } }
        end,
      })
      local pbuf = hd._bufs.preview
      assert.are.same({ "GET https://x", "Authorization: Bearer abc" }, vim.api.nvim_buf_get_lines(pbuf, 0, -1, false))
      assert.equal("/p/api.http", vim.b[pbuf].slop_secret_path)
      assert.equal("http", vim.bo[pbuf].filetype)
      assert.is_true(require("slop.core.secrets").is_cloaked(pbuf))
      hd._move(1)
      -- the next preview is not that file any more
      assert.is_nil(vim.b[pbuf].slop_secret_path)
      assert.equal("", vim.bo[pbuf].filetype)
      hd.close()
    end)

    it("clears a missing preview and distinguishes it from a failed preview", function()
      vim.o.columns, vim.o.lines = 160, 50
      local hd = open({ "code", "missing", "broken" }, {
        preview = function(it)
          if it == "code" then
            return { lines = { "return 1" }, filetype = "lua" }
          elseif it == "broken" then
            error("oops")
          end
        end,
      })
      local buf = hd._bufs.preview
      hd._move(1)
      assert.same({ "" }, vim.api.nvim_buf_get_lines(buf, 0, -1, false))
      assert.equal("", vim.bo[buf].filetype)
      hd._move(1)
      assert.matches("preview error: .*oops", vim.api.nvim_buf_get_lines(buf, 0, 1, false)[1])
      hd.close()
    end)

    it("previews never throw: NUL bytes, directories, unreadable files, newlines in lines", function()
      vim.o.columns, vim.o.lines = 160, 50
      local dir = h.tmpdir("pv-odd")
      local f = assert(io.open(dir .. "/nul.txt", "wb"))
      f:write("a\0b\nsecond\n")
      f:close()
      h.write(dir .. "/locked.txt", "secret\n")
      vim.uv.fs_chmod(dir .. "/locked.txt", 0)
      local items = {
        { text = "nul", path = dir .. "/nul.txt" },
        { text = "dir", path = dir },
        { text = "locked", path = dir .. "/locked.txt" },
        { text = "newlines" },
      }
      local hd = open(items, {
        preview = function(it)
          return it.path and { path = it.path } or { lines = { "one\ntwo" } }
        end,
      })
      local function preview()
        return vim.api.nvim_buf_get_lines(hd._bufs.preview, 0, -1, false)
      end
      assert.are.same({ "a\0b", "second" }, preview())
      hd._move(1)
      assert.matches("directory", preview()[1])
      hd._move(1)
      local locked = preview()
      assert.equal(1, #locked)
      assert.truthy(locked[1] == "secret" or locked[1]:find("E484", 1, true), locked[1]) -- root can read it
      hd._move(1)
      assert.are.same({ "one", "two" }, preview())
      hd.close()
      vim.uv.fs_chmod(dir .. "/locked.txt", 420)
    end)

    it("a failing setup closes its floats, wipes its buffers and re-raises", function()
      local wins, bufs = #vim.api.nvim_list_wins(), #vim.api.nvim_list_bufs()
      local calls = 0
      local ok, err = pcall(picker.pick, function()
        error("producer boom")
      end, {
        backend = "builtin",
        on_select = function()
          calls = calls + 1
        end,
      })
      assert.is_false(ok)
      assert.matches("producer boom", err)
      assert.equal(wins, #vim.api.nvim_list_wins())
      assert.equal(bufs, #vim.api.nvim_list_bufs())
      vim.wait(50)
      assert.equal(0, calls)
      assert.equal("n", vim.api.nvim_get_mode().mode)
    end)

    it("the preview column ends on the same row as the list", function()
      vim.o.columns, vim.o.lines = 160, 50
      local hd = open({ "a" }, {
        preview = function()
          return { lines = { "x" } }
        end,
      })
      local function bottom(win)
        return vim.api.nvim_win_get_position(win)[1] + vim.api.nvim_win_get_config(win).height + 1
      end
      assert.equal(bottom(hd._handles.list.win), bottom(hd._handles.preview.win))
      hd.close()
    end)

    it("supports async item producers", function()
      local deliver
      local hd, got = open(function(cb)
        deliver = cb
      end)
      assert.is_true(hd._state.loading)
      assert.matches("loading", vim.api.nvim_buf_get_lines(hd._bufs.list, 0, 1, false)[1])
      deliver({ "x", "y" })
      wait_for(function()
        return not hd._state.loading
      end)
      assert.equal(2, #hd._state.matches)
      hd._accept()
      wait_for(function()
        return got.called == 1
      end)
      assert.equal("x", got.item)
    end)

    it("multi-select returns marked items (or the current one)", function()
      local hd, got = open({ "a", "b", "c" }, { multi = true })
      h.feed("<C-Space>")
      h.feed("<C-Space>")
      hd._accept()
      wait_for(function()
        return got.called == 1
      end)
      assert.are.same({ "a", "b" }, got.item)
    end)

    it("keys right behind the typed query act on the filtered list (no TextChangedI while keys wait)", function()
      -- feedkeys("…", "x") is typeahead from start to end, like a mapping, a macro, a paste or fast typing on a
      -- slow list: the filter autocmd has not run when <CR> arrives
      local _, got = open({ "docs", "explain", "fix", "tests" })
      h.feed("ifix<CR>")
      wait_for(function()
        return got.called == 1
      end)
      assert.equal("fix", got.item)
      local items = { "one", "two", "three" }
      local second = picker.filter(items, "t")[2].item
      _, got = open(items, { actions = { ["<C-v>"] = "vsplit" } })
      h.feed("it<C-n><C-v>")
      wait_for(function()
        return got.called == 1
      end)
      assert.equal(second, got.item)
      assert.equal("vsplit", got.action)
      local hd
      hd, got = open({ "a", "b", "c" }, { multi = true })
      h.feed("ic<C-Space>")
      assert.is_true(hd._state.marks[3])
      hd.close()
    end)

    it("keeps a move made during typeahead when the delayed TextChangedI arrives", function()
      for key, row in pairs({ ["<C-n>"] = 2, ["<C-p>"] = 3 }) do
        local hd, got = open({ "docs", "test 1", "test 2", "test 3" })
        vim.api.nvim_buf_set_lines(hd._bufs.prompt, 0, -1, false, { "te" })
        h.feed(key)
        assert.equal(row, hd._state.sel)
        vim.api.nvim_exec_autocmds("TextChangedI", { buffer = hd._bufs.prompt })
        assert.equal(row, hd._state.sel)
        h.feed("<CR>")
        wait_for(function()
          return got.called == 1
        end)
        assert.equal("test " .. row, got.item)
      end
    end)

    it("its windows keep their buffers (:enew in the prompt would leave a picker nothing can close)", function()
      local hd, got = open({ "a", "b" })
      vim.cmd.stopinsert()
      local ok, err = pcall(vim.cmd, "enew")
      assert.is_false(ok)
      assert.matches("E1513", err)
      assert.equal(hd._bufs.prompt, vim.api.nvim_win_get_buf(hd._handles.prompt.win))
      assert.is_true(vim.wo[hd._handles.list.win].winfixbuf)
      h.feed("<Esc>")
      wait_for(function()
        return got.called == 1
      end)
      assert.is_nil(got.item)
    end)

    it("writes only the rows the list window shows, scrolled with the selection", function()
      local items = {}
      for i = 1, 500 do
        items[i] = ("item %03d"):format(i)
      end
      local formatted = 0
      local hd, got = open(items, {
        format = function(it)
          formatted = formatted + 1
          return { { it, "Title" } }
        end,
      })
      local height = vim.api.nvim_win_get_height(hd._handles.list.win)
      assert.is_true(height > 2 and height < 100)
      local function shown()
        return vim.api.nvim_buf_get_lines(hd._bufs.list, 0, -1, false)
      end
      local ns = require("slop.core.util").ns("picker")
      local function selected_row()
        for _, m in ipairs(vim.api.nvim_buf_get_extmarks(hd._bufs.list, ns, 0, -1, { details = true })) do
          if m[4].line_hl_group == "SlopSelected" then
            return m[2] + 1
          end
        end
      end
      assert.equal(500, #hd._state.matches)
      assert.equal(height, #shown())
      assert.equal("item 001", shown()[1])
      assert.equal(1, selected_row())
      for _ = 1, height + 4 do
        hd._move(1)
      end
      -- the selection went past the last row: the rows scrolled, it is the last one
      assert.equal(height + 5, hd._state.sel)
      assert.equal(height, #shown())
      assert.equal(("item %03d"):format(height + 5), shown()[height])
      assert.equal(height, selected_row())
      hd._move(-1)
      assert.equal(height - 1, selected_row())
      -- Clearing a filter resets the selection; moving up then wraps around.
      type_query(hd, "item 1")
      type_query(hd, "")
      hd._move(-1)
      assert.equal(500, hd._state.sel)
      assert.equal("item 500", shown()[height])
      assert.equal(height, selected_row())
      hd._move(1)
      assert.equal("item 001", shown()[1])
      assert.equal(1, selected_row())
      -- a filtered list shorter than the window
      type_query(hd, "item 042")
      assert.are.same({ "item 042" }, shown())
      type_query(hd, "item 04")
      local n = #picker.filter(items, "item 04")
      assert.is_true(n > 1 and n < 500)
      assert.equal(math.min(n, height), #shown())
      -- `format` ran once per item, not once per item and key
      assert.equal(500, formatted)
      hd._move(1)
      assert.equal(2, selected_row())
      local expected = hd._state.matches[2].item
      hd._accept()
      wait_for(function()
        return got.called == 1
      end)
      assert.equal(expected, got.item)
    end)

    it("typing on filters only what matched so far, with the result of a full filter", function()
      local items = {}
      for i = 1, 400 do
        items[i] = ({ "alpha", "beta", "gamma", "delta", "été", "a b" })[i % 6 + 1] .. "/" .. i
      end
      local hd = open(items)
      local function indices(matches)
        return vim.tbl_map(function(m)
          return m.index
        end, matches)
      end
      for _, q in ipairs({ "a", "al", "al 1", "al 12", "al 1", "é", "ét1", "" }) do
        type_query(hd, q)
        assert.are.same(indices(picker.filter(items, q)), indices(hd._state.matches), q)
      end
      hd.close()
    end)

    it("multi-select highlights stay aligned on marked lines", function()
      local hd = open({ "alpha", "beta" }, {
        multi = true,
        format = function(it)
          return { { it, "Title" } }
        end,
      })
      h.feed("<C-Space>") -- mark "alpha" ("● " is 4 bytes, the unmarked prefix 2)
      assert.is_true(hd._state.marks[1])
      local ns = require("slop.core.util").ns("picker")
      local line = vim.api.nvim_buf_get_lines(hd._bufs.list, 0, 1, false)[1]
      local covered
      for _, m in ipairs(vim.api.nvim_buf_get_extmarks(hd._bufs.list, ns, { 0, 0 }, { 0, -1 }, { details = true })) do
        if m[4].hl_group == "Title" then
          covered = line:sub(m[3] + 1, m[4].end_col)
        end
      end
      assert.equal("alpha", covered)
      hd.close()
    end)
  end)

  describe("fzf backend (fake fzf-lua)", function()
    local captured
    before_each(function()
      captured = nil
      package.loaded["fzf-lua"] = {
        fzf_exec = function(contents, o)
          captured = { contents = contents, opts = o }
        end,
      }
      package.loaded["fzf-lua.utils"] = {
        ansi_from_hl = function(_, s)
          return s
        end,
      }
    end)
    after_each(function()
      package.loaded["fzf-lua"] = nil
      package.loaded["fzf-lua.utils"] = nil
    end)

    it("passes indexed lines and maps fzf results back to items + actions", function()
      local got
      picker.pick({ { text = "first" }, { text = "second" } }, {
        prompt = "Req",
        actions = { ["<C-v>"] = "vsplit" },
        on_select = function(item, action)
          got = { item = item, action = action }
        end,
      })
      assert.not_nil(captured)
      assert.are.same({ "1\tfirst", "2\tsecond" }, captured.contents)
      assert.equal("\t", captured.opts.fzf_opts["--delimiter"])
      assert.truthy(captured.opts.actions["ctrl-v"])
      captured.opts.fn_selected({ "ctrl-v", "2\tsecond" })
      wait_for(function()
        return got ~= nil
      end)
      assert.equal("second", got.item.text)
      assert.equal("vsplit", got.action)
    end)

    it("receives Enter via fn_selected even with fzf-lua's default hide profile", function()
      local got
      picker.pick({ "git status", "npm test" }, {
        on_select = function(item)
          got = item or "cancelled"
        end,
      })
      -- The hide profile calls the action directly. Closing fzf normally delivers the indexed row.
      local opts = captured.opts
      opts.winopts.on_close()
      if opts.no_hide or opts.no_resume then
        opts.fn_selected({ "enter", captured.contents[2] })
      else
        opts.actions.enter({ captured.contents[2] })
      end
      wait_for(function()
        return got ~= nil
      end)
      assert.equal("npm test", got)
    end)

    it("accepts once per resumed window even when a previous close arrives late", function()
      local got = {}
      picker.pick({ "one", "two" }, {
        on_select = function(item)
          got[#got + 1] = item or "cancelled"
        end,
      })
      local opts = captured.opts
      opts.winopts.on_create()
      opts.winopts.on_close()
      opts.fn_selected({ "enter", captured.contents[1] })
      opts.fn_selected({ "enter", captured.contents[2] })
      wait_for(function()
        return #got == 1
      end)
      opts.winopts.on_create()
      opts.winopts.on_close() -- an external close, resumed before the cancellation timer fires
      opts.winopts.on_create()
      vim.wait(400)
      assert.same({ "one" }, got)
      opts.fn_selected({ "enter", captured.contents[2] })
      wait_for(function()
        return #got == 2
      end)
      assert.same({ "one", "two" }, got)
    end)

    it("keeps late producer results out of the resumed list and its selection", function()
      local producers, got = {}, {}
      picker.pick(function(cb)
        producers[#producers + 1] = cb
      end, {
        on_select = function(item)
          got[#got + 1] = item or "cancelled"
        end,
      })
      local opts = captured.opts
      local function open()
        local rows = {}
        opts.winopts.on_create()
        captured.contents(function(row)
          rows[#rows + 1] = row or "EOF"
        end)
        return rows
      end
      local first = open()
      opts.fn_selected({ "esc" })
      wait_for(function()
        return #got == 1
      end)
      local second = open()
      producers[2]({ "new" })
      producers[1]({ "old" })
      wait_for(function()
        return #first > 0 and #second > 0
      end)
      assert.same({ "EOF" }, first)
      assert.same({ "1\tnew", "EOF" }, second)
      opts.fn_selected({ "enter", second[1] })
      wait_for(function()
        return #got == 2
      end)
      assert.same({ "cancelled", "new" }, got)
    end)

    it("resumes without a Neovim window and ignores a late result of the previous process", function()
      local got = {}
      picker.pick({ "one", "two" }, {
        on_select = function(item)
          got[#got + 1] = item or "cancelled"
        end,
      })
      local function process(row)
        local run = coroutine.wrap(function()
          captured.opts.cb_co(coroutine.running())
          coroutine.yield()
          captured.opts.winopts.on_close()
          captured.opts.fn_selected({ "enter", captured.contents[row] })
        end)
        run()
        return run
      end
      local finish = process(1)
      finish()
      wait_for(function()
        return #got == 1
      end)
      local late, current = process(1), process(2)
      late()
      vim.wait(400)
      assert.same({ "one" }, got)
      current()
      wait_for(function()
        return #got == 2
      end)
      assert.same({ "one", "two" }, got)
    end)

    it("esc cancels with on_select(nil)", function()
      local calls = 0
      local got = "unset"
      picker.pick({ "a" }, {
        on_select = function(item)
          calls = calls + 1
          got = item
        end,
      })
      captured.opts.fn_selected({ "esc" })
      captured.opts.winopts.on_close()
      wait_for(function()
        return calls == 1
      end)
      vim.wait(400)
      assert.equal(1, calls)
      assert.is_nil(got)
    end)
  end)

  describe("select backend", function()
    local original = vim.ui.select
    local provider = package.loaded["fzf-lua.providers.ui_select"]
    after_each(function()
      vim.ui.select = original
      package.loaded["fzf-lua.providers.ui_select"] = provider
    end)

    it("hands an accepted choice to the caller immediately on request, keeping cancellation deferred", function()
      local done, results = nil, {}
      vim.ui.select = function(_, _, cb)
        done = cb
      end
      local opts = {
        backend = "select",
        sync_accept = true,
        on_select = function(item)
          results[#results + 1] = item or "cancel"
        end,
      }
      picker.pick({ "one" }, opts)
      done("one")
      done(nil)
      assert.same({ "one" }, results)
      picker.pick({ "two" }, opts)
      done(nil)
      done("two")
      assert.same({ "one" }, results)
      wait_for(function()
        return #results == 2
      end)
      assert.same({ "one", "cancel" }, results)
    end)

    it("accepts a second choice when fzf-lua resumes the first lazy-loaded vim.ui.select", function()
      local done
      local function select(_, _, cb)
        done = cb
      end
      vim.ui.select = function(...)
        package.loaded["fzf-lua.providers.ui_select"] = { ui_select = select }
        vim.ui.select = select
        return select(...)
      end
      local results = {}
      picker.pick({ "one", "two" }, {
        backend = "select",
        on_select = function(item)
          results[#results + 1] = item or "cancel"
        end,
      })
      done(nil)
      done(nil)
      wait_for(function()
        return #results > 0
      end)
      done("two")
      wait_for(function()
        return #results > 1
      end)
      assert.same({ "cancel", "two" }, results)
    end)

    it("keeps a false item distinct from cancellation in multi-select", function()
      vim.ui.select = function(items, _, cb)
        cb(items[1])
      end
      local got
      picker.pick({ false, true }, {
        backend = "select",
        multi = true,
        sync_accept = true,
        on_select = function(items)
          got = items
        end,
      })
      assert.same({ false }, got)
    end)

    it("uses vim.ui.select with format_item", function()
      local seen
      vim.ui.select = function(items, o, cb)
        seen = { items = items, label = o.format_item(items[2]) }
        cb(items[2])
      end
      local got
      picker.pick({ { text = "a" }, { text = "b" } }, {
        backend = "select",
        on_select = function(item)
          got = item
        end,
      })
      wait_for(function()
        return got ~= nil
      end)
      assert.equal("b", seen.label)
      assert.equal("b", got.text)
    end)
  end)
end)
