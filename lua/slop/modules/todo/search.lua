--- todo: project-wide search (rg, else git grep, else an async Lua walk). Every backend only pre-filters
--- lines with the same regex; the Lua matcher (keywords.scan) then extracts the hits. All backends skip the
--- same files where they can: ignored ones (git), hidden entries, node_modules, files over 1 MiB, binary files
--- (see :h slop-todo-search for what still differs).
local M = {}

local uv = vim.uv
local keywords = require("slop.modules.todo.keywords")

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
---@field author? string                     exact, case-sensitive author inside parentheses
---@field changed? boolean                   only changed and untracked files in this Git worktree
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
---@param author? string
local function add(out, path, lnum, line, words, author)
  if lnum == 1 then
    line = line:gsub("^\239\187\191", "") -- Neovim and rg strip the UTF-8 BOM; git grep and the Lua walk keep it.
  end
  keywords.scan(line, words, function(start, after, word, group, who)
    if not author or author == who then
      out[#out + 1] = keywords.with_message({
        path = path,
        lnum = lnum,
        col = start,
        line = line,
        keyword = word,
        group = group.name,
        author = who,
      }, line, after)
    end
  end)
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
---@param author? string
local function collector(words, author)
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
    add(f.list, path, lnum, line, words, author)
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

--- Apply per-file filters before allocating matches. git grep has no size limit, so a single excluded
--- bundle could otherwise produce hundreds of thousands of results that are immediately discarded.
local function include_path(root, path, backend, changed)
  local rel = M.relative(root, path)
  if changed and not changed[rel] then
    return false
  end
  if backend == "git" then
    local stat = uv.fs_stat(path)
    return not skipped(rel or path) and (not stat or stat.size <= MAX_FILE)
  end
  return true
end

--- Parser of NUL-separated grep output: `path\0lnum:text` (rg --null) or `path\0lnum\0text` (git grep -z), one
--- record per line. Returns a function that parses up to `budget_ms` (nil: everything) and says whether it is done.
---@param stdout string
---@param root string
---@param words table<string, slop.todo.Group>
---@param author? string
---@param changed? table<string, boolean>  relative paths from Git
---@param backend? "rg"|"git"
---@return fun(budget_ms?: number): boolean done, fun(): slop.todo.Result[] results
local function parser(stdout, root, words, author, changed, backend)
  -- not line by line: a file name may contain a line break
  local records = stdout:gmatch("([^%z]-)%z(%d+)[:%z]([^\n]*)\n?")
  local found = collector(words, author)
  local resolved = {} ---@type table<string, string|false>  name as printed -> path, false if excluded
  local function step(budget_ms)
    local deadline = budget_ms and uv.hrtime() + budget_ms * 1e6
    for raw, lnum, text in records do
      local path = resolved[raw]
      if path == nil then
        path = record_path(root, raw)
        if not include_path(root, path, backend, changed) then
          path = false
        end
        resolved[raw] = path
      end
      if path then
        found.add(path, tonumber(lnum) --[[@as integer]], (text:gsub("\r$", "")))
      end
      -- One record can be a whole minified file. Yield before starting another expensive match.
      if deadline and uv.hrtime() >= deadline then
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
  local rg, ere = keywords.patterns(words)
  if backend == "rg" then
    -- --no-config: a RIPGREP_CONFIG_PATH with --column/--trim/--max-columns would change the parsed output
    local cmd = { "rg", "--no-config", "--color=never", "--no-heading", "--with-filename", "--line-number" }
    vim.list_extend(cmd, { "--null", "--no-messages", "--max-filesize=" .. MAX_FILE, "--glob=!node_modules" })
    vim.list_extend(cmd, args or {})
    vim.list_extend(cmd, { "-e", rg, "--", "." })
    return cmd
  end
  -- grep.column / grep.fullName in the user's git config would change the parsed output too
  local git = { "git", "-c", "grep.column=false", "-c", "grep.fullName=false", "grep", "--untracked", "-I", "-n" }
  return vim.list_extend(git, { "-z", "--no-color", "-E", "-e", ere })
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
      job.proc = nil
      if job.cancelled then
        return
      end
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

M.NO_WORKTREE = "changed requires a Git worktree"

--- Porcelain paths are relative to the repository even when the search starts in a subdirectory.
--- Keep Git output binary: names can include CR/LF. --no-renames gives one path per record; a rename's
--- deleted side cannot match a file on disk. Never interpolate a path into a command or a glob.
---@param root string
---@param job slop.todo.Search
---@param cb fun(paths?: table<string, boolean>, err?: string)
local function changed_files(root, job, cb)
  local function git(args, next_step)
    local opts = { cwd = root, env = { GIT_OPTIONAL_LOCKS = "0", LC_ALL = "C" } }
    local on_result = vim.schedule_wrap(function(res)
      job.proc = nil
      if job.cancelled then
        return
      end
      if res.code ~= 0 then
        local err = vim.trim(res.stderr or "")
        if err:find("not a git repository", 1, true) or err:find("must be run in a work tree", 1, true) then
          return cb(nil, M.NO_WORKTREE)
        end
        return cb(nil, "git " .. args[2] .. " failed: " .. err)
      end
      next_step(res.stdout or "")
    end)
    local ok, proc = pcall(vim.system, args, opts, on_result)
    if ok then
      job.proc = proc
    else
      vim.schedule(function()
        if not job.cancelled then
          cb(nil, "changed requires Git: " .. tostring(proc))
        end
      end)
    end
  end
  git({ "git", "rev-parse", "--show-prefix" }, function(output)
    local prefix = output:gsub("\r?\n$", "")
    local cmd = { "git", "status", "--porcelain=v1", "-z", "--no-renames", "--untracked-files=all", "--", "." }
    git(cmd, function(data)
      local paths, records = {}, data:gmatch("([^%z]+)%z")
      local function step()
        if job.cancelled then
          return
        end
        local deadline = uv.hrtime() + LUA_BUDGET_MS * 1e6
        for record in records do
          if record:sub(4, 3 + #prefix) == prefix then
            paths[record:sub(4 + #prefix)] = true
          end
          if uv.hrtime() >= deadline then
            vim.defer_fn(step, 1)
            return
          end
        end
        cb(paths)
      end
      step()
    end)
  end)
end

--- Async Lua walk of `root` (hidden entries and node_modules skipped, binary and > 1 MiB files skipped),
--- a time-sliced batch per main-loop tick. Inside a git repository only the files git lists are read, so
--- ignored files are skipped like with rg / git grep.
---@param root string
---@param words table<string, slop.todo.Group>
---@param job slop.todo.Search
---@param cb fun(results: slop.todo.Result[])
---@param author? string
---@param changed? table<string, boolean>
local function walk(root, words, job, cb, author, changed)
  local found = collector(words, author)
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
  local function start(files)
    local iter
    if changed then
      local rel
      iter = function()
        rel = next(changed, rel)
        return rel, "file"
      end
    elseif files then
      local i = 0
      iter = function()
        i = i + 1
        return files[i], "file"
      end
    else
      iter = require("slop.core.project").entries(root, {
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
      vim.defer_fn(step, 1)
    end
    step()
  end
  if changed then
    start()
  else
    git_files(root, job, start)
  end
end

local function grep(root, backend, args, words, job, done, author, changed)
  local cmd = M.cmd(backend, words, args)
  -- LC_ALL=C: git's [:alnum:] is locale-aware ("éTODO:" would not match), keywords.match's %w is not
  local env = backend == "git" and { LC_ALL = "C" } or nil
  local ok, proc = pcall(vim.system, cmd, { cwd = root, env = env }, function(res)
    vim.schedule(function()
      if job.cancelled then
        return
      end
      job.proc = nil
      local step, results = parser(res.stdout or "", root, words, author, changed, backend)
      -- a slice per main-loop tick: tens of thousands of matches take a few 100 ms to parse
      local function parse()
        if job.cancelled then
          return
        end
        if not step(LUA_BUDGET_MS) then
          -- A timer lets libuv service other work between slices even if Neovim drains its schedule queue.
          vim.defer_fn(parse, 1)
          return
        end
        local list = results()
        -- rg: 1 = no match, 2 = error (partial output still counts); git grep: 1 = no match, 128 = not a repo
        if #list == 0 and res.code ~= 0 and res.code ~= 1 then
          if backend == "git" then
            return walk(root, words, job, done, author, changed)
          end
          local msg = vim.trim(res.stderr or "")
          -- --no-messages suppresses traversal errors (e.g. an unreadable subdirectory) but rg can
          -- still exit 2. A bad regex, glob or flag emits a diagnostic even with --no-messages.
          if res.code == 2 and msg == "" then
            return done({})
          end
          return done({}, ("%s failed (exit %d)%s"):format(cmd[1], res.code, msg ~= "" and ": " .. msg or ""))
        end
        done(list)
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
end

--- Search the project for todos (async). `cb` runs on the main loop with sorted results (+ error message), unless
--- the search was cancelled (`cancel()` of the returned handle) before.
---@param opts slop.todo.SearchOpts
---@param words table<string, slop.todo.Group>
---@param cb fun(results: slop.todo.Result[], err?: string)
---@param config? table  last valid search settings
---@return slop.todo.Search
function M.run(opts, words, cb, config)
  config = config or require("slop.config").get("todo").search
  local root = M.root(opts.root)
  local backend = M.backend(opts.backend or config.backend, root)
  local job = { cancelled = false } ---@type slop.todo.Search
  function job.cancel()
    job.cancelled = true
    if job.proc then
      pcall(job.proc.kill, job.proc, "sigterm")
    end
  end
  local function done(results, err)
    if not job.cancelled then
      cb(results, err)
    end
  end
  local function start(changed, err)
    if err or (changed and not next(changed)) then
      return done({}, err)
    elseif backend == "lua" then
      return walk(root, words, job, done, opts.author, changed)
    end
    grep(root, backend, config.args, words, job, done, opts.author, changed)
  end
  if next(words) == nil then
    vim.schedule(function()
      done({})
    end)
  elseif opts.changed then
    changed_files(root, job, start)
  else
    start()
  end
  return job
end

return M
