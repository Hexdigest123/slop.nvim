--- term module behaviour: named shell sessions per project (float by default, split/vsplit on demand).
--- Required lazily by modules/term/init.lua. The terminal primitive lives in core/term.lua.
---@class slop.term.actions
local M = {}

local api = vim.api

M.layouts = { "float", "split", "vsplit" }

-- Core owns the job lifetime. Keep its identity, never just a recyclable id or a shell name.
local sessions = setmetatable({}, { __mode = "k" }) ---@type table<slop.Term, {root: string, name?: string}>
local selected = {} ---@type table<string, string>  project root -> session name
local picker ---@type {handle?: slop.picker.Handle}?

local function cfg()
  return require("slop.config").get("term")
end

local function core()
  return require("slop.core.term")
end

local function log()
  return require("slop.core.log").scope("term")
end

---@param layout any
---@return boolean
function M.valid_layout(layout)
  return vim.tbl_contains(M.layouts, layout)
end

--- Shell argv from config (string = 'shell'-style "prog args", list, or function).
---@param shell string|string[]|fun(): string|string[]
---@return string[]
function M.shell_cmd(shell)
  if type(shell) == "function" then
    shell = shell()
  end
  if type(shell) == "string" then
    shell = vim.trim(shell ~= "" and shell or vim.o.shell)
    -- like core.term's default 'shell': a program path may contain spaces (maybe quoted), else "prog args"
    if vim.fn.executable(shell) == 1 then
      return { shell }
    end
    local quoted, rest = shell:match('^"([^"]+)"%s*(.*)$')
    local argv = vim.split(quoted and rest or shell, "%s+", { trimempty = true })
    if quoted then
      table.insert(argv, 1, quoted)
    end
    return argv
  end
  return vim.list_extend({}, shell or { vim.o.shell })
end

--- Working directory from config.
---@param cwd string|fun(): string
---@param root? string
---@return string
function M.resolve_cwd(cwd, root)
  local computed = type(cwd) == "function"
  if computed then
    cwd = cwd()
  end
  if cwd == nil or cwd == "root" then
    return root or require("slop.core.project").root()
  elseif cwd == "cwd" then
    return vim.fn.getcwd()
  end
  if computed then
    -- What a function returns is a directory (say, the one of the current file), not a pattern: `[id]`, `$slug`
    -- and backticks in its name are just characters. vim.fn.expand() would glob them, expand them and even run
    -- what is between backticks. (`$HOME/x` still works, when there is no directory of that very name.)
    local dir = vim.fs.normalize(cwd, { expand_env = false })
    return vim.fn.isdirectory(dir) == 1 and dir or vim.fs.normalize(cwd)
  end
  return vim.fs.normalize(vim.fn.expand(cwd))
end

local function bind(t)
  local key = cfg().keymaps.normal_mode
  if key and api.nvim_buf_call(t.buf, function()
    return vim.fn.maparg(key, "t") == ""
  end) then
    require("slop.core.keymaps").apply_buf("term", t.buf)
  end
end

local function unbind(buf)
  local maps = buf and api.nvim_buf_get_keymap(buf, "t") or api.nvim_get_keymap("t")
  for _, map in ipairs(maps) do
    if map.desc == "slop: terminal normal mode" and vim.keycode(map.rhs or "") == vim.keycode("<C-\\><C-n>") then
      pcall(vim.keymap.del, "t", map.lhs, { buf = buf })
    end
  end
end

local function live(t)
  return core().get(t.id) == t and t.buf and api.nvim_buf_is_loaded(t.buf)
end

local function find(root, name)
  for t, session in pairs(sessions) do
    if session.root == root and session.name == name and live(t) then
      return t
    end
  end
end

---@param c table term config
---@param root string
---@param name string
---@return slop.term.Spec
function M.term_spec(c, root, name)
  local f = c.float or {}
  local wo = {
    winhighlight = "Normal:SlopTermNormal,NormalFloat:SlopTermNormal,FloatBorder:SlopTermBorder,"
      .. "FloatTitle:SlopTermTitle",
  }
  if (f.winblend or 0) > 0 then
    wo.winblend = f.winblend
  end
  return {
    cmd = M.shell_cmd(c.shell),
    cwd = M.resolve_cwd(c.cwd, root),
    name = name ~= "default" and name or nil,
    owner = "term",
    interactive_shell = true,
    layout = c.layout,
    float = {
      width = f.width,
      height = f.height,
      min_width = f.min_width,
      min_height = f.min_height,
      title = f.title,
      title_pos = f.title_pos,
      border = f.border or nil,
    },
    split = c.split,
    vsplit = c.vsplit,
    wo = wo,
    start_insert = c.start_insert,
    persist_mode = c.persist_mode,
    hide_on_leave = c.hide_on_leave,
    close_on_exit = c.close_on_exit,
    on_open = function(t)
      -- A retained handle can restart after another job has taken its name.
      -- Keep the restart addressable from its own buffer only in that case.
      local session = { root = root }
      sessions[t] = session
      if not find(root, name) then
        session.name = name
      end
      if require("slop.core.registry").is_loaded("term") then
        bind(t)
      end
    end,
  }
end

-- A term:// buffer has no file root. Operate on the shell under the cursor there, even when another tab
-- selected a different session or Neovim's cwd belongs to a different project.
---@return string root, string? name, slop.Term? term
local function context()
  local t = core().from_buf()
  local here = sessions[t]
  if here then
    return here.root, here.name, t
  end
  local root = require("slop.core.project").root()
  local name = selected[root] or "default"
  return root, name, find(root, name)
end

---@return slop.Term?
function M.current()
  local _, _, t = context()
  return t
end

--- A terminal whose job exited (kept by `close_on_exit`) is replaced by a
--- fresh one, unless `keep_shown` and it is visible here (its output stays readable until it is hidden).
---@param keep_shown? boolean
---@param name? string
---@return slop.Term?
local function usable(keep_shown, name)
  local root, current, t = context()
  if name then
    t = find(root, name)
  else
    name = current
  end
  if t then
    if t:is_running() or (keep_shown and t:is_visible()) then
      return t
    end
    t:kill()
  end
  if not name then
    return t -- let core restart the unnamed handle on send
  end
  return core().spawn(M.term_spec(cfg(), root, name))
end

--- Running sessions in this project, including hidden ones.
---@return {name: string, term: slop.Term, selected: boolean}[]
function M.list()
  local root, current = context()
  local list = {}
  for t, session in pairs(sessions) do
    if session.root == root and session.name and live(t) and t:is_running() then
      list[#list + 1] = { name = session.name, term = t, selected = session.name == current }
    end
  end
  table.sort(list, function(a, b)
    return a.name < b.name
  end)
  return list
end

local function cancel_picker()
  local previous = picker
  picker = nil
  if previous and previous.handle then
    previous.handle.close()
  end
end

local function pick(root)
  local items = M.list()
  if #items == 0 then
    log().notify("no running sessions in this project; start one with :Slop term use {name}")
    return
  end
  -- on_open creates a fresh record even when kill() + show() reuse the same Term.
  local runs = {}
  for _, item in ipairs(items) do
    runs[item.term] = sessions[item.term]
  end
  -- The picker would otherwise close this float on WinLeave and return
  -- to an arbitrary split, which can belong to a different project.
  local here = core().from_buf()
  if here and here.spec.hide_on_leave and here:layout_of(api.nvim_get_current_win()) == "float" then
    here:hide()
  end
  local request = {}
  picker = request
  request.handle = require("slop.core.ui.picker").pick(items, {
    prompt = "Terminal sessions",
    format = function(item)
      return (item.selected and "* " or "  ") .. item.name .. "  " .. item.term.cwd
    end,
    on_select = function(item)
      if picker ~= request then
        if item then
          log().notify("terminal selection expired; run :Slop term use again", vim.log.levels.WARN)
        end
        return
      end
      picker = nil
      if item then
        if
          context() ~= root
          or runs[item.term] ~= sessions[item.term]
          or find(root, item.name) ~= item.term
          or not item.term:is_running()
        then
          log().notify("project or terminal changed; pick a session again", vim.log.levels.WARN)
          return
        end
        M.use(item.name)
      end
    end,
  })
  return request.handle
end

--- Select a project session, creating it if needed. No name opens the running-session picker.
---@param name? string
---@return slop.Term|slop.picker.Handle|nil
function M.use(name)
  cancel_picker()
  local root, _, previous = context()
  if name == nil then
    return pick(root)
  end
  if type(name) ~= "string" or not name:match("^[%w_.-]+$") then
    log().notify("session name must contain only letters, digits, dot, underscore or hyphen", vim.log.levels.WARN)
    return nil
  end
  local t = usable(true, name)
  if not t then
    return nil
  end
  if t:is_visible() then
    t:focus()
  elseif not t:show({ layout = cfg().layout }) then
    return nil
  end
  selected[root] = name
  if previous and previous ~= t and previous:is_visible() then
    previous:hide()
  end
  return t
end

function M.setup()
  for t in pairs(sessions) do
    if live(t) then
      bind(t)
    end
  end
end

function M.teardown()
  cancel_picker()
  unbind(nil) -- the global <Plug> of the string-valued terminal-mode mapping
  local running = 0
  for t in pairs(sessions) do
    if live(t) then
      unbind(t.buf)
      core().cancel_pending(t)
      core().hide(t, true) -- preserve the job and scrollback for re-enable
      if t:is_running() then
        running = running + 1
      end
    end
  end
  if running > 0 then
    log().notify(("kept %d shell job(s) running; :Slop modules enable term to reconnect"):format(running))
  end
end

---@param layout? string
---@return boolean
local function check_layout(layout)
  if layout ~= nil and not M.valid_layout(layout) then
    log().notify(("unknown layout '%s' (float|split|vsplit)"):format(tostring(layout)), vim.log.levels.ERROR)
    return false
  end
  return true
end

--- Toggle the terminal. No layout: hide when visible, else show in config `layout`.
--- With a layout: show there (moving it if visible elsewhere), or hide when already shown there.
---@param layout? slop.term.Layout
---@return slop.Term?
function M.toggle(layout)
  if not check_layout(layout) then
    return nil
  end
  local t = usable(true)
  if not t then
    return nil
  end
  if not t:is_visible() then
    return t:show({ layout = layout or cfg().layout })
  end
  return t:toggle(layout and { layout = layout } or nil)
end

--- Show (and focus) the terminal.
---@param layout? slop.term.Layout
---@return slop.Term?
function M.show(layout)
  if not check_layout(layout) then
    return nil
  end
  local t = usable(true)
  return t and t:show({ layout = layout or cfg().layout })
end

function M.hide()
  local t = M.current()
  if t then
    t:hide()
  end
end

--- Reveal the terminal after sending: floats get focus, splits keep focus in the source window.
---@param t slop.Term
local function reveal(t)
  if t:is_visible() then
    return
  end
  local layout = cfg().layout
  t:show({ layout = layout, enter = layout == "float" })
end

--- Send text (string or lines) to the terminal and reveal it.
---@param data string|string[]
---@param opts? slop.term.SendOpts
---@return boolean
function M.send(data, opts)
  local t = usable(false)
  if not t then
    return false
  end
  local ok = t:send(data, opts)
  if ok then
    reveal(t)
  end
  return ok
end

--- Text of the ACTIVE blockwise Visual selection. It can only be read while it is selected: curswant tells whether
--- the block was made with `$`, and with 'virtualedit' = block the virtual columns of its corners (past the end of
--- a short line) only count in blockwise Visual mode.
---@return string[]
local function block()
  local s, e = vim.fn.getpos("v"), vim.fn.getpos(".")
  local kind = "\22"
  if vim.fn.getcurpos()[5] == vim.v.maxcol then
    -- `$` includes the first corner's virtual offset (the left one for a single
    -- line). `o` can put the anchor farther right than `$`, even at the same byte.
    local anchor, cursor = vim.fn.virtcol("v", true)[1], vim.fn.virtcol(".", true)[1]
    if s[2] > e[2] or (s[2] == e[2] and anchor > cursor) then
      s, e = e, s
    end
    local left = math.min(anchor, cursor)
    local right = left
    for lnum = s[2], e[2] do
      right = math.max(right, vim.fn.virtcol({ lnum, "$", s[4] }))
    end
    kind = kind .. (right - left + 1)
  end
  return vim.fn.getregion(s, e, { type = kind })
end

-- Edits can leave a Visual mark past EOL or on a UTF-8 continuation byte.
-- Do not send a clipped selection (or a partial character) to a shell.
local function valid_corner(pos)
  local line = api.nvim_buf_get_lines(0, pos[2] - 1, pos[2], false)[1]
  local col = pos[3]
  return line and col >= 1 and col <= #line + 1 and not line:find("^[\128-\191]", col)
end

local function region(s, e, mode)
  if mode == "v" and vim.o.selection == "old" and not vim.o.virtualedit:find("all", 1, true) then
    -- A native yank can promote a selection ending on an empty line to
    -- linewise, including the first line's indentation. getregion() doesn't.
    local util = require("slop.core.util")
    return util.range_text(0, util.visual_range(0))
  end
  return vim.fn.getregion(s, e, { type = mode })
end

--- Text of the current (or last) visual selection, honouring char/line/block mode (and `$` in block mode).
---@return string[]
function M.selection()
  local mode = vim.fn.mode()
  if mode:match("^[vV\22]") then
    if mode:sub(1, 1) == "\22" then
      return block()
    end
    return region(vim.fn.getpos("v"), vim.fn.getpos("."), mode)
  end
  mode = vim.fn.visualmode()
  if mode == "" then
    return {}
  end
  -- getpos() reports the remaining mark for BOTH ends after :delmarks < or >.
  local s, e
  for _, mark in ipairs(vim.fn.getmarklist(api.nvim_get_current_buf())) do
    if mark.mark == "'<" then
      s = mark.pos
    elseif mark.mark == "'>" then
      e = mark.pos
    end
  end
  if not s or not e then
    return {}
  end
  if mode == "V" then
    s[3], e[3] = 1, 1 -- linewise marks need only the rows, even if a line was shortened
  end
  if not valid_corner(s) or not valid_corner(e) then
    return {}
  end
  if mode == "\22" then
    -- the last selection was a block: `gv` selects it again to read it (:normal leaves Visual mode active)
    local view = vim.fn.winsaveview()
    vim.cmd("silent! noautocmd keepjumps normal! gv")
    local lines = vim.fn.mode() == "\22" and block() or nil
    vim.cmd("silent! noautocmd keepjumps normal! \27")
    vim.fn.winrestview(view)
    return lines or {}
  end
  return region(s, e, mode)
end

--- Send the visual selection (keymap `send`, mode x). Leaves visual mode.
---@return boolean
function M.send_selection()
  local lines = M.selection()
  if vim.fn.mode():match("^[vV\22]") then
    -- `:normal!` runs its own <Esc> only. Keys already queued behind the send key (the rest of a macro or of a
    -- mapping) must wait until Visual mode is left: feedkeys(<Esc>, "x") ran them first, on the selection.
    vim.cmd("normal! \27")
  end
  if #lines == 0 then
    return false
  end
  return M.send(lines)
end

--- Send buffer lines line1..line2 (1-based, inclusive).
---@param line1 integer
---@param line2 integer
---@param buf? integer
---@return boolean
function M.send_lines(line1, line2, buf)
  local lines = api.nvim_buf_get_lines(buf or 0, line1 - 1, line2, false)
  return M.send(lines)
end

local SPECIAL = {
  cword = true,
  cWORD = true,
  cexpr = true,
  cfile = true,
  afile = true,
  abuf = true,
  amatch = true,
  sfile = true,
  stack = true,
  script = true,
  slnum = true,
  sflnum = true,
  client = true,
}

--- Expand a command line like |:!| does: `%`, `#`, `#n` and `<cword>`-style items (with `:p` `:8` `:~` `:.` `:h`
--- `:t` `:r` `:e` `:S` modifiers) are replaced, `\%` `\#` `\<cword>` give the text itself, everything else stays as
--- typed (expandcmd() would also eat every backslash, e.g. in `grep '\<a\.b'`, and expand `$VAR` in single quotes).
---@param cmd string
---@return string? expanded  nil when an item has no value (e.g. `%` in an unnamed buffer)
function M.expand(cmd)
  local out, i = {}, 1
  while i <= #cmd do
    local c = cmd:sub(i, i)
    local stop
    if c == "\\" and (cmd:find("^[%%#]", i + 1) or SPECIAL[cmd:match("^<(%a+)>", i + 1)]) then
      out[#out + 1] = cmd:sub(i + 1, i + 1)
      i = i + 2
    else
      if c == "%" then
        stop = i
      elseif c == "#" then
        stop = select(2, cmd:find("^#%d*", i)) -- `#n`: buffer n
      elseif c == "<" then
        local _, e, word = cmd:find("^<(%a+)>", i)
        stop = SPECIAL[word] and e or nil
      end
      if stop then
        local item = cmd:sub(i, stop)
        local mods = stop + 1
        while cmd:find("^:[p8~.htreS]", stop + 1) do
          stop = stop + 2
        end
        -- A shell can start in a different directory and `cd` independently at any time. Resolve the file
        -- before applying modifiers (especially :S); an explicit :t, :. or :~ still asks for that form.
        local suffix = cmd:sub(mods, stop)
        if (c == "%" or c == "#") and not suffix:match("^:p") then
          item = item .. ":p"
        end
        local ok, value = pcall(vim.fn.expand, item .. suffix) -- E194/E499 when there is nothing to expand to
        if not ok or value == "" then
          return nil
        end
        out[#out + 1] = value
        i = stop + 1
      else
        out[#out + 1] = c
        i = i + 1
      end
    end
  end
  return table.concat(out)
end

--- Run a command line in the terminal (expanded like |:!|) and show it.
---@param cmd string
---@return boolean
function M.exec(cmd)
  if not cmd or vim.trim(cmd) == "" then
    log().notify("usage: :Slop term exec {cmd}", vim.log.levels.WARN)
    return false
  end
  return M.send(M.expand(cmd) or cmd, { dedent = false })
end

--- Kill the terminal job and wipe its buffer.
function M.kill()
  local t = M.current()
  if t then
    t:kill()
  end
end

return M
