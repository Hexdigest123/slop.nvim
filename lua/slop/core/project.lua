--- Project root and the project-local `<root>/.nvim/` folder.
---
---   project.root(buf?)                 -> "/path/to/repo"  (vim.fs.root(buf, markers) else cwd)
---   project.find_root(path)            -> the root of a path, or nil when no marker is found (no fallback)
---   project.dir("commit.md")           -> "<root>/.nvim/commit.md" (not created)
---   project.file("rules.md")           -> path if it exists, else nil
---   project.state("rest", "cookies.txt") -> "<root>/.nvim/state/rest/cookies.txt"
---        (creates .nvim/state/rest/ lazily and keeps "state/" in .nvim/.gitignore; never through a symlinked
---        state/ or state/<module>)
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

--- Root of a path: `vim.fs.root(path, root_markers)`, nil when no marker is found.
--- The directory is returned as it is named. vim.fs.root() expands `$NAME` in what it finds (vim.fs.find()
--- normalizes its matches): another directory, or none at all, when one is really called `$NAME`.
---@param path string
---@return string?
function M.find_root(path)
  local root = vim.fs.root(path, cfg().root_markers)
  if not root then
    return nil
  end
  root = vim.fs.normalize(root, { expand_env = false })
  if path:sub(1, 1) ~= "/" and vim.fn.getcwd() ~= "" then
    path = vim.fs.abspath(path)
  end
  path = vim.fs.normalize(path, { expand_env = false })
  if path == root or vim.startswith(path, root == "/" and root or (root .. "/")) then
    return root
  end
  -- no ancestor of `path`: the expanded form of one
  local expanded = vim.fs.normalize(root)
  if vim.fs.normalize(path) == expanded then
    return path
  end
  for dir in vim.fs.parents(path) do
    if vim.fs.normalize(dir) == expanded then
      return dir
    end
  end
  return root
end

--- Project root for a buffer: vim.fs.root(<buffer path>, root_markers), else the root of cwd, else cwd.
---@param buf? integer
---@return string
function M.root(buf)
  buf = (buf == nil or buf == 0) and vim.api.nvim_get_current_buf() or buf
  local root, path
  if vim.api.nvim_buf_is_valid(buf) then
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
  return vim.fs.joinpath(resolve_root(opts), cfg().dir, unpack(args))
end

--- `<root>/.nvim/<name>` if it exists (hand-written project files like commit.md, rules.md).
---@param name string
---@param opts? slop.project.Opts
---@return string?
function M.file(name, opts)
  local p = M.dir(opts or {}, name)
  return uv.fs_stat(p) and p or nil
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

--- .gitignore patterns (of `.nvim/.gitignore`) that cover the `state/` folder.
local IGNORES_STATE = {
  ["state"] = true,
  ["state/"] = true,
  ["/state"] = true,
  ["/state/"] = true,
  ["state/*"] = true,
  ["state/**"] = true,
  ["/state/*"] = true,
  ["/state/**"] = true,
  ["*"] = true,
  ["/*"] = true,
  ["**"] = true,
  ["**/*"] = true,
}

--- Keep `state/` ignored by `<nvim_dir>/.gitignore` (the last matching line decides, like in git: a later
--- `!state/` un-ignores it again).
local function ensure_gitignore(nvim_dir)
  local gi = vim.fs.joinpath(nvim_dir, ".gitignore")
  local st = uv.fs_lstat(gi)
  if not st or st.type == "link" then
    -- A link is replaced by a file of its own, never read: git does not follow a .gitignore that is a symbolic
    -- link, and a cloned repository may ship it as a link to a private file of the user, whose text would end up
    -- in a file that gets committed.
    M.write_file(gi, "state/\n")
    return
  end
  local text = st.type == "file" and M.read_file(gi) or nil
  if text == nil then
    return -- (a directory, not readable: left alone)
  end
  local ignored = false
  for line in text:gmatch("[^\n]+") do
    local l = vim.trim(line)
    if IGNORES_STATE[l] then
      ignored = true
    elseif l:sub(1, 1) == "!" and IGNORES_STATE[l:sub(2)] then
      ignored = false
    end
  end
  if not ignored then
    M.write_file(gi, text .. ((text == "" or text:sub(-1) == "\n") and "" or "\n") .. "state/\n")
  end
end

--- Path of a generated state file `<root>/.nvim/state/<module>/<file>` (or the module dir when `file` is nil).
--- Creates the directory lazily and keeps `state/` in `.nvim/.gitignore` (also when the folder was there already:
--- what slop generates, e.g. request history, must not end up in a commit). Raises when the directory cannot be
--- used: it cannot be created, or `state/` or `state/<module>` is a symbolic link (a cloned repository may ship
--- them as links to the user's own directories; state is only written into real directories of the project).
---@param module string
---@param file? string
---@param opts? slop.project.Opts
---@return string path
function M.state(module, file, opts)
  local nvim_dir = M.dir(opts or {})
  local state_dir = vim.fs.joinpath(nvim_dir, "state")
  local mod_dir = vim.fs.joinpath(state_dir, module)
  for _, dir in ipairs({ state_dir, mod_dir }) do
    local st = uv.fs_lstat(dir)
    if st and st.type ~= "directory" then
      error(("%s is %s, not a directory"):format(dir, st.type == "link" and "a symbolic link" or ("a " .. st.type)), 0)
    end
  end
  if not uv.fs_stat(mod_dir) then
    local ok, err = mkdirp(mod_dir)
    if not ok then
      error(err, 0)
    end
  end
  ensure_gitignore(nvim_dir)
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
  root = root or M.root()
  return vim.fs.relpath(root, path) or path
end

return M
