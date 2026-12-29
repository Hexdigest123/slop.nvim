--- HTTP over curl (vim.system), shared by services.ai and the rest module.
--- OWNER: complete.
---
--- Rules: never blocks (vim.system; callbacks run on the main loop); body goes via stdin
--- (`--data-binary @-`, never argv); `--globoff`; metadata from `-w '%{json}'` (no stderr parsing of -v output);
--- optional cookie jar (`-b/-c <path>`); every request is cancellable and has a timeout.
--- Every curl run (M.curl) starts with `-q` (~/.curlrc is ignored) and gets its `-H` values (`-H @file`), its URLs
--- and the options that carry credentials (`--proxy`, `--user`, ...; `-K file`) from 0600 files in Neovim's private
--- temp dir, so API keys (headers, `?key=`, `user:password@`) never appear on argv (ps, /proc/<pid>/cmdline).
---
--- request() layout of a curl run:
---   stdout  = response body (streamed through a decoder when `stream` is set)
---   stderr  = curl's own -S error text, then "\n@@SLOP_META@@" .. %{json}   (`-w '%{stderr}...'`)
---   -D tmp  = response headers of every hop (the last hop is parsed)
---@class slop.http
local M = {}

local uv = vim.uv

local META_MARK = "@@SLOP_META@@"
local DEFAULT_TIMEOUT = 30000

---@alias slop.http.StreamMode "sse"|"ndjson"|"raw"

---@class slop.http.SseEvent
---@field event? string
---@field data string          joined `data:` lines ("[DONE]" is passed through)
---@field id? string

---@class slop.http.Request
---@field url string
---@field method? string                         default "GET" ("POST" when body is set)
---@field headers? table<string, string>|{[1]: string, [2]: string}[]  list form keeps order + duplicates
---@field query? table<string, string|number|boolean>  appended url-encoded (sorted keys)
---@field body? string|table                     table => JSON-encoded (+ Content-Type: application/json)
---@field timeout? integer                       ms, whole request (--max-time); default 30000, 0 = no limit
---@field idle_timeout? boolean                 use timeout as maximum gap between stream events
---@field connect_timeout? integer               ms
---@field stream? slop.http.StreamMode           decode stdout incrementally and call on_chunk
---@field on_chunk? fun(chunk: slop.http.SseEvent|table|string, handle: slop.http.Handle)  sse | ndjson | raw
---@field on_done fun(res: slop.http.Response?, err: slop.http.Error?)  exactly once, on the main loop
---@field follow_redirects? boolean              -L (default false)
---@field max_redirs? integer
---@field cookie_jar? string                     path; enables -b/-c (any path: see build_args for one with "=")
---@field insecure? boolean                      -k
---@field http_version? "1.1"|"2"|"3"
---@field output? string                         write body to this file instead of memory (-o)
---@field proxy? string                          --proxy (kept off argv: it may be `http://user:password@host`)
---@field env? table<string, string>             extra environment for curl
---@field extra_args? string[]                   more curl arguments (before the url); see M.curl for what is kept
---                                              off argv
---@field name? string                           label for core.log entries

---@class slop.http.Response
---@field status integer                         0 when no response (see err)
---@field headers table<string, string>          lower-cased names, last value wins
---@field header_list {[1]: string, [2]: string}[]  all headers of the final hop, in order
---@field body string                            "" when streamed (kept for HTTP errors and for an answer without
---                                              any chunk: it was no stream) or `output` set
---@field meta table                             curl -w '%{json}' (response_code, time_total, size_download, ...)
---@field duration_ms number
---@field json fun(self: slop.http.Response): any, string?  decode body

---@class slop.http.Error
---@field kind "timeout"|"cancelled"|"curl"|"http"|"spawn"|"decode"
---@field message string
---@field code? integer                          curl exit code or HTTP status
---@field response? slop.http.Response           for kind = "http" (status >= 400)

---@class slop.http.Handle
---@field id integer
---@field cancel fun(self: slop.http.Handle)      kills curl; on_done gets {kind="cancelled"}
---@field is_active fun(self: slop.http.Handle): boolean

local next_id = 0

local function log()
  return require("slop.core.log").scope("http")
end

-- Encoding -------------------------------------------------------------------------------------

--- Percent-encode a string (RFC 3986 unreserved characters are kept).
---@param s string|number|boolean
---@return string
function M.urlencode(s)
  return (tostring(s):gsub("[^%w%-%._~]", function(c)
    return ("%%%02X"):format(c:byte())
  end))
end

--- Encode a query table as "a=1&b=x%20y" (keys sorted; list values repeat the key).
---@param query table<string, any>
---@return string
function M.encode_query(query)
  local keys = vim.tbl_keys(query or {})
  table.sort(keys, function(a, b)
    return tostring(a) < tostring(b)
  end)
  local parts = {}
  for _, k in ipairs(keys) do
    local v = query[k]
    local vals = type(v) == "table" and v or { v }
    for _, x in ipairs(vals) do
      parts[#parts + 1] = M.urlencode(k) .. "=" .. M.urlencode(x)
    end
  end
  return table.concat(parts, "&")
end

--- Normalize headers to an ordered {name, value} list (dict form sorted by name).
---@param headers table?
---@return {[1]: string, [2]: string}[]
local function header_pairs(headers)
  local out = {}
  if type(headers) ~= "table" then
    return out
  end
  if vim.islist(headers) then
    for _, h in ipairs(headers) do
      out[#out + 1] = { tostring(h[1]), tostring(h[2] == nil and "" or h[2]) }
    end
  else
    local names = vim.tbl_keys(headers)
    table.sort(names)
    for _, n in ipairs(names) do
      out[#out + 1] = { tostring(n), tostring(headers[n]) }
    end
  end
  return out
end

local function has_header(pairs_, name)
  name = name:lower()
  for _, h in ipairs(pairs_) do
    if h[1]:lower() == name then
      return true
    end
  end
  return false
end

local function seconds(ms)
  local s = ms / 1000
  if s == math.floor(s) then
    return tostring(math.floor(s))
  end
  return ("%.3f"):format(s)
end

--- Pure: curl argv + stdin for a request (tests, "copy as curl"). Does not include the -D / -w / -N flags that
--- request() adds. The last two arguments are `--url <url>` (never a bare argument: a url starting with "-" would
--- be read as an option). A cookie jar whose path has "=" in it gets no `-b` here (curl would read the path as a
--- cookie, see below): request() reads such a jar through a copy.
---@param opts slop.http.Request
---@return string[] args, string? stdin
function M.build_args(opts)
  assert(type(opts) == "table" and type(opts.url) == "string", "slop: http request needs opts.url")
  local args = { "-sS", "--globoff" }
  local body = opts.body
  local hdrs = header_pairs(opts.headers)
  if type(body) == "table" then
    body = vim.json.encode(body)
    if not has_header(hdrs, "content-type") then
      table.insert(hdrs, { "Content-Type", "application/json" })
    end
  end
  local method = (opts.method or (body and "POST" or "GET")):upper()
  if method == "HEAD" then
    args[#args + 1] = "--head"
  else
    vim.list_extend(args, { "-X", method })
  end
  for _, h in ipairs(hdrs) do
    -- "Name;" sends an empty header, "Name:" would remove it
    args[#args + 1] = "-H"
    args[#args + 1] = h[2] == "" and (h[1] .. ";") or (h[1] .. ": " .. h[2])
  end
  if body then
    vim.list_extend(args, { "--data-binary", "@-" })
  end
  if opts.follow_redirects then
    args[#args + 1] = "-L"
    if opts.max_redirs then
      vim.list_extend(args, { "--max-redirs", tostring(opts.max_redirs) })
    end
  end
  local timeout = opts.timeout or DEFAULT_TIMEOUT
  if timeout > 0 then -- (0 = no limit)
    vim.list_extend(args, { "--max-time", seconds(timeout) })
  end
  if opts.connect_timeout then
    vim.list_extend(args, { "--connect-timeout", seconds(opts.connect_timeout) })
  end
  if opts.cookie_jar then
    -- curl takes a -b argument with "=" in it as cookie DATA ("name=value"), not as a file: the jar's path
    -- would go out as a Cookie header, and its cookies never. (-c is always a file name.)
    if not opts.cookie_jar:find("=", 1, true) then
      vim.list_extend(args, { "-b", opts.cookie_jar })
    end
    vim.list_extend(args, { "-c", opts.cookie_jar })
  end
  if opts.insecure then
    args[#args + 1] = "-k"
  end
  if opts.http_version then
    local flag = ({ ["1.0"] = "--http1.0", ["1.1"] = "--http1.1", ["2"] = "--http2", ["3"] = "--http3" })[tostring(
      opts.http_version
    )]
    if flag then
      args[#args + 1] = flag
    end
  end
  if opts.proxy then
    vim.list_extend(args, { "--proxy", opts.proxy })
  end
  if opts.output then
    vim.list_extend(args, { "-o", opts.output })
  end
  vim.list_extend(args, opts.extra_args or {})
  local url = opts.url
  if opts.query and next(opts.query) then
    local q = M.encode_query(opts.query)
    if q ~= "" then
      url = url .. (url:find("?", 1, true) and "&" or "?") .. q
    end
  end
  vim.list_extend(args, { "--url", url })
  return args, body
end

-- Header parsing -------------------------------------------------------------------------------

--- Parse a `curl -D` dump; returns the headers of the LAST hop.
---@param text string
---@return {[1]: string, [2]: string}[] header_list, table<string, string> headers, integer? status
function M.parse_headers(text)
  local list, map, status = {}, {}, nil
  for line in ((text or "") .. "\n"):gmatch("([^\n]*)\n") do
    line = line:gsub("\r$", "")
    local code = line:match("^HTTP/[%d%.]+%s+(%d+)")
    if code then
      list, map, status = {}, {}, tonumber(code)
    else
      local name, value = line:match("^([^:%s][^:]*):%s*(.-)%s*$")
      if name then
        list[#list + 1] = { name, value }
        map[name:lower()] = value
      end
    end
  end
  return list, map, status
end

-- Decoders -------------------------------------------------------------------------------------

--- Incremental SSE decoder. feed(data) for each stdout piece, feed(nil) at end of stream (flushes a final event
--- that was not terminated by a blank line).
---@param on_event fun(ev: slop.http.SseEvent)
---@return fun(data: string?)
function M.sse_decoder(on_event)
  local buf = ""
  local first, skip_lf = true, false
  local ev = { data = {} }
  local function dispatch()
    if #ev.data > 0 then
      on_event({ event = ev.event, data = table.concat(ev.data, "\n"), id = ev.id })
    end
    ev = { data = {} }
  end
  local function line(l)
    if first then
      first = false
      l = l:gsub("^\239\187\191", "") -- optional UTF-8 BOM, possibly split across chunks
    end
    if l == "" then
      dispatch()
      return
    end
    if l:sub(1, 1) == ":" then
      return
    end
    local field, value = l:match("^([^:]*):? ?(.*)$") -- only a single ASCII space is optional
    if field == "data" then
      ev.data[#ev.data + 1] = value
    elseif field == "event" then
      ev.event = value
    elseif field == "id" then
      ev.id = value
    end
  end
  return function(data)
    if data == nil then
      if buf ~= "" then
        line(buf)
        buf = ""
      end
      dispatch()
      return
    end
    -- CR, LF and CRLF are all line endings. Dispatch on CR immediately, even
    -- when the optional LF arrives in a later chunk (or never arrives).
    if data == "" then
      return
    end
    local pos = skip_lf and data:byte(1) == 10 and 2 or 1
    skip_lf = false
    while true do
      local nl = data:find("[\r\n]", pos)
      if not nl then
        buf = buf .. data:sub(pos)
        break
      end
      line(buf .. data:sub(pos, nl - 1))
      buf = ""
      pos = nl + 1
      if data:byte(nl) == 13 then
        skip_lf = nl == #data
        if data:byte(pos) == 10 then
          pos = pos + 1
        end
      end
    end
  end
end

--- Incremental NDJSON decoder (one JSON value per line; blank lines ignored).
---@param on_obj fun(obj: any)
---@param on_error? fun(line: string, err: string)
---@return fun(data: string?)
function M.ndjson_decoder(on_obj, on_error)
  local buf = ""
  local function line(l)
    l = l:gsub("\r$", "")
    if l:match("^%s*$") then
      return
    end
    local ok, obj = pcall(vim.json.decode, l, { luanil = { object = true, array = true } })
    if ok then
      on_obj(obj)
    elseif on_error then
      on_error(l, tostring(obj))
    end
  end
  return function(data)
    if data == nil then
      if buf ~= "" then
        line(buf)
        buf = ""
      end
      return
    end
    buf = buf .. data
    while true do
      local nl = buf:find("\n", 1, true)
      if not nl then
        break
      end
      local l = buf:sub(1, nl - 1)
      buf = buf:sub(nl + 1)
      line(l)
    end
  end
end

-- Low-level runner -----------------------------------------------------------------------------

---@class slop.http.CurlOpts
---@field stdin? string
---@field timeout? integer                      ms; process is killed after it (backstop)
---@field env? table<string, string>
---@field cwd? string
---@field on_stdout? fun(data: string)          main loop, in order; stdout is then not accumulated
---@field on_exit fun(code: integer, stdout: string, stderr: string, signal: integer)  main loop; not called after cancel()
---@field on_cancel? fun()                      main loop, right after cancel()

-- curl options that take a value (`curl --help all`, curl 8.23): the value must not be mistaken for an option
-- when looking for `-H`, nor for a URL
local SHORT_VALUE = "XHdFbcoDwuUAeTKxmErzYyQPtC"
local LONG_VALUE_NAMES = [[
  request header data data-binary data-raw data-ascii data-urlencode json form form-string cookie
  cookie-jar output dump-header write-out url user proxy-user user-agent referer upload-file config proxy
  max-time connect-timeout max-redirs cacert capath cert cert-type key key-type pass resolve connect-to
  interface limit-rate retry retry-delay retry-max-time oauth2-bearer unix-socket abstract-unix-socket
  proxy-header aws-sigv4 range time-cond variable url-query expect100-timeout keepalive-time local-port
  dns-servers ciphers tls-max stderr trace trace-ascii netrc-file speed-limit speed-time quote hsts
  alt-svc etag-save etag-compare preproxy proxy-cacert noproxy max-filesize output-dir request-target
  continue-at telnet-option ftp-port socks5 socks5-hostname
  create-file-mode crlfile curves delegation dns-interface dns-ipv4-addr dns-ipv6-addr doh-url ech egd-file
  engine ftp-account ftp-alternative-to-user ftp-method ftp-ssl-ccc-mode happy-eyeballs-timeout-ms
  haproxy-clientip hostpubmd5 hostpubsha256 ipfs-gateway ip-tos keepalive-cnt knownhosts krb libcurl
  login-options mail-auth mail-from mail-rcpt parallel-max parallel-max-host pinnedpubkey proto proto-default
  proto-redir proxy1.0 proxy-capath proxy-cert proxy-cert-type proxy-ciphers proxy-crlfile proxy-key
  proxy-key-type proxy-pass proxy-pinnedpubkey proxy-service-name proxy-tls13-ciphers proxy-tlsauthtype
  proxy-tlspassword proxy-tlsuser pubkey random-file rate sasl-authzid service-name sigalgs socks4 socks4a
  socks5-gssapi-service ssl-sessions tftp-blksize tls13-ciphers tlsauthtype tlspassword tlsuser trace-config
  upload-flags vlan-priority
]]
local LONG_VALUE = {}
for o in LONG_VALUE_NAMES:gmatch("%S+") do
  LONG_VALUE["--" .. o] = true
end

-- options whose value is (or may hold) a credential: a proxy is `scheme://user:password@host`. Their values go
-- through the private config file, like the URLs.
local LONG_PRIVATE = {} ---@type table<string, string>  "--proxy" -> config file name "proxy"
for o in
  ([[
  proxy preproxy socks4 socks4a socks5 socks5-hostname user proxy-user oauth2-bearer pass proxy-pass
  tlspassword proxy-tlspassword
]]):gmatch("%S+")
do
  LONG_PRIVATE["--" .. o] = o
end
local SHORT_PRIVATE = { x = "proxy", u = "user", U = "proxy-user" }

--- Split curl args into the argv without the private values, the `-H` values (`-H @file` references stay) and the
--- config file entries: URLs (`--url` values, positional arguments) and the values of the credential options
--- (LONG_PRIVATE). With several operations (`--next`) those entries stay in place: each belongs to one of them.
---@param args string[]
---@return string[] argv, string[] headers, {[1]: string, [2]: string}[] entries
local function take_private(args)
  local argv, headers, entries, i = {}, {}, {}, 1
  local multi = vim.tbl_contains(args, "--next") or vim.tbl_contains(args, "-:")
  local function header(flag, v)
    if v == nil or v:sub(1, 1) == "@" then
      argv[#argv + 1] = flag
      argv[#argv + 1] = v
    else
      headers[#headers + 1] = v
    end
  end
  --- (an empty value is nothing to hide, and a config file cannot say `url = ""`)
  local function private(name, flag, v)
    if v == nil or v == "" or multi then
      argv[#argv + 1] = flag
      argv[#argv + 1] = v
    else
      entries[#entries + 1] = { name, v }
    end
  end
  while i <= #args do
    local a = args[i]
    -- curl also reads "--name=value": without this, "--url=..." and "--header=..." would stay on argv
    local value ---@type string?
    local name, attached_value = a:match("^(%-%-[^=]+)=(.*)$")
    if name and LONG_VALUE[name] then
      a, value = name, attached_value
    end
    --- The value of the long option `a` (the next argument unless it came attached).
    local function take()
      if value == nil then
        i = i + 1
        value = args[i]
      end
      return value
    end
    if a == "-H" or a == "--header" then
      header(a, take())
    elseif a == "--url" then
      private("url", a, take())
    elseif LONG_PRIVATE[a] then
      private(LONG_PRIVATE[a], a, take())
    elseif LONG_VALUE[a] then
      vim.list_extend(argv, { a, take() })
    elseif a:sub(1, 1) ~= "-" and not multi then
      entries[#entries + 1] = { "url", a } -- curl takes every argument that is no option (nor a value) as a URL
    elseif a:match("^%-[^-]") then
      -- short cluster ("-sS", "-sSX" + value, "-XPOST", "-HX: 1"): the first letter taking a value consumes the
      -- rest of the cluster, or the next argument when it is the last letter
      local p = 2
      while p <= #a and not SHORT_VALUE:find(a:sub(p, p), 1, true) do
        p = p + 1
      end
      local letter, attached = a:sub(p, p), a:sub(p + 1)
      if p > #a then
        argv[#argv + 1] = a
      elseif letter == "H" or SHORT_PRIVATE[letter] then
        if p > 2 then
          argv[#argv + 1] = a:sub(1, p - 1)
        end
        local v = attached
        if v == "" then
          i = i + 1
          v = args[i]
        end
        if letter == "H" then
          header("-H", v)
        else
          private(SHORT_PRIVATE[letter], "-" .. letter, v)
        end
      else
        argv[#argv + 1] = a
        if attached == "" then
          argv[#argv + 1] = args[i + 1]
          i = i + 1
        end
      end
    else
      argv[#argv + 1] = a
    end
    i = i + 1
  end
  return argv, headers, entries
end

--- Write lines to a new 0600 file in Neovim's private temp dir.
---@param lines string[]
---@return string? path, string? err
local function private_file(lines)
  local path = vim.fn.tempname()
  local fd, err = uv.fs_open(path, "w", 384) -- 0600
  if not fd then
    return nil, err
  end
  local ok, werr = uv.fs_write(fd, table.concat(lines, "\n") .. "\n")
  uv.fs_close(fd)
  if not ok then
    os.remove(path)
    return nil, werr
  end
  return path
end

--- A 0600 copy of `path` in Neovim's private temp dir; nil when there is nothing to copy.
---@param path string
---@return string?
local function private_copy(path)
  local f = io.open(path, "rb")
  if not f then
    return nil
  end
  local data = f:read("*a") or ""
  f:close()
  local copy = vim.fn.tempname()
  local fd = uv.fs_open(copy, "w", 384) -- 0600
  if not fd then
    return nil
  end
  local ok = uv.fs_write(fd, data)
  uv.fs_close(fd)
  if not ok then
    os.remove(copy)
    return nil
  end
  return copy
end

--- Header lines for `-H @file`: one header per line (LF only: curl keeps a CR in the value; a NUL would end the
--- line early and glue the next header to it). White space at the end is no part of a field value, and an HTTP/2
--- server drops a field that ends in it (RFC 9113): a value read from a command (`...\n`) must not lose its header.
---@param headers string[]
---@return string? path, string? err
local function header_file(headers)
  local lines = {}
  for i, h in ipairs(headers) do
    lines[i] = (h:gsub("[%z\r\n]+", " "):gsub("%s+$", ""))
  end
  return private_file(lines)
end

local CONFIG_ESCAPES = { ["\\"] = "\\\\", ['"'] = '\\"', ["\n"] = "\\n", ["\r"] = "\\r", ["\t"] = "\\t" }

--- `name = "value"` lines of a curl config file (`-K file`; backslash escapes inside double quotes): `url` and the
--- credential options.
---@param entries {[1]: string, [2]: string}[]
---@return string? path, string? err
local function config_file(entries)
  local lines = {}
  for i, e in ipairs(entries) do
    lines[i] = ('%s = "%s"'):format(e[1], (e[2]:gsub('[\\"\n\r\t]', CONFIG_ESCAPES)))
  end
  return private_file(lines)
end

--- Low-level: run curl with raw args (used by request() and by rest's runner). Call from the main loop.
--- `-q` is prepended (~/.curlrc is ignored), every `-H <value>` is passed through a private 0600 header file
--- (`-H @file`), and the URLs (`--url` values, positional arguments) and the values of the options that carry
--- credentials (`--proxy`/`-x`, `--user`/`-u`, `--proxy-user`/`-U`, `--oauth2-bearer`, ...) through a private 0600
--- config file (`-K file`), both removed when the run ends: header values (API keys), URLs (`?key=...`,
--- `user:password@`) and proxy credentials never show up on curl's argv. `--name=value` is read like `--name value`.
---@param args string[]                          curl arguments (without "curl")
---@param opts slop.http.CurlOpts
---@return slop.http.Handle
function M.curl(args, opts)
  next_id = next_id + 1
  local handle = { id = next_id } ---@type slop.http.Handle
  local active = true
  local proc ---@type vim.SystemObj?
  local out, err = {}, {}
  local argv, headers, entries = take_private(args)
  local hfile, ufile, herr ---@type string?, string?, string?
  if #headers > 0 then
    hfile, herr = header_file(headers)
  end
  if not herr and #entries > 0 then
    ufile, herr = config_file(entries)
  end
  local function cleanup()
    if hfile then
      os.remove(hfile)
    end
    if ufile then
      os.remove(ufile)
    end
    hfile, ufile = nil, nil
  end

  function handle:is_active()
    return active
  end

  function handle:cancel()
    if not active then
      return
    end
    active = false
    if proc then
      pcall(proc.kill, proc, 15)
    end
    cleanup()
    if opts.on_cancel then
      vim.schedule(opts.on_cancel)
    end
  end

  if herr then
    cleanup()
    active = false
    vim.schedule(function()
      opts.on_exit(-1, "", "spawn failed: cannot write a private curl file: " .. tostring(herr), 0)
    end)
    return handle
  end
  local cmd = { "curl", "-q" } -- must stay the first argument
  if hfile then
    vim.list_extend(cmd, { "-H", "@" .. hfile })
  end
  vim.list_extend(cmd, argv)
  if ufile then
    vim.list_extend(cmd, { "-K", ufile })
  end

  local sys_opts = {
    stdin = opts.stdin,
    text = false,
    env = opts.env,
    cwd = opts.cwd,
    timeout = opts.timeout,
    stdout = function(_, data)
      if not data then
        return
      end
      if opts.on_stdout then
        vim.schedule(function()
          if active then
            opts.on_stdout(data)
          end
        end)
      else
        out[#out + 1] = data
      end
    end,
    stderr = function(_, data)
      if data then
        err[#err + 1] = data
      end
    end,
  }
  local ok, res = pcall(vim.system, cmd, sys_opts, function(r)
    cleanup()
    vim.schedule(function()
      if not active then
        return
      end
      active = false
      opts.on_exit(r.code, table.concat(out), table.concat(err), r.signal or 0)
    end)
  end)
  if not ok then
    cleanup()
    active = false
    vim.schedule(function()
      opts.on_exit(-1, "", "spawn failed: " .. tostring(res), 0)
    end)
  else
    proc = res
  end
  return handle
end

-- High-level request ---------------------------------------------------------------------------

local CURL_ERRORS = {
  [6] = "could not resolve host",
  [7] = "failed to connect",
  [28] = "timed out",
  [35] = "TLS handshake failed",
  [52] = "empty reply from server",
  [56] = "failure receiving data",
}

local function make_response(status, header_list, headers, body, meta, t0)
  return {
    status = status,
    headers = headers,
    header_list = header_list,
    body = body,
    meta = meta,
    duration_ms = (uv.hrtime() - t0) / 1e6,
    json = function(self)
      local ok, v = pcall(vim.json.decode, self.body, { luanil = { object = true, array = true } })
      if ok then
        return v
      end
      return nil, tostring(v)
    end,
  }
end

local function read_file(path)
  local f = io.open(path, "rb")
  if not f then
    return ""
  end
  local s = f:read("*a") or ""
  f:close()
  return s
end

--- Start a request. Status >= 400 is reported as err.kind = "http" with err.response set.
---@param opts slop.http.Request
---@return slop.http.Handle
function M.request(opts)
  assert(type(opts) == "table" and type(opts.on_done) == "function", "slop: http.request needs opts.on_done")
  local idle = opts.stream and opts.idle_timeout and (opts.timeout or DEFAULT_TIMEOUT) > 0
  local args, stdin = M.build_args(idle and vim.tbl_extend("force", opts, { timeout = 0 }) or opts)
  -- for log lines only: never with what a URL may carry (`user:password@`, `?key=`)
  local label = opts.name or (args[#args]:gsub("//[^/@]*@", "//"):gsub("[?#].*$", ""))
  local hdr_file = vim.fn.tempname()
  -- a jar whose path has "=" in it (build_args gave it no -b): curl reads its cookies from a copy under a name
  -- it takes for a file, and writes them back to the jar itself (-c). No copy when the jar does not exist yet.
  local jar_copy = opts.cookie_jar and opts.cookie_jar:find("=", 1, true) and private_copy(opts.cookie_jar) or nil
  if jar_copy then
    vim.list_extend(args, { "-b", jar_copy })
  end
  vim.list_extend(args, { "-D", hdr_file, "-w", "%{stderr}\n" .. META_MARK .. "%{json}" })
  if opts.stream then
    args[#args + 1] = "-N"
  end
  local timeout = opts.timeout or DEFAULT_TIMEOUT
  local t0 = uv.hrtime()
  local done = false
  local handle ---@type slop.http.Handle
  local timer = idle and assert(uv.new_timer()) or nil
  local deadline, timed_out
  local function renew()
    if timer and not done then
      deadline = uv.now() + timeout
      timer:start(
        timeout,
        0,
        vim.schedule_wrap(function()
          if not done and uv.now() >= deadline and handle:is_active() then
            timed_out = true
            handle:cancel()
          end
        end)
      )
    end
  end

  local function finish(res, e)
    if done then
      return
    end
    done = true
    if timer then
      timer:close()
    end
    os.remove(hdr_file)
    if jar_copy then
      os.remove(jar_copy)
    end
    local ok, cb_err = pcall(opts.on_done, res, e)
    if not ok then
      log().error("%s: on_done failed: %s", label, cb_err)
    end
  end

  local decode ---@type fun(data: string?)?
  local raw_body = {}
  local raw_size = 0
  -- not handle:is_active(): curl's handle is already inactive when on_exit flushes the decoder (the final event
  -- of a stream without a trailing blank line / newline must still be delivered)
  local cancelled = false
  local chunks = 0 -- what the decoder produced (with or without an on_chunk to take it)
  if opts.stream then
    local function emit(chunk)
      chunks = chunks + 1
      renew()
      if done or cancelled or not opts.on_chunk then
        return
      end
      local ok, cb_err = pcall(opts.on_chunk, chunk, handle)
      if not ok then
        log().error("%s: on_chunk failed: %s", label, cb_err)
      end
    end
    if opts.stream == "sse" then
      decode = M.sse_decoder(emit)
    elseif opts.stream == "ndjson" then
      decode = M.ndjson_decoder(emit)
    else
      decode = function(data)
        if data then
          emit(data)
        end
      end
    end
  end

  handle = M.curl(args, {
    stdin = stdin,
    env = opts.env,
    -- backstop in case curl itself hangs past --max-time (none without a limit)
    timeout = not idle and timeout > 0 and timeout + 2000 or nil,
    on_stdout = decode and function(data)
      if raw_size < 1024 * 1024 then
        raw_body[#raw_body + 1] = data
        raw_size = raw_size + #data
      end
      decode(data)
    end or nil,
    on_cancel = function()
      if timed_out then
        return finish(nil, { kind = "timeout", message = ("timed out after %s ms without data"):format(timeout) })
      end
      finish(nil, { kind = "cancelled", message = "request cancelled" })
    end,
    on_exit = function(code, stdout, stderr, signal)
      if decode and code == 0 then
        decode(nil)
      end
      local errtext, metatext = stderr, nil
      local at = stderr:find("\n" .. META_MARK, 1, true)
      if at then
        errtext = stderr:sub(1, at - 1)
        metatext = stderr:sub(at + 1 + #META_MARK)
      end
      errtext = vim.trim(errtext or "")
      local meta = {}
      if metatext and metatext ~= "" then
        local ok, m = pcall(vim.json.decode, metatext, { luanil = { object = true, array = true } })
        if ok and type(m) == "table" then
          meta = m
        end
      end
      local header_list, headers, hdr_status = M.parse_headers(read_file(hdr_file))
      local status = tonumber(meta.response_code or meta.http_code) or hdr_status or 0
      local body = decode and "" or stdout
      -- an error body is no stream; neither is an answer the decoder found nothing in (a JSON object, a page):
      -- the caller gets the text to see what came instead
      if decode and (status >= 400 or chunks == 0) then
        body = table.concat(raw_body)
      end
      local res = make_response(status, header_list, headers, body, meta, t0)
      if code == -1 then
        return finish(nil, { kind = "spawn", message = "could not run curl: " .. errtext })
      end
      -- killed by a signal that is not our own timeout (OOM killer, pkill): luv reports code 0 for it, so the
      -- truncated output must not pass as a success
      if signal ~= 0 and code ~= 124 then
        return finish(nil, { kind = "curl", message = ("curl was killed by signal %d"):format(signal), code = code })
      end
      if code == 28 or code == 124 then
        return finish(nil, {
          kind = "timeout",
          message = ("timed out after %s ms"):format(timeout),
          code = code,
          response = status > 0 and res or nil,
        })
      end
      if code ~= 0 then
        return finish(nil, {
          kind = "curl",
          message = errtext ~= "" and errtext or ("curl exited %d (%s)"):format(code, CURL_ERRORS[code] or "error"),
          code = code,
        })
      end
      if status >= 400 then
        return finish(nil, { kind = "http", message = ("HTTP %d"):format(status), code = status, response = res })
      end
      finish(res, nil)
    end,
  })
  local curl_cancel = handle.cancel
  renew()
  function handle:cancel()
    cancelled = true
    return curl_cancel(self)
  end
  return handle
end

return M
