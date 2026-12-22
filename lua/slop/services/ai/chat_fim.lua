--- Fill-in-the-middle through a CHAT model: builds messages that ask for the text at the cursor and parses up to
--- `n` alternatives separated by "<END>". OWNER: complete. (Original prompt text; not derived from GPL sources.)
---
--- Customise per provider: ai.providers.<name>.chat_fim = { system?, input?, few_shots?, vars? } where strings may use
--- {{lang}} {{indent}} {{n}} {{prefix}} {{suffix}} and any key of `vars` (string or fun(info): string),
--- `few_shots` is a list of {role, content} messages (or a function(info) returning one).
---@class slop.ai.chat_fim
local M = {}

M.separator = "<END>"

M.system = table.concat({
  "You are the code-completion engine of a text editor.",
  "You receive the text before the cursor and the text after the cursor of one file.",
  "Reply with exactly the text to insert at the cursor and nothing else.",
  "",
  "Rules:",
  "1. Start precisely at the cursor. Never repeat text that already exists before or after it.",
  "2. Follow the file's language, indentation, naming and style. Inside comments or strings, write prose.",
  "3. No explanations, no markdown, no code fences.",
  "4. Prefer short completions: finish the current statement or add a few lines.",
  "5. Give up to {{n}} different alternatives, separated by a line containing only " .. M.separator .. ".",
}, "\n")

M.input = table.concat({
  "{{lang}}",
  "{{indent}}",
  "<before_cursor>",
  "{{prefix}}</before_cursor>",
  "<after_cursor>{{suffix}}",
  "</after_cursor>",
  "Write the text that belongs between before_cursor and after_cursor.",
}, "\n")

M.few_shots = {
  {
    role = "user",
    content = table.concat({
      "Language: python",
      "Indentation: 4 spaces",
      "<before_cursor>",
      "def area(radius):",
      "    return math.pi * </before_cursor>",
      "<after_cursor>",
      "",
      "print(area(2))",
      "</after_cursor>",
      "Write the text that belongs between before_cursor and after_cursor.",
    }, "\n"),
  },
  { role = "assistant", content = "radius ** 2\n" .. M.separator .. "\nradius * radius" },
}

local function expand(tpl, info, vars)
  return (
    tpl:gsub("{{([%w_]+)}}", function(k)
      local v = vars and vars[k]
      if v == nil then
        v = info[k]
      end
      if type(v) == "function" then
        local ok, r = pcall(v, info)
        v = ok and r or ""
      end
      if v == nil then
        return ""
      end
      return tostring(v)
    end)
  )
end

--- Chat messages for a FIM request.
---@param p slop.ai.ProviderConfig
---@param req slop.ai.FimRequest
---@return slop.ai.ChatMessage[]
function M.messages(p, req)
  local o = type(p.chat_fim) == "table" and p.chat_fim or {}
  local info = {
    lang = req.filetype and ("Language: " .. req.filetype) or "",
    indent = req.indent or "",
    n = math.max(1, req.n or 1),
    prefix = req.prompt or "",
    suffix = req.suffix or "",
  }
  local msgs = { { role = "system", content = expand(o.system or M.system, info, o.vars) } }
  local shots = o.few_shots
  if type(shots) == "function" then
    shots = shots(info)
  end
  for _, m in ipairs(shots or M.few_shots) do
    msgs[#msgs + 1] = { role = m.role, content = m.content }
  end
  local input = o.input or M.input
  if type(input) == "function" then
    input = input(info)
  end
  msgs[#msgs + 1] = { role = "user", content = expand(input, info, o.vars) }
  return msgs
end

--- Strip a surrounding ``` fence (first fenced block wins).
---@param s string
---@return string
function M.strip_fence(s)
  local body = s:match("^%s*```[%w_+%-]*\n(.-)\n?```%s*$")
  return body or s
end

--- Drop the leading <think>…</think> block of reasoning models that inline their thinking (ollama / llama.cpp
--- without a reasoning parser). While it is still open (streaming) there is no answer yet.
---@param s string
---@return string
local function strip_think(s)
  -- only newlines after </think>: the answer itself may start with indentation
  s = s:gsub("^%s*<think>.-</think>\n*", "", 1)
  if s:match("^%s*<think>") then
    return ""
  end
  return s
end

--- `s` without the white space at its end. (Not gsub("%s+$", ""): that pattern is tried at every position of a
--- white space run, quadratic in its length; a reply with thousands of blank lines froze the editor.)
---@param s string
---@return string
local function rtrim(s)
  return s:match("^(.*%S)") or ""
end

--- Split a chat reply into candidates.
---@param text string
---@return string[]
function M.parse(text)
  local out = {}
  text = strip_think(((text or ""):gsub("\r\n", "\n")))
  local init = 1
  while init <= #text + 1 do
    local s, e = text:find(M.separator, init, true)
    -- (the white space in front of a separator, its line break included, is no part of the candidate)
    local part = rtrim(text:sub(init, (s or #text + 1) - 1))
    part = rtrim(M.strip_fence(part))
    if part ~= "" then
      out[#out + 1] = part
    end
    if not s then
      break
    end
    -- One line break terminates the <END> line. Any further break, and
    -- any leading break in the first answer, belongs at the cursor.
    init = e + (text:sub(e + 1, e + 1) == "\n" and 2 or 1)
  end
  return out
end

--- Text of the FIRST candidate within a partial streamed reply (for live ghost text).
---@param text string
---@return string
function M.first_partial(text)
  -- like parse(): a reply with CRLF line ends must not show its "\r" (alone at the end: its "\n" comes next)
  text = strip_think((text:gsub("\r\n", "\n"):gsub("\r$", "")))
  -- The transports only append to their preview. Wait out a split opening
  -- tag or leading whitespace that could still introduce a fenced block.
  local start = text:match("^%s*()")
  if start > #text or (#text - start < 6 and vim.startswith("<think>", text:sub(start))) then
    return ""
  end
  local at = text:find(M.separator, 1, true)
  local first = at and text:sub(1, at - 1) or text
  -- hide a partially streamed separator ("<EN") and the line break before a separator
  local cut
  first, cut = first:gsub("<[%u]*$", "")
  if at or cut > 0 then
    -- from the first line break of the white space at the end (linear, see rtrim)
    local body = rtrim(first)
    local nl = first:find("\n", #body + 1, true)
    first = nl and first:sub(1, nl - 1) or first
  end
  first = first:gsub("^%s*```[%w_+%-]*\n", "")
  -- an opening fence still streaming ("``", "```lu") would become the shown prefix and freeze the preview;
  -- a closing fence starting to stream is not part of the answer either
  if first:match("^%s*`+[%w_+%-]*$") then
    return ""
  end
  first = first:gsub("\n`+$", "")
  return first
end

return M
