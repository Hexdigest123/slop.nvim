--- Preflight shared by :Slop rest plan and execution. Walk the full dependency graph before any
--- transfer, including cached nodes: a fresh parent invalidates every result that used its old version.
local M = {}

local history = require("slop.modules.rest.history")
local runner = require("slop.modules.rest.runner")
local vars = require("slop.modules.rest.vars")
local project = require("slop.core.project")

local safe = { GET = true, HEAD = true, OPTIONS = true, TRACE = true }
-- These cookies select a backend, rotate on unrelated requests and convey no login identity.
local affinity = { AWSALB = true, AWSALBCORS = true, AWSALBTG = true, AWSALBTGCORS = true, ARRAffinity = true }

-- Ordering a request after another does not establish that they log in as the same user.
local function directly_uses(step, other)
  for _, edge in ipairs(step.edges) do
    if edge.parent == other then
      return true
    end
  end
  return false
end

-- Walk a diamond only once.
local function uses(step, other)
  if not step.ancestors then
    local ancestors = {}
    local function collect(node)
      for _, edge in ipairs(node.edges) do
        if not ancestors[edge.parent] then
          ancestors[edge.parent] = true
          collect(edge.parent)
        end
      end
    end
    collect(step)
    step.ancestors = ancestors
  end
  return step.ancestors[other]
end

local function digest(value)
  return vim.fn.sha256(vim.json.encode(value, { sort_keys = true }))
end

-- curl rewrites the Netscape jar on every transfer, including reordering lines and rolling expiry.
-- Compare cookie values by domain, path and name. An HttpOnly prefix is metadata, not a domain.
local function jar(step)
  local out = {}
  local file = step.resolved.cookie_jar and history.cookie_file(step.root, step.env)
  local now = os.time()
  for line in (file and project.read_file(file) or ""):gmatch("[^\r\n]+") do
    local domain, path, expiry, name, value = line:match("^([^\t]+)\t%u+\t([^\t]+)\t%u+\t(%d+)\t([^\t]+)\t(.*)$")
    if domain and not affinity[name] and (expiry == "0" or tonumber(expiry) > now) then
      domain = domain:gsub("^#HttpOnly_", ""):lower()
      local id = table.concat({ domain, path, name }, "\t")
      out[id] = vim.fn.sha256(value)
    end
  end
  return out
end

local function cookies_kept(step, record, historical)
  if not next(record.cookies) then
    return true
  end
  local now = jar(step)
  for id, value in pairs(record.cookies) do
    if not (historical and historical[id]) and now[id] ~= value then
      return false
    end
  end
  return true
end

local function cookie_scope(url)
  local host, path = url:match("^%a[%w+.-]*://([^/?#]+)([^?#]*)")
  host = (host or ""):gsub("^.*@", ""):gsub(":%d+$", ""):lower()
  return host, path and path ~= "" and path or "/"
end

-- Only a fallback for cookies imported from an earlier editor session. Once a response sets
-- a cookie, ownership is determined by the actual domain/path/name key, regardless of spelling.
local function likely_session(id)
  local name = id:match("[^\t]+$"):lower()
  return name:match("sid$")
    or name:find("session", 1, true)
    or name == "auth"
    or name == "access_token"
    or name == "jwt"
end

-- A cookie-authenticated create can depend on an already established session even without
-- issuing a Set-Cookie of its own. Only consider session cookies in this request's scope.
local function in_scope(id, host, path)
  local domain, scope = id:match("^([^\t]+)\t([^\t]+)\t")
  local domain_match = host == domain
    or (domain:sub(1, 1) == "." and (host == domain:sub(2) or vim.endswith(host, domain)))
  local prefix = vim.endswith(scope, "/") and scope or scope .. "/"
  return domain_match and (path == scope or vim.startswith(path, prefix))
end

-- Include competing cookie issuers in the plan before any side effects. An untried write
-- could displace a cached login too. Recheck at dispatch so we never repeat the login if
-- the earlier request left its cookie intact.
local function session_at_risk(step, plan)
  if not next(step.old.cookies) then
    return false
  end
  for i = 1, step.position - 1 do
    local prior = plan[i]
    if
      not prior.cached
      and prior.resolved
      and prior.resolved.cookie_jar == step.resolved.cookie_jar
      and not uses(step, prior)
    then
      for id in pairs(step.old.cookies) do
        if prior.old and prior.old.issued and prior.old.issued[id] then
          return true
        end
        if
          not (prior.old and prior.old.issued)
          and not safe[prior.req.method]
          and in_scope(id, cookie_scope(prior.resolved.url))
        then
          return true
        end
      end
    end
  end
  return false
end

-- Even a GET can change identity. Ask before it reinstates a cookie another login displaced,
-- whether that happened in this graph or in a separate run. A GET which only read it is safe.
local function switches_session(step)
  local old = step.old
  if old and old.restore and old.jar == step.resolved.cookie_jar then
    return true
  end
  if not (old and old.issued and next(old.issued) and old.jar == step.resolved.cookie_jar) then
    return false
  end
  if old.replaced then
    return true
  end
  local now = jar(step)
  for id in pairs(old.issued) do
    if old.cookies[id] and now[id] ~= old.cookies[id] then
      return true
    end
  end
  return false
end

-- The final response may come from an entirely different login, even when it depends
-- directly on the old one. Preserve only the narrow, observable rotation cases: a cookie
-- set on the 303 hop of a post/redirect/get, or a server error on a direct consumer.
local function rotation(step, other, res, sent)
  if not sent or not directly_uses(step, other) then
    return false
  end
  local authority = step.resolved.url:match("^https?://[^/?#]+")
  if not authority or authority ~= (res.url or ""):match("^https?://[^/?#]+") then
    return false
  end
  if res.status >= 500 and sent.status == res.status then
    return true
  end
  return sent.status == 303
    and step.resolved.method == "POST"
    and res.status >= 200
    and res.status < 300
    and res.meta
    and res.meta.num_redirects == 1
end

local function advance(step, other, before, now, set, changes, res, claims)
  local record = other.record
  for id, value in pairs(record.cookies) do
    if before[id] == value and now[id] ~= value then
      local sent = changes and changes[id:match("[^\t]+$")]
      if (sent and (now[id] == nil or sent.digest == now[id])) or (not changes and set[id:gsub("^%.", "")]) then
        if not now[id] and id:match("\tnonce$") and not uses(step, other) then
          -- A one-time nonce consumed by a sibling is not a reusable login.
          record.cookies[id] = nil
        elseif now[id] and now[id] ~= vim.fn.sha256("") and rotation(step, other, res, sent) then
          record.cookies[id] = now[id]
          if record.claims[id] then
            record.claims[id] = now[id]
          end
          claims[id] = nil
        else
          -- Retain the old credential fingerprint. Never adopt another account's cookie
          -- or erase our expectation of a session just because logout removed it.
          record.replaced = step.revision
          other.replaced_by = step
          other.displaced = other.displaced or {}
          other.displaced[id] = step
        end
      end
    end
  end
end

-- A cookie can be set to its previous value, so a before/after diff alone misses repeated logins.
-- Also remember changed entries from redirect hops, whose headers curl doesn't return in res.headers.
local function refresh_cookies(step, res, plan, changes)
  local owned, issued, claims = {}, {}, {}
  if not step.resolved.cookie_jar then
    return owned, issued, claims
  end
  local before, now = step.before, jar(step)
  step.before = nil
  local set = {}
  local origin_host, origin_path = cookie_scope(res.url or step.resolved.url)
  for _, h in ipairs(res.headers or {}) do
    if h[1]:lower() == "set-cookie" then
      local name = h[2]:match("^%s*([^=;%s]+)%s*=")
      if name then
        local domain, path = origin_host, origin_path:match("^(.+)/") or "/"
        for attr, value in h[2]:gmatch(";%s*([%a%-]+)%s*=%s*([^;]+)") do
          if attr:lower() == "domain" then
            domain = vim.trim(value):lower():gsub("^%.", "")
          elseif attr:lower() == "path" then
            path = vim.trim(value)
          end
        end
        set[table.concat({ domain, path, name }, "\t")] = true
      end
    end
  end
  local host, path = cookie_scope(step.resolved.url)
  for id, value in pairs(now) do
    local sent = changes and changes[id:match("[^\t]+$")]
    if set[id:gsub("^%.", "")] or (before[id] ~= value and (not changes or (sent and sent.digest == value))) then
      issued[id] = true
      claims[id] = value
    end
    if issued[id] or ((step.observed[id] or likely_session(id)) and in_scope(id, host, path)) then
      owned[id] = value
    end
  end
  -- Account for a cookie set only on a redirect, a consumed nonce and rotations on HTTP errors.
  -- A concurrent edit of the jar is not evidence that the server renewed an existing session.
  for _, other in ipairs(plan) do
    local record = other.record
    if other ~= step and record and record.cookies and record.jar == step.resolved.cookie_jar then
      advance(step, other, before, now, set, changes, res, claims)
    end
  end
  return owned, issued, claims
end

--- The URL authority and an explicit Host header both matter. Never log these values.
local function origin(resolved)
  if not resolved then
    return nil
  end
  local url = resolved.url
  local authority = url:match("^%a[%w+.-]*://[^/?#]*") or url:match("^[^/?#]*")
  local parts = { authority }
  for _, h in ipairs(resolved.headers) do
    if h[1]:lower() == "host" then
      parts[#parts + 1] = h[2]
    end
  end
  if not table.concat(parts):find("{{", 1, true) then
    return digest(parts)
  end
end

--- A cached response must supply the fields the consumers actually requested. In particular a
--- successful HTTP transfer of an error envelope cannot stand in for a login or a newly created ID.
local function problem(step, res)
  for ref in pairs(step.required) do
    local _, kind, path = vars.chain_ref(ref)
    if vars.from_response(res, kind, path) == nil then
      return "missing {{" .. ref .. "}}"
    end
  end
  -- An explicit # @depends can be cookie-based and have no field references at all.
  if step.dependency and (res.body or ""):find('"error"', 1, true) then
    local ok, data = pcall(vim.json.decode, res.body)
    local err = ok and type(data) == "table" and data.error
    if err and err ~= vim.NIL and err ~= "" and err ~= 0 and (type(err) ~= "table" or next(err)) then
      return "response contains an error"
    end
  end
end

local function versions(step)
  local deps = {}
  for _, edge in ipairs(step.edges) do
    deps[edge.parent.key] = edge.parent.record.revision
  end
  return deps
end

local function reusable(step)
  local old = step.old
  return old
    and old.res
    and not old.replaced
    and not step.pending
    and not step.dynamic
    and not step.prompt
    and (not old.expires or old.expires > os.time())
    and old.inputs == digest(step.resolved)
    and cookies_kept(step, old)
    and vim.deep_equal(old.deps, versions(step))
    and not problem(step, old.res)
end

--- Inputs which are independent of responses are fixed before confirmation. If a parent still has
--- to run, the second expansion replays the same dynamic values (including distinct inline UUIDs).
local function freeze(step)
  local ctx = step.opts.ctx
  local files, process, dynamic = {}, {}, {}
  step.opts.read_file = function(path)
    files[path] = files[path] or project.read_file(path)
    return files[path]
  end
  if ctx.process then
    ctx.process = function(name)
      process[name] = process[name] or os.getenv(name)
      return process[name]
    end
  end
  ctx.evaluate = function(expr)
    local v = vars.dynamic(expr, ctx)
    dynamic[#dynamic + 1] = v
    return v
  end
  step.replay = function()
    local i = 0
    ctx.pending = nil
    ctx.evaluate = function()
      i = i + 1
      return dynamic[i]
    end
    return runner.resolve(step.req, step.opts)
  end
end

local function dry_inputs(step)
  local ctx = step.opts.ctx
  step.opts.preview = true
  step.opts.read_file = function(path)
    local st = vim.uv.fs_stat(path)
    return st and st.type == "file" and project.read_file(path) or nil
  end
  ctx.evaluate = function(expr)
    local value, generate = vars.dynamic_source(expr, ctx)
    if not generate then
      return value
    end
    step.dynamic = true
    return "{{dynamic}}"
  end
  step.hidden = {}
  ctx.used = function(name, value)
    if vars.chain_ref(name) or require("slop.modules.rest.ai").sensitive(name) then
      table.insert(step.hidden, value)
    end
  end
  for _, p in ipairs(step.req.meta.prompt) do
    ctx.prompt[p.name] = "{{prompt}}"
    step.prompt = true
  end
end

local function check_origin(step, preliminary)
  local here = origin(step.resolved)
  local function matches(other)
    return (preliminary and (not here or not other)) or (here and here == other)
  end
  for _, edge in ipairs(step.edges) do
    if next(edge.refs) and not matches(origin(edge.parent.resolved)) then
      return "cannot pass a response between different origins"
    end
  end
  if step.self_ref and step.old and not matches(step.old.origin) then
    return "cannot reuse a response from a different origin"
  end
end

local conflict_message =
  "conflicting cookie dependencies: split the chain or name the required login after the other branch"

-- Simulate observed cookie issuers in execution order, before any transfers and as each new
-- response arrives. A direct login has to be current. An explicit current login can consume
-- data from a previous identity (e.g. an order ID); two indirect branches cannot pick a user
-- merely by the order they happen to run in. Never ask to retry an unsatisfiable chain.
local function conflicting_consumer(plan)
  local active, sessions = {}, {}
  for _, step in ipairs(plan) do
    local inherited, direct = {}, {}
    for _, edge in ipairs(step.edges) do
      for id, session in pairs(sessions[edge.parent]) do
        if session.issuer == edge.parent then
          if session.value ~= active[id] then
            return step
          end
          direct[id] = true
        end
      end
    end
    for _, edge in ipairs(step.edges) do
      for id, session in pairs(sessions[edge.parent]) do
        if session.value == active[id] then
          inherited[id] = session
        elseif not direct[id] then
          return step
        end
      end
    end
    local record = step.record or step.old
    if
      record
      and record.jar
      and step.resolved
      and record.jar == step.resolved.cookie_jar
      and record.origin == origin(step.resolved)
    then
      for cookie, value in pairs(record.claims or {}) do
        local id = record.jar .. "\0" .. cookie
        active[id] = value
        inherited[id] = { issuer = step, value = value }
      end
    end
    sessions[step] = inherited
  end
end

--- Populate the run-local steps, never the session cache. A comment-only path through a read
--- dependency also needs confirmation for any write it would trigger further upstream.
function M.prepare(plan, dry)
  local warnings = {}
  plan[#plan].deliberate = true
  for i = #plan, 1, -1 do
    local step = plan[i]
    for _, edge in ipairs(step.edges) do
      local parent = edge.parent
      if step.deliberate and not edge.comment then
        parent.deliberate = true
      end
      for ref in pairs(edge.refs) do
        parent.required[ref] = true
      end
    end
  end
  for i, step in ipairs(plan) do
    step.position = i
    step.dependency = i < #plan
    local ctx = step.opts.ctx
    ctx.pending = {}
    for _, edge in ipairs(step.edges) do
      if not edge.parent.cached then
        ctx.pending[edge.parent.req.name] = true
        step.pending = true
      end
      if edge.parent.err or edge.parent.blocked then
        step.blocked = true
      end
    end
    if dry then
      dry_inputs(step)
    elseif step.pending then
      freeze(step)
    end
    step.resolved, step.err, step.missing = runner.resolve(step.req, step.opts)
    if not step.err then
      step.err = check_origin(step, true)
    end
    if step.err and not dry then
      return nil, step
    end
    local candidate = step.dependency and not step.err and reusable(step)
    if candidate and not session_at_risk(step, plan) then
      step.cached, step.record = true, step.old
    elseif
      step.dependency
      and not step.err
      and not step.blocked
      and (not safe[step.req.method] or switches_session(step))
      and (step.old or not step.deliberate)
    then
      step.warning = safe[step.req.method] and "session switch"
        or not step.deliberate and "comment-like body"
        or "repeat write"
      warnings[#warnings + 1] = ("%s %s (%s)"):format(step.req.method, step.req.name, step.warning)
    end
  end
  local conflict = conflicting_consumer(plan)
  if conflict then
    conflict.err = conflict_message
    if not dry then
      return nil, conflict
    end
  end
  return warnings
end

--- Final binding after successful upstream transfers. Provisional values are never sent.
function M.bind(step, plan)
  -- An unseen read can turn out to be a cookie issuer. Stop before the next write if it
  -- displaced a later cached dependency which was not included in the original confirmation.
  for _, other in ipairs(plan) do
    if other.cached and other.replaced_by and other.replaced_by.position < other.position then
      return nil, "an earlier request changed a cached session; review the dependency order"
    end
  end
  local conflict = conflicting_consumer(plan)
  if conflict then
    return nil, conflict_message, conflict.req
  end
  -- A confirmation can stay open long enough for an upstream credential to expire or be cleared.
  for _, edge in ipairs(step.edges) do
    local parent = edge.parent
    local record = parent.record
    for id, changed in pairs(parent.displaced or {}) do
      if
        record.claims[id]
        or changed.position < parent.position
        or not directly_uses(step, changed)
        or not (changed.record and changed.record.claims and changed.record.claims[id])
      then
        return nil, conflict_message
      end
    end
    if
      not record.res
      or (record.expires and record.expires <= os.time())
      or not cookies_kept(parent, record, parent.displaced)
    then
      return nil, "dependency changed or expired; check its session before continuing"
    end
  end
  if step.replay then
    step.resolved, step.err = step.replay()
    step.pending = nil
  end
  if not step.err then
    step.err = check_origin(step, false)
  end
  if step.dependency and not step.err and reusable(step) then
    step.cached, step.record = true, step.old
  end
  return step.resolved, step.err
end

--- Keep an attempt even after failure or cancellation, so a write cannot be retried silently.
function M.start(step, cache, revision)
  step.revision = revision
  step.before = jar(step)
  step.observed = {}
  if next(step.before) then
    for _, record in pairs(cache) do
      if record.jar == step.resolved.cookie_jar then
        for id in pairs(record.issued or {}) do
          step.observed[id] = true
        end
      end
    end
  end
  if step.key then
    step.record = { revision = revision }
    -- If a previously required cookie was lost, a 200 login form (or a response which simply
    -- leaves a different user's cookie in the jar) is not evidence that login succeeded.
    -- Keep this requirement even across a failed attempt.
    local old = step.old
    if old and old.jar and old.jar == step.resolved.cookie_jar and old.origin == origin(step.resolved) then
      local restore = vim.tbl_extend("force", {}, old.restore or {})
      for id in pairs(old.claims or {}) do
        if old.replaced or (old.cookies[id] and step.before[id] ~= old.cookies[id]) then
          restore[id] = true
        end
      end
      if next(restore) then
        step.record.restore, step.record.jar, step.record.origin = restore, old.jar, old.origin
      end
    end
    cache[step.key] = step.record
  end
end

local function invalidate(step)
  for _, edge in ipairs(step.edges) do
    local parent = edge.parent
    if parent.record.res then
      parent.record.res = nil
      invalidate(parent)
    end
  end
end

function M.complete(step, res, plan, transfer_error, changes)
  local owned, issued, claims = refresh_cookies(step, res, plan, changes)
  if res.status == 401 or res.status == 403 then
    invalidate(step)
  end
  if transfer_error or res.status <= 0 or res.status >= 400 then
    return
  end
  local err = problem(step, res)
  if err then
    return err
  end
  if not step.key then
    return
  end
  local record = step.record
  for id in pairs(record.restore or {}) do
    if not issued[id] or owned[id] == vim.fn.sha256("") then
      return "login did not restore the required session cookie"
    end
  end
  record.restore = nil
  record.res, record.origin = res, origin(step.resolved)
  record.jar, record.env = step.resolved.cookie_jar, step.env
  record.issued, record.claims = issued, claims
  record.inputs, record.cookies, record.deps = digest(step.resolved), owned, versions(step)
  -- OAuth token responses can advertise a lifetime. Never interpret arbitrary JSON as credentials.
  if (res.body or ""):find('"expires_in"', 1, true) then
    local ok, data = pcall(vim.json.decode, res.body)
    if ok and type(data) == "table" and (data.access_token or data.token) and tonumber(data.expires_in) then
      record.expires = os.time() + tonumber(data.expires_in)
      if record.expires <= os.time() then
        record.res = nil
        return "credential already expired"
      end
    end
  end
end

--- Preview only the origin. Paths can contain unlabelled secrets, and queries and userinfo often do.
local function target(step)
  local url = step.resolved and step.resolved.url or step.req.url
  local scheme, host, rest = url:match("^(https?://)([^/?#]*)(.*)$")
  if not host then
    return "•••"
  end
  host = host:gsub("^.*@", "")
  local function hidden(value)
    return value ~= "" and (host:find(value, 1, true) or value:find(host, 1, true))
  end
  local raw_host = (step.req.url:match("^https?://([^/?#]*)") or ""):gsub("^.*@", "")
  -- An unescaped '/', '?' or '#' in userinfo may have cut the authority inside a password.
  local bare = host:gsub(":%d+$", "")
  if
    rest:find("@", 1, true)
    or not (bare:match("^[%w%.%-]+$") or bare:match("^%[[%x:%.]+%]$"))
    or (host ~= raw_host and (#step.hidden > 0 or #step.opts.ctx.secrets > 0))
  then
    host = "•••"
  else
    for _, v in ipairs(step.hidden) do
      if hidden(v) then
        host = "•••"
      end
    end
    for _, s in ipairs(step.opts.ctx.secrets) do
      if hidden(s.value) then
        host = "•••"
      end
    end
  end
  return scheme .. host .. (rest == "" and "" or rest == "/" and "/" or "/…")
end

local function identifier(s)
  return s:match("^%$?[%w_%.%-]+$")
    or s:match("^%$dotenv%s+[%w_%.%-]+$")
    or s:match("^%$processEnv%s+[%w_%.%-]+$")
    or "…"
end

function M.lines(plan)
  local lines = {}
  for i, step in ipairs(plan) do
    local r = step.req
    local notes = {
      step.err and "blocked"
        or step.blocked and "blocked by dependency"
        or step.cached and "cached"
        or i == #plan and "target"
        or "dependency",
    }
    for _, p in ipairs(r.meta.prompt) do
      notes[#notes + 1] = "prompt: " .. identifier(p.name)
    end
    if step.dynamic then
      notes[#notes + 1] = "dynamic"
    end
    for _, name in ipairs(step.missing or {}) do
      notes[#notes + 1] = "missing: " .. identifier(name)
    end
    if step.err == conflict_message then
      notes[#notes + 1] = "conflicting cookie dependencies"
    elseif step.err and not step.resolved then
      notes[#notes + 1] = "missing include"
    elseif step.err and #(step.missing or {}) == 0 then
      notes[#notes + 1] = "different origins"
    end
    if step.warning then
      notes[#notes + 1] = "confirm: " .. step.warning
    end
    local name = (r.name or ""):match("^[%w_%.%-]+$") or ("L" .. r.line)
    lines[i] = ("%d. %s  %s %s  [%s]"):format(i, name, r.method, target(step), table.concat(notes, "; "))
  end
  return lines
end

return M
