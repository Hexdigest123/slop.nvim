local h = require("helpers")

local function wait(fn, ms)
  return vim.wait(ms or 3000, fn, 10)
end

local function buf_text(buf)
  return table.concat(vim.api.nvim_buf_get_lines(buf, 0, -1, false), "\n")
end

describe("term module", function()
  local api, slop, root

  before_each(function()
    h.reset()
    vim.notify = function() end
    pcall(vim.cmd, "silent! %bwipeout!")
    pcall(vim.cmd, "silent! only")
    vim.o.columns, vim.o.lines = 120, 40
    root = h.tmpdir("proj")
    vim.fn.mkdir(root .. "/.git", "p")
    vim.fn.mkdir(root .. "/sub", "p")
    vim.cmd.cd(root .. "/sub")
    h.source_plugin()
    slop = require("slop")
    slop.setup({ term = { shell = "sh" } })
    api = vim.api
  end)

  after_each(function()
    local core = package.loaded["slop.core.term"]
    for _, t in ipairs(core and core.list({ hidden = true }) or {}) do
      t:kill()
    end
  end)

  it("is not loaded until used; manifest keys map to <Plug>", function()
    assert.is_false(require("slop.core.registry").is_loaded("term"))
    assert.equal("<Plug>(slop-term-toggle)", vim.fn.maparg(" \\", "n"))
    assert.equal("<Plug>(slop-term-send)", vim.fn.maparg(" \\", "x"))
  end)

  it("<leader>\\ toggles a float shell at the project root, sized editor-20 x editor-10", function()
    h.feed(" \\")
    local t = assert(slop.term.term())
    assert.equal(root, t.cwd)
    assert.are.same({ "sh" }, t.cmd)
    assert.is_true(t:is_visible())
    local win = t:windows()[1]
    local c = api.nvim_win_get_config(win)
    assert.equal("editor", c.relative)
    assert.equal(100, c.width)
    assert.equal(30, c.height)
    assert.equal("╭", c.border[1])
    assert.equal(" sh ", c.title[1][1])
    assert.matches("FloatBorder:SlopTermBorder", vim.wo[win].winhighlight)
    assert.equal("Normal", api.nvim_get_hl(0, { name = "SlopTermNormal" }).link)
    -- <esc><esc> buffer-local terminal-mode map
    local m = vim.fn.maparg("<Esc><Esc>", "t", false, true)
    assert.equal(1, m.buf or m.buffer)
    assert.equal(vim.keycode("<C-\\><C-n>"), vim.keycode(m.rhs))
  end)

  it("toggle persists the job and scrollback", function()
    local t = assert(slop.term.toggle())
    local job, buf = t.job, t.buf
    t:send("echo marker-$((6*7))")
    assert.truthy(wait(function()
      return buf_text(buf):find("marker%-42") ~= nil
    end))
    slop.term.toggle()
    assert.is_false(t:is_visible())
    assert.is_true(t:is_running())
    local t2 = slop.term.toggle()
    assert.equal(t, t2)
    assert.equal(job, t2.job)
    assert.truthy(buf_text(t2.buf):find("marker%-42"))
  end)

  it("hides when focus leaves the float and remembers the mode", function()
    local origin = api.nvim_get_current_win()
    local t = assert(slop.term.toggle())
    assert.not_equal(origin, api.nvim_get_current_win())
    vim.cmd.stopinsert()
    api.nvim_set_current_win(origin)
    assert.truthy(wait(function()
      return not t:is_visible()
    end))
    assert.equal("n", t.mode)
    assert.is_true(t:is_running())
  end)

  it("layout switch: split / vsplit keys and :Slop term toggle <layout>", function()
    local t = assert(slop.term.toggle())
    local job = t.job
    slop.term.toggle("split")
    assert.equal("split", t:layout_of())
    assert.equal(1, #t:windows())
    vim.cmd("Slop term toggle vsplit")
    assert.equal("vsplit", t:layout_of())
    assert.equal(job, t.job)
    vim.cmd("Slop term vsplit") -- default subcommand receives the layout
    assert.is_false(t:is_visible())
    h.feed(" |-")
    assert.equal("split", t:layout_of())
    -- plain toggle hides whatever is visible, then shows in config layout
    slop.term.toggle()
    assert.is_false(t:is_visible())
    slop.term.toggle()
    assert.equal("float", t:layout_of())
  end)

  it("config layout = split is used by the plain toggle", function()
    slop.setup({ term = { shell = "sh", layout = "split", split = { size = 7 } } })
    local t = assert(slop.term.toggle())
    assert.equal("split", t:layout_of())
    assert.equal(7, api.nvim_win_get_height(t:windows()[1]))
  end)

  it("unknown layout is rejected without spawning", function()
    assert.is_nil(slop.term.toggle("tab"))
    assert.is_nil(slop.term.term())
  end)

  it("use switches independent shells; shortcuts, send, exec and kill address the selected one", function()
    slop.setup({ term = { shell = "sh", start_insert = false } })
    local default = assert(slop.term.toggle())
    local job = default.job
    vim.cmd("Slop term send label=first")
    vim.cmd("Slop term use worker")
    local worker = assert(slop.term.term())
    assert.not_equal(job, worker.job)
    assert.equal("worker", worker.name)
    assert.equal(worker.buf, api.nvim_get_current_buf())
    assert.is_false(default:is_visible())
    assert.is_true(slop.term.send("label=second"))
    assert.equal(default, slop.term.use("default"))
    assert.equal(job, default.job)
    vim.cmd("Slop term exec echo result-$label")
    assert.truthy(wait(function()
      return buf_text(default.buf):find("result%-first") ~= nil
    end))
    assert.equal(worker, slop.term.use("worker"))
    h.feed(" |-")
    assert.equal("split", worker:layout_of())
    h.feed(" \\")
    assert.is_false(worker:is_visible())
    assert.is_true(slop.term.send("echo result-$label"))
    assert.truthy(wait(function()
      return buf_text(worker.buf):find("result%-second") ~= nil
    end))
    assert.equal(worker, slop.term.term())
    assert.is_false(default:is_visible())
    vim.cmd("Slop term kill default")
    assert.is_true(worker:is_running(), "an unexpected argument cannot kill the selected session")
    vim.cmd("Slop term kill")
    assert.is_nil(slop.term.term())
    assert.is_true(default:is_running())
    local replacement = assert(slop.term.toggle())
    assert.equal("worker", replacement.name)
    assert.not_equal(worker.job, replacement.job)
    assert.equal(default, slop.term.use("default"))
    assert.equal(job, default.job)
  end)

  it("keeps the selection and same-named sessions separate across projects even with a shared cwd", function()
    local other = h.tmpdir("other")
    vim.fn.mkdir(other .. "/.git", "p")
    vim.cmd.edit(root .. "/a.txt")
    local first = assert(slop.term.use("tests"))
    slop.term.hide()
    vim.cmd.edit(other .. "/b.txt")
    assert.is_nil(slop.term.term())
    assert.are.same({}, slop.term.list())
    vim.cmd("Slop term kill")
    assert.is_true(first:is_running())
    local second = assert(slop.term.use("tests"))
    assert.not_equal(first.job, second.job)
    assert.equal(other, second.cwd)
    assert.equal(second, slop.term.term(), "the terminal keeps the source project")
    local server = assert(slop.term.use("server"))
    assert.equal(other, server.cwd, "created from term:// while Neovim's cwd is in the first project")
    slop.term.hide()
    assert.equal(server, slop.term.term())
    vim.cmd.edit(root .. "/a.txt")
    assert.equal(first, slop.term.term())
    assert.equal(1, #slop.term.list())
    slop.term.kill()
    assert.is_true(server:is_running())
    assert.is_true(second:is_running())
  end)

  it("picks from a float over a second project and returns to that project's split", function()
    slop.setup({ term = { shell = "sh", start_insert = false }, ui = { picker = "builtin" } })
    local other = h.tmpdir("term-right")
    vim.fn.mkdir(other .. "/.git", "p")
    vim.cmd.edit(root .. "/a.txt")
    local left = api.nvim_get_current_win()
    vim.cmd("rightbelow vsplit " .. vim.fn.fnameescape(other .. "/b.txt"))
    local right = api.nvim_get_current_win()
    local term = slop.term
    local a = assert(term.use("a"))
    local b = assert(term.use("b"))
    local picker = assert(term.use())
    assert.truthy(wait(function()
      return not b:is_visible()
    end))
    picker._accept()
    assert.truthy(wait(function()
      return a:is_visible() and api.nvim_get_current_buf() == a.buf
    end))
    term.hide()
    assert.equal(right, api.nvim_get_current_win())
    assert.equal(a, term.term())
    term.use("b")
    term.use().close()
    assert.truthy(wait(function()
      return api.nvim_get_current_win() == right
    end))
    assert.equal(b, term.term())
    api.nvim_set_current_win(left)
    assert.is_nil(term.term())
  end)

  it("lists and picks running sessions; cancellation, invalid names and a stale choice change nothing", function()
    local term = slop.term
    assert.is_nil(term.use())
    assert.is_nil(term.term())
    local a = assert(term.use("a"))
    local b = assert(term.use("b"))
    local list = term.list()
    assert.equal(2, #list)
    assert.equal("a", list[1].name)
    assert.equal(a, list[1].term)
    assert.is_false(list[1].selected)
    assert.is_true(list[2].selected)
    assert.are.same({ "a", "b", "default" }, require("slop.core.commands").complete("", "Slop term use ", 0))
    assert.is_nil(term.use("two words"))
    vim.cmd("Slop term use two words")
    assert.equal(b, term.term())
    local picker = require("slop.core.ui.picker")
    local original = picker.pick
    local choose
    picker.pick = function(items, opts)
      assert.matches("^%* b", opts.format(items[2]))
      choose = function(index)
        opts.on_select(items[index])
      end
    end
    vim.cmd("Slop term use")
    choose(nil)
    assert.equal(b, term.term())
    term.use()
    choose(1)
    assert.equal(a, term.term())
    assert.is_true(a:is_visible())
    assert.is_false(b:is_visible())
    picker.pick = function(_, opts)
      choose = opts.on_select
    end
    term.use()
    picker.pick = original
    b:kill()
    choose(list[2])
    assert.equal(a, term.term())
    assert.equal(1, #term.list())
  end)

  it("disable hides and unmaps sessions, preserves jobs, and re-enable reconnects with current keys", function()
    local registry = require("slop.core.registry")
    local term = slop.term
    local first = assert(term.use("first"))
    local second = assert(term.use("second"))
    local outsider = assert(require("slop.core.term").spawn({ cmd = { "sh" } }))
    local function mapped(t, key)
      return api.nvim_buf_call(t.buf, function()
        return vim.fn.maparg(key, "t") ~= ""
      end)
    end
    assert.is_true(mapped(second, "<Esc><Esc>"))
    -- Runtime overrides take precedence over setup(), so exercise the config path first.
    for _, via_cmd in ipairs({ false, true }) do
      if via_cmd then
        vim.cmd("Slop modules disable term")
      else
        slop.setup({ term = false })
      end
      assert.equal("disabled", registry.status("term"))
      assert.is_nil(slop.load("term"))
      assert.has_error(function()
        term.kill()
      end, "disabled")
      for _, t in ipairs({ first, second }) do
        assert.is_false(t:is_visible())
        assert.is_true(t:is_running())
        assert.is_false(mapped(t, "<Esc><Esc>"))
        assert.is_false(mapped(t, "<F9>"))
      end
      if via_cmd then
        vim.cmd("Slop modules enable term")
      else
        slop.setup({ term = { keymaps = { normal_mode = "<F9>" } } })
      end
      assert.equal(second, term.toggle())
      assert.is_true(mapped(second, "<F9>"))
      assert.is_true(outsider:is_running())
      assert.equal(2, #slop.term.list(), "other core jobs are not sessions")
    end
    assert.equal(first, term.use("first"))
  end)

  it("disabling a session waiting for bracketed paste discards input before re-enable", function()
    slop.setup({
      term = {
        shell = { "sh", "-c", [[read -r go; printf '\033[?2004h'; cat > received]] },
      },
    })
    local term = slop.term
    assert.is_true(term.send({ "discard", "me" }))
    local t = assert(term.term())
    vim.cmd("Slop modules disable term")
    api.nvim_chan_send(t.job, "ready\r")
    vim.cmd("Slop modules enable term")
    assert.equal(t, term.term())
    assert.is_true(term.send({ "new", "text" }))
    assert.truthy(wait(function()
      return h.read(root .. "/received") == "\27[200~new\ntext\27[201~\n"
    end))
  end)

  it("send: api, :Slop term send/exec, reveal", function()
    assert.is_true(slop.term.send("echo api-$((1+1))"))
    local t = assert(slop.term.term())
    assert.is_true(t:is_visible())
    assert.truthy(wait(function()
      return buf_text(t.buf):find("api%-2") ~= nil
    end))
    t:hide()
    vim.cmd("Slop term exec echo exec-$((2+2))")
    assert.truthy(wait(function()
      return buf_text(t.buf):find("exec%-4") ~= nil
    end))
    t:hide()
    api.nvim_buf_set_lines(0, 0, -1, false, { "echo line-$((3+3))", "echo line-$((4+4))" })
    vim.cmd("1,2Slop term send")
    assert.truthy(wait(function()
      return buf_text(t.buf):find("line%-8") ~= nil
    end))
  end)

  it("a cold Bash paste and a ready tabbed line wait for submission and keep literal tabs", function()
    h.write(root .. "/inputrc", "set enable-bracketed-paste on\n")
    slop.setup({
      term = {
        shell = { "env", "INPUTRC=" .. root .. "/inputrc", "HISTFILE=/dev/null", "bash", "--norc", "-i" },
        layout = "split",
      },
    })
    local term = slop.term
    local function check(input, last, expected)
      assert.is_true(term.send(input, { submit = false }))
      local t = assert(term.term())
      assert.truthy(wait(function()
        return buf_text(t.buf):find(last, 1, true) ~= nil
      end))
      assert.is_nil(h.read(root .. "/result"), "nothing was executed")
      assert.is_true(term.send(""))
      assert.truthy(wait(function()
        return h.read(root .. "/result") == expected
      end))
      vim.fn.delete(root .. "/result")
    end
    check({ "echo 'a\tb' >result", "echo two >>result" }, "two >>result", "a\tb\ntwo\n")
    check("echo 'c\td' >result # single", "# single", "c\td\n")
    term.kill()
    check("echo 'e\tf' >result # cold", "# cold", "e\tf\n")
  end)

  it("a send that reveals a split or float follows the last row of long output", function()
    for _, layout in ipairs({ "split", "float" }) do
      slop.setup({ term = { layout = layout, start_insert = false, shell = "sh" } })
      local t = assert(slop.term.toggle())
      api.nvim_win_set_cursor(t.win, { 1, 0 })
      slop.term.hide()
      assert.is_true(slop.term.send("seq 150; echo tail-$((6*7))"))
      assert.truthy(
        wait(function()
          return buf_text(t.buf):find("tail%-42") ~= nil
            and api.nvim_win_get_cursor(t.win)[1] == api.nvim_buf_line_count(t.buf)
        end),
        layout
      )
      assert.equal(api.nvim_buf_line_count(t.buf), vim.fn.getwininfo(t.win)[1].botline)
      slop.term.kill()
    end
  end)

  it("<leader>\\ in visual mode sends the selection", function()
    local src = api.nvim_get_current_win()
    api.nvim_buf_set_lines(0, 0, -1, false, { "  echo vis-$((5+5))", "  echo vis-$((6+6))", "rest" })
    api.nvim_win_set_cursor(0, { 1, 0 })
    h.feed("Vj \\")
    local t = assert(slop.term.term())
    assert.truthy(wait(function()
      return buf_text(t.buf):find("vis%-12") ~= nil
    end))
    assert.truthy(buf_text(t.buf):find("vis%-10"))
    assert.is_false(buf_text(t.buf):find("rest") ~= nil)
    assert.is_true(t:is_visible())
    assert.not_equal(src, api.nvim_get_current_win()) -- float gets focus
    assert.is_nil(vim.fn.mode():match("^[vV]"))
  end)

  it("charwise selection sends only the selected text", function()
    api.nvim_buf_set_lines(0, 0, -1, false, { "xx echo cw-$((7+7)) yy" })
    api.nvim_win_set_cursor(0, { 1, 3 })
    h.feed("v15l \\")
    local t = assert(slop.term.term())
    assert.truthy(wait(function()
      return buf_text(t.buf):find("cw%-14") ~= nil
    end))
  end)

  it(":Slop term send/exec keep the text as typed; exec expands only :!-style items", function()
    local actions = require("slop.modules.term.actions")
    local sent = {}
    local orig = actions.send
    actions.send = function(data)
      sent[#sent + 1] = data
      return true
    end
    vim.cmd.edit(vim.fn.fnameescape(root .. "/sub/my file.txt"))
    vim.cmd([[Slop term send grep  -E 'a\.b|c   d' x]])
    vim.cmd([[Slop term exec printf '\%s\n' "a    b" 'c\\d' '\<w\>' %:t:S]])
    vim.cmd.enew()
    vim.cmd([[Slop term exec echo %  \%]]) -- nothing to expand `%` to: sent unexpanded
    actions.send = orig
    assert.equal([[grep  -E 'a\.b|c   d' x]], sent[1])
    assert.equal([[printf '%s\n' "a    b" 'c\\d' '\<w\>' 'my file.txt']], sent[2])
    assert.equal([[echo %  \%]], sent[3])
  end)

  it("exec resolves file identity before shell escaping, independent of the shell's starting or later cwd", function()
    slop.setup({ term = { layout = "split", shell = "sh" } })
    for _, file in ipairs({ "build.sh", "other file.sh" }) do
      h.write(root .. "/" .. file, "echo WRONG\n")
      h.write(root .. "/sub/" .. file, "echo 'right " .. file .. "'\n")
    end
    vim.cmd.edit("other\\ file.sh")
    local alt = api.nvim_get_current_buf()
    vim.cmd.edit("build.sh")
    local expand = require("slop.modules.term.actions").expand
    assert.equal(vim.fn.shellescape(root .. "/sub/other file.sh"), expand("#" .. alt .. ":S"))
    assert.equal("build.sh", expand("%:t"))
    assert.equal("build.sh", expand("%:."))
    assert.equal(vim.fn.shellescape(root .. "/sub/build.sh"), expand("%:p:S"))
    vim.cmd("Slop term exec sh %")
    local t = assert(slop.term.term())
    assert.equal(root, t.cwd)
    assert.truthy(wait(function()
      return buf_text(t.buf):find("right build.sh", 1, true) ~= nil
    end))
    vim.cmd("Slop term exec cd / && sh #:S")
    assert.truthy(wait(function()
      return buf_text(t.buf):find("right other file.sh", 1, true) ~= nil
    end))
    assert.is_nil(buf_text(t.buf):find("WRONG", 1, true))
  end)

  it("a blockwise `$` selection sends every line to its end, like `y`", function()
    vim.cmd.stopinsert() -- a startinsert left pending by an earlier test's terminal would eat the keys below
    local actions = require("slop.modules.term.actions")
    api.nvim_buf_set_lines(
      0,
      0,
      -1,
      false,
      { "short", "a much longer line", "", "mid line", "\tx tab", "日本語テキスト" }
    )
    local in_visual
    vim.keymap.set("x", "<F3>", function()
      in_visual = actions.selection()
    end, { buf = 0 })
    -- what `y` yanks for each block: a line ending left of the block is blanks, a tab or wide char cut by the left
    -- edge becomes spaces (yanking here instead trips a headless redraw assertion of Nvim after the split tests)
    local from3 = { "ort", "much longer line", (" "):rep(17), "d line", "      x tab", "本語テキスト" }
    local cases = {
      { { 1, 2 }, "<C-v>5j$", from3 },
      { { 6, 3 }, "<C-v>5k$", from3 }, -- from inside a wide char
      { { 1, 0 }, "<C-v>5j$", { "short", "a much longer line", "", "mid line", "\tx tab", "日本語テキスト" } },
      { { 2, 4 }, "<C-v>2j$", { "ch longer line", (" "):rep(15), "line" } },
      { { 4, 1 }, "<C-v>2j$", { "id line", "       x tab", " 本語テキスト" } },
    }
    for _, c in ipairs(cases) do
      api.nvim_win_set_cursor(0, c[1])
      h.feed(c[2] .. "<F3><Esc>")
      assert.are.same(c[3], in_visual, c[2])
      assert.are.same(c[3], actions.selection(), "after Visual mode: " .. c[2])
      assert.equal("n", api.nvim_get_mode().mode)
    end
    -- without `$` the block keeps its right edge
    api.nvim_win_set_cursor(0, { 1, 1 })
    h.feed("<C-v>jl<F3><Esc>")
    assert.are.same({ "ho", " m" }, in_visual)
    assert.are.same({ "ho", " m" }, actions.selection())
  end)

  it("a kept terminal whose shell exited is replaced by toggle (once hidden) and by send", function()
    slop.setup({ term = { shell = "sh", close_on_exit = "success" } })
    local t = assert(slop.term.toggle())
    local buf = t.buf
    t:send("false; exit") -- like <C-d> after a failing command: status 1, the buffer is kept
    assert.truthy(wait(function()
      return t.exit_code ~= nil
    end))
    assert.equal(1, t.exit_code)
    assert.is_true(t:is_visible())
    slop.term.toggle() -- still shown (readable): toggle hides it
    assert.is_false(t:is_visible())
    assert.is_true(api.nvim_buf_is_valid(buf))
    local t2 = assert(slop.term.toggle()) -- hidden and exited: a new shell
    assert.not_equal(t, t2)
    assert.is_true(t2:is_running())
    assert.is_false(api.nvim_buf_is_valid(buf))
    t2:send("exit 3")
    assert.truthy(wait(function()
      return t2.exit_code ~= nil
    end))
    assert.is_true(slop.term.send("echo again-$((2+3))"))
    local t3 = assert(slop.term.term())
    assert.not_equal(t2, t3)
    assert.truthy(wait(function()
      return buf_text(t3.buf):find("again%-5") ~= nil
    end))
  end)

  it("shell strings are parsed like 'shell': arguments, program paths with spaces", function()
    local actions = require("slop.modules.term.actions")
    assert.are.same({ "sh", "-l" }, actions.shell_cmd("  sh  -l "))
    assert.are.same({ "a", "b" }, actions.shell_cmd({ "a", "b" }))
    local exe = root .. "/my tools/my sh"
    h.write(exe, '#!/bin/sh\nexec sh "$@"\n')
    vim.uv.fs_chmod(exe, 493) -- 0755
    assert.are.same({ exe }, actions.shell_cmd(exe))
    assert.are.same({ exe, "-l" }, actions.shell_cmd('"' .. exe .. '" -l'))
    local shell = vim.o.shell
    vim.o.shell = "sh -l"
    local default = actions.shell_cmd("")
    vim.o.shell = shell
    assert.are.same({ "sh", "-l" }, default)
  end)

  it("exit cleanup: shell exit closes the float and wipes; next toggle respawns", function()
    local t = assert(slop.term.toggle())
    local buf, job = t.buf, t.job
    t:send("exit")
    assert.truthy(wait(function()
      return not api.nvim_buf_is_valid(buf)
    end))
    assert.is_nil(slop.term.term())
    assert.equal(1, #api.nvim_tabpage_list_wins(0))
    local t2 = assert(slop.term.toggle())
    assert.not_equal(job, t2.job)
    assert.is_true(t2:is_running())
  end)

  it(":Slop term kill", function()
    local t = assert(slop.term.toggle())
    local buf = t.buf
    vim.cmd("Slop term kill")
    assert.is_nil(slop.term.term())
    assert.is_false(t:is_visible())
    assert.equal(1, #api.nvim_tabpage_list_wins(0))
    -- (the buffer of the shell that was still running goes when the shell has exited)
    assert.truthy(wait(function()
      return not api.nvim_buf_is_valid(buf)
    end))
  end)

  it("keys queued behind the Visual send key run after Visual mode was left (macro, mapping)", function()
    vim.cmd.stopinsert()
    local actions = require("slop.modules.term.actions")
    local sent = {}
    local orig = actions.send
    actions.send = function(data)
      sent[#sent + 1] = data
      return true
    end
    api.nvim_buf_set_lines(0, 0, -1, false, { "echo 1", "echo 2", "echo 3", "echo 4" })
    api.nvim_win_set_cursor(0, { 1, 0 })
    -- typed ahead in one go, like a macro replays them: send line 1, go down, delete that line
    local ok, err = pcall(h.feed, "V \\jdd")
    actions.send = orig
    assert(ok, err)
    assert.are.same({ { "echo 1" } }, sent)
    assert.are.same({ "echo 1", "echo 3", "echo 4" }, api.nvim_buf_get_lines(0, 0, -1, false))
    assert.equal("n", api.nvim_get_mode().mode)
  end)

  it("the last blockwise selection is read as it was selected ('virtualedit' = block)", function()
    vim.cmd.stopinsert()
    local actions = require("slop.modules.term.actions")
    local tabstop = vim.bo.tabstop
    vim.o.virtualedit = "block"
    api.nvim_buf_set_lines(0, 0, -1, false, { "rm -rf build; echo done", "" })
    -- the block over "echo done", dragged down onto the empty line (its corner is past the end of that line)
    api.nvim_win_set_cursor(0, { 1, 14 })
    local in_visual
    vim.keymap.set("x", "<F3>", function()
      in_visual = actions.selection()
    end, { buf = 0 })
    local ok, err = pcall(function()
      h.feed("<C-v>8lj<F3><Esc>")
      local block = { "echo done", (" "):rep(9) } -- what `y` yanks
      assert.are.same(block, in_visual)
      assert.are.same(block, actions.selection(), "after Visual mode (send_selection() from Normal mode)")
      assert.equal("n", api.nvim_get_mode().mode)

      -- `$` pads to the longest line. Cutting through a tab or a kana with a combining mark leaves spaces.
      vim.bo.tabstop = 3
      api.nvim_buf_set_lines(0, 0, -1, false, { "ab", "\tb", "がb" })
      api.nvim_win_set_cursor(0, { 1, 1 })
      h.feed("<C-v>2j$<F3><Esc>")
      assert.are.same({ "b   ", "  b ", " b  " }, in_visual)
      assert.are.same(in_visual, actions.selection())
    end)
    vim.o.virtualedit, vim.bo.tabstop = "", tabstop
    assert(ok, err)
  end)

  it("a cwd function's result is a directory, not a pattern (`[id]`, `$slug`, backticks)", function()
    local actions = require("slop.modules.term.actions")
    vim.env.SLOP_TERM_TEST = root
    local dirs = {
      root .. "/app/[id]", -- (would match the sibling `d` as a glob)
      root .. "/app/posts.$SLOP_TERM_TEST",
      root .. "/app/x`touch slop-pwned`",
    }
    vim.fn.mkdir(root .. "/app/d", "p")
    for _, dir in ipairs(dirs) do
      vim.fn.mkdir(dir, "p")
      assert.equal(
        dir,
        actions.resolve_cwd(function()
          return dir
        end)
      )
    end
    assert.is_nil(vim.uv.fs_stat(vim.fn.getcwd() .. "/slop-pwned"), "nothing between backticks was run")
    -- still: keywords and `~` / `$VAR` of a function, and a path of the config
    assert.equal(
      root,
      actions.resolve_cwd(function()
        return "$SLOP_TERM_TEST"
      end)
    )
    assert.equal(
      root,
      actions.resolve_cwd(function()
        return "root"
      end)
    )
    assert.equal(root .. "/app", actions.resolve_cwd("$SLOP_TERM_TEST/app"))
    assert.equal(vim.fs.normalize(vim.uv.os_homedir()), actions.resolve_cwd("~"))
    vim.env.SLOP_TERM_TEST = nil
    -- and the terminal starts there
    slop.setup({
      term = {
        shell = "sh",
        cwd = function()
          return dirs[1]
        end,
      },
    })
    local t = assert(slop.term.toggle())
    assert.equal(dirs[1], t.cwd)
  end)

  it("float is resized on VimResized", function()
    local t = assert(slop.term.toggle())
    vim.o.columns, vim.o.lines = 150, 50
    api.nvim_exec_autocmds("VimResized", {})
    local win = t:windows()[1]
    assert.equal(130, api.nvim_win_get_width(win))
    assert.equal(40, api.nvim_win_get_height(win))
  end)

  it("schema rejects bad options", function()
    slop.setup({ term = { layout = "tab", close_on_exit = "x", float = { width = -1 } } })
    local errs = table.concat(require("slop.config").errors("term"), "\n")
    assert.matches("term%.layout", errs)
    assert.matches("term%.close_on_exit", errs)
    assert.matches("term%.float%.width", errs)
    slop.setup({ term = { shell = { "sh", "-i" }, cwd = "cwd", close_on_exit = "success", float = { title = "T" } } })
    assert.are.same({}, require("slop.config").errors("term"))
    assert.are.same({}, require("slop.config").unknown("term"))
  end)

  it("command completion offers layouts", function()
    assert.are.same({ "split" }, require("slop.core.commands").complete("sp", "Slop term toggle sp", 0))
    local subs = require("slop.core.commands").complete("", "Slop term ", 0)
    for _, s in ipairs({ "toggle", "use", "send", "exec", "kill" }) do
      assert.truthy(vim.tbl_contains(subs, s), s)
    end
  end)

  it("health section runs", function()
    local health = require("slop.core.registry").spec("term").health
    assert.truthy(health)
    local ok = pcall(function()
      vim.health.start("term")
      health()
    end)
    assert.is_true(ok)
  end)
end)
