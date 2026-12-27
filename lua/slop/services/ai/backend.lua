--- Resolve a task's explicitly configured transport. No built-in provider or agent.
local M = {}

M.missing = "AI provider is undefined. Run :Slop health for setup instructions or see :help slop-ai"

local endpoints = {
  anthropic = "https://api.anthropic.com/v1/messages",
  openrouter = "https://openrouter.ai/api/v1/chat/completions",
  openai = "https://api.openai.com/v1/chat/completions",
  mistral = "https://api.mistral.ai/v1/chat/completions",
}

-- Keep the provider object stable for the API-key cache. A new setup() produces new option tables.
local apis = setmetatable({}, { __mode = "k" })
local function api(opts)
  if not apis[opts] then
    local p = vim.tbl_extend("keep", opts, { kind = "chat" })
    if p.kind == "chat" and p.url == nil then
      p.url = endpoints[p.service]
    end
    apis[opts] = p
  end
  return apis[opts]
end

local function acp(opts)
  return vim.islist(opts) and { cmd = opts } or opts
end

local function supplied(block)
  return type(block) == "table" and next(block) ~= nil
end

function M.schema(task, c, check, prefix)
  prefix = prefix or ""
  check(prefix .. "provider", c.provider, function(v)
    if v == "api" or v == "acp" then
      return true
    end
    if task == "ai" or type(v) ~= "string" then
      return false
    end
    if not require("slop.config").ai_enabled() or (prefix == "ai." and c.backend == "acp") then
      return true -- a disabled service or an unused legacy HTTP option needs no registry entry
    end
    local p = require("slop.services.ai").provider(v)
    return type(p) == "table" and (task == "complete" or p.kind == "chat")
  end, true, task == "ai" and "'api'|'acp'" or "'api'|'acp' or a compatible named provider")
  check(prefix .. "api", c.api, "table", true)
  check(prefix .. "acp", c.acp, "table", true)
  if supplied(c.api) then
    require("slop.services.ai").check_api(prefix .. "api", api(c.api), check, task ~= "complete")
  end
  if supplied(c.acp) then
    require("slop.services.ai").check_acp(prefix .. "acp", acp(c.acp), check)
  end
end

-- The options of a module that may stand in a profile, and the words `:Slop provider` does not take for its name.
local routes = { provider = true, api = true, acp = true }
local reserved = { default = true, switch = true, usage = true }

--- Validate one entry of `ai.profiles`: the destination of `ai`, and of single modules (false turns them off).
---@param name any
---@param p any
---@param check function
function M.profile_schema(name, p, check)
  local pre = "profiles." .. tostring(name)
  check(pre, name, function(v)
    return type(v) == "string" and v:find("^%w[%w_.-]*$") ~= nil and not reserved[v]
  end, false, "a name of letters, digits, '.', '_' and '-' that is no subcommand of :Slop provider")
  check(pre, p, "table")
  if type(p) ~= "table" then
    return
  end
  local function refuse(path, value, expected)
    check(path, value, function()
      return false
    end, false, expected)
  end
  local tasks = require("slop.config").ai_modules
  local own = false
  for key in pairs(p) do
    if vim.tbl_contains(tasks, key) then
      own = true
    elseif not routes[key] then
      refuse(pre .. "." .. tostring(key), p[key], "provider, api, acp or an AI module (see :help slop-ai-profiles)")
    end
  end
  local both = supplied(p.api) and supplied(p.acp)
  if (p.provider == "api" or p.provider == "acp") and not supplied(p[p.provider]) then
    refuse(pre .. "." .. p.provider, p[p.provider], "the settings `provider` selects")
  elseif p.provider == nil and (both or not (own or supplied(p.api) or supplied(p.acp))) then
    refuse(pre, p, both and "a `provider` ('api'|'acp') to choose between `api` and `acp`" or "`api` or `acp`")
  end
  M.schema("ai", p, check, pre .. ".")
  for _, task in ipairs(tasks) do
    local c, path = p[task], pre .. "." .. task
    if type(c) == "table" then
      for key in pairs(c) do
        if not routes[key] and not (task == "edit" and key == "agent") then
          refuse(path .. "." .. tostring(key), c[key], "provider, api or acp (other options stay in the module)")
        end
      end
      M.schema(task, c, check, path .. ".")
      if task == "edit" then
        check(path .. ".agent", c.agent, function(v)
          return require("slop.services.ai").agent(v) ~= nil
        end, true, "a name in ai.agents")
      end
    elseif c ~= nil and (c ~= false or task == "rest") then
      refuse(path, c, task == "rest" and "table" or "table|false")
    end
  end
end

---@class slop.ai.Backend
---@field provider? "api"|"acp"              nil when no destination was configured
---@field label string
---@field api? string|slop.ai.ProviderConfig
---@field api_name? string                   original provider name of a frozen route
---@field path? string
---@field agent? string
---@field acp? slop.ai.AgentConfig

-- A single inline block is an explicit choice. When both are present the
-- user must select one. A registry of named entries is never a selection.
local function choice(c)
  if c.provider ~= nil then
    return c.provider
  end
  if supplied(c.api) ~= supplied(c.acp) then
    return supplied(c.api) and "api" or "acp"
  end
end

--- Where the option of a module (or `ai`) was written. Names it in messages, and keeps the agent process of a
--- profile apart from the others: a running answer survives the switch.
---@param owner string
---@param key string
---@param profile string?
---@return string
local function option(owner, key, profile)
  if profile then
    owner = "ai.profiles." .. profile .. (owner == "ai" and "" or "." .. owner)
  end
  return owner .. "." .. key
end

--- A local block replaces the shared one wholesale: never inherit credentials across endpoints.
---@param global? table     the options of `ai`, when they are not the ones in effect
---@param profile? string   ... and the profile they come from
---@return slop.ai.Backend
function M.resolve(task, c, agent, global, profile)
  if not global then
    global, profile = require("slop.config").get("ai"), require("slop.config").profile()
  end
  local prefix = task
  if task == "rest" and not (c.provider or c.api or c.acp) then
    -- Older configs put the choice under rest.ai alongside the target filename.
    prefix, c = "rest.ai", type(c.ai) == "table" and c.ai or {}
  end
  if agent then
    return { provider = "acp", agent = agent, label = agent }
  end
  local provider = c.provider_override or c.provider
  if prefix == "rest.ai" and c.backend == "acp" then
    provider = "acp" -- legacy provider names the chat alternative, backend chooses the transport
  end
  if not provider then
    if c.backend == "chat" then
      provider = "api"
    elseif c.backend == "acp" or c.agent then
      provider = "acp"
    elseif supplied(c.api) or supplied(c.acp) then
      provider = choice(c) or global.provider
    else
      provider = choice(global)
    end
  end
  if provider == "acp" then
    local override = supplied(c.acp)
    local opts = override and c.acp or global.acp
    if supplied(opts) and (override or not c.agent) then
      local a = acp(opts)
      local label = type(a.cmd) == "table" and a.cmd[1]
      local name = option(override and task or "ai", "acp", profile)
      return { provider = "acp", agent = name, acp = a, label = label or "acp" }
    end
    if c.agent then
      return { provider = "acp", agent = c.agent, label = c.agent }
    end
  elseif provider == "api" then
    local override = supplied(c.api)
    local opts = override and c.api or global.api
    if supplied(opts) then
      local p = api(opts)
      local path = option(override and prefix or "ai", "api", profile)
      return { provider = "api", api = p, label = p.name or p.service or p.model or "api", path = path }
    end
  elseif type(provider) == "string" then
    return { provider = "api", api = provider, label = provider }
  end
  return { label = "undefined" }
end

--- Where a profile (nil: the options as written) sends the requests of a module, or of `ai` for what they share.
---@param task string
---@param profile string?
---@return slop.ai.Backend? route  nil when it turns the module off
function M.resolve_in(task, profile)
  local opts = require("slop.config").with_profile(profile)
  local ai, c = type(opts.ai) == "table" and opts.ai or {}, opts[task]
  if c == false or (type(c) == "table" and c.enabled == false) then
    return nil
  end
  return M.resolve(task, type(c) == "table" and c or {}, nil, ai, profile)
end

--- A route in a few words: "openrouter · some/model", "opencode (agent)".
---@param route slop.ai.Backend
---@return string
function M.describe(route)
  if not route.provider then
    return "undefined"
  elseif route.provider == "acp" then
    -- one program can serve several agents: a block that repeats a named one goes by that name
    for name, agent in vim.spairs(require("slop.config").get("ai").agents or {}) do
      if route.acp and vim.deep_equal(agent, route.acp) then
        return name .. " (agent)"
      end
    end
    return route.label .. " (agent)"
  end
  local named = type(route.api) == "string" and route.api or nil
  local p = named and require("slop.services.ai").provider(named) or route.api
  p = type(p) == "table" and p or {}
  local from = named or p.name or p.service
  if from and p.model and from ~= p.model then
    return from .. " · " .. p.model
  end
  return p.model or route.label
end

--- Keep both the choice of transport and the provider behind a name. setup() replaces the
--- config tables, so an invalid reload cannot retarget an already validated configuration.
---@return slop.ai.Backend
function M.snapshot(task, c)
  local route = M.resolve(task, c)
  local ai = require("slop.services.ai")
  if type(route.api) == "string" then
    route.api_name = route.api
    route.api = ai.provider(route.api)
  elseif route.provider == "acp" and not route.acp then
    route.acp = ai.agent(route.agent)
  end
  return route
end

--- Task requests have the same cancellation, streaming and error contract on either transport.
---@param snapshot? slop.ai.Backend
function M.request(task, c, req, snapshot)
  local config = require("slop.config")
  local ai = require("slop.services.ai")
  if not config.ai_enabled() then
    return ai.fail(req.on_done, "config", "AI is disabled")
  end
  if not config.enabled(task) then
    return ai.fail(req.on_done, "config", task .. " is disabled")
  end
  -- Complete retains its last valid options when a later setup() was invalid.
  if #config.errors("ai") > 0 or (not (task == "complete" and snapshot) and #config.errors(task) > 0) then
    return ai.fail(req.on_done, "config", "invalid AI configuration (see :checkhealth slop)")
  end
  local route = snapshot or M.resolve(task, c)
  if not route.provider then
    return ai.fail(req.on_done, "config", M.missing)
  end
  req.source = task
  if route.provider == "acp" then
    if snapshot and not route.acp then
      return ai.fail(req.on_done, "config", "unknown agent " .. route.label)
    end
    -- An invalid Complete reload retains a snapshot. Never let a stale
    -- snapshot replace another module's client under the same name.
    if snapshot and task == "complete" and #config.errors(task) > 0 then
      local current = M.snapshot(task, c)
      if not vim.deep_equal(route.acp, current.acp) then
        return ai.fail(req.on_done, "config", "ACP settings changed; fix the completion configuration")
      end
    end
    return require("slop.services.ai.acp.chat").request(route, req)
  end
  if snapshot and type(route.api) ~= "table" then
    return ai.fail(req.on_done, "config", "unknown AI provider " .. route.label)
  end
  -- Keep the name for provider transforms and progress events while it still
  -- resolves to the same configuration. Otherwise pass the saved table directly.
  req.provider = route.api_name and ai.provider(route.api_name) == route.api and route.api_name or route.api
  local service = require("slop.core.registry").service("ai")
  if task == "complete" then
    return service.complete_fim(req)
  end
  return service.chat(req)
end

-- Put the setup links near the top of :Slop health, even if some or all
-- AI modules are disabled individually.
function M.setup_health()
  local config = require("slop.config")
  if not config.ai_enabled() then
    return
  end
  local c = config.get("ai")
  local invalid = #config.errors("ai") > 0
  if not invalid and M.resolve("ai", c).provider then
    return
  end
  vim.health.start("slop: AI setup")
  if invalid then
    vim.health.warn("Invalid AI settings. See the configuration errors under slop: service ai.")
  else
    vim.health.info("Shared AI provider: undefined. Model: undefined. ACP agent: undefined.")
  end
  if supplied(c.api) and supplied(c.acp) and not c.provider then
    vim.health.warn('Both transports are configured. Set ai.provider to "api" or "acp".')
  elseif c.provider == "api" and not supplied(c.api) then
    vim.health.warn("Set ai.api with a service and model. See |slop-ai-api|.")
  elseif c.provider == "acp" and not supplied(c.acp) then
    vim.health.warn("Set ai.acp to the agent command. See |slop-ai-acp|.")
  end
  vim.health.info("Setup: |slop-ai-lazyvim|   API: |slop-ai-api|   ACP: |slop-ai-acp|")
  vim.health.info("Per module: |slop-ai-overrides|   Disable AI: |slop-ai-off|")
  vim.health.info("Press CTRL-] on a help link, or run :help slop-ai")
end

local function route_health(task, route)
  local ai = require("slop.services.ai")
  if not route.provider then
    return vim.health.info("AI provider: undefined. Configure " .. task .. " or shared AI in |slop-ai|.")
  elseif route.provider == "api" then
    local opts = { module = task, path = route.path }
    if task ~= "complete" then
      opts.kind = "chat"
    end
    return ai.health_provider(route.api, opts)
  end
  local a = route.acp or ai.agent(route.agent)
  if type(a) ~= "table" or type(a.cmd) ~= "table" or type(a.cmd[1]) ~= "string" then
    vim.health.error(("agent `%s` is not configured in ai.agents; see |slop-ai-acp|"):format(route.agent))
  elseif vim.fn.executable(a.cmd[1]) == 1 then
    vim.health.ok(("ACP: `%s` found"):format(a.cmd[1]))
  else
    vim.health.warn(("ACP: `%s` not found in $PATH"):format(a.cmd[1]), { "See |slop-ai-acp| for agent setup." })
  end
end

function M.health(task, c, agent)
  if require("slop.config").ai_enabled() then
    route_health(task, M.resolve(task, c, agent))
  end
end

--- Every profile, so that a missing key or program shows before the switch. (The modules check the one in use.)
function M.profiles_health()
  local config = require("slop.config")
  local profiles = config.get("ai").profiles
  if type(profiles) ~= "table" or #config.errors("ai") > 0 then
    return
  end
  local names = vim.tbl_keys(profiles)
  table.sort(names)
  for _, name in ipairs(names) do
    local used = name == config.profile()
    vim.health.info(("Profile `%s`%s"):format(name, used and " (in use)" or ""))
    for _, task in ipairs(used and {} or vim.list_extend({ "ai" }, config.ai_modules)) do
      local own = task == "ai" and (supplied(profiles[name].api) or supplied(profiles[name].acp))
      if own or type(profiles[name][task]) == "table" then
        route_health(task, assert(M.resolve_in(task, name)))
      end
    end
  end
end

return M
