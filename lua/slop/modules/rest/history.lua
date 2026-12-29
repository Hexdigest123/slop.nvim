--- Persisted per-project rest state: <root>/.nvim/state/rest/history.json
---   { recent = { "<relpath>#<name|Lline>", ... } (MRU first), env = "<name>"|false,
---     last = { file, name?, method?, line, sig, route, text, index, count, others, shared_name?, shared_sig? }
---            | { buffer = true } }
--- Reading never creates anything; the state directory is created on the first write. Every Neovim instance of
--- the project shares the file: it is re-read whenever it changed on disk, so that one instance does not write its
--- old copy (an env selection made hours ago) over what another one stored meanwhile.
---@class slop.rest.history
local M = {}

local uv = vim.uv

M.MAX = 50

local cache = {} ---@type table<string, {data: table, version: string}>  root -> data + the file version it is from
local unwritable = {} ---@type table<string, boolean>  roots already reported as not writable

---@param root string
---@return string?
local function read_path(root)
  -- project.file applies project.checked_dir({root = root}) plus checks on state/, rest/ and the leaf.
  return require("slop.core.project").file("state/rest/history.json", { root = root })
end

--- "mtime:size" of a file ("" when there is none).
---@param path string
---@return string
local function version(path)
  local st = uv.fs_stat(path)
  return st and ("%d:%d:%d"):format(st.mtime.sec, st.mtime.nsec, st.size) or ""
end

--- `<root>/.nvim/state/rest/<name>` (the directory is created, private: 0700). nil when it cannot be used
--- (unwritable root, e.g. cwd "/" or a read-only checkout, or a state folder that is a symbolic link; reported
--- once): requests still run, but history and the cookie jar are not kept.
---@param root string
---@param name string
---@return string?
function M.state_file(root, name)
  local ok, path = pcall(require("slop.core.project").state, "rest", name, { root = root })
  if not ok then
    if not unwritable[root] then
      unwritable[root] = true
      local msg = "cannot create the state folder of %s (%s): no history, no cookie jar"
      require("slop.core.log").scope("rest").warn(msg, root, tostring(path))
    end
    return nil
  end
  -- cookies and history are nobody else's business
  uv.fs_chmod(vim.fs.dirname(path), 448)
  return path
end

--- Never import the legacy shared cookies.txt into an identity. Env names can contain path separators.
function M.cookie_name(env)
  return "cookies-" .. (env and vim.fn.sha256(env) or "none") .. ".txt"
end

--- Read/clear only a regular jar, without creating any state or following links.
function M.cookie_file(root, env)
  return require("slop.core.project").file("state/rest/" .. M.cookie_name(env), { root = root })
end

--- The cookie jar of `root` for curl's -b/-c, or nil (see state_file()). curl opens the jar for writing BEFORE it
--- writes the new one beside it: through a symbolic link that truncates the link's target (and chmod follows links
--- too). A jar that is a link is therefore removed first (the link, not its target), and anything else that is not
--- a regular file is not used.
---@param root string
---@param env? string|false
---@return string?
function M.cookie_jar(root, env)
  local path = M.state_file(root, M.cookie_name(env))
  if not path then
    return nil
  end
  local st = uv.fs_lstat(path)
  if st and st.type == "link" then
    uv.fs_unlink(path)
    st = uv.fs_lstat(path)
  end
  if st and st.type ~= "file" then
    if not unwritable[path] then
      unwritable[path] = true
      require("slop.core.log").scope("rest").warn("%s is no regular file: no cookie jar", path)
    end
    return nil
  end
  return path
end

--- chmod 0600 for a state file, never through a symbolic link.
---@param path string
function M.private(path)
  local st = uv.fs_lstat(path)
  if st and st.type == "file" then
    uv.fs_chmod(path, 384)
  end
end

---@param root string
---@return {recent: string[], env: string|false|nil, last: table?}
function M.load(root)
  local path = read_path(root)
  local v = path and version(path) or ""
  local c = cache[root]
  -- (no file: what this session has in memory, e.g. below an unwritable root)
  if c and c.version == v then
    return c.data
  end
  local data = path and require("slop.core.project").read_json(path)
  if type(data) ~= "table" or vim.islist(data) and #data > 0 then
    data = {}
  end
  data.recent = type(data.recent) == "table" and data.recent or {}
  cache[root] = { data = data, version = v }
  return data
end

--- Write what load() returned (and the caller changed). Callers load() right before they change something: that
--- is what picks up another instance's write.
---@param root string
function M.save(root)
  -- (not load(): a re-read here would drop the caller's change)
  local data = cache[root] and cache[root].data or M.load(root)
  local path = M.state_file(root, "history.json")
  if not path then
    return
  end
  local ok, err = require("slop.core.project").write_json(path, data)
  if ok then
    M.private(path)
    cache[root] = { data = data, version = version(path) }
  else
    require("slop.core.log").scope("rest").warn("could not write %s: %s", path, tostring(err))
  end
end

--- Forget the in-memory cache (tests / root changes).
function M.reset()
  cache, unwritable = {}, {}
end

--- Stable id of a request: "<relpath>#<name>" or "<relpath>#L<line>".
---@param req slop.rest.Request
---@param root string
---@return string
function M.id(req, root)
  local rel = req.file and require("slop.core.project").relpath(req.file, root) or "[buffer]"
  return rel .. "#" .. (req.name or ("L" .. tostring(req.line)))
end

-- Finding a request again -------------------------------------------------------------------------

---@class slop.rest.Fingerprint  what identifies a request once its file has been edited. Hashes only: the
---  history file must not hold URLs (query strings carry API keys).
---@field name? string
---@field method? string   absent in older history files
---@field line integer
---@field sig? string      hash of "METHOD url" as written (not expanded)
---@field route? string    same hash without query or fragment (an in-place query edit)
---@field text? string     hash of the whole request: method, url, version, headers, body
---@field index? integer   position among the requests of its file
---@field count? integer   number of requests in that file
---@field others? string   hash of the `text` of every other request of the file, in order
---@field shared_name? boolean   another request had this name and method
---@field shared_sig? boolean    another request had this method and URL

---@param req slop.rest.Request
---@return string
local function sig(req)
  return vim.fn.sha256(req.method .. " " .. req.url)
end

local function route(req)
  return vim.fn.sha256(req.method .. " " .. req.url:match("^[^?#]*"))
end

---@param req slop.rest.Request
---@return string
local function text(req)
  local parts = { req.method, req.url, req.version or "" }
  for _, h in ipairs(req.headers or {}) do
    parts[#parts + 1] = h[1] .. ": " .. h[2]
  end
  parts[#parts + 1] = ""
  parts[#parts + 1] = req.body or ""
  return vim.fn.sha256(table.concat(parts, "\n"))
end

---@param requests slop.rest.Request[]
---@param index integer
---@return string
local function others(requests, index)
  local parts = {}
  for i, r in ipairs(requests) do
    if i ~= index then
      parts[#parts + 1] = text(r)
    end
  end
  return vim.fn.sha256(table.concat(parts, "\n"))
end

--- Fingerprint of `req`; with `requests` (every request of its file, as parsed when it ran) also its place in
--- the file.
---@param req slop.rest.Request
---@param requests? slop.rest.Request[]
---@return slop.rest.Fingerprint
function M.fingerprint(req, requests)
  local fp = {
    name = req.name,
    method = req.method,
    line = req.line,
    sig = sig(req),
    route = route(req),
    text = text(req),
  }
  for i, r in ipairs(requests or {}) do
    if r == req or (r.line == req.line and r.method == req.method and r.url == req.url) then
      fp.index, fp.count, fp.others = i, #requests, others(requests, i)
    elseif r.method == req.method then
      -- A unique match after an edit could just be the sibling left behind.
      if req.name and r.name == req.name then
        fp.shared_name = true
      end
      if r.url == req.url then
        fp.shared_sig = true
      end
    end
  end
  return fp
end

--- The request `fp` describes among `requests` (a fresh parse of its file), nil when it cannot be told: rather no
--- request than another one. In this order: the only request of that name; a request with the same text (among
--- several: the one closest to the old line, they send the same); the only one with the same method and URL
--- (its headers or body were edited); an in-place query edit only with the same route and name and every other
--- request unchanged. Never rerun a different method, even if it inherited the name or position.
---@param requests slop.rest.Request[]
---@param fp slop.rest.Fingerprint
---@return slop.rest.Request?
function M.locate(requests, fp)
  local pool = requests
  if fp.name then
    local named = vim.tbl_filter(function(r)
      return r.name == fp.name
    end, requests)
    if #named == 1 and not fp.shared_name then
      local r = named[1]
      -- A previous version stored the METHOD+URL hash but not the method on its own.
      if fp.method then
        return r.method == fp.method and r or nil
      end
      return (not fp.sig or sig(r) == fp.sig) and r or nil
    elseif #named > 0 then
      pool = named
    end
  end
  if fp.text then
    local best ---@type slop.rest.Request?
    for _, r in ipairs(pool) do
      if text(r) == fp.text and (not best or math.abs(r.line - fp.line) < math.abs(best.line - fp.line)) then
        best = r
      end
    end
    if best then
      return best
    end
  end
  if fp.sig and not fp.shared_sig then
    local same = vim.tbl_filter(function(r)
      return sig(r) == fp.sig
    end, pool)
    if #same == 1 then
      return same[1]
    end
  end
  local at = fp.index and fp.count == #requests and requests[fp.index] or nil
  if at and at.name == fp.name and route(at) == fp.route and others(requests, fp.index) == fp.others then
    return at
  end
  return nil
end

--- Record a run: MRU + last request.
---@param root string
---@param req slop.rest.Request
---@param fp? slop.rest.Fingerprint  default: fingerprint(req)
function M.touch(root, req, fp)
  local data = M.load(root)
  local id = M.id(req, root)
  local recent = { id }
  for _, r in ipairs(data.recent) do
    if r ~= id and #recent < M.MAX then
      recent[#recent + 1] = r
    end
  end
  data.recent = recent
  if req.file then
    data.last = vim.tbl_extend("force", fp or M.fingerprint(req), {
      file = require("slop.core.project").relpath(req.file, root),
      name = req.name,
      line = req.line,
    })
  else
    -- nothing on disk to run again: but the last request is not the one of a file run before it either
    data.last = { buffer = true }
  end
  M.save(root)
end

--- MRU rank of an id (1 = most recent), nil when never run.
---@param root string
---@return table<string, integer>
function M.ranks(root)
  local out = {}
  for i, id in ipairs(M.load(root).recent) do
    out[id] = i
  end
  return out
end

---@param root string
---@return string|false|nil env  (false = explicitly none)
function M.env(root)
  return M.load(root).env
end

---@param root string
---@param name string|false
function M.set_env(root, name)
  M.load(root).env = name
  M.save(root)
end

--- The last request run from a file. 2nd result: true when the last request ran from an unnamed buffer instead.
---@param root string
---@return slop.rest.Fingerprint|{file: string}|nil last, boolean buffer
function M.last(root)
  local l = M.load(root).last
  if type(l) ~= "table" then
    return nil, false
  end
  if type(l.file) == "string" and type(l.line) == "number" and (l.name == nil or type(l.name) == "string") then
    return l, false
  end
  return nil, l.buffer == true
end

return M
