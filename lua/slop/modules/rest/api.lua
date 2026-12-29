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
  responses = {}, ---@type table<string, table<string, table>>  root -> rkey(request) -> attempt + cache metadata
  prompts = {}, ---@type table<string, table<string, string>>                root + env -> var -> last answer
  results = {}, ---@type table<string, table>                                root -> last entry {req, resolved, res, err}
  failed = {}, ---@type table<string, table>                                 root -> last failed entry
  last = {}, ---@type table<string, {req: slop.rest.Request, fp: slop.rest.Fingerprint}>  root -> last run (session)
  handle = nil, ---@type slop.rest.RunHandle?
  running = false, -- includes time waiting for @prompt answers, between curl processes
  seq = 0,
  lifetime = 0,
  pickers = {},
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

--- A login belongs to one environment and one source, including for two unnamed buffers in the same project.
---@param req slop.rest.Request
---@param env string|false
---@return string
local function rkey(req, env)
  return table.concat({ env or "", req.file or ("#" .. tostring(req._buf)), req.name }, "\0")
end

local function file_default(file, root)
  local env = require("slop.modules.rest.env")
  local _, files = env.load(file, root, nil)
  return vim.tbl_contains(env.names(files), "dev") and "dev" or nil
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
    return file_default(opts.file, root)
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

--- Freeze the selection for a run. With no explicit selection the default is local to each dependency's file.
local function run_env(root)
  local selected = history().env(root)
  local by_file = {}
  return function(req)
    if selected == false or type(selected) == "string" then
      return selected
    end
    local file = env_file(req)
    if by_file[file] == nil then
      by_file[file] = file_default(file, root) or false
    end
    return by_file[file]
  end
end

---@param req slop.rest.Request
---@param root? string
---@param env? string|false  nil: current selection; false: no environment
---@return slop.rest.Response?
function M.response(req, root, env)
  root = root or M.root()
  if not req.name or not S.responses[root] then
    return nil
  end
  if env == nil then
    env = M.current_env(root, { file = env_file(req) }) or false
  end
  local record = S.responses[root][rkey(req, env)]
  -- A mixed-identity chain may still need the ID produced under the earlier session.
  if record and record.replaced and not (S.running and record.replaced == S.seq) then
    return nil
  end
  if record and (not record.expires or record.expires > os.time()) then
    return record.res
  end
end

--- Variable context for `req`.
---@param req slop.rest.Request
---@param root string
---@param prompt table<string, string>
---@param find? fun(name: string, from: slop.rest.Request): slop.rest.Request?  request `name` as `from` means it
---  (default: lookup(): the same file first, then the root)
---@param env_of? fun(req: slop.rest.Request): string|false
---@return slop.rest.VarCtx
function M.ctx(req, root, prompt, find, env_of)
  local c = cfg()
  local env = require("slop.modules.rest.env")
  local file = env_file(req)
  env_of = env_of or run_env(root)
  local envvars, _, private = env.load(file, root, env_of(req))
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
      local r = found[name]
      return r and M.response(r, root, env_of(r)) or nil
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
  return discover().loaded_buf(file)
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
---@param scope string
---@param seq integer
---@param cb fun(answers: table<string, string>?)
local function ask_prompts(req, scope, seq, cb)
  local list = req.meta and req.meta.prompt or {}
  local answers = {}
  S.prompts[scope] = S.prompts[scope] or {}
  local i = 0
  local function next_prompt()
    if seq ~= S.seq then
      return
    end
    i = i + 1
    local p = list[i]
    if not p then
      return cb(answers)
    end
    local private = p.private or require("slop.modules.rest.ai").sensitive(p.name)
    local function answer(value)
      if seq ~= S.seq then
        return
      end
      if value == nil then
        return cb(nil)
      end
      answers[p.name] = value
      if not private then
        S.prompts[scope][p.name] = value
      end
      vim.schedule(next_prompt)
    end
    local prompt = (p.desc or p.name) .. ": "
    if private then
      S.prompts[scope][p.name] = nil
      -- inputsecret never records input history (including ShaDa). Esc and empty input both cancel.
      local ok, value = pcall(vim.fn.inputsecret, prompt)
      answer(ok and value ~= "" and value or nil)
    else
      vim.ui.input({ prompt = prompt, default = S.prompts[scope][p.name] }, answer)
    end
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
  if not S.running then
    return false
  end
  S.running = false
  S.seq = S.seq + 1
  local handle = S.handle
  S.handle = nil
  if handle then
    pcall(handle.cancel, handle)
  end
  show_stopped("request cancelled")
  log().notify("request cancelled", vim.log.levels.INFO)
  return true
end

--- Parse a buffer (unsaved edits count).
---@param buf integer
---@return slop.rest.File
local function parse_buf(buf)
  local name = api.nvim_buf_get_name(buf)
  local lines = api.nvim_buf_get_lines(buf, 0, -1, false)
  local path = name ~= "" and vim.fs.normalize(name, { expand_env = false }) or nil
  local parsed = require("slop.modules.rest.parser").parse(lines, path)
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
    return nil -- no live source: never replay its old contents
  end
  return history().locate(parsed.requests, fp or history().fingerprint(req))
end

--- Does this step retry the failed request? Compare against the source at dispatch;
--- lines can move while the response is in flight.
---@param failed table
---@param step table
---@param requests slop.rest.Request[]
---@return boolean
local function retries(failed, step, requests)
  local ra, rb = failed.req, step.req
  if ra.file ~= rb.file or ra._buf ~= rb._buf or failed.env ~= (step.env or nil) then
    return false
  end
  -- Two requests can share a name or URL, or occupy the same line after an edit.
  local found = history().locate(requests, failed.fp or history().fingerprint(ra))
  return found ~= nil and found.line == rb.line
end

--- Build a run-local snapshot. Neither building nor previewing it creates state or alters cached responses.
local function build_plan(req, root, env_of)
  local c, steps = cfg(), {}
  -- one resolution per name and file for the whole run (the plan and every {{name.response...}})
  local names = {} ---@type table<string, {[1]: slop.rest.Request?, [2]: string?}>
  local function find(name, from)
    local key = (from.file or "[buffer]") .. "\n" .. name
    if not names[key] then
      names[key] = { lookup(name, from, root) }
    end
    return names[key][1], names[key][2]
  end

  local order, err, edges = require("slop.modules.rest.chain").plan(req, {
    lookup = find,
    headers = c.headers,
    context = function(r)
      local env = env_of(r)
      local key = r.name and rkey(r, env)
      local ctx = M.ctx(r, root, {}, find, env_of)
      local step = {
        req = r,
        key = key,
        old = key and S.responses[root] and S.responses[root][key],
        root = root,
        env = env,
        required = {},
        opts = {
          ctx = ctx,
          timeout = c.timeout,
          follow_redirects = c.follow_redirects,
          -- The jar is only created and checked for writing at dispatch.
          cookie_jar = c.cookies
              and require("slop.core.project").dir({ root = root }, "state", "rest", history().cookie_name(env))
            or false,
          insecure = c.insecure,
          headers = c.headers,
        },
      }
      local response = ctx.response
      ctx.response = function(name)
        if name == r.name then
          step.self_ref = true
        end
        return response(name)
      end
      steps[r] = step
      return ctx
    end,
  })
  if not order then
    return nil, err
  end
  local plan = {}
  for i, r in ipairs(order) do
    local step = steps[r]
    step.edges = edges[r]
    for _, edge in ipairs(step.edges) do
      edge.parent = steps[edge.req]
    end
    plan[i] = step
  end
  return plan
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
  local planning = require("slop.modules.rest.plan")
  M.cancel()
  S.seq = S.seq + 1
  local seq = S.seq
  S.running = true
  local env_of = run_env(root)
  local plan, perr = build_plan(req, root, env_of)

  -- what identifies each request later (rerun, last, fix), taken from the files as they are now
  local fps = {} ---@type table<slop.rest.Request, slop.rest.Fingerprint>
  local retry
  for _, step in ipairs(plan or {}) do
    local requests = parsed_of(step.req).requests
    fps[step.req] = history().fingerprint(step.req, requests)
    if S.failed[root] and retries(S.failed[root], step, requests) then
      retry = step.req
    end
  end

  local function finish(entry)
    if seq ~= S.seq then
      return
    end
    S.handle, S.running = nil, false
    entry.env, entry.root, entry.fp = env_of(entry.req) or nil, root, fps[entry.req]
    if entry.err and not entry.res and entry.req.name then
      local record = responses(root)[rkey(entry.req, entry.env or false)]
      if record then
        record.res = nil
      end
    end
    S.results[root] = entry
    if entry.err or (entry.res and entry.res.status >= 400) then
      S.failed[root] = entry
    elseif entry.req == retry then
      S.failed[root] = nil -- it works now: `fix` must not bring up the old failure
    end
    if show then
      view.show(entry)
    end
    if opts.on_done then
      opts.on_done(entry)
    end
  end

  local remembered = false
  local function remember()
    if not remembered then
      remembered = true
      S.last[root] = { req = req, fp = fps[req] }
      history().touch(root, req, fps[req])
    end
  end

  if not plan then
    fps[req] = history().fingerprint(req, parsed_of(req).requests)
    remember()
    log().notify(perr --[[@as string]], vim.log.levels.ERROR)
    return finish({ req = req, err = perr })
  end

  local function invalid(r, err)
    -- `last` after correcting a missing variable must not replay an earlier, unrelated request.
    remember()
    local msg = ("%s: %s"):format(label(r), err)
    log().notify(msg, vim.log.levels.ERROR)
    local b = buf_of(r.file) or r._buf
    if b then
      M.lint(b, {
        { lnum = r.line - 1, col = 0, severity = vim.diagnostic.severity.ERROR, message = err, source = "slop" },
      })
    end
    return finish({ req = r, err = msg })
  end

  local function send(i)
    if seq ~= S.seq then
      return
    end
    while plan[i].cached do
      i = i + 1
    end
    local step = plan[i]
    local r, env, is_target = step.req, step.env, i == #plan
    local resolved, err, blocked = planning.bind(step, plan)
    if err then
      return invalid(blocked or r, err)
    end
    if step.cached then
      return send(i + 1)
    end
    local b = buf_of(r.file) or r._buf
    if
      b
      and api.nvim_buf_is_valid(b)
      and #vim.diagnostic.get(b, { namespace = diag_ns(), severity = vim.diagnostic.severity.ERROR }) > 0
    then
      M.lint(b)
    end
    local hide = hidden(step.opts.ctx.secrets)
    local id = history().id(r, root)
    events.emit("rest", "Request", { id = id, name = r.name, method = resolved.method })
    if seq ~= S.seq then
      return
    end
    if show then
      view.running({
        req = r,
        fp = fps[r],
        resolved = resolved,
        hide = hide,
        env = env or nil,
        root = root,
        running = is_target and true or ("dependency " .. label(r)),
      })
    end
    if seq ~= S.seq then
      return -- a handler fired while opening the view cancelled or replaced this run
    end
    if resolved.cookie_jar then
      resolved.cookie_jar = history().cookie_jar(root, env)
    end
    planning.start(step, responses(root), seq)
    local completed = false
    local handle = require("slop.modules.rest.runner").execute(resolved, function(res, rerr, cookies)
      if seq ~= S.seq then
        return
      end
      completed = true
      S.handle = nil
      local issue = res and planning.complete(step, res, plan, rerr, cookies) or nil
      events.emit("rest", "Response", {
        id = id,
        name = r.name,
        status = res and res.status or 0,
        time_ms = res and res.time_ms or 0,
        ok = res ~= nil and rerr == nil and not issue and res.status > 0 and res.status < 400,
      })
      if seq ~= S.seq then
        return
      end
      local msg = rerr and rerr.message or issue
      if not msg and (res.status == 0 or (not is_target and res.status >= 400)) then
        msg = vim.trim(("HTTP %d %s"):format(res.status, res.reason or ""))
      end
      if msg and not is_target then
        msg = ("dependency '%s' failed: %s"):format(label(r), msg)
        log().notify(msg, vim.log.levels.ERROR)
      end
      local entry = { req = r, resolved = resolved, hide = hide, res = res, err = msg, env = env or nil }
      if is_target or msg then
        return finish(entry)
      end
      if r == retry then
        S.failed[root] = nil
      end
      send(i + 1)
    end)
    -- A transport or a handler can complete or cancel synchronously.
    if not completed and handle then
      if seq == S.seq then
        S.handle = handle
      else
        pcall(handle.cancel, handle)
      end
    end
  end

  local waited = false
  local function begin()
    if seq ~= S.seq then
      return
    end
    if waited then
      -- A UI may be asynchronous. Approval belongs to the source the user was shown.
      for _, step in ipairs(plan) do
        local r, ctx = step.req, step.opts.ctx
        local now = M.relocate(r, fps[r])
        local fresh = now and M.ctx(now, root, {}, nil, env_of)
        if
          not now
          or now.name ~= r.name
          or history().fingerprint(now).text ~= fps[r].text
          or not vim.deep_equal(now.meta, r.meta)
          or not vim.deep_equal(fresh.file, ctx.file)
          or not vim.deep_equal(fresh.env, ctx.env)
          or not vim.deep_equal(fresh.dotenv, ctx.dotenv)
        then
          M.cancel()
          log().notify("request or environment changed while waiting; run again", vim.log.levels.WARN)
          return
        end
      end
    end
    remember()
    send(1)
  end

  local function prepare()
    local warnings, bad = planning.prepare(plan, false)
    if seq ~= S.seq then
      return
    end
    if bad then
      return invalid(bad.req, bad.err)
    end
    if #warnings == 0 then
      return begin()
    end
    waited = true
    vim.ui.select({ "Cancel", "Run" }, {
      prompt = "Run these dependencies? " .. table.concat(warnings, ", "),
    }, function(choice)
      if seq == S.seq then
        if choice == "Run" then
          begin()
        else
          M.cancel()
        end
      end
    end)
  end

  -- No earlier dependency may have side effects if any later prompt is cancelled.
  local function prompt(i)
    if seq ~= S.seq then
      return
    end
    local step = plan[i]
    if not step then
      return prepare()
    end
    waited = waited or #step.req.meta.prompt > 0
    ask_prompts(step.req, root .. "\0" .. (step.env or ""), seq, function(answers)
      if not answers then
        return M.cancel()
      end
      step.opts.ctx.prompt = answers
      prompt(i + 1)
    end)
  end
  prompt(1)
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

local function preview_lines(req, root)
  local plan, err = build_plan(req, root, run_env(root))
  if not plan then
    -- Dependency names can be arbitrary text. Do not copy raw file content into the preview.
    return nil, err:find("dependency cycle", 1, true) and "dependency cycle" or "unknown dependency"
  end
  local planning = require("slop.modules.rest.plan")
  planning.prepare(plan, true)
  return planning.lines(plan)
end

--- Return sanitized plan lines without changing the result, run, prompts, history or editor.
---@param name? string
---@return string[]? lines, string? error
function M.plan(name)
  local r
  if name and name ~= "" then
    r = M.find(name)
    if not r then
      return nil, "unknown request"
    end
  elseif vim.bo.filetype == "http" then
    r = M.request_at_cursor()
  end
  if not r then
    return nil, "no request under the cursor"
  end
  return preview_lines(r, M.root())
end

local function show_plan(lines, err)
  if lines then
    require("slop.modules.rest.view").plan(lines)
  else
    log().notify(err, vim.log.levels.WARN)
  end
end

function M.plan_cmd(name)
  if (not name or name == "") and vim.bo.filetype ~= "http" then
    return M.pick(true)
  end
  show_plan(M.plan(name))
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

--- Keep delayed picker callbacks bound to the module lifetime in which they were opened.
local function pick(items, opts)
  local lifetime, on_select = S.lifetime, opts.on_select
  local handle, closed
  local preview = opts.preview
  if preview then
    opts.preview = function(...)
      if lifetime == S.lifetime then
        return preview(...)
      end
    end
  end
  opts.on_select = function(...)
    closed = true
    if handle then
      S.pickers[handle] = nil
    end
    if lifetime == S.lifetime then
      on_select(...)
    end
  end
  handle = require("slop.core.ui.picker").pick(items, opts)
  if handle and not closed then
    S.pickers[handle] = true
  end
end

--- Picker over every request under the root (recent first).
function M.pick(planning)
  local root = M.root()
  local reqs = discover().requests(root)
  if #reqs == 0 then
    log().notify(("no .http/.rest files under %s"):format(root), vim.log.levels.WARN)
    return
  end
  local project = require("slop.core.project")
  local ranks = history().ranks(root)
  local items, by_file = {}, {}
  local wfile, wtitle = 0, 0
  for i, r in ipairs(reqs) do
    local rel = project.relpath(r.file, root)
    local title = r.title or r.name or "(untitled)"
    by_file[r.file] = by_file[r.file] or {}
    table.insert(by_file[r.file], r)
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
  -- The picker can outlive an edit. Resolve the selection against the same source
  -- as its variables and dependencies, using the original file order for disambiguation.
  local function selected(it, preview)
    it.fp = it.fp or history().fingerprint(it.req, by_file[it.req.file])
    local req = M.relocate(it.req, it.fp)
    if not req and not preview then
      log().notify("request no longer found in " .. it.rel .. "; reopen the picker", vim.log.levels.WARN)
    end
    return req
  end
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
  if planning then
    -- Third-party select backends may render the items themselves. Hand them only display text.
    local choices = {}
    for i, it in ipairs(items) do
      local r = it.req
      local name = (r.name or ""):match("^[%w_%.%-]+$") or ""
      choices[i] = { index = i, label = ("%s:%d  %s %s"):format(it.rel, r.line, r.method, name) }
    end
    return pick(choices, {
      prompt = "Plan request",
      title = "slop rest plan",
      format = function(it)
        return it.label
      end,
      on_select = function(it)
        local req = it and selected(items[it.index])
        if req then
          show_plan(preview_lines(req, root))
        end
      end,
    })
  end
  pick(items, {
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
      local req = selected(it, true)
      if not req then
        return
      end
      local lines = M.block_lines(req)
      local res = M.response(req, root)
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
      return { lines = lines, filetype = "http", path = req.file }
    end,
    actions = { ["<C-e>"] = "edit", ["<C-v>"] = "vsplit" },
    on_select = function(it, action)
      local req = it and selected(it)
      if not req then
        return
      end
      if action == "edit" or action == "vsplit" then
        local buf = action == "edit" and buf_of(req.file)
        if buf then
          api.nvim_win_set_buf(0, buf) -- :edit would try to reload the modified source
        else
          vim.cmd[action](vim.fn.fnameescape(req.file))
        end
        pcall(api.nvim_win_set_cursor, 0, { req.line, 0 })
        return
      end
      M.run(req, { root = root })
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
  pick(items, {
    prompt = "Env",
    title = "rest env" .. (cur and (" (" .. cur .. ")") or ""),
    on_select = function(choice)
      if choice then
        M.env(choice)
      end
    end,
  })
end

local function active_jar()
  local root = M.root()
  local file = vim.bo.filetype == "http" and api.nvim_buf_get_name(0) or nil
  local view = package.loaded["slop.modules.rest.view"]
  if view and require("slop.core.ui.scratch").name(api.nvim_get_current_buf()) == view.NAME then
    local entry = view.current()
    file = entry and entry.req.file
  end
  local env = M.current_env(root, { file = file and file ~= "" and file or env_file({}) })
  return history().cookie_file(root, env), root, env
end

--- Delete (clear) the cookie jar of the selected environment.
function M.clear_cookies()
  local path, root, env = active_jar()
  if path and not os.remove(path) then
    return log().notify("could not clear cookie jar", vim.log.levels.ERROR)
  end
  for _, record in pairs(S.responses[root] or {}) do
    if record.jar and record.env == (env or false) then
      record.res = nil
    end
  end
  log().notify("cookie jar cleared", vim.log.levels.INFO)
end

--- Open the cookie jar file.
function M.open_cookies()
  local path = active_jar()
  if not path then
    log().notify("cookie jar is empty", vim.log.levels.INFO)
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
  M.cancel()
  S.responses, S.prompts, S.results, S.failed, S.last = {}, {}, {}, {}, {}
end

function M.teardown()
  S.lifetime = S.lifetime + 1
  M.reset()
  S.seq = S.seq + 1
  local pickers = S.pickers
  S.pickers = {}
  for handle in pairs(pickers) do
    pcall(handle.close)
  end
  vim.diagnostic.reset(diag_ns())
end

return M
