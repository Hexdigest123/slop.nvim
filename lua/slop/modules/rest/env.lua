--- Environment sources for rest: http-client(.private).env.json (JetBrains format, "$shared") and the nearest .env.
---@class slop.rest.env
local M = {}

M.PUBLIC = "http-client.env.json"
M.PRIVATE = "http-client.private.env.json"

local reported = {} ---@type table<string, string>  path -> "mtime:size" of the broken version already reported

--- Decode an env file. Numbers of 16+ digits stay exact (marked strings, see vars.json_decode()): an id above 2^53
--- must reach the request with the digits it has in the file.
---@param path string
---@return any data, string? err
function M.decode(path)
  local text, err = require("slop.core.project").read_file(path)
  if not text then
    return nil, err
  end
  -- Keep JSON nulls, including trailing array elements, for interpolation.
  local ok, data = pcall(require("slop.modules.rest.vars").json_decode, text)
  if not ok then
    return nil, "invalid json in " .. path .. ": " .. tostring(data)
  end
  return data
end

---@param path string
---@return table?
local function read_json(path)
  local data, err = M.decode(path)
  if data == nil and err and not err:find("ENOENT", 1, true) then
    -- otherwise a typo (trailing comma...) only shows up later as "unresolved variables"
    local st = vim.uv.fs_stat(path)
    local version = st and (st.mtime.sec .. ":" .. st.size) or ""
    if reported[path] ~= version then
      reported[path] = version
      require("slop.core.log").scope("rest").warn("env file ignored: %s", err)
    end
  end
  return type(data) == "table" and data or nil
end

--- Directories from `root` down to `dir` (root first). `dir` outside `root` -> just { dir }.
---@param dir string
---@param root string
---@return string[]
local function chain(dir, root)
  local out = {}
  dir = vim.fs.normalize(dir, { expand_env = false })
  local cur = dir
  root = vim.fs.normalize(root, { expand_env = false })
  while true do
    table.insert(out, 1, cur)
    if cur == root then
      break
    end
    local parent = vim.fs.dirname(cur)
    if parent == cur or not vim.startswith(cur, root) then
      return { dir }
    end
    cur = parent
  end
  return out
end

--- Variables of env `name` for an .http file: root-most files first, so the closest file wins; in each
--- directory "$shared" (public file, then private) below the named env (public file, then private).
---@param http_file string
---@param root string
---@param name? string|false
---@return table<string, any> vars, string[] files, table<string, boolean> private  (private: the names whose
---  value comes from a private file)
function M.load(http_file, root, name)
  local vars, files, private = {}, {}, {}
  for _, dir in ipairs(chain(vim.fs.dirname(http_file), root)) do
    local datas = {}
    for _, fname in ipairs({ M.PUBLIC, M.PRIVATE }) do
      local path = vim.fs.joinpath(dir, fname)
      local data = vim.uv.fs_stat(path) and read_json(path)
      if data then
        files[#files + 1] = path
        datas[#datas + 1] = { data = data, private = fname == M.PRIVATE }
      end
    end
    -- the private file's "$shared" must not override the public file's named env
    for _, key in ipairs({ "$shared", name or nil }) do
      for _, d in ipairs(datas) do
        if type(d.data[key]) == "table" then
          for k, v in pairs(d.data[key]) do
            vars[k] = v
            private[k] = d.private or nil
          end
        end
      end
    end
  end
  return vars, files, private
end

--- Env names defined in the given env files ("$shared" excluded), sorted.
---@param files string[]
---@return string[]
function M.names(files)
  local seen, out = {}, {}
  for _, path in ipairs(files) do
    local data = read_json(path)
    for k, v in pairs(data or {}) do
      if type(k) == "string" and k ~= "$shared" and type(v) == "table" and not seen[k] then
        seen[k] = true
        out[#out + 1] = k
      end
    end
  end
  table.sort(out)
  return out
end

--- Nearest `filename` (".env") from the .http file's directory upward to the root.
---@param http_file string
---@param root string
---@param filename string|false
---@return table<string, string> vars, string? path
function M.dotenv(http_file, root, filename)
  if not filename or filename == "" then
    return {}, nil
  end
  local dirs = chain(vim.fs.dirname(http_file), root)
  for i = #dirs, 1, -1 do
    local path = vim.fs.joinpath(dirs[i], filename)
    if vim.uv.fs_stat(path) then
      local text = require("slop.core.project").read_file(path)
      return require("slop.modules.rest.vars").parse_dotenv(text or ""), path
    end
  end
  return {}, nil
end

return M
