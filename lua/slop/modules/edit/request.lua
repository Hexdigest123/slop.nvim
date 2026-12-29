--- One edit request: region -> API conversation or ACP session -> replacement -> inline diff review.
---@class slop.edit.request_mod
local M = {}

local api = vim.api
local util = require("slop.core.util")
local ui = require("slop.modules.edit.ui")
local context = require("slop.modules.edit.context")

local function log()
  return require("slop.core.log").scope("edit")
end

---@type table<integer, slop.edit.Request>
M.active = {}
local next_id = 0

---@class slop.edit.RequestOpts
---@field buf integer
---@field range slop.Range                 0-based, charwise, end exclusive
---@field linewise boolean
---@field instruction string               text without the #preset token
---@field preset? slop.edit.Preset
---@field agent string
---@field backend slop.ai.Backend
---@field resolve fun(): slop.ai.Backend
---@field cfg table                        edit module config

---@class slop.edit.Request
---@field id integer
---@field buf integer
---@field range slop.Range
---@field linewise boolean
---@field instruction string
---@field preset? slop.edit.Preset
---@field sink "diff"|"float"|"scratch"
---@field agent string
---@field backend slop.ai.Backend
---@field resolve fun(): slop.ai.Backend
---@field messages? slop.ai.ChatMessage[]
---@field handle? slop.http.Handle
---@field cfg table
---@field state "new"|"starting"|"running"|"review"|"done"|"cancelled"|"failed"
---@field track slop.edit.Track?            follows the region while the request runs (edit.ui)
---@field status_id integer?
---@field status string
---@field message string
---@field started integer
---@field cancel_key string|false
---@field old_lines string[]
---@field diffs table[]
---@field tools table<string, table>
---@field session slop.acp.Session?
---@field diff slop.diff.Handle?
---@field private _spinner slop.Spinner?
---@field private _progress slop.Progress?
---@field private _finished boolean
---@field private _refining boolean
---@field private _busy boolean
---@field private _warned_write boolean
---@field private _ctx slop.edit.ReplaceCtx
---@field private _source table            source identity when the request started
---@field private _root string             context directory, including the original cwd fallback
---@field private _proposal? string[]      exact preview rows, independent of the original conflict baseline
---@field private _prefix? string          outside a characterwise replacement
---@field private _suffix? string
---@field private _route table             resolved destination, including named configurations
---@field private _generation integer      secrets policy used for the conversation
---@field private _embedded boolean
---@field private _skills table<string, true>  project skills this conversation has
---@field private _new_skills? slop.ai.Skill[]  those in the prompt that was built last
---@field private _limit? integer          first row of a verbose Git diff
---@field private _preview_eof boolean     the review previews deleting the region at the end of the buffer
local Request = {}
Request.__index = Request

local function get_line(buf, row)
  return api.nvim_buf_get_lines(buf, row, row + 1, false)[1] or ""
end

local function short(s, n)
  s = (s or ""):gsub("%s+", " ")
  -- by characters: a byte cut could end in half a multibyte character
  if vim.fn.strchars(s) > n then
    return vim.fn.strcharpart(s, 0, n - 1) .. "…"
  end
  return s
end

--- Does the region contain secrets? core.secrets.is_cloaked plus a full-buffer redaction pass (multi-line rules
--- such as PEM blocks only match with their surrounding lines).
---@param buf integer
---@param r slop.Range
---@param limit? integer
---@return boolean
function M.region_has_secrets(buf, r, limit)
  local secrets = require("slop.core.secrets")
  if secrets.is_cloaked(buf, r) then
    return true
  end
  local all = api.nvim_buf_get_lines(buf, 0, limit or -1, false)
  local red = secrets.redact_lines(buf, all, 0)
  for row = r[1], r[3] do
    if red[row + 1] ~= all[row + 1] then
      return true
    end
  end
  return false
end

local function source(buf)
  local path = require("slop.core.secrets").effective_path(buf)
  local name = api.nvim_buf_get_name(buf)
  -- A marker belongs to the source file. The cwd fallback can change with the current window.
  local absolute = path:sub(1, 1) == "/" or path:match("^%a:[/\\]")
  return {
    name = name,
    message = require("slop.services.ai.context").git_message(buf) and name or nil,
    path = path,
    target = vim.uv.fs_realpath(path) or path,
    marker = absolute and require("slop.core.project").find_root(path) or nil,
  }
end

local function destination(route)
  local ai = require("slop.services.ai")
  local named = type(route.api) == "string" and ai.provider(route.api)
    or (route.agent and not route.acp and ai.agent(route.agent))
  return { route = route, named = named }
end

local function region_error(buf, r, limit, proposal)
  -- Nvim accepts negative indices relative to EOF; Edit ranges are absolute. Validate
  -- the same coordinates that the secrets and Git boundary checks see.
  if
    r[1] < 0
    or r[3] < r[1]
    or r[3] >= api.nvim_buf_line_count(buf)
    or r[2] < 0
    or r[4] < 0
    or (r[1] == r[3] and r[2] > r[4])
    or r[2] > #get_line(buf, r[1])
    or r[4] > #get_line(buf, r[3])
  then
    return "the region is outside the current buffer"
  end
  if limit and r[3] >= limit then
    return "select only the Git message, above the scissors or verbose diff"
  end
  if M.region_has_secrets(buf, r, limit) then
    -- Refine sends the redacted conversation and instruction. A credential in the model's
    -- own proposal can be removed this way. Never extend this exception to a user edit.
    if proposal and vim.deep_equal(proposal, api.nvim_buf_get_lines(buf, r[1], r[3] + 1, true)) then
      return nil
    end
    return "the region contains secrets: refusing to send it (the replacement would destroy them)"
  end
end

-- A follow-up replays the original prompt (including attachments) or continues its ACP session.
-- A policy change can invalidate that entire conversation, even when today's buffer looks safe.
function Request:_policy_error()
  local secrets = require("slop.core.secrets")
  if not util.buf_valid(self.buf) then
    return "the source buffer was closed"
  elseif secrets.is_blocked(self.buf) then
    return "this buffer is blocked by the secrets policy: nothing is sent"
  elseif not vim.deep_equal(self._source, source(self.buf)) then
    return "the source file or project changed; start a new edit"
  end
  -- Changing the agent for new edits must not retarget or cancel a session already opening.
  -- Check its original provider settings on startup; check the current route on refinement.
  local initial = self.state == "starting" and self.backend
  if
    self._generation ~= secrets.generation() or not vim.deep_equal(self._route, destination(initial or self.resolve()))
  then
    return "the configuration, provider or secrets policy changed; start a new edit"
  end
end

--- The review keys for core.ui.diff from config `keymaps.diff`: a table of keys, or `false` for no key at all (the
--- diff takes both; without a table it uses its defaults).
---@param cfg table
---@return table<string, string|false>|false|nil
function M.diff_keys(cfg)
  local keys = util.tbl_get(cfg, "keymaps", "diff")
  if keys == false or type(keys) == "table" then
    return keys
  end
  return nil
end

---@param o slop.edit.RequestOpts
---@return slop.edit.Request
function M.new(o)
  next_id = next_id + 1
  local cancel = util.tbl_get(o.cfg, "keymaps", "cancel")
  return setmetatable({
    id = next_id,
    buf = o.buf,
    range = o.range,
    linewise = o.linewise,
    instruction = o.instruction,
    preset = o.preset,
    sink = o.preset and o.preset.sink or "diff",
    agent = o.agent,
    backend = o.backend,
    resolve = o.resolve,
    cfg = o.cfg,
    state = "new",
    status = "starting",
    message = "",
    started = vim.uv.now(),
    cancel_key = type(cancel) == "string" and cancel or false,
    diffs = {},
    tools = {},
    _skills = {},
    _finished = false,
    _refining = false,
  }, Request)
end

---@return string
function Request:label()
  local p = self.preset and ("#" .. self.preset.name .. " ") or ""
  return short(p .. require("slop.core.secrets").redact_text(self.instruction, self.buf), 60)
end

function Request:_progress_start()
  local spinner = require("slop.core.ui.spinner")
  self._spinner = spinner.new({
    on_tick = function(frame)
      if self.state ~= "starting" and self.state ~= "running" then
        return
      end
      ui.render_status(self, frame)
    end,
  })
  self._spinner:start()
  self._progress = spinner.progress({
    title = "slop edit",
    message = self.agent .. ": " .. self.status,
    source = "slop",
    on_cancel = function()
      self:cancel()
    end,
  })
  if self._finished then
    self:_progress_stop("cancel", "cancelled")
    return
  end
  if not self._busy then
    self._busy = true
    pcall(function()
      vim.bo[self.buf].busy = vim.bo[self.buf].busy + 1
    end)
  end
end

function Request:_progress_stop(status, msg)
  if self._spinner then
    self._spinner:stop()
    self._spinner = nil
  end
  local progress = self._progress
  self._progress = nil
  if self._busy then
    self._busy = false
    pcall(function()
      if api.nvim_buf_is_valid(self.buf) then
        vim.bo[self.buf].busy = math.max(0, vim.bo[self.buf].busy - 1)
      end
    end)
  end
  if progress then
    progress:finish(status, msg) -- a Progress handler may start a refinement
  end
end

--- Current region (linewise regions are whole lines); nil when it was deleted.
---@return slop.Range?
function Request:region()
  return ui.range(self.track)
end

--- Track the current range separately from the original text sent to the model.
---@param r slop.Range
function Request:_track(r)
  ui.untrack(self.track)
  self.range = r
  self.track = ui.track(self.buf, r, self.linewise, { hl = "SlopEditRegion" })
end

--- Remember the first prompt's region and its surroundings for whole-file ACP diffs.
---@param r slop.Range
function Request:_snapshot(r)
  local buf = self.buf
  self:_track(r)
  self.old_lines = util.range_text(buf, r)
  local lc = api.nvim_buf_line_count(buf)
  self._ctx = {
    path = vim.fs.normalize(api.nvim_buf_get_name(buf), { expand_env = false }),
    old_text = table.concat(self.old_lines, "\n"),
  }
  if not self._limit or self._limit == lc then
    self._ctx.file_before = table.concat(api.nvim_buf_get_text(buf, 0, 0, r[1], r[2], {}), "\n")
    local after = api.nvim_buf_get_text(buf, r[3], r[4], lc - 1, #get_line(buf, lc - 1), {})
    self._ctx.file_after = table.concat(after, "\n")
  end
end

--- The agent took a while to start or to open the session, and the buffer may have changed since start(): the
--- prompt is about the region as it is now (its text, its lines, what stands around it), not as it was then.
---@return string? err  why nothing can be sent anymore
function Request:_resync()
  local buf = self.buf
  local unsafe = self:_policy_error()
  if unsafe then
    return unsafe
  end
  local r = self:region()
  if not r then
    return "the region was deleted before the request could be sent"
  end
  self._limit = context.git_limit(buf)
  unsafe = region_error(buf, r, self._limit)
  if unsafe then
    return unsafe
  end
  self:_snapshot(r)
  return nil
end

---@param status string
function Request:_set_status(status)
  status = short(status, 100) -- tool titles may contain command output, including line breaks
  if status == self.status then
    return
  end
  self.status = status
  if self._progress then
    self._progress:update(self.agent .. ": " .. status)
  end
end

--- The project skills `text` names, unless an earlier turn sent them (the conversation is continued or replayed).
---@param text string
---@return string? section
function Request:_skill_section(text)
  local skills = require("slop.services.ai.context.skills")
  local found, problems = skills.find(text, self._root, self._skills)
  if #problems > 0 then
    log().notify(table.concat(problems, "\n"), vim.log.levels.WARN)
  end
  self._new_skills = found
  return #found > 0 and skills.render(found, self.session ~= nil) or nil
end

--- Build the first prompt (redacted).
---@param embedded boolean
---@return table[] blocks
function Request:_build_prompt(embedded)
  local secrets = require("slop.core.secrets")
  local prompt = require("slop.modules.edit.prompt")
  local buf, r = self.buf, self.range
  self._embedded = embedded
  local root = self._root
  local path = vim.fs.normalize(api.nvim_buf_get_name(buf), { expand_env = false })
  local rel = path
  if path ~= "" and vim.startswith(path, root .. "/") then
    rel = path:sub(#root + 2)
  end
  local n = tonumber(self.cfg.surrounding) or 50
  local lc = self._limit or api.nvim_buf_line_count(buf)
  local b0 = math.max(0, r[1] - n)
  local before = secrets.redact_lines(buf, api.nvim_buf_get_lines(buf, b0, r[1], false), b0)
  local after =
    secrets.redact_lines(buf, api.nvim_buf_get_lines(buf, r[3] + 1, math.min(lc, r[3] + 1 + n), false), r[3] + 1)
  if not self.linewise then
    local first, last = get_line(buf, r[1]), get_line(buf, r[3])
    local prefix, suffix = first:sub(1, r[2]), last:sub(r[4] + 1)
    if prefix ~= "" then
      before[#before + 1] = (secrets.redact_text(prefix, buf))
    end
    if suffix ~= "" then
      table.insert(after, 1, (secrets.redact_text(suffix, buf)))
    end
  end
  local region = vim.split((secrets.redact_text(table.concat(self.old_lines, "\n"), buf)), "\n", { plain = true })

  local files = context.attachments(self.instruction, root, self._source.message)
  local loaded = self.session and self.session.client:reads_rules(root) or nil
  local rules = context.rules(root, self.cfg.rules_files or {}, self._source.message, loaded)
  local diags = (self.preset and self.preset.diagnostics) and context.diagnostics(buf, r[1], r[3]) or nil
  local blocks = prompt.build({
    sink = self.sink,
    path = path,
    rel = rel,
    filetype = vim.bo[buf].filetype,
    srow = r[1],
    erow = r[3],
    scol = not self.linewise and r[2] or nil,
    ecol = not self.linewise and r[4] or nil,
    region = region,
    before = before,
    after = after,
    instruction = prompt.instruction(self.preset, self.instruction),
    rules = rules,
    skills = self:_skill_section(self.instruction),
    files = files,
    diagnostics = diags,
    embedded = embedded,
  })
  return blocks
end

--- Start: validate, mark the region, open a session on the long-lived agent and send the prompt.
---@return boolean ok, string? err
function Request:start()
  local config = require("slop.config")
  local errors = {}
  -- A bad preset in a later setup() does not invalidate the provider of an otherwise valid edit.
  if #config.errors("edit") > 0 then
    require("slop.services.ai.backend").schema("edit", self.cfg, config.checker("edit.", errors))
  end
  if not config.enabled("edit") or #config.errors("ai") > 0 or #errors > 0 then
    return false, "AI is disabled or misconfigured (see :checkhealth slop)"
  end
  local buf, r = self.buf, self.range
  local secrets = require("slop.core.secrets")
  if not util.buf_valid(buf) then
    return false, "invalid buffer"
  end
  if secrets.is_blocked(buf) then
    return false, "this buffer is blocked by the secrets policy: nothing is sent"
  end
  self._limit = context.git_limit(buf)
  local unsafe = region_error(buf, r, self._limit)
  if unsafe then
    return false, unsafe
  end
  if self.sink == "diff" and not vim.bo[buf].modifiable then
    return false, "buffer is not modifiable"
  end
  self._source = source(buf)
  self._root = context.root(buf)
  self._generation = secrets.generation()
  self._route = vim.deepcopy(destination(self.backend))
  self:_snapshot(r)
  local tick = api.nvim_buf_get_changedtick(buf)
  self.state = "starting"
  M.active[self.id] = self
  require("slop.core.events").emit("edit", "Start", { id = self.id, buf = buf, agent = self.agent })
  if self.state == "starting" then
    self:_progress_start()
  end
  if self.state ~= "starting" then
    return false, "edit cancelled before sending"
  end

  if self.backend.provider == "api" then
    -- SlopEditStart handlers can change the source before an API request, too.
    if not util.buf_valid(buf) or tick ~= api.nvim_buf_get_changedtick(buf) then
      local gone = self:_resync()
      if gone then
        self:_fail(gone)
        return false, gone
      end
    end
    self.messages = {}
    local ok, blocks = pcall(self._build_prompt, self, false)
    if not ok then
      self:_fail("building the prompt failed: " .. tostring(blocks))
    else
      self:_send(blocks)
    end
    return self.state ~= "cancelled"
  end
  local acp = require("slop.services.ai.acp")
  local client = acp.client({ agent = self.backend.agent, config = self.backend.acp })
  self:_set_status(client.state == "ready" and "opening session" or "starting agent")
  if self.state ~= "starting" then
    return false, "edit cancelled before opening the session"
  end
  local opts = {
    cwd = self._root,
    is_active = function()
      return self.state == "starting"
    end,
  }
  if self._source.message then
    -- A read starting in the middle of the staged diff has no scissors or file header to detect.
    opts.read_text_file = function(params, policy)
      if context.is_message(params.path, self._root, self._source.message) then
        return nil, "use the Git message supplied in the prompt"
      end
      return acp.read_text_file(params, policy)
    end
  end
  client:new_session(opts, function(session, err)
    if self.state ~= "starting" then
      if session then
        session:close()
      end
      return
    end
    if not session then
      self:_fail(err or "cannot start the agent")
      return
    end
    self.session = session
    local gone = self:_resync()
    if gone then
      self:_fail(gone)
      return
    end
    local caps = client.capabilities or {}
    local embedded = type(caps.promptCapabilities) == "table" and caps.promptCapabilities.embeddedContext == true
    local ok, blocks = pcall(self._build_prompt, self, embedded)
    if not ok then
      self:_fail("building the prompt failed: " .. tostring(blocks))
      return
    end
    self:_send(blocks)
  end)
  return true
end

---@param blocks table[]
function Request:_send(blocks)
  if self._finished then
    return
  end
  local unsafe = self:_policy_error()
  if unsafe then
    self:_fail(unsafe)
    return
  end
  self.state = "running"
  self.message = ""
  self.diffs = {}
  self:_set_status("waiting for " .. self.agent)
  if self._finished then
    return -- a Progress handler cancelled this turn
  end
  local added = self._new_skills or {}
  self._new_skills = nil
  for _, skill in ipairs(added) do
    self._skills[skill.key] = true
  end
  if #added > 0 then
    log().notify("using skill " .. require("slop.services.ai.context.skills").label(added), vim.log.levels.INFO)
  end
  local function cancelled()
    return self.state ~= "running"
  end
  local function done(stop, err)
    self.handle = nil
    -- an error while applying the answer must still finish the request (else it stays listed forever)
    local ok, e = pcall(self._on_done, self, stop, err)
    if not ok then
      self:_fail("applying the answer failed: " .. tostring(e), true)
    end
  end
  if self.messages then
    -- Non-embedded prompts include @files in the text. Replay the original region and answers on refine.
    table.insert(self.messages, { role = "user", content = blocks[1].text })
    local ok, handle = pcall(require("slop.core.registry").service("ai").chat, {
      source = "edit",
      is_cancelled = cancelled,
      progress_id = self._progress and self._progress.id,
      provider = self.backend.api,
      messages = vim.list_slice(self.messages),
      max_tokens = 4096,
      timeout = 60000,
      on_done = function(text, err)
        if self.state ~= "running" then
          return
        end
        self.handle = nil
        self.message = text or ""
        if not err then
          local safe = require("slop.core.secrets").redact_text(self.message, self.buf)
          table.insert(self.messages, { role = "assistant", content = safe })
        end
        done("end_turn", err)
      end,
    })
    if not ok then
      self:_fail(tostring(handle))
    elseif self.state == "running" then
      self.handle = handle
    end
    return
  end
  local handle = require("slop.services.ai").dispatch(
    "chat",
    {
      source = "edit",
      progress_id = self._progress and self._progress.id,
      is_cancelled = cancelled,
    },
    self.agent,
    nil,
    function(stop, _, err)
      done(stop, err)
    end,
    function(finish, report)
      report.model = self.session.model
      -- Keep the session open across refinements; each turn owns its event pair.
      self.session:prompt(blocks, {
        on_update = function(u)
          self:_on_update(u)
        end,
        on_permission = function(req, respond)
          self:_on_permission(req, respond)
        end,
        on_done = function(stop, err, usage)
          report.model, report.usage = self.session.model, usage
          if stop == "cancelled" then
            err = { kind = "cancelled", message = "cancelled" }
          elseif not err and stop == "refusal" then
            err = { kind = "acp", message = "the agent refused the request" }
          elseif not err and (stop == "max_tokens" or stop == "max_turn_requests" or stop == "length") then
            err = { kind = "truncated", message = ("the answer was truncated (%s)"):format(stop) }
          elseif not err and stop and stop ~= "end_turn" then
            err = { kind = "acp", message = "agent stopped: " .. tostring(stop) }
          end
          finish(stop, nil, err)
        end,
      })
      return {
        cancel = function()
          self.session:cancel()
          finish("cancelled", nil, { kind = "cancelled", message = "cancelled" })
        end,
      }
    end
  )
  if self.state == "running" then
    self.handle = handle
  end
end

---@param u table
function Request:_on_update(u)
  if self.state ~= "running" then
    return
  end
  local acp = require("slop.services.ai.acp")
  local kind = u.sessionUpdate
  if kind == "agent_message_chunk" then
    self.message = self.message .. acp.block_text(u.content)
    self:_set_status("writing")
  elseif kind == "agent_thought_chunk" then
    self:_set_status("thinking")
  elseif kind == "tool_call" or kind == "tool_call_update" then
    local id = u.toolCallId or "?"
    local tc = acp.merge_tool_call(self.tools[id], u)
    self.tools[id] = tc
    -- (whatever the agent sends in these fields: only strings are shown)
    local title = type(tc.title) == "string" and tc.title or type(tc.kind) == "string" and tc.kind or "tool"
    local st = type(tc.status) == "string" and tc.status or nil
    self:_set_status(st and st ~= "pending" and st ~= "in_progress" and (title .. " (" .. st .. ")") or title)
    if tc.kind == "edit" and st == "completed" and not self._warned_write then
      for _, p in ipairs(acp.tool_paths(tc)) do
        if vim.fs.normalize(p, { expand_env = false }) == self._ctx.path then
          self._warned_write = true
          log().warn(
            "agent %s modified %s itself (configure it to ask for permissions); slop only applies its replacement",
            self.agent,
            p
          )
          break
        end
      end
    end
  elseif kind == "plan" and type(u.entries) == "table" then
    local done = 0
    for _, e in ipairs(u.entries) do
      if type(e) == "table" and e.status == "completed" then
        done = done + 1
      end
    end
    self:_set_status(("plan %d/%d"):format(done, #u.entries))
  end
end

---@param req table
---@param respond fun(option_id: string|nil)
function Request:_on_permission(req, respond)
  local acp = require("slop.services.ai.acp")
  local policy = self.cfg.permissions or acp.default_policy
  -- req.toolCall only carries changed fields: decide on everything announced for the call (the client merges its
  -- own view already; merging ours too is harmless)
  local tc = type(req.toolCall) == "table" and req.toolCall or {}
  tc = acp.merge_tool_call(tc.toolCallId ~= nil and self.tools[tc.toolCallId] or nil, tc)
  if self._source.message then
    for _, path in ipairs(acp.tool_paths(tc)) do
      if context.is_message(path, self._root, self._source.message) then
        policy = { allow = {} }
        break
      end
    end
  end
  local id, verdict, reason = acp.decide(vim.tbl_extend("force", {}, req, { toolCall = tc }), policy)
  if verdict == "reject" then
    for _, c in ipairs(type(tc.content) == "table" and tc.content or {}) do
      if type(c) == "table" and c.type == "diff" then
        self.diffs[#self.diffs + 1] = c
      end
    end
    self:_set_status("rejected: " .. (tc.title or tc.kind or "tool"))
  end
  log().debug("permission %s -> %s (%s)", tc.title or tc.kind or "?", tostring(id), reason)
  respond(id)
end

---@param stop string?
---@param err table?
function Request:_on_done(stop, err)
  if self.state ~= "running" then
    return
  end
  if stop == "cancelled" or (type(err) == "table" and err.kind == "cancelled") then
    self.state = "cancelled"
    self:_finish("cancelled")
    return
  end
  if err then
    -- The API service withholds incomplete replacements from the success path. Keep the
    -- fragment out of error inspection, logs and conversation history.
    if self.messages and type(err) == "table" and err.kind == "truncated" then
      if type(err.partial) == "string" then
        self.message = err.partial
      end
      self:_fail(type(err.message) == "string" and err.message or "the API answer was truncated", true)
      return
    end
    -- (an agent's error object is not always well-formed: `message` may be missing or no string)
    local msg = type(err) == "table" and type(err.message) == "string" and err.message or vim.inspect(err)
    if type(err) == "table" and type(err.stderr) == "string" and err.stderr ~= "" then
      msg = msg .. "\n" .. err.stderr
    end
    self:_fail(msg, true)
    return
  end
  self:_complete()
end

function Request:_complete()
  local replacement = require("slop.modules.edit.replacement")
  local secrets = require("slop.core.secrets")
  local title = ("slop %s: %s"):format(self.agent, self:label())
  if self.sink == "float" then
    if vim.trim(self.message) == "" then
      self:_fail("the agent returned no answer")
      return
    end
    self.state = "done"
    self:_progress_stop("success", "done")
    ui.clear(self)
    if not ui.show_float(title, self.message) then
      -- the user is typing somewhere: the float would take their keys (and close an open prompt)
      log().notify("the answer is ready: it opens when you are back in Normal mode", vim.log.levels.INFO)
    end
    self:_finish("explained")
    return
  end
  local text, src = replacement.extract(self.message, self._ctx, self.diffs)
  if not text then
    self:_fail(src, true)
    return
  end
  if src ~= "tag" then
    log().info(
      "the agent ignored the replacement protocol; using its %s",
      src == "diff" and "proposed edit" or "last code block"
    )
  end
  if self.sink == "scratch" then
    self.state = "done"
    self:_progress_stop("success", "done")
    ui.clear(self)
    local lines = replacement.validate(text, { old_text = "", linewise = true, placeholder = secrets.placeholder() })
      or vim.split(text, "\n", { plain = true })
    local name = ("edit/%s-%d"):format(self.preset and self.preset.name or "result", self.id)
    local _, shown = ui.show_scratch(
      name,
      lines,
      -- the source buffer may have been wiped while the agent worked: the result is still worth showing
      util.buf_valid(self.buf) and vim.bo[self.buf].filetype or nil,
      { enter = true }
    )
    if not shown then
      log().notify(
        ("the result is ready (slop://%s): it opens when you are back in Normal mode"):format(name),
        vim.log.levels.INFO
      )
    end
    self:_finish("scratch")
    return
  end
  local lines, verr = replacement.validate(text, {
    old_text = self._ctx.old_text,
    linewise = self.linewise,
    placeholder = secrets.placeholder(),
  })
  if not lines then
    self:_fail(verr, true)
    return
  end
  local buf = self.buf
  local r = util.buf_valid(buf) and self:region() or nil
  local readable, current = pcall(function()
    if r and self.linewise then
      return api.nvim_buf_get_lines(buf, r[1], r[3] + 1, true)
    end
    return r and util.range_text(buf, r)
  end)
  if not r or not readable then
    self:_fail("the region was deleted while the request was running; the answer is in a scratch buffer", true)
    return
  end
  if not vim.bo[buf].modifiable then
    self:_fail("the buffer is not modifiable anymore; the answer is in a scratch buffer", true)
    return
  end
  local limit = context.git_limit(buf)
  if (limit and r[3] >= limit) or not vim.deep_equal(self._source, source(buf)) or secrets.is_blocked(buf) then
    self:_fail("the source changed or is now blocked; the answer is in a scratch buffer", true)
    return
  end
  local conflict = not vim.deep_equal(current, self.old_lines)
  local new_full
  if self.linewise then
    new_full = lines
  else
    local prefix = get_line(buf, r[1]):sub(1, r[2])
    local suffix = get_line(buf, r[3]):sub(r[4] + 1)
    self._prefix, self._suffix = prefix, suffix
    new_full = vim.split(prefix .. table.concat(lines, "\n") .. suffix, "\n", { plain = true })
  end
  ui.clear(self)
  self.state = "review"
  -- for refine: where the region is now, and whether the preview deletes it at the end of the buffer (the diff
  -- reports that empty preview on the line above it)
  self.range = r
  self._proposal = new_full
  self._preview_eof = #new_full == 0 and r[1] > 0 and r[3] == api.nvim_buf_line_count(buf) - 1
  local diff = require("slop.core.ui.diff")
  ui.before_preview(buf, r, new_full)
  self.diff = diff.show(buf, { r[1], r[3] + 1 }, new_full, {
    keymaps = M.diff_keys(self.cfg),
    title = title,
    conflict = conflict,
    on_refine = self.sink == "diff" and function()
      self:refine_prompt()
    end or nil,
    on_done = function(result)
      if self._refining then
        return
      end
      self:_finish(result)
    end,
  })
  if conflict then
    log().warn("the region changed while %s was working: review the diff before accepting", self.agent)
  elseif self.cfg.apply == "auto" and self.diff:is_active() then
    self.diff:accept_all()
  end
  -- Progress callbacks can cancel, change or reload the source synchronously.
  -- Publish success only after the checked coordinates have been consumed.
  self:_progress_stop("success", "review")
end

--- Can the shown review be refined? Says why not: refining withdraws the diff first, so it must be known beforehand
--- that the agent can answer, that the buffer can be changed and where the region is.
---@return boolean
function Request:_can_refine()
  if self._finished and self.diff and self.diff:is_active() then
    -- (its review could not be closed when the request ended, see _finish(): the refine key is still mapped there)
    local msg = "refine: this edit is over, its review was only left open; accept or reject the hunks"
    log().notify(msg, vim.log.levels.WARN)
    return false
  end
  if self.state ~= "review" or self._finished or not self.diff or not self.diff:is_active() then
    return false
  end
  if not self.messages and not (self.session and self.session:is_open()) then
    log().notify(
      "refine: the agent session of this edit is gone (the agent was restarted or stopped); "
        .. "accept or reject the diff and start a new edit",
      vim.log.levels.WARN
    )
    return false
  end
  if not util.buf_valid(self.buf) or not vim.bo[self.buf].modifiable then
    log().notify("refine: the buffer is not modifiable", vim.log.levels.WARN)
    return false
  end
  local rows = self.diff:range() -- (brings the review up to date with the last changes, which may end it)
  if self._finished or not self.diff:is_active() then
    return false -- (the diff said why)
  end
  if not rows then
    -- a formatter or a filter rewrote its lines: the diff still knows its hunks, but not the rows the withdrawn
    -- region would have (what the agent is asked about again)
    log().notify(
      "refine: another change rewrote the lines of this review, its region is not known any more; "
        .. "undo that change, or accept or reject the hunks",
      vim.log.levels.WARN
    )
    return false
  end
  local unsafe = self:_policy_error()
  if not unsafe and rows[2] > rows[1] then
    local last = rows[2] - 1
    local range = { rows[1], 0, last, #get_line(self.buf, last) }
    unsafe = region_error(self.buf, range, context.git_limit(self.buf), self._proposal)
    if
      not self.linewise
      and (
        not vim.startswith(get_line(self.buf, rows[1]), self._prefix)
        or not vim.endswith(get_line(self.buf, last), self._suffix)
      )
    then
      unsafe = "text outside the selection changed; start a new edit"
    end
  end
  if unsafe then
    log().notify("refine: " .. unsafe, vim.log.levels.WARN)
    return false
  end
  return true
end

--- Open the refine prompt for a request in review.
function Request:refine_prompt()
  if not self:_can_refine() then
    return
  end
  local r = self.diff:range()
  require("slop.core.ui.input").open({
    title = ("Refine · %s"):format(self.agent),
    anchor = r and { buf = self.buf, row = r[1], end_row = math.max(r[1], r[2] - 1) } or nil,
    history = "edit",
    history_filter = function(text)
      if not self:_policy_error() then
        return require("slop.core.secrets").redact_text(text, self.buf)
      end
    end,
    triggers = { "@" },
    footer = "<C-s> submit · <Esc> cancel · @file",
    complete = function(lead)
      return context.complete(lead, {}, self._root)
    end,
    on_submit = function(text, created_root)
      -- Writing prompt history can make the original cwd a marked project
      -- when project.dir itself is a root marker. Keep all other checks.
      if created_root == self._root and not self._source.marker and util.buf_valid(self.buf) then
        if source(self.buf).marker == created_root then
          self._source.marker = created_root
        end
      end
      self:refine(text)
    end,
  })
end

--- Ask the same session for a new replacement of the original region.
---@param text string
---@return boolean
function Request:refine(text)
  if not self:_can_refine() then
    return false
  end
  local hr = self.diff:range()
  if not hr then
    return false
  end
  local buf = self.buf
  local built, blocks = pcall(function()
    local files = context.attachments(text, self._root, self._source.message)
    local skills = self:_skill_section(text)
    return require("slop.modules.edit.prompt").refine(text, self.sink, buf, files, self._embedded, skills)
  end)
  if not built then
    log().notify("refine: building the prompt failed: " .. tostring(blocks), vim.log.levels.ERROR)
    return false
  end
  local lc = api.nvim_buf_line_count(buf)
  self._refining = true
  -- (reject_all answers false and the reason when the buffer could not be changed; pcall for whatever else fails)
  local ok, withdrawn, why = pcall(self.diff.reject_all, self.diff)
  self._refining = false
  if not ok or withdrawn == false then
    local reason = tostring(not ok and withdrawn or why or "the buffer could not be changed")
    log().notify("refine: the shown diff could not be withdrawn: " .. (reason:gsub("\n.*", "")), vim.log.levels.ERROR)
    if not self.diff:is_active() then
      -- the review went down with it: nothing would report this request as done anymore
      self:_finish("failed")
    end
    return false
  end
  self.diff = nil
  self._proposal = nil
  -- the restored region ends where the preview ended, moved by the lines the reject brought back (this also covers
  -- hunks accepted before the refine and lines typed into the preview)
  local srow = (self._preview_eof and hr[2] > hr[1]) and hr[2] or hr[1]
  local erow = hr[2] + api.nvim_buf_line_count(buf) - lc - 1
  lc = api.nvim_buf_line_count(buf)
  srow = math.min(srow, lc - 1)
  erow = math.max(srow, math.min(erow, lc - 1))
  local range
  if self.linewise then
    range = { srow, 0, erow, #get_line(buf, erow) }
  else
    -- An accepted final hunk can have a completely different byte length.
    -- Locate the untouched suffix from the right, even after a partial reject.
    local last = get_line(buf, erow)
    local scol, ecol = #self._prefix, #last - #self._suffix
    if
      not vim.startswith(get_line(buf, srow), self._prefix)
      or not vim.endswith(last, self._suffix)
      or (erow == srow and ecol < scol)
    then
      self:_fail("the selection boundaries changed; start a new edit")
      return false
    end
    range = { srow, scol, erow, ecol }
  end
  -- The follow-up asks about the original text. Keep that conflict baseline even when
  -- rejecting the preview restored changes the user made during the previous turn.
  self:_track(range)
  self.instruction = self.instruction .. " (refined: " .. text .. ")"
  self.started = vim.uv.now()
  M.active[self.id] = self
  self.state = "running"
  self:_progress_start()
  if self._finished then
    return false
  end
  self:_send(blocks)
  return true
end

--- Cancel a starting/running request.
---@return boolean
function Request:cancel()
  if self.state ~= "starting" and self.state ~= "running" then
    return false
  end
  self.state = "cancelled"
  if self.handle then
    self.handle:cancel()
  elseif self.session then
    self.session:cancel()
  end
  self:_finish("cancelled")
  return true
end

---@return boolean
function Request:is_running()
  return self.state == "starting" or self.state == "running"
end

---@param msg string
---@param show_raw? boolean
function Request:_fail(msg, show_raw)
  if self._finished then
    return
  end
  self.state = "failed"
  msg = type(msg) == "string" and msg or vim.inspect(msg)
  -- reporting the failure must not keep the request from finishing: it would stay listed, dimmed and spinning
  local ok, err = pcall(function()
    local r = self:region()
    log().notify("edit failed: " .. msg, vim.log.levels.ERROR)
    if r then
      ui.flash_error(self.buf, r[1], (msg:gsub("\n.*", "")))
    end
    if show_raw and vim.trim(self.message) ~= "" then
      -- (shown beside, without taking the focus: the failure arrives while the user does something else)
      local path = self._source.path
      local safe = require("slop.core.secrets").redact_text(self.message, path)
      local lines = vim.split(safe, "\n", { plain = true })
      ui.show_scratch("edit/output-" .. self.id, lines, "markdown", { secret_path = path })
    end
  end)
  if not ok then
    log().error("reporting the failed edit: %s", err)
  end
  self:_finish("failed")
end

---@param result string
function Request:_finish(result)
  if self._finished then
    return
  end
  self._finished = true
  local status = result == "cancelled" and "cancel" or (result == "failed" and "failed" or "success")
  self:_progress_stop(status, result)
  ui.clear(self)
  if self.state == "review" then
    self.state = "done" -- the review is over (accepted, rejected, superseded, buffer gone)
  end
  if self.diff and self.diff:is_active() then
    self._refining = true
    -- (close answers false and the reason when the pending hunks could not be restored: the review stays open)
    local ok, closed, why = pcall(self.diff.close, self.diff)
    self._refining = false
    if not ok then
      local msg = ("closing the review of edit #%d failed: %s"):format(self.id, tostring(closed))
      log().notify(msg, vim.log.levels.ERROR)
    elseif closed == false then
      -- the request is over either way; its proposed lines stay in the buffer as a review to be decided
      log().notify(
        ("the review of edit #%d could not be closed (%s): it stays open, accept or reject its hunks"):format(
          self.id,
          why or "the buffer could not be changed"
        ),
        vim.log.levels.WARN
      )
    end
  end
  if self.session then
    pcall(self.session.close, self.session)
  end
  M.active[self.id] = nil
  if result == "unchanged" then
    log().notify("the agent made no changes", vim.log.levels.INFO)
  elseif result == "cancelled" then
    log().notify("edit cancelled", vim.log.levels.INFO)
  end
  require("slop.core.events").emit("edit", "Done", { id = self.id, buf = self.buf, result = result })
end

--- Running/reviewing requests, oldest first.
---@return slop.edit.Request[]
function M.list()
  local out = {}
  for _, r in pairs(M.active) do
    out[#out + 1] = r
  end
  table.sort(out, function(a, b)
    return a.id < b.id
  end)
  return out
end

function M.reset()
  for _, req in ipairs(M.list()) do
    if not req:cancel() then
      req:_finish("cancelled")
    end
  end
end

return M
