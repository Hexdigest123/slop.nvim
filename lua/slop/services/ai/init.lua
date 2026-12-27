--- AI service: providers (HTTP FIM/chat), context, ACP agents. OWNER: complete (acp/: edit).
--- Defaults, API-key resolution (`api_key()`) and health() come from the skeleton.
---
--- Callers MUST redact every text they put into a request with core.secrets before calling.
---
--- API-key resolution for provider <p> (see `M.api_key`):
---   1. `api_key = function() return "..." end`  -> its return value (cached for `M.key_ttl` ms)
---   2. `api_key = "SOME_ENV_VAR"`               -> os.getenv("SOME_ENV_VAR")   (strings are ALWAYS env var
---                                                  names; literal keys in config are rejected)
---   3. `api_key = false`                        -> no key (local servers: ollama, llama.cpp)
---   4. `api_key` unset                          -> os.getenv(<SERVICE>_API_KEY) with SERVICE = upper(p.service)
---                                                  e.g. service = "mistral" -> MISTRAL_API_KEY
--- The white space around a key is dropped (the line end a command prints after it). A value with white space
--- inside (several lines, a whole password entry) is refused: nothing of it is sent.
---@class slop.ai: slop.ServiceSpec
local M = {
  name = "ai",
  description = "AI providers (FIM/chat over HTTP), context gathering and ACP agents",
  open_keys = { "provider", "api", "acp", "providers", "agents", "profile", "profiles" },
}

---@class slop.ai.ProviderConfig
---@field kind "fim"|"chat"
---@field service string                  "mistral"|"openai"|"anthropic"|"gemini"|"vertex"|"deepseek"|"ollama"|...
---@field url string
---@field model string
---@field api_key? string|false|fun(): string?  see resolution rules above
---@field format? string                  request/response dialect (provider adapter name), default from service
---@field params? table                   extra body params merged into the request body (top_p, reasoning, ...);
---                                        a vim.NIL value removes that field (e.g. temperature = vim.NIL)
---@field headers? table<string, string>  extra request headers
---@field transform? fun(req: slop.http.Request, info: {name: string?, kind: string, provider: slop.ai.ProviderConfig}): slop.http.Request?
---@field fim_template? false|"qwen"|"deepseek"|"codellama"|"starcoder"|"codestral"|fun(prompt: string, suffix: string): string
---@field chat_fim? table                 chat-model FIM prompt overrides (see services/ai/chat_fim.lua)
---@field stream? boolean                 false disables streaming for this provider
---@field timeout? integer                ms; minimum for every request to this provider (unset: no minimum, the
---                                        request's own timeout applies; 30000 when neither is set)
---@field max_tokens? integer             minimum max_tokens for every chat request (reasoning models think first)
---@field name? string                    display name

---@class slop.ai.AgentConfig
---@field cmd string[]
---@field env? table<string, string>
---@field reads_rules? string[]|false     rules files the agent reads on its own (default: known for some agents)

M.defaults = {
  enabled = true,
  providers = {},
  agents = {},
  profiles = {}, -- name = { provider?, api?, acp?, <module> = {...}|false }; see :help slop-ai-profiles
  skills = { max_chars = 32000 }, -- false = off; per skill named in an Edit or Ask prompt
}

-- These blocks are open in the generic option checker (they have no defaults).
-- Fail closed on misspellings here, keeping headers, params and env free-form.
local function check_fields(pre, opts, check, fields)
  for key in pairs(opts) do
    if not vim.tbl_contains(fields, key) then
      check(pre .. "." .. tostring(key), opts[key], function()
        return false
      end, false, "a supported option (see :help slop-ai)")
    end
  end
end

function M.check_api(pre, p, check, chat_only)
  check(pre, p, "table")
  if type(p) == "table" then
    check_fields(pre, p, check, {
      "kind",
      "url",
      "model",
      "service",
      "api_key",
      "format",
      "params",
      "headers",
      "transform",
      "chat_fim",
      "stream",
      "timeout",
      "max_tokens",
      "name",
      "fim_template",
    })
    check(pre .. ".kind", p.kind, function(v)
      return (not chat_only and v == "fim") or v == "chat"
    end, false, chat_only and "'chat' (use complete.api for a FIM endpoint)" or "'fim'|'chat'")
    for _, field in ipairs({ "url", "model" }) do
      check(pre .. "." .. field, p[field], function(v)
        return type(v) == "string" and v:find("%S") ~= nil
      end, false, "non-empty string")
    end
    check(pre .. ".service", p.service, "string", true)
    check(pre .. ".api_key", p.api_key, function(v)
      return v == nil or v == false or type(v) == "function" or (type(v) == "string" and v:match("^[%a_][%w_]*$"))
    end, false, "env var name|function|false")
    check(pre .. ".format", p.format, "string", true)
    check(pre .. ".params", p.params, "table", true)
    check(pre .. ".headers", p.headers, "table", true)
    check(pre .. ".transform", p.transform, "function", true)
    check(pre .. ".chat_fim", p.chat_fim, "table", true)
    check(pre .. ".stream", p.stream, "boolean", true)
    check(pre .. ".timeout", p.timeout, "number", true)
    check(pre .. ".max_tokens", p.max_tokens, "number", true)
    check(pre .. ".name", p.name, "string", true)
    check(pre .. ".fim_template", p.fim_template, function(v)
      return v == nil
        or v == false
        or type(v) == "function"
        or (type(v) == "string" and require("slop.services.ai.providers").fim_templates[v] ~= nil)
    end, false, "false|'qwen'|'deepseek'|'codellama'|'starcoder'|'codestral'|function")
  end
end

function M.check_acp(pre, a, check)
  local function positive(v)
    return type(v) == "number" and v > 0
  end
  local function is_string(v)
    return type(v) == "string"
  end
  a = type(a) == "table" and a or {}
  check_fields(pre, a, check, {
    "cmd",
    "mode",
    "env",
    "auth_method",
    "timeout",
    "init_timeout",
    "read_outside_root",
    "reads_rules",
  })
  check(pre .. ".cmd", a.cmd, function(v)
    if type(v) ~= "table" or not vim.islist(v) or #v == 0 then
      return false
    end
    for _, x in ipairs(v) do
      if type(x) ~= "string" or x:find("%z") then
        return false
      end
    end
    return v[1]:find("%S") ~= nil
  end, false, "non-empty list of strings")
  check(pre .. ".mode", a.mode, function(v)
    return v == nil or v == false or type(v) == "string"
  end, true, "false|mode id")
  -- the options used when the agent starts or answers: a wrong type would only fail there, obscurely
  check(pre .. ".env", a.env, function(v)
    if type(v) ~= "table" then
      return false
    end
    for _, x in pairs(v) do
      if type(x) ~= "string" and type(x) ~= "number" and type(x) ~= "boolean" then
        return false
      end
    end
    return true
  end, true, "table of name = value")
  check(pre .. ".auth_method", a.auth_method, "string", true)
  check(pre .. ".timeout", a.timeout, positive, true, "positive number (ms)")
  check(pre .. ".init_timeout", a.init_timeout, positive, true, "positive number (ms)")
  check(pre .. ".read_outside_root", a.read_outside_root, "boolean", true)
  check(pre .. ".reads_rules", a.reads_rules, function(v)
    return v == false or (vim.islist(v) and #vim.tbl_filter(is_string, v) == #v)
  end, true, "false|list of file names")
end

function M.schema(cfg, check)
  check("enabled", cfg.enabled, "boolean", true)
  if cfg.enabled == false then
    return
  end
  require("slop.services.ai.backend").schema("ai", cfg, check)
  check("providers", cfg.providers, "table")
  check("agents", cfg.agents, "table")
  check("skills", cfg.skills, function(v)
    return v == false or type(v) == "table"
  end, true, "false|{ max_chars = number }")
  if type(cfg.skills) == "table" then
    check("skills.max_chars", cfg.skills.max_chars, function(v)
      return type(v) == "number" and v >= 1 and v == math.floor(v)
    end, false, "integer >= 1")
  end
  for name, p in pairs(type(cfg.providers) == "table" and cfg.providers or {}) do
    M.check_api("providers." .. name, p, check)
  end
  for name, a in pairs(type(cfg.agents) == "table" and cfg.agents or {}) do
    M.check_acp("agents." .. name, a, check)
  end
  check("profiles", cfg.profiles, "table", true)
  local profiles = type(cfg.profiles) == "table" and cfg.profiles or {}
  for name, p in pairs(profiles) do
    require("slop.services.ai.backend").profile_schema(name, p, check)
  end
  check("profile", cfg.profile, function(v)
    return v == "default" or profiles[v] ~= nil
  end, true, "'default' or a name in ai.profiles")
end

local function cfg()
  return require("slop.config").get("ai")
end

--- Resolved provider config.
---@param name string
---@return slop.ai.ProviderConfig?
function M.provider(name)
  local providers = cfg().providers
  return type(providers) == "table" and providers[name] or nil
end

--- Sorted provider names (optionally of one kind).
---@param kind? "fim"|"chat"
---@return string[]
function M.providers(kind)
  local out = {}
  local providers = cfg().providers
  for name, p in pairs(type(providers) == "table" and providers or {}) do
    -- (an entry that is no table, e.g. `fim = false`, is a config error and no provider)
    if type(p) == "table" and (not kind or p.kind == kind) then
      out[#out + 1] = name
    end
  end
  table.sort(out)
  return out
end

---@param name string
---@return slop.ai.AgentConfig?
function M.agent(name)
  local agents = cfg().agents
  return type(agents) == "table" and agents[name] or nil
end

--- Where a provider's key comes from: "env" + var name, "function", or "none".
---@param p slop.ai.ProviderConfig
---@return "env"|"function"|"none" source, string? var
function M.api_key_source(p)
  local k = p.api_key
  if type(k) == "function" then
    return "function"
  elseif k == false then
    return "none"
  elseif type(k) == "string" then
    return "env", k
  elseif type(p.service) == "string" and p.service ~= "" then
    return "env", p.service:upper():gsub("[^%w]", "_") .. "_API_KEY"
  end
  return "none"
end

M.NOT_A_NAME = "api_key takes an environment variable NAME (or a function)"

--- Can `var` be an environment variable NAME? (anything else is a key pasted into the config by mistake)
---@param var any
---@return boolean
function M.valid_var(var)
  return type(var) == "string" and var:match("^[%a_][%w_]*$") ~= nil
end

--- `$NAME` for messages, only for conventional names (UPPER_CASE with "_", or short): an api_key string may be an
--- alphanumeric key pasted by mistake, and key values must never reach a message.
---@param var string
---@return string
function M.var_label(var)
  if type(var) == "string" and var:match("^[%u_][%u%d_]*$") and (var:find("_", 1, true) or #var <= 16) then
    return "$" .. var
  end
  return "the environment variable named by api_key"
end

-- api_key functions often ask a password manager (pass, op, security): call them once, not on every keystroke
M.key_ttl = 5 * 60 * 1000
M.key_failure_ttl = 60000
local key_cache = setmetatable({}, { __mode = "k" }) ---@type table<slop.ai.ProviderConfig, {key?: string, err?: string, time: number, fn: function}>

M.NOT_A_KEY = "more than a key (white space inside): give the key alone, e.g. the first line of a password entry"

--- The key as it goes into a header: without the white space around it (the line end a command prints, the `\r`
--- of a CRLF file; an HTTP/2 server drops a header that ends in a space). "" when there is none, nil when white
--- space is left inside: several lines (a whole password entry) or words are no key, and nothing of them is sent.
---@param key string
---@return string?
local function clean_key(key)
  key = vim.trim(key)
  if key:find("[%s%c]") then
    return nil
  end
  return key
end

M.NO_DEFAULT_VAR = "its service name gives no variable name: set api_key (a variable NAME, a function or false)"

--- Why a provider has no usable key variable: its `api_key` string is no NAME, or the default name derived from
--- `service` is none (a service like "302ai": a variable cannot start with a digit). Never with a value.
---@param p slop.ai.ProviderConfig
---@return string
function M.no_var_reason(p)
  return type(p.api_key) == "string" and M.NOT_A_NAME or M.NO_DEFAULT_VAR
end

--- Resolve a provider's API key (never log the result).
---@param name_or_cfg string|slop.ai.ProviderConfig
---@return string? key, string? err
function M.api_key(name_or_cfg)
  if not require("slop.config").ai_enabled() then
    return nil, "AI is disabled"
  end
  local p = type(name_or_cfg) == "table" and name_or_cfg or M.provider(name_or_cfg --[[@as string]])
  if not p then
    return nil, "unknown provider " .. tostring(name_or_cfg)
  end
  local source, var = M.api_key_source(p)
  if source == "function" then
    local cached = key_cache[p]
    if
      cached
      and cached.fn == p.api_key
      and vim.uv.now() - cached.time < (cached.err and M.key_failure_ttl or M.key_ttl)
    then
      return cached.key, cached.err
    end
    local ok, key = pcall(p.api_key)
    local err
    if not ok then
      -- A helper's exception can contain its command line or credentials.
      key, err = nil, "api_key function failed"
    else
      key = clean_key(type(key) == "string" and key or "")
      if key == nil then
        err = "api_key function returned " .. M.NOT_A_KEY
      elseif key == "" then
        key, err = nil, "api_key function returned no key"
      end
    end
    vim.uv.update_time() -- a synchronous key helper may have taken seconds
    key_cache[p] = { key = key, err = err, time = vim.uv.now(), fn = p.api_key }
    return key, err
  elseif source == "env" then
    if not M.valid_var(var) then
      return nil, M.no_var_reason(p)
    end
    local key = clean_key(os.getenv(var --[[@as string]]) or "")
    if key == nil then
      return nil, ("%s holds %s"):format(M.var_label(var --[[@as string]]), M.NOT_A_KEY)
    elseif key ~= "" then
      return key
    end
    return nil, ("%s is not set"):format(M.var_label(var --[[@as string]]))
  end
  return nil
end

---@class slop.ai.FimRequest
---@field provider string|slop.ai.ProviderConfig  provider name (or an inline config)
---@field prompt string                   text before the cursor (already redacted)
---@field suffix string                   text after the cursor (already redacted)
---@field max_tokens? integer
---@field stop? string[]
---@field temperature? number
---@field n? integer                      candidates (openai `n`; chat-FIM alternatives)
---@field timeout? integer                ms
---@field stream? boolean                 default true
---@field filetype? string                hint for chat-FIM prompts
---@field indent? string                  hint for chat-FIM prompts ("Indentation: 2 spaces")
---@field on_chunk? fun(delta: string, text: string)  streamed text (first candidate), main loop
---@field on_done fun(items: string[]?, err: slop.ai.Error?)  exactly once; on timeout the partial text is passed too
---@field is_cancelled? fun(): boolean    check after RequestStarted, before dispatch
---@field source? string                 label for User SlopAiRequest* events (default: the calling slop module)

---@class slop.ai.ChatMessage
---@field role "system"|"user"|"assistant"
---@field content string                  already redacted

---@class slop.ai.ChatRequest
---@field progress_id? string             id of the native spinner for this same request
---@field provider string|slop.ai.ProviderConfig
---@field messages slop.ai.ChatMessage[]
---@field system? string                  prepended system prompt
---@field max_tokens? integer
---@field temperature? number
---@field stop? string[]
---@field timeout? integer
---@field stream? boolean                 default: true when on_chunk is given
---@field on_chunk? fun(delta: string, text: string)
---@field on_done fun(text: string?, err: slop.ai.Error?)  exactly once; on timeout the partial text is passed too
---@field is_cancelled? fun(): boolean    check after RequestStarted, before dispatch
---@field source? string                 label for User SlopAiRequest* events (default: the calling slop module)

---@class slop.ai.Error : slop.http.Error
---@field kind "timeout"|"cancelled"|"curl"|"http"|"spawn"|"decode"|"config"|"acp"|"truncated"|"incomplete"
---@field partial? string   truncated Edit answer for the recovery buffer only

local function dead_handle()
  return {
    id = 0,
    cancel = function() end,
    is_active = function()
      return false
    end,
  }
end

local function fail(cb, kind, message)
  vim.schedule(function()
    cb(nil, { kind = kind, message = message })
  end)
  return dead_handle()
end
M.fail = fail

local function slog()
  return require("slop.core.log").scope("ai")
end

local request_id = 0
local active = {}

--- Cancel exactly the request named by a SlopAiRequestStarted event.
--- Completion still belongs to the transport's normal on_done callback.
---@param id integer
---@return boolean dispatched
function M.cancel(id)
  local handle = active[id]
  if not handle or (handle.is_active and not handle:is_active()) then
    return false
  end
  local ok, result = pcall(handle.cancel, handle)
  return ok and result ~= false
end

function M.stop_all()
  for _, handle in pairs(active) do
    pcall(handle.cancel, handle)
  end
end

--- The slop module that issued the request (`source` of the request events), from the call stack.
---@return string?
local function caller_module()
  for level = 3, 10 do
    local info = debug.getinfo(level, "S")
    if not info then
      return nil
    end
    local name = info.source:match("slop[/\\]modules[/\\]([%w_]+)[/\\]")
    if name then
      return name
    end
  end
end

---@class slop.ai.Report    what the transport learns while a request runs; part of SlopAiRequestFinished
---@field usage? slop.ai.Usage
---@field model? string     ACP: the model of the session
---@field service? string   HTTP: `service` of the provider

--- Pair the progress events and keep a cancellation handle for both transports.
---@param start fun(done: fun(text: string?, items: string[]?, err: slop.ai.Error?), report: slop.ai.Report): slop.http.Handle
function M.dispatch(kind, req, label, model, finish, start)
  local events = require("slop.core.events")
  request_id = request_id + 1
  local id, t0 = request_id, vim.uv.hrtime()
  local info = {
    id = id,
    progress_id = req.progress_id,
    kind = kind,
    provider = label,
    model = model,
    source = type(req.source) == "string" and req.source or caller_module(),
  }
  local finished = false
  local report = {} ---@type slop.ai.Report
  local function done(text, items, err)
    if finished then
      return
    end
    finished = true
    active[id] = nil
    local data = vim.tbl_extend("force", info, report, { ms = math.floor((vim.uv.hrtime() - t0) / 1e6) })
    if err then
      data.error = err.kind == "cancelled" and "cancelled" or tostring(err.message or err.kind)
    end
    events.emit("ai", "RequestFinished", data)
    return finish(text, items, err)
  end
  local cancelled = false
  active[id] = {
    cancel = function()
      cancelled = true
      active[id] = nil
    end,
  }
  events.emit("ai", "RequestStarted", info)
  -- A user handler (or a provider transform) may have turned AI off.
  if cancelled or (req.is_cancelled and req.is_cancelled()) or not require("slop.config").ai_enabled() then
    active[id] = nil
    return fail(function(_, err)
      done(nil, nil, err)
    end, "cancelled", "request cancelled")
  end
  local ok, handle = pcall(start, done, report)
  if not ok then
    active[id] = nil
    local msg = ("provider %s: invalid request: %s"):format(label, (tostring(handle):gsub("^[^\n]-:%d+: ", "")))
    vim.schedule(function()
      done(nil, nil, { kind = "config", message = msg })
    end)
    return dead_handle()
  end
  if not finished then
    active[id] = handle
    if cancelled then
      handle:cancel()
    end
  end
  return handle
end

-- Some compatible servers omit this field. If a chat model does report a
-- stop, require an ordinary completion before handing text to a review.
local finished_normally = { stop = true, end_turn = true, stop_sequence = true, eos = true, eos_token = true }
local function stop_error(reason)
  if reason == nil or reason == vim.NIL or reason == "" then
    return
  end
  local value = type(reason) == "string" and reason:lower() or ""
  if finished_normally[value] then
    return
  end
  if value == "model_context_window_exceeded" then
    return {
      kind = "truncated",
      message = "AI answer cut off at the context window limit; reduce the input or requested change",
    }
  end
  if value == "length" or value == "max_tokens" or value == "model_length" then
    return {
      kind = "truncated",
      message = "AI answer cut off at max_tokens; increase the token limit or reduce the requested change",
    }
  end
  return { kind = "incomplete", message = "The provider stopped without returning a complete answer" }
end

---@param kind "fim"|"chat"
---@param req table
---@param finish fun(text: string?, items: string[]?, err: slop.ai.Error?)
---@param on_text? fun(delta: string, text: string)
---@return slop.http.Handle
local function run(kind, req, finish, on_text)
  local providers = require("slop.services.ai.providers")
  local pname = type(req.provider) == "string" and req.provider or nil
  local p = type(req.provider) == "table" and req.provider or (pname and M.provider(pname))
  local cb = function(_, err)
    finish(nil, nil, err)
  end
  if not require("slop.config").ai_enabled() then
    return fail(cb, "config", "AI is disabled")
  end
  if req.provider == nil then
    return fail(cb, "config", require("slop.services.ai.backend").missing)
  end
  if type(p) ~= "table" then
    return fail(cb, "config", ("unknown AI provider %s"):format(vim.inspect(req.provider)))
  end
  if kind == "chat" and p.kind == "fim" then
    return fail(cb, "config", "a FIM provider cannot answer chat requests")
  end
  local label = pname or p.name or p.model or "provider"
  local format = providers.format(p)
  local adapter = providers.get(format)
  if not adapter then
    return fail(cb, "config", ("provider %s: unknown format %q"):format(label, format))
  end
  local key, kerr = M.api_key(p)
  if not key and M.api_key_source(p) ~= "none" then
    return fail(cb, "config", ("provider %s: %s"):format(label, kerr or "no API key"))
  end

  -- FIM through a chat model
  local chat_fim = kind == "fim" and p.kind == "chat"
  local akind = chat_fim and "chat" or kind
  if not adapter[akind] then
    return fail(cb, "config", ("provider %s (%s) does not support %s"):format(label, format, akind))
  end
  local stream
  if kind == "fim" then
    stream = req.stream ~= false
  else
    stream = req.stream == true or (req.stream == nil and req.on_chunk ~= nil)
  end
  stream = stream and p.stream ~= false
  local areq = vim.tbl_extend("force", {}, req, { stream = stream })
  -- provider limits are floors: a slow reasoning model needs them for every module's requests
  if p.max_tokens and akind == "chat" then
    areq.max_tokens = math.max(areq.max_tokens or 0, p.max_tokens)
  end
  -- user code runs here (fim_template, chat_fim templates and few_shots, registered adapters): its failure is a
  -- config error for on_done, like a failing transform, never an error thrown at the caller
  local built, hreq = pcall(function()
    if chat_fim then
      areq = {
        messages = require("slop.services.ai.chat_fim").messages(p, req),
        max_tokens = areq.max_tokens,
        temperature = req.temperature,
        stream = stream,
      }
    end
    local r = adapter[akind](p, areq, key)
    if type(r) == "table" and type(r.body) == "table" then
      if type(p.params) == "table" then
        -- a copy: the merge keeps sub-tables the body lacks by reference, and compact() edits them in place
        r.body = vim.tbl_deep_extend("force", r.body, vim.deepcopy(p.params))
      end
      -- after the merge, so params = { temperature = vim.NIL } drops a field the model rejects
      providers.compact(r.body)
    end
    return r
  end)
  if not built or type(hreq) ~= "table" then
    local why = built and "no request" or (tostring(hreq):gsub("^[^\n]-:%d+: ", ""))
    return fail(cb, "config", ("provider %s: cannot build the request: %s"):format(label, why))
  end
  if type(p.headers) == "table" then
    hreq.headers = vim.tbl_extend("force", hreq.headers or {}, p.headers)
  end
  hreq.timeout = math.max(req.timeout or 0, p.timeout or 0)
  if hreq.timeout == 0 then
    hreq.timeout = 30000
  end
  hreq.name = "ai:" .. label
  if type(p.transform) == "function" then
    local ok, r = pcall(p.transform, hreq, { name = pname, kind = akind, provider = p })
    if not ok then
      return fail(cb, "config", ("provider %s: transform failed: %s"):format(label, r))
    end
    if r ~= nil and type(r) ~= "table" then
      -- (nil keeps the request it was given; anything else would fail below, thrown at the caller)
      return fail(cb, "config", ("provider %s: transform returned a %s, not a request"):format(label, type(r)))
    end
    hreq = r or hreq
  end

  local acc = {}
  local text = ""
  local stream_err
  local terminated = false
  local incomplete
  local bad_chunk -- first chunk the adapter could not read (an error only when no text came at all)
  local chunks = 0 -- events of the stream, whatever they held
  local shown = ""
  local usage = require("slop.services.ai.usage")
  local report ---@type slop.ai.Report
  local t0 = vim.uv.hrtime()
  if stream then
    hreq.stream = adapter.stream_mode or "sse"
    hreq.idle_timeout = req.source == "ask" or req.source == "review"
    hreq.on_chunk = function(chunk)
      chunks = chunks + 1
      report.usage = usage.merge(report.usage, usage.event(chunk))
      local ok, delta, done, emsg, reason = pcall(adapter.delta, chunk, akind)
      if not ok then
        bad_chunk = bad_chunk or (tostring(delta):gsub("^[^\n]-:%d+: ", ""))
        return
      end
      if emsg then
        stream_err = stream_err or emsg
      end
      if kind == "chat" then
        -- Later metadata / [DONE] must not clear an earlier refusal.
        incomplete = incomplete or stop_error(reason)
        terminated = terminated or done == true or (type(reason) == "string" and reason ~= "")
      end
      if not delta then
        return
      end
      acc[#acc + 1] = delta
      text = text .. delta
      if on_text then
        if chat_fim then
          local first = require("slop.services.ai.chat_fim").first_partial(text)
          if #first > #shown and first:sub(1, #shown) == shown then
            local d = first:sub(#shown + 1)
            shown = first
            on_text(d, first)
          end
        else
          on_text(delta, text)
        end
      end
    end
  else
    hreq.stream = nil
  end
  hreq.on_done = function(res, err)
    local ms = (vim.uv.hrtime() - t0) / 1e6
    if err then
      if err.response then
        local body = err.response:json()
        local okm, msg = pcall(adapter.error_message or providers.error_message, body)
        if okm and type(msg) == "string" then
          err.message = ("%s: %s"):format(err.message, msg)
        end
      end
      if err.kind ~= "cancelled" then
        slog().debug("%s %s failed after %.0f ms: %s", label, kind, ms, err.message)
      end
      local partial = (err.kind == "timeout" and text ~= "") and text or nil
      local items = partial and (chat_fim and require("slop.services.ai.chat_fim").parse(partial) or { partial }) or nil
      return finish(partial, items, err)
    end
    local status = tonumber(res.status) or 0
    local headers = type(res.headers) == "table" and res.headers or {}
    if status >= 300 then
      -- a redirect is not followed (curl would hand the key headers to wherever it points) and is no answer:
      -- an empty success would hide a url that needs fixing (http:// for https://, a trailing slash)
      local to = headers.location
      local msg = ("HTTP %d: no answer"):format(status)
      if type(to) == "string" and to ~= "" then
        to = to:gsub("[?#].*$", "") -- (a query may carry a token)
        msg = ("HTTP %d: the url redirects to %s (set the provider's url to the final address)"):format(status, to)
      end
      return finish(nil, nil, { kind = "http", code = status, message = msg })
    end
    if stream_err then
      return finish(nil, nil, { kind = "http", message = stream_err })
    end
    if bad_chunk and text == "" then
      return finish(nil, nil, { kind = "decode", message = "unexpected stream data: " .. bad_chunk })
    end
    -- a streamed request answered without a single event: a server that ignores `stream` (its JSON answer is
    -- read like a non-streamed one), an error body, a proxy's page, nothing at all. Never an empty success.
    local eventless = stream and chunks == 0
    local function no_stream()
      local ctype, size = headers["content-type"] or "no content-type", #(res.body or "")
      local what = ("the answer is no event stream (HTTP %d, %s, %d bytes)"):format(status, ctype, size)
      return finish(nil, nil, { kind = "decode", message = what })
    end
    local items
    if not stream or eventless then
      local body, derr = res:json()
      if eventless and type(body) ~= "table" then
        return no_stream()
      elseif body == nil then
        return finish(nil, nil, { kind = "decode", message = "invalid JSON response: " .. tostring(derr or "null") })
      end
      report.usage = usage.read(body)
      -- an error reported with status 200 ({"error": ...}) is an error, not an empty answer
      local emsg = providers.body_error(body)
      if emsg then
        return finish(nil, nil, { kind = "http", code = status, message = emsg })
      end
      -- a body of another shape (another server's endpoint) must still end in exactly one on_done
      local parsed, perr = pcall(function()
        if akind == "chat" then
          local stop_reason
          text, stop_reason = adapter.parse_chat(body)
          text = text or ""
          if kind == "chat" then
            incomplete = stop_error(stop_reason)
          end
        else
          items = adapter.parse_fim(body) or {}
          text = items[1] or ""
        end
      end)
      if not parsed then
        local why = tostring(perr):gsub("^[^\n]-:%d+: ", "")
        return finish(nil, nil, { kind = "decode", message = "unexpected response: " .. why })
      end
      if eventless and text == "" and not incomplete then
        return no_stream()
      end
    elseif kind == "chat" and not terminated then
      incomplete = incomplete or { kind = "incomplete", message = "AI stream ended without a completion signal" }
    end
    -- FIM is deliberately bounded mid-block. A chat answer, on the other
    -- hand, may be about to replace an entire file, docstring or draft.
    if incomplete then
      -- Ask can show a clearly marked partial answer without making it part
      -- of the next conversation. Never offer it as a replacement or draft.
      local partial = req.source == "ask" and incomplete.kind == "truncated" and text ~= "" and text or nil
      if req.source == "edit" and incomplete.kind == "truncated" and text ~= "" then
        incomplete.partial = text
      end
      return finish(partial, nil, incomplete)
    end
    if chat_fim then
      items = require("slop.services.ai.chat_fim").parse(text)
    elseif kind == "fim" then
      items = items or { text }
    end
    slog().debug("%s %s done in %.0f ms (%d chars)", label, kind, ms, #text)
    finish(text, items, nil)
  end

  return M.dispatch(kind, req, label, p.model, finish, function(done, seen)
    finish, report = done, seen
    report.service = p.service
    return require("slop.core.http").request(hreq)
  end)
end

--- Fill-in-the-middle completion. A provider with kind = "chat" is driven through chat-FIM prompting.
---@param req slop.ai.FimRequest
---@return slop.http.Handle
function M.complete_fim(req)
  assert(type(req) == "table" and type(req.on_done) == "function", "slop: ai.complete_fim needs on_done")
  return run("fim", req, function(_, items, err)
    req.on_done(items, err)
  end, req.on_chunk)
end

--- Chat completion (one-shot or streamed).
---@param req slop.ai.ChatRequest
---@return slop.http.Handle
function M.chat(req)
  assert(type(req) == "table" and type(req.on_done) == "function", "slop: ai.chat needs on_done")
  return run("chat", req, function(text, _, err)
    req.on_done(text, err)
  end, req.on_chunk)
end

--- Health report of one provider: its key (env var set / NOT set, never the value) and settings a request would
--- fail on (a Vertex url without a project id).
---@param name string
---@param p slop.ai.ProviderConfig
local function provider_health(name, p, path)
  path = path or "ai.providers." .. name
  local h = vim.health
  if type(p.model) ~= "string" or not p.model:find("%S") then
    h.error(path .. ".model is undefined. Choose a model in |slop-ai-api|.")
  end
  if type(p.url) ~= "string" or not p.url:find("%S") then
    h.error(path .. ".url is undefined. Configure an endpoint in |slop-ai-api|.")
  end
  local source, var = M.api_key_source(p)
  local label = ("provider `%s` (%s, %s, %s)"):format(
    name,
    tostring(p.kind or "undefined"),
    tostring(p.service or "custom"),
    tostring(p.model or "undefined")
  )
  if
    (p.model == "codestral-latest" or p.model == "codestral-2508" or p.model == "codestral-25-08")
    and (p.service == "mistral" or p.service == "codestral")
  then
    h.warn(("provider `%s`: Codestral retirement date: 2026-12-31"):format(name), {
      "Choose another supported model and endpoint; see :help slop-ai",
    })
  end
  if source == "env" and not M.valid_var(var) then
    -- never echo the value: it is most likely the key itself
    h.error(("provider `%s`: %s"):format(name, M.no_var_reason(p)), {
      ('set %s.api_key = "SOME_ENV_VAR" (and export SOME_ENV_VAR=...) or a function'):format(path),
    })
  elseif source == "env" then
    local set = clean_key(os.getenv(var --[[@as string]]) or "")
    local shown = M.var_label(var --[[@as string]])
    if set == nil then
      -- never echo the value: it may hold a whole password entry
      h.error(("provider `%s`: %s holds %s"):format(name, shown, M.NOT_A_KEY))
    elseif set ~= "" then
      h.ok(("%s: %s is set"):format(label, shown))
    else
      h.warn(("provider `%s`: %s is NOT set"):format(name, shown), {
        ('export %s=... or set %s.api_key = "OTHER_ENV_VAR" | function'):format(
          shown:match("^%$(.+)$") or "<the variable>",
          path
        ),
        "See |slop-ai-api| for key configuration.",
      })
    end
  elseif source == "function" then
    local cached = key_cache[p]
    if cached and cached.err then
      h.warn(label .. ": last api_key lookup failed; automatic retries are rate-limited")
    else
      h.info(label .. ": api_key function configured (not called by this check)")
    end
  else
    h.info(label .. ": no API key configured")
  end
  local providers = require("slop.services.ai.providers")
  if providers.format(p) == "vertex" and type(p.url) == "string" and p.url:find("/projects//", 1, true) then
    h.error(("provider `%s`: the url has no Google Cloud project id (.../projects//...)"):format(name), {
      "set the project id in " .. path .. ".url (e.g. from an environment variable that is set)",
    })
  end
end

--- Health report of the provider a module uses (`opts.kind`: the kind the module needs).
---@param name string|slop.ai.ProviderConfig
---@param opts? {module?: string, kind?: "chat"|"fim", path?: string}
---@return slop.ai.ProviderConfig?
function M.health_provider(name, opts)
  opts = opts or {}
  local p = type(name) == "table" and name or M.provider(name)
  if type(name) == "table" then
    name = opts.path or "ai.api"
  end
  if type(p) ~= "table" then
    vim.health.error(
      ("provider `%s` is not configured in ai.providers; see |slop-ai-overrides|"):format(tostring(name))
    )
    return nil
  end
  if opts.kind and p.kind ~= opts.kind then
    vim.health.error(
      ("provider `%s` has kind `%s`; %s needs a %s provider"):format(
        name,
        tostring(p.kind),
        opts.module or "this module",
        opts.kind
      )
    )
    return p
  end
  provider_health(name, p, opts.path)
  return p
end

function M.health()
  local h = vim.health
  if not require("slop.config").ai_enabled() then
    return h.info("AI is disabled")
  end
  local c = cfg()
  local route = require("slop.services.ai.backend").resolve("ai", c)
  h.info("Shared AI provider: " .. (route.provider and route.provider:upper() or "undefined (see |slop-ai|)"))
  local skills = require("slop.services.ai.context.skills").names(require("slop.core.project").root())
  if #skills > 0 then
    h.info("Project skills: " .. table.concat(skills, ", "))
  end
  -- entries that are no table were reported with the config errors above
  for _, name in ipairs(M.providers()) do
    provider_health(name, c.providers[name])
  end
  local agents = vim.tbl_keys(type(c.agents) == "table" and c.agents or {})
  table.sort(agents)
  for _, name in ipairs(agents) do
    local a = c.agents[name]
    local cmd = type(a) == "table" and a.cmd or nil
    local exe = type(cmd) == "table" and cmd[1] or nil
    if exe and vim.fn.executable(exe) == 1 then
      h.ok(("agent `%s`: `%s` found"):format(name, exe))
    else
      h.info(("agent `%s`: `%s` not found in $PATH"):format(name, tostring(exe)))
    end
  end
  require("slop.services.ai.backend").profiles_health()
end

return M
