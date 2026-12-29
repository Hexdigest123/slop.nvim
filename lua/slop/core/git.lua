--- Async git helpers (vim.system, never blocking). OWNER: commit.
---
--- Every command runs through `git.run()`: `git --no-pager` with consistent diff formatting and the editor's
--- environment inherited (so a `GIT_INDEX_FILE` that `git commit -a` / `git commit <paths>` exported to
--- `$EDITOR` is honoured, and the `GIT_DIR` / `GIT_WORK_TREE` of `git --git-dir=… --work-tree=… commit`) plus
--- `GIT_OPTIONAL_LOCKS=0` (never fight the index lock held by `git commit`). An editor that did not inherit
--- GIT_INDEX_FILE (remote / already running) gets the commit's index lock file instead (commit_index()).
--- Callbacks always run on the main loop.
---
--- Pure helpers (no process spawned): `root`, `git_dir`, `parse_commit_buffer`, `split_diff`.
---@class slop.git
local M = {}

local uv = vim.uv
local project = require("slop.core.project")

--- `git hash-object -t tree /dev/null` in a SHA-1 repository: diff base for root commits (staged_diff asks git for
--- the empty tree of the repository's own object format, so SHA-256 repositories work too).
M.EMPTY_TREE = "4b825dc642cb6eb9a060e54bf8d69288fbee4904"

---@class slop.git.Result
---@field code integer
---@field stdout string
---@field stderr string

---@class slop.git.RunOpts
---@field cwd? string                    default git.root(0), else the cwd
---@field env? table<string, string>     e.g. { GIT_INDEX_FILE = ... } (inherits the environment)
---@field stdin? string
---@field timeout? integer               ms (default 10000)

local function is_dir(p)
  local st = p and uv.fs_stat(p)
  return st ~= nil and st.type == "directory"
end

local function is_file(p)
  local st = p and uv.fs_stat(p)
  return st ~= nil and st.type == "file"
end

local function read(p)
  local f = io.open(p, "r")
  if not f then
    return nil
  end
  local s = f:read("*a")
  f:close()
  return s
end

local function abs(p, base)
  if not p or p == "" then
    return nil
  end
  if not vim.startswith(p, "/") and not p:match("^%a:[/\\]") then
    base = base or uv.cwd()
    if not base then
      return nil -- relative path and the cwd was deleted
    end
    p = vim.fs.joinpath(base, p)
  end
  return vim.fs.normalize(vim.fs.abspath(p), { expand_env = false })
end

--- Run `git <args>`; cb runs on the main loop.
---@param args string[]
---@param opts? slop.git.RunOpts
---@param cb fun(res: slop.git.Result)
---@return vim.SystemObj?
function M.run(args, opts, cb)
  opts = opts or {}
  -- Keep the space prefix on blank context lines for every hunk consumer,
  -- including `log -L` and staged diffs. Empty lines otherwise lose their sign.
  local cmd = { "git", "-c", "core.quotepath=off", "-c", "diff.suppressBlankEmpty=false", "--no-pager" }
  vim.list_extend(cmd, args)
  local env = { GIT_OPTIONAL_LOCKS = "0", GIT_TERMINAL_PROMPT = "0", LC_ALL = "C" }
  for k, v in pairs(opts.env or {}) do
    env[k] = v
  end
  local done = vim.schedule_wrap(function(res)
    cb({ code = res.code or -1, stdout = res.stdout or "", stderr = res.stderr or "" })
  end)
  local ok, obj = pcall(vim.system, cmd, {
    cwd = opts.cwd or M.root(0) or uv.cwd(),
    env = env,
    stdin = opts.stdin,
    timeout = opts.timeout or 10000,
    text = true,
  }, done)
  if not ok then
    done({ code = -1, stdout = "", stderr = tostring(obj) })
    return nil
  end
  return obj
end

local function first_line(s)
  return (s or ""):match("^[^\n]*") or ""
end

local function err_of(res, what)
  local msg = vim.trim(res.stderr or "")
  return ("git %s failed (%d)%s"):format(what, res.code, msg ~= "" and (": " .. first_line(msg)) or "")
end

-- Roots ------------------------------------------------------------------------------------------

--- Is `dir` a git directory (".git", ".git/worktrees/<n>", ".git/modules/<n>", bare repo)?
local function looks_like_git_dir(dir)
  return is_file(dir .. "/HEAD") and (is_dir(dir .. "/objects") or is_file(dir .. "/commondir"))
end

--- Work tree of a git dir, or nil (bare repo / unknown layout).
---@param gitdir string
---@return string?
local function worktree_of(gitdir)
  gitdir = vim.fs.normalize(gitdir, { expand_env = false })
  if vim.fs.basename(gitdir) == ".git" then
    return vim.fs.dirname(gitdir)
  end
  -- linked worktree: <main>/.git/worktrees/<n>/gitdir -> "<wt>/.git"
  local link = read(gitdir .. "/gitdir")
  if link then
    local p = abs(vim.trim(link), gitdir)
    return p and vim.fs.dirname(p)
  end
  -- submodule: <super>/.git/modules/<n>/config has core.worktree = ../../../sub
  local conf = read(gitdir .. "/config")
  local wt = conf and conf:match("\n%s*worktree%s*=%s*([^\n]+)")
  if wt then
    return abs(vim.trim(wt), gitdir)
  end
  return nil
end

--- Path + explicit git dir hint for a source.
---@param src? string|integer
---@return string? path, string? gitdir
local function source(src)
  if src == nil or type(src) == "number" then
    local buf = (src == nil or src == 0) and vim.api.nvim_get_current_buf() or src --[[@as integer]]
    if not vim.api.nvim_buf_is_valid(buf) then
      return nil
    end
    local gd = vim.b[buf].git_dir
    local name = vim.api.nvim_buf_get_name(buf)
    return name ~= "" and name or nil, type(gd) == "string" and gd ~= "" and gd or nil
  end
  return src, --[[@as string]]
    nil
end

--- The git dir an absolute `path` lies in (".git/COMMIT_EDITMSG", a worktree's or submodule's git dir, a bare
--- repository), or nil for a path of a work tree.
---@param path string
---@return string?
local function enclosing_git_dir(path)
  local dir = is_dir(path) and path or vim.fs.dirname(path)
  for d in vim.fs.parents(dir .. "/x") do
    if looks_like_git_dir(d) then
      return d
    end
    if vim.fs.basename(d) == ".git" then
      break
    end
  end
  return nil
end

--- Git dir for a path/buffer (sync, cheap). Handles b:git_dir (fugitive), fugitive:// names, files inside a
--- git dir (COMMIT_EDITMSG), linked worktrees (".git" file) and plain repos.
---@param src? string|integer  path or buffer (default current)
---@return string?
function M.git_dir(src)
  local path, hint = source(src)
  if hint then
    return abs(hint)
  end
  if path then
    local fug = path:match("^fugitive://(.-)//")
    if fug then
      return abs(fug)
    end
    if path:match("^%a[%w+.-]*://") then
      path = nil
    end
  end
  path = abs(path) or uv.cwd()
  if not path then
    return nil -- no path and the cwd was deleted
  end
  local inside = enclosing_git_dir(path)
  if inside then
    return inside
  end
  local root = project.find_root(path, { ".git" })
  if not root then
    return nil
  end
  local dotgit = root .. "/.git"
  if is_dir(dotgit) then
    return dotgit
  end
  local txt = read(dotgit)
  local gd = txt and txt:match("^gitdir:%s*([^\n]+)")
  return gd and abs(vim.trim(gd), root) or nil
end

--- Git work-tree root of a path/buffer (nil outside a repo). Sync, cheap (no process spawned).
--- A buffer editing `.git/COMMIT_EDITMSG` (or a worktree/submodule git dir file) maps to its work tree. A file
--- inside a git dir whose work tree is not known (a bare repository, GIT_DIR / GIT_WORK_TREE not inherited) has
--- none: nil, never the repository around that git dir or the one of the cwd (run git in `git_dir()` then).
---@param src? string|integer
---@return string?
function M.root(src)
  local path, hint = source(src)
  local ahint = abs(hint)
  if ahint then
    local wt = worktree_of(ahint)
    if wt then
      return wt
    end
  end
  local gd = M.git_dir(src)
  if gd then
    local wt = worktree_of(gd)
    if wt then
      return wt
    end
    -- `git --git-dir=X --work-tree=Y commit` (bare "dotfiles" repos, yadm, vcsh) exports GIT_DIR and a
    -- GIT_WORK_TREE that is relative to the cwd git started the editor in
    local env_gd = vim.env.GIT_DIR
    if env_gd and env_gd ~= "" and abs(env_gd) == gd then
      local ewt = vim.env.GIT_WORK_TREE
      local r = (ewt and ewt ~= "") and abs(ewt) or uv.cwd()
      if r then
        return r
      end
    end
  end
  local apath = path and not path:match("^%a[%w+.-]*://") and abs(path)
  if apath then
    if enclosing_git_dir(apath) then
      -- the commit message of a bare repository, opened in an editor that did not inherit git's environment (nvr,
      -- flatten.nvim): the fallbacks below would name another repository, whose diff would then be described
      return nil
    end
    local r = project.find_root(apath, { ".git" })
    if r then
      return r
    end
  end
  local cwd = uv.cwd() -- nil when the cwd was deleted
  return cwd and project.find_root(cwd, { ".git" }) or nil
end

-- Diffs ------------------------------------------------------------------------------------------

local DIFF_ARGS = { "--no-color", "--no-ext-diff", "--no-textconv", "-M", "--src-prefix=a/", "--dst-prefix=b/" }

---@class slop.git.DiffOpts
---@field cwd? string
---@field amend? boolean           diff the index against HEAD~1 (the amended commit's parent); the empty tree for a
---                                root commit, HEAD when a shallow clone lacks the parent (error if that is empty)
---@field worktree? boolean        unstaged tracked changes (`git diff HEAD`) instead of the index
---@field env? table<string, string>
---@field context? integer         -U lines (default 3)
---@field paths? string[]

-- git writes the commit's index lock just before COMMIT_EDITMSG (hooks may run in between): a lock older than the
-- message by more than this (s) is stale
local LOCK_SLACK = 300

--- Index file of a `git commit` in progress that this Neovim did not inherit, else nil (use the default index).
--- While the editor is open, `git commit <paths>` keeps the index to commit in `<gitdir>/next-index-<pid>.lock` and
--- `git commit -a` in `<gitdir>/index.lock`. git exports it to `$EDITOR` as GIT_INDEX_FILE, but an editor started
--- earlier (nvr, flatten.nvim, `nvim --remote-wait`, fugitive's `:Git commit -a`) does not have it.
---@param cwd? string  work tree (default: git.root(0))
---@return string?
function M.commit_index(cwd)
  local inherited = vim.env.GIT_INDEX_FILE
  if inherited and inherited ~= "" then
    return nil
  end
  local gd = M.git_dir(cwd or 0)
  local msg = gd and uv.fs_stat(gd .. "/COMMIT_EDITMSG")
  if not msg then
    return nil
  end
  local best, best_t
  local function consider(p)
    local st = uv.fs_stat(p)
    if st and st.type == "file" and st.size > 0 and st.mtime.sec >= msg.mtime.sec - LOCK_SLACK then
      if not best_t or st.mtime.sec > best_t then
        best, best_t = p, st.mtime.sec
      end
    end
  end
  for name, kind in project.entries(gd) do
    if kind == "file" and name:match("^next%-index%-%d+%.lock$") then
      consider(gd .. "/" .. name)
    end
  end
  if not best then
    consider(gd .. "/index.lock")
  end
  return best
end

--- Staged diff (`git diff --cached`, honouring GIT_INDEX_FILE / --amend, and the index lock of a commit in progress
--- when GIT_INDEX_FILE was not inherited, see commit_index()). Output is NOT redacted: pass it through
--- core.secrets.redact_diff() before sending it anywhere.
---@param opts? slop.git.DiffOpts
---@param cb fun(diff: string?, err: string?)
function M.staged_diff(opts, cb)
  opts = opts or {}
  local ro = { cwd = opts.cwd, env = opts.env }
  local index = not opts.worktree and not (opts.env and opts.env.GIT_INDEX_FILE) and M.commit_index(opts.cwd)
  local function go(base)
    local args = { "diff" }
    if not opts.worktree then
      args[#args + 1] = "--cached"
    end
    vim.list_extend(args, DIFF_ARGS)
    args[#args + 1] = "-U" .. tostring(opts.context or 3)
    if base then
      args[#args + 1] = base
    end
    if opts.paths and #opts.paths > 0 then
      args[#args + 1] = "--"
      vim.list_extend(args, opts.paths)
    end
    local function diff(env)
      -- Git treats a missing GIT_INDEX_FILE as an empty index, successfully reporting every
      -- tracked file as deleted. A detached editor can lose its lock even during the spawn.
      local selected = (env and env.GIT_INDEX_FILE) or vim.env.GIT_INDEX_FILE
      local lock = selected and selected:match("%.lock$") and abs(selected, opts.cwd or M.root(0))
      local before = lock and uv.fs_stat(lock)
      local lost = "the commit index lock disappeared or changed; try again"
      if lock and not before then
        return cb(nil, lost)
      end
      M.run(args, { cwd = opts.cwd, env = env }, function(res)
        if before then
          local after = uv.fs_stat(lock)
          if not after or after.dev ~= before.dev or after.ino ~= before.ino or after.size ~= before.size then
            return cb(nil, lost)
          end
        end
        if res.code ~= 0 and env ~= opts.env then
          return diff(opts.env) -- an unreadable but still present candidate: try the ordinary index
        elseif res.code ~= 0 then
          cb(nil, err_of(res, "diff"))
        else
          cb(res.stdout)
        end
      end)
    end
    diff(index and vim.tbl_extend("force", opts.env or {}, { GIT_INDEX_FILE = index }) or opts.env)
  end
  if opts.amend or opts.worktree then
    local rev = opts.amend and "HEAD~1^{commit}" or "HEAD^{commit}"
    M.run({ "rev-parse", "-q", "--verify", rev }, ro, function(res)
      local sha = res.code == 0 and vim.trim(res.stdout) or ""
      if sha ~= "" then
        return go(sha)
      end
      -- root commit / unborn branch: the empty tree of this repository's object format (SHA-1 or SHA-256)
      local function empty_tree()
        M.run({ "hash-object", "-t", "tree", "--stdin" }, { cwd = opts.cwd, env = opts.env, stdin = "" }, function(r)
          local tree = r.code == 0 and vim.trim(r.stdout) or ""
          go(tree ~= "" and tree or M.EMPTY_TREE)
        end)
      end
      if not opts.amend then
        return empty_tree()
      end
      -- No parent to diff against. A root commit has none; in a shallow clone the commit names one that is not
      -- there (the raw object still does, `git log` hides it): against the empty tree the whole repository would
      -- look newly added, so only what is staged on top of the commit can be shown.
      M.run({ "cat-file", "commit", "HEAD" }, ro, function(r)
        if r.code ~= 0 then
          return cb(nil, err_of(r, "cat-file"))
        end
        local header = r.stdout:match("^(.-)\n\n") or r.stdout
        if not ("\n" .. header):find("\nparent %x+") then
          return empty_tree()
        end
        local report = cb
        cb = function(diff, err)
          if diff and vim.trim(diff) == "" then
            return report(nil, "the parent of the amended commit is not in this shallow clone: its changes are unknown")
          end
          report(diff, err)
        end
        go("HEAD")
      end)
    end)
  else
    go(nil)
  end
end

--- Current branch name (nil when detached). Works on an unborn branch.
---@param opts? {cwd?: string}
---@param cb fun(branch: string?, err: string?)
function M.branch(opts, cb)
  opts = opts or {}
  M.run({ "symbolic-ref", "--short", "-q", "HEAD" }, { cwd = opts.cwd }, function(res)
    local b = vim.trim(res.stdout)
    if res.code == 0 and b ~= "" then
      cb(b)
    elseif res.code == 1 then
      cb(nil) -- detached HEAD
    else
      cb(nil, err_of(res, "symbolic-ref"))
    end
  end)
end

--- Last `n` commit subjects (newest first, merges skipped), for style hints. {} for an unborn HEAD.
---@param opts? {cwd?: string, n?: integer, author?: string, format?: string}
---@param cb fun(subjects: string[]?, err: string?)
function M.log(opts, cb)
  opts = opts or {}
  local n = opts.n or 5
  if n <= 0 then
    cb({})
    return
  end
  -- --no-show-signature: `log.showSignature = true` would print signature lines into the output
  local args = { "log", "-n", tostring(n), "--no-merges", "--no-show-signature", "--format=" .. (opts.format or "%s") }
  if opts.author then
    vim.list_extend(args, { "--fixed-strings", "--author=" .. opts.author })
  end
  M.run(args, { cwd = opts.cwd }, function(res)
    if res.code ~= 0 then
      if res.stderr:match("does not have any commits") or res.stderr:match("bad default revision") then
        cb({})
      else
        cb(nil, err_of(res, "log"))
      end
      return
    end
    local out = {}
    for _, l in ipairs(vim.split(res.stdout, "\n", { plain = true, trimempty = true })) do
      if vim.trim(l) ~= "" then
        out[#out + 1] = l
      end
    end
    cb(out)
  end)
end

--- `git config --get <key>` (nil when unset).
---@param key string
---@param opts? {cwd?: string}
---@param cb fun(value: string?, err: string?)
function M.config_get(key, opts, cb)
  opts = opts or {}
  M.run({ "config", "--get", key }, { cwd = opts.cwd }, function(res)
    if res.code == 0 then
      cb((res.stdout:gsub("\n$", "")))
    elseif res.code == 1 then
      cb(nil)
    else
      cb(nil, err_of(res, "config"))
    end
  end)
end

--- Recent subjects: the user's own (author = `git config user.email`) and the repository's.
---@param opts? {cwd?: string, n?: integer}
---@param cb fun(commits: {user: string[], repo: string[]})
function M.recent_commits(opts, cb)
  opts = opts or {}
  local out, pending = { user = {}, repo = {} }, 2
  local function finish()
    pending = pending - 1
    if pending == 0 then
      cb(out)
    end
  end
  M.log({ cwd = opts.cwd, n = opts.n }, function(subjects)
    out.repo = subjects or {}
    finish()
  end)
  M.config_get("user.email", { cwd = opts.cwd }, function(email)
    if not email or email == "" then
      finish()
      return
    end
    M.log({ cwd = opts.cwd, n = opts.n, author = email }, function(subjects)
      out.user = subjects or {}
      finish()
    end)
  end)
end

--- Full message of HEAD (nil on an unborn branch).
---@param opts? {cwd?: string}
---@param cb fun(msg: string?)
function M.head_message(opts, cb)
  opts = opts or {}
  M.run({ "log", "-1", "--no-show-signature", "--format=%B", "HEAD" }, { cwd = opts.cwd }, function(res)
    cb(res.code == 0 and res.stdout or nil)
  end)
end

--- Was nvim started by `git commit ... --amend`? Walks the parent process chain (Linux /proc, <= 4 levels:
--- git may run $EDITOR through `sh -c`). Always false elsewhere. The second value tells whether a `git commit`
--- process was found at all: then the answer is git's own command line (`git commit -c HEAD` is no amend), else
--- nothing is known (no /proc, an editor that was already running).
---@param pid? integer  start pid (default: nvim's parent)
---@return boolean amend, boolean found
function M.parent_amend(pid)
  pid = pid or uv.os_getppid()
  if not is_dir("/proc/self") then
    return false, false
  end
  for _ = 1, 4 do
    if not pid or pid <= 1 then
      return false, false
    end
    local cmdline = read("/proc/" .. pid .. "/cmdline")
    if cmdline then
      local argv = vim.split(cmdline, "\0", { plain = true, trimempty = true })
      local exe = vim.fs.basename(argv[1] or "")
      if exe == "git" or exe == "git-commit" then
        local is_commit = exe == "git-commit"
        for i = 2, #argv do
          if argv[i] == "commit" then
            is_commit = true
          end
        end
        if is_commit then
          for i = 2, #argv do
            local a = argv[i]
            if a == "--" then
              break -- the remaining arguments name paths (even a file called --amend)
            elseif #a >= 4 and vim.startswith("--amend", a) then
              return true, true
            end
          end
          return false, true
        end
      end
    end
    local stat = read("/proc/" .. pid .. "/stat")
    pid = stat and tonumber(stat:match("^%d+ %b() %S+ (%d+)")) or nil
  end
  return false, false
end

--- Does git run a textconv filter when it diffs one of `paths` (a `diff=<driver>` attribute whose driver has
--- `diff.<driver>.textconv`)? It does so for the diff of a verbose commit buffer (`git commit -v`), whatever slop
--- passes to its own diffs: with the sops / ansible-vault recipe that section holds decrypted text.
--- cb(true) also when it cannot be told (fail closed): git fails, or `bare` (git runs in a git dir whose work tree,
--- and with it the .gitattributes, is not known) and some driver has a filter.
---@param paths string[]  repository-relative
---@param opts? {cwd?: string, bare?: boolean}
---@param cb fun(yes: boolean)
function M.uses_textconv(paths, opts, cb)
  opts = opts or {}
  M.run({ "config", "--get-regexp", [[^diff\..*\.textconv$]] }, { cwd = opts.cwd }, function(res)
    if res.code == 1 then
      return cb(false) -- no driver has one
    elseif res.code ~= 0 or #paths == 0 or opts.bare then
      return cb(true)
    end
    local drivers = {}
    for line in res.stdout:gmatch("[^\n]+") do
      local name = line:match("^diff%.(.+)%.textconv ") or line:match("^diff%.(.+)%.textconv$")
      if name then
        drivers[name] = true
      end
    end
    local stdin = table.concat(paths, "\0") .. "\0"
    M.run({ "check-attr", "--stdin", "-z", "diff" }, { cwd = opts.cwd, stdin = stdin }, function(r)
      if r.code ~= 0 then
        return cb(true)
      end
      -- <path> NUL <attribute> NUL <value> NUL ...
      local fields = vim.split(r.stdout, "\0", { plain = true })
      for i = 3, #fields, 3 do
        if drivers[fields[i]] then
          return cb(true)
        end
      end
      cb(false)
    end)
  end)
end

--- A hunk can lie entirely inside a key. Ask Git for marker positions in both versions, by the blob ids the
--- diff actually used (also for --amend, index locks and verbose commits). No working-tree path lookup.
--- Missing objects (e.g. unstaged blobs) use redact_diff's conservative fragment handling.
---@param diff string
---@param cwd string
---@param cb fun(markers: table<string, {row: integer, open: boolean}[]>)
function M.key_markers(diff, cwd, cb)
  -- -o: only the marker, never the material next to it on a line.
  local marker = "-{4,5} ?(BEGIN|END) [A-Z0-9 ]*PRIVATE KEY[A-Z ]*-{4,5}"
  local args = { "grep", "--no-color", "--no-column", "--no-textconv", "-a", "-n", "-z", "-o", "-E", "-e", marker }
  local ids = {}
  local old, new
  local function add(id, row)
    if id and not ids[id] and tonumber(row) > 1 and not id:match("^0+$") then
      ids[id] = {}
      args[#args + 1] = id
    end
  end
  for l in vim.gsplit(diff, "\n", { plain = true }) do
    if vim.startswith(l, "diff --git ") then
      old, new = nil, nil
    elseif vim.startswith(l, "index ") then
      old, new = l:match("^index (%x+)%.%.(%x+)")
    elseif vim.startswith(l, "@@ ") then
      local a, b = l:match("^@@ %-(%d+),?%d* %+(%d+)")
      if a then
        add(old, a)
        add(new, b)
      end
    end
  end
  if not next(ids) then
    return cb({})
  end
  args[#args + 1] = "--"
  M.run(args, { cwd = cwd }, function(res)
    if res.code ~= 0 and res.code ~= 1 then
      return cb({})
    end
    for id, row, text in res.stdout:gmatch("(%x+)%z(%d+)%z([^\n]*)") do
      if ids[id] then
        table.insert(ids[id], { row = tonumber(row), open = text:find("BEGIN", 1, true) ~= nil })
      end
    end
    cb(ids)
  end)
end

-- Parsing (pure) ---------------------------------------------------------------------------------

---@class slop.git.CommitBuffer
---@field message string[]          message lines without comments, leading/trailing blank lines trimmed
---@field empty boolean             no message text at all (comments / scissors section don't count)
---@field comment_char string
---@field first_comment? integer    1-based line of the first comment line above the scissors
---@field first_blank? integer      1-based line of the first empty line above the scissors (and above `trailers`)
---@field trailers? {[1]: integer, [2]: integer}  1-based first / last line of a closing trailer block with a sign-off
---@field only_trailers boolean     only ...-by and Change-Id trailers (`git commit -s`: nothing written yet)
---@field scissors? integer         1-based line of the scissors line
---@field diff? string              verbose (`commit -v`) staged diff below the scissors, a/ b/ prefixes
---@field diff_error? string        a verbose diff was present but could not be parsed safely

--- A trailer git or a hook writes into the message before the editor opens (`git commit -s`, Gerrit's Change-Id):
--- nothing the user wrote. Narrow on purpose: `fix: typo` has the same `Token: value` shape.
---@param line string
---@return boolean
local function is_signoff(line)
  local l = line:lower()
  return l:match("^%a[%w%-]*%-by: %S") ~= nil or l:match("^change%-id: %S") ~= nil
end

--- Keep the whole final trailer paragraph, including references and folded lines adjacent to a sign-off.
--- In the subject paragraph only the narrow sign-off forms count: never treat `fix: ...` as a trailer.
local function trailer_start(msg, from, to)
  local first = to
  while first > from and msg[first - 1] ~= "" do
    first = first - 1
  end
  local signed, only_signoffs = false, true
  for i = first, to do
    if is_signoff(msg[i]) then
      signed = true
    elseif
      first > 1
      and (
        msg[i]:match("^[%w%-]+:%s*%S")
        or msg[i]:match("^%(cherry picked from commit %x+%)$")
        or (i > first and msg[i]:match("^%s"))
      )
    then
      -- `git commit -s --trailer ...` can have a leading blank line instead of a subject.
      only_signoffs = false
    else
      return nil
    end
  end
  if signed then
    return first, first == from and only_signoffs
  end
end

local function scissors_prefix(line)
  return line:match(
    "^(.-) %-%-%-%-%-%-%-%-%-%-%-%-%-%-%-%-%-%-%-%-%-%-%-%- >8 %-%-%-%-%-%-%-%-%-%-%-%-%-%-%-%-%-%-%-%-%-%-%-%-$"
  )
end

--- Normalize a/ -> b/ and commit -> index (c/ -> i/) for comparison only. Configured prefixes
--- such as a/x/ and b/x/ look like a real directory. Never infer a file's policy from these paths.
---@param lines string[]
---@return string? diff, string? err
local function normalise_diff(lines)
  local out, in_hunk = {}, false
  local src, dst, path
  for _, l in ipairs(lines) do
    if vim.startswith(l, "diff --git ") then
      in_hunk = false
      local a, p1, b, p2 = l:match("^diff %-%-git ([ac]/)(.-) ([bi]/)(.+)$")
      if
        not a
        or (a == "a/" and b ~= "b/")
        or (a == "c/" and b ~= "i/")
        or (src and a ~= src)
        or p1 ~= p2
        or p1:find('["%c]')
        or p1:find(" [bi]/")
        or p1:sub(1, 1) == "/"
        or ("/" .. p1 .. "/"):find("/%.%.?/")
      then
        return nil, "unrecognised diff header"
      end
      src, dst, path = a, b, p1
      l = ("diff --git a/%s b/%s"):format(path, path)
    elseif l:match("^rename ") or l:match("^copy ") or l:match("^diff ") then
      return nil, "ambiguous verbose diff"
    elseif not in_hunk and vim.startswith(l, "@@") then
      in_hunk = true
    elseif not in_hunk and (vim.startswith(l, "--- ") or vim.startswith(l, "+++ ")) then
      local old = l:sub(1, 1) == "-"
      local name = l:sub(5):gsub("\t$", "") -- git adds a tab after a path containing a space
      if name ~= "/dev/null" then
        if name ~= (old and src or dst) .. path then
          return nil, "inconsistent verbose diff paths"
        end
        l = (old and "--- a/" or "+++ b/") .. l:sub(7)
      end
    end
    out[#out + 1] = l
  end
  if not path then
    return nil, "no diff found below the scissors line"
  end
  return table.concat(out, "\n") .. "\n"
end

--- Split a COMMIT_EDITMSG buffer into message / comments / verbose diff.
--- `diff = false` leaves the section below the scissors alone (cheap: callers that only ask about the message).
---@param lines string[]
---@param opts? {comment_char?: string, diff?: boolean}
---@return slop.git.CommitBuffer
function M.parse_commit_buffer(lines, opts)
  opts = opts or {}
  local cc = opts.comment_char
  local scissors
  for i, l in ipairs(lines) do
    local pre = scissors_prefix(l)
    if pre and pre ~= "" and (not cc or pre == cc) then
      scissors, cc = i, pre
      break
    end
  end
  cc = (cc and cc ~= "") and cc or "#"
  ---@type slop.git.CommitBuffer
  local res = { message = {}, empty = true, only_trailers = false, comment_char = cc, scissors = scissors }
  local last = scissors and scissors - 1 or #lines
  local msg, at = {}, {} -- at[i]: the buffer line of msg[i]
  for i = 1, last do
    local l = lines[i]
    if vim.startswith(l, cc) then
      res.first_comment = res.first_comment or i
    else
      msg[#msg + 1] = (l:gsub("%s+$", ""))
      at[#at + 1] = i
    end
  end
  local from, to = 1, #msg
  while from <= to and msg[from] == "" do
    from = from + 1
  end
  while to >= from and msg[to] == "" do
    to = to - 1
  end
  res.message = vim.list_slice(msg, from, to)
  res.empty = to < from
  if not res.empty then
    local t, only = trailer_start(msg, from, to)
    if t then
      res.trailers = { at[t], at[to] }
      res.only_trailers = only
    end
  end
  for i = 1, res.trailers and res.trailers[1] - 1 or last do
    if lines[i] == "" then
      res.first_blank = i
      break
    end
  end
  if scissors and opts.diff ~= false then
    local start
    local unstaged = cc .. " " .. ("-"):rep(50)
    for i = scissors + 1, #lines do
      if lines[i] == unstaged then
        -- `git commit -vv --allow-empty` may have only the second section (in any locale).
        res.diff_error = "only an unstaged section below the scissors"
        break
      elseif vim.startswith(lines[i], "diff --git ") then
        start = i
        break
      end
    end
    if start then
      local body = {}
      for i = start, #lines do
        local l = lines[i]
        -- `commit -vv`: the unstaged section starts with comment lines. A comment is the comment string followed by
        -- a blank or nothing: with core.commentChar=@ the hunk header "@@ -1 +1 @@" is none.
        if vim.startswith(l, cc) and l:sub(#cc + 1, #cc + 1):match("^[ \t]?$") then
          break
        end
        body[#body + 1] = l
      end
      while #body > 0 and body[#body] == "" do
        table.remove(body)
      end
      res.diff, res.diff_error = normalise_diff(body)
    end
  end
  return res
end

---@class slop.git.FileDiff
---@field path string               b/ path (new name for renames), unquoted where git C-quoted the header
---@field old_path? string          a/ path when it differs (rename/copy)
---@field text string               the section, newline-terminated
---@field added integer
---@field removed integer
---@field binary boolean

--- Split a unified diff into per-file sections (pure). Text before the first "diff --git" is dropped. Headers are
--- read by core.secrets.diff_paths(), as redact_diff() reads them (`"a/we\"ird.txt"` is the path `we"ird.txt`).
---@param diff string
---@return slop.git.FileDiff[]
function M.split_diff(diff)
  local paths = require("slop.core.secrets").diff_paths
  local files, cur, buf, in_hunk = {}, nil, nil, false
  local function close()
    if cur then
      cur.text = table.concat(buf, "\n") .. "\n"
      files[#files + 1] = cur
    end
  end
  for _, l in ipairs(vim.split(diff or "", "\n", { plain = true })) do
    if vim.startswith(l, "diff --git ") then
      close()
      local a, b = paths(l)
      cur = { path = b or l:sub(12), old_path = (a and a ~= b) and a or nil, added = 0, removed = 0, binary = false }
      buf, in_hunk = { l }, false
    elseif cur then
      buf[#buf + 1] = l
      if vim.startswith(l, "@@") then
        in_hunk = true
      elseif in_hunk then
        local c = l:sub(1, 1)
        if c == "+" then
          cur.added = cur.added + 1
        elseif c == "-" then
          cur.removed = cur.removed + 1
        end
      elseif vim.startswith(l, "Binary files ") or l == "GIT binary patch" then
        cur.binary = true
      end
    end
  end
  if cur then
    while #buf > 1 and buf[#buf] == "" do
      table.remove(buf)
    end
  end
  close()
  return files
end

return M
