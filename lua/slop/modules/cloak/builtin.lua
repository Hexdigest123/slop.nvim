--- Line scanners for builtin rules whose values can contain escapes or be unfinished.
--- Like patterns.match_line(), return byte ranges [col, end_col) with an empty replacement prefix.
local M = {}

local function add(out, col, last)
  if last > col then
    out[#out + 1] = { col = col, end_col = last, prefix = "" }
  end
end

local HTTP_WORDS = { "auth", "token", "key", "secret", "passw", "pwd", "cookie", "session" }

local function sensitive(name)
  name = name:lower()
  for _, word in ipairs(HTTP_WORDS) do
    if name:find(word, 1, true) then
      return true
    end
  end
  return false
end

--- Find the closing quote, or one past the line while the string is being typed. A backslash escapes exactly
--- the following byte: even runs before a quote close the string, odd ones keep it open.
local function string_end(line, open, quote)
  local pos, escaped_quote = open + 1, false
  local special = quote == "'" and "[\\']" or '[\\"]'
  while true do
    local p = line:find(special, pos)
    if not p then
      return #line + 1, escaped_quote
    elseif line:byte(p) ~= 92 then
      return p, escaped_quote
    end
    escaped_quote = escaped_quote or line:byte(p + 1) == 34
    pos = p + 2
  end
end

local function json_strings(line, out, all)
  local pos = 1
  while true do
    local _, open, key = line:find('"([^"]*)"%s*:%s*"', pos)
    if not open then
      break
    end
    local close, escaped = string_end(line, open)
    if close > open + 1 and (all or sensitive(key)) then
      -- Retain the shipped span boundaries: HTTP masks include the closing quote, env JSON only after \".
      add(out, open, all and not escaped and close - 1 or math.min(close, #line))
    end
    pos = close + 1
  end
end

function M.env_json(line)
  local out = {}
  json_strings(line, out, true)
  return out
end

--- Keep positions relative to the original bytes, including a UTF-8 BOM in files read from disk.
local function content_start(line)
  local start = line:match("^\239\187\191()") or 1
  return line:match("^%s*#+%s*()", start) or line:match("^%s*//+%s*()", start) or line:match("^%s*()", start)
end

function M.http(line)
  local out = {}
  local start = content_start(line)
  local name, _, value = require("slop.core.secrets").http_header(line, start)
  if name and sensitive(name) then
    if name:lower() == "authorization" or name:lower() == "proxy-authorization" then
      value = line:match("^%a+%s+()%S", value) or value
    end
    add(out, value - 1, #line)
    return out
  end
  name, value = line:match("^@([%w_%.%-]+)%s*=%s*()", start)
  if name and sensitive(name) then
    add(out, value - 1, #line)
    return out
  end

  -- Walk pairs in source order, including user[password]= and token[]=. The user's pattern preference
  -- must never let a later key (e.g. auth) win over an earlier one (e.g. password).
  local pos = 1
  while true do
    local _, eq, key = line:find("%f[%w_%.%-%[%]%%]([%w_%.%-%[%]%%]+)=", pos)
    if not eq then
      break
    end
    pos = eq + 1
    if sensitive(key) then
      if line:byte(pos) == 34 then
        local close = string_end(line, pos)
        add(out, pos, close - 1)
        pos = close + 1
      else
        pos = line:find('[&%s#"]', pos) or #line + 1
        add(out, eq, pos - 1)
      end
    end
  end
  json_strings(line, out, false)
  return out
end

-- Shell variables use whole name components: KEY in SOME_KEY_KEY, but neither KEYBOARD nor MONKEY.
local credentials = {
  key = true,
  keys = true,
  apikey = true,
  accesskey = true,
  privatekey = true,
  secretkey = true,
  token = true,
  tokens = true,
  secret = true,
  secrets = true,
  password = true,
  passwords = true,
  pgpassword = true,
  passphrase = true,
  passwd = true,
  pass = true,
  pwd = true,
  auth = true,
  authorization = true,
  bearer = true,
  credential = true,
  credentials = true,
  jwt = true,
  cookie = true,
  session = true,
  pat = true,
}

local function credential(name)
  if name == "PWD" or name == "SSH_AUTH_SOCK" then
    return false
  end
  for part in name:gsub("(%l)(%u)", "%1_%2"):lower():gmatch("[^_]+") do
    if credentials[part] then
      return true
    end
  end
  return false
end

local declares = { export = true, typeset = true, declare = true, readonly = true, ["local"] = true }

--- The name survives both an append assignment and an array subscript.
local function assignment(line, pos)
  local name, eq = line:match("^([%a_][%w_]*)%s*%+?=()", pos)
  if name then
    return name, eq
  end
  return line:match("^([%a_][%w_]*)%b[]%s*%+?=()", pos)
end

--- First byte after a shell word, plus the closing quote of its first quoted part, if any. Whitespace
--- and command separators only end a word outside quotes, substitutions and parenthesized arrays.
local function word_end(line, start, carry)
  local stack, close = carry and vim.list_slice(carry) or {}, nil
  local i = start
  while i <= #line do
    local c, top = line:sub(i, i), stack[#stack]
    if c == top or (top == "$'" and c == "'") then
      stack[#stack] = nil
      if not top:match("[)}]") and #stack == 0 then
        close = close or i
      end
    elseif c == "\\" and top ~= "'" then
      if i == #line or (i == #line - 1 and line:byte(i + 1) == 13) then
        -- An empty stack means an unquoted continuation. A doubled backslash was consumed as a pair.
        return #line + 1, close, stack
      end
      i = i + 1
    elseif not top and c:find("[%s;|&<>]") then
      break
    elseif top ~= "'" and top ~= "$'" then
      if c == "(" and top == ")" then
        stack[#stack + 1] = ")"
      elseif c == "#" and top == ")" and (i == 1 or line:sub(i - 1, i - 1):find("[%s(]")) then
        return #line + 1, close, stack -- a ')' in an array comment cannot close it
      elseif c == "$" and top ~= '"' and line:sub(i + 1, i + 1) == "'" then
        i = i + 1
        stack[#stack + 1] = "$'" -- ANSI-C quoting: \' belongs to the value
      elseif c == "$" and line:sub(i + 1, i + 1):find("[({]") then
        i = i + 1
        stack[#stack + 1] = line:sub(i, i) == "(" and ")" or "}"
      elseif c == "`" or (top ~= '"' and (c == '"' or c == "'")) then
        stack[#stack + 1] = c
      end
    end
    i = i + 1
  end
  return math.min(i, #line + 1), close, #stack > 0 and stack or nil
end

function M.shell(line, carry)
  local out = {}
  local pos
  local declaration = carry and carry.declaration or false
  if carry and carry.stack then
    local after, close, pending = word_end(line, 1, carry.stack)
    add(out, 0, close == after - 1 and close - 1 or after - 1)
    if pending then
      return out, { stack = pending, declaration = declaration }
    end
    pos = after
  elseif not line:find("=", 1, true) and not line:match("\\\r?$") then
    return out
  else
    pos = content_start(line)
  end
  while pos <= #line do
    if declaration and line:find("^%s*[;|&]", pos) then
      declaration = false
    end
    pos = line:match("^[%s;|&<>]*()", pos)
    if pos > #line or line:sub(pos, pos) == "#" then
      break
    end
    -- In `export "KEY=value"` the opening quote precedes the name. Deliberately leave
    -- ordinary quoted arguments such as `echo "KEY=example"` alone.
    local quote = declaration and line:match("^([\"'])", pos)
    local name, eq = assignment(line, quote and pos + 1 or pos)
    local protect = name and credential(name)
    local first = eq or pos
    if eq and not quote then
      first = line:match("^%s*()", eq)
    end
    if eq and first > eq then
      if line:sub(first, first) == "#" then
        break -- NAME= # a comment
      elseif not protect and assignment(line, first) then
        first = eq -- EMPTY= KEY=... is two assignments
      end
    end
    local array = eq and not quote and line:sub(first, first) == "("
    local stack = array and { ")" } or (eq and quote and { quote })
    local after, close, pending = word_end(line, array and first + 1 or first, stack)
    declaration = declaration or declares[line:sub(pos, after - 1)] == true
    if protect then
      local last = after - 1
      if (quote or line:sub(first, first):find("[\"']")) and (not close or close == last) then
        if not quote then
          first = first + 1
        end
        if close then
          last = last - 1
        end
      end
      add(out, first - 1, last)
      if pending then
        return out, { stack = pending, declaration = declaration }
      end
    elseif declaration and pending and #pending == 0 then
      return out, { declaration = true } -- export \ followed by a quoted assignment on the next line
    end
    pos = after
  end
  return out
end

-- A terminal \' can be a literal backslash and the closing quote (DIR='C:\x\'), or an escaped apostrophe
-- in a continued value. Protect possible continuations until a closing quote or a fresh assignment.
local maybe_closed = {}

--- Dotenv quotes only open at the beginning of a value. An apostrophe in `NAME=Pierre's app` is literal.
--- Keep the original .env rule's entire suffix, comments included, plus the body of a continued string.
function M.dotenv(line, carry)
  local out = {}
  local eq = line:find("=", 1, true)
  if eq then
    add(out, eq, #line)
  end
  if carry == maybe_closed and eq then
    local start = line:match("^%s*export%s+()") or 1
    if line:find("^%s*[%w_%.%-]+%s*=%s*[^=%s]", start) then
      carry = nil
    end
  end
  local open, quote = 0, carry == maybe_closed and "'" or carry
  if not quote and eq then
    open, quote = line:match("^%s*()([\"'])", eq + 1)
  end
  if quote then
    local close = string_end(line, open, quote)
    if carry then
      add(out, 0, close - 1)
    end
    if close > #line then
      if quote == "'" and (carry == maybe_closed or line:find("\\'%s*$") or line:find("\\'%s*#")) then
        return out, maybe_closed
      end
      return out, quote
    end
  end
  return out
end

return M
