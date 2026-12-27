--- AI for rest: `gen` (requests from a description, the route handler under the cursor or an OpenAPI file) and
--- `fix` (repair a failed request from its block, status, headers and body). Every text passes
--- core.secrets plus header/JSON masking; env and .env VALUES are never sent (names only).
--- Output is previewed with core.ui.diff in the target .http buffer; `fix` first puts the values back that were
--- masked in the block it sent (M.restore()).
---@class slop.rest.ai
local M = {}

local api = vim.api
local jobs, inputs = {}, {}
local reviews = setmetatable({}, { __mode = "k" })
local lifetime = 0

local function log()
  return require("slop.core.log").scope("rest")
end
local function cfg()
  return require("slop.config").get("rest")
end

local function enabled()
  local reason
  if not require("slop.config").ai_enabled() or not require("slop.config").enabled("rest") then
    reason = "AI is disabled in your slop configuration"
  else
    local backend = require("slop.services.ai.backend")
    if backend.resolve("rest", cfg()).provider then
      return true
    end
    reason = backend.missing
  end
  log().notify(reason, vim.log.levels.WARN)
  return false, reason
end

M.MAX_CONTEXT = 60000
M.MAX_BODY = 4096

M.SYNTAX = [[
slop .http syntax (JetBrains/VS Code compatible subset):
- Requests are separated by lines starting with "###"; the text after "###" is the request title.
- "# @name camelCaseName" names a request (used for chaining). "# @depends a, b" lists requests to run first.
- "# @prompt var description" asks for {{var}}. Use "# @prompt-secret var description" for credentials.
- "# @no-redirect", "# @no-cookie-jar", "# @timeout 10s".
- File variables: "@baseUrl = http://localhost:3000" (at the top of the file), used as {{baseUrl}}.
- Request line: "METHOD url [HTTP/1.1]"; then "Header: value" lines; then a blank line; then the body.
- Dynamic values: {{$uuid}}, {{$timestamp}}, {{$isoTimestamp}}, {{$randomInt 1 100}}, {{$processEnv NAME}}.
- Chaining: {{login.response.body.$.token}} (JSONPath on the JSON body of request "login"),
  {{login.response.headers.Set-Cookie}}. Cookies are kept automatically in a cookie jar.
- NOT supported: script blocks ("> {% %}"), ">> file" redirects, GraphQL helpers.]]

M.RULES = [[
Rules:
- Output exactly one fenced ```http code block and nothing else.
- One request per endpoint and method. Each starts with "### <sentence-style title>" then "# @name <camelCase>".
- Use existing variables like {{baseUrl}} instead of literal hosts; never invent secrets, use {{variables}} for them.
- Include Content-Type for bodies and realistic example JSON.
- Use chaining ({{name.response.body.$.field}}) or the cookie jar for auth tokens.]]

-- Masking -------------------------------------------------------------------------------------------

local SENSITIVE = {
  "authorization",
  "cookie",
  "token",
  "secret",
  "password",
  "passwd",
  "passphrase",
  "passcode",
  "api[-_]?key",
  "apikey",
  "session",
  "credential",
  "jwt",
  "bearer",
  "private[-_]?key",
  "signature",
}
-- short words that are sensitive only as a whole part of a name ("X-Auth", "db_pass", "userPin"), not inside
-- longer words ("author", "passenger", "keyboard", "spinner")
local SENSITIVE_PARTS = {
  auth = true,
  pass = true,
  pwd = true,
  pw = true,
  pin = true,
  otp = true,
  totp = true,
  key = true,
  cvv = true,
  cvc = true,
}

---@param name string
---@return boolean
function M.sensitive(name)
  local n = name:lower()
  for _, p in ipairs(SENSITIVE) do
    if n:find(p) then
      return true
    end
  end
  for part in name:gsub("(%l)(%u)", "%1_%2"):lower():gmatch("[^%-_%.%s]+") do
    if SENSITIVE_PARTS[part] then
      return true
    end
  end
  return false
end

local PLACEHOLDER = "<redacted>"

--- Is a header value nothing but a {{variable}}, with at most a scheme word in front (`Bearer {{token}}`)? Such a
--- value reveals no secret. More than one word does: `Bearer abc123 {{suffix}}` holds a literal token.
---@param v string
---@return boolean
local function header_template(v)
  return v:match("^%s*{{[^}]+}}%s*$") ~= nil or v:match("^%s*%a[%w%-]*%s+{{[^}]+}}%s*$") ~= nil
end

--- Mask values of sensitive headers (template {{var}}-only values are kept: they reveal no secret).
---@param list {[1]: string, [2]: string}[]
---@return string[]
function M.mask_headers(list)
  local out = {}
  for _, h in ipairs(list or {}) do
    local v = h[2]
    if M.sensitive(h[1]) and not header_template(v) then
      v = PLACEHOLDER
    end
    out[#out + 1] = h[1] .. ": " .. v
  end
  return out
end

-- Every rule below reports SPANS of the original text, each inside one line. The spans of all rules (and of
-- core.secrets) are merged per line and every merged span becomes one placeholder. No rule ever reads what another
-- one wrote (two layers that did ate each other's closing quotes and merged lines), a line stays a line, and for
-- every placeholder the text it stands for is known: `fix` puts it back into the answer (M.restore()).

local NUMBER = "^%-?%d+%.?%d*[eE]?[%+%-]?%d*"

--- Is a value nothing but one {{variable}}? (`{{a}}secret{{b}}` is not: there is a literal in it)
---@param s string
---@return boolean
local function template(s)
  return s:match("^%s*{{[^{}]*}}%s*$") ~= nil
end

--- JSON: string and number values of sensitive keys; with `deep` also every value inside an array or object that
--- such a key holds (`"tokens": ["a", "b"]`, `"token": {"value": "x", "ttl": 60}`). Tolerant: the text need not be
--- JSON (a request block, a body with a syntax error). A string ends at its closing quote or at the end of its
--- line, whatever comes first: an unterminated one must not swallow the lines below it.
---@param text string
---@param add fun(a: integer, b: integer, quote?: boolean, closed?: boolean)  1-based [a, b) in `text`; quote: a
---  bare scalar; closed: a string whose closing quote is at `b`
---@param deep boolean
local function json_spans(text, add, deep)
  local len = #text
  --- Where the content of the string opened at `q` ends (exclusive), and whether a quote closes it there.
  ---@return integer, boolean
  local function string_end(q)
    local i = q + 1
    while i <= len do
      local p = text:find('[\\"\n]', i)
      if not p then
        break
      end
      local c = text:byte(p)
      if c == 34 then
        return p, true
      elseif c == 10 then
        return p, false
      elseif text:byte(p + 1) == 10 then -- (a backslash at the end of the line)
        return p + 1, false
      end
      i = p + 2
    end
    return len + 1, false
  end
  --- Mask every value from the bracket at `pos` to its closing one (keys stay). Returns the position after it.
  ---@return integer
  local function container(pos)
    local depth, i = 0, pos
    while i <= len do
      local p = text:find('[%[%]{}"%-%d]', i)
      if not p then
        break
      end
      local c = text:byte(p)
      if c == 123 and text:byte(p + 1) == 123 then -- {{variable}}: reveals nothing, and is no object
        local close = text:find("}}", p + 2, true)
        i = close and close + 2 or p + 2
      elseif c == 91 or c == 123 then
        depth, i = depth + 1, p + 1
      elseif c == 93 or c == 125 then
        depth, i = depth - 1, p + 1
        if depth <= 0 then
          return i
        end
      elseif c == 34 then
        local e, closed = string_end(p)
        local after = closed and e + 1 or e
        if not (closed and text:match("^%s*:", after)) and e > p + 1 and not template(text:sub(p + 1, e - 1)) then
          add(p + 1, e, false, closed)
        end
        i = after
      else
        local num = text:match(NUMBER, p)
        if num and not text:sub(p - 1, p - 1):match("[%w_.]") then
          add(p, p + #num, true)
        end
        i = p + math.max(1, #(num or ""))
      end
    end
    return len + 1
  end

  local pos = 1
  while true do
    local s, e, key = text:find('"([^"\\\n]*)"%s*:%s*', pos)
    if not s then
      break
    end
    local v = e + 1 -- where the value starts
    local c = text:byte(v)
    local sensitive = M.sensitive(key)
    pos = v
    if c == 34 then
      local ve, closed = string_end(v)
      if sensitive and ve > v + 1 and not template(text:sub(v + 1, ve - 1)) then
        add(v + 1, ve, false, closed)
      end
      pos = closed and ve + 1 or ve
    elseif sensitive and deep and (c == 91 or (c == 123 and text:byte(v + 1) ~= 123)) then
      pos = container(v)
    elseif sensitive and c and (c == 45 or (c >= 48 and c <= 57)) then
      local num = text:match(NUMBER, v)
      if num then
        add(v, v + #num, true)
        pos = v + #num
      end
    end
  end
end

--- One line: `Name: value` headers (with `data` also indented, YAML style), `@name = value` file variables,
--- `name=value` pairs (query strings, form bodies; the value may be quoted) and `<name>value</name>` elements.
---@param line string
---@param add fun(s: integer, e: integer)  0-based [s, e) in `line`
---@param data boolean
local function line_spans(line, add, data)
  local lead = line:match("^%s*#%s*") or line:match("^%s*//%s*") or line:match("^%s*")
  local hname, hval, first = require("slop.core.secrets").http_header(line, #lead + 1)
  if hname and hval ~= "" and (lead == "" or data) and M.sensitive(hname) and not header_template(hval) then
    return add(first - 1, #line)
  end
  local vname, vsep, vval = line:match("^@([%w_%-%.]+)(%s*=%s*)(.+)$")
  if vname and M.sensitive(vname) and not template(vval) then
    return add(1 + #vname + #vsep, #line)
  end
  local init = 1
  while true do
    local s, e, name, value = line:find("([%w%-_%.%[%]]+)=([^&%s;#\"',]*)", init)
    if not s then
      break
    end
    init = e + 1
    if value ~= "" then
      if M.sensitive(name) and not template(value) then
        add(e - #value, e)
      end
    else
      local q = line:sub(e + 1, e + 1)
      local close = (q == '"' or q == "'") and line:find(q, e + 2, true) or nil
      if close then
        if close > e + 2 and M.sensitive(name) and not template(line:sub(e + 2, close - 1)) then
          add(e + 1, close - 1)
        end
        init = close + 1
      end
    end
  end
  init = 1
  while true do
    local s, e, tag, inner = line:find("<([%w_:%.%-]+)[^<>]*>([^<>]+)</%1%s*>", init)
    if not s then
      break
    end
    init = e + 1
    -- (without the namespace: <wsse:Password>)
    if M.sensitive(tag:match("([^:]*)$")) and inner:match("%S") and not template(inner) then
      local gt = line:find(">", s, true) --[[@as integer]]
      add(gt, gt + #inner)
    end
  end
end

---@class slop.rest.MaskOpts
---@field src? string|integer   path or buffer the text is from, for core.secrets (see `core`)
---@field core? boolean         also what core.secrets finds: its detectors and providers (cloak); a source blocked
---                             by it is masked entirely
---@field values? string[]      masked wherever they appear (see secret_values())
---@field shallow? boolean      schemas and code (OpenAPI files, route handlers): an object or array under a
---                             sensitive name is kept, it describes the field (`"password": {"type": "string"}`,
---                             a security scheme) and holds no value of it; indented `name: value` lines too

---@class slop.rest.Masked  one masked value of a line
---@field text string    what the placeholder stands for
---@field at integer     0-based byte where its placeholder starts in the masked line
---@field quoted boolean a bare number: its placeholder is `"<redacted>"`, so that the JSON stays valid

--- Mask `lines`. Line i of the result is line i of the input.
---@param lines string[]
---@param opts? slop.rest.MaskOpts
---@return string[] masked, slop.rest.Masked[][] values  (per line, in order)
function M.mask_lines(lines, opts)
  opts = opts or {}
  local spans = {} ---@type table<integer, {[1]: integer, [2]: integer, [3]: boolean?}[]>
  local function add(row, s, e, quote)
    s, e = math.max(0, s), math.min(e, #lines[row])
    if e > s then
      spans[row] = spans[row] or {}
      table.insert(spans[row], { s, e, quote == true })
    end
  end
  local function whole(row)
    add(row, 0, #lines[row])
  end

  -- JSON runs over the whole text (a value may be on the line after its key, a container spans lines)
  local starts, offset = {}, 1
  for i, l in ipairs(lines) do
    starts[i] = offset
    offset = offset + #l + 1
  end
  local row = 1
  local closers = {} ---@type table<integer, table<integer, boolean>>  row -> 0-based column of a closing quote
  json_spans(table.concat(lines, "\n"), function(a, b, quote, closed)
    while starts[row + 1] and starts[row + 1] <= a do
      row = row + 1
    end
    add(row, a - starts[row], b - starts[row], quote)
    if closed then
      closers[row] = closers[row] or {}
      closers[row][b - starts[row]] = true
    end
  end, not opts.shallow)

  local part ---@type "headers"|"value"|nil  inside a multipart part named like a secret
  for i, l in ipairs(lines) do
    line_spans(l, function(s, e)
      add(i, s, e)
    end, not opts.shallow)
    if part == "value" and not l:match("^%-%-") then
      if not template(l) then
        whole(i)
      end
    elseif part == "headers" and l == "" then
      part = "value"
    elseif part ~= "headers" or l:match("^%-%-") then
      local name = not opts.shallow and l:match('^[Cc]ontent%-[Dd]isposition:%s*form%-data.-[; ]name="([^"]*)"')
      part = name and M.sensitive(name) and not l:find("filename=", 1, true) and "headers" or nil
    end
    for _, v in ipairs(opts.values or {}) do
      local init = 1
      while v ~= "" do
        local s, e = l:find(v, init, true)
        if not s then
          break
        end
        add(i, s - 1, e)
        init = e + 1
      end
    end
  end

  if opts.core then
    local secrets = require("slop.core.secrets")
    local blocked = opts.src ~= nil and opts.src ~= "" and secrets.is_blocked(opts.src)
    local ok, found = pcall(secrets.spans, opts.src, lines, 0)
    if blocked or not ok then -- (fail closed)
      for i in ipairs(lines) do
        whole(i)
      end
    else
      for _, sp in ipairs(found) do
        if lines[sp.row + 1] then
          add(sp.row + 1, sp.col, sp.end_col)
        end
      end
    end
  end

  local masked, values = {}, {}
  for i, l in ipairs(lines) do
    values[i] = {}
    local list = spans[i]
    if not list then
      masked[i] = l
    else
      table.sort(list, function(x, y)
        return x[1] < y[1]
      end)
      local merged = {}
      for _, sp in ipairs(list) do
        local last = merged[#merged]
        if last and sp[1] <= last[2] then
          -- (a quoted placeholder only for a span that is one number and nothing else)
          last[3] = last[3] and sp[3] and sp[1] == last[1] and sp[2] == last[2]
          last[2] = math.max(last[2], sp[2])
        else
          merged[#merged + 1] = { sp[1], sp[2], sp[3] }
        end
      end
      local parts, pos, width = {}, 0, 0
      for _, sp in ipairs(merged) do
        -- the quote that closes a masked string is no part of the secret, whatever another rule says (a cloak
        -- pattern masks through it): `"password": "<redacted>,` reads as a syntax error of the request
        if closers[i] and closers[i][sp[2] - 1] and sp[2] - 1 > sp[1] then
          sp[2] = sp[2] - 1
        end
        local before = l:sub(pos + 1, sp[1])
        local token = sp[3] and ('"' .. PLACEHOLDER .. '"') or PLACEHOLDER
        table.insert(values[i], { text = l:sub(sp[1] + 1, sp[2]), at = width + #before, quoted = sp[3] })
        parts[#parts + 1] = before
        parts[#parts + 1] = token
        width = width + #before + #token
        pos = sp[2]
      end
      parts[#parts + 1] = l:sub(pos + 1)
      masked[i] = table.concat(parts)
    end
  end
  return masked, values
end

--- Mask values of sensitive JSON fields, header lines, file variables, name=value pairs and elements in free text
--- (pure: without core.secrets).
---@param text string
---@param opts? slop.rest.MaskOpts
---@return string
function M.mask_text(text, opts)
  return table.concat((M.mask_lines(vim.split(text, "\n", { plain = true }), opts)), "\n")
end

--- core.secrets redaction + masking.
---@param text string
---@param src? string|integer path or buffer
---@param opts? slop.rest.MaskOpts
---@return string
function M.redact(text, src, opts)
  opts = vim.tbl_extend("force", opts or {}, { src = src, core = true })
  local out = M.mask_text(text, opts)
  for _, v in ipairs(opts.values or {}) do
    -- (a value of several lines, where it was echoed as it is)
    if v:find("\n", 1, true) then
      out = out:gsub(vim.pesc(v), PLACEHOLDER)
    end
  end
  return out
end

--- Name in front of a placeholder: what tells two masked values of a block apart (`"password": "<redacted>"`,
--- `api_key=<redacted>`, `Authorization: <redacted>`). Earlier placeholders of the line are no names:
--- `"tokens": ["<redacted>", "<redacted>"]` is twice "tokens".
---@param prefix string
---@return string
local function label_of(prefix)
  local p = prefix:gsub(vim.pesc(PLACEHOLDER), ""):gsub("[%s\"'=:%[%]{}(),<>/]+$", "")
  return (p:match("([%w_%-%.]+)$") or ""):lower()
end

--- Put the values back that were masked in a block before an AI saw it. `answer` is what the AI returned for
--- that block: it can only repeat the placeholders, so applying it as it is would write `<redacted>` over the
--- user's tokens and passwords. A line that comes back as it was sent becomes the original line (so it is no
--- change at all); in a changed line each placeholder gets the value that had the same name in front of it, in
--- order. A placeholder nothing matches is left as it is and counted.
---@param answer string[]
---@param original string[]              the block that was masked
---@param masked string[]                mask_lines(original)
---@param values slop.rest.Masked[][]    2nd result of that mask_lines()
---@return string[] lines, integer unresolved
function M.restore(answer, original, masked, values)
  local by_line, by_label, recs = {}, {}, {}
  for i, m in ipairs(masked) do
    recs[i] = {}
    for _, v in ipairs(values[i] or {}) do
      local label = label_of(m:sub(1, v.at))
      local rec = { text = v.text, quoted = v.quoted, used = false }
      table.insert(recs[i], rec)
      by_label[label] = by_label[label] or {}
      table.insert(by_label[label], rec)
    end
    -- (also a line that had the placeholder's text in it before it was masked: it comes back as it is)
    if m:find(PLACEHOLDER, 1, true) then
      by_line[m] = by_line[m] or { next = 1 }
      table.insert(by_line[m], i)
    end
  end
  --- The next value with that name; when the answer has the field more often than the block: the value, if all
  --- its values are the same one.
  local function take(label)
    local list = by_label[label]
    for _, rec in ipairs(list or {}) do
      if not rec.used then
        rec.used = true
        return rec
      end
    end
    for _, rec in ipairs(list or {}) do
      if rec.text ~= list[1].text then
        return nil
      end
    end
    return list and list[1] or nil
  end

  local out, unresolved = {}, 0
  for j, a in ipairs(answer) do
    local queue = by_line[a]
    if not a:find(PLACEHOLDER, 1, true) then
      out[j] = a
    elseif queue and queue.next <= #queue then
      local i = queue[queue.next]
      queue.next = queue.next + 1
      out[j] = original[i]
      for _, rec in ipairs(recs[i]) do
        rec.used = true
      end
    else
      local parts, pos = {}, 1
      while true do
        local s, e = a:find(PLACEHOLDER, pos, true)
        if not s then
          break
        end
        local rec = take(label_of(a:sub(1, s - 1)))
        if rec then
          -- (a number travelled as "<redacted>": the quotes are not the user's)
          if rec.quoted and s > pos and a:sub(s - 1, s - 1) == '"' and a:sub(e + 1, e + 1) == '"' then
            s, e = s - 1, e + 1
          end
          parts[#parts + 1] = a:sub(pos, s - 1)
          parts[#parts + 1] = rec.text
        else
          unresolved = unresolved + 1
          parts[#parts + 1] = a:sub(pos, e)
        end
        pos = e + 1
      end
      parts[#parts + 1] = a:sub(pos)
      out[j] = table.concat(parts)
    end
  end
  return out, unresolved
end

--- Values that never reach the AI, even when a response echoes them (an echo endpoint, a validation error quoting
--- the raw body, a debug page dumping the environment): every value of the http-client.private.env.json files and
--- of the nearest .env that `file` sees. Longest first. Skipped: values under 3 characters, and .env values under 6
--- characters of names that are not sensitive (`DEBUG=true`, `PORT=3000`: no secrets, and replacing every `true`
--- would garble the context).
---@param file string
---@param root string
---@return string[]
function M.secret_values(file, root)
  local env = require("slop.modules.rest.env")
  local number = require("slop.modules.rest.vars").number
  local seen, out = {}, {}
  local function add(v, min)
    v = number(v) or v -- (a number of 16+ digits: as the file has it)
    if type(v) == "number" and v == math.floor(v) then
      v = ("%d"):format(v)
    end
    if type(v) == "string" and #v >= min and not seen[v] then
      seen[v] = true
      out[#out + 1] = v
    end
  end
  for k, v in pairs((env.dotenv(file, root, cfg().env_file))) do
    add(v, M.sensitive(k) and 3 or 6)
  end
  local _, files = env.load(file, root, nil)
  for _, path in ipairs(files) do
    if vim.fs.basename(path) == env.PRIVATE then
      local data = env.decode(path)
      for _, vars in pairs(type(data) == "table" and data or {}) do
        for _, v in pairs(type(vars) == "table" and vars or {}) do
          add(v, 3)
        end
      end
    end
  end
  table.sort(out, function(a, b)
    return #a > #b
  end)
  return out
end

-- Context -------------------------------------------------------------------------------------------

--- Framework route hint from a file path (SvelteKit, Next.js).
---@param path string
---@return string?
function M.route_hint(path)
  local function clean(p)
    p = p:gsub("%([^)]*%)/?", ""):gsub("%[%.%.%.([^%]]+)%]", "{%1}"):gsub("%[([^%]]+)%]", "{%1}")
    p = p:gsub("/+$", "")
    return "/" .. p:gsub("^/+", "")
  end
  local sk = path:match("src/routes/(.-)/?%+server%.[jt]s$")
  if sk then
    return ("SvelteKit endpoint: route path %s (exported GET/POST/... functions are the methods)"):format(clean(sk))
  end
  local nx = path:match("app/(.-)/?route%.[jt]sx?$")
  if nx then
    return ("Next.js app router handler: route path %s"):format(clean(nx))
  end
  local np = path:match("pages/(api/.-)%.[jt]sx?$")
  if np then
    return ("Next.js API route: path %s"):format(clean((np:gsub("/index$", ""))))
  end
  return nil
end

---@param buf integer
---@return boolean
function M.is_openapi(buf)
  local lines = api.nvim_buf_get_lines(buf, 0, math.min(60, api.nvim_buf_line_count(buf)), false)
  for _, l in ipairs(lines) do
    if l:match('^%s*"?openapi"?%s*:') or l:match('^%s*"?swagger"?%s*:') then
      return true
    end
  end
  -- minified JSON (the whole spec on one line): `{"openapi":"3.1.0",...`
  local head = table.concat(lines, "\n"):sub(1, 4096)
  return head:match("^%s*{") ~= nil
    and (head:find('"openapi"%s*:%s*"%d') ~= nil or head:find('"swagger"%s*:%s*"%d') ~= nil)
end

--- `text` cut to `max` bytes (never inside a UTF-8 sequence) plus a marker; 2nd result: whether it was cut.
---@param text string
---@param max integer
---@return string, boolean
local function truncate(text, max)
  if #text <= max then
    return text, false
  end
  local cut = max
  while cut > 0 and text:byte(cut + 1) >= 0x80 and text:byte(cut + 1) < 0xC0 do
    cut = cut - 1
  end
  return text:sub(1, cut) .. "\n… (truncated)", true
end

--- Description of the target .http file: titles, file vars (sensitive values masked), env names.
---@param buf integer
---@param root string
---@return string
function M.target_summary(buf, root)
  local parser = require("slop.modules.rest.parser")
  local parsed = parser.parse(api.nvim_buf_get_lines(buf, 0, -1, false))
  local out = {}
  if #parsed.vars > 0 then
    out[#out + 1] = "Existing file variables:"
    for _, v in ipairs(parsed.vars) do
      out[#out + 1] = ("@%s = %s"):format(v.name, v.value)
    end
  end
  if #parsed.requests > 0 then
    out[#out + 1] = "Existing requests (do not duplicate):"
    for _, r in ipairs(parsed.requests) do
      out[#out + 1] = ("- %s%s %s"):format(r.name and ("[" .. r.name .. "] ") or "", r.method, r.url)
    end
  end
  local env = require("slop.modules.rest.env")
  local d = require("slop.modules.rest.discover").get(root, true)
  local names = env.names(d.env_files)
  if #names > 0 then
    local keys, seen = {}, {}
    for _, f in ipairs(d.env_files) do
      for envname, tbl in pairs(require("slop.core.project").read_json(f) or {}) do
        if type(tbl) == "table" and envname then
          for k in pairs(tbl) do
            if not seen[k] then
              seen[k] = true
              keys[#keys + 1] = k
            end
          end
        end
      end
    end
    table.sort(keys)
    out[#out + 1] = ("Environments: %s; env variable NAMES available: %s"):format(
      table.concat(names, ", "),
      table.concat(keys, ", ")
    )
  end
  return M.redact(table.concat(out, "\n"), buf)
end

-- Output --------------------------------------------------------------------------------------------

--- Extract the http block from a model answer (first ```http / ```rest / ``` fence, else the whole text).
---@param text string
---@return string[]
function M.extract(text)
  text = (text or ""):gsub("\r", "")
  -- Inspect the entire answer before accepting any block: a preamble or an earlier complete
  -- example can precede an unclosed fence when the provider omits its stop reason.
  local first, http, rest, fence, start, lang
  for pos, line in (text .. "\n"):gmatch("()([^\n]*)\n") do
    if fence then
      local close = line:match("^%s*(```+)%s*$")
      if close and #close >= #fence then
        local body = text:sub(start, pos - 2)
        first = first or body
        if lang == "http" then
          http = http or body
        elseif lang == "rest" then
          rest = rest or body
        end
        fence = nil
      end
    else
      fence, lang = line:match("^%s*(```+)%s*([%w_-]*)")
      if not fence then
        fence, lang = line:match("(```+)%s*(http)%s*$")
        if not fence then
          fence, lang = line:match("(```+)%s*(rest)%s*$")
        end
      end
      if fence then
        start = pos + #line + 1
      end
    end
  end
  if fence or (text:find("<slop:http>", 1, true) and not text:find("</slop:http>", 1, true)) then
    return {}
  end
  local block = http or rest or text:match("<slop:http>\n?(.-)\n?</slop:http>") or first or text
  local lines = vim.split(block, "\n", { plain = true })
  while #lines > 0 and lines[#lines]:match("^%s*$") do
    lines[#lines] = nil
  end
  while #lines > 0 and lines[1]:match("^%s*$") do
    table.remove(lines, 1)
  end
  return lines
end

-- Backend -------------------------------------------------------------------------------------------

-- A job stays live until its preview is delivered (possibly after ModeChanged). Unloading or renaming
-- a buffer ends its identity, even when Neovim later gives it the same name and buffer number.
local function start(buf, cleanup)
  local job = { cleanup = cleanup }
  jobs[job] = true
  job.watch = api.nvim_create_autocmd({ "BufUnload", "BufFilePost" }, {
    group = require("slop.core.util").augroup("rest"),
    buffer = buf,
    once = true,
    callback = function()
      job.gone = true
      job.watch = nil
      if job.drop_mark then
        job.drop_mark()
      end
    end,
  })
  return job
end

local function release(job)
  jobs[job] = nil
  if job.watch then
    pcall(api.nvim_del_autocmd, job.watch)
  end
  if job.wait then
    pcall(api.nvim_del_autocmd, job.wait)
  end
end

function M.teardown()
  lifetime = lifetime + 1
  local pending, prompts = jobs, inputs
  jobs, inputs = {}, {}
  for job in pairs(pending) do
    release(job)
    if job.handle then
      pcall(job.handle.cancel, job.handle)
    end
    if job.progress then
      pcall(job.progress.finish, job.progress, "cancel", "cancelled")
    end
    if job.cleanup then
      pcall(job.cleanup)
    end
  end
  for handle in pairs(prompts) do
    pcall(handle.close, handle)
  end
  for handle in pairs(reviews) do
    if handle:is_active() then
      handle:close()
    end
  end
  local scratch = package.loaded["slop.core.ui.scratch"]
  local buf = scratch and scratch.find("rest/ai-output")
  if buf and vim.bo[buf].buftype == "nofile" and not vim.bo[buf].modifiable then
    pcall(scratch.delete, "rest/ai-output")
  end
end

---@param system string
---@param user string
---@param root string
---@param cb fun(text: string?, err: string?, kind: string?)
---@param job? table
function M.ask(system, user, root, cb, job)
  local available, reason = enabled()
  if not available then
    return cb(nil, reason, "config")
  end
  local standalone = not job
  job = job or {}
  jobs[job] = true
  local c = cfg()
  local progress
  pcall(function()
    progress = require("slop.core.ui.spinner").progress({
      title = "slop rest",
      message = "asking AI…",
      on_cancel = function()
        local handle = job.handle
        if not jobs[job] or job.done or job.cancelling or (handle and handle.is_active and not handle:is_active()) then
          return false
        end
        if not handle then
          job.cancelling = true
          return true
        end
        -- Dispatch only. The transport's callback owns the outcome, including a race with success.
        job.cancelling = handle:cancel() ~= false
        return job.cancelling
      end,
    })
  end)
  job.progress = progress
  local function done(text, err, kind)
    if not jobs[job] or job.done then
      return
    end
    job.done, job.handle = true, nil
    if progress then
      local cancelled = kind == "cancelled"
      local status = cancelled and "cancel" or err and "failed" or "success"
      pcall(progress.finish, progress, status, cancelled and "cancelled" or err and "failed" or "done")
    end
    if standalone then
      release(job)
    end
    cb(text, err, kind)
  end
  if not jobs[job] then
    if progress then
      progress:finish("cancel", "cancelled")
    end
    return
  end
  if job.cancelling then
    return done(nil, "cancelled", "cancelled")
  end
  local ok, handle = pcall(function()
    return require("slop.services.ai.backend").request("rest", c, {
      cwd = root,
      progress_id = progress and progress.id,
      is_cancelled = function()
        return not jobs[job] or job.cancelling
      end,
      system = system,
      messages = { { role = "user", content = user } },
      max_tokens = c.ai.max_tokens,
      timeout = c.ai.timeout,
      temperature = 0.2,
      stream = false,
      on_done = function(text, e)
        if e then
          if type(e) == "table" then
            return done(nil, e.message or e.kind or "unknown error", e.kind)
          end
          return done(nil, tostring(e))
        end
        done(text)
      end,
    })
  end)
  if not ok then
    done(nil, tostring(handle))
  elseif jobs[job] and not job.done then
    job.handle = handle
  elseif not job.done and handle then
    pcall(handle.cancel, handle)
  end
end

local function stop_job(job, err, kind)
  release(job)
  job.cleanup()
  if kind == "cancelled" then
    log().notify("AI request cancelled", vim.log.levels.INFO)
  else
    log().notify("AI request failed: " .. err, vim.log.levels.ERROR)
  end
end

-- Preview -------------------------------------------------------------------------------------------

--- Target buffer for generated requests: the current http buffer, else <root>/<cfg.ai.target>.
---@param root string
---@return integer buf, boolean created  created: a new buffer for a file that does not exist (yet)
function M.target_buf(root)
  local cur = api.nvim_get_current_buf()
  if vim.bo[cur].filetype == "http" then
    return cur, false
  end
  local path = vim.fs.joinpath(root, cfg().ai.target)
  local created = vim.fn.bufexists(path) == 0 and not vim.uv.fs_stat(path)
  local buf = vim.fn.bufadd(path)
  vim.fn.bufload(buf)
  vim.bo[buf].buflisted = true
  if vim.bo[buf].filetype ~= "http" then
    vim.bo[buf].filetype = "http"
  end
  return buf, created
end

---@class slop.rest.Origin  where the user was when an AI request started
---@field win integer
---@field buf integer

---@return slop.rest.Origin
local function origin()
  return { win = api.nvim_get_current_win(), buf = api.nvim_get_current_buf() }
end

--- Run `fn` once the editor is in normal mode (at once when it is, or in terminal mode: nothing is typed into a
--- buffer there, and it may last). An answer takes seconds: the user types on meanwhile. A preview that came up
--- in insert mode changed the text under the cursor, or (in another buffer) took the rest of the typing with it.
---@param fn fun()
local function when_calm(job, fn)
  if not jobs[job] then
    return
  end
  local mode = api.nvim_get_mode().mode
  if mode == "n" or mode == "nt" or mode == "t" then
    release(job)
    return fn()
  end
  -- `once` is per pattern. Remove all three registrations before scheduling the one preview.
  local id
  id = api.nvim_create_autocmd("ModeChanged", {
    group = require("slop.core.util").augroup("rest"),
    pattern = { "*:n", "*:nt", "*:t" },
    desc = "slop: rest AI answer waiting for normal mode",
    callback = function()
      api.nvim_del_autocmd(id)
      job.wait = nil
      vim.schedule(function()
        when_calm(job, fn)
      end)
    end,
  })
  job.wait = id
end

--- A window for the preview in `buf`. The user's window only shows it when they are still where they asked from
--- (same window, same buffer); else `buf` is shown beside, and the focus stays where it is.
---@param buf integer
---@param from slop.rest.Origin
---@return integer win, boolean focused
local function show_buf(buf, from)
  local win, cur = api.nvim_get_current_win(), api.nvim_get_current_buf()
  if cur == buf then
    return win, true
  end
  local stayed = win == from.win and cur == from.buf and api.nvim_get_mode().mode == "n"
  local shown = vim.fn.bufwinid(buf)
  if shown ~= -1 then
    if stayed then
      api.nvim_set_current_win(shown)
    end
    return shown, stayed
  elseif stayed then
    api.nvim_win_set_buf(win, buf)
    return win, true
  end
  local height = math.max(3, math.floor((vim.o.lines - vim.o.cmdheight) * 0.3))
  return api.nvim_open_win(buf, false, { split = "below", win = -1, height = height }), false
end

---@param lines string[]
---@param title string
---@param why? string  default: the answer contained no valid request
local function raw_output(lines, title, why)
  local scratch = require("slop.core.ui.scratch")
  local buf = scratch.open("rest/ai-output", { layout = "split", filetype = "markdown" })
  scratch.set_lines(buf, lines)
  log().notify(
    ("%s: %s (raw output shown)"):format(title, why or "the AI answer contained no valid request"),
    vim.log.levels.WARN
  )
end

---@param buf integer
---@param range {[1]: integer, [2]: integer}
---@param lines string[]
---@param title string
---@param from slop.rest.Origin
local function preview(buf, range, lines, title, from)
  local win, focused = show_buf(buf, from)
  local ok, handle = pcall(require("slop.core.ui.diff").show, buf, range, lines, { title = title })
  if ok and handle and handle.is_active and handle:is_active() then
    reviews[handle] = true
  end
  if not ok then
    log().notify("diff preview failed: " .. tostring(handle), vim.log.levels.ERROR)
    return
  end
  pcall(api.nvim_win_set_cursor, win, { math.min(range[1] + 1, api.nvim_buf_line_count(buf)), 0 })
  if not focused then
    local name = vim.fs.basename(api.nvim_buf_get_name(buf))
    log().notify(("%s: the preview is in %s"):format(title, name), vim.log.levels.INFO)
  end
  return handle
end

-- gen -----------------------------------------------------------------------------------------------

---@class slop.rest.GenOpts
---@field mode? "desc"|"code"|"openapi"
---@field text? string                   description (desc) / extra instruction
---@field path? string                   OpenAPI file (openapi)
---@field range? {[1]: integer, [2]: integer}  1-based lines for code mode (visual / :range)

--- Build the user message for gen. Returns nil + err when the source is blocked.
---@param opts slop.rest.GenOpts
---@param src_buf integer
---@param target integer
---@param root string
---@return string? user, string? err
function M.gen_message(opts, src_buf, target, root)
  local secrets = require("slop.core.secrets")
  local project = require("slop.core.project")
  local parts = { "Project: " .. vim.fs.basename(root) }
  local instruction = M.redact(opts.text or "", nil)
  local summary = M.target_summary(target, root)
  if summary ~= "" then
    parts[#parts + 1] = summary
  end
  if opts.mode == "code" then
    if secrets.is_blocked(src_buf) then
      return nil, "this file is blocked by core.secrets; refusing to send it"
    end
    local path = api.nvim_buf_get_name(src_buf)
    local s, e
    if opts.range then
      s, e = opts.range[1] - 1, opts.range[2]
    else
      local row = api.nvim_win_get_cursor(0)[1] - 1
      local okts, scope = pcall(function()
        return require("slop.core.ts").scope(src_buf, { row, 0 }, { kinds = { "function", "method", "class" } })
      end)
      if okts and scope and scope.range then
        s, e = scope.range[1], scope.range[3] + 1
      else
        s, e = math.max(0, row - 50), math.min(api.nvim_buf_line_count(src_buf), row + 50)
      end
    end
    local lines = api.nvim_buf_get_lines(src_buf, s, e, false)
    lines = secrets.redact_lines(src_buf, lines, s)
    parts[#parts + 1] = ("Route handler code from %s (%s):"):format(
      project.relpath(path, root),
      vim.bo[src_buf].filetype
    )
    local hint = M.route_hint(path)
    if hint then
      parts[#parts + 1] = hint
    end
    -- a minified file is one huge line: the ±50 lines window alone is no size limit
    local code, cut = truncate(M.mask_text(table.concat(lines, "\n"), { shallow = true }), M.MAX_CONTEXT)
    if cut then
      log().warn("code context truncated to %d bytes", M.MAX_CONTEXT)
    end
    parts[#parts + 1] = "```" .. vim.bo[src_buf].filetype .. "\n" .. code .. "\n```"
    parts[#parts + 1] = "Generate requests for every endpoint/method this code handles."
  elseif opts.mode == "openapi" then
    local path = opts.path or api.nvim_buf_get_name(src_buf)
    if secrets.is_blocked(path) then
      return nil, "this file is blocked by core.secrets; refusing to send it"
    end
    local text
    local b = require("slop.modules.rest.discover").loaded_buf(vim.fs.normalize(path))
    if b then
      text = table.concat(api.nvim_buf_get_lines(b, 0, -1, false), "\n")
    else
      text = project.read_file(path)
    end
    if not text then
      return nil, "cannot read " .. path
    end
    local cut
    text, cut = truncate(text, M.MAX_CONTEXT)
    if cut then
      log().warn("OpenAPI file truncated to %d bytes", M.MAX_CONTEXT)
    end
    parts[#parts + 1] = ("OpenAPI specification (%s):"):format(project.relpath(path, root))
    parts[#parts + 1] = "```\n" .. M.redact(text, path, { shallow = true }) .. "\n```"
    parts[#parts + 1] = "Generate one request per operation."
  else
    parts[#parts + 1] = "Generate requests for: " .. instruction
  end
  if (opts.mode == "code" or opts.mode == "openapi") and instruction ~= "" then
    parts[#parts + 1] = "Extra instructions: " .. instruction
  end
  return table.concat(parts, "\n\n")
end

--- Generate requests (see GenOpts). Without a mode: http buffer -> description prompt, OpenAPI file -> openapi,
--- other code -> the route handler under the cursor.
---@param opts? slop.rest.GenOpts
function M.gen(opts)
  if not enabled() then
    return
  end
  opts = vim.deepcopy(opts or {})
  local src = api.nvim_get_current_buf()
  local root = require("slop.core.project").root(src)
  if not opts.mode then
    if vim.bo[src].filetype == "http" then
      opts.mode = "desc"
    elseif M.is_openapi(src) then
      opts.mode = "openapi"
    else
      opts.mode = "code"
    end
  end
  if opts.mode == "desc" and (not opts.text or opts.text == "") then
    return M.describe(function(text)
      opts.text = text
      M.gen(opts)
    end)
  end
  local target, created = M.target_buf(root)
  local target_name = api.nvim_buf_get_name(target)
  -- nothing generated: the buffer made for a missing target file goes again (unless the user started using it)
  local function discard()
    if
      created
      and api.nvim_buf_is_loaded(target)
      and api.nvim_buf_get_name(target) == target_name
      and not vim.bo[target].modified
      and vim.fn.bufwinid(target) == -1
      and api.nvim_buf_line_count(target) == 1
      and api.nvim_buf_get_lines(target, 0, 1, false)[1] == ""
    then
      pcall(api.nvim_buf_delete, target, { force = true })
    end
  end
  local user, err = M.gen_message(opts, src, target, root)
  if not user then
    discard()
    log().notify(err --[[@as string]], vim.log.levels.ERROR)
    return
  end
  local system = "You write .http request files.\n" .. M.SYNTAX .. "\n" .. M.RULES
  local from = origin()
  local job = start(target, discard)
  M.ask(system, user, root, function(text, aerr, kind)
    if aerr then
      return stop_job(job, aerr, kind)
    end
    local lines = M.extract(text or "")
    local parsed = require("slop.modules.rest.parser").parse(lines)
    -- (the windows and the target's text are looked at when the preview is made, not when the answer arrived)
    when_calm(job, function()
      if not require("slop.config").ai_enabled() then
        return discard()
      end
      if #parsed.requests == 0 then
        discard()
        return raw_output(vim.split(text or "", "\n", { plain = true }), "gen")
      end
      if job.gone or not api.nvim_buf_is_loaded(target) then
        return raw_output(lines, "gen", "the target was unloaded or renamed")
      end
      local n = api.nvim_buf_line_count(target)
      local existing = api.nvim_buf_get_lines(target, 0, -1, false)
      local empty = #existing == 1 and existing[1] == ""
      if empty then
        return preview(target, { 0, 1 }, lines, "slop rest gen", from)
      end
      local new = {}
      if existing[#existing] ~= "" then
        new[1] = ""
      end
      vim.list_extend(new, lines)
      preview(target, { n, n }, new, "slop rest gen", from)
    end)
  end, job)
end

--- Ask for a description (core.ui.input, vim.ui.input fallback).
---@param cb fun(text: string)
function M.describe(cb)
  local epoch = lifetime
  local handle
  local function submit(text)
    if handle then
      inputs[handle] = nil
    end
    if epoch == lifetime and text and vim.trim(text) ~= "" then
      cb(text)
    end
  end
  local ok = pcall(function()
    handle = require("slop.core.ui.input").open({
      title = "Describe the requests to generate",
      history = "rest.gen",
      on_submit = submit,
      on_cancel = submit,
    })
  end)
  if handle then
    inputs[handle] = true
  elseif not ok then
    vim.ui.input({ prompt = "Describe the requests: " }, submit)
  end
end

-- fix -----------------------------------------------------------------------------------------------

-- A server can echo the original request body as one JSON string: its keys are escaped, so a
-- structural field matcher cannot see them. Carry the exact masked spans into response redaction,
-- including the JSON-escaped representation of values which themselves contain quotes or backslashes.
local function echo_values(values, masked_values)
  local out, seen = {}, {}
  local function remember(value)
    if value ~= "" and not seen[value] then
      seen[value] = true
      out[#out + 1] = value
    end
  end
  local function variants(value)
    remember(value)
    -- JSON permits both "/" and "\/". A server can wrap the complete request in another string.
    local escaped = vim.json.encode(value):sub(2, -2)
    remember(escaped)
    if value:find("/", 1, true) then
      remember((value:gsub("\\/", "/")))
      remember((escaped:gsub("/", "\\/")))
    end
  end
  local function add(value)
    variants(value)
    local scheme, token = value:match("^%s*(%a+)%s+(%S+)%s*$")
    if scheme and scheme:lower() == "bearer" then
      variants(token)
    end
  end
  for _, value in ipairs(values) do
    add(value)
  end
  for _, line in ipairs(masked_values) do
    for _, span in ipairs(line) do
      if #span.text >= 3 then
        add(span.text)
      end
    end
  end
  return out
end

--- Build the user message for fix from a result entry. Pure apart from reading the block / secrets.
---@param entry table {req, res?, err?}
---@param block string[]
---@param values? string[]  replaced by the placeholder wherever they appear (see secret_values())
---@return string text, {lines: string[], values: slop.rest.Masked[][]} mask  (mask: the block as it was sent and
---  what its placeholders stand for, for M.restore())
function M.fix_message(entry, block, values)
  local req = entry.req
  -- Keep the values from the actual run too: prompts, process variables and env files since changed on disk.
  values = vim.list_extend(vim.list_slice(values or {}), entry.hide or {})
  local parts = {}
  local res = entry.res
  -- (asked for a request whose latest run went through: the AI must not be told it failed)
  local failed = entry.err ~= nil or (res ~= nil and (res.status or 0) >= 400)
  parts[#parts + 1] = (failed and "This request failed." or "This request does not do what it should.")
    .. " Return the corrected request block (same title and @name)."
  local masked, masked_values = M.mask_lines(block, { src = req.file, core = true, values = values })
  parts[#parts + 1] = "Request block:\n```http\n" .. table.concat(masked, "\n") .. "\n```"
  values = echo_values(values, masked_values)
  local opts = { values = values }
  local warns = {}
  for _, w in ipairs(req.warnings or {}) do
    warns[#warns + 1] = ("line %d: %s"):format(w.lnum, w.msg)
  end
  if #warns > 0 then
    parts[#parts + 1] = "Parser warnings:\n" .. M.redact(table.concat(warns, "\n"), nil, opts)
  end
  if entry.err then
    parts[#parts + 1] = "Error: " .. M.redact(entry.err, req.file, opts)
  end
  if res then
    parts[#parts + 1] = M.redact(("Response status: %d %s"):format(res.status or 0, res.reason or ""), nil, opts)
    parts[#parts + 1] = "Response headers:\n" .. M.redact(table.concat(M.mask_headers(res.headers), "\n"), nil, opts)
    -- masked BEFORE it is cut to MAX_BODY: a secret across the cut would leave its first half unmasked. The
    -- margin keeps the masking itself cheap for a body of megabytes: a secret that starts before the cut ends
    -- inside it.
    local margin = 1024
    for _, v in ipairs(values or {}) do
      margin = math.max(margin, #v)
    end
    local body = truncate(M.redact((res.body or ""):sub(1, M.MAX_BODY + margin), nil, opts), M.MAX_BODY)
    if body ~= "" then
      parts[#parts + 1] = "Response body:\n" .. body
    end
  end
  return table.concat(parts, "\n\n"), { lines = masked, values = masked_values }
end

--- Fix the last failed request (or the request under the cursor using its last result).
function M.fix()
  if not enabled() then
    return
  end
  local rest = require("slop.modules.rest.api")
  local from = origin()
  local last, failed = rest.results()
  local entry = failed
  if vim.bo.filetype == "http" then
    local cur = rest.request_at_cursor(0)
    if cur then
      --- Is the request of entry `e` the one under the cursor? (found again where it is now: its line when it
      --- ran says nothing once the file was edited)
      local function same(e)
        if not (e and e.req and e.req.file == cur.file) then
          return false
        end
        local now = rest.relocate(e.req, e.fp)
        return now ~= nil and now.line == cur.line
      end
      -- its latest run counts: a failure it has recovered from since is over
      entry = (same(last) and last) or (same(failed) and failed) or { req = cur, err = "(not run yet)" }
    end
  end
  if not entry or not entry.req then
    log().notify("no failed request to fix", vim.log.levels.WARN)
    return
  end
  if not entry.req.file then
    log().notify("fix needs a request saved in a file", vim.log.levels.WARN)
    return
  end
  if require("slop.core.secrets").is_blocked(entry.req.file) then
    -- the block would be sent as one <redacted> line and replaced with whatever the AI makes up
    log().notify("this file is blocked by core.secrets; refusing to send it", vim.log.levels.ERROR)
    return
  end
  -- the block where it is now in its (possibly edited) file; never the lines another request has moved to
  local req = rest.relocate(entry.req, entry.fp)
  if not req then
    local name = vim.fs.basename(entry.req.file)
    log().notify(("the request to fix is no longer in %s"):format(name), vim.log.levels.WARN)
    return
  end
  local buf = vim.fn.bufadd(req.file)
  vim.fn.bufload(buf)
  local block = api.nvim_buf_get_lines(buf, req.start - 1, req.stop, false)
  local root = require("slop.core.project").root(buf)
  local user, mask =
    M.fix_message(vim.tbl_extend("force", entry, { req = req }), block, M.secret_values(req.file, root))
  local system = "You fix .http requests.\n"
    .. M.SYNTAX
    .. "\n"
    .. M.RULES
    .. ("\n- `%s` stands for a value that is hidden from you: keep every `%s` exactly where it is."):format(
      PLACEHOLDER,
      PLACEHOLDER
    )
  -- the buffer may be edited while the AI answers: track the block instead of trusting its line numbers
  local ns = require("slop.core.util").ns("rest.fix")
  local okm, mark = pcall(api.nvim_buf_set_extmark, buf, ns, req.start - 1, 0, {
    end_row = req.stop - 1,
    end_col = #(block[#block] or ""),
    invalidate = true,
  })
  local function drop_mark()
    if okm and api.nvim_buf_is_loaded(buf) then
      api.nvim_buf_del_extmark(buf, ns, mark)
    end
    okm = false
  end
  local job = start(buf, drop_mark)
  job.drop_mark = drop_mark
  M.ask(system, user, root, function(text, aerr, kind)
    if aerr then
      return stop_job(job, aerr, kind)
    end
    -- (the block keeps being tracked until the preview is made)
    when_calm(job, function()
      local range = { req.start - 1, req.stop }
      local gone = job.gone or not okm or not api.nvim_buf_is_loaded(buf)
      if not gone then
        local pos = api.nvim_buf_get_extmark_by_id(buf, ns, mark, { details = true })
        drop_mark()
        gone = not pos[1] or pos[3].invalid == true
        if not gone then
          range = { pos[1], pos[3].end_row + 1 }
        end
      end
      if not require("slop.config").ai_enabled() then
        return
      end
      local lines = M.extract(text or "")
      if #require("slop.modules.rest.parser").parse(lines).requests == 0 then
        return raw_output(vim.split(text or "", "\n", { plain = true }), "fix")
      end
      if gone then
        local why = "the request block was deleted meanwhile"
        return raw_output(vim.split(text or "", "\n", { plain = true }), "fix", why)
      end
      if not vim.deep_equal(block, api.nvim_buf_get_lines(buf, range[1], range[2], false)) then
        return raw_output(lines, "fix", "the request changed while waiting for the answer")
      end
      -- the AI only saw placeholders for the secrets of the block: the user's values go back in
      local restored, lost = M.restore(lines, block, mask.lines, mask.values)
      if lost > 0 then
        local msg = "fix: %d `%s` of the answer could not be mapped back to a value of yours: check before accepting"
        log().notify(msg:format(lost, PLACEHOLDER), vim.log.levels.WARN)
      end
      preview(buf, range, restored, "slop rest fix", from)
    end)
  end, job)
end

return M
