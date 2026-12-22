--- The selected set belongs to a project, not to whichever buffer is current.
--- First use in each instance adopts the project's last saved choice.
local M = {}

local project = require("slop.core.project")
local uv = vim.uv

---@class slop.marks.Scope
---@field root string
---@field project boolean
---@field default string  original marks file
---@field prefix string   prefix of the index and named files
---@field name string
---@field error? string

local scopes = {} ---@type table<string, slop.marks.Scope>

--- Lower case only: two allowed names must not alias on a case-insensitive filesystem.
function M.valid(name)
  return type(name) == "string" and #name <= 64 and name:match("^[a-z0-9][a-z0-9_-]*$") ~= nil
end

---@param scope slop.marks.Scope
---@param name string
function M.path(scope, name)
  assert(M.valid(name), "invalid mark set name")
  return name == "default" and scope.default or (scope.prefix .. "set-" .. name .. ".json")
end

--- Reading must never create a project directory or follow a linked state directory.
---@param scope slop.marks.Scope
---@param path string
---@return table? stat, string? err  (nil, nil for a missing file)
function M.stat(scope, path)
  local dir = vim.fs.dirname(scope.default)
  if scope.project then
    local base, err = project.checked_dir({ root = scope.root })
    if not base then
      return nil, err
    end
    if vim.fs.joinpath(base, "state", "marks") ~= dir then
      return nil, "project directory changed"
    end
  end
  for _, parent in ipairs({ vim.fs.dirname(dir), dir }) do
    local st, err, code = uv.fs_lstat(parent)
    if not st then
      if code == "ENOENT" then
        return nil
      end
      return nil, err
    end
    -- Only the user's stdpath("data")/slop may link to another directory.
    -- Both checkout components and the fallback marks/ child must be real.
    if not scope.project and parent ~= dir and st.type == "link" then
      st, err = uv.fs_stat(parent)
      if not st then
        return nil, err
      end
    end
    if st.type ~= "directory" then
      return nil, parent .. (st.type == "link" and " is a symbolic link" or " is not a directory")
    end
  end
  local st, err, code = uv.fs_lstat(path)
  if not st and code ~= "ENOENT" then
    return nil, err
  end
  return st
end

--- Keep empty sets in the index. Creating one never writes to a marks file, even
--- if another instance has already populated it.
---@param scope slop.marks.Scope
local function index(scope)
  local path = scope.prefix .. "sets.json"
  local st, err = M.stat(scope, path)
  if err then
    return nil, err
  end
  if not st then
    return { version = 1, active = "default", names = { "default" } }
  end
  if st.type ~= "file" then
    return nil, path .. " is not a regular file"
  end
  local data, why = project.read_json(path)
  local invalid = why or ("invalid mark set index: " .. path)
  if type(data) ~= "table" or data.version ~= 1 or type(data.names) ~= "table" or not vim.islist(data.names) then
    return nil, invalid
  end
  local seen = {}
  for _, name in ipairs(data.names) do
    if not M.valid(name) or seen[name] then
      return nil, invalid
    end
    seen[name] = true
  end
  if not seen.default or not seen[data.active] then
    return nil, invalid
  end
  return data
end

---@param root string
---@param default string
---@param in_project boolean
---@return slop.marks.Scope
function M.scope(root, default, in_project)
  local key = in_project and default or root
  local scope = scopes[key]
  if not scope then
    -- In the shared fallback directory keep the new names disjoint from all legacy cwd keys.
    local prefix = in_project and "marks-" or ("marks-" .. vim.fn.sha256(root) .. "-")
    scope = {
      root = root,
      project = in_project,
      default = default,
      prefix = vim.fs.joinpath(vim.fs.dirname(default), prefix),
      name = "default",
    }
    scopes[key] = scope
    local data, err = index(scope)
    scope.name, scope.error = data and data.active or "default", err
    if err then
      scopes[key] = nil -- retry on the next access, even if only permissions changed
    end
  end
  return scope
end

---@param scope slop.marks.Scope
---@return string[]? names, string? err
function M.names(scope)
  local data, err = index(scope)
  return data and data.names, err
end

local function write_choice(scope, name, path)
  local data, err = index(scope)
  if not data then
    return false, err
  end
  if not vim.tbl_contains(data.names, name) then
    data.names[#data.names + 1] = name
  end
  data.active = name
  return project.write_json(path, data)
end

---@param scope slop.marks.Scope
---@param name string
---@return boolean ok, string? err
function M.activate(scope, name)
  assert(M.valid(name), "invalid mark set name")
  local data, err = index(scope)
  if not data then
    return false, err
  end
  if data.active ~= name then
    local path = scope.prefix .. "sets.json"
    local ok, why
    if scope.project then
      ok, why = pcall(project.state, "marks", vim.fs.basename(path), { root = scope.root })
    else
      ok, why = pcall(vim.fn.mkdir, vim.fs.dirname(path), "p")
    end
    if not ok then
      return false, tostring(why)
    end
    -- Atomic rename alone can lose a newly created name when two editors
    -- switch at once. Re-read inside an exclusive lock; never wait in the UI.
    local lock = path .. ".lock"
    local locked, lock_err = uv.fs_mkdir(lock, 448)
    if not locked then
      return false, "cannot lock mark sets: " .. lock_err
    end
    local called, saved, write_err = pcall(write_choice, scope, name, path)
    uv.fs_rmdir(lock)
    if not called or not saved then
      return false, tostring(called and write_err or saved)
    end
  end
  scope.name = name
  return true
end

function M.reset()
  scopes = {}
end

return M
