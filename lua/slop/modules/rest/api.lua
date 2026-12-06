--- rest orchestration: run (with chaining + prompts), pick, last, env, cancel, lint.
---@class slop.rest.api
local M = {}

local api = vim.api

local function log()
  return require("slop.core.log").scope("rest")
end
local function cfg()
  return require("slop.config").get("rest")
end
local discover = function()
  return require("slop.modules.rest.discover")
end
local history = function()
  return require("slop.modules.rest.history")
end

---@class slop.rest.State
local S = {
  responses = {}, ---@type table<string, table<string, slop.rest.Response>>  root -> rkey(request) -> response
  prompts = {}, ---@type table<string, table<string, string>>                root -> var -> last answer
  results = {}, ---@type table<string, table>                                root -> last entry {req, resolved, res, err}
  failed = {}, ---@type table<string, table>                                 root -> last failed entry
  last = {}, ---@type table<string, {req: slop.rest.Request, fp: slop.rest.Fingerprint}>  root -> last run (session)
  handle = nil, ---@type slop.rest.RunHandle?
  seq = 0,
}
M._state = S

--- Project root for rest: the buffer's root (default: current); for the result buffer, the root of the request
--- it shows (not the cwd's).
---@param buf? integer
---@return string
function M.root(buf)
  buf = (buf == nil or buf == 0) and api.nvim_get_current_buf() or buf --[[@as integer]]
  local view = package.loaded["slop.modules.rest.view"]
  if view and require("slop.core.ui.scratch").name(buf) == view.NAME then
    local e = view.current()
    if e and e.root then
      return e.root
    end
  end
  return require("slop.core.project").root(buf)
end

local function responses(root)
  S.responses[root] = S.responses[root] or {}
  return S.responses[root]
end

--- Key of a named request in the response store: its file and its name. Two files may each have a `login`
--- (prod.http, staging.http): by name alone, one's token would be sent to the other's server.
---@param req slop.rest.Request
---@return string
local function rkey(req)
  return (req.file or "[buffer]") .. "\n" .. req.name
end

--- Stored response of a request (the last one that completed; nil for unnamed requests).
---@param req slop.rest.Request
---@param root? string
---@return slop.rest.Response?
function M.response(req, root)
  return req.name and responses(root or M.root())[rkey(req)] or nil
end

--- Effective env name for a root: the persisted selection, else "dev" when it exists.
---@param root? string
---@param opts? {cached?: boolean, file?: string}  cached: never scan (statuslines; an earlier discovery is used);
---  file: only the env files this .http file sees (running a request must not scan the whole root: seconds for
---  "/" or $HOME)
---@return string?
function M.current_env(root, opts)
  root = root or M.root()
  local sel = history().env(root)
  if sel == false then
    return nil
  end
  if type(sel) == "string" then
    return sel
  end
  local env = require("slop.modules.rest.env")
  local names
  if opts and opts.file then
    names = env.names(select(2, env.load(opts.file, root, nil)))
  elseif opts and opts.cached then
    local d = discover().cached(root)
    if d then
      -- read the env files once per scan, not on every statusline redraw
      d.env_names = d.env_names or env.names(d.env_files)
      names = d.env_names
    end
  else
    names = env.names(discover().get(root).env_files)
  end
  if vim.tbl_contains(names or {}, "dev") then
    return "dev"
  end
  return nil
end

--- Parse the source of a request (buffer or file).
---@param req slop.rest.Request
---@return slop.rest.File
local function parsed_of(req)
  if req.file then
    return discover().parse(req.file)
  end
  return { vars = req._vars or {}, requests = req._requests or { req }, warnings = {} }
end

--- Resolve a request name: the requests of an unnamed buffer first (no file to look in), else discover.lookup()
--- (same file, then anywhere under the root).
---@param name string
---@param from slop.rest.Request|{}
---@param root string
---@return slop.rest.Request?, string? err
local function lookup(name, from, root)
  for _, r in ipairs(not from.file and from._requests or {}) do
    if r.name == name then
      return r
    end
  end
  return discover().lookup(name, from --[[@as slop.rest.Request]], root)
end

--- Path from which env files are looked up for `req` (unnamed buffers: the cwd).
---@param req slop.rest.Request
---@return string
local function env_file(req)
  return req.file or (vim.fn.getcwd() .. "/[buffer].http")
end

--- Variable context for `req`.
---@param req slop.rest.Request
---@param root string
---@param prompt table<string, string>
---@param find? fun(name: string, from: slop.rest.Request): slop.rest.Request?  request `name` as `from` means it
---  (default: lookup(): the same file first, then the root)
---@return slop.rest.VarCtx
function M.ctx(req, root, prompt, find)
  local c = cfg()
  local env = require("slop.modules.rest.env")
  local file = env_file(req)
  local envvars, _, private = env.load(file, root, M.current_env(root, { file = file }))
  local dot = env.dotenv(file, root, c.env_file)
  local found = {} ---@type table<string, slop.rest.Request|false>
  return {
    prompt = prompt,
    file = require("slop.modules.rest.parser").file_vars(parsed_of(req), req),
    env = envvars,
    private = private,
    dotenv = dot,
    process = c.process_env,
    dynamic = c.dynamic,
    secrets = {},
    response = function(name)
      -- the response of the request this name means HERE, not of any request of that name
      if found[name] == nil then
        local r ---@type slop.rest.Request?
        if name == req.name then
          r = req -- (a self reference: its own previous response)
        elseif find then
          r = find(name, req)
        else
          r = lookup(name, req, root)
        end
        found[name] = r or false
      end
      return found[name] and M.response(found[name], root) or nil
    end,
  }
end

--- The values of a variable context that must stay off the screen (result winbar), longest first: prompt answers
--- and what came from .env, a private env file or the process environment. Like ai.secret_values(), short values
--- of names that are not sensitive are kept (`PORT=3000`: no secret, and hiding every "true" garbles the line).
---@param secrets? slop.rest.Secret[]
---@return string[]
local function hidden(secrets)
  local sensitive = require("slop.modules.rest.ai").sensitive
  local out, seen = {}, {}
  for _, s in ipairs(secrets or {}) do
    local min = (s.source == "dotenv" or s.source == "process") and not sensitive(s.name) and 6 or 3
    if #s.value >= min and not seen[s.value] then
      seen[s.value] = true
      out[#out + 1] = s.value
    end
  end
  table.sort(out, function(a, b)
    return #a > #b
  end)
  return out
end

local function label(req)
  return req.name or (req.method .. " " .. req.url)
end

-- Diagnostics -------------------------------------------------------------------------------------

local function diag_ns()
  return require("slop.core.util").ns("rest.diagnostics")
end

---@param file? string
---@return integer?
local function buf_of(file)
  if not file then
    return nil
  end
  return discover().loaded_buf(vim.fs.normalize(file))
end

--- Parser warnings (+ `extra` errors) as diagnostics in an http buffer.
---@param buf integer
---@param extra? vim.Diagnostic[]
function M.lint(buf, extra)
  if not api.nvim_buf_is_valid(buf) then
    return
  end
  local parsed = require("slop.modules.rest.parser").parse(api.nvim_buf_get_lines(buf, 0, -1, false))
  local d = {}
  for _, w in ipairs(parsed.warnings) do
    d[#d + 1] =
      { lnum = w.lnum - 1, col = 0, severity = vim.diagnostic.severity.WARN, message = w.msg, source = "slop" }
  end
  vim.list_extend(d, extra or {})
  vim.diagnostic.set(diag_ns(), buf, d)
end

-- Prompts -----------------------------------------------------------------------------------------

---@param req slop.rest.Request
---@param root string
---@param cb fun(answers: table<string, string>?)
local function ask_prompts(req, root, cb)
  local list = req.meta and req.meta.prompt or {}
  local answers = {}
  S.prompts[root] = S.prompts[root] or {}
  local i = 0
  local function next_prompt()
    i = i + 1
    local p = list[i]
    if not p then
      return cb(answers)
    end
    vim.ui.input({
      prompt = (p.desc or p.name) .. ": ",
      default = S.prompts[root][p.name],
    }, function(value)
      if value == nil then
        return cb(nil)
      end
      answers[p.name] = value
      S.prompts[root][p.name] = value
      vim.schedule(next_prompt)
    end)
  end
  next_prompt()
end

-- Running -----------------------------------------------------------------------------------------

--- The result view still says "running" for a request that will never finish: say what happened instead.
---@param msg string
local function show_stopped(msg)
  local view = package.loaded["slop.modules.rest.view"]
  if view then
    view.stopped(msg)
  end
end

--- Cancel the request in flight.
function M.cancel()
  if S.handle and S.handle:is_active() then
    S.handle:cancel()
    S.handle = nil
    S.seq = S.seq + 1
    show_stopped("request cancelled")
    log().notify("request cancelled", vim.log.levels.INFO)
    return true
  end
  return false
end

---@param root string
---@param ctx slop.rest.VarCtx
---@return slop.rest.ResolveOpts
local function resolve_opts(root, ctx)
  local c = cfg()
  return {
    ctx = ctx,
    timeout = c.timeout,
    follow_redirects = c.follow_redirects,
    -- nil (no jar) when the root is not writable
    cookie_jar = c.cookies and history().cookie_jar(root) or false,
    insecure = c.insecure,
    headers = c.headers,
  }
end

--- Parse a buffer (unsaved edits count).
---@param buf integer
---@return slop.rest.File
local function parse_buf(buf)
  local name = api.nvim_buf_get_name(buf)
  local lines = api.nvim_buf_get_lines(buf, 0, -1, false)
  local parsed = require("slop.modules.rest.parser").parse(lines, name ~= "" and vim.fs.normalize(name) or nil)
  if name == "" then
    -- no file to re-read later: the buffer's variables and requests (dependencies) travel with each request
    for _, r in ipairs(parsed.requests) do
      r._vars, r._requests, r._buf = parsed.vars, parsed.requests, buf
    end
  end
  return parsed
end

--- The request `req` as it is NOW in its file (or in its unnamed buffer): edits apply, and a request that moved
--- is found again (history.locate()). nil when it is gone, or cannot be told from another one: a rerun must
--- never send a different request.
---@param req slop.rest.Request
---@param fp? slop.rest.Fingerprint  taken when it ran (default: of `req` alone)
---@return slop.rest.Request?
function M.relocate(req, fp)
  local parsed
  if req.file then
    parsed = discover().parse(req.file)
  elseif req._buf and api.nvim_buf_is_loaded(req._buf) and api.nvim_buf_get_name(req._buf) == "" then
    parsed = parse_buf(req._buf)
  else
    return req -- its unnamed buffer is gone: what ran is all there is
  end
  return history().locate(parsed.requests, fp or history().fingerprint(req))
end

--- Do two finished entries belong to the same request?
---@param a table
---@param b table
---@return boolean
local function same_request(a, b)
  local ra, rb = a.req, b.req
  if ra.file ~= rb.file then
    return false
  end
  if ra.name or rb.name then
    return ra.name == rb.name
  end
  return ra.line == rb.line or (a.fp ~= nil and b.fp ~= nil and a.fp.sig == b.fp.sig)
end

---@class slop.rest.RunOpts
---@field root? string
---@field on_done? fun(entry: table)   final entry {req, resolved?, res?, err?, env?, root, fp}
---@field show? boolean                 show in the result view (default true)

--- Run one request (plus its missing dependencies first).
---@param req slop.rest.Request
---@param opts? slop.rest.RunOpts
function M.run(req, opts)
  opts = opts or {}
  local root = opts.root or M.root()
  local show = opts.show ~= false
  local view = require("slop.modules.rest.view")
  local events = require("slop.core.events")
  M.cancel()
  S.seq = S.seq + 1
  local seq = S.seq
  local env = M.current_env(root, { file = env_file(req) })

  -- one resolution per name and file for the whole run (the plan and every {{name.response...}})
  local names = {} ---@type table<string, {[1]: slop.rest.Request?, [2]: string?}>
  local function find(name, from)
    local key = (from.file or "[buffer]") .. "\n" .. name
    if not names[key] then
      names[key] = { lookup(name, from, root) }
    end
    return names[key][1], names[key][2]
  end

  local plan, perr = require("slop.modules.rest.chain").plan(req, {
    lookup = find,
    has_response = function(r)
      -- a failed response (>= 400) does not satisfy a dependency: it runs again
      local res = M.response(r, root)
      return res ~= nil and (res.status or 0) < 400
    end,
    file_vars = function(r)
      return require("slop.modules.rest.parser").file_vars(parsed_of(r), r)
    end,
  })

  -- what identifies each request later (rerun, last, fix), taken from the files as they are now
  local fps = {} ---@type table<slop.rest.Request, slop.rest.Fingerprint>
  local function fingerprint(r)
    fps[r] = fps[r] or history().fingerprint(r, parsed_of(r).requests)
    return fps[r]
  end
  for _, r in ipairs(plan or { req }) do
    fingerprint(r)
  end

  local function finish(entry)
    if seq ~= S.seq then
      return
    end
    S.handle = nil
    entry.env, entry.root, entry.fp = env, root, fingerprint(entry.req)
    S.results[root] = entry
    if entry.err or (entry.res and entry.res.status >= 400) then
      S.failed[root] = entry
    elseif S.failed[root] and same_request(S.failed[root], entry) then
      S.failed[root] = nil -- it works now: `fix` must not bring up the old failure
    end
    if show then
      view.show(entry)
    end
    if opts.on_done then
      opts.on_done(entry)
    end
  end

  if not plan then
    log().notify(perr --[[@as string]], vim.log.levels.ERROR)
    return finish({ req = req, err = perr })
  end
  S.last[root] = { req = req, fp = fingerprint(req) }
  history().touch(root, req, fingerprint(req))

  local i = 0
  local function step()
    if seq ~= S.seq then
      return
    end
    i = i + 1
    local r = plan[i]
    if not r then
      return
    end
    local is_target = i == #plan
    ask_prompts(r, root, function(answers)
      if seq ~= S.seq then
        return
      end
      if not answers then
        S.seq = S.seq + 1
        show_stopped("request cancelled (prompt)")
        log().notify("request cancelled (prompt)", vim.log.levels.INFO)
        return
      end
      local ctx = M.ctx(r, root, answers, find)
      local resolved, err = require("slop.modules.rest.runner").resolve(r, resolve_opts(root, ctx))
      local b = buf_of(r.file)
      if not resolved then
        local msg = ("%s: %s"):format(label(r), err)
        log().notify(msg, vim.log.levels.ERROR)
        if b then
          M.lint(b, {
            { lnum = r.line - 1, col = 0, severity = vim.diagnostic.severity.ERROR, message = err, source = "slop" },
          })
        end
        return finish({ req = r, err = msg })
      end
      if b and #vim.diagnostic.get(b, { namespace = diag_ns(), severity = vim.diagnostic.severity.ERROR }) > 0 then
        M.lint(b) -- it resolves now: the "unresolved variable" of an earlier run is over
      end
      local hide = hidden(ctx.secrets)
      local id = history().id(r, root)
      events.emit("rest", "Request", { id = id, name = r.name, method = resolved.method })
      if show then
        view.running({
          req = r,
          resolved = resolved,
          hide = hide,
          env = env,
          root = root,
          running = is_target and true or ("dependency " .. label(r)),
        })
      end
      S.handle = require("slop.modules.rest.runner").execute(resolved, function(res, rerr)
        if seq ~= S.seq then
          return
        end
        -- (not what arrived of a transfer that failed: half a body is no response to chain from)
        if res and not rerr and r.name then
          responses(root)[rkey(r)] = res
        end
        events.emit("rest", "Response", {
          id = id,
          name = r.name,
          status = res and res.status or 0,
          time_ms = res and res.time_ms or 0,
          ok = res ~= nil and rerr == nil and res.status < 400,
        })
        if rerr then
          local msg = rerr.message
          if not is_target then
            msg = ("dependency '%s' failed: %s"):format(label(r), msg)
          end
          return finish({ req = r, resolved = resolved, hide = hide, res = res, err = msg })
        end
        if is_target then
          return finish({ req = r, resolved = resolved, hide = hide, res = res })
        end
        if res.status >= 400 then
          -- the target would only fail on {{name.response...}} (or use a failed login): stop and show why
          local msg = vim.trim(("dependency '%s' failed: HTTP %d %s"):format(label(r), res.status, res.reason or ""))
          log().notify(msg, vim.log.levels.ERROR)
          return finish({ req = r, resolved = resolved, hide = hide, res = res, err = msg })
        end
        step()
      end)
    end)
  end
  step()
end

-- Entry points ------------------------------------------------------------------------------------

--- Request under the cursor of an http buffer.
---@param buf? integer
---@return slop.rest.Request?
function M.request_at_cursor(buf)
  buf = (buf == nil or buf == 0) and api.nvim_get_current_buf() or buf
  local parsed = parse_buf(buf)
  -- bufwinid() is the FIRST window showing the buffer, not necessarily the one the user is in
  local win = buf == api.nvim_get_current_buf() and api.nvim_get_current_win() or vim.fn.bufwinid(buf)
  local lnum = win ~= -1 and api.nvim_win_get_cursor(win)[1] or 1
  return require("slop.modules.rest.parser").at(parsed, lnum)
end

--- Run the request under the cursor (http buffers).
function M.run_cursor()
  local req = M.request_at_cursor(0)
  if not req then
    log().notify("no request under the cursor", vim.log.levels.WARN)
    return
  end
  M.run(req)
end

--- Find a request by name (the current http buffer first, wherever its cursor is, then the whole root).
---@param name string
---@return slop.rest.Request?
function M.find(name)
  local root = M.root()
  local from = {}
  -- only an http buffer has requests of its own: "### Login" + "GET https://..." in a README are not one
  if vim.bo.filetype == "http" then
    local parsed = parse_buf(api.nvim_get_current_buf())
    from = { file = parsed.file, _requests = not parsed.file and parsed.requests or nil }
  end
  return lookup(name, from, root)
end

--- <leader>rr: in http buffers the request under the cursor, else the picker.
---@param name? string
function M.run_cmd(name)
  if name and name ~= "" then
    local r = M.find(name)
    if not r then
      log().notify(("unknown request '%s'"):format(name), vim.log.levels.ERROR)
      return
    end
    return M.run(r)
  end
  if vim.bo.filetype == "http" then
    return M.run_cursor()
  end
  M.pick()
end

--- Rerun the last request (re-read from its file: edits and fresh dynamic values apply). The request is found
--- again by what it is (history.locate()), never by its line number alone; when it cannot be told from the others
--- any more, nothing is sent.
function M.last()
  local root = M.root()
  local mem = S.last[root]
  if mem then
    -- this session's last run: also when it came from an unnamed buffer (nothing on disk points to that one)
    if mem.req.file then
      discover().invalidate(root, mem.req.file)
    end
    local found = M.relocate(mem.req, mem.fp)
    if not found then
      local where = mem.req.file and require("slop.core.project").relpath(mem.req.file, root) or "its buffer"
      log().notify(("last request not found in %s"):format(where), vim.log.levels.ERROR)
      return
    end
    return M.run(found, { root = root })
  end
  local last, buffer = history().last(root)
  if not last then
    local msg = buffer and "the last request ran in an unnamed buffer that is gone" or "no request has been run yet"
    log().notify(msg, vim.log.levels.WARN)
    return
  end
  local file = last.file:sub(1, 1) == "/" and last.file or vim.fs.joinpath(root, last.file)
  discover().invalidate(root, file)
  local found = history().locate(discover().parse(file).requests, last)
  if not found then
    log().notify(("last request not found in %s"):format(last.file), vim.log.levels.ERROR)
    return
  end
  M.run(found, { root = root })
end

--- Lines of a request's block (from its buffer if loaded, else from disk).
---@param req slop.rest.Request
---@return string[]
function M.block_lines(req)
  local b = buf_of(req.file)
  local lines
  if b then
    lines = api.nvim_buf_get_lines(b, req.start - 1, req.stop, false)
  elseif req.file then
    local all = vim.fn.readfile(req.file)
    lines = vim.list_slice(all, req.start, req.stop)
  else
    lines = {}
  end
  return lines
end

--- Picker over every request under the root (recent first).
function M.pick()
  local root = M.root()
  local reqs = discover().requests(root)
  if #reqs == 0 then
    log().notify(("no .http/.rest files under %s"):format(root), vim.log.levels.WARN)
    return
  end
  local project = require("slop.core.project")
  local ranks = history().ranks(root)
  local items = {}
  local wfile, wtitle = 0, 0
  for i, r in ipairs(reqs) do
    local rel = project.relpath(r.file, root)
    local title = r.title or r.name or "(untitled)"
    items[i] = { req = r, rel = rel, title = title, rank = ranks[history().id(r, root)], order = i }
    wfile = math.max(wfile, vim.fn.strdisplaywidth(rel))
    wtitle = math.max(wtitle, math.min(48, vim.fn.strdisplaywidth(title)))
  end
  table.sort(items, function(a, b)
    if a.rank and b.rank then
      return a.rank < b.rank
    elseif a.rank or b.rank then
      return a.rank ~= nil
    end
    return a.order < b.order
  end)
  local function pad(s, w)
    local d = vim.fn.strdisplaywidth(s)
    if d > w then
      -- cut by display cells, not characters: a CJK character takes two
      local n = vim.fn.strchars(s)
      repeat
        n = n - 1
        s = vim.fn.strcharpart(s, 0, n)
      until n <= 0 or vim.fn.strdisplaywidth(s) <= w - 1
      s = s .. "…"
      d = vim.fn.strdisplaywidth(s)
    end
    return s .. string.rep(" ", w - d)
  end
  require("slop.core.ui.picker").pick(items, {
    prompt = "Requests",
    title = "slop rest",
    format = function(it)
      return {
        { pad(it.rel, wfile), "SlopRestFile" },
        { " › ", "SlopDim" },
        { pad(it.title, wtitle) },
        { "  " },
        { pad(it.req.method, 7), "SlopRestMethod" },
        { " " .. it.req.url, "SlopDim" },
      }
    end,
    preview = function(it)
      local lines = M.block_lines(it.req)
      local res = M.response(it.req, root)
      if res then
        table.insert(
          lines,
          1,
          ("# last: %d %s · %s"):format(
            res.status,
            res.reason or "",
            require("slop.modules.rest.view").human_time(res.time_ms)
          )
        )
      end
      -- path: cloak masks the preview like the file the lines come from (Authorization:/Cookie: values)
      return { lines = lines, filetype = "http", path = it.req.file }
    end,
    actions = { ["<C-e>"] = "edit", ["<C-v>"] = "vsplit" },
    on_select = function(it, action)
      if not it then
        return
      end
      if action == "edit" or action == "vsplit" then
        vim.cmd[action == "edit" and "edit" or "vsplit"](vim.fn.fnameescape(it.req.file))
        pcall(api.nvim_win_set_cursor, 0, { it.req.line, 0 })
        return
      end
      M.run(it.req, { root = root })
    end,
  })
end

--- Select the env (picker over the names in http-client*.env.json under the root), or set it by name.
---@param name? string
function M.env(name)
  local root = M.root()
  local names = require("slop.modules.rest.env").names(discover().get(root, true).env_files)
  if name and name ~= "" then
    if name == "none" then
      history().set_env(root, false)
    else
      if not vim.tbl_contains(names, name) then
        log().notify(("env '%s' is not defined in any http-client*.env.json"):format(name), vim.log.levels.WARN)
      end
      history().set_env(root, name)
    end
    log().notify("env: " .. name, vim.log.levels.INFO)
    return
  end
  if #names == 0 then
    log().notify("no http-client.env.json under " .. root, vim.log.levels.WARN)
    return
  end
  local cur = M.current_env(root)
  local items = vim.list_extend({ "none" }, names)
  require("slop.core.ui.picker").pick(items, {
    prompt = "Env",
    title = "rest env" .. (cur and (" (" .. cur .. ")") or ""),
    on_select = function(choice)
      if choice then
        M.env(choice)
      end
    end,
  })
end

--- Delete (clear) the cookie jar of the root.
function M.clear_cookies()
  local root = M.root()
  local path = require("slop.core.project").dir({ root = root }, "state", "rest", "cookies.txt")
  os.remove(path)
  log().notify("cookie jar cleared", vim.log.levels.INFO)
end

--- Open the cookie jar file.
function M.open_cookies()
  local root = M.root()
  local path = require("slop.core.project").dir({ root = root }, "state", "rest", "cookies.txt")
  local st = vim.uv.fs_lstat(path)
  if not st then
    log().notify("cookie jar is empty", vim.log.levels.INFO)
    return
  end
  if st.type ~= "file" then
    -- (a link shipped by a repository would open whatever it points to)
    log().notify(("%s is no regular file: not opened"):format(path), vim.log.levels.WARN)
    return
  end
  vim.cmd.split(vim.fn.fnameescape(path))
end

--- Rerun what the result view shows (its file is re-read: edits apply). Like last(): rather nothing than another
--- request.
function M.rerun_view()
  local e = require("slop.modules.rest.view").current()
  if not (e and e.req) then
    return M.last()
  end
  local req = M.relocate(e.req, e.fp)
  if not req then
    local where = e.req.file and vim.fs.basename(e.req.file) or "its buffer"
    log().notify(("the shown request is no longer in %s: run it from there"):format(where), vim.log.levels.ERROR)
    return
  end
  -- the project of the shown request (env, cookie jar, responses), not the cwd's
  M.run(req, { root = e.root })
end

--- Statusline helper: "rest[env]" or "". Never scans the project (persisted selection or an earlier discovery).
---@return string
function M.status()
  local ok, env = pcall(M.current_env, nil, { cached = true })
  return ok and env and ("rest[" .. env .. "]") or ""
end

--- Last result / last failed result entry of the current root.
---@return table? last, table? failed
function M.results()
  local root = M.root()
  return S.results[root], S.failed[root]
end

--- Forget stored responses (all roots).
function M.reset()
  S.responses, S.prompts, S.results, S.failed, S.last = {}, {}, {}, {}, {}
end

return M
