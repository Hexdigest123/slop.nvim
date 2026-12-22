--- Google Gemini dialect (generativelanguage v1beta: :generateContent / :streamGenerateContent?alt=sse,
--- x-goog-api-key, systemInstruction, contents with roles user/model). OWNER: complete.
local P = require("slop.services.ai.providers")

---@type slop.ai.Adapter
local M = {}

M.base_url = "https://generativelanguage.googleapis.com/v1beta/models"

--- Full endpoint for a provider: url may be the models base (model + method appended) or a full method url. The
--- method of a full url follows the request: a streamed request needs :streamGenerateContent?alt=sse (SSE), any
--- other one :generateContent (one JSON object); either answer to the other request would read as empty.
---@param p slop.ai.ProviderConfig
---@param stream boolean
---@return string
function M.endpoint(p, stream)
  local url = (p.url and p.url ~= "") and p.url or M.base_url
  for _, method in ipairs({ ":streamGenerateContent", ":generateContent" }) do
    local base, rest = url:match("^(.-)" .. method .. "(.*)$")
    if base then
      if rest ~= "" and rest:sub(1, 1) ~= "?" then
        return url -- more path after the method: no API url, used as it is
      end
      local params = stream and { "alt=sse" } or {}
      for kv in rest:sub(2):gmatch("[^&]+") do
        if not kv:match("^alt=") then
          params[#params + 1] = kv
        end
      end
      return base
        .. (stream and ":streamGenerateContent" or ":generateContent")
        .. (#params > 0 and ("?" .. table.concat(params, "&")) or "")
    end
  end
  -- the models base: its own query (`?key=...`) stays the query of the method url
  local base, query = url:match("^([^?#]*)%??([^#]*)")
  local params = stream and { "alt=sse" } or {}
  for kv in query:gmatch("[^&]+") do
    if not kv:match("^alt=") then
      params[#params + 1] = kv
    end
  end
  return ("%s/%s:%s%s"):format(
    (base:gsub("/+$", "")),
    p.model,
    stream and "streamGenerateContent" or "generateContent",
    #params > 0 and ("?" .. table.concat(params, "&")) or ""
  )
end

function M.chat(p, req, key)
  local system, rest = P.split_system(req.messages, req.system)
  local contents = {}
  for _, m in ipairs(rest) do
    contents[#contents + 1] = { role = m.role == "assistant" and "model" or "user", parts = { { text = m.content } } }
  end
  local gen = {
    maxOutputTokens = req.max_tokens,
    temperature = req.temperature,
    stopSequences = req.stop and #req.stop > 0 and req.stop or nil,
  }
  local headers = { ["Content-Type"] = "application/json", Accept = "application/json" }
  if key then
    headers["x-goog-api-key"] = key
  end
  return {
    url = M.endpoint(p, req.stream ~= false),
    method = "POST",
    headers = headers,
    body = {
      systemInstruction = system and { parts = { { text = system } } } or nil,
      contents = contents,
      generationConfig = next(gen) and gen or nil,
    },
  }
end

local function text_of(obj)
  local c = type(obj) == "table" and obj.candidates and obj.candidates[1]
  local parts = type(c) == "table" and type(c.content) == "table" and c.content.parts or {}
  local out = {}
  for _, part in ipairs(parts) do
    if type(part) == "table" and type(part.text) == "string" and not part.thought then
      out[#out + 1] = part.text
    end
  end
  return table.concat(out), c
end

function M.parse_chat(body)
  local text, c = text_of(body)
  return text, type(c) == "table" and c.finishReason or nil
end

function M.delta(ev)
  local ok, obj = pcall(vim.json.decode, ev.data, { luanil = { object = true, array = true } })
  obj = ok and obj or nil
  local emsg = P.stream_error(ev, obj)
  if emsg then
    return nil, true, emsg
  end
  if type(obj) ~= "table" then
    return nil
  end
  local text, c = text_of(obj)
  local done = type(c) == "table" and c.finishReason ~= nil and c.finishReason ~= vim.NIL or nil
  return text ~= "" and text or nil, done, nil, done and c.finishReason or nil
end

M.error_message = P.error_message

return M
