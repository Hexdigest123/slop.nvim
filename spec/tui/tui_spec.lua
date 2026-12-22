-- End-to-end specs in a REAL terminal UI: a child Neovim (with slop) runs inside a :terminal of this headless test
-- process, is driven over its RPC socket, and the assertions read what libvterm actually drew. Headless specs never
-- draw the grid (folds, inccommand previews, float borders and statuslines, hit-enter prompts), so the regressions
-- below can only be seen here.
local h = require("helpers")
local api = vim.api

local Tui = {}
Tui.__index = Tui

local KEYS = { "MISTRAL_API_KEY", "OPENAI_API_KEY", "ANTHROPIC_API_KEY", "GEMINI_API_KEY", "CODESTRAL_API_KEY" }

---@param ms integer
---@param cond fun(): boolean
local function wait(ms, cond)
  return vim.wait(ms, cond, 20)
end

--- Start a child Neovim TUI in a fresh terminal buffer (80 columns x the window height).
---@param cwd string
function Tui.start(cwd)
  vim.cmd("enew")
  local buf = api.nvim_get_current_buf()
  local sock = vim.fn.tempname() .. ".sock"
  local env = { TERM = "xterm-256color" }
  for _, k in ipairs(KEYS) do
    env[k] = "" -- no AI request can be authenticated from these specs
  end
  local cmd = { vim.v.progpath, "--clean", "--listen", sock, "--cmd", "set rtp^=" .. h.root }
  local job = vim.fn.jobstart(cmd, { term = true, cwd = cwd, env = env })
  assert(job > 0, "could not start the child nvim")
  local self = setmetatable({ buf = buf, job = job, win = api.nvim_get_current_win() }, Tui)
  assert(
    wait(10000, function()
      if not vim.uv.fs_stat(sock) then
        return false
      end
      local ok, chan = pcall(vim.fn.sockconnect, "pipe", sock, { rpc = true })
      if ok and chan > 0 then
        self.chan = chan
        return true
      end
      return false
    end),
    "child nvim did not listen on " .. sock
  )
  assert(
    wait(10000, function()
      local ok, entered = pcall(vim.rpcrequest, self.chan, "nvim_get_vvar", "vim_did_enter")
      return ok and entered == 1
    end),
    "child nvim did not finish starting"
  )
  -- the TUI process talks to an embedded server: remember its pid so stop() never leaves it behind
  self.pid = vim.rpcrequest(self.chan, "nvim_exec_lua", "return vim.fn.getpid()", {})
  return self
end

---@return string
function Tui:screen()
  local rows = api.nvim_win_get_height(self.win)
  return table.concat(api.nvim_buf_get_lines(self.buf, -rows - 1, -1, false), "\n")
end

--- Fail (with the screen) instead of hanging when the child waits at a prompt: requests would queue behind it.
function Tui:assert_not_blocked()
  local mode = vim.rpcrequest(self.chan, "nvim_get_mode") -- a fast request, answered even at a prompt
  assert(not mode.blocking, ("child is blocked in mode %q:\n%s"):format(mode.mode, self:screen()))
end

---@param code string
function Tui:lua(code, ...)
  self:assert_not_blocked()
  return vim.rpcrequest(self.chan, "nvim_exec_lua", code, { ... })
end

--- Fire and forget: for actions that might end at a prompt (a request would never return).
---@param code string
function Tui:notify_lua(code)
  vim.rpcnotify(self.chan, "nvim_exec_lua", code, {})
end

---@param keys string
function Tui:keys(keys)
  vim.rpcrequest(self.chan, "nvim_input", keys)
end

--- Wait until `pred(screen)` holds; returns ok and the last screen.
---@param pred fun(screen: string): boolean
---@param ms? integer
function Tui:wait_screen(pred, ms)
  local s = ""
  local ok = wait(ms or 5000, function()
    s = self:screen()
    return pred(s)
  end)
  return ok, s
end

function Tui:stop()
  pcall(vim.rpcrequest, self.chan, "nvim_input", "<Esc><Esc>") -- leave a "-- More --"/hit-enter prompt
  pcall(vim.rpcnotify, self.chan, "nvim_command", "qa!")
  wait(3000, function()
    return vim.fn.jobwait({ self.job }, 0)[1] ~= -1
  end)
  pcall(vim.fn.jobstop, self.job)
  pcall(vim.fn.chanclose, self.chan)
  if self.pid and vim.uv.kill(self.pid, 0) == 0 then
    vim.uv.kill(self.pid, "sigkill")
  end
  pcall(api.nvim_buf_delete, self.buf, { force = true })
end

--- Run `fn(tui)` against a child started in `cwd`; the child is always stopped.
---@param cwd string
---@param fn fun(t: table)
local function with_tui(cwd, fn)
  local t = Tui.start(cwd)
  local ok, err = pcall(fn, t)
  t:stop()
  if not ok then
    error(err, 0)
  end
end

-- AI modules stay off: nothing here may reach a provider.
local SETUP = [[require("slop").setup({ complete = false, commit = false, edit = false, doc = false, rest = false })]]

---@param s string
---@param needle string
local function count(s, needle)
  return select(2, s:gsub(vim.pesc(needle), ""))
end

describe("tui", function()
  it("command filters the list and leaves an editable :! until a second Enter", function()
    local dir = h.tmpdir("tui-command")
    local command = "printf 'café  <CR>' > result"
    h.write(dir .. "/.nvim/commands.txt", "git status\n" .. command .. "\n")
    with_tui(dir, function(t)
      t:lua([[require("slop").setup({ ai = false, ui = { picker = "builtin" } })]])
      t:keys(":Slop command<CR>")
      local ok, s = t:wait_screen(function(screen)
        return screen:find("git status", 1, true) and screen:find(command, 1, true)
      end)
      assert(ok, "missing project commands:\n" .. s)
      t:keys("prnf<CR>")
      ok, s = t:wait_screen(function(screen)
        return screen:find(":!" .. command, 1, true) ~= nil
      end)
      assert(ok, "missing command line:\n" .. s)
      assert.equal("!" .. command, t:lua("return vim.fn.getcmdline()"))
      assert.is_nil(h.read(dir .. "/result"))
      t:keys(".edited<CR>")
      assert(
        wait(3000, function()
          return h.read(dir .. "/result.edited") == "café  <CR>"
        end),
        "the edited command did not run:\n" .. t:screen()
      )
      assert.is_nil(h.read(dir .. "/result"))
    end)
  end)

  it("command cancels at either step and leaves the next : prompt empty", function()
    local dir = h.tmpdir("tui-cancel")
    h.write(dir .. "/.nvim/commands.txt", "echo test > result\n")
    with_tui(dir, function(t)
      t:lua([[require("slop").setup({ ai = false, ui = { picker = "builtin" } })]])
      for _, select_first in ipairs({ false, true }) do
        t:keys("<Bslash>!")
        assert(t:wait_screen(function(s)
          return s:find("Project commands", 1, true) ~= nil
        end))
        if select_first then
          t:keys("<CR>")
          assert(t:wait_screen(function(s)
            return s:find(":!echo test > result", 1, true) ~= nil
          end))
        end
        t:keys("<Esc>:")
        assert(wait(3000, function()
          return t:lua("return vim.fn.getcmdtype()") == ":"
        end))
        assert.equal("", t:lua("return vim.fn.getcmdline()"))
        t:keys("<Esc>")
        assert.is_nil(h.read(dir .. "/result"))
      end
    end)
  end)

  it("command sends batched edits and Escape to :! without touching the source", function()
    local dir = h.tmpdir("tui-typeahead")
    h.write(dir .. "/source", "first\nsecond\n")
    h.write(dir .. "/.nvim/commands.txt", "git status\necho test > result\n")
    with_tui(dir, function(t)
      t:lua([[require("slop").setup({ ai = false, ui = { picker = "builtin" } }); vim.cmd("edit source")]])
      for _, tail in ipairs({ "added", "<Esc>" }) do
        t:keys(":Slop command<CR>")
        assert(t:wait_screen(function(s)
          return s:find("echo test > result", 1, true) ~= nil
        end))
        t:keys("echo<CR>" .. tail)
        if tail == "added" then
          assert(t:wait_screen(function(s)
            return s:find(":!echo test > resultadded", 1, true) ~= nil
          end))
          t:keys("<Esc>")
        end
        assert(wait(2000, function()
          return t:lua([[return vim.fn.mode() == "n" and #vim.api.nvim_list_wins() == 1]])
        end))
        assert.same({ "first", "second" }, t:lua("return vim.api.nvim_buf_get_lines(0, 0, -1, false)"))
        assert.is_false(t:lua("return vim.bo.modified"))
        assert.is_nil(h.read(dir .. "/result"))
        assert.is_nil(h.read(dir .. "/resultadded"))
      end
    end)
  end)

  it("command preserves typeahead after the default vim.ui.select input list", function()
    local dir = h.tmpdir("tui-select")
    h.write(dir .. "/source", "alpha\nbeta\n")
    h.write(dir .. "/.nvim/commands.txt", "echo first\n@Inspect :: echo {{file}} {{tag}}\n")
    with_tui(dir, function(t)
      t:lua([[require("slop").setup({ ai = false, ui = { picker = "select" } }); vim.cmd("edit source")]])
      for _, case in ipairs({
        { "1<CR> --x", "!echo first --x" },
        { "2<CR>a b<CR>tag<CR> --w", "!echo 'a b' 'tag' --w" },
      }) do
        t:keys(":Slop command<CR>")
        assert(t:wait_screen(function(s)
          return s:find("1: echo first", 1, true) ~= nil
        end))
        t:keys(case[1])
        assert(t:wait_screen(function(s)
          return s:find(":" .. case[2], 1, true) ~= nil
        end))
        assert.equal(case[2], t:lua("return vim.fn.getcmdline()"))
        assert.same({ "alpha", "beta" }, t:lua("return vim.api.nvim_buf_get_lines(0, 0, -1, false)"))
        assert.is_false(t:lua("return vim.bo.modified"))
        t:keys("<Esc>")
      end
    end)
  end)

  it("command starts floating argument prompts in Insert mode after leaving the picker", function()
    local dir = h.tmpdir("tui-float-input")
    h.write(dir .. "/.nvim/commands.txt", "@Inspect :: echo {{file}} {{tag}}\n")
    with_tui(dir, function(t)
      t:lua([[
        require("slop").setup({ ai = false, ui = { picker = "builtin" } })
        vim.ui.input = function(opts, done)
          local a = vim.api
          local buf = a.nvim_create_buf(false, true)
          vim.bo[buf].bufhidden = "wipe"
          local win = a.nvim_open_win(buf, true, {
            relative = "editor", row = 4, col = 4, width = 32, height = 1, border = "single", title = opts.prompt,
          })
          vim.keymap.set("i", "<CR>", function()
            local value = a.nvim_get_current_line()
            vim.cmd.stopinsert()
            a.nvim_win_close(win, true)
            done(value)
          end, { buffer = buf })
          vim.cmd("startinsert!")
        end
      ]])
      t:keys(":Slop command<CR>")
      assert(t:wait_screen(function(s)
        return s:find("@Inspect", 1, true) ~= nil
      end))
      t:keys("insp<CR>")
      for _, arg in ipairs({ { "file", "idaw.txt" }, { "tag", "test" } }) do
        assert(t:wait_screen(function(s)
          return s:find("Inspect / " .. arg[1] .. ":", 1, true) ~= nil
        end))
        assert.equal("i", t:lua("return vim.fn.mode()"))
        t:keys(arg[2] .. "<CR>")
      end
      assert(t:wait_screen(function(s)
        return s:find(":!echo 'idaw.txt' 'test'", 1, true) ~= nil
      end))
      assert.is_false(t:lua("return vim.bo.modified"))
      t:keys("<Esc>")
    end)
  end)

  it("command keeps a named-command refusal visible after showmode clears", function()
    local dir = h.tmpdir("tui-refusal")
    h.write(dir .. "/.nvim/commands.txt", '@Bad :: echo "{{x}}"\n@Inspect :: echo {{file}}\n')
    with_tui(dir, function(t)
      t:lua([[require("slop").setup({ ai = false, ui = { picker = "builtin" } }); vim.o.showmode = true]])
      for _, case in ipairs({ { "bad<CR>", "unquoted argument" }, { "insp<CR>a<C-v><C-a><CR>", "single line" } }) do
        t:keys("<Bslash>!")
        assert(t:wait_screen(function(s)
          return s:find("@Bad", 1, true) ~= nil
        end))
        t:keys(case[1])
        assert(t:wait_screen(function(s)
          return s:find(case[2], 1, true) and not s:find("-- INSERT --", 1, true)
        end))
        if vim.rpcrequest(t.chan, "nvim_get_mode").mode == "r" then
          t:keys("<CR>")
        end
      end
    end)
  end)

  it("command displays wrapped lines at cmdheight=0 and restores the height and source view", function()
    local dir = h.tmpdir("tui-height")
    local command = "echo START " .. ("long-argument "):rep(15) .. "END > result"
    h.write(dir .. "/source", ("text\n"):rep(80))
    h.write(dir .. "/.nvim/commands.txt", command .. "\n")
    with_tui(dir, function(t)
      t:lua([[
        require("slop").setup({ ai = false, ui = { picker = "builtin" } })
        vim.o.cmdheight = 0
        vim.cmd("edit source")
        vim.cmd("normal! 30Gzt")
      ]])
      local top = t:lua("return vim.fn.line('w0')")
      local function choose()
        t:keys("<Bslash>!")
        assert(t:wait_screen(function(s)
          return s:find("Project commands", 1, true) ~= nil
        end))
        t:keys("<CR>")
        assert(t:wait_screen(function(s)
          return s:find(":!echo START", 1, true) and s:find("END > result", 1, true)
        end))
        assert.equal("!" .. command, t:lua("return vim.fn.getcmdline()"))
        assert.is_nil(h.read(dir .. "/result"))
      end
      choose()
      t:keys("<Esc>")
      assert(wait(2000, function()
        return t:lua([[return vim.fn.mode() == "n" and vim.o.cmdheight == 0 and vim.fn.line("w0")]]) == top
      end))
      choose()
      t:keys("<Esc>G")
      assert(wait(2000, function()
        return t:lua([[return vim.o.cmdheight == 0 and vim.fn.line(".") == 80]])
      end))
      choose()
      t:lua([[vim.cmd("Slop modules disable command")]])
      assert.equal(0, t:lua("return vim.o.cmdheight"))
      t:keys("<Esc>")
    end)
  end)

  it("leaves ui2 in charge of a wrapped command at cmdheight=0", function()
    local dir = h.tmpdir("tui-ui2")
    local command = "echo START " .. ("long-argument "):rep(15) .. "END"
    h.write(dir .. "/source", ("text\n"):rep(80))
    h.write(dir .. "/.nvim/commands.txt", command .. "\n")
    with_tui(dir, function(t)
      t:lua([[
        require("slop").setup({ ai = false, ui = { picker = "builtin" } })
        vim.cmd("edit source")
        require("vim._core.ui2").enable({})
        vim.o.cmdheight = 0
        vim.cmd("normal! 30Gzt")
      ]])
      local top = t:lua("return vim.fn.line('w0')")
      t:keys("<Bslash>!")
      assert(t:wait_screen(function(s)
        return s:find("Project commands", 1, true)
      end))
      t:keys("<CR>")
      assert(t:wait_screen(function(s)
        return s:find(":!echo START", 1, true) and s:find("END", 1, true)
      end))
      -- 0.12 temporarily grows the actual cmdheight; ui2 keeps the user's
      -- configured height separately and restores it on CmdlineLeave.
      assert.equal(0, t:lua("return require('vim._core.ui2').cmdheight"))
      t:keys("<Esc>")
      assert(wait(2000, function()
        return t:lua([[return vim.fn.mode() == "n" and vim.o.cmdheight == 0 and vim.fn.line("w0")]]) == top
      end))
    end)
  end)

  it("command shows the effective cwd and Ex expansions before confirmation", function()
    local base = h.tmpdir("cwd")
    local a, b = base .. "/a", base .. "/b"
    vim.fn.mkdir(a .. "/.git", "p")
    vim.fn.mkdir(b .. "/.git", "p")
    h.write(a .. "/.nvim/commands.txt", "echo wrong > result\n")
    h.write(b .. "/source", "text\n")
    h.write(b .. "/.nvim/commands.txt", "pwd > result\necho ! % # > expanded\necho '\\! \\% \\#' > literal\n")
    with_tui(b, function(t)
      t:lua(
        [[
        require("slop").setup({ ai = false, ui = { picker = "builtin" } })
        vim.cmd("edit source")
        vim.cmd.lcd(...)
      ]],
        a
      )
      local function choose(query)
        t:keys(":Slop command<CR>")
        assert(t:wait_screen(function(s)
          return s:find("pwd > result", 1, true) ~= nil
        end))
        t:keys(query .. "<CR>")
        local ok, screen = t:wait_screen(function(s)
          return s:find(":!%a+") and s:find("cwd: ", 1, true) and s:find("Different project root:", 1, true)
        end)
        assert(ok, screen)
        local hint = t:lua([[
          local review = require("slop.core.ui.float").list()[1]
          return vim.api.nvim_buf_get_lines(review.buf, 0, 2, false)
        ]])
        assert.same({ "cwd: " .. a, "Different project root: " .. b }, hint)
        return screen
      end
      local s = choose("expanded")
      for _, text in ipairs({ "previous shell command", "current file", "alternate file" }) do
        assert(s:find(text, 1, true), s)
      end
      t:keys("<Esc>")
      s = choose("literal")
      assert.falsy(s:find("Ex expands", 1, true))
      assert.equal([[!echo '\! \% \#' > literal]], t:lua("return vim.fn.getcmdline()"))
      t:keys("<Esc>")
      choose("pwd")
      assert.equal("!pwd > result", t:lua("return vim.fn.getcmdline()"))
      assert.equal(b, t:lua("return vim.fn.getcwd(-1, -1)"))
      assert.is_nil(h.read(a .. "/expanded"))
      assert.is_nil(h.read(a .. "/literal"))
      assert.is_nil(h.read(a .. "/result"))
      t:keys("<CR>")
      assert(
        wait(3000, function()
          return h.read(a .. "/result") == a .. "\n"
        end),
        t:screen()
      )
      assert.is_nil(h.read(b .. "/result"))
    end)
  end)

  it("command filters by label, cancels a prompt and quotes repeated arguments through :!", function()
    local dir = h.tmpdir("tui-args")
    local value = [[a'b; & % # ! {{tag}}]]
    h.write(dir .. "/.nvim/commands.txt", "git status\n@Inspect :: echo {{file}} {{file}} {{tag}} > result\n")
    with_tui(dir, function(t)
      t:lua([[require("slop").setup({ ai = false, ui = { picker = "builtin" } })]])
      local function prompt()
        t:keys(":Slop command<CR>")
        assert(t:wait_screen(function(s)
          return s:find("@Inspect", 1, true) ~= nil
        end))
        t:keys("insp<CR>")
        assert(t:wait_screen(function(s)
          return s:find("Inspect / file:", 1, true) ~= nil
        end))
        t:keys(value .. "<CR>")
        assert(t:wait_screen(function(s)
          return s:find("Inspect / tag:", 1, true) ~= nil
        end))
      end
      prompt()
      t:keys("<Esc>:")
      assert(wait(2000, function()
        return t:lua("return vim.fn.getcmdtype()") == ":"
      end))
      assert.equal("", t:lua("return vim.fn.getcmdline()"))
      t:keys("<Esc>")
      prompt()
      t:keys("two words<CR>")
      local ok, screen = t:wait_screen(function(s)
        return s:find("Review :!", 1, true) and s:find(":!echo", 1, true)
      end)
      assert(ok, screen)
      assert.falsy(screen:find("Ex expands", 1, true))
      assert.is_nil(h.read(dir .. "/result"))
      local quoted = vim.fn.shellescape(value, true)
      assert.equal("!echo " .. quoted .. " " .. quoted .. " 'two words' > result", t:lua("return vim.fn.getcmdline()"))
      t:keys(".edited<CR>")
      assert(
        wait(3000, function()
          return h.read(dir .. "/result.edited") == value .. " " .. value .. " two words\n"
        end),
        t:screen()
      )
      assert.is_nil(h.read(dir .. "/result"))
    end)
  end)

  it("cloak masks secrets in closed folds and in diff-mode folds", function()
    local dir = h.tmpdir("tui-fold")
    local lines = {}
    for i = 1, 14 do
      lines[i] = ("KEY%02d=topsecret%02d"):format(i, i)
    end
    h.write(dir .. "/.env.a", table.concat(lines, "\n") .. "\n")
    lines[14] = "KEY14=CHANGED"
    h.write(dir .. "/.env.b", table.concat(lines, "\n") .. "\n")
    with_tui(dir, function(t)
      t:lua(SETUP .. [[; vim.cmd("edit .env.a")]])
      local ok, s = t:wait_screen(function(screen)
        return screen:find("KEY01=%*") ~= nil
      end)
      assert(ok, "no masks drawn:\n" .. s)
      t:keys("2Gzfjj")
      ok, s = t:wait_screen(function(screen)
        return not screen:find("KEY03=", 1, true) -- lines 2-4 are folded
      end)
      assert(ok, "no closed fold:\n" .. s)
      assert(not s:find("topsecret", 1, true), "secret visible in a closed fold:\n" .. s)
      t:keys("zE:diffsplit .env.b<CR>")
      ok, s = t:wait_screen(function(screen)
        -- both windows in diff mode: the unchanged lines 1-7 are one closed fold in each
        return count(screen, ".env.") >= 2 and not screen:find("KEY02=", 1, true)
      end)
      assert(ok, "no diff folds:\n" .. s)
      assert(not s:find("topsecret", 1, true), "secret visible in a diff fold:\n" .. s)
    end)
  end)

  for _, inccommand in ipairs({ "split", "nosplit" }) do
    it(("cloak keeps secrets hidden while a :substitute is typed ('inccommand' = %s)"):format(inccommand), function()
      local dir = h.tmpdir("tui-inccmd")
      h.write(dir .. "/.env", "# secrets\nAPI_KEY=sk-live-1234567890abcdef\nDB_PASSWORD=hunter2\n")
      with_tui(dir, function(t)
        t:lua(("vim.o.inccommand = %q; "):format(inccommand) .. SETUP .. [[; vim.cmd("edit .env")]])
        local ok, s = t:wait_screen(function(screen)
          return screen:find("API_KEY=%*") ~= nil
        end)
        assert(ok, "no masks drawn:\n" .. s)
        -- the live preview turns `KEY=value` into `KEY: value`, which the `=.+` rule no longer matches
        t:keys(":%s/=/: /")
        ok, s = t:wait_screen(function(screen)
          return screen:find(":%s/=/: /", 1, true) ~= nil
        end)
        assert(ok, "command line not shown:\n" .. s)
        vim.wait(300, function()
          return false
        end) -- time for a live preview to draw
        s = t:screen()
        assert(not s:find("1234567890abcdef", 1, true), "secret visible while typing :substitute:\n" .. s)
        assert(not s:find("hunter2", 1, true), "secret visible while typing :substitute:\n" .. s)
        t:keys("<Esc>")
      end)
    end)
  end

  it("progress window shows LSP progress whose fields are JSON null (vim.NIL) without errors", function()
    local dir = h.tmpdir("tui-progress")
    h.write(dir .. "/a.lua", "local a = 1\n")
    with_tui(dir, function(t)
      t:lua(SETUP .. [[; vim.cmd("edit a.lua")]])
      -- what 0.12's LSP client delivers for {"title": "Indexing", "message": null, "percentage": null}
      t:notify_lua([[
        local function fire(kind, value)
          value.kind = kind
          vim.api.nvim_exec_autocmds("LspProgress", {
            pattern = kind,
            data = { client_id = 4242, params = { token = "tui", value = value } },
          })
        end
        fire("begin", { title = "Indexing", message = vim.NIL, percentage = vim.NIL, cancellable = vim.NIL })
        fire("report", { title = vim.NIL, message = vim.NIL, percentage = 40 })
      ]])
      local ok, s = t:wait_screen(function(screen)
        return screen:find("Indexing", 1, true) ~= nil
      end)
      assert(ok, "progress item not shown:\n" .. s)
      t:assert_not_blocked()
      assert(not s:find("Error", 1, true) and not s:find("userdata", 1, true), "error on screen:\n" .. s)
      t:notify_lua([[
        vim.api.nvim_exec_autocmds("LspProgress", {
          pattern = "end",
          data = { client_id = 4242, params = { token = "tui", value = { kind = "end", message = vim.NIL } } },
        })
      ]])
      vim.wait(300, function()
        return false
      end)
      t:assert_not_blocked()
      s = t:screen()
      assert(not s:find("Error", 1, true) and not s:find("userdata", 1, true), "error on screen:\n" .. s)
    end)
  end)

  it("context headers are borderless floats without a statusline ('winborder', local 'statusline')", function()
    local dir = h.tmpdir("tui-context")
    local src = { "local M = {}", "", "function M.outer(a)", "  if a then", "    for i = 1, 10 do" }
    for i = 1, 40 do
      src[#src + 1] = ("      print('line %d', i)"):format(i)
    end
    vim.list_extend(src, { "    end", "  end", "end", "", "return M" })
    h.write(dir .. "/sample.lua", table.concat(src, "\n") .. "\n")
    with_tui(dir, function(t)
      t:lua([[vim.o.winborder = "rounded"; vim.o.number = true; ]] .. SETUP .. [[; vim.cmd("edit sample.lua")]])
      t:lua([[vim.wo.statusline = "%f LOCALSTL"]])
      t:keys("30Gzt5j")
      local ok, s = t:wait_screen(function(screen)
        return (screen:match("^[^\n]*") or ""):find("function M.outer(a)", 1, true) ~= nil
      end)
      assert(ok, "no context header at the top:\n" .. s)
      assert.truthy(s:find("if a then", 1, true) and s:find("for i = 1, 10 do", 1, true), "incomplete header:\n" .. s)
      for _, ch in ipairs({ "╭", "╮", "╰", "╯", "│" }) do
        assert(not s:find(ch, 1, true), "border drawn around the context float:\n" .. s)
      end
      assert.equal(1, count(s, "LOCALSTL"), "a statusline was drawn inside the context float:\n" .. s)
    end)
  end)
  it("complete: <M-w> without a suggestion is the unmapped ALT key (<Esc>w), no letter is typed", function()
    local dir = h.tmpdir("tui-alt")
    h.write(dir .. "/a.txt", "one two three\n")
    with_tui(dir, function(t)
      -- complete is on, but never asks a provider (`condition`): only its Insert-mode keys matter here
      t:lua([[
        require("slop").setup({
          complete = { condition = function() return false end },
          commit = false, edit = false, doc = false, rest = false,
        })
        vim.cmd("edit a.txt")
      ]])
      t:keys("i")
      assert(
        wait(5000, function()
          return t:lua([[return vim.fn.maparg("<M-w>", "i", false, true).callback ~= nil]])
        end),
        "the complete module did not map its keys on InsertEnter"
      )
      t:keys("<M-w>") -- fed back as a mapped (not typed) key, the chord inserted its bare letter
      assert(
        wait(3000, function()
          return t:lua("return vim.api.nvim_get_mode().mode") == "n"
        end),
        "<M-w> did not leave Insert mode:\n" .. t:screen()
      )
      assert.are.same({ "one two three" }, t:lua("return vim.api.nvim_buf_get_lines(0, 0, -1, false)"))
      assert.are.same({ 1, 4 }, t:lua("return vim.api.nvim_win_get_cursor(0)"))
    end)
  end)

  it("ghost text with above = true is drawn above the first buffer line (needs 'topfill')", function()
    local dir = h.tmpdir("tui-above")
    h.write(dir .. "/a.txt", "old subject\n" .. ("more\n"):rep(60))
    with_tui(dir, function(t)
      t:lua(SETUP .. [[; vim.cmd("edit a.txt")
        require("slop.core.ui.ghost").show(0, 0, 0, { "feat: new subject", "", "body" }, { above = true })]])
      local ok, s = t:wait_screen(function(screen)
        return screen:find("feat: new subject", 1, true) ~= nil
      end)
      assert(ok, "the virtual lines above line 1 are not drawn:\n" .. s)
      local rows = {}
      for i, l in ipairs(vim.split(s, "\n", { plain = true })) do
        rows[vim.trim(l)] = rows[vim.trim(l)] or i
      end
      -- each on a row of its own, in front of the (unchanged) buffer line
      assert(rows["feat: new subject"] and rows["body"] and rows["old subject"], "not on rows of their own:\n" .. s)
      assert(rows["feat: new subject"] < rows["body"] and rows["body"] < rows["old subject"], "wrong order:\n" .. s)
      -- scrolling resets 'topfill': back at the top the lines are drawn again
      t:keys("G")
      ok, s = t:wait_screen(function(screen)
        return screen:find("old subject", 1, true) == nil
      end)
      assert(ok, "did not scroll:\n" .. s)
      t:keys("gg")
      ok, s = t:wait_screen(function(screen)
        return screen:find("feat: new subject", 1, true) ~= nil
      end)
      assert(ok, "not drawn again after scrolling back to the top:\n" .. s)
    end)
  end)
end)
