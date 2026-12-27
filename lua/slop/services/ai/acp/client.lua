--- ACP client: agent lifecycle (spawn, initialize, authenticate), sessions and prompt turns. OWNER: edit.
--- Created through require("slop.services.ai.acp").client(); see that module for the public contract.
---@class slop.acp.client_mod
local M = {}

local rpc_mod = require("slop.services.ai.acp.rpc")

local PROTOCOL_VERSION = 1
local INIT_TIMEOUT = 60000
local CANCEL_GRACE = 5000

local function log()
  return require("slop.core.log").scope("acp")
end

-- Permission modes ---------------------------------------------------------------------------------
-- Agents may start sessions in a mode that approves actions on its own (e.g. claude-agent-acp follows
-- Claude Code's `permissions.defaultMode`). Those actions never reach our permission policy, so every
-- new session is switched to an "ask before acting" mode when the agent offers one.

-- Preferred ask-mode ids, in order (claude-agent-acp: "default" = "Manual"; ACP docs: "ask").
local ASK_IDS = { "default", "ask", "manual" }
-- Modes known to act without asking the client.
local AUTO_IDS = { auto = true, acceptEdits = true, bypassPermissions = true, dontAsk = true, yolo = true }

-- Rules files known agents read from the session's directory on their own, by a part of `agentInfo.name`: the first
-- one that exists. (Claude Code can also read AGENTS.md, depending on its version and settings: only CLAUDE.md is
-- certain. An agent that is missing here just gets the rules twice.)
local READS_RULES = {
  { "opencode", { "AGENTS.md", "CLAUDE.md" } },
  { "claude", { "CLAUDE.md" } },
  { "codex", { "AGENTS.md" } },
}

---@class slop.acp.ModeState
---@field kind "config"|"modes"       session config option (preferred by the spec) or legacy modes
---@field config_id? string
---@field current? string
---@field available {id: string, name?: string, description?: string}[]

--- Mode selector from a session/new result or a session/update payload.
---@param t table
---@return slop.acp.ModeState?
local function mode_state(t)
  for _, opt in ipairs(type(t.configOptions) == "table" and t.configOptions or {}) do
    if type(opt) == "table" and opt.category == "mode" and opt.type == "select" and type(opt.id) == "string" then
      local values = {}
      for _, o in ipairs(type(opt.options) == "table" and opt.options or {}) do
        -- (an option, or a group of options; anything else an agent puts here is skipped)
        for _, v in ipairs(type(o) == "table" and type(o.options) == "table" and o.options or { o }) do
          if type(v) == "table" and type(v.value) == "string" then
            values[#values + 1] = { id = v.value, name = v.name, description = v.description }
          end
        end
      end
      return { kind = "config", config_id = opt.id, current = opt.currentValue, available = values }
    end
  end
  local m = t.modes
  if type(m) == "table" and type(m.availableModes) == "table" then
    local values = {}
    for _, v in ipairs(m.availableModes) do
      if type(v) == "table" and type(v.id) == "string" then
        values[#values + 1] = { id = v.id, name = v.name, description = v.description }
      end
    end
    return { kind = "modes", current = m.currentModeId, available = values }
  end
end

--- Model of a session: a config option like the mode, or the `models` block of older agents.
---@param t any  a session/new or session/set_config_option result, or a session/update payload
---@return string?
local function current_model(t)
  t = type(t) == "table" and t or {}
  for _, opt in ipairs(type(t.configOptions) == "table" and t.configOptions or {}) do
    if type(opt) == "table" and opt.category == "model" and type(opt.currentValue) == "string" then
      return opt.currentValue
    end
  end
  local id = type(t.models) == "table" and t.models.currentModelId
  return type(id) == "string" and id or nil
end

---@param available {id: string, name?: string, description?: string}[]
---@return string?
local function pick_ask_mode(available)
  local ids = {}
  for _, v in ipairs(available) do
    ids[v.id] = true
  end
  for _, id in ipairs(ASK_IDS) do
    if ids[id] then
      return id
    end
  end
  for _, v in ipairs(available) do
    local name = type(v.name) == "string" and v.name or ""
    local text = (name .. " " .. (type(v.description) == "string" and v.description or "")):lower()
    if
      text:find("always ask", 1, true)
      or text:find("ask before", 1, true)
      or text:find("request permission", 1, true)
    then
      return v.id
    end
  end
end

---@class slop.acp.PromptHandlers
---@field on_update? fun(update: table)
---@field on_permission? fun(req: table, respond: fun(option_id: string|nil))
---@field on_done fun(stop_reason: string?, err: table?, usage: slop.ai.Usage?)

---@class slop.acp.Turn
---@field handlers slop.acp.PromptHandlers
---@field done boolean
---@field cancelled boolean
---@field timer? uv.uv_timer_t

---@class slop.acp.Session
---@field id string
---@field client slop.acp.Client
---@field cwd string
---@field read_text_file? fun(params: table): string?, (table|string)?
---@field mode? string                       current permission mode id, when the agent reports one
---@field model? string                      current model, when the agent reports one
---@field cost? {amount: number, currency?: string}  of the whole session so far, when the agent reports one
---@field private _turn slop.acp.Turn?
---@field private _perms table<any, fun(option_id: string|nil)>
---@field private _tools table<any, table>      toolCallId -> everything the agent announced about the call
---@field private _closed boolean
local Session = {}
Session.__index = Session

---@return boolean
function Session:is_busy()
  return self._turn ~= nil
end

--- Can the session still take a prompt? False once it was closed or its agent process is gone (sessions do not
--- survive a restart of the agent).
---@return boolean
function Session:is_open()
  return not self._closed and self.client.sessions[self.id] == self and self.client:is_running()
end

---@param turn slop.acp.Turn
---@param stop_reason string?
---@param err table?
---@param usage? slop.ai.Usage
function Session:_end_turn(turn, stop_reason, err, usage)
  if turn.done then
    return
  end
  turn.done = true
  if turn.timer and not turn.timer:is_closing() then
    turn.timer:stop()
    turn.timer:close()
  end
  if self._turn == turn then
    self._turn = nil
  end
  self:_cancel_perms()
  if turn.cancelled and not err then
    stop_reason = "cancelled"
  end
  local ok, e = pcall(turn.handlers.on_done, stop_reason, err, usage)
  if not ok then
    log().error("on_done: %s", e)
  end
end

function Session:_cancel_perms()
  local perms = self._perms
  self._perms = {}
  for _, respond in pairs(perms) do
    respond(nil)
  end
end

--- Run one prompt turn. Only one turn at a time per session.
---@param blocks table[]
---@param handlers slop.acp.PromptHandlers
function Session:prompt(blocks, handlers)
  assert(type(handlers) == "table" and type(handlers.on_done) == "function", "slop: acp prompt needs on_done")
  if not require("slop.config").ai_enabled() then
    vim.schedule(function()
      handlers.on_done(nil, { code = -32600, message = "AI is disabled" })
    end)
    return
  end
  if self._closed then
    vim.schedule(function()
      handlers.on_done(nil, { code = -32600, message = "session is closed" })
    end)
    return
  end
  if self._turn then
    vim.schedule(function()
      handlers.on_done(nil, { code = -32600, message = "a prompt is already running in this session" })
    end)
    return
  end
  local turn = { handlers = handlers, done = false, cancelled = false }
  self._turn = turn
  local before = self.cost and self.cost.amount or 0
  self.client:request("session/prompt", { sessionId = self.id, prompt = blocks }, function(result, err)
    local stop = type(result) == "table" and result.stopReason or nil
    local cost = self.cost or {}
    local spent = cost.amount and cost.amount - before
    self:_end_turn(turn, stop, err, require("slop.services.ai.usage").acp(result, spent, cost.currency))
  end, { timeout = false })
end

--- Cancel the running turn: session/cancel + pending permissions answered "cancelled".
function Session:cancel()
  local turn = self._turn
  if not turn or turn.cancelled then
    return
  end
  turn.cancelled = true
  self.client:notify("session/cancel", { sessionId = self.id })
  self:_cancel_perms()
  local timer = assert(vim.uv.new_timer())
  turn.timer = timer
  timer:start(
    CANCEL_GRACE,
    0,
    vim.schedule_wrap(function()
      self:_end_turn(turn, "cancelled")
    end)
  )
end

--- Close the session (cancels a running turn; session/close only when the agent supports it).
function Session:close()
  if self._closed then
    return
  end
  if self._turn then
    self:cancel()
  end
  self._closed = true
  local client = self.client
  client.sessions[self.id] = nil
  local caps = client.capabilities or {}
  if type(caps.sessionCapabilities) == "table" and caps.sessionCapabilities.close ~= nil and client:is_running() then
    client:request("session/close", { sessionId = self.id }, function() end)
  end
end

---@class slop.acp.Client
---@field agent string
---@field state "idle"|"starting"|"ready"|"error"|"stopped"
---@field capabilities table?
---@field info table?
---@field auth_methods table?
---@field sessions table<string, slop.acp.Session>
---@field config table                    agent config {cmd, env?, auth_method?}
---@field signature string
---@field private _opts slop.acp.ClientOpts
---@field private _warned table<string, number>
---@field private _rpc slop.acp.Rpc?
---@field private _waiters fun(err: string?)[]
---@field private _stopping boolean
---@field private _last_tail string
local Client = {}
Client.__index = Client

---@return boolean
function Client:is_running()
  return self._rpc ~= nil and self._rpc:is_running()
end

---@param n? integer
---@return string
function Client:stderr_tail(n)
  if self._rpc then
    return self._rpc:stderr_tail(n)
  end
  return self._last_tail or ""
end

local function fmt_err(prefix, err, tail)
  -- (agents are not always exact about JSON-RPC: `message` may be missing or no string)
  local msg = type(err) == "table" and (type(err.message) == "string" and err.message or vim.inspect(err))
    or tostring(err)
  local s = prefix .. msg
  tail = tail or (type(err) == "table" and err.stderr) or ""
  if type(tail) == "string" and tail ~= "" then
    s = s .. "\n" .. tail
  end
  return s
end

---@param err string?
function Client:_flush(err)
  local waiters = self._waiters
  self._waiters = {}
  for _, cb in ipairs(waiters) do
    local ok, e = pcall(cb, err)
    if not ok then
      log().error("start callback: %s", e)
    end
  end
end

function Client:_methods()
  local acp = require("slop.services.ai.acp")
  return {
    ["session/request_permission"] = function(params, respond)
      local session = self.sessions[params.sessionId]
      -- the request's toolCall is a ToolCallUpdate (every field but the id is optional): decide on everything the
      -- agent announced for that call (kind and paths often only came with the earlier tool_call notification)
      local merged = session and type(params.toolCall) == "table" and self:_track_tool(session, params.toolCall)
      if merged then
        params = vim.tbl_extend("force", {}, params, { toolCall = merged })
      end
      local function answer(option_id)
        if option_id then
          respond({ outcome = { outcome = "selected", optionId = option_id } })
        else
          respond({ outcome = { outcome = "cancelled" } })
        end
      end
      local turn = session and session._turn
      if not turn or turn.cancelled or not require("slop.config").ai_enabled() then
        answer(nil)
        return
      end
      local key = {}
      local answered = false
      local function once(option_id)
        if answered then
          return
        end
        answered = true
        session._perms[key] = nil
        answer(option_id)
      end
      session._perms[key] = once
      local h = turn.handlers.on_permission
      if h then
        local ok, err = pcall(h, params, once)
        if not ok then
          log().error("on_permission: %s", err)
          once((acp.decide(params)))
        end
      else
        once((acp.decide(params)))
      end
    end,
    ["fs/read_text_file"] = function(params, respond)
      if not require("slop.config").ai_enabled() then
        respond(nil, { code = rpc_mod.INTERNAL_ERROR, message = "AI is disabled" })
        return
      end
      if type(params.path) ~= "string" or params.path == "" then
        respond(nil, { code = rpc_mod.INVALID_PARAMS, message = "path is required" })
        return
      end
      local session = self.sessions[params.sessionId]
      local reader = (session and session.read_text_file) or self._opts.read_text_file or acp.read_text_file
      local text, err = reader(params, {
        root = (session and session.cwd) or self._opts.cwd,
        read_outside_root = self._opts.read_outside_root or (self.config and self.config.read_outside_root),
      })
      if text == nil then
        if type(err) ~= "table" then
          err = { code = rpc_mod.INTERNAL_ERROR, message = tostring(err or "cannot read file") }
        end
        respond(nil, err)
      else
        respond({ content = text })
      end
    end,
  }
end

---@param method string
---@param params table
function Client:_on_notification(method, params)
  if method == "session/update" then
    local session = self.sessions[params.sessionId]
    if session and type(params.update) == "table" then
      self:_track_mode(session, params.update)
      session.model = current_model(params.update) or session.model
      local kind = params.update.sessionUpdate
      if kind == "tool_call" or kind == "tool_call_update" then
        self:_track_tool(session, params.update)
      elseif kind == "usage_update" then
        local cost = params.update.cost
        if type(cost) == "table" and type(cost.amount) == "number" then
          session.cost = { amount = cost.amount, currency = type(cost.currency) == "string" and cost.currency or nil }
        end
      end
    end
    local turn = session and session._turn
    if turn and turn.handlers.on_update and type(params.update) == "table" then
      local ok, err = pcall(turn.handlers.on_update, params.update)
      if not ok then
        log().error("on_update: %s", err)
      end
    end
  else
    log().debug("%s: ignored notification %s", self.agent, method)
  end
end

-- A background completion may try the same unavailable agent on every keystroke.
function Client:_warn(key, ...)
  local now = vim.uv.now()
  if not self._warned[key] or now - self._warned[key] >= 60000 then
    self._warned[key] = now
    log().warn(...)
  end
end

function Client:_on_exit(code, sig, tail)
  local was_stopping = self._stopping
  self._rpc = nil
  self._last_tail = tail
  local sessions = self.sessions
  self.sessions = {}
  for _, s in pairs(sessions) do
    s._closed = true
    if s._turn then
      s:_end_turn(s._turn, nil, {
        code = rpc_mod.INTERNAL_ERROR,
        message = ("agent %s exited (code %d)"):format(self.agent, code),
        stderr = tail,
      })
    end
  end
  if self.state == "starting" then
    self.state = "error"
    self:_flush(fmt_err(("agent %s exited during startup: "):format(self.agent), "code " .. code, tail))
  elseif self.state ~= "stopped" then
    self.state = "idle"
  end
  if not was_stopping and code ~= 0 then
    self:_warn(
      "exit",
      "agent %s exited (code %d, signal %d)%s",
      self.agent,
      code,
      sig,
      tail ~= "" and ("\n" .. tail) or ""
    )
  end
  if self._opts.on_exit then
    pcall(self._opts.on_exit, code, tail)
  end
end

--- Spawn + initialize (idempotent; concurrent callers are queued).
---@param cb fun(err: string?)
function Client:start(cb)
  cb = cb or function() end
  if not require("slop.config").ai_enabled() then
    cb("AI is disabled")
    return
  end
  if self.state == "ready" and self:is_running() then
    cb(nil)
    return
  end
  table.insert(self._waiters, cb)
  if self.state == "starting" then
    return
  end
  if not self.config or type(self.config.cmd) ~= "table" or #self.config.cmd == 0 then
    self.state = "error"
    self:_flush(("unknown ACP agent '%s' (configure ai.agents.%s = { cmd = { ... } })"):format(self.agent, self.agent))
    return
  end
  self.state = "starting"
  self._stopping = false
  if self._rpc then
    -- the previous process is still shutting down (killed after a failed start, or stop()): its sessions die with
    -- it; its pending turns fail when it exits
    local old = self.sessions
    self.sessions = {}
    for _, s in pairs(old) do
      s._closed = true
    end
  end
  local cwd = self._opts.cwd
  if cwd and not vim.uv.fs_stat(cwd) then
    -- the directory the client was created in is gone (a removed worktree, a temporary checkout): the process only
    -- needs one that exists, every session brings its own cwd
    local ok, root = pcall(function()
      return require("slop.core.project").root()
    end)
    cwd = nil
    for _, dir in ipairs({ ok and root or false, vim.fn.getcwd(), vim.uv.os_homedir() or false }) do
      if dir and vim.uv.fs_stat(dir) then
        cwd = dir
        break
      end
    end
    self._opts.cwd = cwd
  end
  local rpc, err
  rpc, err = rpc_mod.spawn({
    cmd = self.config.cmd,
    env = self.config.env,
    cwd = cwd,
    name = self.agent,
    timeout = self.config.timeout,
    methods = self:_methods(),
    on_notification = function(method, params)
      if self._rpc == rpc then
        self:_on_notification(method, params)
      end
    end,
    on_exit = function(code, sig, tail)
      -- the exit of a process that was already replaced must not tear down the new one
      if self._rpc ~= nil and self._rpc ~= rpc then
        return
      end
      self:_on_exit(code, sig, tail)
    end,
  })
  if not rpc then
    self.state = "error"
    self:_flush(err)
    return
  end
  self._rpc = rpc
  local version = require("slop").version
  rpc:request("initialize", {
    protocolVersion = PROTOCOL_VERSION,
    clientCapabilities = { fs = { readTextFile = true, writeTextFile = false }, terminal = false },
    clientInfo = { name = "slop.nvim", title = "slop.nvim", version = type(version) == "string" and version or "0" },
  }, function(result, ierr)
    if self._rpc ~= rpc then
      return
    end
    if ierr or type(result) ~= "table" then
      self.state = "error"
      local tail = rpc:stderr_tail()
      self:_kill()
      self:_flush(fmt_err(("agent %s: initialize failed: "):format(self.agent), ierr or "no result", tail))
      return
    end
    if result.protocolVersion ~= PROTOCOL_VERSION then
      self.state = "error"
      self:_kill()
      self:_flush(
        ("agent %s speaks ACP protocol version %s; slop.nvim supports %d"):format(
          self.agent,
          tostring(result.protocolVersion),
          PROTOCOL_VERSION
        )
      )
      return
    end
    self.capabilities = type(result.agentCapabilities) == "table" and result.agentCapabilities or {}
    self.info = result.agentInfo
    self.auth_methods = result.authMethods or {}
    local function ready()
      self.state = "ready"
      self:_flush(nil)
    end
    local method = self.config.auth_method
    if method then
      rpc:request("authenticate", { methodId = method }, function(_, aerr)
        if aerr then
          self.state = "error"
          local tail = rpc:stderr_tail()
          self:_kill()
          self:_flush(fmt_err(("agent %s: authenticate (%s) failed: "):format(self.agent, method), aerr, tail))
          return
        end
        ready()
      end)
    else
      ready()
    end
  end, { timeout = self.config.init_timeout or INIT_TIMEOUT })
end

function Client:_kill()
  if self._rpc then
    self._stopping = true
    self._rpc:kill()
  end
end

--- Create a session (starts the agent if needed).
---@param opts? {cwd?: string, read_text_file?: fun(params: table): string?, (table|string)?, is_active?: fun(): boolean}
---@param cb fun(session: slop.acp.Session?, err: string?)
function Client:new_session(opts, cb)
  opts = opts or {}
  self:start(function(err)
    if opts.is_active and not opts.is_active() then
      return
    end
    if err then
      cb(nil, err)
      return
    end
    local cwd = vim.fn.fnamemodify(opts.cwd or self._opts.cwd or vim.fn.getcwd(), ":p")
    cwd = vim.fs.normalize(cwd, { expand_env = false }) -- (a `$` in a directory name is no variable)
    if #cwd > 1 then
      cwd = cwd:gsub("/$", "")
    end
    self:request("session/new", { cwd = cwd, mcpServers = {} }, function(result, serr)
      -- the caller is told exactly once, whatever the agent answered (a result we choke on must not leave it waiting)
      local told = false
      local function tell(session, problem)
        if not told then
          told = true
          cb(session, problem)
        end
      end
      local ok, perr = pcall(function()
        if serr or type(result) ~= "table" or type(result.sessionId) ~= "string" then
          tell(nil, fmt_err(("agent %s: session/new failed: "):format(self.agent), serr or "no sessionId"))
          return
        end
        local session = setmetatable({
          id = result.sessionId,
          client = self,
          cwd = cwd,
          read_text_file = opts.read_text_file,
          model = current_model(result),
          _perms = {},
          _tools = {},
          _closed = false,
        }, Session)
        self.sessions[session.id] = session
        if opts.is_active and not opts.is_active() then
          return session:close()
        end
        local mok, merr = pcall(self._apply_mode, self, session, result, function()
          tell(session, nil)
        end)
        if not mok then
          -- the mode catalogue is malformed: the session itself is fine (as when a mode switch fails)
          self:_warn("modes", "agent %s: could not read the session modes (%s)", self.agent, tostring(merr))
          tell(session, nil)
        end
      end)
      if not ok then
        tell(nil, ("agent %s: session/new failed: %s"):format(self.agent, tostring(perr)))
      end
    end)
  end)
end

--- Rules files in `root` that are in the agent's context already (agent config `reads_rules`: a list of names, or
--- false for none; nil = what is known about the agent).
---@param root string
---@return table<string, true>
function Client:reads_rules(root)
  local names = self.config and self.config.reads_rules
  local out = {}
  if type(names) == "table" then
    for _, name in ipairs(names) do
      out[name] = true
    end
  elseif names == nil then
    local id = type(self.info) == "table" and type(self.info.name) == "string" and self.info.name:lower() or ""
    for _, known in ipairs(READS_RULES) do
      if id:find(known[1], 1, true) then
        for _, name in ipairs(known[2]) do
          if vim.uv.fs_stat(vim.fs.joinpath(root, name)) then
            out[name] = true
            break
          end
        end
        break
      end
    end
  end
  return out
end

--- Switch a new session to an ask-before-acting mode (agent config `mode`: nil = pick one,
--- string = that mode id, false = leave the agent's mode alone). Never fails the session.
---@param session slop.acp.Session
---@param result table session/new result
---@param done fun()
function Client:_apply_mode(session, result, done)
  local want = self.config and self.config.mode
  local state = mode_state(result)
  session.mode = state and state.current or nil
  if want == false or not state then
    return done()
  end
  local target = type(want) == "string" and want or pick_ask_mode(state.available)
  if not target then
    if AUTO_IDS[session.mode] then
      self:_warn(
        "auto",
        "agent %s runs in mode %q and offers no ask-before-acting mode; its actions may bypass slop (set %s.mode)",
        self.agent,
        session.mode,
        self.agent:match("%.acp$") and self.agent or "ai.agents." .. self.agent
      )
    end
    return done()
  end
  if target == state.current then
    return done()
  end
  local offered = vim.tbl_contains(
    vim.tbl_map(function(v)
      return v.id
    end, state.available),
    target
  )
  if not offered then
    self:_warn("missing", "agent %s does not offer mode %q; staying in %q", self.agent, target, tostring(session.mode))
    return done()
  end
  local method, params
  if state.kind == "config" then
    method, params = "session/set_config_option", { sessionId = session.id, configId = state.config_id, value = target }
  else
    method, params = "session/set_mode", { sessionId = session.id, modeId = target }
  end
  self:request(method, params, function(answer, err)
    session.model = current_model(answer) or session.model -- (a mode may bring its own)
    if err then
      self:_warn(
        "switch",
        "agent %s: could not switch to mode %q (%s); staying in %q",
        self.agent,
        target,
        type(err) == "table" and err.message or tostring(err),
        tostring(session.mode)
      )
    else
      log().debug("agent %s: session %s mode %s -> %s", self.agent, session.id, tostring(session.mode), target)
      session.mode = target
    end
    done()
  end)
end

--- Merge a tool call (update) into what the session knows about it; returns a copy of the merged call.
---@param session slop.acp.Session
---@param u table ToolCall / ToolCallUpdate
---@return table?
function Client:_track_tool(session, u)
  if u.toolCallId == nil then
    return nil
  end
  local merged = require("slop.services.ai.acp").merge_tool_call(session._tools[u.toolCallId], u)
  merged.sessionUpdate = nil
  session._tools[u.toolCallId] = merged
  return vim.tbl_extend("force", {}, merged)
end

--- Follow mode changes the agent reports during a session; warn when it switches to an auto mode.
---@param session slop.acp.Session
---@param u table session/update payload
function Client:_track_mode(session, u)
  local new
  if u.sessionUpdate == "current_mode_update" then
    new = u.currentModeId
  elseif u.sessionUpdate == "config_option_update" then
    local st = mode_state(u)
    new = st and st.current
  end
  if type(new) ~= "string" or new == session.mode then
    return
  end
  session.mode = new
  if AUTO_IDS[new] then
    self:_warn("changed", "agent %s switched to mode %q: it may act without asking slop", self.agent, new)
  end
end

--- Raw request (agent must be running; use start() first).
---@param method string
---@param params? table
---@param cb fun(result: any, err: table?)
---@param opts? {timeout?: integer|false}
---@return integer
function Client:request(method, params, cb, opts)
  if not self._rpc then
    vim.schedule(function()
      cb(nil, { code = rpc_mod.INTERNAL_ERROR, message = "agent " .. self.agent .. " is not running" })
    end)
    return -1
  end
  return self._rpc:request(method, params, cb, opts or { timeout = self.config.timeout or 30000 })
end

---@param method string
---@param params? table
function Client:notify(method, params)
  if self._rpc then
    self._rpc:notify(method, params)
  end
end

--- Stop the agent (process group), failing every running turn.
function Client:stop()
  self.state = "stopped"
  self:_kill()
  self:_flush("agent stopped")
end

function Client:_kill_now()
  if self._rpc then
    self._stopping = true
    self._rpc:kill_now()
  end
end

--- New (not started) client.
---@param agent string
---@param config table?
---@param opts slop.acp.ClientOpts
---@return slop.acp.Client
function M.new(agent, config, opts)
  return setmetatable({
    agent = agent,
    state = "idle",
    config = config,
    signature = vim.inspect({ config and config.cmd, config and config.env, config and config.auth_method }),
    sessions = {},
    _opts = opts or {},
    _waiters = {},
    _warned = {},
    _stopping = false,
    _last_tail = "",
  }, Client)
end

M.Client = Client
M.Session = Session

return M
