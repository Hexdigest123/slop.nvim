--- NDJSON JSON-RPC 2.0 transport over a child process's stdio (uv.spawn). OWNER: edit.
---
--- * One message per line; offset-based "\n" framing; vim.json.decode with luanil (no vim.NIL); empty objects are
---   encoded as vim.empty_dict().
--- * Everything is dispatched on the main loop. Agent -> client requests ALWAYS get exactly one reply:
---   unknown method -32601, handler error -32603.
--- * Requests time out (default 30 s; `timeout = false` disables). On exit every pending request fails.
--- * stderr (and non-JSON stdout lines) are kept in a ring buffer for error messages.
--- * The child is its own process group (detached); kill() signals the whole group (SIGTERM, then SIGKILL).
--- * The process is spawned with uv.spawn, not vim.system: vim.system reports an exit only once stdout and stderr
---   reached EOF, and they never do while a child of the agent (an MCP or language server that inherited its
---   stderr) is alive. Here the exit of the process itself counts: what the pipes still hold is read for a moment,
---   then the pipes are dropped and every pending request fails. What still held a pipe is left over in the group
---   and is stopped like the group in kill() (it would never be signalled otherwise: nobody tracks it any more).
---@class slop.acp.rpc
local M = {}

local uv = vim.uv

M.METHOD_NOT_FOUND = -32601
M.INVALID_PARAMS = -32602
M.INTERNAL_ERROR = -32603
M.REQUEST_TIMEOUT = -32800

local RING = 200
local KILL_GRACE = 2000
local DRAIN_TICK = 50 -- ms between looks at the pipes of a process that exited
local DRAIN_MAX = 1000 -- ms after which pipes another process keeps writing to are dropped anyway

local function log()
  return require("slop.core.log").scope("acp")
end

---@class slop.acp.RpcError
---@field code integer
---@field message string
---@field data? any
---@field stderr? string

---@class slop.acp.RpcOpts
---@field cmd string[]
---@field env? table<string, string>
---@field cwd? string
---@field name? string                    for logs
---@field timeout? integer                default request timeout (ms), default 30000
---@field methods? table<string, fun(params: table, respond: fun(result: any, err: slop.acp.RpcError?))>
---@field on_notification? fun(method: string, params: table)
---@field on_exit? fun(code: integer, signal: integer, stderr_tail: string)

---@class slop.acp.Rpc
---@field pid integer?
---@field name string
---@field private _opts slop.acp.RpcOpts
---@field private _handle uv.uv_process_t?
---@field private _stdin uv.uv_pipe_t?
---@field private _stdout uv.uv_pipe_t?
---@field private _stderr uv.uv_pipe_t?
---@field private _buf string
---@field private _next integer
---@field private _pending table<integer, {cb: fun(result: any, err: slop.acp.RpcError?), timer: uv.uv_timer_t?, method: string}>
---@field private _ring string[]
---@field private _partial string
---@field private _dead boolean          the process exited (its pipes may still be read)
---@field private _exited boolean        the exit was handled: pending requests failed, on_exit ran
---@field private _finalized boolean
---@field private _code integer?
---@field private _signal integer?
---@field private _nread integer         chunks read so far (to see when the pipes went quiet)
local Rpc = {}
Rpc.__index = Rpc

---@param line string
function Rpc:_ring_push(line)
  self._ring[#self._ring + 1] = line
  if #self._ring > RING then
    table.remove(self._ring, 1)
  end
end

--- Last `n` stderr lines (default 20).
---@param n? integer
---@return string
function Rpc:stderr_tail(n)
  n = n or 20
  local lines = vim.list_slice(self._ring, math.max(1, #self._ring - n + 1))
  if self._partial ~= "" then
    lines[#lines + 1] = self._partial
  end
  return table.concat(lines, "\n")
end

---@param data string
function Rpc:_on_stderr(data)
  local s = self._partial .. data
  local start = 1
  while true do
    local nl = s:find("\n", start, true)
    if not nl then
      break
    end
    self:_ring_push((s:sub(start, nl - 1):gsub("\r$", "")))
    start = nl + 1
  end
  self._partial = s:sub(start)
end

---@param msg table
function Rpc:_send(msg)
  local stdin = self._stdin
  if self._dead or not stdin or stdin:is_closing() then
    return false, "agent is not running"
  end
  msg.jsonrpc = "2.0"
  local ok, json = pcall(vim.json.encode, msg)
  if not ok then
    return false, "encode failed: " .. tostring(json)
  end
  -- uv writes report failure by returning nil (and throw on a closed handle)
  local wok, req, werr = pcall(stdin.write, stdin, json .. "\n")
  if not wok or not req then
    return false, tostring(wok and (werr or "write failed") or req)
  end
  log().trace("%s <- %s", self.name, json:sub(1, 2000))
  return true
end

---@param id integer|string
---@param result any
---@param err? slop.acp.RpcError
function Rpc:respond(id, result, err)
  if err then
    self:_send({
      id = id,
      error = { code = err.code or M.INTERNAL_ERROR, message = err.message or "error", data = err.data },
    })
  else
    -- (an empty Lua table would be encoded as a JSON array)
    if result == nil or (type(result) == "table" and next(result) == nil) then
      result = vim.empty_dict()
    end
    self:_send({ id = id, result = result })
  end
end

---@param msg table
function Rpc:_dispatch(msg)
  if type(msg) ~= "table" then
    return
  end
  local methods = self._opts.methods or {}
  if msg.method ~= nil and msg.id ~= nil then
    local id = msg.id
    local answered = false
    local function respond(result, err)
      if answered then
        return
      end
      answered = true
      self:respond(id, result, err)
    end
    local h = methods[msg.method]
    if not h then
      respond(nil, { code = M.METHOD_NOT_FOUND, message = "Method not found: " .. tostring(msg.method) })
      return
    end
    -- (params that are no object would make handlers index a string or a number)
    local ok, err = pcall(h, type(msg.params) == "table" and msg.params or {}, respond)
    if not ok then
      log().debug("%s: handler %s failed: %s", self.name, msg.method, err)
      respond(nil, { code = M.INTERNAL_ERROR, message = tostring(err) })
    end
  elseif msg.method ~= nil then
    if self._opts.on_notification then
      local params = type(msg.params) == "table" and msg.params or {}
      local ok, err = pcall(self._opts.on_notification, msg.method, params)
      if not ok then
        log().error("%s: notification %s: %s", self.name, msg.method, err)
      end
    end
  elseif msg.id ~= nil then
    local p = self._pending[msg.id]
    if not p then
      return
    end
    self._pending[msg.id] = nil
    if p.timer then
      p.timer:stop()
      p.timer:close()
    end
    local err = msg.error
    if err ~= nil and type(err) ~= "table" then
      err = { code = M.INTERNAL_ERROR, message = tostring(err) }
    end
    local ok, cerr = pcall(p.cb, msg.result, err)
    if not ok then
      log().error("%s: callback for %s: %s", self.name, p.method, cerr)
    end
  end
end

--- One line of stdout: a message, or noise kept for error messages.
---@param line string
---@return table? msg
function Rpc:_decode(line)
  if not line:find("%S") then
    return nil
  end
  local ok, msg = pcall(vim.json.decode, line, { luanil = { object = true, array = true } })
  if ok and type(msg) == "table" then
    return msg
  end
  self:_ring_push("stdout: " .. line:sub(1, 500))
  return nil
end

--- Feed stdout data (fast context: framing only, dispatch is scheduled).
---@param data string
function Rpc:_feed(data)
  local buf = self._buf .. data
  local start = 1
  local msgs = {}
  while true do
    local nl = buf:find("\n", start, true)
    if not nl then
      break
    end
    msgs[#msgs + 1] = self:_decode(buf:sub(start, nl - 1))
    start = nl + 1
  end
  self._buf = buf:sub(start)
  if #msgs > 0 then
    vim.schedule(function()
      for _, m in ipairs(msgs) do
        self:_dispatch(m)
      end
    end)
  end
end

--- Send a request. `cb(result, err)` runs exactly once on the main loop.
---@param method string
---@param params? table
---@param cb fun(result: any, err: slop.acp.RpcError?)
---@param opts? {timeout?: integer|false}
---@return integer id
function Rpc:request(method, params, cb, opts)
  self._next = self._next + 1
  local id = self._next
  local timeout = opts and opts.timeout
  if timeout == nil then
    timeout = self._opts.timeout or 30000
  end
  local entry = { cb = cb, method = method }
  self._pending[id] = entry
  local ok, err = self:_send({ id = id, method = method, params = params or vim.empty_dict() })
  if not ok then
    self._pending[id] = nil
    vim.schedule(function()
      cb(nil, { code = M.INTERNAL_ERROR, message = err or "send failed", stderr = self:stderr_tail() })
    end)
    return id
  end
  if timeout then
    local timer = assert(uv.new_timer())
    entry.timer = timer
    timer:start(
      timeout,
      0,
      vim.schedule_wrap(function()
        if self._pending[id] ~= entry then
          return
        end
        self._pending[id] = nil
        timer:close()
        cb(nil, { code = M.REQUEST_TIMEOUT, message = ("%s timed out after %d ms"):format(method, timeout) })
      end)
    )
  end
  return id
end

--- Send a notification.
---@param method string
---@param params? table
---@return boolean ok
function Rpc:notify(method, params)
  return (self:_send({ method = method, params = params or vim.empty_dict() }))
end

--- Is the process alive? False as soon as it exited, also while its last output is still being read.
---@return boolean
function Rpc:is_running()
  return self._handle ~= nil and not self._dead
end

---@return integer
function Rpc:pending_count()
  local n = 0
  for _ in pairs(self._pending) do
    n = n + 1
  end
  return n
end

---@param pid integer?
---@param sig string
---@param alive boolean  the process itself runs. False: only what it left in its group (its pid may be reused)
---@return boolean
local function signal(pid, sig, alive)
  if not pid then
    return false
  end
  -- negative pid = the whole process group (detached made the child a group leader). uv.kill reports failure
  -- (ESRCH, EPERM) by returning nil instead of throwing, so check its result before falling back to the pid alone.
  local ok, ret = pcall(uv.kill, -pid, sig)
  if not (ok and ret == 0) and alive then
    ok, ret = pcall(uv.kill, pid, sig)
  end
  return ok and ret == 0
end

---@param h uv.uv_handle_t?
local function close(h)
  if h and not h:is_closing() then
    h:close()
  end
end

--- Close stdin once what was written is flushed: well-behaved agents exit on EOF.
function Rpc:_close_stdin()
  local stdin = self._stdin
  if not stdin or stdin:is_closing() then
    return
  end
  -- (shutdown reports failure, e.g. a pipe the agent closed already, by returning nil)
  local ok, req = pcall(stdin.shutdown, stdin, function()
    close(stdin)
  end)
  if not ok or not req then
    close(stdin)
  end
end

--- Terminate the process group: SIGTERM now, SIGKILL after a grace period.
---@param opts? {grace?: integer}
function Rpc:kill(opts)
  if self._dead or not self._handle then
    return
  end
  self:_close_stdin()
  local pid = self.pid
  signal(pid, "sigterm", true)
  local grace = opts and opts.grace or KILL_GRACE
  local timer = assert(uv.new_timer())
  timer:start(grace, 0, function()
    timer:close()
    -- (once the process is gone, what it left behind is _finalize's)
    if not self._dead then
      signal(pid, "sigkill", true)
    end
  end)
end

--- Synchronous best-effort kill (VimLeavePre).
function Rpc:kill_now()
  if not self._handle then
    return
  end
  if not self._dead then
    signal(self.pid, "sigterm", true)
    signal(self.pid, "sigkill", true)
  elseif not self._finalized and not self:_pipes_closed() then
    -- it exited a moment ago and something still holds its pipes: there is no later to stop that in
    signal(self.pid, "sigterm", false)
    signal(self.pid, "sigkill", false)
  end
end

--- Stop what the process left behind in its group: SIGTERM now, SIGKILL after the grace period. Safe in fast
--- contexts.
---@return boolean stopped  false: nothing was left
function Rpc:_stop_group()
  local pid = self.pid
  if not signal(pid, "sigterm", false) then
    return false
  end
  local timer = assert(uv.new_timer())
  timer:start(KILL_GRACE, 0, function()
    timer:close()
    signal(pid, "sigkill", false)
  end)
  return true
end

---@param code integer
---@param sig integer
function Rpc:_on_exit(code, sig)
  if self._exited then
    return
  end
  self._dead = true
  self._exited = true
  -- a last message the agent wrote without its newline before it went
  local last = self:_decode(self._buf)
  self._buf = ""
  if last then
    self:_dispatch(last)
  end
  local tail = self:stderr_tail()
  local pending = self._pending
  self._pending = {}
  local ids = vim.tbl_keys(pending)
  table.sort(ids)
  for _, id in ipairs(ids) do
    local p = pending[id]
    if p.timer and not p.timer:is_closing() then
      p.timer:stop()
      p.timer:close()
    end
    pcall(p.cb, nil, {
      code = M.INTERNAL_ERROR,
      message = ("agent exited (code %d%s)"):format(code, sig ~= 0 and (", signal " .. sig) or ""),
      stderr = tail,
    })
  end
  if self._opts.on_exit then
    local ok, err = pcall(self._opts.on_exit, code, sig, tail)
    if not ok then
      log().error("%s: on_exit: %s", self.name, err)
    end
  end
end

--- The process is gone and its output was read (or given up on): drop the pipes, handle the exit on the main loop.
--- Safe in fast contexts.
function Rpc:_finalize()
  if self._finalized then
    return
  end
  self._finalized = true
  -- stdout or stderr without EOF: something the agent started still holds it (the server of a tool, a shell job)
  local held = not self:_pipes_closed()
  for _, pipe in ipairs({ self._stdin, self._stdout, self._stderr }) do
    if pipe and not pipe:is_closing() then
      pcall(pipe.read_stop, pipe)
      pipe:close()
    end
  end
  local stopped = held and self:_stop_group()
  vim.schedule(function()
    if stopped then
      log().debug("%s: stopped the processes it left behind", self.name)
    end
    self:_on_exit(self._code or -1, self._signal or 0)
  end)
end

---@return boolean
function Rpc:_pipes_closed()
  return (not self._stdout or self._stdout:is_closing()) and (not self._stderr or self._stderr:is_closing())
end

--- The process exited: read what its pipes still hold, but do not wait for their EOF (see the module doc).
function Rpc:_drain()
  if self:_pipes_closed() then
    self:_finalize()
    return
  end
  local timer = assert(uv.new_timer())
  local seen, waited, quiet = self._nread, 0, 0
  timer:start(DRAIN_TICK, DRAIN_TICK, function()
    waited = waited + DRAIN_TICK
    quiet = self._nread == seen and quiet + 1 or 0
    seen = self._nread
    -- quiet for two ticks: the loop polled the pipes in between, however late it ran this timer (a single quiet
    -- tick may only mean that the loop was busy and has not read what the process wrote last)
    if self._finalized or self:_pipes_closed() or quiet >= 2 or waited >= DRAIN_MAX then
      timer:stop()
      timer:close()
      self:_finalize()
    end
  end)
end

--- Environment of the child: Nvim's own plus `extra` (what vim.system does without `clear_env`).
---@param extra? table<string, string>
---@return string[]
local function environment(extra)
  local env = vim.fn.environ()
  env.NVIM = vim.v.servername
  env.NVIM_LISTEN_ADDRESS = nil
  for k, v in pairs(extra or {}) do
    env[k] = v
  end
  local out = {}
  for k, v in pairs(env) do
    out[#out + 1] = ("%s=%s"):format(k, tostring(v))
  end
  return out
end

--- Spawn the agent process.
---@param opts slop.acp.RpcOpts
---@return slop.acp.Rpc? rpc, string? err
function M.spawn(opts)
  assert(type(opts.cmd) == "table" and #opts.cmd > 0, "slop: acp.rpc.spawn needs cmd")
  local self = setmetatable({
    name = opts.name or opts.cmd[1],
    _opts = opts,
    _buf = "",
    _next = 0,
    _pending = {},
    _ring = {},
    _partial = "",
    _dead = false,
    _exited = false,
    _finalized = false,
    _nread = 0,
  }, Rpc)
  local exe = opts.cmd[1]
  if vim.fn.executable(exe) ~= 1 then
    return nil, ("agent command not found: %s"):format(exe)
  end
  if opts.cwd and not uv.fs_stat(opts.cwd) then
    return nil, ("failed to start %s: its working directory is gone: %s"):format(exe, opts.cwd)
  end
  if vim.fn.has("win32") == 1 then
    local full = vim.fn.exepath(exe)
    exe = full ~= "" and full or exe
  end
  local stdin, stdout, stderr = uv.new_pipe(false), uv.new_pipe(false), uv.new_pipe(false)
  local handle, pid
  local ok, err = pcall(function()
    handle, pid = uv.spawn(exe, {
      args = vim.list_slice(opts.cmd, 2),
      stdio = { stdin, stdout, stderr },
      cwd = opts.cwd,
      env = environment(opts.env),
      detached = true,
      hide = true,
    }, function(code, sig)
      -- (fast context) the exit of the process itself, whoever still holds its pipes
      self._dead = true
      self._code, self._signal = code, sig
      close(handle)
      close(stdin)
      self:_drain()
    end)
  end)
  if not ok or not handle then
    close(stdin)
    close(stdout)
    close(stderr)
    return nil, ("failed to start %s: %s"):format(opts.cmd[1], tostring(not ok and err or pid))
  end
  self._handle, self._stdin, self._stdout, self._stderr = handle, stdin, stdout, stderr
  self.pid = pid
  ---@param pipe uv.uv_pipe_t
  ---@param on_data fun(data: string)
  local function read(pipe, on_data)
    pipe:read_start(function(rerr, data)
      if data then
        self._nread = self._nread + 1
        on_data(data)
        return
      end
      -- EOF (or a read error): this pipe is done
      if rerr then
        self:_ring_push("read error: " .. tostring(rerr))
      end
      if not pipe:is_closing() then
        pipe:read_stop()
        pipe:close()
      end
      if self._dead and self:_pipes_closed() then
        self:_finalize()
      end
    end)
  end
  read(stdout, function(data)
    self:_feed(data)
  end)
  read(stderr, function(data)
    self:_on_stderr(data)
  end)
  log().debug("%s: spawned pid %s", self.name, tostring(pid))
  return self
end

return M
