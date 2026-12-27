--- Minimal ACP (Agent Client Protocol v1) client: JSON-RPC over stdio to agents in config `ai.agents`.
--- OWNER: edit. See research/01-avante-acp.md §8.
---
--- * One long-lived client per agent name, spawned lazily on the first start()/new_session() and respawned on
---   demand after it exits (acp/client.lua, transport in acp/rpc.lua).
--- * Client capabilities advertised: fs.readTextFile ONLY. The default handler (`acp.read_text_file`) serves live
---   buffers first, redacts with core.secrets and refuses blocked paths (symlinks resolved; config
---   `secrets.agent_reads = "allow"` serves them with their secret values redacted) and binary files. No
---   write/terminal capabilities (agent requests for them get -32601).
--- * Permission requests without a turn handler go through `acp.decide()`: read/search/fetch/think allowed,
---   everything else rejected, always answering with the agent's own optionId. Decisions see the whole tool call:
---   the client merges every tool_call / tool_call_update of the session into the request's `toolCall`. A tool call
---   touching a blocked file is always rejected: with a permission the agent reads with its own tools, unredacted.
---@class slop.acp
local M = {}

local api = vim.api

---@class slop.acp.ClientOpts
---@field agent string                    name in config ai.agents
---@field config? slop.ai.AgentConfig     inline ai.acp or module override
---@field cwd? string                     default core.project.root()
---@field read_text_file? fun(params: {path: string, line?: integer, limit?: integer}): string?, (table|string)?
---@field read_outside_root? boolean      lift the project-root limit of reads (also ai.agents.<name>.read_outside_root)
---@field on_exit? fun(code: integer, stderr_tail: string)

local clients = {} ---@type table<string, slop.acp.Client>
local leave_au ---@type integer?

local function agent_config(name)
  local ok, cfg = pcall(function()
    return require("slop.config").get("ai").agents[name]
  end)
  return ok and type(cfg) == "table" and cfg or nil
end

local function ensure_leave()
  if leave_au then
    return
  end
  leave_au = api.nvim_create_autocmd("VimLeavePre", {
    group = require("slop.core.util").augroup("acp"),
    desc = "slop: stop ACP agents",
    callback = function()
      for _, c in pairs(clients) do
        c.state = "stopped"
        c:_kill_now()
      end
    end,
  })
end

--- Shared long-lived client per agent name (spawned lazily on first start()). A client whose agent config
--- (cmd/env/auth_method) changed is stopped and replaced; the other agent options (mode, read_outside_root, ...)
--- of a re-run setup() apply to the running client.
---@param opts slop.acp.ClientOpts|string
---@return slop.acp.Client
function M.client(opts)
  if type(opts) == "string" then
    opts = { agent = opts }
  end
  assert(type(opts.agent) == "string", "slop: acp.client needs opts.agent")
  local mod = require("slop.services.ai.acp.client")
  local cfg = opts.config or agent_config(opts.agent)
  local fresh = mod.new(opts.agent, cfg, opts)
  local cur = clients[opts.agent]
  if cur and cur.signature == fresh.signature and cur.state ~= "stopped" then
    cur.config = cfg
    return cur
  end
  if cur then
    cur:stop()
  end
  if not fresh._opts.cwd then
    local ok, root = pcall(function()
      return require("slop.core.project").root()
    end)
    fresh._opts.cwd = ok and root or vim.fn.getcwd()
  end
  clients[opts.agent] = fresh
  ensure_leave()
  return fresh
end

--- Existing client for an agent (no spawn).
---@param agent string
---@return slop.acp.Client?
function M.get(agent)
  return clients[agent]
end

---@return slop.acp.Client[]
function M.clients()
  local out = {}
  for _, c in pairs(clients) do
    out[#out + 1] = c
  end
  table.sort(out, function(a, b)
    return a.agent < b.agent
  end)
  return out
end

--- Stop every agent process.
function M.stop_all()
  for name, c in pairs(clients) do
    c:stop()
    clients[name] = nil
  end
end

-- fs/read_text_file ----------------------------------------------------------------------------------

local MAX_READ = 4 * 1024 * 1024

--- Normalize a path from an agent. Never with environment variables expanded: "$SLOP_API_KEY" would become the
--- key, and the path is quoted back to the agent in error messages.
---@param path string
---@return string
local function normalize(path)
  return vim.fs.normalize(path, { expand_env = false })
end

local function buffer_for(path)
  for _, b in ipairs(api.nvim_list_bufs()) do
    if api.nvim_buf_is_loaded(b) then
      local name = api.nvim_buf_get_name(b)
      if name ~= "" and normalize(name) == path then
        return b
      end
    end
  end
end

--- `path` with its symlinks resolved. A path that does not exist (a buffer that was never written) is resolved as far
--- as it exists: its directory may be reached through a link as well, like the root it is compared with.
---@param path string  normalized
---@return string
local function resolve(path)
  local real = vim.uv.fs_realpath(path)
  if real then
    return normalize(real)
  end
  local dir, rest = path, {}
  while true do
    local parent = vim.fs.dirname(dir)
    if not parent or parent == dir then
      return path
    end
    table.insert(rest, 1, vim.fs.basename(dir))
    dir = parent
    real = vim.uv.fs_realpath(dir)
    if real then
      return (normalize(real):gsub("/+$", "")) .. "/" .. table.concat(rest, "/")
    end
  end
end

--- Is `path` inside `root`? Symlinks are resolved for both, so a link can't escape the root.
---@param path string
---@param root string
---@return boolean
local function inside(path, root)
  local real = resolve(path)
  local base = resolve(normalize(root))
  base = base:gsub("/+$", "")
  return real == base or real:sub(1, #base + 1) == base .. "/"
end

--- May ACP agents read blocked files? Config `secrets.agent_reads` ("deny" default | "allow").
---@return boolean
local function blocked_reads_allowed()
  local ok, c = pcall(function()
    return require("slop.config").get("secrets")
  end)
  return ok and type(c) == "table" and c.agent_reads == "allow"
end

--- Is `path`, or the file it resolves to through symlinks, blocked by the secrets policy?
---@param secrets slop.secrets
---@param path string
---@param real? string  resolved path, when already known
---@return boolean
local function is_blocked(secrets, path, real)
  real = real or vim.uv.fs_realpath(path)
  return secrets.is_blocked(path) or (real ~= nil and secrets.is_blocked(real))
end

--- Redact the secret spans of a blocked file's lines. redact_lines() would replace every line of a blocked file;
--- with agent_reads = "allow" its secret values (cloak rules, private keys, token detectors) still go.
---@param secrets slop.secrets
---@param src string
---@param lines string[]
---@return string[]
local function redact_spans(secrets, src, lines)
  local ph = secrets.placeholder()
  local by_row = {}
  for _, s in ipairs(secrets.spans(src, lines, 0)) do
    by_row[s.row + 1] = by_row[s.row + 1] or {}
    table.insert(by_row[s.row + 1], s)
  end
  local out = {}
  for i, l in ipairs(lines) do
    local parts, pos = {}, 0
    for _, s in ipairs(by_row[i] or {}) do -- merged and sorted per row by spans()
      local a, b = math.max(s.col, pos), math.min(s.end_col, #l)
      if b > a then
        parts[#parts + 1] = l:sub(pos + 1, a)
        parts[#parts + 1] = ph
        pos = b
      end
    end
    parts[#parts + 1] = l:sub(pos + 1)
    out[i] = table.concat(parts)
  end
  return out
end

--- Do format-specific rules (a cloak rule for this file name) say what is secret in the file? Providers without
--- `match_path` (rules for any text) say nothing about a file's format.
---@param secrets slop.secrets
---@param path string
---@param real? string
---@return boolean
local function has_rules(secrets, path, real)
  for _, p in ipairs(secrets.providers()) do
    if p.spans and type(p.match_path) == "function" then
      for _, src in ipairs({ path, real }) do
        local ok, yes = pcall(p.match_path, src)
        if ok and yes then
          return true
        end
      end
    end
  end
  return false
end

-- lines that only hold a file's structure: brackets and separators, YAML document marks, PEM armour
local STRUCT = "^[%s%[%]{}%(%),;]*$"
local ARMOUR = "^%s*%-%-%-%-%-[%u%d ]+%-%-%-%-%-%s*$"

--- Is `value` no value at all (nothing, an opening bracket, a YAML block scalar mark)?
---@param value string
---@return boolean
local function structural(value)
  return value:find(STRUCT) ~= nil or value:find("^%s*[|>][%-+%d]*%s*$") ~= nil
end

--- What may be shown of a blocked file whose format no rule knows: its structure, never a value. A `key = value` /
--- `key: value` line keeps its key, a section header and brackets stay, every other text (values, list items,
--- comments, key material) becomes the placeholder. Coarse on purpose: what is a secret in such a file is unknown.
---@param lines string[]
---@param ph string
---@return string[]
local function redact_values(lines, ph)
  local out = {}
  for i, l in ipairs(lines) do
    local indent, body = l:match("^(%s*)(.-)%s*$")
    -- Include [section] / [[table]], excluding arrays with quoted or comma-separated values.
    local section = body:find("^%[%[?[%w_][^%[%],]*%]%]?$")
    if body == ph or l:find(STRUCT) or l:find(ARMOUR) or body == "---" or body == "..." or section then
      out[i] = l
    else
      -- what may stand before a key: a comment leader, YAML list dashes, `export`, an opening bracket
      local lead, rest = body:match("^([#;/%-%s{%[,]*)(.*)$")
      local exp = rest:match("^export%s+")
      if exp then
        lead, rest = lead .. exp, rest:sub(#exp + 1)
      end
      local key, sep, value = rest:match('^("[^"]*")(%s*[:=]%s*)(.*)$')
      if not key then
        key, sep, value = rest:match("^('[^']*')(%s*[:=]%s*)(.*)$")
      end
      if not key then
        key, sep, value = rest:match("^([%w_.%-/@$]+)(%s*[:=]%s*)(.*)$")
      end
      if not key then
        out[i] = indent .. lead .. (rest ~= "" and ph or "")
      elseif structural(value) then
        out[i] = l
      else
        out[i] = indent .. lead .. key .. sep .. ph
      end
    end
  end
  return out
end

--- Default `fs/read_text_file` handler: live buffer first (unsaved state), else disk; `line` is 1-based,
--- `limit` a line count. Redacted with core.secrets, by the rules of the name and (for a symlink) of its target.
--- Blocked paths are refused unless config `secrets.agent_reads = "allow"`: then they are served redacted by their
--- cloak rules, private keys and token detectors, and a blocked file without rules of its own keeps only its
--- structure (see redact_values). Paths outside `opts.root` (default core.project.root()) are refused unless
--- `opts.read_outside_root` is set; binary files are refused.
---@param params {path: string, line?: integer, limit?: integer}
---@param opts? {root?: string, read_outside_root?: boolean}
---@return string? text, table? err
function M.read_text_file(params, opts)
  opts = opts or {}
  local path = params and params.path
  if type(path) ~= "string" or path == "" then
    return nil, { code = -32602, message = "path is required" }
  end
  path = normalize(path)
  if path:sub(1, 1) ~= "/" and not path:match("^%a:[/\\]") then
    return nil, { code = -32602, message = "path must be absolute: " .. path }
  end
  if not opts.read_outside_root then
    local root = opts.root or require("slop.core.project").root()
    if not inside(path, root) then
      return nil, { code = -32603, message = "slop: reading outside the project root is refused: " .. path }
    end
  end
  local secrets = require("slop.core.secrets")
  -- a symlink with an innocent name must not expose a blocked file (globs and cloak rules match on names). The
  -- resolved name also is the one Nvim gives the buffer of a file below a linked directory.
  local real = resolve(path)
  local blocked = is_blocked(secrets, path, real)
  if blocked and not blocked_reads_allowed() then
    return nil, { code = -32603, message = "slop: reading this file is refused by the secrets policy: " .. path }
  end
  local lines
  local buf = buffer_for(path) or (real ~= path and buffer_for(real))
  if buf then
    if require("slop.services.ai.context").in_review(buf) then
      return nil, { code = -32603, message = "slop: pending inline review" }
    end
    lines = api.nvim_buf_get_lines(buf, 0, -1, false)
  else
    local stat = vim.uv.fs_stat(path)
    if not stat or stat.type ~= "file" then
      return nil, { code = -32002, message = "file not found: " .. path }
    end
    if stat.size > MAX_READ then
      return nil, { code = -32603, message = ("file too large (%d bytes): %s"):format(stat.size, path) }
    end
    local ok, read = pcall(vim.fn.readfile, path, "b")
    if not ok then
      return nil, { code = -32603, message = "cannot read " .. path }
    end
    lines = read
    for i, l in ipairs(lines) do
      lines[i] = l:gsub("\r$", "")
    end
    if lines[#lines] == "" then
      lines[#lines] = nil
    end
  end
  for _, l in ipairs(lines) do
    -- a NUL byte (readfile() and the API return it as NL): a binary file, whose bytes are no valid JSON text
    if l:find("\n", 1, true) then
      return nil, { code = -32603, message = "slop: binary file: " .. path }
    end
  end
  -- a link is redacted by the rules of its name and of the file it resolves to (rules match on names)
  local other = real ~= path and real or nil
  if blocked then
    -- only with secrets.agent_reads = "allow": redact_lines() would replace every line of a blocked file
    lines = redact_spans(secrets, path, lines)
    if other then
      lines = redact_spans(secrets, other, lines)
    end
    if not has_rules(secrets, path, other) then
      -- blocked by its name only: nothing says which of its values are secret, so none is shown
      lines = redact_values(lines, secrets.placeholder())
    end
  else
    lines = secrets.redact_lines(path, lines, 0)
    if other then
      lines = secrets.redact_lines(other, lines, 0)
    end
  end
  local first = math.max(1, tonumber(params.line) or 1)
  local last = #lines
  if tonumber(params.limit) then
    last = math.min(last, first + math.max(0, math.floor(params.limit)) - 1)
  end
  return table.concat(vim.list_slice(lines, first, last), "\n")
end

-- Permissions ----------------------------------------------------------------------------------------

M.default_policy = { allow = { "read", "search", "fetch", "think" } }

local PATH_KEYS = {
  path = true,
  file_path = true,
  filePath = true,
  filepath = true,
  file = true,
  filename = true,
  abs_path = true,
  absolute_path = true,
  notebook_path = true,
}

--- File paths a tool call refers to (locations, diff content, common rawInput keys).
---@param tc table
---@return string[]
function M.tool_paths(tc)
  local out = {}
  if type(tc) ~= "table" then
    return out
  end
  for _, loc in ipairs(type(tc.locations) == "table" and tc.locations or {}) do
    if type(loc) == "table" and type(loc.path) == "string" then
      out[#out + 1] = loc.path
    end
  end
  for _, c in ipairs(type(tc.content) == "table" and tc.content or {}) do
    if type(c) == "table" and c.type == "diff" and type(c.path) == "string" then
      out[#out + 1] = c.path
    end
  end
  local raw = tc.rawInput
  if type(raw) == "table" then
    for k, v in pairs(raw) do
      if PATH_KEYS[k] and type(v) == "string" then
        out[#out + 1] = v
      elseif (k == "paths" or k == "files") and type(v) == "table" then
        for _, p in ipairs(v) do
          if type(p) == "string" then
            out[#out + 1] = p
          end
        end
      end
    end
  end
  return out
end

--- Merge a tool call update into what is known about the call (ACP updates only carry the fields that changed).
--- An empty table in the update keeps the known one, and `locations` accumulate: every path the agent announced
--- for the call counts for the permission decision.
---@param known? table
---@param update? table
---@return table
function M.merge_tool_call(known, update)
  local out = vim.tbl_extend("force", {}, type(known) == "table" and known or {})
  for k, v in pairs(type(update) == "table" and update or {}) do
    if k == "locations" and type(v) == "table" and type(out.locations) == "table" then
      local seen, list = {}, {}
      for _, l in ipairs(vim.list_extend(vim.list_slice(out.locations), v)) do
        local key = type(l) == "table" and (tostring(l.path) .. ":" .. tostring(l.line)) or tostring(l)
        if not seen[key] then
          seen[key] = true
          list[#list + 1] = l
        end
      end
      out.locations = list
    elseif not (type(v) == "table" and next(v) == nil and type(out[k]) == "table") then
      out[k] = v
    end
  end
  return out
end

local function pick(options, verdict)
  local prefer = verdict == "allow" and { "allow_once", "allow_always" } or { "reject_once", "reject_always" }
  for _, kind in ipairs(prefer) do
    for _, o in ipairs(type(options) == "table" and options or {}) do
      if type(o) == "table" and o.kind == kind and o.optionId ~= nil then
        return o.optionId
      end
    end
  end
end

--- Decide a `session/request_permission` request. Returns the agent's own optionId (nil = answer "cancelled"),
--- the verdict and a human-readable reason. A tool call touching a blocked file (symlinks resolved) is rejected,
--- whatever its kind and also with config `secrets.agent_reads = "allow"`: a granted permission lets the agent use
--- its own tools (opencode asks before reading *.env, then reads the file itself), which slop cannot redact.
--- `agent_reads = "allow"` only lets slop's own fs/read_text_file serve blocked files, redacted.
---@param req {toolCall?: table, options?: table[]}
---@param policy? {allow?: string[], root?: string}
---@return string? option_id, "allow"|"reject" verdict, string reason
function M.decide(req, policy)
  policy = policy or M.default_policy
  local tc = type(req) == "table" and type(req.toolCall) == "table" and req.toolCall or {}
  local kind = type(tc.kind) == "string" and tc.kind or "other"
  local allowed = {}
  for _, k in ipairs(policy.allow or {}) do
    allowed[k] = true
  end
  local verdict, reason = "reject", ("tool kind '%s' is not allowed"):format(kind)
  if allowed[kind] then
    verdict, reason = "allow", ("tool kind '%s' is allowed"):format(kind)
    local secrets = require("slop.core.secrets")
    for _, p in ipairs(M.tool_paths(tc)) do
      if policy.root then
        if not p:match("^[/\\]") and not p:match("^%a:") then
          p = vim.fs.joinpath(policy.root, p)
        end
        p = normalize(p)
        if not inside(p, policy.root) then
          verdict, reason = "reject", "outside the project root"
          break
        end
      end
      if is_blocked(secrets, p) then
        verdict, reason = "reject", "blocked file: " .. p
        break
      end
    end
  end
  return pick(req and req.options, verdict), verdict, reason
end

-- Content blocks ---------------------------------------------------------------------------------------

---@param text string
---@return table
function M.text(text)
  return { type = "text", text = text }
end

---@param uri string
---@param text string
---@param mime? string
---@return table
function M.resource(uri, text, mime)
  return { type = "resource", resource = { uri = uri, text = text, mimeType = mime or "text/plain" } }
end

---@param uri string
---@param name? string
---@return table
function M.resource_link(uri, name)
  return { type = "resource_link", uri = uri, name = name or vim.fs.basename(uri) }
end

--- Concatenated text of a ContentBlock (text blocks; resource text), "" otherwise.
---@param block table?
---@return string
function M.block_text(block)
  if type(block) ~= "table" then
    return ""
  end
  if block.type == "text" and type(block.text) == "string" then
    return block.text
  end
  if block.type == "resource" and type(block.resource) == "table" and type(block.resource.text) == "string" then
    return block.resource.text
  end
  return ""
end

return M
