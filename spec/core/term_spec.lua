local h = require("helpers")

local function wait(fn, ms)
  return vim.wait(ms or 3000, fn, 10)
end

local function buf_text(buf)
  return table.concat(vim.api.nvim_buf_get_lines(buf, 0, -1, false), "\n")
end

describe("core.term", function()
  local term, api, events, filter

  before_each(function()
    h.reset()
    vim.notify = function() end
    pcall(vim.cmd, "silent! only")
    vim.o.columns, vim.o.lines = 120, 40
    term = require("slop.core.term")
    events = require("slop.core.events")
    api = vim.api
    filter = vim.o.termpastefilter
  end)

  after_each(function()
    if vim.o.termpastefilter ~= filter then
      vim.o.termpastefilter = filter
    end
    for _, t in ipairs(term.list({ hidden = true })) do
      t:kill()
    end
  end)

  it("spawns hidden: terminal buffer, job running, not shown, Open event", function()
    local ev
    events.on("term", "Open", function(d)
      ev = d
    end)
    local t = assert(term.spawn({ cmd = { "sh" }, cwd = h.tmpdir("t") }))
    assert.equal(1, t.id)
    assert.equal("sh", t.name)
    assert.equal("terminal", vim.bo[t.buf].buftype)
    assert.equal("hide", vim.bo[t.buf].bufhidden)
    assert.equal("slopterm", vim.bo[t.buf].filetype)
    assert.equal(1, vim.b[t.buf].slop_term)
    assert.is_true(t:is_running())
    assert.is_false(t:is_visible())
    wait(function()
      return ev ~= nil
    end)
    assert.are.same({ id = 1, name = "sh", owner = "term" }, ev)
    assert.equal(t, term.get(1))
    assert.equal(t, term.get("sh"))
    assert.equal(t, term.from_buf(t.buf))
  end)

  it("reports an error for a non-executable command", function()
    local t, err = term.spawn({ cmd = { "/nonexistent/slop-cmd" } })
    assert.is_nil(t)
    assert.truthy(err)
    assert.equal(0, #term.list({ hidden = true }))
  end)

  it("show/hide/toggle keep the job and scrollback", function()
    local t = assert(term.spawn({ cmd = { "sh" } }))
    local buf, job = t.buf, t.job
    t:show()
    assert.is_true(t:is_visible())
    assert.equal("float", t:layout_of())
    assert.equal(buf, api.nvim_get_current_buf())
    assert.is_true(vim.wo.winfixbuf)
    local c = api.nvim_win_get_config(t.win)
    assert.equal(" sh ", c.title[1][1])
    t:hide()
    assert.is_false(t:is_visible())
    assert.is_true(t:is_running())
    t:toggle()
    assert.is_true(t:is_visible())
    assert.equal(buf, t.buf)
    assert.equal(job, t.job)
    t:toggle()
    assert.is_false(t:is_visible())
    assert.is_true(api.nvim_buf_is_valid(buf))
  end)

  it("keeps a reader's row on toggle or session switch and follows the next send", function()
    local t = assert(term.spawn({ cmd = { "sh" }, start_insert = false }))
    t:show()
    t:send("seq 200; echo end-$((5*9))")
    assert.truthy(wait(function()
      return buf_text(t.buf):find("end%-45") ~= nil
    end))
    api.nvim_win_set_cursor(t.win, { 40, 0 })
    t:hide()
    t:toggle()
    assert.equal(40, api.nvim_win_get_cursor(t.win)[1])
    local other = assert(term.spawn({ cmd = { "sh" }, start_insert = false }))
    other:show()
    t:show()
    assert.equal(40, api.nvim_win_get_cursor(t.win)[1])
    t:hide()
    assert.is_true(t:send("echo next-$((2*8))", { show = true }))
    assert.truthy(wait(function()
      return buf_text(t.buf):find("next%-16") and api.nvim_win_get_cursor(t.win)[1] == api.nvim_buf_line_count(t.buf)
    end))
  end)

  it("hide returns to the origin window", function()
    local origin = api.nvim_get_current_win()
    local t = assert(term.spawn({ cmd = { "sh" } }))
    t:show()
    assert.not_equal(origin, api.nvim_get_current_win())
    t:hide()
    assert.equal(origin, api.nvim_get_current_win())
  end)

  it("remembers the originating split separately in each tab, even after switching sessions", function()
    local tab, origin = api.nvim_get_current_tabpage(), api.nvim_get_current_win()
    vim.cmd("leftabove vsplit")
    api.nvim_set_current_win(origin)
    local a = assert(term.spawn({ cmd = { "sh" }, layout = "split", start_insert = false }))
    local b = assert(term.spawn({ cmd = { "sh" }, layout = "split", start_insert = false }))
    a:show()
    vim.cmd.tabnew()
    a:show()
    api.nvim_set_current_tabpage(tab)
    b:show()
    b:hide()
    local restored = api.nvim_get_current_win()
    vim.cmd("tabonly!")
    assert.equal(origin, restored)
  end)

  it("reports the window in the active tab across focus, hide and external close", function()
    local first = api.nvim_get_current_tabpage()
    local t = assert(term.spawn({ cmd = { "cat" }, layout = "split", start_insert = false }))
    t:show()
    local one = t.win
    vim.cmd.tabnew()
    local second = api.nvim_get_current_tabpage()
    assert.is_nil(t.win)
    t:show()
    local two = t.win
    api.nvim_set_current_tabpage(first)
    t:focus()
    assert.equal(one, t.win)
    t:hide()
    assert.is_nil(t.win)
    api.nvim_set_current_tabpage(second)
    assert.equal(two, t.win)
    api.nvim_win_close(two, true)
    assert.is_nil(t.win)
    vim.cmd.tabclose()
  end)

  it("switches layouts (moves the window, same job)", function()
    local t = assert(term.spawn({ cmd = { "sh" } }))
    local job = t.job
    t:show({ layout = "float" })
    t:toggle({ layout = "split" })
    local wins = t:windows()
    assert.equal(1, #wins)
    assert.equal("split", t:layout_of(wins[1]))
    assert.equal("split", t:layout_of(0))
    assert.is_false(require("slop.core.ui.float").is_float(wins[1]))
    assert.is_true(vim.wo[wins[1]].winfixheight)
    assert.equal(math.floor(40 * 0.3), api.nvim_win_get_height(wins[1]))
    t:toggle({ layout = "vsplit" })
    wins = t:windows()
    assert.equal(1, #wins)
    assert.equal("vsplit", t:layout_of(wins[1]))
    assert.equal("vsplit", t:layout_of(0))
    assert.equal(job, t.job)
    -- same layout again => hide
    t:toggle({ layout = "vsplit" })
    assert.is_false(t:is_visible())
    assert.equal(1, #api.nvim_tabpage_list_wins(0))
  end)

  it("reuses the layout slot (one float window) for another terminal", function()
    local a = assert(term.spawn({ cmd = { "sh" }, name = "a" }))
    local b = assert(term.spawn({ cmd = { "sh" }, name = "b" }))
    a:show()
    local win = a.win
    b:show()
    assert.equal(win, b.win)
    assert.is_false(a:is_visible())
    assert.equal(" b ", api.nvim_win_get_config(win).title[1][1])
    assert.equal(b, term.last())
  end)

  it("hiding the last window of a tab keeps the window", function()
    local t = assert(term.spawn({ cmd = { "sh" } }))
    t:show({ layout = "split" })
    vim.cmd("only")
    assert.equal(1, #api.nvim_tabpage_list_wins(0))
    t:hide()
    assert.equal(1, #api.nvim_tabpage_list_wins(0))
    assert.not_equal(t.buf, api.nvim_get_current_buf())
    assert.is_true(t:is_running())
  end)

  it("send: encodes plain lines, dedent and bracketed paste", function()
    assert.equal("ls\r", term.encode("ls"))
    assert.equal("ls\r", term.encode("ls\n"))
    assert.equal("ls", term.encode("ls", { submit = false }))
    assert.equal("\27[200~a\r  b\27[201~\r", term.encode({ "  a", "    b" }))
    assert.equal("a\r  b\r", term.encode({ "  a", "    b" }, { paste = false }))
    assert.equal("  a\r", term.encode({ "  a" }, { dedent = false }))
    assert.equal("\27[200~x\27[201~\r", term.encode("x", { paste = true }))
    assert.equal("\27[200~x\ty\27[201~", term.encode("x\ty", { submit = false }))
  end)

  it("send: delivers text to the job", function()
    local t = assert(term.spawn({ cmd = { "sh" } }))
    assert.is_true(t:send("echo slop-$((40+2))"))
    assert.truthy(wait(function()
      return buf_text(t.buf):find("slop%-42") ~= nil
    end))
    t:send({ "echo one", "echo two" }, { paste = false, show = true })
    assert.truthy(wait(function()
      return buf_text(t.buf):find("two\n") ~= nil or buf_text(t.buf):find("\ntwo") ~= nil
    end))
    assert.is_true(t:is_visible())
  end)

  it("exit cleanup: close_on_exit wipes and unregisters, emits Exit", function()
    local ev
    events.on("term", "Exit", function(d)
      ev = d
    end)
    local t = assert(term.spawn({ cmd = { "sh" } }))
    local buf = t.buf
    t:show()
    t:send("exit 0")
    assert.truthy(wait(function()
      return not api.nvim_buf_is_valid(buf) and ev ~= nil
    end))
    assert.equal(0, ev.code)
    assert.equal(0, #term.list())
    assert.equal(1, #api.nvim_tabpage_list_wins(0))
  end)

  it("exit: close_on_exit=false / 'success' keep the buffer on failure", function()
    local codes = {}
    local a = assert(term.spawn({
      cmd = { "sh", "-c", "exit 3" },
      close_on_exit = false,
      on_exit = function(_, c)
        codes[#codes + 1] = c
      end,
    }))
    local b = assert(term.spawn({ cmd = { "sh", "-c", "exit 4" }, close_on_exit = "success" }))
    local c = assert(term.spawn({ cmd = { "sh", "-c", "exit 0" }, close_on_exit = "success" }))
    local cbuf = c.buf
    assert.truthy(wait(function()
      return a.exit_code ~= nil and b.exit_code ~= nil and not api.nvim_buf_is_valid(cbuf)
    end))
    assert.equal(3, a.exit_code)
    assert.are.same({ 3 }, codes)
    assert.is_true(api.nvim_buf_is_valid(a.buf))
    assert.is_true(api.nvim_buf_is_valid(b.buf))
    assert.is_false(a:is_running())
    assert.equal(a, term.get(a.id))
    assert.is_nil(term.get(c.id))
    assert.is_false(a:send("x"))
  end)

  it("kill wipes the buffer and unregisters; ids are gap-filling", function()
    local a = assert(term.spawn({ cmd = { "sh" } }))
    local b = assert(term.spawn({ cmd = { "sh" } }))
    assert.equal(2, b.id)
    local buf = a.buf
    a:show()
    a:kill()
    -- gone for slop at once; the buffer of the job that was still running is wiped when the job has exited
    assert.is_nil(a.buf)
    assert.is_false(a:is_visible())
    assert.equal(1, #api.nvim_tabpage_list_wins(0))
    assert.is_nil(term.get(1))
    assert.is_nil(term.from_buf(buf))
    local c = assert(term.spawn({ cmd = { "sh" } }))
    assert.equal(1, c.id)
    assert.truthy(wait(function()
      return not api.nvim_buf_is_valid(buf)
    end))
    assert.is_true(c:is_running())
    assert.is_true(api.nvim_buf_is_valid(c.buf))
  end)

  it("kill() right after send() does not hang Neovim (a running job's buffer is deleted after its exit)", function()
    -- Neovim 0.12 hangs for good, at 100% CPU, when a terminal buffer is deleted while a write to its job is
    -- pending (chan_send + jobstop + nvim_buf_delete in one tick) and events are processed before the main loop
    -- is reached again (vim.wait(), jobwait(), :sleep). In a child nvim: a hang must not take the spec process
    -- with it.
    local marker = h.tmpdir("kill") .. "/alive"
    local chan = vim.fn.jobstart(
      { vim.v.progpath, "--embed", "--headless", "--clean", "-u", "NONE", "--cmd", "set rtp^=" .. h.root },
      { rpc = true }
    )
    local pid = vim.fn.jobpid(chan)
    local ok, err = pcall(function()
      vim.rpcrequest(chan, "nvim_exec_lua", [[T = require("slop.core.term").spawn({ cmd = { "sh" } })]], {})
      vim.wait(300) -- the shell is up and reads its input
      -- (a notification: a request would never return from a child that hangs)
      vim.rpcnotify(
        chan,
        "nvim_exec_lua",
        [[
        local marker = ...
        local buf = T.buf
        T:show({ layout = "split" })
        T:send("true")
        T:kill()
        T:show({ enter = false }) -- restarted at once, sent to and killed again
        local second = T.buf
        T:send({ "echo a", "echo b" })
        T:kill()
        vim.wait(200)
        vim.defer_fn(function()
          local valid = vim.api.nvim_buf_is_valid
          vim.fn.writefile({ tostring(valid(buf) or valid(second)), tostring(#vim.api.nvim_list_wins()) }, marker)
        end, 500)
      ]],
        { marker }
      )
      assert.truthy(
        vim.wait(8000, function()
          return vim.uv.fs_stat(marker) ~= nil
        end, 20),
        "the child nvim hangs"
      )
      assert.are.same({ "false", "1" }, vim.fn.readfile(marker), "both buffers are deleted, the window is closed")
    end)
    vim.fn.jobstop(chan)
    vim.uv.kill(pid, "sigkill") -- (a child that hangs ignores the SIGTERM of jobstop())
    assert(ok, err)
  end)

  it("list filters hidden and owner", function()
    term.spawn({ cmd = { "sh" }, owner = "task", hidden = true })
    term.spawn({ cmd = { "sh" } })
    assert.equal(1, #term.list())
    assert.equal(2, #term.list({ hidden = true }))
    assert.equal(1, #term.list({ hidden = true, owner = "task" }))
  end)

  it("hide_on_leave hides the float when focus leaves; mode is remembered", function()
    local origin = api.nvim_get_current_win()
    local t = assert(term.spawn({ cmd = { "sh" }, hide_on_leave = true }))
    t:show()
    assert.equal("t", t.mode)
    api.nvim_set_current_win(origin)
    assert.truthy(wait(function()
      return not t:is_visible()
    end))
    assert.is_true(t:is_running())
  end)

  it("kill() + show() restarts the terminal; the old job's exit does not touch the new one", function()
    local exits = {}
    events.on("term", "Exit", function(d)
      if d.name == "runner" then
        exits[#exits + 1] = d.code
      end
    end)
    local t = assert(term.spawn({ cmd = { "sh" }, name = "runner" }))
    local old_job = t.job
    t:kill()
    t:show({ enter = false })
    local job, buf = t.job, t.buf
    assert.not_equal(old_job, job)
    vim.wait(800) -- the killed job's exit arrives meanwhile
    assert.is_true(api.nvim_buf_is_valid(buf))
    assert.equal(buf, t.buf)
    assert.is_nil(t.exit_code)
    assert.is_true(t:is_running())
    assert.equal(t, term.get(t.id))
    assert.are.same({}, exits)
  end)

  it("a restart (kill() + show() / send()) runs on_open and fires Open for the new buffer, like spawn()", function()
    local opened, events_seen = {}, 0
    events.on("term", "Open", function(d)
      if d.name == "reopen" then
        events_seen = events_seen + 1
      end
    end)
    local t = assert(term.spawn({
      cmd = { "sh" },
      name = "reopen",
      on_open = function(tt)
        opened[#opened + 1] = tt.buf -- e.g. the term module's buffer-local keymaps
      end,
    }))
    assert.are.same({ t.buf }, opened)
    t:kill()
    t:show({ enter = false })
    assert.equal(2, #opened, "on_open for the restarted run")
    assert.equal(t.buf, opened[2])
    t:kill()
    assert.is_true(t:send("true"))
    assert.equal(3, #opened, "send() restarting it too")
    assert.equal(t.buf, opened[3])
    assert.truthy(wait(function()
      return events_seen == 3
    end))
    -- (kill() right after a send is safe now, see "kill() right after send() does not hang Neovim"; the pause
    -- keeps a regression of that from hanging this process)
    vim.wait(100)
    local last = t.buf
    t:kill()
    assert.truthy(wait(function()
      return not api.nvim_buf_is_valid(last)
    end))
  end)

  it("a terminal restarted by its on_exit (kill() + show()) keeps running; close_on_exit does not undo it", function()
    local marker = vim.fn.shellescape(h.tmpdir("restart") .. "/ran")
    local runs = 0
    local t = assert(term.spawn({
      -- the first run exits at once, the restarted one keeps running
      cmd = { "sh", "-c", ("test -e %s && exec sleep 30; touch %s; exit 1"):format(marker, marker) },
      on_exit = function(tt)
        runs = runs + 1
        if runs == 1 then
          tt:kill() -- restart once
          tt:show({ layout = "split", enter = false })
        end
      end,
    }))
    local first = t.buf
    assert.truthy(wait(function()
      return runs >= 1
    end))
    vim.wait(100)
    assert.equal(1, runs)
    assert.is_false(api.nvim_buf_is_valid(first), "the exited run's buffer is wiped (close_on_exit)")
    assert.truthy(t.buf and api.nvim_buf_is_valid(t.buf), "the restarted run keeps its buffer")
    assert.equal(t, term.get(t.id), "and stays registered")
    assert.is_true(t:is_running())
    assert.is_true(t:is_visible())
    -- when the restarted run exits, it is closed as usual
    vim.fn.jobstop(t.job)
    assert.truthy(wait(function()
      return runs == 2 and term.get(t.id) == nil
    end))
    assert.is_false(t:is_visible())
  end)

  it("a restarted terminal whose id was taken meanwhile gets a new id", function()
    local a = assert(term.spawn({ cmd = { "sh", "-c", "exit 0" }, name = "task" }))
    assert.truthy(wait(function()
      return term.get(a.id) == nil
    end))
    local b = assert(term.spawn({ cmd = { "sh" }, name = "shell" }))
    assert.equal(a.id, b.id) -- ids are gap-filling
    a:show({ enter = false })
    assert.not_equal(a.id, b.id)
    assert.equal(a, term.get(a.id))
    assert.equal(b, term.get(b.id))
    assert.equal(b, term.from_buf(b.buf))
    assert.equal(a, term.from_buf(a.buf))
    assert.equal(2, #term.list({ hidden = true }))
  end)

  it("a hidden spawn does not leave the current window in Insert mode (user TermOpen startinsert)", function()
    -- needs Neovim's main loop (startinsert takes effect there): drive a child nvim over RPC
    local chan = vim.fn.jobstart(
      { vim.v.progpath, "--embed", "--headless", "--clean", "-u", "NONE", "--cmd", "set rtp^=" .. h.root },
      { rpc = true }
    )
    local ok, err = pcall(function()
      vim.rpcrequest(
        chan,
        "nvim_exec_lua",
        [[
        vim.api.nvim_create_autocmd("TermOpen", { command = "startinsert" })
        local t = require("slop.core.term").spawn({ cmd = { "sh" }, cwd = vim.fn.getcwd() })
        t:send("echo hi")
        t:show({ layout = "split", enter = false })
      ]],
        {}
      )
      vim.wait(300)
      local mode = vim.rpcrequest(chan, "nvim_get_mode").mode
      local bt = vim.rpcrequest(chan, "nvim_exec_lua", "return vim.bo.buftype", {})
      assert.equal("n", mode)
      assert.equal("", bt, "focus stays in the source window")
    end)
    vim.fn.jobstop(chan)
    assert(ok, err)
  end)

  --- Run `code` in a child nvim (its main loop applies a pending startinsert) and return the child's mode and the
  --- 'buftype' of its current window afterwards. `keys` are typed first.
  local function in_child(code, keys)
    local chan = vim.fn.jobstart(
      { vim.v.progpath, "--embed", "--headless", "--clean", "-u", "NONE", "--cmd", "set rtp^=" .. h.root },
      { rpc = true }
    )
    local ok, res = pcall(function()
      if keys then
        vim.rpcrequest(chan, "nvim_input", keys)
        vim.wait(100)
      end
      vim.rpcrequest(chan, "nvim_exec_lua", code, {})
      vim.wait(300)
      return {
        mode = vim.rpcrequest(chan, "nvim_get_mode").mode,
        buftype = vim.rpcrequest(chan, "nvim_exec_lua", "return vim.bo.buftype", {}),
      }
    end)
    vim.fn.jobstop(chan)
    assert(ok, res)
    return res
  end

  it("a terminal shown with startinsert and closed in the same tick leaves no Insert mode behind", function()
    local spawn = 'local t = require("slop.core.term").spawn({ cmd = { "sh" }, cwd = vim.fn.getcwd() })\n'
    assert.are.same({ mode = "t", buftype = "terminal" }, in_child(spawn .. "t:show()"), "show() alone")
    local normal = { mode = "n", buftype = "" }
    assert.are.same(normal, in_child(spawn .. "t:show()\nt:kill()"), "show + kill")
    assert.are.same(normal, in_child(spawn .. 't:show({ layout = "split" })\nt:kill()'), "split: show + kill")
    assert.are.same(normal, in_child(spawn .. "t:show()\nvim.api.nvim_win_close(t.win, true)"), "window closed")
    assert.are.same(
      normal,
      in_child(spawn .. "local o = vim.api.nvim_get_current_win()\nt:show()\nvim.api.nvim_set_current_win(o)"),
      "focus moved back"
    )
    -- an Insert mode the user is in is left alone
    assert.are.same({ mode = "i", buftype = "" }, in_child(spawn .. "t:show()\nt:kill()", "i"), "user's Insert mode")
    -- a hidden spawn in the same tick does not cancel show()'s Terminal mode
    assert.are.same(
      { mode = "t", buftype = "terminal" },
      in_child(spawn .. 't:show()\nrequire("slop.core.term").spawn({ cmd = { "sh" }, hidden = true })'),
      "show + hidden spawn"
    )
  end)

  it("a kept terminal (close_on_exit = false) leaves Terminal mode when its job exits; keys do not wipe it", function()
    -- in Terminal mode Neovim wipes the buffer of an exited job on the next key press: the user who typed `exit`
    -- (or whose program crashed) would lose the output that close_on_exit = false keeps
    local chan = vim.fn.jobstart(
      { vim.v.progpath, "--embed", "--headless", "--clean", "-u", "NONE", "--cmd", "set rtp^=" .. h.root },
      { rpc = true }
    )
    local function child(code)
      return vim.rpcrequest(chan, "nvim_exec_lua", code, {})
    end
    local ok, err = pcall(function()
      local function mode()
        return vim.rpcrequest(chan, "nvim_get_mode").mode
      end
      child([[T = require("slop.core.term").spawn({ cmd = { "sh" }, cwd = vim.fn.getcwd(), close_on_exit = false })
        T:show()]])
      assert.truthy(wait(function()
        return mode() == "t"
      end))
      vim.rpcrequest(chan, "nvim_input", "exit 3<CR>")
      assert.truthy(wait(function()
        return child("return T.exit_code") == 3
      end))
      assert.truthy(
        wait(function()
          return mode() == "nt"
        end),
        "Normal mode in the terminal buffer, not " .. mode()
      )
      -- keys typed on: <CR>, and `i` (Terminal mode is not entered again) followed by <CR>
      vim.rpcrequest(chan, "nvim_input", "<CR>i<CR>")
      vim.wait(300)
      assert.are.same(
        { valid = true, visible = true, mode = "nt" },
        child([[return {
          valid = T.buf ~= nil and vim.api.nvim_buf_is_valid(T.buf),
          visible = T:is_visible(),
          mode = vim.api.nvim_get_mode().mode,
        }]])
      )
    end)
    vim.fn.jobstop(chan)
    assert(ok, err)
  end)

  it("a split terminal that is the last window gives it back as a normal window", function()
    -- 'winfixbuf' (and 'winfixheight' / 'winfixwidth') left on the only window: no other buffer could be edited
    local t = assert(term.spawn({ cmd = { "sh" } }))
    t:show({ layout = "split" })
    vim.cmd("only")
    local win = api.nvim_get_current_win()
    assert.is_true(vim.wo[win].winfixbuf)
    assert.is_true(vim.wo[win].winfixheight)
    t:hide()
    assert.equal(win, api.nvim_get_current_win())
    assert.is_false(vim.wo[win].winfixbuf)
    assert.is_false(vim.wo[win].winfixheight)
    -- the buffer goes away under the window: Neovim's own TermClose handler deletes a 'shell' terminal that exits
    -- with 0 before on_exit() runs; `:bd!` / `:bw!`
    t:show({ layout = "vsplit" })
    vim.cmd("only")
    win = api.nvim_get_current_win()
    assert.is_true(vim.wo[win].winfixbuf)
    assert.is_true(vim.wo[win].winfixwidth)
    api.nvim_buf_delete(t.buf, { force = true })
    assert.is_true(api.nvim_win_is_valid(win))
    assert.is_false(vim.wo[win].winfixbuf)
    assert.is_false(vim.wo[win].winfixwidth)
    assert.is_nil(term.get(t.id))
    vim.cmd.edit(h.tmpdir("wfb") .. "/other.txt") -- (E1513 with 'winfixbuf')
    assert.equal(win, api.nvim_get_current_win())
  end)

  it("clean shell exit and kill preserve terminal-only tabs, including background tabs", function()
    local shell = vim.o.shell
    vim.o.shell = "/bin/sh" -- activates Neovim's own successful-shell TermClose deletion
    local ok, err = pcall(function()
      for _, action in ipairs({ "exit", "remote exit", "remote kill" }) do
        local origin = api.nvim_get_current_win()
        vim.cmd.vsplit() -- the current tab's window count differs from the background tab's
        vim.cmd.tabnew()
        local tab = api.nvim_get_current_tabpage()
        local t = assert(term.spawn({ start_insert = false }))
        assert(t:show({ layout = "split" }))
        vim.cmd.only()
        local win, buf = t.win, t.buf
        if action ~= "exit" then
          api.nvim_set_current_win(origin)
        end
        local focused = api.nvim_get_current_win()
        if action == "remote kill" then
          t:kill()
          assert.not_equal(buf, api.nvim_win_get_buf(win), "detach before the job stops")
        else
          assert.is_true(t:send("exit 0"))
        end
        assert.truthy(wait(function()
          return not api.nvim_buf_is_valid(buf)
        end))
        assert.equal(2, #api.nvim_list_tabpages(), action)
        assert.equal(focused, api.nvim_get_current_win(), action)
        assert.equal(tab, api.nvim_win_get_tabpage(win))
        assert.is_false(vim.wo[win].winfixbuf)
        assert.is_false(vim.wo[win].winfixheight)
        api.nvim_set_current_win(win)
        assert.equal("", vim.bo.buftype)
        assert.is_true(vim.bo.modifiable)
        vim.cmd.edit(h.tmpdir("editable") .. "/next.txt")
        vim.cmd.tabclose()
        vim.cmd.only()
      end
    end)
    vim.o.shell = shell
    pcall(vim.cmd, "silent! tabonly!")
    assert(ok, err)
  end)

  it("show() reports a window that cannot be opened (E36) instead of raising", function()
    local notes = {}
    vim.notify = function(msg)
      notes[#notes + 1] = msg
    end
    local t = assert(term.spawn({ cmd = { "sh" } }))
    local open_win = api.nvim_open_win
    api.nvim_open_win = function()
      error("Vim:E36: Not enough room")
    end
    local ok, res = pcall(t.show, t, { layout = "split" })
    api.nvim_open_win = open_win
    assert.is_true(ok, tostring(res))
    assert.is_nil(res)
    assert.equal("slop: term: cannot show sh: E36: Not enough room", notes[#notes])
    assert.is_false(t:is_visible())
    assert.truthy(t:show({ layout = "split" })) -- works when there is room
    assert.is_true(t:is_visible())
  end)

  it(
    "close_on_exit = false keeps a 'shell' terminal that exits 0 (Neovim's TermClose default would delete it)",
    function()
      local shell = vim.o.shell
      vim.o.shell = vim.fn.exepath("sh") -- 'shell' is normally an absolute path ($SHELL)
      local ok, err = pcall(function()
        local t = assert(term.spawn({ cmd = { vim.o.shell }, close_on_exit = false }))
        local buf = t.buf
        t:show({ layout = "split" })
        t:send("exit 0")
        assert.truthy(wait(function()
          return t.exit_code ~= nil
        end))
        vim.wait(100)
        assert.equal(0, t.exit_code)
        assert.is_true(api.nvim_buf_is_valid(buf))
        assert.equal(t, term.get(t.id))
        -- the default still applies to other terminals
        vim.cmd("botright new | terminal")
        local tbuf = api.nvim_get_current_buf()
        api.nvim_chan_send(vim.bo[tbuf].channel, "exit 0\r")
        assert.truthy(wait(function()
          return not api.nvim_buf_is_valid(tbuf)
        end))
      end)
      vim.o.shell = shell
      assert(ok, err)
    end
  )

  it("the default cmd honours a 'shell' with arguments; start errors carry no traceback", function()
    local shell = vim.o.shell
    vim.o.shell = "sh -e"
    local t, err = term.spawn({ cwd = h.tmpdir("t") })
    vim.o.shell = shell
    assert.truthy(t, err)
    assert.are.same({ "sh", "-e" }, t.cmd)
    assert.is_true(t:is_running())
    local bad, e = term.spawn({ cmd = { "/nonexistent/slop-cmd" } })
    assert.is_nil(bad)
    assert.falsy(e:find("traceback", 1, true), e)
    assert.matches("not executable", e)
  end)

  it("multi-line send: bracketed paste markers only when the program enabled bracketed paste", function()
    local dir = h.tmpdir("paste")
    local function received(enable)
      local file = dir .. (enable and "/on" or "/off")
      local script = "stty -echo; " .. (enable and "printf '\\033[?2004h'; " or "") .. "cat > " .. file
      local t = assert(term.spawn({ cmd = { "sh", "-c", script }, close_on_exit = false }))
      assert.is_true(t:send({ "echo one", "echo two" }))
      assert.truthy(wait(function()
        return (h.read(file) or ""):find("two.*\n") ~= nil
      end))
      vim.fn.chansend(t.job, "\4")
      assert.truthy(wait(function()
        return t.exit_code ~= nil
      end))
      return table.concat(vim.fn.readfile(file, "b"), "\n")
    end
    assert.equal("echo one\necho two\n", received(false))
    assert.equal("\27[200~echo one\necho two\27[201~\n", received(true))
  end)

  it("orders a cold paste and a later submit across fragmented paste negotiation", function()
    local dir = h.tmpdir("cold")
    local t = assert(term.spawn({
      cwd = dir,
      cmd = { "sh", "-c", [[stty -echo; printf '\033[?20'; sleep 0.05; printf '04h'; cat > received]] },
    }))
    assert.is_true(t:send({ "one", "two" }, { submit = false }))
    assert.is_true(t:send(""))
    assert.truthy(wait(function()
      return h.read(dir .. "/received") == "\27[200~one\ntwo\27[201~\n"
    end))
  end)

  it("refuses unsafe sends without bracketed paste and drops a queued submit too", function()
    local dir = h.tmpdir("plain")
    local t = assert(term.spawn({ cmd = { "sh", "-c", "cat > received" }, cwd = dir }))
    local warning
    vim.notify = function(msg)
      warning = msg
    end
    assert.is_false(t:send({ "one", "two" }, { submit = false, paste = false }))
    assert.is_false(t:send({ "one\27[201~", "two" }, { submit = false }))
    assert.is_true(t:send({ "one", "two" }, { submit = false }))
    assert.is_true(t:send(""))
    assert.truthy(wait(function()
      return warning and warning:find("has not enabled bracketed paste", 1, true)
    end))
    assert.is_false(t:send("a\tb", { submit = false }))
    assert.is_true(t:send("done"))
    assert.truthy(wait(function()
      return h.read(dir .. "/received") == "done\n"
    end))
  end)

  it("delivers submitted lines to a plain program after the shell disables bracketed paste", function()
    local dir = h.tmpdir("plain-after-shell")
    local t = assert(term.spawn({
      cwd = dir,
      interactive_shell = true,
      cmd = { "sh", "-c", [[stty -echo; printf '\033[?2004h\033[?2004lPLAIN'; cat > received]] },
    }))
    assert.truthy(wait(function()
      return buf_text(t.buf):find("PLAIN", 1, true)
    end))
    assert.is_true(t:send({ "one", "two" }))
    assert.truthy(wait(function()
      return h.read(dir .. "/received") == "one\ntwo\n"
    end))
    local warnings = {}
    vim.notify = function(msg)
      warnings[#warnings + 1] = msg
    end
    for _, request in ipairs({ { { "three", "four" }, { submit = false } }, { "tab\there" } }) do
      local before = #warnings
      t:send(request[1], request[2])
      assert.truthy(wait(function()
        return #warnings > before
      end))
    end
    assert.equal("one\ntwo\n", h.read(dir .. "/received"))
  end)

  it("discards a pending paste on exit, including when the same object is restarted", function()
    local dir = h.tmpdir("restart-paste")
    local t = assert(term.spawn({
      cwd = dir,
      cmd = {
        "sh",
        "-c",
        [[if test ! -f first; then touch first; read -r line; exit; fi; printf '\033[?2004h'; cat > received]],
      },
    }))
    assert.is_true(t:send({ "old", "input" }))
    api.nvim_chan_send(t.job, "\r") -- release only the first job
    assert.truthy(wait(function()
      return t.buf == nil
    end))
    assert.is_true(t:send({ "new", "input" }))
    assert.truthy(wait(function()
      return h.read(dir .. "/received") == "\27[200~new\ninput\27[201~\n"
    end))
  end)

  it("multi-line send: the text arrives as it is ('termpastefilter' would drop every TAB)", function()
    vim.o.termpastefilter = "BS,HT,ESC,DEL" -- HT is no longer in the default on Neovim 0.13
    local dir = h.tmpdir("tabs")
    local seen = 0
    local id = api.nvim_create_autocmd("OptionSet", {
      pattern = "termpastefilter",
      callback = function()
        seen = seen + 1
      end,
    })
    local function received(enable, lines)
      local file = dir .. (enable and "/on" or "/off")
      local script = "stty -echo; " .. (enable and "printf '\\033[?2004h'; " or "") .. "cat > " .. file
      local t = assert(term.spawn({ cmd = { "sh", "-c", script }, close_on_exit = false }))
      assert.is_true(t:send(lines))
      assert.truthy(wait(function()
        return (h.read(file) or ""):find("return.*\n") ~= nil
      end))
      vim.fn.chansend(t.job, "\4")
      assert.truthy(wait(function()
        return t.exit_code ~= nil
      end))
      return table.concat(vim.fn.readfile(file, "b"), "\n")
    end
    local code = { "def f():", "\treturn 'a\tb'" }
    assert.equal("def f():\n\treturn 'a\tb'\n", received(false, code))
    assert.equal("\27[200~def f():\n\treturn 'a\tb'\27[201~\n", received(true, code))
    api.nvim_del_autocmd(id)
    assert.equal("BS,HT,ESC,DEL", vim.o.termpastefilter, "the user's option is as it was")
    assert.equal(0, seen, "and no OptionSet was fired for it")
  end)

  it("a terminal shown in another terminal's float slot gets its own window options and size", function()
    local a = assert(term.spawn({ cmd = { "sh" }, name = "a", wo = { winhighlight = "Normal:ErrorMsg" } }))
    local b = assert(term.spawn({
      cmd = { "sh" },
      name = "b",
      wo = { winhighlight = "Normal:DiffAdd", winblend = 30 },
      float = { width = 50, height = 10 },
    }))
    a:show()
    local win = a.win
    assert.equal("Normal:ErrorMsg", vim.wo[win].winhighlight)
    b:show()
    assert.equal(win, b.win)
    assert.is_nil(a.win, "the old terminal no longer owns this window")
    assert.equal(b.buf, require("slop.core.ui.float").get(win).buf)
    assert.equal("Normal:DiffAdd", vim.wo[b.win].winhighlight)
    assert.equal(30, vim.wo[b.win].winblend)
    assert.equal(50, api.nvim_win_get_width(b.win))
    assert.equal(10, api.nvim_win_get_height(b.win))
    assert.is_true(vim.wo[b.win].winfixbuf)
    a:show()
    assert.equal("Normal:ErrorMsg", vim.wo[a.win].winhighlight)
    assert.equal(0, vim.wo[a.win].winblend)
    assert.not_equal(50, api.nvim_win_get_width(a.win), "b's float size does not stick")
  end)

  it("float is resized on VimResized", function()
    local t = assert(term.spawn({
      cmd = { "sh" },
      float = {
        width = function(c)
          return c - 20
        end,
        height = function(_, l)
          return l - 10
        end,
      },
    }))
    t:show()
    assert.equal(100, api.nvim_win_get_width(t.win))
    vim.o.columns, vim.o.lines = 90, 30
    api.nvim_exec_autocmds("VimResized", {})
    assert.equal(70, api.nvim_win_get_width(t.win))
    assert.equal(20, api.nvim_win_get_height(t.win))
  end)
end)
