--- marks behaviour: add/remove/select/next/prev/clear and cursor memory. OWNER: marks.
local M = {}

local api = vim.api
local uv = vim.uv
local store = require("slop.modules.marks.store")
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
  events.emit("marks", "Changed", { root = list.root, count = #list.items, action = action })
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
---@return string
local function resolve(path)
  local cwd = vim.fn.getcwd()
  local literal = path:sub(1, 1) == "/" and path or (cwd ~= "" and vim.fs.joinpath(cwd, path) or nil)
  if literal and uv.fs_stat(literal) then
    return vim.fs.normalize(literal, { expand_env = false })
  end
  return vim.fs.normalize(vim.fn.fnamemodify(vim.fs.normalize(path), ":p"))
end

--- Resolve a user-given path (relative to cwd, or absolute) or the current buffer.
---@param path? string
---@return string? abs, integer? buf  buf = the current buffer when it is the target (its cursor is used)
local function target(path)
  local buf = api.nvim_get_current_buf()
  local cur = buf_file(buf)
  if path and path ~= "" then
    local abs = resolve(path)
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
  local list = store.current()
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
  local abs = target(path)
  if not abs then
    log.notify("current buffer is not a file", vim.log.levels.WARN)
    return false
  end
  local list = store.current()
  local rel = store.rel(list, abs)
  local i = store.index(list, rel)
  if not i then
    info(("%s is not marked"):format(rel))
    return false
  end
  table.remove(list.items, i)
  list.touched[rel] = nil
  if not store.save(list) then
    return false
  end
  info(("unmarked %s"):format(rel))
  M.changed(list, "remove")
  return true
end

function M.clear()
  local list = store.current()
  local n = #list.items
  list.items, list.touched = {}, {}
  if store.save(list) then
    info(("cleared %d mark(s)"):format(n))
    M.changed(list, "clear")
  end
end

---@return slop.marks.Entry[]
function M.list()
  local list = store.current()
  local out = {}
  for i, item in ipairs(list.items) do
    out[i] = { path = item.path, file = store.abs(list, item.path), row = item.row, col = item.col }
  end
  return out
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

--- Open a file (absolute path) with `cmd` and restore `row`/`col`.
---@param file string
---@param row integer
---@param col integer
---@param cmd? slop.marks.OpenCmd
---@return boolean ok
function M.open(file, row, col, cmd)
  local b = file_buf(file)
  if vim.fn.filereadable(file) == 0 and not (b and api.nvim_buf_is_loaded(b)) then
    log.notify(("file not found: %s"):format(vim.fn.fnamemodify(file, ":~:.")), vim.log.levels.WARN)
    return false
  end
  cmd = OPEN[cmd] and cmd or "edit"
  if not (cmd == "edit" and b == api.nvim_get_current_buf()) then
    -- The name is an argument, never part of a command line: a path may hold anything (`|`, `%`, a line break
    -- followed by an Ex command), and the marks file may have come with a cloned repository.
    local ok, err = pcall(vim.cmd[OPEN[cmd]], { args = { file }, magic = { file = false, bar = false } })
    if not ok then
      -- "Vim:E37: No write since last change ..." -> "E37: ..."
      local msg = tostring(err)
      log.notify(msg:match("E%d+: .*$") or msg, vim.log.levels.ERROR)
      return false
    end
  end
  row = math.min(math.max(row, 1), api.nvim_buf_line_count(0))
  local len = #(api.nvim_buf_get_lines(0, row - 1, row, false)[1] or "")
  pcall(api.nvim_win_set_cursor, 0, { row, math.min(math.max(col, 0), len) })
  return true
end

--- A mark opened while the quick menu is focused (a select key, :Slop marks next) opens in the window the menu came
--- from, not in the menu float: the menu is closed (and saved) first, so an index means what the menu showed.
local function leave_menu()
  local menu = package.loaded["slop.modules.marks.menu"]
  if menu and menu.focused() then
    menu.close()
  end
end

---@param i integer
---@param opts? {cmd?: slop.marks.OpenCmd}
---@return boolean ok
function M.select(i, opts)
  leave_menu()
  local list = store.current()
  i = tonumber(i)
  i = i and i == math.floor(i) and i or nil
  local item = i and list.items[i]
  if not item then
    log.notify(
      #list.items == 0 and "no marks in this project"
        or ("no mark %s (%d mark%s)"):format(i or "?", #list.items, #list.items == 1 and "" or "s"),
      vim.log.levels.WARN
    )
    return false
  end
  last[list.file] = item.path
  return M.open(store.abs(list, item.path), item.row, item.col, opts and opts.cmd)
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
  if i then
    last[list.file] = path
  end
  return M.open(store.abs(list, path), item and item.row or 1, item and item.col or 0, opts and opts.cmd)
end

---@param step integer  1 or -1
---@return boolean ok
local function cycle(step)
  leave_menu()
  local list = store.current()
  local n = #list.items
  if n == 0 then
    log.notify("no marks in this project", vim.log.levels.WARN)
    return false
  end
  local file = buf_file(api.nvim_get_current_buf())
  local cur = file and store.index(list, store.rel(list, file))
  if not cur and last[list.file] then
    cur = store.index(list, last[list.file]) -- (nil when that mark is gone: start at the first / last one)
  end
  local i
  if not cur then
    i = step > 0 and 1 or n
  else
    i = cur + step
    if i < 1 or i > n then
      if not cfg().wrap then
        return false
      end
      i = (i - 1) % n + 1
    end
  end
  return M.select(i)
end

function M.next()
  return cycle(1)
end

function M.prev()
  return cycle(-1)
end

--- Remember the cursor of `buf` (current window) when it is marked.
---@param buf integer
function M.record(buf)
  local file = buf_file(buf)
  if not file or api.nvim_get_current_buf() ~= buf then
    return
  end
  local list = store.current(buf)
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
  api.nvim_create_autocmd("BufLeave", {
    group = group,
    desc = "slop: remember the cursor of marked files",
    callback = function(ev)
      guarded("record", M.record, ev.buf)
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
