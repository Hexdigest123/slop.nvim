--- One ACP session per chat or completion request. Edit keeps its own session for refinement.
local M = {}

--- To answer these, the agent may look around in the project. That can take long, so `timeout` is the time without
--- a sign of life.
local function inspects(req)
  return req.source == "ask" or req.source == "review"
end

local function prompt(req, fim)
  local parts = {
    "Answer in text only. Do not edit files or run commands.",
    inspects(req) and "Only inspect this project." or "Use only the supplied context. Do not use tools.",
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

local function start(route, req, fim, done, report)
  local acp = require("slop.services.ai.acp")
  local root = req.cwd or require("slop.core.project").root(req.buf)
  local client = acp.client({ agent = route.agent, config = route.acp, cwd = root })
  local blocks = { acp.text(prompt(req, fim)) }
  local session, timer, deadline, separated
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
    if kind == "timeout" and text ~= "" then
      done(text, fim and fim.parse(text) or nil, { kind = kind, message = message })
    elseif kind then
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
  local function arm_timeout()
    if active and req.timeout and req.timeout > 0 then
      timer = timer or assert(vim.uv.new_timer())
      deadline = vim.uv.now() + req.timeout
      timer:start(
        req.timeout,
        0,
        vim.schedule_wrap(function()
          if active and vim.uv.now() >= deadline then
            finish("timeout", "agent timed out")
          end
        end)
      )
    end
  end
  local function update(u)
    if not active then
      return
    end
    if inspects(req) then
      arm_timeout()
    end
    if u.sessionUpdate ~= "agent_message_chunk" then
      if u.sessionUpdate == "tool_call" or u.sessionUpdate == "tool_call_update" then
        separated = text ~= ""
      end
      return
    end
    local chunk = acp.block_text(u.content)
    if chunk == "" then
      return
    end
    if separated and not text:match("\n$") and not chunk:match("^\n") then
      text = text .. "\n\n"
    end
    separated = false
    text = text .. chunk
    if req.on_chunk and req.stream ~= false then
      local partial = fim and fim.first_partial(text) or text
      if #partial > #shown and vim.startswith(partial, shown) then
        local delta = partial:sub(#shown + 1)
        shown = partial
        req.on_chunk(delta, partial)
      end
    end
  end
  local function complete(stop, err, usage)
    report.model, report.usage = session.model, usage -- (the model can change during the turn)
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
  client:new_session({ cwd = root, is_active = handle.is_active }, function(s, err)
    if not s then
      return finish("acp", err or "could not open an agent session")
    elseif not active then
      return s:close()
    end
    session = s
    report.model = s.model
    -- Initialize and session setup have their own bounded RPC timeouts.
    arm_timeout()
    local ok, why = pcall(s.prompt, s, blocks, {
      on_update = update,
      on_done = complete,
      on_permission = function(params, respond)
        local allow = inspects(req) and { "read", "search", "think" } or {}
        respond((acp.decide(params, { allow = allow, root = root })))
      end,
    })
    if not ok then
      finish("acp", tostring(why))
    end
  end)
  return handle
end

function M.request(route, req)
  local fim = req.source == "complete" and require("slop.services.ai.chat_fim")
  return require("slop.services.ai").dispatch(fim and "fim" or "chat", req, route.label, nil, function(text, items, err)
    req.on_done(fim and items or text, err)
  end, function(done, report)
    return start(route, req, fim, done, report)
  end)
end

return M
