--- One ACP session per chat or completion request. Edit keeps its own session for refinement.
local M = {}

local function prompt(req, fim)
  local parts = {
    "Answer in text only. Do not edit files or run commands.",
    req.source == "ask" and "Only inspect this project." or "Use only the supplied context. Do not use tools.",
  }
  if req.system then
    parts[#parts + 1] = req.system
  end
  local messages = fim and fim.messages({}, req) or req.messages
  for _, msg in ipairs(messages) do
    parts[#parts + 1] = msg.role .. ":\n" .. msg.content
  end
  return table.concat(parts, "\n\n")
end

local function start(route, req, fim, done)
  local acp = require("slop.services.ai.acp")
  local root = req.cwd or require("slop.core.project").root(req.buf)
  local client = acp.client({ agent = route.agent, config = route.acp, cwd = root })
  local blocks = { acp.text(prompt(req, fim)) }
  local session, timer
  local active, text, shown = true, "", ""
  local function finish(kind, message)
    if not active then
      return
    end
    active = false
    if timer and not timer:is_closing() then
      timer:close()
    end
    if session then
      session:close()
    end
    if kind then
      done(nil, nil, { kind = kind, message = message })
    else
      done(text, fim and fim.parse(text) or nil, nil)
    end
  end
  local handle = {
    cancel = function()
      finish("cancelled", "cancelled")
    end,
    is_active = function()
      return active
    end,
  }
  local function update(u)
    if not active or u.sessionUpdate ~= "agent_message_chunk" then
      return
    end
    text = text .. acp.block_text(u.content)
    if req.on_chunk and req.stream ~= false then
      local partial = fim and fim.first_partial(text) or text
      if #partial > #shown and vim.startswith(partial, shown) then
        local delta = partial:sub(#shown + 1)
        shown = partial
        req.on_chunk(delta, partial)
      end
    end
  end
  local function complete(stop, err)
    if err then
      finish("acp", type(err) == "table" and err.message or tostring(err))
    elseif stop == "cancelled" then
      handle.cancel()
    elseif stop and stop ~= "end_turn" then
      finish("acp", "agent stopped: " .. stop)
    else
      finish()
    end
  end
  client:new_session({ cwd = root }, function(s, err)
    if not s then
      return finish("acp", err or "could not open an agent session")
    elseif not active then
      return s:close()
    end
    session = s
    local ok, why = pcall(s.prompt, s, blocks, {
      on_update = update,
      on_done = complete,
      on_permission = function(params, respond)
        local allow = req.source == "ask" and { "read", "search", "think" } or {}
        respond((acp.decide(params, { allow = allow, root = root })))
      end,
    })
    if not ok then
      finish("acp", tostring(why))
    end
  end)
  if active and req.timeout and req.timeout > 0 then
    timer = vim.defer_fn(function()
      finish("timeout", "agent timed out")
    end, req.timeout)
  end
  return handle
end

function M.request(route, req)
  local fim = req.source == "complete" and require("slop.services.ai.chat_fim")
  return require("slop.services.ai").dispatch(fim and "fim" or "chat", req, route.label, nil, function(text, items, err)
    req.on_done(fim and items or text, err)
  end, function(done)
    return start(route, req, fim, done)
  end)
end

return M
