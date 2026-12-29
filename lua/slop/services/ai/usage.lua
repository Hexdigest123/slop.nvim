--- Token counts in one shape, read from what a provider or an agent reports. Nothing is estimated: an answer that
--- names no tokens has no counts.
local M = {}

---@class slop.ai.Usage
---@field input? integer     tokens the model read, including those served from a cache
---@field output? integer    tokens it wrote, including its thinking
---@field cached? integer    the part of `input` that came from a cache
---@field cost? number       what the provider says the request cost
---@field currency? string   of `cost`, e.g. "USD"

---@return number?
local function num(v)
  return type(v) == "number" and v >= 0 and v < math.huge and v or nil
end

--- Sum of the counts that are there, nil when none is.
local function sum(...)
  local total
  for i = 1, select("#", ...) do
    local v = num((select(i, ...)))
    if v then
      total = (total or 0) + v
    end
  end
  return total
end

local function tbl(v)
  return type(v) == "table" and v or {}
end

---@return slop.ai.Usage?
local function usage(input, output, cached, cost, currency)
  if input or output or cost then
    return { input = input, output = output, cached = cached, cost = cost, currency = cost and currency or nil }
  end
end

--- Counts of a decoded response body or stream event, nil when it reports none.
---@param obj any
---@return slop.ai.Usage?
function M.read(obj)
  obj = tbl(obj)
  if type(obj.usageMetadata) == "table" then -- gemini
    local u = obj.usageMetadata
    return usage(
      sum(u.promptTokenCount, u.toolUsePromptTokenCount),
      sum(u.candidatesTokenCount, u.thoughtsTokenCount),
      num(u.cachedContentTokenCount)
    )
  end
  -- (anthropic's message_start carries the counts of the prompt inside its message)
  local u = type(obj.usage) == "table" and obj.usage or tbl(obj.message).usage
  if type(u) ~= "table" then
    return usage(num(obj.tokens_evaluated), num(obj.tokens_predicted)) -- llama.cpp /infill
  end
  local prompt, answer = num(u.prompt_tokens), num(u.completion_tokens)
  if prompt or answer then -- openai and compatible servers
    -- some leave the thinking out of completion_tokens, but never out of the total
    local total = num(u.total_tokens)
    if prompt and total and total >= prompt then
      answer = math.max(answer or 0, total - prompt)
    end
    return usage(
      prompt,
      answer,
      num(tbl(u.prompt_tokens_details).cached_tokens) or num(u.prompt_cache_hit_tokens),
      num(u.cost), -- openrouter, in dollars
      "USD"
    )
  end
  -- anthropic counts cached tokens beside input_tokens
  return usage(
    sum(u.input_tokens, u.cache_read_input_tokens, u.cache_creation_input_tokens),
    num(u.output_tokens),
    num(u.cache_read_input_tokens) or num(tbl(u.input_tokens_details).cached_tokens)
  )
end

--- Counts in one stream event as core.http hands it over (SSE event, decoded NDJSON object or raw text). Most events
--- have none: look before decoding them a second time (the provider's adapter decodes them for the text).
---@param chunk any
---@return slop.ai.Usage?
function M.event(chunk)
  local data = type(chunk) == "table" and chunk.data or chunk
  if type(data) ~= "string" then
    return M.read(chunk)
  end
  local reports = data:find('"usage%a*"%s*:%s*{')
    or (data:find('"tokens_evaluated"', 1, true) and data:find('"stop"%s*:%s*true'))
  if reports then
    local ok, obj = pcall(vim.json.decode, data, { luanil = { object = true, array = true } })
    return ok and M.read(obj) or nil
  end
end

--- Streams repeat their counts and only ever raise them: keep the highest of each.
---@param known slop.ai.Usage?
---@param new slop.ai.Usage?
---@return slop.ai.Usage?
function M.merge(known, new)
  if not known or not new then
    return known or new
  end
  local out = { currency = new.currency or known.currency }
  for _, key in ipairs({ "input", "output", "cached", "cost" }) do
    local a, b = known[key], new[key]
    out[key] = a and b and math.max(a, b) or a or b
  end
  return out
end

--- Counts of one ACP turn: the `usage` of the prompt result, and the cost the session went up by.
---@param result any
---@param cost? number
---@param currency? string
---@return slop.ai.Usage?
function M.acp(result, cost, currency)
  local u = tbl(tbl(result).usage)
  local input, output = num(u.inputTokens), num(u.outputTokens)
  local cache = sum(u.cachedReadTokens, u.cachedWriteTokens) or 0
  local thinking = num(u.thoughtTokens) or 0
  -- The schema counts both beside input and output. An agent that has them inside gives itself away by its total.
  local rest = num(u.totalTokens) and u.totalTokens - (input or 0) - (output or 0) or cache + thinking
  local both = rest >= cache + thinking
  if cache > 0 and (both or (rest >= cache and rest ~= thinking)) then
    input = (input or 0) + cache
  end
  if thinking > 0 and (both or rest == thinking) then
    output = (output or 0) + thinking
  end
  return usage(input, output, num(u.cachedReadTokens), num(cost), currency)
end

return M
