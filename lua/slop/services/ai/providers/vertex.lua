--- Google Vertex AI dialect for Mistral models (publishers/mistralai: Codestral FIM, Mistral chat) served through
--- :rawPredict (one JSON object) and :streamRawPredict (SSE). The bodies are Mistral's: FIM takes prompt + suffix,
--- chat is OpenAI-shaped. The key goes in x-goog-api-key (an API key bound to a service account); an OAuth access
--- token (ya29.…, e.g. from `gcloud auth print-access-token`) goes in Authorization: Bearer. OWNER: complete.
local P = require("slop.services.ai.providers")
local mistral = require("slop.services.ai.providers.mistral")

---@type slop.ai.Adapter
local M = {}

--- Full endpoint for a provider: url may be the publisher's models base (`.../publishers/mistralai/models`, model and
--- method appended) or a full `...:rawPredict` / `...:streamRawPredict` url. The method follows the request either
--- way: a streamed request needs :streamRawPredict, any other one :rawPredict.
---@param p slop.ai.ProviderConfig
---@param stream boolean
---@return string
function M.endpoint(p, stream)
  local url = p.url or ""
  if url:find("/projects//", 1, true) then
    error("the url has no project id (.../projects//...): set the Google Cloud project")
  end
  local method = stream and ":streamRawPredict" or ":rawPredict"
  local base, rest = url:match("^(.-):streamRawPredict(.*)$")
  if not base then
    base, rest = url:match("^(.-):rawPredict(.*)$")
  end
  if base then
    return base .. method .. rest
  end
  return ("%s/%s%s"):format((url:gsub("/+$", "")), p.model, method)
end

---@param key string?
---@return table
function M.headers(key)
  local hdr = { ["Content-Type"] = "application/json", Accept = "application/json" }
  if key and key:match("^ya29%.") then
    hdr.Authorization = "Bearer " .. key
  elseif key then
    hdr["x-goog-api-key"] = key
  end
  return hdr
end

---@param kind "fim"|"chat"
local function build(kind)
  return function(p, req, key)
    -- the url may name a version (codestral-2@001), the body never does
    local body_p = vim.tbl_extend("force", {}, p, { model = (p.model or ""):gsub("@.*$", "") })
    local r = mistral[kind](body_p, req, key)
    r.url = M.endpoint(p, req.stream ~= false)
    r.headers = M.headers(key)
    return r
  end
end

M.fim = build("fim")
M.chat = build("chat")
M.parse_fim = mistral.parse_fim
M.parse_chat = mistral.parse_chat
M.delta = mistral.delta

--- Google errors: {error = {code, message, status}}, sometimes wrapped in a list.
function M.error_message(body)
  if type(body) == "table" and type(body[1]) == "table" and body[1].error then
    body = body[1]
  end
  return P.error_message(body)
end

return M
