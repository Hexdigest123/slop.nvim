--- Project root, the project-local `<root>/.nvim/` folder and optional `~/.nvim/` settings.
---
---   project.root(buf?)                 -> "/path/to/repo"  (vim.fs.root(buf, markers) else cwd)
---   project.find_root(path)            -> the root of a path, or nil when no marker is found (no fallback)
---   project.dir("commit.md")           -> "<root>/.nvim/commit.md" (not created)
---   project.file("rules.md")           -> path if it exists, else nil
---   project.global_file("rules.md")    -> "~/.nvim/rules.md" if it exists, else nil
---   project.state("rest", "cookies.txt") -> "<root>/.nvim/state/rest/cookies.txt"
---        (creates .nvim/state/rest/ lazily and ignores generated files via .nvim/state/.gitignore)
---   project.read_json(path) / project.write_json(path, data)  (atomic: temp file + rename)
---@class slop.project
local M = {}

local uv = vim.uv

---@class slop.project.Opts
---@field buf? integer   buffer whose root to use (default: current)
---@field root? string   explicit root (skips detection)

local function cfg()
  return require("slop.config").get("project")
end

--- Normalize a buffer name into a filesystem path (handles oil:// and fugitive://).
---@param name string
---@return string?
local function buf_path(name)
  if name == "" then
    return nil
  end
  local oil = name:match("^oil://(.*)$")
  if oil then
    return oil
  end
  local fug = name:match("^fugitive://(.-)/%.git//")
  if fug then
    return fug
  end
  if name:match("^%a[%w+.-]*://") then
    return nil
  end
  return name
end

--- Iterate literal filenames. Neovim 0.12's vim.fs.dir() always expands
--- `$NAME` in its starting directory, even when it came from a buffer.
---@param root string
---@param opts? {depth?: integer, skip?: fun(name: string): boolean}
---@return fun(): string?, string?
function M.entries(root, opts)
  if not root:find("$", 1, true) then
    return vim.fs.dir(root, opts)
  end
  if vim.fn.has("nvim-0.13") == 1 then
    return vim.fs.dir(root, vim.tbl_extend("force", opts or {}, { plain = true }))
  end
  local depth, skip = opts and opts.depth or 1, opts and opts.skip
  return coroutine.wrap(function()
    -- Match vim.fs.dir's breadth-first order, including for callers that
    -- stop after a file count or time limit.
    local dirs = { { "", 1 } }
    for _, dir in ipairs(dirs) do
      local prefix, level = unpack(dir)
      local scan = uv.fs_scandir(vim.fs.joinpath(root, prefix))
      while scan do
        local name, kind = uv.fs_scandir_next(scan)
        if not name then
          break
        end
        local rel = prefix .. name
        coroutine.yield(rel, kind)
        if kind == "directory" and level < depth and (not skip or skip(rel) ~= false) then
          dirs[#dirs + 1] = { rel .. "/", level + 1 }
        end
      end
    end
  end)
end

--- Root of a path, nil when no marker is found. vim.fs.root() normalizes
--- its result with environment expansion; that can even turn the matched
--- directory into a different ancestor. Check markers literally in this case.
---@param path string
---@param markers? (string|string[]|function)[]  default: project.root_markers
---@return string?
function M.find_root(path, markers)
  markers = markers or cfg().root_markers
  path = vim.fs.abspath(path)
  if not path:find("$", 1, true) then
    return vim.fs.root(path, markers)
  end
  path = vim.fs.normalize(path, { expand_env = false })
  for _, marker in ipairs(markers) do
    for dir in vim.fs.parents(vim.fs.joinpath(path, "x")) do
      if type(marker) == "function" then
        for name in M.entries(dir) do
          if marker(name, dir) then
            return dir
          end
        end
      else
        for _, name in ipairs(type(marker) == "table" and marker or { marker }) do
          if uv.fs_lstat(vim.fs.joinpath(dir, name)) then
            return dir
          end
        end
      end
    end
  end
end

--- Project root for a buffer: vim.fs.root(<buffer path>, root_markers), else the root of cwd, else cwd.
---@param buf? integer
---@return string
function M.root(buf)
  buf = (buf == nil or buf == 0) and vim.api.nvim_get_current_buf() or buf
  local root, path
  if vim.api.nvim_buf_is_valid(buf) and vim.bo[buf].buftype ~= "help" then
    path = buf_path(vim.api.nvim_buf_get_name(buf))
    -- a relative name counts only for a normal buffer (the name of a special buffer is no file name unless it
    -- looks like one), and not when the cwd is gone: vim.fs.root() resolves it against the cwd and asserts then
    if path and path:sub(1, 1) ~= "/" and (vim.bo[buf].buftype ~= "" or vim.fn.getcwd() == "") then
      path = nil
    end
    if path then
      root = M.find_root(path)
    end
  end
  if not root then
    local cwd = vim.fn.getcwd()
    if cwd ~= "" then
      root = M.find_root(cwd) or cwd
    else
      -- the working directory was removed under Neovim (getcwd() is "", vim.fs.root() would assert): the
      -- directory of the buffer's file, else the home directory
      root = path and vim.fs.dirname(path) or uv.os_homedir() or "/"
    end
  end
  -- (a real path: `$NAME` in it is no environment variable)
  return vim.fs.normalize(root, { expand_env = false })
end

local function resolve_root(opts)
  return opts and opts.root or M.root(opts and opts.buf)
end

--- Path inside `<root>/<project.dir>/`. A leading table argument is slop.project.Opts.
--- Nothing is created.
---@param ... string|slop.project.Opts
---@return string
function M.dir(...)
  local args = { ... }
  local opts = nil
  if type(args[1]) == "table" then
    opts = table.remove(args, 1)
  end
  local path = vim.fs.joinpath(resolve_root(opts), cfg().dir, unpack(args))
  return vim.fs.normalize(path, { expand_env = false })
end

--- The user opts in by creating ~/.nvim. project.dir only changes the project folder.
---@return string?
function M.global_dir()
  local home = uv.os_homedir()
  if home and home ~= "" then
    local dir = vim.fs.joinpath(vim.fs.normalize(home, { expand_env = false }), ".nvim")
    local st = uv.fs_lstat(dir)
    return st and st.type == "directory" and dir or nil
  end
end

--- The cwd fallback can be the home directory, including through another name.
---@param dir string
---@return boolean
function M.is_home(dir)
  local home = uv.os_homedir()
  if not home or home == "" then
    return false
  end
  local real = uv.fs_realpath(dir)
  return dir == home or (real ~= nil and real == uv.fs_realpath(home))
end

-- A checkout can supply links at any component, including the first directory
-- of a nested project.dir. The root itself may have been opened through a link.
local function checked_subdir(root, dir)
  if type(dir) ~= "string" or dir == "" or dir:match("^[/\\]") or dir:match("^%a:") or dir:find("%z") then
    return nil, "expected a relative project directory"
  end
  local path = root
  for part in dir:gmatch("[^/\\]+") do
    if part == ".." then
      return nil, "project directory cannot contain '..'"
    elseif part ~= "." then
      local parent = path
      path = vim.fs.joinpath(parent, part)
      local st, err, code = uv.fs_lstat(path)
      if st and st.type ~= "directory" then
        local kind = st.type == "link" and "a symbolic link" or ("a " .. st.type)
        return nil, ("%s is %s, not a directory"):format(path, kind)
      elseif not st and code ~= "ENOENT" then
        return nil, err
      elseif not st and part == ".nvim" and M.is_home(parent) then
        return nil, "create ~/.nvim yourself before using it as a project folder"
      end
    end
  end
  return path
end

--- Validate project.dir before reading or creating project-local files.
---@param opts? slop.project.Opts
---@return string? dir, string? err
function M.checked_dir(opts)
  return checked_subdir(resolve_root(opts), cfg().dir)
end

-- A regular file below a checked directory, with no links along the way.
local function checked_file(dir, name)
  if not dir or type(name) ~= "string" or name:find("%z") or name:match("^[/\\]") or name:match("^%a:") then
    return
  end
  local parent, file = name:match("^(.*[/\\])([^/\\]+)$")
  if parent then
    dir = checked_subdir(dir, parent)
  end
  if not dir then
    return
  end
  local path = vim.fs.joinpath(dir, file or name)
  local st = uv.fs_lstat(path)
  return st and st.type == "file" and path or nil
end

---@param name string
---@param opts? slop.project.Opts
---@return string?
function M.file(name, opts)
  return checked_file(M.checked_dir(opts), name)
end

---@param name string
---@return string?
function M.global_file(name)
  return checked_file(M.global_dir(), name)
end

---@param path string
---@return boolean ok, string? err
local function mkdirp(path)
  local ok, err = pcall(vim.fn.mkdir, path, "p")
  if not ok then
    return false, (tostring(err):gsub("^Vim:", ""))
  end
  return true
end

-- Keep the ignore file inside generated state so it also ignores itself.
-- An untracked parent .gitignore would be removed by `git stash -u` and
-- recreating it before `stash pop` would block restoration of the stash.
local function ensure_gitignore(state_dir)
  local path = vim.fs.joinpath(state_dir, ".gitignore")
  local st, err, code = uv.fs_lstat(path)
  if not st and code ~= "ENOENT" then
    error(err, 0)
  end
  local text = ""
  if st and st.type == "file" then
    text, err = M.read_file(path)
    if not text then
      error(err, 0)
    end
    if text:match("^%*%s*$") or text:match("\n%*%s*$") then
      return
    end
  elseif st and st.type ~= "link" then
    error("expected a regular file at " .. path, 0)
  end
  -- write_file replaces a link without reading or writing its target.
  local ok
  ok, err = M.write_file(path, text .. ((text == "" or text:sub(-1) == "\n") and "" or "\n") .. "*\n")
  if not ok then
    error(err, 0)
  end
end

--- Path of a generated state file `<root>/.nvim/state/<module>/<file>` (or the module dir when `file` is nil).
--- Creates the directory lazily and keeps `*` in `.nvim/state/.gitignore` (also when the folder was there already:
--- what slop generates, e.g. request history, must not end up in a commit). Raises when the directory cannot be
--- used: it cannot be created, or `state/` or `state/<module>` is a symbolic link (a cloned repository may ship
--- them as links to the user's own directories; state is only written into real directories of the project).
---@param module string
---@param file? string
---@param opts? slop.project.Opts
---@return string path
function M.state(module, file, opts)
  local dir, err = M.checked_dir(opts)
  if not dir then
    error(err, 0)
  end
  if type(module) ~= "string" or not module:match("^[%w_%.%-]+$") or module == "." or module == ".." then
    error("invalid state module name", 0)
  end
  if file and (file == "." or file == ".." or file:find("[/\\%z]")) then
    error("invalid state filename", 0)
  end
  local state_dir = vim.fs.joinpath(dir, "state")
  local mod_dir, why = checked_subdir(dir, "state/" .. module)
  if not mod_dir then
    error(why, 0)
  end
  if not uv.fs_stat(mod_dir) then
    local ok, mkdir_err = mkdirp(mod_dir)
    if not ok then
      error(mkdir_err, 0)
    end
  end
  ensure_gitignore(state_dir)
  return file and vim.fs.joinpath(mod_dir, file) or mod_dir
end

--- Read a whole file.
---@param path string
---@return string? text, string? err
function M.read_file(path)
  local fd, err = uv.fs_open(path, "r", 438)
  if not fd then
    return nil, err
  end
  local stat = uv.fs_fstat(fd)
  local data = stat and uv.fs_read(fd, stat.size, 0) or nil
  uv.fs_close(fd)
  if not data then
    return nil, "read failed: " .. path
  end
  return data
end

--- Atomically write a file: write `<path>.tmp.<pid>.<n>`, fsync, rename over `path`. Creates parent dirs.
--- An existing file keeps its permissions. A symlink at `path` is replaced, never written through: a cloned
--- repository may ship `.nvim/state/...` links pointing at the user's files.
--- `path` is only replaced when every byte reached the temp file (a short write: disk full, quota) and fsync and
--- close succeeded; otherwise the temp file is removed and the old file stays as it was.
---@param path string
---@param text string
---@return boolean ok, string? err
function M.write_file(path, text)
  local dir = vim.fs.dirname(path)
  if not uv.fs_stat(dir) then
    local ok, err = mkdirp(dir)
    if not ok then
      return false, err
    end
  end
  local old = uv.fs_lstat(path)
  old = old and old.type == "file" and old or nil
  local mode = old and old.mode % 512 or 420 -- the permission bits
  local tmp = ("%s.tmp.%d.%d"):format(path, uv.os_getpid(), uv.hrtime())
  local fd, err = uv.fs_open(tmp, "w", mode)
  if not fd then
    return false, err
  end
  ---@param e? string
  ---@param closed? boolean
  local function fail(e, closed)
    if not closed then
      uv.fs_close(fd)
    end
    uv.fs_unlink(tmp)
    return false, e or ("write failed: " .. path)
  end
  if old then
    -- the exact mode (open() applies the umask): a file made private (0600) must not come back readable
    uv.fs_fchmod(fd, mode)
  end
  local written = 0
  while written < #text do
    local n, werr = uv.fs_write(fd, written == 0 and text or text:sub(written + 1), written)
    if not n or n <= 0 then
      return fail(werr or ("short write: " .. path))
    end
    written = written + n
  end
  local sok, serr, scode = uv.fs_fsync(fd)
  -- (a filesystem without fsync is no write error)
  if not sok and scode ~= "EINVAL" and scode ~= "ENOTSUP" and scode ~= "ENOSYS" then
    return fail(serr)
  end
  local cok, cerr = uv.fs_close(fd)
  if not cok then
    return fail(cerr, true)
  end
  local rok, rerr = uv.fs_rename(tmp, path)
  if not rok then
    uv.fs_unlink(tmp)
    return false, rerr
  end
  return true
end

--- Decode a JSON file. Missing file -> nil, "ENOENT..." ; invalid JSON -> nil, err.
---@param path string
---@return any data, string? err
function M.read_json(path)
  local text, err = M.read_file(path)
  if not text then
    return nil, err
  end
  local ok, data = pcall(vim.json.decode, text, { luanil = { object = true, array = true } })
  if not ok then
    return nil, "invalid json in " .. path .. ": " .. tostring(data)
  end
  return data
end

--- Encode and atomically write JSON (pretty, sorted keys).
---@param path string
---@param data any
---@return boolean ok, string? err
function M.write_json(path, data)
  local ok, text = pcall(vim.json.encode, data, { indent = "  ", sort_keys = true })
  if not ok then
    return false, tostring(text)
  end
  return M.write_file(path, text .. "\n")
end

--- Path relative to the root (for display); unchanged if outside.
---@param path string
---@param root? string
---@return string
function M.relpath(path, root)
  root = vim.fs.normalize(vim.fs.abspath(root or M.root()), { expand_env = false })
  local target = vim.fs.normalize(vim.fs.abspath(path), { expand_env = false })
  if target == root then
    return "."
  end
  local prefix = root:sub(-1) == "/" and root or root .. "/"
  return vim.startswith(target, prefix) and target:sub(#prefix + 1) or path
end

return M
