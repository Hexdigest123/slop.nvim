--- todo: project-wide search (rg, else git grep, else an async Lua walk). Every backend only pre-filters
--- lines with the same regex; the Lua matcher (keywords.match) then extracts the hits. All backends skip the
--- same files where they can: ignored ones (git), hidden entries, node_modules, files over 1 MiB, binary files
--- (see :h slop-todo-search for what still differs).
local M = {}

local uv = vim.uv

---@class slop.todo.Result
---@field path string      absolute path
---@field lnum integer     1-based
---@field col integer      1-based byte column of the keyword
---@field line string
---@field keyword string
---@field group string     keyword group name
---@field author? string
---@field message string

---@class slop.todo.SearchOpts
---@field keywords? string[]                 group names / aliases (nil = all)
---@field root? string                       default: core.project root of the current buffer
---@field backend? "auto"|"rg"|"git"|"lua"   default: config search.backend

---@class slop.todo.Search
---@field cancelled boolean
---@field cancel fun()   stop the search: its process is killed and its callback is not called
---@field proc? vim.SystemObj

local MAX_FILE = 1024 * 1024
local LUA_BUDGET_MS = 8
local SKIP_DIRS = { node_modules = true }

--- Paths (relative to the root) no backend searches: hidden entries and node_modules, at any depth.
---@param rel string
---@return boolean
local function skipped(rel)
  for part in rel:gsub("^%./", ""):gmatch("[^/]+") do
    if part:sub(1, 1) == "." or SKIP_DIRS[part] then
      return true
    end
  end
  return false
end

--- A normalized absolute path. Never through the environment: a file may be called "$HOME.lua" or "posts.$id.tsx",
--- and vim.fs.normalize() would put the variable's value there.
---@param path string
---@return string
local function normalize(path)
  return vim.fs.normalize(path, { expand_env = false })
end

--- The root a search runs in: `root` (absolute, "~" expanded) or the project root of the current buffer.
---@param root? string
---@return string
function M.root(root)
  if not root then
    return require("slop.core.project").root()
  end
  return normalize(vim.fn.fnamemodify(root, ":p"))
end

--- `path` relative to `root` (both normalized), nil outside of it. (vim.fs.relpath() expands "$NAME" in both.)
---@param root string
---@param path string
---@return string?
function M.relative(root, path)
  local prefix = root:sub(-1) == "/" and root or root .. "/"
  if path:sub(1, #prefix) == prefix then
    return path:sub(#prefix + 1)
  end
  return nil
end

--- Backend actually used for `want` in `root`.
---@param want string
---@param root string
---@return "rg"|"git"|"lua"
function M.backend(want, root)
  if want == "rg" or want == "git" or want == "lua" then
    return want
  end
  if vim.fn.executable("rg") == 1 then
    return "rg"
  end
  if vim.fn.executable("git") == 1 and vim.fs.root(root, ".git") then
    return "git"
  end
  return "lua"
end

--- Results of one matched line.
---@param out slop.todo.Result[]
---@param path string
---@param lnum integer
---@param line string
---@param words table<string, slop.todo.Group>
local function add(out, path, lnum, line, words)
  for _, m in ipairs(require("slop.modules.todo.keywords").match(line, words)) do
    out[#out + 1] = {
      path = path,
      lnum = lnum,
      col = m.col + 1,
      line = line,
      keyword = m.keyword,
      group = m.group.name,
      author = m.author,
      message = m.message,
    }
  end
end

---@param a slop.todo.Result
---@param b slop.todo.Result
local function order(a, b)
  if a.lnum ~= b.lnum then
    return a.lnum < b.lnum
  end
  return a.col < b.col
end

--- Collects results per file and hands them out sorted by path, line, column. Every backend reports a file's lines
--- in order, so sorting the files is enough (one table.sort() over 50 000 results blocks for a few 100 ms).
---@param words table<string, slop.todo.Group>
local function collector(words)
  local files = {} ---@type table<string, {list: slop.todo.Result[], last: integer, sorted: boolean}>
  local paths = {} ---@type string[]
  local C = {}

  ---@param path string  absolute, normalized
  ---@param lnum integer
  ---@param line string
  function C.add(path, lnum, line)
    local f = files[path]
    if not f then
      f = { list = {}, last = 0, sorted = true }
      files[path], paths[#paths + 1] = f, path
    end
    if lnum < f.last then
      f.sorted = false
    end
    f.last = lnum
    add(f.list, path, lnum, line, words)
  end

  ---@return slop.todo.Result[]
  function C.results()
    table.sort(paths)
    local out = {}
    for _, path in ipairs(paths) do
      local f = files[path]
      if not f.sorted then
        table.sort(f.list, order)
      end
      for _, r in ipairs(f.list) do
        out[#out + 1] = r
      end
    end
    return out
  end

  return C
end

--- The file a grep record names. A name may hold a line break, and rg prints lines that are no record (a warning
--- about a binary file): what precedes the NUL back to the previous record is the name, minus leading lines that do
--- not belong to an existing file.
---@param root string
---@param raw string
---@return string path  absolute, normalized
local function record_path(root, raw)
  local function abs(p)
    return normalize(p:sub(1, 1) == "/" and p or vim.fs.joinpath(root, (p:gsub("^%./", ""))))
  end
  local rest = raw
  while true do
    local path = abs(rest)
    local nl = rest:find("\n", 1, true)
    if not nl or uv.fs_stat(path) then
      return path
    end
    rest = rest:sub(nl + 1)
  end
end

--- Parser of NUL-separated grep output: `path\0lnum:text` (rg --null) or `path\0lnum\0text` (git grep -z), one
--- record per line. Returns a function that parses up to `budget_ms` (nil: everything) and says whether it is done.
---@param stdout string
---@param root string
---@param words table<string, slop.todo.Group>
---@return fun(budget_ms?: number): boolean done, fun(): slop.todo.Result[] results
local function parser(stdout, root, words)
  -- not line by line: a file name may contain a line break
  local records = stdout:gmatch("([^%z]-)%z(%d+)[:%z]([^\n]*)\n?")
  local found = collector(words)
  local resolved = {} ---@type table<string, string>  name as printed -> path
  local function step(budget_ms)
    local deadline = budget_ms and uv.hrtime() + budget_ms * 1e6
    local n = 0
    for raw, lnum, text in records do
      local path = resolved[raw]
      if not path then
        path = record_path(root, raw)
        resolved[raw] = path
      end
      found.add(path, tonumber(lnum) --[[@as integer]], (text:gsub("\r$", "")))
      n = n + 1
      if deadline and n % 32 == 0 and uv.hrtime() >= deadline then
        return false
      end
    end
    return true
  end
  return step, found.results
end

--- Parse NUL-separated grep output (see parser()).
---@param stdout string
---@param root string
---@param words table<string, slop.todo.Group>
---@return slop.todo.Result[]
function M.parse(stdout, root, words)
  local step, results = parser(stdout, root, words)
  step()
  return results()
end

--- Command line of a grep backend.
---@param backend "rg"|"git"
---@param words table<string, any>
---@param args string[]  extra rg arguments (config search.args)
---@return string[]
function M.cmd(backend, words, args)
  local rg, ere = require("slop.modules.todo.keywords").patterns(words)
  if backend == "rg" then
    -- --no-config: a RIPGREP_CONFIG_PATH with --column/--trim/--max-columns would change the parsed output
    local cmd = { "rg", "--no-config", "--color=never", "--no-heading", "--with-filename", "--line-number" }
    vim.list_extend(cmd, { "--null", "--max-filesize=" .. MAX_FILE, "--glob=!node_modules" })
    vim.list_extend(cmd, args or {})
    vim.list_extend(cmd, { "-e", rg, "--", "." })
    return cmd
  end
  -- grep.column / grep.fullName in the user's git config would change the parsed output too
  local git = { "git", "-c", "grep.column=false", "-c", "grep.fullName=false", "grep", "--untracked", "-I", "-n" }
  return vim.list_extend(git, { "-z", "--no-color", "-E", "-e", ere })
end

--- git grep has no hidden / node_modules / size rules: drop what rg and the Lua walk skip.
---@param results slop.todo.Result[]
---@param root string
---@return slop.todo.Result[]
local function filter(results, root)
  local drop = {} ---@type table<string, boolean>
  return vim.tbl_filter(function(r)
    if drop[r.path] == nil then
      local stat = uv.fs_stat(r.path)
      drop[r.path] = skipped(M.relative(root, r.path) or r.path) or (stat ~= nil and stat.size > MAX_FILE)
    end
    return not drop[r.path]
  end, results)
end

--- Files git searches (tracked + untracked, minus ignored), relative to `root`; nil outside a repository.
---@param root string
---@param job slop.todo.Search
---@param cb fun(files: string[]?)
local function git_files(root, job, cb)
  if vim.fn.executable("git") ~= 1 or not vim.fs.root(root, ".git") then
    return vim.schedule(function()
      cb(nil)
    end)
  end
  local cmd = { "git", "ls-files", "--cached", "--others", "--exclude-standard", "-z" }
  local ok, proc = pcall(vim.system, cmd, { cwd = root }, function(res)
    vim.schedule(function()
      if res.code ~= 0 then
        return cb(nil)
      end
      local seen, files = {}, {} -- unmerged paths are listed once per stage
      for _, f in ipairs(vim.split(res.stdout or "", "\0", { plain = true, trimempty = true })) do
        if not seen[f] then
          seen[f], files[#files + 1] = true, f
        end
      end
      cb(files)
    end)
  end)
  if ok then
    job.proc = proc
  else
    vim.schedule(function()
      cb(nil)
    end)
  end
end

--- Async Lua walk of `root` (hidden entries and node_modules skipped, binary and > 1 MiB files skipped),
--- a time-sliced batch per main-loop tick. Inside a git repository only the files git lists are read, so
--- ignored files are skipped like with rg / git grep.
---@param root string
---@param words table<string, slop.todo.Group>
---@param job slop.todo.Search
---@param cb fun(results: slop.todo.Result[])
local function walk(root, words, job, cb)
  local found = collector(words)
  local quick = {}
  for w in pairs(words) do
    quick[#quick + 1] = w
  end
  local function scan(rel)
    if skipped(rel) then
      return
    end
    local path = vim.fs.joinpath(root, rel)
    local stat = uv.fs_lstat(path) -- links are not followed (rg neither)
    if not stat or stat.type ~= "file" or stat.size > MAX_FILE or stat.size == 0 then
      return
    end
    local f = io.open(path, "rb")
    if not f then
      return
    end
    local data = f:read("*a") or ""
    f:close()
    if data:sub(1, 8000):find("%z") then
      return
    end
    local any = false
    for _, w in ipairs(quick) do
      if data:find(w, 1, true) then
        any = true
        break
      end
    end
    if not any then
      return
    end
    local lnum = 0
    for line in vim.gsplit(data, "\n", { plain = true }) do
      lnum = lnum + 1
      if line:find("[:(]") then
        found.add(path, lnum, (line:gsub("\r$", "")))
      end
    end
  end
  git_files(root, job, function(files)
    local iter
    if files then
      local i = 0
      iter = function()
        i = i + 1
        return files[i], "file"
      end
    else
      iter = vim.fs.dir(root, {
        depth = 64,
        skip = function(name)
          return not skipped(name)
        end,
      })
    end
    local function step()
      if job.cancelled then
        return -- (a walk of a big tree goes on for minutes)
      end
      local deadline = uv.hrtime() + LUA_BUDGET_MS * 1e6
      while uv.hrtime() < deadline do
        local ok, rel, kind = pcall(iter)
        if not ok or not rel then
          return cb(found.results())
        end
        if kind == "file" then
          scan(rel)
        end
      end
      vim.schedule(step)
    end
    step()
  end)
end

--- Search the project for todos (async). `cb` runs on the main loop with sorted results (+ error message), unless
--- the search was cancelled (`cancel()` of the returned handle) before.
---@param opts slop.todo.SearchOpts
---@param words table<string, slop.todo.Group>
---@param cb fun(results: slop.todo.Result[], err?: string)
---@return slop.todo.Search
function M.run(opts, words, cb)
  local cfg = require("slop.config").get("todo")
  local root = M.root(opts.root)
  local backend = M.backend(opts.backend or cfg.search.backend, root)
  local job = { cancelled = false } ---@type slop.todo.Search
  function job.cancel()
    job.cancelled = true
    if job.proc then
      -- rg over a big tree (a root that fell back to $HOME) runs on for minutes, for results nobody waits for
      pcall(job.proc.kill, job.proc, "sigterm")
    end
  end
  local function done(results, err)
    if not job.cancelled then
      cb(results, err)
    end
  end
  if next(words) == nil then
    vim.schedule(function()
      done({})
    end)
    return job
  end
  if backend == "lua" then
    walk(root, words, job, done)
    return job
  end
  local cmd = M.cmd(backend, words, cfg.search.args)
  -- LC_ALL=C: git's [:alnum:] is locale-aware ("éTODO:" would not match), keywords.match's %w is not
  local env = backend == "git" and { LC_ALL = "C" } or nil
  local ok, proc = pcall(vim.system, cmd, { cwd = root, text = true, env = env }, function(res)
    vim.schedule(function()
      if job.cancelled then
        return
      end
      job.proc = nil
      local step, results = parser(res.stdout or "", root, words)
      -- a slice per main-loop tick: tens of thousands of matches take a few 100 ms to parse
      local function parse()
        if job.cancelled then
          return
        end
        if not step(LUA_BUDGET_MS) then
          return vim.schedule(parse)
        end
        local list = results()
        -- rg: 1 = no match, 2 = error (partial output still counts); git grep: 1 = no match, 128 = not a repo
        if #list == 0 and res.code ~= 0 and res.code ~= 1 then
          if backend == "git" then
            return walk(root, words, job, done)
          end
          local msg = vim.trim(res.stderr or "")
          return done({}, ("%s failed (exit %d)%s"):format(cmd[1], res.code, msg ~= "" and ": " .. msg or ""))
        end
        done(backend == "git" and filter(list, root) or list)
      end
      parse()
    end)
  end)
  if ok then
    job.proc = proc
  else
    vim.schedule(function()
      done({}, tostring(proc))
    end)
  end
  return job
end

return M
