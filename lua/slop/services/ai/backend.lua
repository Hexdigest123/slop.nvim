--- Resolve one task's transport. Keep the named providers/agents as fallbacks for existing configurations.
local M = {}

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
    return v == "api"
      or v == "acp"
      or (task ~= "ai" and type(v) == "string" and require("slop.services.ai").provider(v) ~= nil)
  end, true, "'api'|'acp'")
  check(prefix .. "api", c.api, "table", true)
  check(prefix .. "acp", c.acp, "table", true)
  if supplied(c.api) then
    require("slop.services.ai").check_api(prefix .. "api", api(c.api), check, task ~= "complete")
  end
  if supplied(c.acp) then
    require("slop.services.ai").check_acp(prefix .. "acp", acp(c.acp), check)
  end
end

---@class slop.ai.Backend
---@field provider "api"|"acp"
---@field label string
---@field api? string|slop.ai.ProviderConfig
---@field path? string
---@field agent? string
---@field acp? slop.ai.AgentConfig

--- A local block replaces the shared one wholesale: never inherit credentials across endpoints.
---@return slop.ai.Backend
function M.resolve(task, c, agent)
  local config = require("slop.config")
  local global = config.get("ai")
  local raw = config.raw()
  local shared = type(raw.ai) == "table" and raw.ai or {}
  local local_opts = type(raw[task]) == "table" and raw[task] or {}
  local prefix = task
  if task == "rest" and not (local_opts.provider or local_opts.api or local_opts.acp) then
    -- Older configs put the choice under rest.ai alongside the target filename.
    prefix, c = "rest.ai", c.ai
    local_opts = type(local_opts.ai) == "table" and local_opts.ai or {}
  end
  local provider = c.provider
  if agent then
    return { provider = "acp", agent = agent, label = agent }
  elseif c.provider_override then
    provider = c.provider_override
  elseif local_opts.backend == "acp" and local_opts.provider ~= "api" then
    provider = "acp"
  elseif not local_opts.provider then
    if local_opts.backend == "chat" then
      provider = "api"
    elseif task == "edit" and local_opts.agent then
      provider = "acp"
    elseif supplied(c.api) ~= supplied(c.acp) then
      provider = supplied(c.acp) and "acp" or "api"
    elseif shared.provider ~= nil or shared.api ~= nil then
      provider = global.provider
    end
  end
  if provider == "acp" then
    local override = supplied(c.acp)
    local opts = override and c.acp or global.acp
    if supplied(opts) and (override or not local_opts.agent) then
      local a = acp(opts)
      local label = type(a.cmd) == "table" and a.cmd[1]
      return { provider = "acp", agent = (override and task or "ai") .. ".acp", acp = a, label = label or "acp" }
    end
    local name = c.agent or "vibe"
    return { provider = "acp", agent = name, label = name }
  end
  if provider == "api" then
    local override = supplied(c.api)
    local opts = override and c.api or global.api
    if supplied(opts) then
      local p = api(opts)
      local path = (override and prefix or "ai") .. ".api"
      return { provider = "api", api = p, label = p.name or p.service or p.model or "api", path = path }
    end
    provider = task == "complete" and "fim" or "chat"
  end
  return { provider = "api", api = provider, label = provider }
end

--- Task requests have the same cancellation, streaming and error contract on either transport.
function M.request(task, c, req)
  local config = require("slop.config")
  local ai = require("slop.services.ai")
  if not config.ai_enabled() then
    return ai.fail(req.on_done, "config", "AI is disabled")
  end
  -- Complete retains its last valid options when a later setup() was invalid.
  if #config.errors("ai") > 0 or (task ~= "complete" and #config.errors(task) > 0) then
    return ai.fail(req.on_done, "config", "invalid AI configuration (see :checkhealth slop)")
  end
  local route = M.resolve(task, c)
  req.source = task
  if route.provider == "acp" then
    return require("slop.services.ai.acp.chat").request(route, req)
  end
  req.provider = route.api
  local service = require("slop.core.registry").service("ai")
  if task == "complete" then
    return service.complete_fim(req)
  end
  return service.chat(req)
end

function M.health(task, c, agent)
  local config = require("slop.config")
  if not config.ai_enabled() then
    return
  end
  local ai = require("slop.services.ai")
  local route = M.resolve(task, c, agent)
  if route.provider == "api" then
    local opts = { module = task, path = route.path }
    if task ~= "complete" then
      opts.kind = "chat"
    end
    return ai.health_provider(route.api, opts)
  end
  local a = route.acp or ai.agent(route.agent)
  if type(a) ~= "table" or type(a.cmd) ~= "table" or type(a.cmd[1]) ~= "string" then
    vim.health.error(("agent `%s` is not configured in ai.agents"):format(route.agent))
  elseif vim.fn.executable(a.cmd[1]) == 1 then
    vim.health.ok(("ACP: `%s` found"):format(a.cmd[1]))
  else
    vim.health.warn(("ACP: `%s` not found in $PATH"):format(a.cmd[1]), { "See :help slop-ai" })
  end
end

return M
