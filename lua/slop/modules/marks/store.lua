--- marks storage: one list per project, kept in memory and synced with a JSON file.
---
---   <root>/.nvim/state/marks/marks.json                 (a root marker was found)
---   stdpath("data")/slop/marks/<cwd, "/" -> "%">.json   (no project root: keyed by cwd)
---
--- The file is authoritative for membership and order: every structural change re-reads it when its stat changed
--- (another nvim instance wrote it), applies the change and writes it back atomically. Cursor positions recorded on
--- BufLeave live in memory (`touched`) and are merged into the list on the next write.
---
--- The file may come with a cloned repository: nothing in it is trusted. A path is only ever data (see valid(),
--- actions.open()), and neither the file nor its folder is followed when it is a symbolic link.
local M = {}

local uv = vim.uv
local project = require("slop.core.project")
local log = require("slop.core.log").scope("marks")

local FILE = "marks.json"
local VERSION = 1

---@class slop.marks.Item
---@field path string   relative to the list root (absolute when outside it)
---@field row integer   1-based
---@field col integer   0-based

---@class slop.marks.List
---@field root string
---@field file string
---@field project boolean            stored under <root>/.nvim/state (else stdpath("data"))
---@field items slop.marks.Item[]
---@field stamp string?              stat of the file when last read/written
---@field touched table<string, integer[]>  path -> {row, col} not yet written
---@field corrupt boolean?           the file failed to decode (backed up before the next write)

local lists = {} ---@type table<string, slop.marks.List>

local function cfg()
  return require("slop.config").get("marks")
end

---@param path string
---@return string?
local function stat_stamp(path)
  local st = uv.fs_stat(path)
  return st and ("%d.%d.%d"):format(st.mtime.sec, st.mtime.nsec, st.size) or nil
end

--- Where the list for the current context lives.
---@param buf? integer
---@return string root, string file, boolean in_project
function M.locate(buf)
  local cwd = vim.fn.getcwd()
  local root
  if cfg().scope == "buffer" or cwd == "" then
    -- (also when the working directory is gone, removed under Neovim: no project of the cwd then, and
    -- vim.fs.root() asserts on it; the project of the buffer is used, see project.root())
    root = project.root(buf)
    root = project.find_root(root) == root and root or nil
  else
    root = project.find_root(cwd)
  end
  if root then
    return root, project.dir({ root = root }, "state", "marks", FILE), true
  end
  cwd = cwd ~= "" and vim.fs.normalize(cwd, { expand_env = false }) or project.root(buf)
  local key = cwd:gsub("[/\\:]", "%%")
  return cwd, vim.fs.joinpath(vim.fn.stdpath("data"), "slop", "marks", key .. ".json"), false
end

--- Can `path` be a mark? Not with a line break or a NUL in it: such a path cannot be a line of the menu, and
--- nothing good comes from one in a marks file shipped with a repository.
---@param path string
---@return boolean
function M.valid(path)
  return path:find("[%z\n]") == nil
end

---@param v any
---@return integer?
local function int(v)
  -- (not inf, e.g. `1e999` in a hand-edited file: it could not be written back)
  return type(v) == "number" and v == math.floor(v) and math.abs(v) < 2 ^ 53 and v or nil
end

--- Normalize one decoded entry (a table or a bare path string).
---@param e any
---@return slop.marks.Item?
local function decode_item(e)
  if type(e) == "string" then
    e = { path = e }
  end
  if type(e) ~= "table" or type(e.path) ~= "string" or vim.trim(e.path) == "" or not M.valid(e.path) then
    return nil
  end
  local row, col = int(e.row), int(e.col)
  return { path = vim.trim(e.path), row = row and row >= 1 and row or 1, col = col and col >= 0 and col or 0 }
end

---@param list slop.marks.List
---@param quiet? boolean  no warning for an unreadable file (it was given when the file was first read)
local function read(list, quiet)
  list.items, list.corrupt = {}, nil
  list.stamp = stat_stamp(list.file)
  if not list.stamp then
    return
  end
  local data, err = project.read_json(list.file)
  local entries = type(data) == "table" and (vim.islist(data) and data or data.marks) or nil
  -- valid JSON of another shape (`"marks": { "a.lua": ... }`) is unreadable too: it is backed up, not just dropped
  if type(entries) ~= "table" or (next(entries) ~= nil and not vim.islist(entries)) then
    list.corrupt = true
    if not quiet then
      log.warn(
        "ignoring unreadable marks file %s (%s); it is %s on the next change",
        list.file,
        err or "not a list of marks",
        (uv.fs_lstat(list.file) or {}).type == "file" and "backed up to .bak" or "replaced"
      )
    end
    return
  end
  local seen = {}
  for _, e in ipairs(entries) do
    local item = decode_item(e)
    if item then
      -- the stored form, also for a hand-written entry ("./a.lua", an absolute path inside the root): one file is
      -- one mark, and the menu shows what is stored
      item.path = M.rel(list, item.path)
      if not seen[item.path] then
        seen[item.path] = true
        list.items[#list.items + 1] = item
      end
    end
  end
end

--- Merge in-memory cursor positions into the items.
---@param list slop.marks.List
local function apply_touched(list)
  for _, item in ipairs(list.items) do
    local pos = list.touched[item.path]
    if pos then
      item.row, item.col = pos[1], pos[2]
    end
  end
end

--- The list for the current context (loaded on first use, re-read when the file changed on disk).
---@param buf? integer
---@return slop.marks.List
function M.current(buf)
  local root, file, in_project = M.locate(buf)
  local list = lists[file]
  if not list then
    list = { root = root, file = file, project = in_project, items = {}, touched = {} }
    lists[file] = list
    read(list)
    return list
  end
  M.sync(list)
  return list
end

--- Re-read the file if another process changed it (keeps unsaved cursor positions).
---@param list slop.marks.List
function M.sync(list)
  if stat_stamp(list.file) ~= list.stamp then
    read(list)
    apply_touched(list)
  end
end

--- Keep a copy of a marks file that could not be decoded, before it is replaced. Only of a regular file: the copy
--- of a symbolic link would be the content of its target (a cloned repository may ship marks.json as a link to a
--- private file of the user), and write_file() does not write through a link at `<path>.bak` either.
---@param path string
local function backup(path)
  local st = uv.fs_lstat(path)
  if not (st and st.type == "file") then
    return
  end
  local text = project.read_file(path)
  local bak = path .. ".bak"
  if text and project.write_file(bak, text) then
    uv.fs_chmod(bak, st.mode % 512)
  end
end

--- A write failed: say so, and go back to what is on disk (the change that was not saved must not stay in memory
--- as if it had been: add() returned nil, the mark would still be listed).
---@param list slop.marks.List
---@param msg string
---@return boolean ok  false
local function failed(list, msg)
  log.notify(msg, vim.log.levels.ERROR)
  read(list, true)
  apply_touched(list)
  return false
end

--- Write the list (with recorded cursor positions) atomically.
---@param list slop.marks.List
---@return boolean ok
function M.save(list)
  apply_touched(list)
  local path = list.file
  if list.project then
    local ok, p = pcall(project.state, "marks", FILE, { root = list.root })
    if not ok then
      -- the message only, without a Lua source position
      local why = tostring(p):gsub("^[^\n]-:%d+: ", ""):gsub("^Vim:", "")
      return failed(list, ("cannot create %s: %s"):format(vim.fs.dirname(path), why))
    end
    path = p
  end
  if list.corrupt then
    backup(path)
  end
  local items = {}
  for i, item in ipairs(list.items) do
    items[i] = { path = item.path, row = item.row, col = item.col }
  end
  local ok, err = project.write_json(path, { version = VERSION, marks = items })
  if not ok then
    return failed(list, ("cannot write %s: %s"):format(path, err))
  end
  list.corrupt = nil
  list.touched = {}
  list.stamp = stat_stamp(path)
  return true
end

--- Write every list that has unsaved cursor positions (VimLeavePre).
function M.flush()
  for _, list in pairs(lists) do
    if next(list.touched) then
      M.sync(list)
      local marked = false
      for _, item in ipairs(list.items) do
        marked = marked or list.touched[item.path] ~= nil
      end
      if marked then
        M.save(list)
      else
        -- their marks are gone (unmarked by another instance, the file or the whole project removed): a cursor
        -- alone is nothing to write, and writing would bring a deleted project folder back
        list.touched = {}
      end
    end
  end
end

--- Absolute path of a stored item.
---@param list slop.marks.List
---@param path string
---@return string
function M.abs(list, path)
  -- (a stored path is a real one: `$NAME` in a file name is no environment variable)
  if path:sub(1, 1) == "/" or path:match("^%a:[/\\]") then
    return vim.fs.normalize(path, { expand_env = false })
  end
  return vim.fs.normalize(vim.fs.joinpath(list.root, path), { expand_env = false })
end

--- Stored form of a path: relative to the list root when inside it, else absolute.
---@param list slop.marks.List
---@param path string  absolute, or relative to the list root
---@return string
function M.rel(list, path)
  -- (not vim.fs.relpath(): it expands `$NAME` in both paths; root and abs() are normalized already)
  local abs, root = M.abs(list, path), list.root
  if abs == root then
    return "."
  end
  local prefix = root:sub(-1) == "/" and root or (root .. "/")
  return vim.startswith(abs, prefix) and abs:sub(#prefix + 1) or abs
end

---@param list slop.marks.List
---@param path string  stored form
---@return integer? index
function M.index(list, path)
  for i, item in ipairs(list.items) do
    if item.path == path then
      return i
    end
  end
end

--- Record the cursor of a marked file (in memory until the next write).
---@param list slop.marks.List
---@param path string  stored form
---@param row integer
---@param col integer
function M.touch(list, path, row, col)
  local i = M.index(list, path)
  if i then
    list.items[i].row, list.items[i].col = row, col
    list.touched[path] = { row, col }
  end
end

--- Forget every in-memory list (tests, teardown).
function M.reset()
  lists = {}
end

return M
