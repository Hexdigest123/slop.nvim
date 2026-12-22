--- Secret redaction registry. OWNER: cloak (the skeleton implemented the built-in default path).
---
--- Every text that may reach an AI provider/agent MUST pass through this module:
---   * whole files matching a block glob are never sent (`is_blocked`) — redact_* return the placeholder
---   * spans reported by providers (cloak registers one) are replaced by `secrets.placeholder` ("<redacted>");
---     a provider that throws (or returns garbage) fails CLOSED: every line it was given is redacted
---   * built-in, always on: PEM / OpenSSH / PGP private-key blocks are redacted in any text (markers anywhere in a
---     line, one-line escaped keys, windows that start inside a key)
---   * built-in token detectors (AWS, GitHub, GitLab, Slack, OpenAI/Anthropic, Stripe, Google keys, JWTs, URL
---     passwords), unless config `secrets.detectors = false`; AI redaction only, never masked on screen
---
--- Works with no provider registered: `secrets.block` (config) defaults to a conservative glob list
--- (".env*", "*.pem", "*.key", "*.p12", "*.pfx", "*secret*", "*credential*", "*private-key*"). Globs ignore
--- letter case (`.ENV`, `Secrets.yaml`, `server.PEM`).
---
--- Effective path contract: a buffer's path is `vim.b[buf].slop_secret_path` if set (scratch/preview
--- buffers showing a file's content set it), else its buffer name. An absolute path that is (or lies below) a
--- symlink is also matched by its target's path (block globs, and provider rules for AI redaction).
---
--- Display toggles (e.g. :Slop cloak toggle) never disable redaction.
--- Call from the main loop (not from luv callbacks): the first query lazily loads secret providers
--- (`registry.load_capability("secrets")`, i.e. cloak if enabled). A provider module that is enabled but cannot
--- load (invalid options) is asked for a fallback provider (`api._secrets_fallback()`), so its redaction stays on.
---@class slop.secrets
local M = {}

---@class slop.secrets.Span
---@field row integer      0-based row (relative to `first_row` passed to spans())
---@field col integer      0-based byte col
---@field end_col integer  0-based byte col, exclusive

---@class slop.secrets.Provider
---@field name string
---@field block? string[]                     extra file globs never sent to AI
---@field match_path? fun(path: string): boolean  provider applies to this path (default: all paths)
---@field spans? fun(path: string, lines: string[], first_row: integer, buf?: integer): slop.secrets.Span[]
---@field display? boolean                    also mask this provider's spans on screen (cloak renders them)

local providers = {} ---@type table<string, slop.secrets.Provider>
local order = {} ---@type string[]
local generation = 0 -- bumped when the provider list changes
local glob_cache = {} ---@type table<string, vim.lpeg.Pattern|false>
local failed = {} ---@type table<string, true>  providers whose error was already reported
local fallbacks = {} ---@type table<string, slop.secrets.Provider>  module -> the fallback provider registered for it
local ensuring = false
local ensured = false -- load_capability ran for the current config generation

local function cfg()
  return require("slop.config").get("secrets")
end

--- A provider module that is enabled but did not load (invalid options, a failing setup) must not take its
--- redaction and block globs with it: its api may offer `_secrets_fallback()`, a provider built from what is valid.
local function load_fallbacks()
  local registry = require("slop.core.registry")
  local raw = require("slop.config").raw()
  for _, name in ipairs(registry.names()) do
    local e = registry.entry(name)
    local provides = type(e.provides) == "table" and vim.tbl_contains(e.provides, "secrets")
    -- A malformed enabled flag stops the module loading. Only an explicit opt-out may remove its safety net.
    local flag = type(raw[name]) == "table" and raw[name].enabled
    local malformed = flag ~= nil and type(flag) ~= "boolean"
    if provides and (registry.is_enabled(name) or malformed) and not registry.is_loaded(name) then
      local spec = registry.spec(name)
      local fb = spec and type(spec.api) == "table" and spec.api._secrets_fallback
      local p = type(fb) == "function" and fb() or nil
      if type(p) == "table" and type(p.name) == "string" then
        M.register(p)
        fallbacks[name] = p
      end
    end
  end
end

--- Load secret providers (cloak) once per config generation. A later `setup()` (User SlopConfigChanged)
--- may enable a provider, so the flag is reset then.
local function ensure()
  if ensured or ensuring or vim.in_fast_event() then
    return
  end
  ensuring = true
  -- the fallbacks of the previous generation go (unless the module registered its own provider meanwhile)
  for name, p in pairs(fallbacks) do
    if providers[p.name] == p then
      M.unregister(p.name)
    end
    fallbacks[name] = nil
  end
  pcall(function()
    require("slop.core.registry").load_capability("secrets")
  end)
  pcall(load_fallbacks)
  ensuring = false
  ensured = true
  pcall(vim.api.nvim_create_autocmd, "User", {
    group = vim.api.nvim_create_augroup("slop.secrets", { clear = true }),
    pattern = "SlopConfigChanged",
    once = true,
    desc = "slop: re-check secret providers after setup()",
    callback = function()
      ensured = false
      generation = generation + 1 -- core block/detector changes count even when cloak is disabled
    end,
  })
end

--- Placeholder the AI sees instead of a secret.
---@return string
function M.placeholder()
  return cfg().placeholder
end

--- Header syntax shared by REST and Cloak. The byte position lets Cloak keep the original spacing.
---@param line string
---@param start? integer  1-based position after any comment leader
---@return string? name, string? value, integer? start
function M.http_header(line, start)
  local name, first, value = line:match("^([%w!#$%%&'*+%.^_`|~%-]+)%s*:%s*()(.-)%s*$", start)
  if name and not name:match("^https?$") then
    return name, value, first
  end
end

--- Register (or replace, by name) a provider.
---@param provider slop.secrets.Provider
function M.register(provider)
  assert(type(provider) == "table" and type(provider.name) == "string", "slop: secrets.register needs {name=...}")
  if not providers[provider.name] then
    order[#order + 1] = provider.name
  end
  providers[provider.name] = provider
  failed[provider.name] = nil
  generation = generation + 1
end

---@param name string
function M.unregister(name)
  providers[name] = nil
  order = vim.tbl_filter(function(n)
    return n ~= name
  end, order)
  generation = generation + 1
end

--- Changes when configuration or providers change. Context cached under another policy is stale.
---@return integer
function M.generation()
  return generation
end

---@return slop.secrets.Provider[]
function M.providers()
  local out = {}
  for _, n in ipairs(order) do
    out[#out + 1] = providers[n]
  end
  return out
end

--- Effective path of a buffer (vim.b.slop_secret_path or the buffer name).
---@param buf integer
---@return string
function M.effective_path(buf)
  buf = buf == 0 and vim.api.nvim_get_current_buf() or buf
  local p = vim.b[buf].slop_secret_path
  if type(p) == "string" and p ~= "" then
    return p
  end
  return vim.api.nvim_buf_get_name(buf)
end

---@param src string|integer|nil
---@return string?
local function to_path(src)
  if type(src) == "number" then
    if not vim.api.nvim_buf_is_valid(src) and src ~= 0 then
      return nil
    end
    return M.effective_path(src)
  end
  return src
end

local function compile(glob)
  local c = glob_cache[glob]
  if c == nil then
    local ok, pat = pcall(vim.glob.to_lpeg, glob)
    c = ok and pat or false
    glob_cache[glob] = c
  end
  return c
end

---@class slop.secrets.Matcher
---@field base? vim.lpeg.Pattern  matches the basename (glob without "/")
---@field path? vim.lpeg.Pattern  matches the full path (glob with "/": as given, or below any directory)

local matchers = {} ---@type table<string, slop.secrets.Matcher|false>
local sets = {} ---@type table<string, slop.secrets.Matcher>  glob lists combined (key: globs joined by "\0")
local nsets = 0

--- Compiled form of a glob (cached; false when it is invalid). A leading "~/" is the home directory. Letter case
--- is ignored: globs are compiled in lower case and matched against lower-cased paths (accepts()' callers), so
--- `.ENV`, `Secrets.yaml` and `server.PEM` are the secrets their lower-case names are.
---@param glob string
---@return slop.secrets.Matcher|false
local function matcher(glob)
  local m = matchers[glob]
  if m == nil then
    local g = glob
    if g:sub(1, 2) == "~/" then
      -- paths are normalized ("~" expanded), so the glob must be too (glob characters in the home dir escaped)
      local home = vim.fs.normalize(vim.uv.os_homedir() or "~"):gsub("[%*%?%[%]{}\\]", "\\%0")
      g = home .. g:sub(2)
    end
    g = g:lower()
    if g == "" then
      m = false -- (compiles, but matches no file)
    elseif not g:find("/", 1, true) then
      local base = compile(g)
      m = base and { base = base } or false
    else
      local full, deep = compile(g), compile("**/" .. g:gsub("^%*%*/", ""))
      local path = full and deep and (full + deep) or full or deep
      m = path and { path = path } or false
    end
    matchers[glob] = m
  end
  return m
end

--- Does a matcher accept a NORMALIZED, LOWER-CASED path (whose basename is `base`)?
---@param m slop.secrets.Matcher|false
---@param path string
---@param base string
---@return boolean
local function accepts(m, path, base)
  if not m then
    return false
  end
  return (m.base ~= nil and m.base:match(base) ~= nil) or (m.path ~= nil and m.path:match(path) ~= nil)
end

--- One matcher for a list of globs (any of them matches), cached per list.
---@param globs string[]
---@return slop.secrets.Matcher
local function glob_set(globs)
  local key = table.concat(globs, "\0")
  local s = sets[key]
  if not s then
    s = {}
    for _, g in ipairs(globs) do
      local m = matcher(g)
      if m and m.base then
        s.base = s.base and (s.base + m.base) or m.base
      elseif m and m.path then
        s.path = s.path and (s.path + m.path) or m.path
      end
    end
    if nsets >= 32 then -- config generations / provider rule changes: keep the cache small
      sets, nsets = {}, 0
    end
    sets[key], nsets = s, nsets + 1
  end
  return s
end

--- Does `path` match `glob`? Globs without "/" match the basename; others match the full path
--- (also anywhere below a directory, i.e. as "**/<glob>"). A leading "~/" is the home directory. Letter case is
--- ignored.
---@param glob string
---@param path string
---@return boolean
function M.match_glob(glob, path)
  path = vim.fs.normalize(path):lower()
  return accepts(matcher(glob), path, vim.fs.basename(path))
end

--- Is `glob` a glob the matcher can use? (An invalid one matches nothing: config checks report it instead.)
---@param glob any
---@return boolean
function M.valid_glob(glob)
  return type(glob) == "string" and matcher(glob) ~= false
end

--- Globs currently blocking files (config secrets.block + provider block lists).
---@return string[]
function M.block_globs()
  local out = vim.list_extend({}, cfg().block or {})
  for _, p in ipairs(M.providers()) do
    vim.list_extend(out, p.block or {})
  end
  return out
end

--- Target of an absolute NORMALIZED path that is (or lies below) a symlink, when it differs from the path: globs and
--- provider rules match on names, so a link with an innocent name must not expose a blocked file. Relative paths
--- (diff paths are relative to the repository) are not resolved against Neovim's cwd.
---@param path string
---@return string?
local function link_target(path)
  if not (vim.startswith(path, "/") or path:match("^%a:[/\\]")) then
    return nil
  end
  local real = vim.uv.fs_realpath(path) -- canonical already (Windows: backslashes)
  if real and real:find("\\", 1, true) then
    real = vim.fs.normalize(real)
  end
  return real ~= path and real or nil
end

--- Is `path` (or the target of a symlink at `path`) matched by the glob set?
---@param set slop.secrets.Matcher
---@param path string
---@return boolean
local function blocked_by(set, path)
  path = vim.fs.normalize(path)
  local lower = path:lower()
  if accepts(set, lower, vim.fs.basename(lower)) then
    return true
  end
  local real = link_target(path)
  if not real then
    return false
  end
  real = real:lower()
  return accepts(set, real, vim.fs.basename(real))
end

--- Must this file never be sent to AI at all? Accepts a path or a buffer number. A symlink is blocked when its
--- target is.
---@param src string|integer
---@return boolean
function M.is_blocked(src)
  ensure()
  local path = to_path(src)
  if not path or path == "" then
    return false
  end
  return blocked_by(glob_set(M.block_globs()), path)
end

--- Drop blocked paths from a list (each path is normalized once; the globs are combined once per call).
---@param paths string[]
---@return string[]
function M.filter_paths(paths)
  ensure()
  local set = glob_set(M.block_globs())
  return vim.tbl_filter(function(p)
    local path = to_path(p)
    return not (path and path ~= "" and blocked_by(set, path))
  end, paths)
end

--- Rows callers prepend for multi-line rules. Buffer queries also consult the private-key index, including
--- keys that extend past the beginning and end of the window.
M.LOOKBACK = 200

-- PEM / OpenSSH / PGP private-key markers, anywhere in a line (keys are often embedded in strings); the second
-- form is the ssh.com (SSH2) one
local PEM_BEGIN = {
  "%-%-%-%-%-BEGIN [%u%d ]*PRIVATE KEY[%u ]*%-%-%-%-%-",
  "%-%-%-%- BEGIN [%u%d ]*PRIVATE KEY[%u ]* %-%-%-%-",
}
local PEM_END = {
  "%-%-%-%-%-END [%u%d ]*PRIVATE KEY[%u ]*%-%-%-%-%-",
  "%-%-%-%- END [%u%d ]*PRIVATE KEY[%u ]* %-%-%-%-",
}
-- armour headers inside a block (encrypted PEM, PGP, SSH2)
local PEM_HEADERS = {
  ["Proc-Type"] = true,
  ["DEK-Info"] = true,
  Version = true,
  Comment = true,
  Hash = true,
  Charset = true,
  MessageID = true,
  Subject = true,
}

--- First match of one of the marker patterns in `l`.
---@param l string
---@param pats string[]
---@param init? integer
---@return integer? s, integer? e
local function find_marker(l, pats, init)
  local bs, be
  for _, p in ipairs(pats) do
    local s, e = l:find(p, init)
    if s and (not bs or s < bs) then
      bs, be = s, e
    end
  end
  return bs, be
end

--- Strip what wraps key material in text and code: comment / quote / list leaders, quotes, string prefixes
--- (b"…", @"…"), string escapes (`\n`), concatenation (`+`, `..`, `.`, `&`, adjacent literals).
---@param s string
---@return string
local function unwrap(s)
  s = s:gsub("\\[nrt]", " "):gsub("\\", " ")
  -- the join of two string literals: "…" + "…", '…' .. '…', "…", "…", "…" b"…"
  s = s:gsub("[\"'`]%s*[+.,&]*%s*[%a@$]?[%a8@$]?[\"'`]", " ")
  s = s:gsub("^%s*", ""):gsub("^[#;>]+", ""):gsub("^//+", ""):gsub("^%-+", ""):gsub("^%*+", "")
  -- a string prefix in front of the opening quote: b"…", rb'…', u8"…", L"…", @"…", $"…"
  s = s:gsub("^[%s(+.,;&]*[%a@$][%a8@$]?([\"'`])", "%1")
  return (s:gsub("^[%s\"'`(+.,;&]+", ""):gsub("[%s\"'`)+.,;&]+$", ""))
end

--- Kind of unwrapped text, see key_kind().
---@param u string
---@return "blank"|"body"|"weak"|nil
local function classify(u)
  if u == "" then
    return "blank"
  end
  local header = u:match("^([%w%-]+):%s")
  if header and PEM_HEADERS[header] then
    return "body"
  end
  local toks = {}
  for tok in u:gmatch("%S+") do
    if not tok:match("^[%w+/=]+$") then
      return nil
    end
    toks[#toks + 1] = tok
  end
  if #toks > 1 then
    -- base64 chunks joined by escaped newlines / spaces (one-line keys); prose has short words
    local len = 0
    for i, tok in ipairs(toks) do
      if #tok < 16 and i < #toks then
        return nil
      end
      len = len + #tok
    end
    return len >= 32 and "body" or nil
  end
  local t = toks[1]
  local random = t:find("[%d+/=]") or (t:find("%u") and t:find("%l"))
  return (#t >= 20 and random) and "body" or "weak"
end

--- Key material in the string literals of a line of code that unwrap() cannot peel (`echo 'MIIE…' >> key`,
--- `sb.append("MIIE…\n");`, `"MIIE…\n" + // line 1`): "body" when a literal certainly is base64; `lenient` (next
--- to certain key material) also takes a short literal as the key's last chunk ("weak").
---@param s string
---@param lenient? boolean
---@return "body"|"weak"|nil
local function quoted_kind(s, lenient)
  local kind
  for _, body in s:gmatch("([\"'`])(.-)%1") do
    local u = unwrap(body)
    local k = classify(u)
    if k == "body" and not u:find(":", 1, true) then
      return "body"
    elseif k == "weak" and lenient then
      kind = "weak"
    end
  end
  return kind
end

--- Does a piece of a line look like private-key material?
---   "blank"  nothing but wrappers           "body"  base64 / armour header (certainly key material)
---   "weak"   one short or plain-word token  (key material only if an END marker follows)
---   nil      code or prose
---@param s string
---@param lenient? boolean  the piece is next to certain key material, see quoted_kind()
---@return "blank"|"body"|"weak"|nil
local function key_kind(s, lenient)
  if not s:find("[^%w+/=]") then
    return classify(s) -- a bare base64 line: nothing to unwrap
  end
  local kind = classify(unwrap(s))
  if kind == nil then
    kind = quoted_kind(s, lenient)
  end
  return kind
end

--- Is the text in front of an END marker code rather than the key's last chunk (`echo '-----END…`)? Then its only
--- quote opens the string that holds the marker.
---@param piece string
---@return boolean
local function opens_string(piece)
  return piece:match("^[^\"'`]*[\"'`]%s*$") ~= nil
end

--- Built-in private-key rule: spans of PEM/OpenSSH/PGP key material in `lines`. Handles markers anywhere in a
--- line, one-line escaped keys, keys written as string literals in code, bodies whose BEGIN lies before `lines` (an
--- END without BEGIN), and a mere mention of a marker in code or prose (the block ends at the first line that is
--- not key material).
---@param lines string[]
---@param add fun(i: integer, s: integer, e: integer)
local function pem_spans(lines, add)
  local in_pem = false
  local bare = false -- a marker alone on its line: protect even an unfinished or malformed body
  local opened = 0 -- line of the open block's BEGIN marker
  local strong = false -- the open block has certain key material
  local junk = false -- code followed the BEGIN marker on its line: only key material right below keeps the block
  local pending = {} ---@type {[1]: integer, [2]: integer, [3]: integer}[]  weak lines of the open block
  local function flush(keep)
    if keep then
      for _, p in ipairs(pending) do
        add(p[1], p[2], p[3])
      end
    end
    pending = {}
  end
  for i, l in ipairs(lines) do
    -- outside a block only lines with a marker matter
    local pos = (in_pem or l:find("----", 1, true)) and 1 or #l + 2
    while pos <= #l + 1 do
      if in_pem then
        local es, ee = find_marker(l, PEM_END, pos)
        local piece = l:sub(pos, (es or #l + 1) - 1)
        local kind = bare and (piece:find("%S") and "body" or "blank") or key_kind(piece, strong)
        if es then
          -- the END of a block with certain key material confirms its weak lines, whatever code precedes it here
          flush(kind ~= nil or strong)
          if kind == "body" or (kind == "weak" and not opens_string(piece)) then
            add(i, pos - 1, es - 1)
          end
          in_pem, strong, junk, pos = false, false, false, ee + 1
        elseif kind == "body" then
          flush(true)
          add(i, pos - 1, #l)
          strong, junk = true, false
          break
        elseif kind == nil and opened == i then
          -- code after the marker on its own line (`echo '-----BEGIN…-----' > key`, or a mere mention): the next
          -- line tells
          junk = true
          break
        elseif kind == nil or junk then
          -- not key material: the marker was only mentioned (code / docs); the rest of this line is scanned
          -- outside a block (pos is kept, so the same BEGIN is not found again)
          flush(false)
          in_pem, strong, junk = false, false, false
        elseif kind == "weak" then
          pending[#pending + 1] = { i, pos - 1, #l }
          break
        else -- blank
          break
        end
      else
        local bs, be = find_marker(l, PEM_BEGIN, pos)
        local es, ee = find_marker(l, PEM_END, pos)
        if es and (not bs or es < bs) then
          -- END without BEGIN in these lines: the body started above them (e.g. a window inside a key)
          local piece = l:sub(pos, es - 1)
          local kind = key_kind(piece)
          if kind == "weak" and opens_string(piece) then
            kind = "blank"
          end
          local run = {}
          if kind == "body" or kind == "weak" then
            run[1] = { i, pos - 1, es - 1 }
          end
          if kind ~= nil and pos == 1 then
            for j = i - 1, 1, -1 do
              local k = key_kind(lines[j], true)
              if k == nil or find_marker(lines[j], PEM_BEGIN) or find_marker(lines[j], PEM_END) then
                break
              end
              if k ~= "blank" then
                run[#run + 1] = { j, 0, #lines[j] }
              end
            end
          end
          for _, r in ipairs(run) do
            add(r[1], r[2], r[3])
          end
          pos = ee + 1
        elseif bs then
          in_pem, opened, strong, junk, pos = true, i, false, false, be + 1
          bare = not l:sub(1, bs - 1):find("%S") and not l:sub(pos):find("%S")
        else
          break
        end
      end
    end
  end
  -- the lines end inside a block: whatever looked like key material is redacted (fail closed)
  flush(in_pem)
end

-- A window can start arbitrarily far inside a key. Share the same sparse byte ranges between AI and the
-- renderer. A native marker search avoids copying or parsing unrelated buffers in Lua, including closed folds.
local key_cache = {}
local key_group
local function has_marker(buf, first, last)
  return #vim.fn.matchbufline(buf, [[\m\C----[- ]\%(BEGIN\|END\) [A-Z0-9 ]*PRIVATE KEY]], first, last) > 0
end

--- A buffer watched by Cloak only needs a new marker search in the changed lines when it had no key.
--- A marker can already exist without a body (e.g. the first line of a paste).
---@private
function M._keys_changed(buf, tick, first, last)
  local cached = key_cache[buf]
  local consecutive = cached and tick and cached.tick == tick - 1
  if not consecutive or cached.markers or (last > first and has_marker(buf, first + 1, last)) then
    key_cache[buf] = nil
    return true
  end
  cached.tick = tick
  return false
end

---@param buf integer
---@return table<integer, slop.secrets.Span[]>? rows  zero-based, no source text retained
function M.private_key_rows(buf)
  local api = vim.api
  buf = buf == 0 and api.nvim_get_current_buf() or buf
  if not api.nvim_buf_is_loaded(buf) then
    return nil
  end
  local tick = api.nvim_buf_get_changedtick(buf)
  local cached = key_cache[buf]
  if cached and cached.tick == tick then
    return cached.rows
  end
  if not key_group then
    key_group = api.nvim_create_augroup("slop.secrets.keys", { clear = true })
    api.nvim_create_autocmd({ "BufUnload", "BufWipeout" }, {
      group = key_group,
      callback = function(ev)
        key_cache[ev.buf] = nil
      end,
    })
  end
  cached = { tick = tick, markers = has_marker(buf, 1, "$") }
  key_cache[buf] = cached
  if cached.markers then
    local rows = {}
    pem_spans(api.nvim_buf_get_lines(buf, 0, -1, false), function(i, s, e)
      if e > s then
        local row = i - 1
        rows[row] = rows[row] or {}
        table.insert(rows[row], { row = row, col = s, end_col = e })
      end
    end)
    cached.rows = next(rows) and rows or nil
  end
  return cached.rows
end

--- Is the password of a URL only a reference to one: a variable, a template or a format placeholder
--- (`postgres://app:${DB_PASSWORD}@db`, `"%s://%s:%s@%s"`)? That is code, not a secret: redacting it garbles what
--- the AI is to work on, and the line would count as secret (no completion, no edit).
---@param s string
---@return boolean
local function is_reference(s)
  return s:match("^%$[%a_][%w_]*$") ~= nil -- $VAR
    or s:match("^%${[%a_][%w_.]*}$") ~= nil -- ${VAR}, ${var.name}
    or s:match("^%$%([%a_][%w_.]*%)$") ~= nil -- $(VAR)
    or s:match("^%$?{{[%w_.]+}}$") ~= nil -- {{var}}, ${{secrets.X}}
    or s:match("^#?{[%w_.@]*}$") ~= nil -- {password}, {0}, {}, #{var}
    or s:match("^%%[%-+#0]*[%d.]*[sdvq]$") ~= nil -- %s, %v, %q
    or s:match("^%%%([%w_]+%)[sd]$") ~= nil -- %(password)s
    or s:match("^<[%w_%-]+>$") ~= nil -- <password>
    or s:match("^%[[%w_%-]+%]$") ~= nil -- [password]
    or s:match("^%*+$") ~= nil -- ***
end

--- A key has digits or capitals: all-lower-case kebab-case is an identifier (`.sk-toggleable__label-arrow`).
---@param s string
---@return boolean
local function not_kebab(s)
  return s:find("[%u%d]") ~= nil
end

-- Built-in token detectors (AI redaction only, never masked on screen): { hint, pattern, accept? }. `hint` is a
-- cheap pre-check; the pattern's two position captures delimit the secret, frontiers keep longer tokens out;
-- `accept(secret)` may still turn a match down.
local function rep(set, count)
  return set:rep(count)
end
local DETECTORS = {
  { "AKIA", "%f[%w_]()AKIA" .. rep("[%u%d]", 16) .. "()%f[^%w_]" }, -- AWS access key id
  { "ASIA", "%f[%w_]()ASIA" .. rep("[%u%d]", 16) .. "()%f[^%w_]" }, -- AWS temporary access key id
  { "gh[pousr]_", "%f[%w_]()gh[pousr]_" .. rep("%w", 36) .. "%w*()%f[^%w_]" }, -- GitHub tokens
  { "github_pat_", "%f[%w_]()github_pat_" .. rep("[%w_]", 22) .. "[%w_]*()%f[^%w_]" }, -- GitHub fine-grained
  { "glpat%-", "%f[%w_%-]()glpat%-" .. rep("[%w_%-]", 20) .. "[%w_%-]*()%f[^%w_%-]" }, -- GitLab
  { "xox[abprs]%-", "%f[%w_%-]()xox[abprs]%-" .. rep("[%w%-]", 10) .. "[%w%-]*()%f[^%w_%-]" }, -- Slack
  -- OpenAI / Anthropic (sk-proj-, sk-ant-)
  { "sk%-", "%f[%w_%-]()sk%-" .. rep("[%w_%-]", 20) .. "[%w_%-]*()%f[^%w_%-]", not_kebab },
  { "k_live_", "%f[%w_]()[sr]k_live_" .. rep("%w", 16) .. "%w*()%f[^%w_]" }, -- Stripe
  { "k_test_", "%f[%w_]()[sr]k_test_" .. rep("%w", 16) .. "%w*()%f[^%w_]" }, -- Stripe (test mode)
  { "AIza", "%f[%w_%-]()AIza" .. rep("[%w_%-]", 35) .. "()%f[^%w_%-]" }, -- Google API key
  { "eyJ", "%f[%w_%-]()eyJ[%w_%-]+%.eyJ[%w_%-]+%.[%w_%-]+()%f[^%w_%-]" }, -- JWT
  -- URL credentials: only the password
  {
    "://",
    "%f[%w]%a[%w+.%-]*://[^%s:/@]*:()[^%s/@]+()@",
    function(s)
      return not is_reference(s)
    end,
  },
}

---@param lines string[]
---@param add fun(i: integer, s: integer, e: integer)
local function token_spans(lines, add)
  for i, l in ipairs(lines) do
    for _, d in ipairs(DETECTORS) do
      if l:find(d[1]) then
        local init = 1
        while true do
          local s, e, a, b = l:find(d[2], init)
          if not s then
            break
          end
          if not d[3] or d[3](l:sub(a, b - 1)) then
            add(i, a - 1, b - 1)
          end
          init = e + 1
        end
      end
    end
  end
end

--- Is `s` a valid span table?
local function valid_span(s)
  return type(s) == "table" and type(s.row) == "number" and type(s.col) == "number" and type(s.end_col) == "number"
end

--- All spans for `lines` (built-in rules + providers), as { [row_index] = { {col, end_col}, ... } }.
---@param path string?
---@param lines string[]
---@param first_row integer
---@param display_only? boolean  only providers with display = true, no built-in rule
---@param buf? integer  buffer the lines come from: key markers may be above or below the requested rows
---@return table<integer, {[1]: integer, [2]: integer}[]>
local function collect(path, lines, first_row, display_only, buf)
  local by_row = {}
  local function add(i, s, e)
    if e > s then
      by_row[i] = by_row[i] or {}
      table.insert(by_row[i], { s, e })
    end
  end
  if not display_only then
    pem_spans(lines, add)
    if buf then
      -- Even a slice starting at row zero may be followed by an END marker in a truncated key file.
      local keys = M.private_key_rows(buf)
      if keys then
        for i in ipairs(lines) do
          for _, span in ipairs(keys[first_row + i - 1] or {}) do
            add(i, span.col, span.end_col)
          end
        end
      end
    end
    if cfg().detectors ~= false then
      token_spans(lines, add)
    end
  end
  -- AI redaction of a symlink also applies the rules of its target (display spans follow the name only)
  local real = not display_only and path and path ~= "" and link_target(vim.fs.normalize(path)) or nil
  for _, p in ipairs(M.providers()) do
    local srcs = {} ---@type string[]  paths the provider is asked about
    if p.spans and (not display_only or p.display) then
      if not p.match_path then
        srcs[1] = path or ""
      else
        if path and path ~= "" and p.match_path(path) then
          srcs[#srcs + 1] = path
        end
        if real and p.match_path(real) then
          srcs[#srcs + 1] = real
        end
      end
    end
    for _, src in ipairs(srcs) do
      local ok, spans = pcall(p.spans, src, lines, first_row, buf)
      local good = ok and (spans == nil or type(spans) == "table")
      for _, s in ipairs(good and spans or {}) do
        good = good and valid_span(s)
      end
      if good then
        for _, s in ipairs(spans or {}) do
          add(s.row - first_row + 1, s.col, s.end_col)
        end
      else
        -- fail closed: a broken provider must not let the secrets it should find through
        for i, l in ipairs(lines) do
          add(i, 0, #l)
        end
        if not failed[p.name] then
          failed[p.name] = true
          local why = ok and "returned invalid spans" or tostring(spans):match("^[^\n]*"):sub(1, 200)
          require("slop.core.log")
            .scope("secrets")
            .error("provider %s failed (%s): the lines it was given are redacted entirely", p.name, why)
        end
      end
    end
  end
  return by_row
end

local function merge(spans)
  table.sort(spans, function(a, b)
    return a[1] < b[1]
  end)
  local out = {}
  for _, s in ipairs(spans) do
    local last = out[#out]
    if last and s[1] <= last[2] then
      last[2] = math.max(last[2], s[2])
    else
      out[#out + 1] = { s[1], s[2] }
    end
  end
  return out
end

--- Buffer of a source (for the look-back of multi-line rules), if it is one.
---@param src string|integer|nil
---@return integer?
local function src_buf(src)
  if type(src) ~= "number" then
    return nil
  end
  return src == 0 and vim.api.nvim_get_current_buf() or src
end

--- All secret spans of `lines` (built-in rules + every provider whose match_path accepts the source),
--- merged per row and sorted. Rows are absolute (`first_row` + index). Blocked sources are not special-cased.
--- Buffer sources include private-key blocks that start before `first_row`.
---@param src string|integer|nil  path or buffer (effective path)
---@param lines string[]
---@param first_row? integer  0-based row of lines[1] (default 0)
---@param opts? {display?: boolean}  display = only providers with `display = true` (no built-in rules)
---@return slop.secrets.Span[]
function M.spans(src, lines, first_row, opts)
  ensure()
  first_row = first_row or 0
  local by_row = collect(to_path(src), lines, first_row, opts and opts.display, src_buf(src))
  local rows = vim.tbl_keys(by_row)
  table.sort(rows)
  local out = {}
  for _, i in ipairs(rows) do
    for _, s in ipairs(merge(by_row[i])) do
      out[#out + 1] = { row = first_row + i - 1, col = s[1], end_col = s[2] }
    end
  end
  return out
end

--- Redact lines. Blocked source -> every line replaced by the placeholder (n = #lines).
--- Buffer sources include private-key blocks that start before `first_row`.
---@param src string|integer|nil  path or buffer (effective path used for provider matching)
---@param lines string[]
---@param first_row? integer      0-based row of lines[1] in the source (default 0)
---@return string[] lines, integer n  number of redactions
function M.redact_lines(src, lines, first_row)
  ensure()
  local path = to_path(src)
  local ph = M.placeholder()
  if path and M.is_blocked(path) then
    return vim.tbl_map(function()
      return ph
    end, lines), #lines
  end
  local by_row = collect(path, lines, first_row or 0, false, src_buf(src))
  local out, n = {}, 0
  for i, l in ipairs(lines) do
    local spans = by_row[i]
    if spans then
      local parts, pos = {}, 0
      for _, s in ipairs(merge(spans)) do
        local a, b = math.max(s[1], pos), math.min(s[2], #l)
        if b > a then
          parts[#parts + 1] = l:sub(pos + 1, a)
          parts[#parts + 1] = ph
          pos = b
          n = n + 1
        end
      end
      parts[#parts + 1] = l:sub(pos + 1)
      out[i] = table.concat(parts)
    else
      out[i] = l
    end
  end
  return out, n
end

--- Redact detached text. A buffer supplies its effective path only: prompt rows have no correspondence
--- to buffer rows. For an actual buffer range, use redact_lines(buf, lines, first_row).
--- Blocked path -> the whole text becomes the placeholder.
---@param text string
---@param path? string|integer  path or buffer; nil = only built-in + path-independent providers
---@return string text, integer n
function M.redact_text(text, path)
  ensure()
  local p = to_path(path)
  if p and p ~= "" and M.is_blocked(p) then
    return M.placeholder(), 1
  end
  local lines, n = M.redact_lines(p, vim.split(text, "\n", { plain = true }), 0)
  return table.concat(lines, "\n"), n
end

local C_ESCAPES = { a = "\a", b = "\b", f = "\f", n = "\n", r = "\r", t = "\t", v = "\v", ["\\"] = "\\", ['"'] = '"' }

--- The C-quoted string that starts at `init` of `s`: git quotes a path with special characters this way
--- ("caf\303\251.txt", "we\"ird.txt": \a \b \f \n \r \t \v \\ \" and \NNN octal bytes).
---@param s string
---@param init integer
---@return string? value, integer? e  index of the closing quote; nil when `s` has no well-formed one there
local function c_unquote(s, init)
  if s:sub(init, init) ~= '"' then
    return nil
  end
  local out, i, n = {}, init + 1, #s
  while i <= n do
    local c = s:sub(i, i)
    if c == '"' then
      return table.concat(out), i
    elseif c ~= "\\" then
      out[#out + 1] = c
      i = i + 1
    elseif C_ESCAPES[s:sub(i + 1, i + 1)] then
      out[#out + 1] = C_ESCAPES[s:sub(i + 1, i + 1)]
      i = i + 2
    else
      local oct = s:match("^[0-3][0-7][0-7]", i + 1)
      if not oct then
        return nil
      end
      out[#out + 1] = string.char(tonumber(oct, 8))
      i = i + 4
    end
  end
  return nil
end

--- The path of a diff header line that git C-quoted (`--- "a/we\"ird.txt"`, `rename from "caf\303\251.txt"`).
---@param l string
---@param start string   pattern of what precedes the path
---@param prefix string  "a/" | "b/" | "" (inside the quotes)
---@return string?
local function quoted_path(l, start, prefix)
  local _, e = l:find(start)
  if not e then
    return nil
  end
  local v, q = c_unquote(l, e + 1)
  -- (after a name with a space git adds a TAB, see redact_diff())
  if v and (q == #l or (q == #l - 1 and l:sub(-1) == "\t")) and v:sub(1, #prefix) == prefix then
    return v:sub(#prefix + 1)
  end
  return nil
end

--- The old and the new path of a "diff --git" line, without their a/ and b/ prefixes; nil when it is none. A path
--- that git C-quoted (either side, the prefix is inside the quotes) is unquoted:
--- `diff --git "a/caf\303\251.txt" "b/caf\303\251.txt"` gives "café.txt" twice. Unquoted paths are split at the
--- first " b/" (a path that contains " b/" cannot be told apart: see redact_diff()'s `opts.path`).
---@param l string
---@return string? old, string? new
function M.diff_paths(l)
  local rest = l:match("^diff %-%-git (.+)$")
  if not rest then
    return nil
  end
  local a, b
  if rest:sub(1, 1) == '"' then
    local e
    a, e = c_unquote(rest, 1)
    if a and rest:sub(e + 1, e + 1) == " " then
      local tail = rest:sub(e + 2)
      if tail:sub(1, 1) == '"' then
        local v, q = c_unquote(tail, 1)
        b = v and q == #tail and v or nil
      else
        b = tail
      end
    end
  else
    -- (an unquoted name has no quote in it: git would have quoted it)
    local q = rest:find(' "', 1, true)
    local v, e = c_unquote(rest, q and q + 1 or 0)
    if v and e == #rest then
      a, b = rest:sub(1, q - 1), v
    end
  end
  if a and b and a:sub(1, 2) == "a/" and b:sub(1, 2) == "b/" then
    return a:sub(3), b:sub(3)
  end
  return l:match("^diff %-%-git a/(.-) b/(.+)$")
end

--- Rows protected in a full snapshot, before a recent-edit diff cuts both key markers off.
local function key_rows(lines)
  if lines then
    local rows = {}
    pem_spans(lines, function(i)
      rows[i] = true
    end)
    return rows
  end
end

--- A patch starts part way through a file. Was a key open there? Git reports marker positions in the blob,
--- not from the file on disk (which may have changed). nil means no blob was available.
local function open_key(markers, first)
  if not markers then
    return nil
  end
  local lo, hi = 1, #markers
  while lo <= hi do
    local mid = math.floor((lo + hi) / 2)
    if markers[mid].row < first then
      lo = mid + 1
    else
      hi = mid - 1
    end
  end
  return hi > 0 and markers[hi].open
end

--- Mask the leading run only: a marker mentioned in source code does not turn the rest of the file into a
--- key. For standalone patches without blob context require evidence of a base64 body, not just short words.
local function redact_fragment(lines, red, first, markers, ph)
  if first <= 1 then
    return
  end
  local open = open_key(markers, first)
  if open == false then
    return
  end
  local last = 0
  for i, l in ipairs(lines) do
    if find_marker(l, PEM_BEGIN) or find_marker(l, PEM_END) then
      break
    end
    local kind = key_kind(l, true)
    if not kind then
      break
    end
    open = open or kind == "body" or (#l >= 48 and kind == "weak")
    last = i
  end
  if open then
    for i = 1, last do
      if lines[i]:find("%S") then
        red[i] = ph
      end
    end
  end
end

--- Redact a unified git diff: sections of blocked files are omitted entirely (for renames/copies when EITHER side
--- is blocked: the "-" lines hold the old file's content), other content lines are redacted with that file's
--- providers. Each hunk is redacted as a whole (old side = context + "-" lines with the old path's rules, new side =
--- context + "+" lines), so multi-line rules such as PEM key bodies apply inside diffs. Hunk headers lose the text
--- after their closing "@@": git puts a line of the file there (the nearest "function" line), which no rule sees.
--- Paths that git C-quoted in the headers are unquoted (see diff_paths()); the header lines stay as they are.
--- `opts.root`: the directory the diff's paths are relative to (a repository's top level). With it, each path is
--- also matched as an absolute path: absolute and `~/` globs apply, and so do the rules of a symlink's target.
--- `opts.path`: the one file the whole diff is of (a diff made in memory, e.g. vim.text.diff() of two states of a
--- buffer). It is used for every section instead of what the headers say (a path with " b/" in it cannot be told
--- from a "diff --git a/… b/…" line), and for hunks that come without any header.
---@param diff string
---@param opts? {root?: string, path?: string, old_lines?: string[], new_lines?: string[], markers?: table}
---@return string diff, integer n
function M.redact_diff(diff, opts)
  ensure()
  -- (a table only: callers pass on multiple results, e.g. redact_diff(sanitize_diff(d)) gives a count here)
  opts = type(opts) == "table" and opts or {}
  local root = type(opts.root) == "string" and opts.root ~= "" and vim.fs.normalize(opts.root) or nil
  local fixed = type(opts.path) == "string" and opts.path ~= "" and opts.path or nil
  --- The path rules see: absolute below `root` (the diff header keeps the relative one).
  ---@param p string?  nil: a hunk before any file header
  ---@return string?
  local function full(p)
    if root and p and not (vim.startswith(p, "/") or p:match("^%a:[/\\]")) then
      return vim.fs.joinpath(root, p)
    end
    return p
  end
  local function blocked(p)
    return M.is_blocked(p) or M.is_blocked(full(p))
  end
  --- The note left in place of a section (an unquoted path may hold control characters).
  local function omitted(p)
    return ("[slop: diff of %s omitted]"):format((p:gsub("%c", "?")))
  end
  if fixed and blocked(fixed) then
    return omitted(fixed), 1
  end
  local out, n = {}, 0
  local path, old_path, skipping, in_hunk = fixed, fixed, false, false
  local hunk = {} ---@type {sign: string, body: string}[]
  local starts, blobs = {}, {}
  local protected = { ["-"] = key_rows(opts.old_lines), ["+"] = key_rows(opts.new_lines) }
  local ph = M.placeholder()
  local function count(str, needle)
    if needle == "" then
      return 0 -- an empty placeholder: find() would match at the same position forever
    end
    local c, init = 0, 1
    while true do
      local a, b = str:find(needle, init, true)
      if not a then
        return c
      end
      c, init = c + 1, b + 1
    end
  end

  local function side(keep)
    local idx, bodies = {}, {}
    for i, e in ipairs(hunk) do
      if e.sign == " " or e.sign == keep then
        idx[#idx + 1], bodies[#bodies + 1] = i, e.body
      end
    end
    local first = starts[keep] or 1
    local red = M.redact_lines(full(keep == "-" and old_path or path), bodies, math.max(0, first - 1))
    local rows = protected[keep]
    if not rows then
      redact_fragment(bodies, red, first, opts.markers and opts.markers[blobs[keep]], ph)
    end
    local res = {}
    for j, i in ipairs(idx) do
      res[i] = rows and rows[first + j - 1] and ph or red[j]
    end
    return res
  end

  local function flush()
    if #hunk == 0 then
      return
    end
    local old, new = side("-"), side("+")
    for i, e in ipairs(hunk) do
      if e.sign then
        local red = (e.sign == "-" and old[i]) or new[i]
        if e.sign == " " and red == e.body then
          red = old[i] -- an unchanged line of a renamed file: secret when either name's rules say so
        end
        if red ~= e.body then
          n = n + math.max(count(red, ph) - count(e.body, ph), 1)
        end
        out[#out + 1] = e.sign .. red
      else
        out[#out + 1] = e.body
      end
    end
    hunk = {}
  end

  for _, l in ipairs(vim.split(diff, "\n", { plain = true })) do
    local a, b = M.diff_paths(l)
    if b then
      flush()
      blobs, starts = {}, {}
      if fixed then
        a, b = fixed, fixed
      end
      path, old_path, in_hunk = b, a, false
      local omit = blocked(b) and b or (a ~= b and blocked(a) and a)
      skipping = omit ~= false
      out[#out + 1] = l
      if skipping then
        out[#out + 1] = omitted(omit)
        n = n + 1
      end
    elseif not skipping then
      if l:match("^@@") then
        flush()
        local from, to = l:match("^@@ %-(%d+),?%d* %+(%d+)")
        starts["-"], starts["+"] = tonumber(from), tonumber(to)
        in_hunk = true
        -- "@@ -8,5 +8,5 @@ Authorization: Bearer …": only the ranges are kept
        out[#out + 1] = l:match("^@@+ [%-+,%d ]+ @@+") or l:match("^@+")
      elseif not in_hunk then
        if vim.startswith(l, "index ") then
          blobs["-"], blobs["+"] = l:match("^index (%x+)%.%.(%x+)")
        end
        -- the old side of a rename/copy holds the OLD file's content: honour its block globs and rules too
        -- (git ends the ---/+++ names with a TAB when they contain a space; a name with a TAB in it is quoted)
        local pa = not fixed
          and (
            quoted_path(l, "^%-%-%- ", "a/")
            or quoted_path(l, "^rename from ", "")
            or quoted_path(l, "^copy from ", "")
            or l:match("^%-%-%- a/([^\t]+)")
            or l:match("^rename from (.+)$")
            or l:match("^copy from (.+)$")
          )
        if pa then
          old_path = pa
        end
        if pa and pa ~= path and blocked(pa) then
          skipping = true
          out[#out + 1] = omitted(pa)
          n = n + 1
        end
        local pb = not skipping and not fixed and (quoted_path(l, "^%+%+%+ ", "b/") or l:match("^%+%+%+ b/([^\t]+)"))
        if pb and pb ~= path then
          path = pb
          skipping = blocked(pb)
          if skipping then
            out[#out + 1] = omitted(pb)
            n = n + 1
          end
        end
        if not skipping then
          out[#out + 1] = l
        end
      else
        local sign, body = l:match("^([+%- ])(.*)$")
        if sign then
          hunk[#hunk + 1] = { sign = sign, body = body }
        else
          hunk[#hunk + 1] = { body = l } -- "\\ No newline at end of file" etc.
        end
      end
    end
  end
  flush()
  return table.concat(out, "\n"), n
end

--- Is any part of `range` in `buf` secret? range = { srow, scol, erow, ecol } (0-based, ecol exclusive);
--- nil = whole buffer. Blocked buffers are always cloaked, as are ranges inside private-key blocks.
---@param buf integer
---@param range? slop.Range
---@return boolean
function M.is_cloaked(buf, range)
  ensure()
  buf = buf == 0 and vim.api.nvim_get_current_buf() or buf
  local path = M.effective_path(buf)
  if M.is_blocked(path) then
    return true
  end
  local srow, scol, erow, ecol = 0, 0, vim.api.nvim_buf_line_count(buf) - 1, math.huge
  if range then
    srow, scol, erow, ecol = range[1], range[2], range[3], range[4]
  end
  srow = math.max(srow, 0)
  -- (the rows of the range only: collect() looks back for a key block that is open at its first row)
  local lines = vim.api.nvim_buf_get_lines(buf, srow, erow + 1, false)
  local by_row = collect(path, lines, srow, false, buf)
  for i, spans in pairs(by_row) do
    local row = srow + i - 1
    for _, s in ipairs(spans) do
      local lo = row == srow and scol or 0
      local hi = row == erow and ecol or math.huge
      if s[2] > lo and s[1] < hi then
        return true
      end
    end
  end
  return false
end

return M
