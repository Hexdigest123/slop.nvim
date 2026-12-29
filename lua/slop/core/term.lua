--- Terminal jobs: spawn hidden, show/hide in a window (job + scrollback persist), send, kill, list.
--- OWNER: term. Used by the term module and any future task runner / agent-CLI terminal.
---
---   local term = require("slop.core.term")
---   local t = term.spawn({ cmd = { "lazygit" }, layout = "float", hidden = true })
---   t:toggle()                     -- show / hide (the job keeps running while hidden)
---   t:send({ "make test" })        -- bracketed paste for multi-line, <CR> appended
---
--- Design (research/12-term.md §4.3): one window "slot" per layout per tabpage; floats via core.ui.float
--- (always bordered); exit -> exit_code + User SlopTermExit; BufWipeout unregisters the terminal.
--- The buffer of a running job is never deleted here, only that of one that has exited (see kill()).
---@class slop.term
local M = {}

local api = vim.api

---@alias slop.term.Layout "float"|"split"|"vsplit"

---@class slop.term.Spec
---@field name? string                 display name (default: basename of cmd[1])
---@field cmd? string|string[]          default: 'shell' (with its arguments); a string with spaces runs through 'shell'
---@field cwd? string                   default: core.project.root()
---@field env? table<string, string>
---@field owner? string                 "term" | "task" | ...  (default "term")
---@field hidden? boolean               excluded from list()/last() by default
---@field layout? slop.term.Layout      default layout for show() (default "float")
---@field float? slop.float.Opts        float overrides (size, border, ...); title = true|string|false
---@field split? {size?: slop.float.Size}   rows of a split (default 0.3)
---@field vsplit? {size?: slop.float.Size}  columns of a vsplit (default 0.4)
---@field wo? table<string, any>        window-local options for every window showing it
---@field start_insert? boolean         enter terminal mode on first show (default true)
---@field persist_mode? boolean         restore the mode it was left in (default true)
---@field hide_on_leave? boolean        hide the float when focus leaves it (default false)
---@field close_on_exit? boolean|"success"  wipe buffer when the job exits (default true)
---@field interactive_shell? boolean    protect tabs from completion and wait for output on plain shells
---@field on_open? fun(term: slop.Term)     after the job started (buffer exists)
---@field on_exit? fun(term: slop.Term, code: integer)

---@class slop.term.ShowOpts
---@field layout? slop.term.Layout
---@field enter? boolean                focus the window (default true)
---@field insert? boolean               start insert (default: restore remembered mode)

---@class slop.term.SendOpts
---@field submit? boolean               append <CR> (default true)
---@field paste? boolean|"auto"         bracketed paste; "auto" (default) = multi-line or tabbed text
---@field dedent? boolean               strip common indent (default true)
---@field show? boolean                 show the terminal (without focusing it) after sending

---@class slop.Term
---@field id integer                    1..n, gap-filling
---@field name string
---@field owner string
---@field cmd string[]
---@field cwd string
---@field buf integer?                  terminal buffer (nil once wiped)
---@field win integer?                  window currently showing it (current tab), if any
---@field job integer?                  channel id
---@field layout slop.term.Layout
---@field hidden boolean
---@field exit_code integer?
---@field spec slop.term.Spec
---@field mode "t"|"n"                  remembered mode
---@field private _sizes table<string, integer>
---@field private _follow boolean       follow new output unless the user is reading earlier lines
---@field private _used integer
---@field private _job_cmd string|string[]  what jobstart() runs (`cmd` is for display)
---@field private _input table           paste negotiation and pending sends for this job only
local Term = {}

-- A single job can have a different window in each tab. Reading the current
-- view also handles external window closures and tab changes without a show().
function Term:__index(key)
  if key == "win" then
    return self:windows()[1]
  end
  return Term[key]
end

local terms = {} ---@type table<integer, slop.Term>
local slots = {} ---@type table<integer, table<string, integer>>  tabpage -> layout -> win
local dying = {} ---@type table<integer, integer>  job (stopped by kill()) -> its buffer, deleted when the job exited
local used_tick = 0

local function log()
  return require("slop.core.log").scope("term")
end

local function float()
  return require("slop.core.ui.float")
end

local function group()
  return api.nvim_create_augroup("slop.core.term", { clear = false })
end

---@param t slop.Term|integer|string|nil
---@return slop.Term?
local function resolve(t)
  if type(t) == "table" then
    return t
  end
  if t == nil then
    return nil
  end
  return M.get(t)
end

local function next_id()
  local i = 1
  while terms[i] do
    i = i + 1
  end
  return i
end

local function emit(t, event, extra)
  local data = { id = t.id, name = t.name, owner = t.owner }
  for k, v in pairs(extra or {}) do
    data[k] = v
  end
  require("slop.core.events").emit("term", event, data)
end

-- Windows / layouts ------------------------------------------------------------------------------

---@return table<string, integer>
local function tab_slots()
  local tab = api.nvim_get_current_tabpage()
  slots[tab] = slots[tab] or {}
  return slots[tab]
end

--- Windows showing this terminal. Toggling is local to a tab; stopping the job affects every tab.
---@param all_tabs? boolean
---@return integer[]
function Term:windows(all_tabs)
  local out = {}
  if not (self.buf and api.nvim_buf_is_valid(self.buf)) then
    return out
  end
  for _, win in ipairs(all_tabs and api.nvim_list_wins() or api.nvim_tabpage_list_wins(0)) do
    if api.nvim_win_get_buf(win) == self.buf then
      out[#out + 1] = win
    end
  end
  return out
end

--- Layout of a window showing this terminal ("float", "split", "vsplit", or "window" for other windows).
---@param win? integer  default: first window showing it
---@return slop.term.Layout|"window"|nil
function Term:layout_of(win)
  win = win == 0 and api.nvim_get_current_win() or win or self:windows()[1]
  if not (win and api.nvim_win_is_valid(win)) then
    return nil
  end
  if float().is_float(win) then
    return "float"
  end
  for layout, w in pairs(slots[api.nvim_win_get_tabpage(win)] or {}) do
    if w == win then
      return layout
    end
  end
  return "window"
end

---@return boolean
function Term:is_visible()
  return #self:windows() > 0
end

---@return boolean
function Term:is_running()
  return self.job ~= nil and self.exit_code == nil and vim.fn.jobwait({ self.job }, 0)[1] == -1
end

local function set_wo(win, opts)
  for k, v in pairs(opts) do
    pcall(api.nvim_set_option_value, k, v, { win = win, scope = "local" })
  end
end

local function title_of(t)
  local title = (t.spec.float or {}).title
  if title == false then
    return nil
  end
  if type(title) == "string" or type(title) == "table" then
    return title
  end
  return t.name
end

local function remember_mode(t)
  local m = api.nvim_get_mode().mode
  t.mode = m:sub(1, 1) == "t" and "t" or "n"
end

local function remember_scroll(t, win)
  t._follow = api.nvim_win_get_cursor(win)[1] >= api.nvim_buf_line_count(t.buf)
end

--- Only non-float window of the tab?
local function is_last_window(win)
  local n = 0
  for _, w in ipairs(api.nvim_tabpage_list_wins(api.nvim_win_get_tabpage(win))) do
    if not float().is_float(w) then
      n = n + 1
    end
  end
  return n <= 1 and not float().is_float(win)
end

--- A buffer to put in a last window instead of closing it.
local function fallback_buf(win)
  local function editable(b)
    return b > 0
      and api.nvim_buf_is_loaded(b)
      and vim.bo[b].buflisted
      and vim.bo[b].buftype == ""
      and vim.bo[b].modifiable
  end
  local alt = api.nvim_win_call(win, function()
    return vim.fn.bufnr("#")
  end)
  if editable(alt) then
    return alt
  end
  for _, b in ipairs(api.nvim_list_bufs()) do
    if editable(b) then
      return b
    end
  end
  return api.nvim_create_buf(true, false)
end

local insert_pending ---@type slop.Term?  its show() ran startinsert, which takes effect when the main loop runs again

--- Is `mode` an Insert / Terminal mode the user is in (or returns to after i_CTRL-O: "niI")?
---@param mode string
---@return boolean
local function user_insert(mode)
  return mode:find("^[iRt]") ~= nil or mode:find("^ni") ~= nil
end

--- The terminal's window goes away (hidden, killed, closed, left) before the startinsert of show() took effect:
--- cancel it, or the window that is current then (a normal buffer) would start Insert mode.
---@param t slop.Term
local function cancel_insert(t)
  if insert_pending ~= t then
    return
  end
  insert_pending = nil
  if not user_insert(api.nvim_get_mode().mode) then
    vim.cmd.stopinsert()
  end
end

--- A window that showed a terminal stays open for another buffer (the last window of its tab): take back the
--- options that belong to the terminal. They stay with the window otherwise, and with 'winfixbuf' no other
--- buffer could be edited in the only window left.
---@param win integer
local function release_window(win)
  vim.w[win].slop_term_origin = nil
  for _, name in ipairs({ "winfixbuf", "winfixheight", "winfixwidth" }) do
    pcall(api.nvim_set_option_value, name, false, { win = win, scope = "local" })
  end
end

---@param t slop.Term
---@param win integer
local function close_window(t, win)
  if not api.nvim_win_is_valid(win) or api.nvim_win_get_buf(win) ~= t.buf then
    return
  end
  remember_scroll(t, win)
  cancel_insert(t)
  local layout = t:layout_of(win)
  if layout == "split" then
    t._sizes.split = api.nvim_win_get_height(win)
  elseif layout == "vsplit" then
    t._sizes.vsplit = api.nvim_win_get_width(win)
  end
  if is_last_window(win) then
    release_window(win)
    api.nvim_win_set_buf(win, fallback_buf(win))
    return
  end
  pcall(api.nvim_win_close, win, true)
end

local function close_windows(t, all_tabs)
  local wins = t:windows(all_tabs)
  local was_current = vim.tbl_contains(wins, api.nvim_get_current_win())
  local origin = was_current and vim.w.slop_term_origin
  if was_current then
    remember_mode(t)
  end
  for _, win in ipairs(wins) do
    close_window(t, win)
  end
  if
    origin
    and api.nvim_win_is_valid(origin)
    and api.nvim_win_get_tabpage(origin) == api.nvim_get_current_tabpage()
  then
    api.nvim_set_current_win(origin)
  end
  return was_current
end

local function enter_mode(t, insert)
  if insert == nil then
    if t.spec.persist_mode ~= false then
      insert = t.mode == "t"
    else
      insert = t.spec.start_insert ~= false
    end
  end
  if insert and t:is_running() then
    vim.cmd.startinsert()
    insert_pending = t -- until TermEnter, see cancel_insert()
  else
    insert_pending = nil
    vim.cmd.stopinsert()
  end
end

-- Lifecycle --------------------------------------------------------------------------------------

---@param t slop.Term
local function unregister(t)
  if terms[t.id] == t then
    terms[t.id] = nil
  end
end

--- The job of `t` exited and its buffer is kept (`close_on_exit`): leave Terminal mode. In that mode Neovim
--- wipes the buffer of an exited job on the next key press, and the user was typing into it.
---@param t slop.Term
---@param buf integer
local function keep_readable(t, buf)
  if t.buf == buf and api.nvim_get_current_buf() == buf and api.nvim_get_mode().mode:sub(1, 1) == "t" then
    vim.cmd.stopinsert()
  end
end

---@param t slop.Term
---@param code integer
local function on_exit(t, code)
  local buf, job = t.buf, t.job
  t.exit_code = code
  emit(t, "Exit", { code = code })
  if t.spec.on_exit then
    local ok, err = pcall(t.spec.on_exit, t, code)
    if not ok then
      log().error("on_exit: %s", err)
    end
  end
  local coe = t.spec.close_on_exit
  if coe == nil then
    coe = true
  end
  if t.job ~= job then
    -- started again by on_exit / an Exit handler (kill() + show()): the new run stays, only the old buffer goes
    if coe == true or (coe == "success" and code == 0) then
      if buf and buf ~= t.buf and api.nvim_buf_is_valid(buf) then
        pcall(api.nvim_buf_delete, buf, { force = true })
      end
    end
    return
  end
  if coe == true or (coe == "success" and code == 0) then
    close_windows(t, true)
    unregister(t)
    if buf and api.nvim_buf_is_valid(buf) then
      pcall(api.nvim_buf_delete, buf, { force = true })
    end
  elseif buf then
    keep_readable(t, buf) -- (the TermClose autocmd did that already, unless autocmds were off)
  end
end

--- argv to start: Neovim's default `nvim.terminal` TermClose handler deletes a terminal whose argv (argv[0] resolved
--- to a full path) equals 'shell' when it exits with 0. That can close an entire tab before on_exit() can restore
--- its last window. Use an equivalent path ("/bin/./zsh") so slop handles its own exits, even for close_on_exit=true.
---@param t slop.Term
---@return string|string[]
local function job_argv(t)
  local cmd = t._job_cmd
  if type(cmd) ~= "table" or not cmd[1] then
    return cmd
  end
  local exe = vim.fn.exepath(cmd[1])
  if exe == "" then
    return cmd
  end
  local argv = { exe }
  vim.list_extend(argv, cmd, 2)
  if table.concat(argv, " ") ~= vim.o.shell then
    return cmd
  end
  argv[1] = vim.fs.joinpath(vim.fs.dirname(exe), ".", vim.fs.basename(exe))
  return argv
end

--- Discard sends waiting for a prompt. A restart gets a separate tracker even if the same Term is reused.
function M.cancel_pending(t)
  local pending = t._input.pending
  t._input.pending = nil
  if pending and not pending.timer:is_closing() then
    pending.timer:close()
  end
end

-- A PTY exists before its line editor is ready. Observe the program setting/resetting DEC private mode
-- 2004; a single control sequence can span stdout callbacks. Neovim still does the actual paste.
local function watch_paste(input)
  local tail = ""
  return function(_, data)
    local text = tail .. table.concat(data, "\n")
    tail = text:sub(-7)
    input.output = true
    for mode in text:gmatch("\27%[%?2004([hl])") do
      input.seen = true
      input.ready = mode == "h"
    end
    if input.ready and input.pending then
      vim.schedule(input.pending.flush)
    end
  end
end

---@param t slop.Term
---@return boolean ok, string? err
local function start(t)
  local buf = api.nvim_create_buf(false, true)
  local job_cmd = job_argv(t)
  local input = {}
  local mode = api.nvim_get_mode().mode
  if terms[t.id] and terms[t.id] ~= t then
    t.id = next_id() -- restart of an unregistered terminal whose id was taken meanwhile
  end
  local ok, job = pcall(api.nvim_buf_call, buf, function()
    return vim.fn.jobstart(job_cmd, {
      term = true,
      cwd = t.cwd,
      env = t.spec.env,
      on_stdout = watch_paste(input),
      on_exit = function(job_id, code)
        input.ended = true
        vim.schedule(function()
          local dead = dying[job_id] -- stopped by kill(): its buffer can go now
          dying[job_id] = nil
          if dead and api.nvim_buf_is_valid(dead) then
            pcall(api.nvim_buf_delete, dead, { force = true })
          end
          if t.job == job_id then -- ignore the exit of a previous run (kill() + show())
            M.cancel_pending(t)
            on_exit(t, code)
          end
        end)
      end,
    })
  end)
  -- cancel a `startinsert` queued by the user's TermOpen autocmds (hidden spawn), unless we were in Insert /
  -- Terminal mode already, will return to Insert mode (i_CTRL-O: "niI"), or the current window is a terminal whose
  -- show() asked for Terminal mode in this same tick (that startinsert must stay)
  local shown = insert_pending ~= nil and insert_pending.buf == api.nvim_get_current_buf()
  if not user_insert(mode) and not shown then
    vim.cmd.stopinsert()
  end
  if not ok or type(job) ~= "number" or job <= 0 then
    pcall(api.nvim_buf_delete, buf, { force = true })
    local err = tostring(ok and ("jobstart returned " .. tostring(job)) or job)
    -- the error comes through nvim_buf_call: keep the message, drop the Lua traceback / prefixes
    return false, (err:gsub("\nstack traceback:.*$", ""):gsub("^Lua: ", ""):gsub("^Vim:", ""))
  end
  t.buf, t.job, t.exit_code, t._input = buf, job, nil, input
  t._follow = true
  vim.bo[buf].bufhidden = "hide"
  vim.bo[buf].buflisted = false
  vim.b[buf].slop_term = t.id
  pcall(function()
    vim.bo[buf].filetype = "slopterm"
  end)
  local grp = group()
  api.nvim_create_autocmd("BufWipeout", {
    group = grp,
    buffer = buf,
    once = true,
    desc = "slop: unregister terminal",
    callback = function()
      -- (not for the buffer of an earlier run that kill() left to be deleted: `t` may be running again)
      if t.buf == buf then
        cancel_insert(t)
        M.cancel_pending(t)
        t.buf = nil
        unregister(t)
      end
    end,
  })
  api.nvim_create_autocmd("BufUnload", {
    group = grp,
    buffer = buf,
    desc = "slop: give the terminal's windows back",
    callback = function()
      -- The buffer goes away under its windows (e.g. `:bd!` / `:bw!`). The last window gets another buffer.
      for _, win in ipairs(vim.fn.win_findbuf(buf)) do
        release_window(win)
      end
    end,
  })
  api.nvim_create_autocmd("TermClose", {
    group = grp,
    buffer = buf,
    desc = "slop: a kept terminal leaves Terminal mode",
    callback = function()
      input.ended = true
      local coe = t.spec.close_on_exit
      -- (right now, not in on_exit(), which runs a tick later: a key typed in between would wipe the buffer)
      if t.buf == buf and (coe == false or (coe == "success" and vim.v.event.status ~= 0)) then
        keep_readable(t, buf)
      end
    end,
  })
  api.nvim_create_autocmd("TermEnter", {
    group = grp,
    buffer = buf,
    desc = "slop: show()'s startinsert took effect",
    callback = function()
      if insert_pending == t then
        insert_pending = nil
      end
      if input.ended or (t.buf == buf and t.exit_code ~= nil) then
        -- a kept terminal whose job exited stays in Normal mode: the first key typed in Terminal mode wipes it
        vim.cmd.stopinsert()
      end
    end,
  })
  api.nvim_create_autocmd("WinLeave", {
    group = grp,
    buffer = buf,
    desc = "slop: terminal mode / hide on leave",
    callback = function()
      local win = api.nvim_get_current_win()
      cancel_insert(t) -- left (closed, or focus moved) in the tick show() ran in
      remember_mode(t)
      if t.buf == buf then
        remember_scroll(t, win)
      end
      if t.spec.hide_on_leave and float().is_float(win) then
        vim.schedule(function()
          if api.nvim_win_is_valid(win) and api.nvim_get_current_win() ~= win and api.nvim_win_get_buf(win) == buf then
            pcall(api.nvim_win_close, win, true)
          end
        end)
      end
    end,
  })
  return true
end

--- 'shell' as an argv: it may carry arguments (":h 'shell'": "csh -f") or be a path with spaces (maybe quoted).
---@return string[]
local function shell_argv()
  local sh = vim.trim(vim.o.shell)
  if vim.fn.executable(sh) == 1 then
    return { sh }
  end
  local quoted, rest = sh:match('^"([^"]+)"%s*(.*)$')
  local argv = vim.split(quoted and rest or sh, "%s+", { trimempty = true })
  if quoted then
    table.insert(argv, 1, quoted)
  end
  return argv
end

--- A job of `t` started (spawn(), or a restart by show()/send() after the buffer was wiped or killed): fire Open and
--- run `spec.on_open`, which sets up the new buffer (e.g. the term module's buffer-local keymaps).
---@param t slop.Term
local function opened(t)
  emit(t, "Open")
  if t.spec.on_open then
    local ok, e = pcall(t.spec.on_open, t)
    if not ok then
      log().error("on_open: %s", e)
    end
  end
end

--- Spawn a terminal job in a hidden buffer (not shown).
---@param spec? slop.term.Spec
---@return slop.Term? term, string? err   nil + error message when the command cannot be started
function M.spawn(spec)
  spec = spec or {}
  local cmd = spec.cmd or shell_argv()
  local job_cmd ---@type string|string[]
  if type(cmd) == "string" then
    if cmd:find("%s") then
      job_cmd = cmd
      cmd = { vim.o.shell, vim.o.shellcmdflag, cmd }
    else
      cmd = { cmd }
      job_cmd = cmd
    end
  else
    cmd = vim.list_extend({}, cmd)
    job_cmd = cmd
  end
  local cwd = spec.cwd or require("slop.core.project").root()
  if vim.fn.isdirectory(cwd) == 0 then
    cwd = vim.fn.getcwd()
  end
  local id = next_id()
  local t = setmetatable({
    id = id,
    name = spec.name or vim.fs.basename(cmd[1]),
    owner = spec.owner or "term",
    cmd = cmd,
    cwd = cwd,
    layout = spec.layout or "float",
    hidden = spec.hidden == true,
    spec = spec,
    mode = spec.start_insert == false and "n" or "t",
    _job_cmd = job_cmd,
    _sizes = {},
    _used = 0,
  }, Term) --[[@as slop.Term]]
  local ok, err = start(t)
  if not ok then
    log().error("cannot start %s: %s", table.concat(cmd, " "), err)
    return nil, err
  end
  terms[t.id] = t
  opened(t)
  return t
end

local float_winhl ---@type string?  core.ui.float's default 'winhighlight' (seen on a float opened without one)

--- Float options of a terminal (core.ui.float.open()).
---@param t slop.Term
---@param enter boolean
---@return slop.float.Opts
local function float_opts(t, enter)
  local fo = vim.tbl_extend("force", {}, t.spec.float or {})
  fo.buf, fo.enter, fo.title = t.buf, enter, title_of(t)
  fo.close_keys, fo.close_on_leave, fo.on_close = nil, nil, nil
  fo.wo = vim.tbl_extend("force", { winfixbuf = true }, t.spec.wo or {}, fo.wo or {})
  return fo
end

--- Window-local options of a split / vsplit showing a terminal.
---@param t slop.Term
---@param layout slop.term.Layout
---@return table<string, any>
local function split_wo(t, layout)
  return vim.tbl_extend("force", {
    number = false,
    relativenumber = false,
    signcolumn = "no",
    foldcolumn = "0",
    spell = false,
    winfixheight = layout == "split",
    winfixwidth = layout == "vsplit",
    winfixbuf = true,
  }, t.spec.wo or {})
end

---@param t slop.Term
---@param layout slop.term.Layout
---@param enter boolean
---@return integer win
local function open_window(t, layout, enter)
  local sl = tab_slots()
  local win = sl[layout]
  if win and api.nvim_win_is_valid(win) and vim.b[api.nvim_win_get_buf(win)].slop_term then
    -- occupied slot: swap the buffer. Switching buffers resets the window-local options, so everything a new window
    -- gets is applied again for THIS terminal (its wo, float size / border / title)
    local previous = M.from_buf(api.nvim_win_get_buf(win))
    if previous then
      remember_scroll(previous, win)
    end
    if previous and win == api.nvim_get_current_win() then
      cancel_insert(previous)
      remember_mode(previous)
    end
    api.nvim_set_option_value("winfixbuf", false, { win = win, scope = "local" })
    api.nvim_win_set_buf(win, t.buf)
    if layout == "float" then
      local fo = float_opts(t, enter)
      local h = float().get(win)
      if h then
        h.buf = t.buf
        h.opts = fo -- the previous terminal's float options must not stick (also on VimResized)
        h:update()
      end
      set_wo(win, vim.tbl_extend("force", { winhighlight = float_winhl }, fo.wo))
    else
      set_wo(win, split_wo(t, layout))
    end
    if enter then
      api.nvim_set_current_win(win)
    end
    return win
  end
  if layout == "float" then
    local fo = float_opts(t, enter)
    win = float().open(fo).win
    if fo.wo.winhighlight == nil then
      float_winhl = api.nvim_get_option_value("winhighlight", { win = win })
    end
  else
    local o = t.spec[layout] or {}
    local cfg = { win = -1 }
    if layout == "split" then
      cfg.split = "below"
      cfg.height = math.max(1, t._sizes.split or float().resolve_size(o.size or 0.3, vim.o.lines))
    else
      cfg.split = "right"
      cfg.width = math.max(1, t._sizes.vsplit or float().resolve_size(o.size or 0.4, vim.o.columns))
    end
    win = api.nvim_open_win(t.buf, enter, cfg)
    set_wo(win, split_wo(t, layout))
  end
  sl[layout] = win
  return win
end

--- Show a terminal in a float/split/vsplit. Showing it in another layout than the visible one moves it.
---@param term slop.Term|integer|string  object, id or name
---@param opts? slop.term.ShowOpts
---@return slop.Term?
function M.show(term, opts)
  local t = resolve(term)
  if not t then
    log().warn("no terminal %s", tostring(term))
    return nil
  end
  if not (t.buf and api.nvim_buf_is_valid(t.buf)) then
    local ok, err = start(t)
    if not ok then
      log().error("cannot start %s: %s", table.concat(t.cmd, " "), err)
      return nil
    end
    terms[t.id] = t
    opened(t)
  end
  opts = opts or {}
  local layout = opts.layout or t.layout
  local enter = opts.enter ~= false
  used_tick = used_tick + 1
  t._used = used_tick
  t.layout = layout

  local cur = api.nvim_get_current_win()
  local here = M.from_buf(api.nvim_win_get_buf(cur))
  -- A job may be visible in several tabs. Keep the origin with its window,
  -- carrying it across session and layout changes in the current tab.
  local origin = cur
  if here then
    origin = vim.w[cur].slop_term_origin
  end
  local win
  for _, w in ipairs(t:windows()) do
    if t:layout_of(w) == layout then
      win = w
    else
      close_window(t, w) -- move to the requested layout
    end
  end
  if win then
    if enter then
      api.nvim_set_current_win(win)
    end
  else
    local ok, res = pcall(open_window, t, layout, enter)
    if not ok then
      -- e.g. "E36: Not enough room" for a split: that message, not a Lua error with a source position
      log().error("cannot show %s: %s", t.name, (tostring(res):gsub("^[^\n]-:%d+: ", ""):gsub("^Vim:", "")))
      return nil
    end
    win = res
    -- Leave Neovim's restored reading position alone on a plain toggle.
    -- A new job or a send to a hidden job needs a cursor on the last row.
    if t._follow then
      api.nvim_win_set_cursor(win, { api.nvim_buf_line_count(t.buf), 0 })
    end
  end
  vim.w[win].slop_term_origin = origin
  if enter then
    enter_mode(t, opts.insert)
  end
  return t
end

--- Hide the terminal (job and scrollback persist).
---@param term slop.Term|integer|string
---@param all_tabs? boolean  default: current tab only
function M.hide(term, all_tabs)
  local t = resolve(term)
  if not t then
    return
  end
  if close_windows(t, all_tabs) then
    vim.cmd.stopinsert()
  end
end

--- Show when hidden, hide when visible; with `opts.layout`, a terminal visible in another layout is moved.
---@param term slop.Term|integer|string
---@param opts? slop.term.ShowOpts
---@return slop.Term?
function M.toggle(term, opts)
  local t = resolve(term)
  if not t then
    return nil
  end
  local wins = t:windows()
  if #wins == 0 then
    return M.show(t, opts)
  end
  local layout = opts and opts.layout
  if layout then
    local in_layout = false
    for _, w in ipairs(wins) do
      if t:layout_of(w) == layout then
        in_layout = true
      end
    end
    if not in_layout then
      return M.show(t, opts)
    end
  end
  M.hide(t)
  return t
end

--- Focus the terminal's window (showing it first when hidden).
---@param term slop.Term|integer|string
function M.focus(term)
  local t = resolve(term)
  if not t then
    return
  end
  local win = t:windows()[1]
  if win then
    api.nvim_set_current_win(win)
    enter_mode(t)
  else
    M.show(t)
  end
end

--- Strip the common leading indent (blank lines ignored).
---@param lines string[]
---@return string[]
function M.dedent(lines)
  local min
  for _, l in ipairs(lines) do
    if l:find("%S") then
      local n = #l:match("^%s*")
      min = min and math.min(min, n) or n
    end
  end
  if not min or min == 0 then
    return lines
  end
  local out = {}
  for i, l in ipairs(lines) do
    out[i] = l:sub(min + 1)
  end
  return out
end

--- Lines to send for `data` (trailing blank lines dropped, CR stripped, dedented) and whether to paste them.
---@param data string|string[]
---@param opts slop.term.SendOpts
---@return string[] lines, boolean paste, boolean sensitive
local function prepare(data, opts)
  local lines = type(data) == "string" and vim.split(data, "\n", { plain = true }) or vim.list_extend({}, data)
  while #lines > 1 and lines[#lines] == "" do
    lines[#lines] = nil
  end
  for i, l in ipairs(lines) do
    lines[i] = l:gsub("\r$", "")
  end
  if opts.dedent ~= false then
    lines = M.dedent(lines)
  end
  local paste = opts.paste
  if paste == nil then
    paste = "auto"
  end
  local sensitive = #lines > 1 or (lines[1] or ""):find("[\t\r\n]") ~= nil
  return lines, paste == true or (paste == "auto" and sensitive), sensitive
end

--- Bytes of `data` for a program that enabled bracketed paste (pure; exposed for tests). send() pastes through
--- Neovim's terminal instead, which adds the ESC[200~ / ESC[201~ markers only when the program asked for them.
---@param data string|string[]
---@param opts? slop.term.SendOpts
---@return string
function M.encode(data, opts)
  opts = opts or {}
  local lines, paste = prepare(data, opts)
  local text = table.concat(lines, "\r")
  if paste then
    text = "\27[200~" .. text .. "\27[201~"
  end
  if opts.submit ~= false then
    text = text .. "\r"
  end
  return text
end

--- Paste `lines` into the terminal buffer: Neovim's terminal paste, which wraps them in ESC[200~ / ESC[201~ only
--- when the program enabled bracketed paste (other programs would get the escape sequences as input).
--- Without 'termpastefilter': it can remove TAB (e.g. by default on 0.12) from tab-indented code or a string.
---@param buf integer
---@param lines string[]
---@return boolean pasted
local function paste(buf, lines)
  local filter = vim.o.termpastefilter
  local function set(value) -- (no OptionSet for it)
    pcall(api.nvim_cmd, { cmd = "set", args = { "termpastefilter=" .. value }, mods = { noautocmd = true } }, {})
  end
  if filter ~= "" then
    set("")
  end
  local ok = pcall(api.nvim_buf_call, buf, function()
    api.nvim_put(lines, "c", false, false)
  end)
  if filter ~= "" then
    set(filter)
  end
  return ok
end

local function refuse(reason)
  log().notify("input not sent: " .. reason, vim.log.levels.WARN)
  return false
end

local function write(t, request)
  local input, lines = t._input, request.lines
  local bytes = request.submit and "\r" or ""
  if request.paste then
    if not input.ready then
      -- A REPL can use plain input even when its parent shell used bracketed paste.
      -- Never send an unsubmitted block as keystrokes. Tabs can trigger shell completion.
      local shell = t.spec.interactive_shell or t.spec.cmd == nil
      if not request.submit or (shell and not input.output) then
        return refuse("terminal has not enabled bracketed paste")
      end
      if shell then
        for _, line in ipairs(lines) do
          if line:find("\t", 1, true) then
            return refuse("pasting tabs requires bracketed paste in this shell")
          end
        end
      end
    end
    if not paste(t.buf, lines) then
      return refuse("terminal paste failed")
    end
  else
    bytes = table.concat(lines, "\r") .. bytes
  end
  if bytes ~= "" and not pcall(api.nvim_chan_send, t.job, bytes) then
    return refuse("terminal channel closed")
  end
  return true
end

-- Keep later sends behind a cold paste, including a separate <CR>. Never block the editor waiting for
-- a shell's startup files. A plain program pays the grace period once, until it negotiates paste.
local function deliver(t, request)
  local input = t._input
  if input.pending then
    table.insert(input.pending, request)
    return true
  end
  if not request.paste or input.ready or (input.plain and not input.seen) then
    return write(t, request)
  end
  local pending = { request }
  input.pending = pending
  local function flush(timeout)
    if t._input ~= input or input.pending ~= pending or (not input.ready and not timeout) then
      return
    end
    M.cancel_pending(t)
    if input.ended or not t.buf or not t:is_running() or t._input ~= input then
      return
    end
    input.plain = not input.seen
    for _, queued in ipairs(pending) do
      if not write(t, queued) then
        break -- e.g. do not submit an unrelated line after refusing a paste
      end
    end
  end
  pending.flush = flush
  pending.timer = vim.defer_fn(function()
    flush(true)
  end, 750)
  return true
end

--- Send text to the job, waiting for bracketed paste asynchronously when necessary.
---@param term slop.Term|integer|string
---@param data string|string[]
---@param opts? slop.term.SendOpts
---@return boolean accepted
function M.send(term, data, opts)
  local t = resolve(term)
  if not t then
    log().warn("no terminal %s", tostring(term))
    return false
  end
  opts = opts or {}
  if not (t.buf and api.nvim_buf_is_valid(t.buf)) then
    if not start(t) then
      return false
    end
    terms[t.id] = t
    opened(t)
  end
  if not t:is_running() then
    log().warn("terminal %s has exited", t.name)
    return false
  end
  local lines, as_paste, sensitive = prepare(data, opts)
  if opts.submit == false and sensitive and not as_paste then
    return refuse("unsubmitted multiline or tabbed input requires paste")
  end
  if as_paste then
    for _, line in ipairs(lines) do
      if line:find("\27[201~", 1, true) then
        return refuse("text contains a bracketed paste terminator")
      end
    end
  end
  if not deliver(t, { lines = lines, paste = as_paste, submit = opts.submit ~= false }) then
    return false
  end
  t._follow = true
  if opts.show and not t:is_visible() then
    M.show(t, { enter = false })
  end
  for _, win in ipairs(t:windows()) do
    pcall(api.nvim_win_set_cursor, win, { api.nvim_buf_line_count(t.buf), 0 })
  end
  return true
end

--- Stop the job, close its windows and wipe its buffer. The buffer of a job that is still running is wiped when
--- the job has exited (a moment later): Neovim 0.12 hangs for good, at 100% CPU, when a terminal buffer is deleted
--- while a write to its job is pending (text that was just sent, a reply of the terminal emulator to the program)
--- and events are processed before the main loop is reached again (vim.wait(), jobwait(), `:sleep`), also right
--- after jobstop().
---@param term slop.Term|integer|string
function M.kill(term)
  local t = resolve(term)
  if not t then
    return
  end
  cancel_insert(t) -- also when its windows were already gone
  M.cancel_pending(t)
  close_windows(t, true)
  unregister(t)
  local buf, job = t.buf, t.job
  t.buf = nil
  local running = job ~= nil and t.exit_code == nil and vim.fn.jobwait({ job }, 0)[1] == -1
  if buf and api.nvim_buf_is_valid(buf) then
    if running then
      vim.b[buf].slop_term = nil -- (no terminal of ours any more while it waits to be deleted)
      dying[job] = buf
    else
      pcall(api.nvim_buf_delete, buf, { force = true })
    end
  end
  if running then
    pcall(vim.fn.jobstop, job)
  end
end

---@param target integer|string  id or name
---@return slop.Term?
function M.get(target)
  if type(target) == "number" then
    return terms[target]
  end
  for _, t in ipairs(M.list({ hidden = true })) do
    if t.name == target then
      return t
    end
  end
  return nil
end

--- Registered terminals, sorted by id.
---@param opts? {hidden?: boolean, owner?: string}  include hidden terminals / filter by owner
---@return slop.Term[]
function M.list(opts)
  opts = opts or {}
  local out = {}
  for _, t in pairs(terms) do
    if (opts.hidden or not t.hidden) and (not opts.owner or t.owner == opts.owner) then
      out[#out + 1] = t
    end
  end
  table.sort(out, function(a, b)
    return a.id < b.id
  end)
  return out
end

--- Most recently shown non-hidden terminal (else the lowest id).
---@return slop.Term?
function M.last()
  local best
  for _, t in ipairs(M.list()) do
    if not best or t._used > best._used then
      best = t
    end
  end
  return best
end

--- Terminal object of a buffer (vim.b.slop_term), if any.
---@param buf? integer
---@return slop.Term?
function M.from_buf(buf)
  local id = vim.b[buf or 0].slop_term
  return id and terms[id] or nil
end

function Term:show(opts)
  return M.show(self, opts)
end
function Term:hide()
  return M.hide(self)
end
function Term:toggle(opts)
  return M.toggle(self, opts)
end
function Term:focus()
  return M.focus(self)
end
function Term:send(data, opts)
  return M.send(self, data, opts)
end
function Term:kill()
  return M.kill(self)
end

return M
