--- {{variable}} expansion for rest requests.
---
--- Precedence (highest first): @prompt answers > file vars > selected http-client env > nearest .env > process env.
--- Special forms: {{$dynamic ...}} and {{name.response.body.<path>}} / {{name.response.headers.<Name>}} (chaining).
--- Unresolved variables are reported (never replaced by ""), so callers can refuse to send.
---@class slop.rest.vars
local M = {}

---@class slop.rest.Response
---@field status integer
---@field reason? string
---@field headers {[1]: string, [2]: string}[]
---@field body string
---@field meta? table
---@field time_ms? number
---@field size? integer
---@field content_type? string

---@class slop.rest.VarCtx
---@field prompt? table<string, string>
---@field file? table<string, string>
---@field env? table<string, any>          decoded JSON values (numbers, booleans, tables are stringified)
---@field dotenv? table<string, string>
---@field process? boolean|fun(name: string): string?   default true (os.getenv)
---@field dynamic? table<string, fun(args: string): string?>
---@field response? fun(name: string): slop.rest.Response?
---@field private? table<string, boolean>  names of `env` that come from a private env file
---@field secrets? slop.rest.Secret[]      filled by expand(): the values taken from secret sources
---@field pending? table<string, boolean> dependencies whose responses do not exist yet
---@field evaluate? fun(expr: string): string?  dry run or replay of preflight dynamic variables
---@field used? fun(name: string, value: string)  values interpolated in a preview

---@class slop.rest.Secret   a value that must not be displayed (prompt answer, .env, private env, process env)
---@field value string
---@field name string
---@field source "prompt"|"env"|"dotenv"|"process"

local MAX_DEPTH = 10

-- Exact numbers ------------------------------------------------------------------------------------
--
-- vim.json holds every number in a double: an id above 2^53 (1234567890123456789) comes back as another number
-- (...768), or in exponent notation. Number literals of 16+ digits therefore travel through the decoder as
-- strings with a private prefix and are written back as the literal the server (or the env file) had.

local NUM = "\0#slopnum#"
local NUM_JSON = '"\\u0000#slopnum#' -- the prefix inside JSON text (decoder input, encoder output)

--- JSON text with every number literal of 16+ digits turned into a marked string. Strings are skipped.
---@param text string
---@return string text, string[] literals
local function protect(text)
  local lits = {}
  -- 16 digits with at most one "." in between have a run of 8: most texts are done here
  if not text:find("%d%d%d%d%d%d%d%d") then
    return text, lits
  end
  local out, pos, last, len = {}, 1, 1, #text
  while true do
    local i = text:find('["%-%d]', pos)
    if not i then
      break
    end
    if text:byte(i) == 34 then -- a string: on to its closing quote
      local j = i + 1
      while j <= len do
        local q = text:find('[\\"]', j)
        if not q then
          j = len + 1
        elseif text:byte(q) == 92 then
          j = q + 2
        else
          j = q + 1
          break
        end
      end
      pos = j
    else
      local mant = text:match("^%-?%d+%.?%d*", i)
      if mant then
        local lit = mant .. (text:match("^[eE][%+%-]?%d+", i + #mant) or "")
        if select(2, mant:gsub("%d", "")) >= 16 then
          lits[#lits + 1] = lit
          out[#out + 1] = text:sub(last, i - 1)
          out[#out + 1] = NUM_JSON .. lit .. '"'
          last = i + #lit
        end
        pos = i + #lit
      else
        pos = i + 1 -- a "-" that starts no number
      end
    end
  end
  if #lits == 0 then
    return text, lits
  end
  out[#out + 1] = text:sub(last)
  return table.concat(out), lits
end

--- The number literals of 16+ digits in a JSON text (what a double cannot hold exactly).
---@param text string
---@return string[]
function M.long_numbers(text)
  return select(2, protect(text))
end

--- vim.json.decode() that keeps numbers of 16+ digits exact: they are marked strings (see number()). Raises like
--- vim.json.decode().
---@param text string
---@param opts? table  vim.json.decode() options
---@return any
function M.json_decode(text, opts)
  opts = opts or {} -- (vim.json.decode() rejects an explicit nil)
  local protected, lits = protect(text)
  if #lits > 0 then
    local ok, data = pcall(vim.json.decode, protected, opts)
    if ok then
      return data
    end
  end
  -- (invalid JSON: the error must name positions of the text itself)
  return vim.json.decode(text, opts)
end

--- vim.json.encode() for data from json_decode(): the marked numbers are written back as their literals.
---@param data any
---@param opts? table  vim.json.encode() options
---@return string
function M.json_encode(data, opts)
  local s = vim.json.encode(data, opts or {})
  if s:find(NUM_JSON, 1, true) then
    s = s:gsub('"\\u0000#slopnum#([^"]*)"', "%1")
  end
  return s
end

--- The literal of a number marked by json_decode() (nil for any other value).
---@param v any
---@return string?
function M.number(v)
  if type(v) == "string" and v:sub(1, #NUM) == NUM then
    return v:sub(#NUM + 1)
  end
  return nil
end

--- Names referenced as {{name}} in `text` (trimmed, in order, duplicates kept).
---@param text string?
---@return string[]
function M.refs(text)
  local out = {}
  for inner in (text or ""):gmatch("{{(.-)}}") do
    out[#out + 1] = vim.trim(inner)
  end
  return out
end

--- Split a chaining reference "login.response.body.$.token" -> "login", "body", "$.token".
---@param ref string
---@return string? name, string? kind, string? path
function M.chain_ref(ref)
  if ref:sub(1, 1) == "$" then
    return nil -- dynamic arguments are literal, even when they contain ".response.body"
  end
  -- Match the entire component: `order.response.body_id` is an ordinary variable.
  local name, kind, path = ref:match("^(.-)%.response%.([%w_%-]+)%.?(.*)$")
  if name and name ~= "" and (kind == "body" or kind == "headers") then
    return name, kind, path
  end
  return nil
end

--- Pure JSONPath-lite: "$", ".key", "['key']", '["key"]', "[n]" (0-based) on decoded JSON (JSON null = vim.NIL:
--- found, but it has no members).
---@param data any
---@param path string
---@return any value, boolean found
function M.jsonpath(data, path)
  local p = vim.trim(path or "")
  if p:sub(1, 1) == "$" then
    p = p:sub(2)
  end
  local cur = data
  while p ~= "" do
    local key, idx, rest
    key, rest = p:match("^%.([^%.%[]+)(.*)$")
    if not key then
      key, rest = p:match("^%[['\"](.-)['\"]%](.*)$")
    end
    if not key then
      idx, rest = p:match("^%[(%d+)%](.*)$")
    end
    if (not key and not idx) or type(cur) ~= "table" then
      return nil, false
    end
    if idx then
      cur = cur[tonumber(idx) + 1]
    else
      cur = cur[key]
    end
    if cur == nil then
      return nil, false
    end
    p = rest
  end
  return cur, true
end

---@param v any
---@return string
local function stringify(v)
  if type(v) == "string" then
    return M.number(v) or v -- (a number of 16+ digits: its literal)
  elseif v == nil or v == vim.NIL then -- a found JSON null
    return "null"
  elseif type(v) == "number" then
    -- tostring() is %.14g: 100000000000001 -> "1e+14", 3.141592653589793 -> "3.1415926535898"
    if v == math.floor(v) and math.abs(v) < 2 ^ 63 then
      return ("%d"):format(v)
    end
    return vim.json.encode(v) -- shortest round-trip form
  elseif type(v) == "table" then
    return M.json_encode(v)
  end
  return tostring(v)
end

M.stringify = stringify

--- Value of a chaining reference from a stored response.
---@param res slop.rest.Response
---@param kind "body"|"headers"
---@param path string
---@return string?
function M.from_response(res, kind, path)
  if kind == "headers" then
    local want = path:lower()
    for _, h in ipairs(res.headers or {}) do
      if h[1]:lower() == want then
        return h[2]
      end
    end
    return nil
  end
  if path == "" or path == "*" then
    return res.body or ""
  end
  -- nulls stay vim.NIL: {"deletedAt": null} has a deletedAt (null), and objects re-encode with their null members
  local ok, data = pcall(M.json_decode, res.body or "")
  if not ok then
    return nil
  end
  local v, found = M.jsonpath(data, path)
  if not found then
    return nil
  end
  return stringify(v)
end

--- RFC 4122 v4 uuid.
---@return string
function M.uuid()
  local t = {}
  for i = 1, 16 do
    t[i] = math.random(0, 255)
  end
  t[7] = (t[7] % 16) + 64 -- version 4
  t[9] = (t[9] % 64) + 128 -- variant 10xx
  local hex = {}
  for i = 1, 16 do
    hex[i] = ("%02x"):format(t[i])
  end
  local s = table.concat(hex)
  return ("%s-%s-%s-%s-%s"):format(s:sub(1, 8), s:sub(9, 12), s:sub(13, 16), s:sub(17, 20), s:sub(21, 32))
end

local seeded = false

--- Note a value that came from a secret source (see VarCtx.secrets): callers keep it off the screen.
---@param ctx slop.rest.VarCtx
---@param name string
---@param value any
---@param source "prompt"|"env"|"dotenv"|"process"
local function secret(ctx, name, value, source)
  if ctx.secrets and type(value) == "string" and value ~= "" then
    ctx.secrets[#ctx.secrets + 1] = { value = value, name = name, source = source }
  end
end

local function random_int(args)
  local a, b = args:match("^(%-?%d+)%s+(%-?%d+)$")
  a, b = tonumber(a) or 0, tonumber(b) or 1000
  if a > b then
    a, b = b, a
  end
  return tostring(math.random(a, b))
end

local generators = {
  uuid = M.uuid,
  ["random.uuid"] = M.uuid,
  guid = M.uuid,
  randomInt = random_int,
  ["random.integer"] = random_int,
  timestamp = function()
    return tostring(os.time())
  end,
  isoTimestamp = function()
    return os.date("!%Y-%m-%dT%H:%M:%SZ")
  end,
}

--- Read an environment value, or return a deferred generator and its arguments. Planning can
--- distinguish a missing name from an unevaluated function without calling it or seeding the RNG.
function M.dynamic_source(expr, ctx)
  local name, args = expr:match("^(%S+)%s*(.*)$")
  if not name then
    return nil
  end
  if ctx.dynamic and ctx.dynamic[name] then
    return nil, ctx.dynamic[name], args
  elseif name == "processEnv" then
    local var = vim.trim(args)
    local v = var ~= "" and os.getenv(var) or nil
    secret(ctx, var, v, "process")
    return v
  elseif name == "dotenv" then
    local var = vim.trim(args)
    local v = ctx.dotenv and ctx.dotenv[var] or nil
    secret(ctx, var, v, "dotenv")
    return v
  end
  return nil, generators[name], args
end

--- Dynamic variable value ("$uuid", "$randomInt 1 10", "$processEnv HOME", ...); nil if unknown/missing.
---@param expr string  without the leading "$"
---@param ctx slop.rest.VarCtx
---@return string?
function M.dynamic(expr, ctx)
  local value, generate, args = M.dynamic_source(expr, ctx)
  if not generate then
    return value
  end
  if not seeded then
    math.randomseed(vim.uv.hrtime() % 2147483647)
    seeded = true
  end
  local ok, v = pcall(generate, args)
  return ok and v ~= nil and tostring(v) or nil
end

---@param name string
---@param ctx slop.rest.VarCtx
---@return string? raw, boolean expand, string? source  (expand: value may itself contain {{...}}; source: set
---  when the value comes from a secret source, see slop.rest.Secret)
local function lookup(name, ctx)
  if ctx.prompt and ctx.prompt[name] ~= nil then
    return ctx.prompt[name], false, "prompt"
  end
  if ctx.file and ctx.file[name] ~= nil then
    return ctx.file[name], true, nil
  end
  if ctx.env and ctx.env[name] ~= nil then
    return stringify(ctx.env[name]), true, ctx.private and ctx.private[name] and "env" or nil
  end
  if ctx.dotenv and ctx.dotenv[name] ~= nil then
    return ctx.dotenv[name], false, "dotenv"
  end
  if ctx.process ~= false and name:match("^[%w_]+$") then
    local v
    if type(ctx.process) == "function" then
      v = ctx.process(name)
    else
      v = os.getenv(name)
    end
    if v ~= nil then
      return v, false, "process"
    end
  end
  return nil, false, nil
end

---@param text string
---@param ctx slop.rest.VarCtx
---@param stack table<string, boolean>
---@param depth integer
---@param missing string[]
---@param seen_missing table<string, boolean>
---@param memo table<string, string>
---@return string
local function expand(text, ctx, stack, depth, missing, seen_missing, memo)
  return (
    text:gsub("{{(.-)}}", function(inner)
      local ref = vim.trim(inner)
      local function miss()
        if not seen_missing[ref] then
          seen_missing[ref] = true
          missing[#missing + 1] = ref
        end
        return nil -- keep the original text
      end
      if ref:sub(1, 1) == "$" then
        local v
        if ctx.evaluate then
          v = ctx.evaluate(ref:sub(2))
        else
          v = M.dynamic(ref:sub(2), ctx)
        end
        if v == nil then
          return miss()
        end
        return v
      end
      local cname, kind, path = M.chain_ref(ref)
      if cname then
        if ctx.pending and ctx.pending[cname] then
          return "{{pending}}"
        end
        local res = ctx.response and ctx.response(cname)
        local v = res and M.from_response(res, kind --[[@as "body"|"headers"]], path or "")
        if v == nil then
          return miss()
        end
        if ctx.used then
          ctx.used(ref, v)
        end
        return v
      end
      if stack[ref] or depth >= MAX_DEPTH then
        return miss()
      end
      local raw, nested, source = lookup(ref, ctx)
      if raw == nil then
        return miss()
      end
      local value = raw
      if nested and raw:find("{{", 1, true) then
        -- one value per variable: `@id = {{$uuid}}` is the same id in the url, the headers and the body
        if memo[ref] == nil then
          stack[ref] = true
          memo[ref] = expand(raw, ctx, stack, depth + 1, missing, seen_missing, memo)
          stack[ref] = nil
        end
        value = memo[ref]
      end
      if source then
        secret(ctx, ref, value, source)
      end
      if ctx.used then
        ctx.used(ref, value)
      end
      return value
    end)
  )
end

--- Expand every {{...}} in `text`.
---@param text string?
---@param ctx slop.rest.VarCtx
---@param memo? table<string, string>  values of variables already expanded: pass the same table for every text of
---  one request, so that a variable (e.g. `@id = {{$uuid}}`) has one value in all of them
---@return string? text, string[] unresolved
function M.expand(text, ctx, memo)
  if text == nil then
    return nil, {}
  end
  local missing = {}
  local out = expand(text, ctx, {}, 0, missing, {}, memo or {})
  return out, missing
end

--- "unresolved variable(s): {{a}}, {{b}}"
---@param names string[]
---@return string
function M.unresolved_message(names)
  local parts = {}
  for i, n in ipairs(names) do
    parts[i] = "{{" .. n .. "}}"
  end
  return ("unresolved variable%s: %s"):format(#names == 1 and "" or "s", table.concat(parts, ", "))
end

local DOTENV_ESCAPES = { n = "\n", r = "\r", t = "\t", ['"'] = '"', ["\\"] = "\\" }

--- Parse a .env file: KEY=VALUE, `export`, comments, unquoted values (a " #" starts a comment), 'single quoted'
--- values (literal) and "double quoted" ones (\n \r \t \" \\ are escapes: a password with a quote in it must not
--- be cut at that quote). A quoted value may span lines (up to the next line that is an assignment); a quote that
--- is never closed is part of the value.
--- A UTF-8 BOM and CRLF line endings are accepted. Pure.
---@param text string
---@return table<string, string>
function M.parse_dotenv(text)
  local out = {}
  text = (text or ""):gsub("^\239\187\191", ""):gsub("\r\n", "\n"):gsub("\r", "\n")
  local pos, len = 1, #text
  while pos <= len do
    local eol = text:find("\n", pos, true) or (len + 1)
    local line = text:sub(pos, eol - 1)
    local next_pos = eol + 1
    -- (comment lines never match: "#" is no name character)
    local _, e, key = line:find("^%s*export%s+([%w_%.%-]+)%s*=")
    if not key then
      _, e, key = line:find("^%s*([%w_%.%-]+)%s*=")
    end
    if key then
      local first = line:find("%S", e + 1)
      local q = first and line:sub(first, first)
      local value ---@type string?
      if q == '"' or q == "'" then
        -- in the whole text: the closing quote may be on a later line
        local i, buf, closed = pos + first, {}, false
        while i <= len do
          local c = text:sub(i, i)
          if c == q then
            closed = true
            break
          elseif
            c == "\n"
            and (
              text:find("^%s*[%a_][%w_%.%-]*%s*=%s*[^=%s]", i + 1)
              or text:find("^%s*export%s+[%a_][%w_%.%-]*%s*=", i + 1)
            )
          then
            break -- the next line is an assignment: this quote was never closed (it must not swallow the file)
          elseif q == '"' and c == "\\" and i < len then
            local n = text:sub(i + 1, i + 1)
            buf[#buf + 1] = DOTENV_ESCAPES[n] or ("\\" .. n)
            i = i + 2
          else
            buf[#buf + 1] = c
            i = i + 1
          end
        end
        if closed then
          value = table.concat(buf)
          next_pos = (text:find("\n", i, true) or len) + 1 -- what follows the closing quote on its line is dropped
        end
      end
      if value == nil then
        value = vim.trim((line:sub(e + 1):gsub("%s+#.*$", "")))
      end
      out[key] = value
    end
    pos = next_pos
  end
  return out
end

return M
