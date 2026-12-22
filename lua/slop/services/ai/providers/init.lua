--- Provider adapters: turn slop.ai requests into core.http requests and parse responses. OWNER: complete.
---
--- One file per dialect (providers/<format>.lua): mistral, openai, anthropic, gemini, vertex, llamacpp. `format`
--- defaults to a dialect derived from the provider's `service` (see `M.format`). Users can register their own adapter.
---@class slop.ai.providers
local M = {}

---@class slop.ai.Adapter
---@field fim? fun(p: slop.ai.ProviderConfig, req: slop.ai.FimRequest, key: string?): slop.http.Request
---@field chat? fun(p: slop.ai.ProviderConfig, req: slop.ai.ChatRequest, key: string?): slop.http.Request
---@field parse_fim? fun(body: table): string[]           non-streamed response -> candidates
---@field parse_chat? fun(body: table): string, string?    answer, stop reason
---@field delta? fun(chunk: slop.http.SseEvent|table, kind: "fim"|"chat"): string?, boolean?, string?, string?
---       streamed chunk -> text delta (nil = none), done?, error message?, stop reason?
---@field stream_mode? slop.http.StreamMode              default "sse"
---@field error_message? fun(body: table): string?      error text from an error response body

local custom = {} ---@type table<string, slop.ai.Adapter>

--- Built-in dialect for each known service.
M.service_format = {
  mistral = "mistral",
  codestral = "mistral",
  openai = "openai",
  openrouter = "openai",
  deepseek = "openai",
  ollama = "openai",
  groq = "openai",
  together = "openai",
  fireworks = "openai",
  opencode = "openai",
  inception = "openai",
  siliconflow = "openai",
  lmstudio = "openai",
  anthropic = "anthropic",
  claude = "anthropic",
  gemini = "gemini",
  google = "gemini",
  vertex = "vertex",
  llamacpp = "llamacpp",
}

local builtin = { mistral = true, openai = true, anthropic = true, gemini = true, vertex = true, llamacpp = true }

--- Dialect name of a provider config.
---@param p slop.ai.ProviderConfig
---@return string
function M.format(p)
  if type(p.format) == "string" and p.format ~= "" then
    return p.format
  end
  return M.service_format[p.service or ""] or "openai"
end

--- Adapter for a dialect name.
---@param format string
---@return slop.ai.Adapter?
function M.get(format)
  if custom[format] then
    return custom[format]
  end
  if builtin[format] then
    return require("slop.services.ai.providers." .. format)
  end
  return nil
end

--- Register a custom adapter (user extension point).
---@param format string
---@param adapter slop.ai.Adapter
function M.register(format, adapter)
  assert(type(format) == "string" and type(adapter) == "table", "slop: providers.register(format, adapter)")
  custom[format] = adapter
end

--- Registered + built-in dialect names.
---@return string[]
function M.formats()
  local out = vim.tbl_keys(builtin)
  for k in pairs(custom) do
    if not builtin[k] then
      out[#out + 1] = k
    end
  end
  table.sort(out)
  return out
end

-- Shared helpers for adapters --------------------------------------------------------------------

---@param t table
---@return boolean removed
local function compact(t)
  local removed = false
  for k, v in pairs(t) do
    if v == vim.NIL or (type(v) == "table" and compact(v) and next(v) == nil) then
      t[k] = nil
      removed = true
    end
  end
  return removed
end

--- Remove nil-ish values (vim.NIL) from a request body, nested tables included (`params` uses vim.NIL to drop a
--- field, e.g. generationConfig = { temperature = vim.NIL }). A table those removals leave empty goes too: an
--- empty table is encoded as a JSON array (`"generationConfig":[]` is an invalid request).
---@param t table
---@return table
function M.compact(t)
  compact(t)
  return t
end

--- Common error extraction: {error = {message}} | {error = "x"} | {message} | {detail}.
---@param body any
---@return string?
function M.error_message(body)
  if type(body) ~= "table" then
    return nil
  end
  local e = body.error
  if type(e) == "table" and type(e.message) == "string" then
    return e.message
  elseif type(e) == "string" then
    return e
  end
  if type(body.message) == "string" then
    return body.message
  elseif type(body.message) == "table" then
    return M.error_message(body.message) -- mistral 422: {message = {detail = {{msg = ...}}}}
  end
  local d = body.detail
  if type(d) == "string" then
    return d
  elseif type(d) == "table" then
    local first = d[1]
    if type(first) == "table" and first.msg then
      return tostring(first.msg)
    end
    return vim.inspect(d)
  end
  return nil
end

--- Error text of a body or stream chunk that reports an error instead of an answer: {error = ...} in any shape, or
--- {object = "error", message = ...} (mistral, FastChat, older vLLM). Never nil for such a value (an error
--- without a text must not pass as an empty answer); nil for anything else.
---@param body any
---@return string?
function M.body_error(body)
  if type(body) ~= "table" then
    return nil
  end
  local e = body.error
  if (e == nil or e == false or e == "" or e == 0) and body.object ~= "error" then
    return nil
  end
  local msg = M.error_message(body)
  if msg and msg ~= "" then
    return msg
  end
  -- no text: name what there is ({error = {code = 502, type = "upstream_error"}})
  local parts, src = {}, type(e) == "table" and e or body
  for _, k in ipairs({ "type", "status", "code" }) do
    local v = src[k]
    if type(v) == "string" or type(v) == "number" then
      parts[#parts + 1] = tostring(v)
    end
  end
  return #parts > 0 and ("error (" .. table.concat(parts, ", ") .. ")") or "error without a message"
end

--- Error text of a streamed chunk: body_error(), or an SSE `event: error` whatever its data says.
---@param ev slop.http.SseEvent|table|string
---@param obj any  the decoded data
---@return string?
function M.stream_error(ev, obj)
  local msg = M.body_error(obj)
  if not msg and type(ev) == "table" and ev.event == "error" then
    local raw = type(ev.data) == "string" and type(obj) ~= "table" and vim.trim(ev.data):sub(1, 200) or ""
    msg = M.error_message(obj) or (raw ~= "" and raw) or "stream error"
  end
  return msg
end

--- Raw FIM prompt templates for models whose endpoint has no `suffix` field.
---@type table<string, fun(prompt: string, suffix: string): string>
M.fim_templates = {
  qwen = function(p, s)
    return "<|fim_prefix|>" .. p .. "<|fim_suffix|>" .. s .. "<|fim_middle|>"
  end,
  deepseek = function(p, s)
    return "<｜fim▁begin｜>" .. p .. "<｜fim▁hole｜>" .. s .. "<｜fim▁end｜>"
  end,
  codellama = function(p, s)
    return "<PRE> " .. p .. " <SUF>" .. s .. " <MID>"
  end,
  starcoder = function(p, s)
    return "<fim_prefix>" .. p .. "<fim_suffix>" .. s .. "<fim_middle>"
  end,
  codestral = function(p, s)
    return "[SUFFIX]" .. s .. "[PREFIX]" .. p
  end,
}

--- Resolve a provider's fim_template option to a function (nil = endpoint takes prompt + suffix).
---@param p slop.ai.ProviderConfig
---@return (fun(prompt: string, suffix: string): string)?
function M.fim_template(p)
  local t = p.fim_template
  if type(t) == "function" then
    return t
  elseif type(t) == "string" then
    return M.fim_templates[t]
  end
  return nil
end

--- Body fields shared by OpenAI-style FIM endpoints.
---@param p slop.ai.ProviderConfig
---@param req slop.ai.FimRequest
---@return table
function M.fim_body(p, req)
  local tpl = M.fim_template(p)
  local body = {
    model = p.model,
    prompt = tpl and tpl(req.prompt, req.suffix or "") or req.prompt,
    suffix = (not tpl) and req.suffix or nil,
    max_tokens = req.max_tokens,
    stop = req.stop and #req.stop > 0 and req.stop or nil,
    temperature = req.temperature,
    stream = req.stream ~= false,
  }
  return body
end

---@param messages slop.ai.ChatMessage[]
---@param system? string
---@return string? system, slop.ai.ChatMessage[] rest
function M.split_system(messages, system)
  local sys = { system }
  local rest = {}
  for _, m in ipairs(messages or {}) do
    if m.role == "system" then
      sys[#sys + 1] = m.content
    else
      rest[#rest + 1] = { role = m.role, content = m.content }
    end
  end
  local s = table.concat(
    vim.tbl_filter(function(x)
      return type(x) == "string" and x ~= ""
    end, sys),
    "\n\n"
  )
  return s ~= "" and s or nil, rest
end

---@param key string?
---@return table
function M.bearer(key)
  local hdr = { ["Content-Type"] = "application/json", Accept = "application/json" }
  if key then
    hdr.Authorization = "Bearer " .. key
  end
  return hdr
end

return M
