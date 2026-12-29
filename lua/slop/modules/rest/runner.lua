--- Request resolution (variables, includes, Basic auth), curl argv building (pure) and execution through
--- core.http.curl: one curl process per request, body on stdin, --globoff, -D/-o temp files, -w '%{json}'.
---@class slop.rest.runner
local M = {}

local vars = require("slop.modules.rest.vars")

---@class slop.rest.Resolved
---@field method string
---@field url string
---@field version? string
---@field headers {[1]: string, [2]: string}[]
---@field body? string
---@field timeout integer                ms (0 = no limit)
---@field follow boolean
---@field cookie_jar? string             path (nil = no jar)
---@field insecure? boolean

---@class slop.rest.ResolveOpts
---@field ctx slop.rest.VarCtx
---@field timeout integer                default timeout (ms)
---@field follow_redirects boolean
---@field cookie_jar? string|false
---@field insecure? boolean
---@field headers? table<string, string>  default headers (added when absent)
---@field read_file? fun(path: string): string?
---@field preview? boolean  keep a partial target for display even if expansion fails

local function encode_url(url)
  return (url:gsub(" ", "%%20"))
end

--- "Basic user:pass" / "Basic user pass" -> "Basic base64(user:pass)"; anything else unchanged.
---@param value string
---@return string
function M.basic_auth(value)
  local cred = value:match("^[Bb]asic%s+(.-)%s*$")
  if not cred or cred == "" then
    return value
  end
  local user, pass = cred:match("^([^:%s]*):(.*)$")
  if not user then
    user, pass = cred:match("^(%S+)%s+(.+)$")
  end
  if not user then
    return value
  end
  return "Basic " .. vim.base64.encode(user .. ":" .. pass)
end

--- Resolve a parsed request into concrete values. Unresolved variables => nil + error naming them.
---@param req slop.rest.Request
---@param opts slop.rest.ResolveOpts
---@return slop.rest.Resolved? resolved, string? err, string[]? unresolved
function M.resolve(req, opts)
  local missing, seen, memo = {}, {}, {}
  local function exp(text)
    local out, miss = vars.expand(text, opts.ctx, memo)
    for _, m in ipairs(miss) do
      if not seen[m] then
        seen[m] = true
        missing[#missing + 1] = m
      end
    end
    return out
  end

  local url = exp(req.url)
  local headers = {}
  local has = {} ---@type table<string, string>  lower-cased name -> value
  for _, h in ipairs(req.headers or {}) do
    local name, value = exp(h[1]), exp(h[2])
    if name:lower() == "authorization" then
      value = M.basic_auth(value)
    end
    headers[#headers + 1] = { name, value }
    has[name:lower()] = value
  end
  local defaults = vim.tbl_keys(opts.headers or {})
  table.sort(defaults)
  for _, name in ipairs(defaults) do
    if not has[name:lower()] then
      headers[#headers + 1] = { name, exp(opts.headers[name]) }
      has[name:lower()] = headers[#headers][2]
    end
  end

  local body
  if req.body then
    local base = req.file and vim.fs.dirname(req.file) or vim.fn.getcwd()
    local multipart = (has["content-type"] or ""):lower():match("^%s*multipart/") ~= nil
    local parts = {}
    for _, line in ipairs(vim.split(req.body, "\n", { plain = true })) do
      local inc = line:match("^<%s+(%S.-)%s*$")
      if inc then
        local path = inc:sub(1, 1) == "/" and inc
          or vim.fs.normalize(vim.fs.joinpath(base, inc), { expand_env = false })
        local read = opts.read_file or require("slop.core.project").read_file
        local text = read(path)
        if not text then
          return nil, "body include not found: " .. inc
        end
        -- (a multipart part is the file byte for byte: a binary file may end with a newline byte of its own)
        parts[#parts + 1] = multipart and text or (text:gsub("\r?\n$", ""))
      else
        parts[#parts + 1] = exp(line)
      end
    end
    if multipart then
      -- boundaries and part headers end with CRLF (RFC 2046), whatever the line endings of the .http file:
      -- most servers reject a multipart body with bare LF
      body = table.concat(parts, "\r\n") .. "\r\n"
    else
      body = table.concat(parts, "\n")
    end
    -- curl labels every --data body application/x-www-form-urlencoded: a JSON body is no form data (it only has
    -- to start like JSON: one with a syntax error is still meant as JSON)
    local json = body:match('^%s*{%s*["}]') or body:match('^%s*%[%s*[%[{"%d%-tfn%]]')
    if json and not has["content-type"] then
      headers[#headers + 1] = { "Content-Type", "application/json" }
    end
  end

  if #missing > 0 and not opts.preview then
    return nil, vars.unresolved_message(missing), missing
  end
  local meta = req.meta or {}
  local jar = opts.cookie_jar
  if meta.no_cookie_jar or has.cookie then
    jar = nil
  end
  local resolved = {
    method = req.method,
    url = encode_url(url),
    version = req.version,
    headers = headers,
    body = body,
    timeout = meta.timeout or opts.timeout,
    follow = opts.follow_redirects and not meta.no_redirect,
    cookie_jar = jar or nil,
    insecure = opts.insecure,
  }
  if #missing > 0 then
    return resolved, vars.unresolved_message(missing), missing
  end
  return resolved
end

local follow_flag ---@type string?

--- Redirect flag for requests with a custom method (-X): "--follow" when the installed curl has it (8.16+: the
--- method becomes GET on 301/302/303 like in a browser, and is kept on 307/308), else "-L" (curl then keeps the
--- method on every hop).
---@return string
function M.follow_flag()
  if not follow_flag then
    local ok, out = pcall(vim.fn.system, { "curl", "--version" })
    local major, minor = (ok and type(out) == "string" and out or ""):match("^curl (%d+)%.(%d+)")
    follow_flag = major and tonumber(major) * 1000 + tonumber(minor) >= 8016 and "--follow" or "-L"
  end
  return follow_flag
end

--- Pure: curl argv (without "curl") and stdin for a resolved request.
---@param r slop.rest.Resolved
---@param files {headers: string, body: string}  temp files for -D / -o
---@param opts? {follow?: string, jar?: string}  follow: redirect flag for custom methods (see follow_flag();
---  default "-L"); jar: the -b/-c argument when it is not r.cookie_jar itself (see execute())
---@return string[] args, string? stdin
function M.build_args(r, files, opts)
  local args = { "-sS", "--globoff" }
  -- -X fixes the method of EVERY hop: with -L a POST answered by 301/302/303 would be re-sent as a body-less
  -- POST. A GET without body and a POST with one are what curl sends by itself (switching to GET like a browser).
  local inferred = (r.method == "GET" and r.body == nil) or (r.method == "POST" and r.body ~= nil)
  local custom = r.method ~= "HEAD" and not inferred
  if r.method == "HEAD" then
    args[#args + 1] = "--head"
  elseif custom then
    vim.list_extend(args, { "-X", r.method })
  end
  local has_cookie, compressed, has_length = false, false, false
  for _, h in ipairs(r.headers) do
    local name = h[1]:lower()
    if name == "cookie" then
      has_cookie = true
    elseif name == "accept-encoding" then
      compressed = true
    elseif name == "content-length" then
      has_length = true
    end
    vim.list_extend(args, { "-H", h[2] == "" and (h[1] .. ";") or (h[1] .. ": " .. h[2]) })
  end
  if r.body == nil and not has_length and (r.method == "POST" or r.method == "PUT" or r.method == "PATCH") then
    -- without data curl sends no Content-Length at all: servers answer 411 Length Required
    vim.list_extend(args, { "-H", "Content-Length: 0" })
  end
  if compressed then
    -- the server may now answer gzip/br/...: let curl decode the body (the request's own header is kept)
    args[#args + 1] = "--compressed"
  end
  local stdin
  if r.body ~= nil and r.method ~= "HEAD" then
    vim.list_extend(args, { "--data-binary", "@-" })
    stdin = r.body
  end
  if r.follow then
    vim.list_extend(args, { custom and opts and opts.follow or "-L", "--max-redirs", "10" })
  end
  if r.timeout and r.timeout > 0 then
    -- %g drops milliseconds past 999 seconds and can switch to exponent notation.
    local ms = r.timeout
    local seconds = ms % 1 == 0 and ("%d.%03d"):format(math.floor(ms / 1000), ms % 1000):gsub("%.?0+$", "")
      or ("%g"):format(ms / 1000) -- fractional milliseconds from the Lua config
    vim.list_extend(args, { "--max-time", seconds })
  end
  local jar = opts and opts.jar or r.cookie_jar
  if jar and not has_cookie then
    -- curl takes a -b argument with "=" in it as cookie DATA ("name=value"), not as a file: it would be sent
    if not jar:find("=", 1, true) then
      vim.list_extend(args, { "-b", jar })
    end
    vim.list_extend(args, { "-c", jar })
  end
  if r.insecure then
    args[#args + 1] = "-k"
  end
  local v = r.version and r.version:match("^HTTP/(.+)$")
  if v == "1.1" or v == "1.0" then
    args[#args + 1] = "--http" .. v
  elseif v == "2" or v == "2.0" then
    args[#args + 1] = "--http2"
  elseif v == "3" then
    args[#args + 1] = "--http3"
  end
  vim.list_extend(args, { "-D", files.headers, "-o", files.body, "-w", "%{json}" })
  -- core.http.curl() passes the URL to curl through a private file, never on its argv (query strings and
  -- user:password@ carry secrets)
  vim.list_extend(args, { "--url", r.url })
  return args, stdin
end

--- The final hop of a `curl -D` dump -> status, reason, version, headers.
--- Record cookie changes from *every* hop separately; only final headers belong in the response.
---@param text string
---@param cookies? table<string, table>  name -> hash and status of the hop that set the cookie
---@return integer status, string? reason, string? version, {[1]: string, [2]: string}[] headers
function M.parse_headers(text, cookies)
  local blocks, cur = {}, nil
  for line in ((text or ""):gsub("\r", "") .. "\n"):gmatch("(.-)\n") do
    if line:match("^HTTP/") then
      cur = { status = line, headers = {} }
      blocks[#blocks + 1] = cur
    elseif cur and line ~= "" then
      local n, v = line:match("^([^:]+):%s*(.-)%s*$")
      if n then
        cur.headers[#cur.headers + 1] = { n, v }
        if cookies and n:lower() == "set-cookie" then
          local name, value = v:match("^([^=;%s]+)%s*=%s*([^;]*)")
          if name then
            cookies[name] = {
              digest = vim.fn.sha256(vim.trim(value)),
              status = tonumber(cur.status:match("^HTTP/%S+%s+(%d+)")),
            }
          end
        end
      end
    end
  end
  local last = blocks[#blocks]
  if not last then
    return 0, nil, nil, {}
  end
  local version, code, reason = last.status:match("^HTTP/(%S+)%s+(%d+)%s*(.-)%s*$")
  return tonumber(code) or 0, reason ~= "" and reason or nil, version, last.headers
end

M.REASONS = {
  [200] = "OK",
  [201] = "Created",
  [202] = "Accepted",
  [204] = "No Content",
  [301] = "Moved Permanently",
  [302] = "Found",
  [304] = "Not Modified",
  [400] = "Bad Request",
  [401] = "Unauthorized",
  [403] = "Forbidden",
  [404] = "Not Found",
  [405] = "Method Not Allowed",
  [409] = "Conflict",
  [422] = "Unprocessable Entity",
  [429] = "Too Many Requests",
  [500] = "Internal Server Error",
  [502] = "Bad Gateway",
  [503] = "Service Unavailable",
  [504] = "Gateway Timeout",
}

---@class slop.rest.RunError
---@field message string
---@field code? integer                  curl exit code
---@field kind "curl"|"cancelled"|"spawn"

---@class slop.rest.RunHandle
---@field cancel fun(self: slop.rest.RunHandle)
---@field is_active fun(self: slop.rest.RunHandle): boolean

--- Execute a resolved request. on_done(res, err) exactly once on the main loop (not called after cancel()).
--- `err` means the request failed (curl exited with an error). `res` is then what arrived before the failure, if
--- anything of the request's own response did (the 302 of a redirect to a dead host, a body cut off half-way): it
--- is there to be looked at, it is no successful response.
---@param r slop.rest.Resolved
---@param on_done fun(res: slop.rest.Response?, err: slop.rest.RunError?, cookies?: table<string,table>)
---@return slop.rest.RunHandle
function M.execute(r, on_done)
  local base = vim.fn.tempname()
  local files = { headers = base .. ".h", body = base .. ".b" }
  local jar, cwd = r.cookie_jar, nil
  for _, h in ipairs(r.headers) do
    if h[1]:lower() == "cookie" then
      jar = nil
      break
    end
  end
  if jar and jar:find("=", 1, true) then
    -- (see build_args(): "=" makes a -b argument cookie data) the jar is named relative to its own directory
    cwd, jar = vim.fs.dirname(jar), vim.fs.basename(jar)
  end
  local args, stdin = M.build_args(r, files, { follow = M.follow_flag(), jar = jar })
  local project = require("slop.core.project")
  local done = false
  local function cleanup()
    os.remove(files.headers)
    os.remove(files.body)
  end
  local started = vim.uv.hrtime()
  local limit = r.timeout or 30000
  local handle = require("slop.core.http").curl(args, {
    stdin = stdin,
    cwd = cwd,
    -- backstop in case curl hangs past --max-time; `# @timeout 0` means no limit at all
    timeout = limit > 0 and limit + 5000 or nil,
    on_exit = function(code, stdout, stderr, signal)
      if done then
        return
      end
      done = true
      local jar_stat = jar and vim.uv.fs_lstat(r.cookie_jar)
      if jar_stat and jar_stat.type == "file" then
        -- curl writes the jar with the umask (usually 0644): session cookies stay private (never through a
        -- symbolic link: chmod follows it)
        vim.uv.fs_chmod(r.cookie_jar, 384)
      end
      local ok_meta, meta = pcall(vim.json.decode, stdout or "", { luanil = { object = true, array = true } })
      meta = ok_meta and type(meta) == "table" and meta or {}
      local hdr = project.read_file(files.headers) or ""
      -- a HEAD response has no body: what `curl --head` writes to the -o file is the header dump again
      local body = r.method ~= "HEAD" and project.read_file(files.body) or ""
      cleanup()
      if (signal or 0) ~= 0 and code ~= 124 then
        -- killed by a signal that is not our backstop timeout (OOM killer, pkill): luv reports code 0 for it, and
        -- whatever curl wrote until then must not pass as a response ("✓ 0", a satisfied dependency)
        local msg = ("curl was killed by signal %d"):format(signal)
        return on_done(nil, { kind = "curl", message = msg, code = code })
      end
      local cookies = jar and {} or nil
      local status, reason, version, headers = M.parse_headers(hdr, cookies)
      local failure ---@type slop.rest.RunError?
      if code ~= 0 then
        -- a status line in the dump does not make a failed transfer a response ("✓ 302 Found" for a redirect
        -- to a dead host, a satisfied dependency with half a body)
        local msg = type(meta.errormsg) == "string" and meta.errormsg or vim.trim(stderr or "")
        if msg == "" then
          msg = "curl exited with code " .. tostring(code)
        end
        failure = { kind = code == -1 and "spawn" or "curl", message = msg, code = code }
        -- nothing of the request's own response: no status line at all, or only a proxy's answer to CONNECT
        -- (curl's response_code stays 0: TLS failed inside the tunnel)
        if status == 0 or tonumber(meta.response_code) == 0 then
          return on_done(nil, failure)
        end
      end
      status = tonumber(meta.response_code) or status
      local ctype = meta.content_type
      if not ctype or ctype == vim.NIL then
        for _, h in ipairs(headers) do
          if h[1]:lower() == "content-type" then
            ctype = h[2]
          end
        end
      end
      on_done({
        status = status,
        reason = reason or M.REASONS[status],
        version = version,
        headers = headers,
        body = body,
        meta = meta,
        time_ms = tonumber(meta.time_total) and tonumber(meta.time_total) * 1000 or (vim.uv.hrtime() - started) / 1e6,
        size = tonumber(meta.size_download) or #body,
        content_type = type(ctype) == "string" and ctype or nil,
        url = type(meta.url_effective) == "string" and meta.url_effective or r.url,
      }, failure, cookies)
    end,
  })
  return {
    cancel = function()
      if not done then
        done = true
        handle:cancel()
        cleanup()
      end
    end,
    is_active = function()
      return not done
    end,
  }
end

return M
