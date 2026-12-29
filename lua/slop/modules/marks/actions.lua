--- marks behaviour: add/remove/select/next/prev/clear and cursor memory. OWNER: marks.
local M = {}

local api = vim.api
local uv = vim.uv
local store = require("slop.modules.marks.store")
local sets = require("slop.modules.marks.sets")
local events = require("slop.core.events")
local log = require("slop.core.log").scope("marks")

---@alias slop.marks.OpenCmd "edit"|"split"|"vsplit"|"tab"

local OPEN = { edit = "edit", split = "split", vsplit = "vsplit", tab = "tabedit" }

--- list file -> stored path of its last selected mark (next/prev from unmarked buffers). The path, not the index:
--- the list may be reordered or get shorter before it is used.
local last = {} ---@type table<string, string>

local function cfg()
  return require("slop.config").get("marks")
end

local function info(msg)
  if cfg().notify then
    log.notify(msg, vim.log.levels.INFO)
  end
end

---@param list slop.marks.List
---@param action string
function M.changed(list, action)
  events.emit("marks", "Changed", { root = list.root, set = list.name, count = #list.items, action = action })
end

local function focused_list()
  local menu = package.loaded["slop.modules.marks.menu"]
  return menu and menu.focused_list()
end

--- Queries and completion must not close a menu.
function M.scope()
  local list = focused_list()
  return list and list.scope or store.scope()
end

--- Settle any menu edits first. Retain the actual list across the close: an
--- unnamed menu, or a different window gaining focus, may resolve to another project.
---@param switching? boolean  switching away is possible even if the old set cannot be read
---@return slop.marks.List? list, string[]? paths
local function list_for_action(switching)
  local list, paths
  local menu = package.loaded["slop.modules.marks.menu"]
  -- WinLeave schedules the close. A command in the newly focused window may run before it.
  if menu and menu.is_open() then
    list = menu.focused_list()
    local ok
    ok, paths = menu.close()
    if not ok then
      return nil
    end
  end
  if list then
    store.sync(list)
  else
    list, paths = store.current(), nil
  end
  if list.read_error and not switching then
    log.notify("cannot read marks: " .. list.read_error, vim.log.levels.ERROR)
    return nil
  end
  return list, paths
end

--- Absolute path of a buffer that can be marked (a normal file buffer), else nil.
---@param buf integer
---@return string?
local function buf_file(buf)
  if not api.nvim_buf_is_valid(buf) or vim.bo[buf].buftype ~= "" then
    return nil
  end
  local name = api.nvim_buf_get_name(buf)
  if name == "" or name:match("^%a[%w+.-]*://") then
    return nil
  end
  -- (the name of a file: `$NAME` in it is no environment variable)
  return vim.fs.normalize(name, { expand_env = false })
end

--- Absolute path of a path the user gave (relative to the cwd, or absolute). A file of exactly that name wins
--- (`posts.$id.tsx`, `~notes.md`, as completion offers them); otherwise `~` and `$VAR` are expanded.
---@param path string
---@param removing? boolean
---@return string
local function resolve(path, removing)
  local cwd = vim.fn.getcwd()
  local absolute = path:sub(1, 1) == "/" or path:match("^%a:[/\\]")
  local literal = absolute and path or (cwd ~= "" and vim.fs.joinpath(cwd, path) or nil)
  if literal and uv.fs_stat(literal) then
    return vim.fs.normalize(literal, { expand_env = false })
  end
  if literal and removing and (path:find("$", 1, true) or path:sub(1, 1) == "~") then
    -- Completion can still name a missing file whose literal name contains $VAR.
    local list = focused_list() or store.current()
    if store.index(list, store.rel(list, literal)) then
      return vim.fs.normalize(literal, { expand_env = false })
    end
  end
  return vim.fs.normalize(vim.fn.fnamemodify(vim.fs.normalize(path), ":p"))
end

--- Resolve a user-given path (relative to cwd, or absolute) or the current buffer.
---@param path? string
---@param removing? boolean
---@return string? abs, integer? buf  buf = the current buffer when it is the target (its cursor is used)
local function target(path, removing)
  local buf = api.nvim_get_current_buf()
  local cur = buf_file(buf)
  if path and path ~= "" then
    local abs = resolve(path, removing)
    return abs, abs == cur and buf or nil
  end
  return cur, buf
end

---@param path? string
---@return integer? index
function M.add(path)
  local abs, buf = target(path)
  if not abs then
    log.notify("current buffer is not a file", vim.log.levels.WARN)
    return nil
  end
  if not store.valid(abs) then
    log.notify("a path with a line break in it cannot be marked", vim.log.levels.WARN)
    return nil
  end
  local list = list_for_action()
  if not list then
    return nil
  end
  local rel = store.rel(list, abs)
  local i = store.index(list, rel)
  if i then
    info(("%s is already mark %d"):format(rel, i))
    return i
  end
  local row, col = 1, 0
  if buf then
    row, col = unpack(api.nvim_win_get_cursor(0))
  end
  list.items[#list.items + 1] = { path = rel, row = row, col = col }
  if not store.save(list) then
    return nil
  end
  info(("marked %s (%d)"):format(rel, #list.items))
  M.changed(list, "add")
  return #list.items
end

---@param path? string
---@return boolean removed
function M.remove(path)
  local abs = target(path, true)
  if not abs then
    log.notify("current buffer is not a file", vim.log.levels.WARN)
    return false
  end
  local list = list_for_action()
  if not list then
    return false
  end
  local rel = store.rel(list, abs)
  local i = store.index(list, rel)
  if not i then
    info(("%s is not marked"):format(rel))
    return false
  end
  table.remove(list.items, i)
  if not store.save(list) then
    return false
  end
  info(("unmarked %s"):format(rel))
  M.changed(list, "remove")
  return true
end

function M.clear()
  local list = list_for_action()
  if not list then
    return
  end
  local n = #list.items
  list.items = {}
  if store.save(list) then
    info(("cleared %d mark(s)"):format(n))
    M.changed(list, "clear")
  end
end

---@return slop.marks.Entry[]
function M.list()
  local list = focused_list() or store.current()
  local out = {}
  for i, item in ipairs(list.items) do
    out[i] = { path = item.path, file = store.abs(list, item.path), row = item.row, col = item.col }
  end
  return out
end

---@return string[]
function M.sets()
  local names, err = sets.names(M.scope())
  if not names then
    log.notify("cannot list mark sets: " .. err, vim.log.levels.ERROR)
    return {}
  end
  return names
end

--- Switch or create a set. No marks file is written until the first change.
---@param name string
---@return boolean
function M.set(name)
  if not sets.valid(name) then
    log.notify(
      "invalid mark set: use 1–64 lowercase letters, digits, - or _; start with a letter or digit",
      vim.log.levels.ERROR
    )
    return false
  end
  local list = list_for_action(true)
  if not list then
    return false
  end
  local target_list = store.get(list.scope, name)
  if target_list.read_error then
    log.notify("cannot read marks: " .. target_list.read_error, vim.log.levels.ERROR)
    return false
  end
  if list.name ~= name and not list.read_error then
    M.record(api.nvim_get_current_buf(), list)
  end
  local ok, err = sets.activate(list.scope, name)
  if not ok then
    log.notify("cannot switch mark set: " .. err, vim.log.levels.ERROR)
    return false
  end
  info(("mark set: %s (%d)"):format(name, #target_list.items))
  if list.name ~= name then
    M.changed(target_list, "set")
  end
  return true
end

function M.pick_set()
  local scope = M.scope()
  local name = scope.name
  local names = M.sets()
  if #names == 0 then
    return
  end
  vim.ui.select(names, {
    prompt = "Mark set for " .. vim.fn.fnamemodify(scope.root, ":t"),
    format_item = function(item)
      return item == name and (item .. " (current)") or item
    end,
  }, function(choice)
    if not choice or not require("slop.core.registry").is_loaded("marks") then
      return
    end
    if M.scope() ~= scope or scope.name ~= name then
      log.notify("project or set changed; pick a mark set again", vim.log.levels.WARN)
      return
    end
    M.set(choice)
  end)
end

--- Buffer of the file `file` (absolute, normalized), if there is one. An exact match of the name: vim.fn.bufnr()
--- takes it as a pattern and finds the buffer of "a.lua.bak" (or "a.luau") for "a.lua".
---@param file string
---@return integer?
local function file_buf(file)
  for _, b in ipairs(api.nvim_list_bufs()) do
    if buf_file(b) == file then
      return b
    end
  end
end

--- A visible window has the freshest cursor. A hidden file visited in this
--- session has a last-exit mark; a mere bufload() has lastused == 0.
local function live_cursor(buf)
  if not (buf and api.nvim_buf_is_loaded(buf)) then
    return
  end
  if buf == api.nvim_get_current_buf() then
    return api.nvim_win_get_cursor(0)
  end
  if vim.fn.getbufinfo(buf)[1].lastused == 0 then
    return
  end
  local win = vim.fn.bufwinid(buf)
  if win == -1 then
    win = vim.fn.win_findbuf(buf)[1]
  end
  if win then
    return api.nvim_win_get_cursor(win)
  end
  return api.nvim_buf_get_mark(buf, '"')
end

--- Open a file (absolute path) with `cmd` and restore `row`/`col`.
---@param file string
---@param row integer
---@param col integer
---@param cmd? slop.marks.OpenCmd
---@param skip_missing? boolean
---@return boolean ok, boolean? missing
function M.open(file, row, col, cmd, skip_missing)
  local b = file_buf(file)
  -- A new file may have unsaved text in a hidden buffer before its first write.
  if vim.fn.filereadable(file) == 0 and not (b and api.nvim_buf_is_loaded(b)) then
    if not skip_missing then
      log.notify(("file not found: %s"):format(vim.fn.fnamemodify(file, ":~:.")), vim.log.levels.WARN)
    end
    return false, true
  end
  cmd = OPEN[cmd] and cmd or "edit"
  if cmd == "edit" and vim.bo.buftype ~= "" then
    local ok, err = require("slop.core.util").focus_file_window()
    if not ok then
      log.notify("cannot open mark: " .. err, vim.log.levels.ERROR)
      return false
    end
  end
  if cmd == "edit" and b == api.nvim_get_current_buf() then
    return true
  end
  local pos = live_cursor(b)
  if pos then
    row, col = pos[1], pos[2]
  end
  -- The name is an argument, never part of a command line: a path may hold anything (`|`, `%`, a line break
  -- followed by an Ex command), and the marks file may have come with a cloned repository.
  local ok, err = pcall(vim.cmd[OPEN[cmd]], { args = { file }, magic = { file = false, bar = false } })
  if not ok then
    -- "Vim:E37: No write since last change ..." -> "E37: ..."
    local msg = tostring(err)
    log.notify(msg:match("E%d+: .*$") or msg, vim.log.levels.ERROR)
    return false
  end
  row = math.min(math.max(row, 1), api.nvim_buf_line_count(0))
  local line = api.nvim_buf_get_lines(0, row - 1, row, false)[1] or ""
  col = math.min(math.max(col, 0), #line)
  if col < #line then
    -- The file may have changed since this byte offset was saved.
    col = col + vim.str_utf_start(line, col + 1)
  end
  pcall(api.nvim_win_set_cursor, 0, { row, col })
  return true
end

local function jump(list, item, cmd, skip_missing)
  local ok, missing = M.open(store.abs(list, item.path), item.row, item.col, cmd, skip_missing)
  if ok then
    last[list.file] = item.path
  end
  return ok, missing
end

---@param i integer
---@param opts? {cmd?: slop.marks.OpenCmd}
---@return boolean ok
function M.select(i, opts)
  local list, paths = list_for_action()
  if not list then
    return false
  end
  i = tonumber(i)
  i = i and i == math.floor(i) and i or nil
  local n = #(paths or list.items)
  if not i or i < 1 or i > n then
    log.notify(
      n == 0 and ("no marks in set %s"):format(list.name)
        or ("no mark %s (%d mark%s)"):format(i or "?", n, n == 1 and "" or "s"),
      vim.log.levels.WARN
    )
    return false
  end
  if paths then
    return M.select_path(list, paths[i], opts)
  end
  return (jump(list, list.items[i], opts and opts.cmd))
end

--- Open the mark stored as `path` in `list` (re-read first): at its remembered cursor, or at line 1 when another
--- instance unmarked it meanwhile.
---@param list slop.marks.List
---@param path string  stored form
---@param opts? {cmd?: slop.marks.OpenCmd}
---@return boolean ok
function M.select_path(list, path, opts)
  store.sync(list)
  local i = store.index(list, path)
  local item = i and list.items[i]
  if item then
    return (jump(list, item, opts and opts.cmd))
  end
  return (M.open(store.abs(list, path), 1, 0, opts and opts.cmd))
end

---@param step integer  1 or -1
---@return boolean ok
local function cycle(step)
  local list = list_for_action()
  if not list then
    return false
  end
  local n = #list.items
  if n == 0 then
    log.notify("no marks in set " .. list.name, vim.log.levels.WARN)
    return false
  end
  local file = buf_file(api.nvim_get_current_buf())
  local current = file and store.index(list, store.rel(list, file))
  local cur = current
  if not cur and last[list.file] then
    cur = store.index(list, last[list.file]) -- (nil when that mark is gone: start at the first / last one)
  end
  local i = cur or (step > 0 and 0 or n + 1)
  local skipped = false
  for _ = 1, n do
    i = i + step
    if i < 1 or i > n then
      if not cfg().wrap then
        break
      end
      i = (i - 1) % n + 1
    end
    if i == current and skipped then
      break
    end
    local ok, missing = jump(list, list.items[i], nil, true)
    if not missing then
      return ok
    end
    skipped = true
  end
  if skipped then
    log.notify("no available mark in that direction", vim.log.levels.WARN)
  end
  return false
end

function M.next()
  return cycle(1)
end

function M.prev()
  return cycle(-1)
end

--- Remember the cursor of `buf` (current window) when it is marked.
---@param buf integer
---@param list? slop.marks.List
function M.record(buf, list)
  local file = buf_file(buf)
  if not file or api.nvim_get_current_buf() ~= buf then
    return
  end
  list = list or store.current(buf)
  local row, col = unpack(api.nvim_win_get_cursor(0))
  store.touch(list, store.rel(list, file), row, col)
end

--- Run `fn` for an autocmd: an error must not get out of it. Raised in BufLeave it fails the command that
--- switches buffers (nvim_set_current_buf() and `:edit` run from Lua: pickers, LSP jumps), whatever broke here.
---@param what string
---@param fn function
local function guarded(what, fn, ...)
  local ok, err = pcall(fn, ...)
  if not ok then
    log.debug("%s: %s", what, err)
  end
end

function M.setup()
  local group = require("slop.core.util").augroup("marks")
  api.nvim_create_autocmd({ "BufLeave", "DirChangedPre" }, {
    group = group,
    desc = "slop: remember the cursor of marked files",
    callback = function(ev)
      -- After :cd even buffer scope can use a new cwd for files without a project.
      -- Window changes and 'autochdir' already have the incoming buffer here.
      if ev.event == "BufLeave" or (ev.match ~= "auto" and not vim.v.event.changed_window) then
        guarded("record", M.record, ev.buf)
      end
    end,
  })
  api.nvim_create_autocmd("VimLeavePre", {
    group = group,
    desc = "slop: save marks",
    callback = function()
      local menu = package.loaded["slop.modules.marks.menu"]
      if menu then
        guarded("menu", menu.close)
      end
      guarded("record", M.record, api.nvim_get_current_buf())
      guarded("flush", store.flush)
    end,
  })
end

return M
