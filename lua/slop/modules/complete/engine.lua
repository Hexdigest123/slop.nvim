--- complete engine: per-buffer requests, streaming into ghost text, typed-through sync, cycling, cache.
--- OWNER: complete.
---
--- Flow: InsertEnter / TextChangedI / CursorMovedI -> sync() -> debounce (cfg.debounce, trailing, per buffer)
--- -> trigger(): gate (allowed) -> mid-line gate -> prefix cache -> context.fim -> ai.complete_fim (streamed)
--- -> render() as ghost text. A request ("req") is anchored at the cursor; everything typed or accepted after the
--- anchor is matched against the candidates, so typing through a suggestion and partial accepts never re-request.
---@class slop.complete.engine
local M = {}

local api = vim.api
local sources = require("slop.services.ai.context.sources")

---@class slop.complete.Request
---@field id integer
---@field ghost_id string
---@field buf integer
---@field anchor {[1]: integer, [2]: integer}
---@field anchor_prefix string
---@field after string
---@field items string[]
---@field index integer
---@field selected? string                  full candidate, independent of its position among matching remainders
---@field total? integer                    count of candidates still matching
---@field raw string                       streamed text of the first candidate, cut where generation may stop
---@field text string                      the same as it is shown: processed like a finished candidate
---@field last_preview? string             last nonempty preview, for matching while a chunk is filtered out
---@field loading boolean
---@field fetching boolean
---@field exhausted boolean
---@field generation integer              secrets providers used for this prompt
---@field multiline boolean
---@field pctx slop.complete.PPContext
---@field keys {prefix: string, suffix: string}
---@field ctx? slop.ai.Context
---@field report table                     private source identities, separate from the redacted context
---@field cacheable boolean
---@field handles slop.http.Handle[]
---@field on_items? fun(items: string[])
---@field no_render? boolean
---@field manual boolean
---@field pending_next? boolean
---@field t0? number                       hrtime of the request in flight (RequestFinished ms on cancel)

M.auto = true -- global auto-trigger switch (toggle)
M.cfg = nil ---@type table?

local states = {} ---@type table<integer, {debounce: slop.util.Debounced, req?: slop.complete.Request, suppress_tick?: integer, sources?: table}>
local seq = 0
local cache ---@type slop.complete.Cache?
local route ---@type slop.ai.Backend?
local notified = {} ---@type table<string, number>

local function util()
  return require("slop.core.util")
end

local function ghost()
  return require("slop.core.ui.ghost")
end

local function pp()
  return require("slop.modules.complete.postprocess")
end

local function log()
  return require("slop.core.log").scope("complete")
end

local function events()
  return require("slop.core.events")
end

---@return table
local function cfg()
  if not M.cfg then
    M.cfg = require("slop.config").get("complete")
  end
  return M.cfg
end

local function backend()
  return route or require("slop.services.ai.backend").resolve("complete", cfg())
end

function M.configured()
  return backend().provider ~= nil
end

--- Health must inspect the same configuration as dispatch, even if the
--- provider name now points elsewhere after a rejected setup().
function M.health_provider()
  if not route or not require("slop.config").ai_enabled() then
    return
  end
  if not route.provider then
    return vim.health.info("AI provider: undefined. Configure complete or shared AI in |slop-ai|.")
  end
  if route.provider == "acp" then
    if not route.acp then
      vim.health.error(("agent `%s` is not configured in ai.agents"):format(route.agent))
      return
    end
    return require("slop.services.ai.backend").health("complete", { provider_override = "acp", acp = route.acp })
  end
  local ai = require("slop.services.ai")
  local provider, path = route.api, route.path
  if route.api_name then
    if ai.provider(route.api_name) == route.api then
      provider = route.api_name
    else
      path = "ai.providers." .. route.api_name
    end
  end
  return ai.health_provider(provider, { module = "complete", path = path })
end

local function get_cache()
  if not cache then
    cache = require("slop.modules.complete.cache").new(64)
  end
  return cache
end

-- Insert mode only. Not Replace mode: an accept inserts, where typing overwrites, and the characters <BS>
-- brings back there would land in the accepted text.
local function in_insert()
  return api.nvim_get_mode().mode:sub(1, 1) == "i"
end

local function cursor()
  local c = api.nvim_win_get_cursor(0)
  return c[1] - 1, c[2]
end

local function line_of(buf, row)
  return api.nvim_buf_get_lines(buf, row, row + 1, false)[1] or ""
end

local function state(buf)
  local st = states[buf]
  if not st then
    st = {}
    st.debounce = util().debounce(function()
      M.auto_trigger(buf)
    end, cfg().debounce)
    states[buf] = st
  end
  return st
end

--- Apply a new config (called on setup and User SlopConfigChanged).
---@param c table
function M.configure(c)
  -- The provider/model and the context policy can change even when the complete options are identical.
  -- An old request must not repopulate the cache after it has been cleared.
  for buf, st in pairs(states) do
    M.reset(buf)
    st.sources = nil
    st.debounce:close()
    st.debounce = util().debounce(function()
      M.auto_trigger(buf)
    end, c.debounce)
  end
  M.clear_cache()
  M.cfg = c
  route = require("slop.services.ai.backend").snapshot("complete", c)
  -- Do not keep copies of edits and yanks until completion has a destination.
  if route.provider and require("slop.config").enabled("complete") then
    require("slop.services.ai.context").track("complete")
  elseif package.loaded["slop.services.ai.context"] then
    require("slop.services.ai.context").untrack("complete")
  end
end

--- Is the visible ghost in `buf` ours?
---@param buf? integer
---@return boolean
function M.visible(buf)
  buf = (buf == nil or buf == 0) and api.nvim_get_current_buf() or buf
  local g = ghost().get(buf)
  return g ~= nil and type(g.id) == "string" and g.id:match("^slop%.complete:") ~= nil
end

local function foreign_ghost(buf)
  local g = ghost().get(buf)
  return g ~= nil and not (type(g.id) == "string" and g.id:match("^slop%.complete:"))
end

local function menu_visible()
  if vim.fn.pumvisible() == 1 then
    return true
  end
  local cmp = package.loaded["cmp"]
  if cmp and type(cmp.visible) == "function" then
    local ok, v = pcall(cmp.visible)
    return ok and v == true
  end
  return false
end

local cmp_watch ---@type {cmp: table, fn: fun()}?  subscription to nvim-cmp's menu events

--- show_with_cmp_menu = false: the suggestion is hidden while nvim-cmp's menu is open and has to come back when it
--- closes; no autocmd tells (the native popup menu has CompleteChanged / CompleteDone, see attach()).
local function watch_cmp()
  local cmp = package.loaded["cmp"]
  if cmp_watch or type(cmp) ~= "table" or type(cmp.event) ~= "table" or type(cmp.event.on) ~= "function" then
    return
  end
  local function fn()
    vim.schedule(function()
      M.render(api.nvim_get_current_buf())
    end)
  end
  if pcall(cmp.event.on, cmp.event, "menu_opened", fn) and pcall(cmp.event.on, cmp.event, "menu_closed", fn) then
    cmp_watch = { cmp = cmp, fn = fn }
  end
end

local function unwatch_cmp()
  local w = cmp_watch
  cmp_watch = nil
  if w and type(w.cmp.event.off) == "function" then
    pcall(w.cmp.event.off, w.cmp.event, "menu_opened", w.fn)
    pcall(w.cmp.event.off, w.cmp.event, "menu_closed", w.fn)
  end
end

local function close_menu()
  local cmp = package.loaded["cmp"]
  if cmp and type(cmp.visible) == "function" then
    local ok, v = pcall(cmp.visible)
    if ok and v then
      pcall(cmp.close)
    end
  end
end

--- Would a completion be allowed in `buf` (filetype, buftype, size, secrets, toggles)?
---@param buf integer
---@param manual? boolean                  manual requests bypass the auto toggles and `condition`
---@return boolean ok, string? reason
function M.allowed(buf, manual)
  local c = cfg()
  if not require("slop.config").enabled("complete") then
    return false, "module disabled"
  end
  if not M.configured() then
    return false, require("slop.services.ai.backend").missing
  end
  local allowed, why = sources.allowed(buf, c)
  if not allowed then
    return false, why
  end
  if not manual then
    if not M.auto then
      return false, "auto-trigger is off"
    end
    if vim.b[buf].slop_complete == false then
      return false, "disabled for this buffer"
    end
  end
  if not manual and type(c.condition) == "function" then
    local ok, res = pcall(c.condition, buf)
    if not ok or not res then
      return false, ok and "condition() returned false" or "condition() failed"
    end
  end
  if foreign_ghost(buf) then
    return false, "another ghost text is visible"
  end
  return true
end

-- Requests ---------------------------------------------------------------------------------------

local function cancel_req(req)
  if not req then
    return
  end
  if req.loading or req.fetching then
    -- every RequestStarted gets its RequestFinished (statusline / progress counters), also when typing made it stale
    events().emit("complete", "RequestFinished", {
      buf = req.buf,
      provider = backend().label,
      id = req.id,
      items = #req.items,
      ok = false,
      error = "cancelled",
      ms = req.t0 and math.floor((vim.uv.hrtime() - req.t0) / 1e6) or 0,
    })
    req.loading, req.fetching = false, false
  end
  for _, h in ipairs(req.handles) do
    pcall(h.cancel, h)
  end
  req.handles = {}
  if req.on_items then
    local cb = req.on_items
    req.on_items = nil
    pcall(cb, {})
  end
end

--- Cancel the request and clear the ghost of `buf`.
---@param buf integer
function M.reset(buf)
  local st = states[buf]
  if st then
    st.debounce:cancel()
    local req = st.req
    st.req = nil
    cancel_req(req)
  end
  if M.visible(buf) then
    ghost().clear(buf)
  end
end

--- Forget a buffer completely.
---@param buf integer
function M.drop(buf)
  M.reset(buf)
  local st = states[buf]
  if st then
    st.debounce:close()
    states[buf] = nil
  end
end

---@param buf integer
---@param req slop.complete.Request
---@return boolean
local function current(buf, req)
  local st = states[buf]
  if not st or st.req ~= req then
    return false
  end
  -- The commit module can acquire the shared ghost while FIM is in flight. Yield on later chunks,
  -- menu callbacks and redraws, just as we do when a suggestion was already visible at trigger time.
  if foreign_ghost(buf) or req.generation ~= require("slop.core.secrets").generation() then
    M.reset(buf)
    return false
  end
  -- A pending cmp edit targets the original cursor. Check before and
  -- after request events, whose handlers can edit or move before TextChangedI.
  if req.no_render and req.on_items and M.typed(buf, req) ~= "" then
    M.reset(buf)
    return false
  end
  return true
end

--- Text typed (or accepted) since the request anchor; nil when the buffer diverged from the request.
---@param buf integer
---@param req slop.complete.Request
---@return string?
function M.typed(buf, req)
  if api.nvim_get_current_buf() ~= buf then
    return nil
  end
  local row, col = cursor()
  local ar, ac = req.anchor[1], req.anchor[2]
  if row < ar or (row == ar and col < ac) then
    return nil
  end
  if line_of(buf, ar):sub(1, ac) ~= req.anchor_prefix then
    return nil
  end
  if line_of(buf, row):sub(col + 1) ~= req.after then
    return nil
  end
  local ok, parts = pcall(api.nvim_buf_get_text, buf, ar, ac, row, col, {})
  if not ok then
    return nil
  end
  return table.concat(parts, "\n")
end

--- Candidates still matching what was typed, as remainders after the typed text.
---@param req slop.complete.Request
---@param typed string
---@return string[], integer? selected
local function remaining(req, typed)
  local out = {}
  local selected
  for _, it in ipairs(req.items) do
    if #it > #typed and it:sub(1, #typed) == typed then
      out[#out + 1] = it:sub(#typed + 1)
      if it == req.selected then
        selected = #out
      end
    end
  end
  return out, selected
end

local function throttled_notify(key, msg, level)
  local now = vim.uv.now()
  if notified[key] and now - notified[key] < 60000 then
    log().debug("%s", msg)
    return
  end
  notified[key] = now
  log().notify(msg, level)
end

local function report_error(err)
  local msg = ("%s: %s"):format(backend().label, err.message or tostring(err))
  if err.kind == "config" or err.kind == "acp" then
    throttled_notify("config:" .. msg, msg, vim.log.levels.WARN)
  elseif err.kind == "http" or err.kind == "curl" or err.kind == "spawn" or err.kind == "decode" then
    -- (decode: the answer is no completion at all, e.g. a login page with HTTP 200: a wrong url, said once)
    throttled_notify(err.kind .. ":" .. tostring(err.code), msg, vim.log.levels.WARN)
  else
    log().debug("%s", msg) -- timeouts: not worth a notification while typing
  end
end

--- Send one request for `req` (first = the streamed main candidate; else an extra alternative).
---@param buf integer
---@param req slop.complete.Request
---@param first boolean
---@param on_more? fun(added: integer)
function M.request(buf, req, first, on_more)
  local c = cfg()
  local stop = vim.deepcopy(c.stop)
  if not req.multiline then
    stop[#stop + 1] = "\n"
  end
  local temperature
  if first then
    temperature = c.temperature ~= false and c.temperature or nil
  else
    temperature = math.min(1, 0.4 + 0.2 * math.max(0, #req.items - 1))
  end
  local stream = first and c.stream and not req.no_render
  local destination = backend()
  local label = destination.label
  events().emit("complete", "RequestStarted", { buf = buf, provider = label, id = req.id, n = #req.items + 1 })
  if not current(buf, req) then
    return -- a handler disabled completion or changed the provider
  end
  -- Alternatives reuse a prompt. Any contributing buffer may have been
  -- renamed, excluded or disabled in the meantime, even in a User handler.
  if not sources.valid(req.report, buf, c) or (not req.manual and vim.b[buf].slop_complete == false) then
    M.reset(buf)
    return
  end
  states[buf].sources = req.report
  local t0 = vim.uv.hrtime()
  req.t0 = t0
  local handle
  local stopped = false -- belongs to this stream, not the alternatives fetched for the same anchor
  handle = require("slop.services.ai.backend").request("complete", c, {
    buf = buf,
    is_cancelled = function()
      return not current(buf, req)
    end,
    prompt = req.ctx.prompt,
    suffix = req.ctx.suffix,
    max_tokens = c.max_tokens,
    stop = stop,
    temperature = temperature,
    timeout = c.timeout,
    stream = stream,
    filetype = req.ctx.meta.filetype,
    indent = req.ctx.meta.indent,
    on_chunk = stream and function(_, text)
      if not current(buf, req) or stopped then
        return
      end
      local raw, done = pp().partial(text, req.pctx)
      req.raw = raw
      -- shown as it would be if the reply ended here: accepting early must not insert what the finished
      -- suggestion drops (the rest of the line again, a chat model's repeat of the typed word, ...)
      req.text = pp().preview(raw, req.pctx)
      if done then
        stopped = true
        handle:cancel()
      end
      M.render(buf)
    end or nil,
    on_done = function(items, err)
      if not current(buf, req) then
        return
      end
      if stopped and (not err or err.kind == "cancelled") then
        items, err = { req.raw }, nil
      end
      if err and err.kind == "cancelled" then
        M.reset(buf)
        return
      end
      local ms = (vim.uv.hrtime() - t0) / 1e6
      if first then
        req.loading = false
        req.raw, req.text, req.last_preview = "", "", nil -- final candidates supersede the preview
      else
        req.fetching = false
      end
      if err then
        -- A timeout can still yield a useful partial preview. The whole
        -- candidate list is cached together, including after a later <C-n>.
        req.cacheable = false
        if req.no_render then
          items = {} -- cmp would reuse a failed answer on the next manual invocation
        end
        report_error(err)
      end
      local added = 0
      for _, it in ipairs(pp().process_all(items or {}, req.pctx)) do
        if not vim.tbl_contains(req.items, it) then
          req.items[#req.items + 1] = it
          added = added + 1
        end
      end
      if not first and added == 0 then
        req.exhausted = true
      end
      events().emit("complete", "RequestFinished", {
        buf = buf,
        provider = label,
        id = req.id,
        items = #req.items,
        ok = err == nil,
        error = err and err.message or nil,
        ms = math.floor(ms),
      })
      if not current(buf, req) then
        return -- a handler changed the provider or dismissed the suggestion
      end
      if req.cacheable and #req.items > 0 then
        get_cache():put(req.keys.prefix, req.keys.suffix, req.items, req.report)
      end
      if on_more then
        on_more(added)
      end
      if req.on_items and first then
        local cb = req.on_items
        req.on_items = nil
        cb(vim.deepcopy(req.items))
      end
      if first and req.pending_next then
        req.pending_next = nil
        M.fetch_more(buf, function(n)
          if n > 0 then
            req.index, req.selected = #req.items, nil
          end
        end)
      elseif (first or added > 0) and #req.items > 0 and #req.items < c.candidates and not req.no_render then
        M.fetch_more(buf) -- `candidates` are fetched right away, one after the other
      end
      M.render(buf)
    end,
  }, destination)
  req.handles[#req.handles + 1] = handle
end

--- Fetch one more alternative for the current request.
---@param buf integer
---@param on_more? fun(added: integer)
---@return boolean started
function M.fetch_more(buf, on_more)
  local st = states[buf]
  local req = st and st.req
  if not req or req.fetching or req.exhausted or not req.ctx or #req.items >= cfg().max_candidates then
    return false
  end
  if not current(buf, req) then
    return false
  end
  req.fetching = true
  M.request(buf, req, false, on_more)
  return true
end

local function cache_keys(buf, row, col)
  local s = math.max(0, row - 40)
  local before = api.nvim_buf_get_text(buf, s, 0, row, col, {})
  local last = math.min(api.nvim_buf_line_count(buf) - 1, row + 20)
  local after = api.nvim_buf_get_text(buf, row, col, last, #line_of(buf, last), {})
  -- The prompt's indentation hint and cached, normalized text depend on the buffer's tab settings.
  local name = api.nvim_buf_get_name(buf)
  local bo = vim.bo[buf]
  local doc = ("%s\0%s\0%d\0%d\0%d\0%d\0"):format(
    name ~= "" and name or ("#" .. buf),
    bo.filetype,
    bo.tabstop,
    bo.shiftwidth,
    bo.expandtab and 1 or 0,
    require("slop.core.secrets").generation()
  )
  return { prefix = doc .. table.concat(before, "\n"), suffix = table.concat(after, "\n") }
end

---@class slop.complete.TriggerOpts
---@field manual? boolean
---@field on_items? fun(items: string[])   called once with the candidates (cmp source)
---@field no_render? boolean

--- Request a completion at the cursor of the current window.
---@param buf? integer
---@param opts? slop.complete.TriggerOpts
---@return boolean started
function M.trigger(buf, opts)
  opts = opts or {}
  buf = (buf == nil or buf == 0) and api.nvim_get_current_buf() or buf
  local function nothing()
    if opts.on_items then
      opts.on_items({})
    end
    return false
  end
  if api.nvim_get_current_buf() ~= buf or not in_insert() then
    return nothing()
  end
  local ok, why = M.allowed(buf, opts.manual)
  if not ok then
    log().trace("not triggering: %s", why)
    return nothing()
  end
  local c = cfg()
  M.reset(buf)
  local st = state(buf)
  local row, col = cursor()
  local line = line_of(buf, row)
  local before, after = line:sub(1, col), line:sub(col + 1)
  if require("slop.core.secrets").is_cloaked(buf, { row, 0, row, #line }) then
    return nothing()
  end
  if after:match("%S") then
    if c.mid_line == "never" or (c.mid_line == "closers" and not pp().valid_mid_line(after)) then
      return nothing()
    end
  end
  local multiline = c.multiline
  if multiline == "auto" then
    multiline = not after:match("%S")
  end
  local destination = backend()
  local p = destination.api
  seq = seq + 1
  ---@type slop.complete.Request
  local req = {
    id = seq,
    ghost_id = "slop.complete:" .. seq,
    generation = require("slop.core.secrets").generation(),
    buf = buf,
    anchor = { row, col },
    anchor_prefix = before,
    after = after,
    items = {},
    index = 1,
    raw = "",
    text = "",
    loading = true,
    fetching = false,
    exhausted = false,
    multiline = multiline,
    handles = {},
    manual = opts.manual == true,
    on_items = opts.on_items,
    no_render = opts.no_render,
    report = sources.new(buf),
    cacheable = c.cache,
    keys = cache_keys(buf, row, col),
    pctx = {
      before = before,
      after = after,
      next_lines = api.nvim_buf_get_lines(buf, row + 1, row + 21, false),
      multiline = multiline,
      max_lines = c.max_lines,
      expandtab = vim.bo[buf].expandtab,
      tabstop = vim.bo[buf].tabstop,
      chat = destination.provider == "acp" or (type(p) == "table" and p.kind == "chat"),
    },
  }
  st.req = req
  st.suppress_tick = nil
  local hit, report
  if c.cache then
    hit, report = get_cache():get(req.keys.prefix, req.keys.suffix)
    if hit and not sources.valid(report, buf, c) then
      hit = nil
    end
  end
  if hit then
    st.sources = report
    req.items = hit
    req.loading = false
    if req.on_items then
      local cb = req.on_items
      req.on_items = nil
      cb(vim.deepcopy(hit))
    end
    M.render(buf)
    if req.no_render then
      return true -- (the nvim-cmp source asks for no alternatives)
    end
  end
  local cctx = c.context
  local ctx = require("slop.services.ai.context").fim(buf, row, col, {
    complete = c,
    report = req.report,
    scope = cctx.scope,
    neighbors = cctx.neighbors,
    recent_edits = cctx.recent_edits,
    ring = cctx.ring,
    diagnostics = cctx.diagnostics,
    budget = cctx.budget,
  })
  if ctx.blocked then
    if hit then
      return true
    end
    st.req = nil
    return nothing()
  end
  req.ctx = ctx -- (also after a cache hit: the next key fetches alternatives with it)
  if not hit then
    M.request(buf, req, true)
  elseif not vim.deep_equal(report, req.report) then
    -- A new alternative would mix candidates from two different source
    -- lists. Preserve the original cache entry and its provenance.
    req.cacheable = false
  end
  return true
end

--- Debounced auto trigger target.
---@param buf integer
function M.auto_trigger(buf)
  if api.nvim_get_current_buf() ~= buf or not in_insert() then
    return
  end
  local st = states[buf]
  if st and st.suppress_tick == api.nvim_buf_get_changedtick(buf) then
    return
  end
  if cfg().frontend == "cmp" then
    return -- cmp drives requests
  end
  M.trigger(buf, { manual = false })
end

--- Schedule a debounced auto request for `buf`.
---@param buf integer
function M.schedule(buf)
  if not M.auto or cfg().frontend == "cmp" or not M.configured() then
    return
  end
  state(buf).debounce()
end

-- Rendering --------------------------------------------------------------------------------------

--- Re-render the current request of `buf` (typed-through aware).
---@param buf integer
function M.render(buf)
  local st = states[buf]
  local req = st and st.req
  if not req or not current(buf, req) then
    return
  end
  local c = cfg()
  if req.no_render or c.frontend == "cmp" then
    return
  end
  if api.nvim_get_current_buf() ~= buf or not in_insert() then
    if M.visible(buf) then
      ghost().clear(buf)
    end
    return
  end
  local typed = M.typed(buf, req)
  if typed == nil then
    M.reset(buf)
    M.schedule(buf)
    return
  end
  local text, counter
  if #req.items > 0 then
    local cands, selected = remaining(req, typed)
    if #cands == 0 then
      -- everything typed / accepted (or diverged): start over from here
      M.reset(buf)
      M.schedule(buf)
      return
    end
    req.index = selected or math.max(1, math.min(req.index, #cands))
    text = cands[req.index]
    req.selected = typed .. text
    req.total = #cands
    counter = { req.index, #cands }
  elseif req.text ~= "" then
    local partial = req.text
    req.last_preview = partial
    if #partial > #typed and partial:sub(1, #typed) == typed then
      text = partial:sub(#typed + 1)
    elseif partial:sub(1, #typed) ~= typed and typed:sub(1, #partial) ~= partial then
      M.reset(buf)
      M.schedule(buf)
      return
    end
  elseif typed ~= "" and not vim.startswith(req.last_preview or "", typed) then
    -- A partial reply can briefly duplicate the next line. Keep a matching
    -- request alive without offering the filtered chunk for acceptance.
    M.reset(buf)
    M.schedule(buf)
    return
  end
  local hidden = false
  if not c.show_with_cmp_menu then
    -- only the drawing waits for the menu to close (attach(), watch_cmp()): the request follows the typing
    watch_cmp()
    hidden = menu_visible()
  end
  if not text or text == "" or hidden then
    if M.visible(buf) then
      ghost().clear(buf)
    end
    return
  end
  local row, col = cursor()
  ghost().show(buf, row, col, text, {
    id = req.ghost_id,
    hl = "SlopCompleteGhost",
    counter = counter,
    loading = req.fetching,
    on_accept = function(t, kind)
      events().emit("complete", "Accepted", { buf = buf, kind = kind, chars = #t, id = req.id })
    end,
  })
end

-- Synchronisation with typing -------------------------------------------------------------------

--- Called on TextChangedI / TextChangedP / CursorMovedI.
---@param buf integer
function M.sync(buf)
  local st = states[buf]
  if st and st.req then
    local typed = M.typed(buf, st.req)
    if typed ~= nil then
      if typed ~= "" then
        st.debounce:cancel()
        if st.req.no_render and st.req.loading then
          -- The menu requested an insertion at the old cursor. It cannot
          -- match typed-through text until its first result has arrived.
          M.reset(buf)
          return
        end
      end
      M.render(buf)
      return
    end
    M.reset(buf)
  end
  if st and st.suppress_tick == api.nvim_buf_get_changedtick(buf) then
    return
  end
  M.schedule(buf)
end

-- Actions ----------------------------------------------------------------------------------------

--- Is our ghost visible in `buf` once it caught up with the text? Vim fires TextChangedI / CursorMovedI only when
--- no key is pending (fast typing, mappings, macros): a key typed right before the accept key would be accepted
--- twice, and a key that diverged would leave the stale suggestion acceptable.
---@param buf integer
---@return boolean
local function fresh(buf)
  if not M.visible(buf) then
    return false
  end
  M.sync(buf)
  return M.visible(buf)
end

local function with_ghost(fn)
  return function(...)
    local buf = api.nvim_get_current_buf()
    if not fresh(buf) then
      return false
    end
    close_menu()
    local ok = fn(buf, ...)
    M.sync(buf)
    return ok
  end
end

M.accept = with_ghost(function(buf)
  return ghost().accept(buf)
end)

M.accept_word = with_ghost(function(buf)
  return ghost().accept_word(buf)
end)

M.accept_line = with_ghost(function(buf)
  return ghost().accept_line(buf)
end)

--- Read a count digit typed right after the key (`<M-n>3`); any other key is fed back and 1 is used.
---@return integer
local function read_count()
  api.nvim_echo({ { "slop: accept lines [1-9]: ", "Question" } }, false, {})
  local ok, ch = pcall(vim.fn.getcharstr)
  api.nvim_echo({ { "" } }, false, {})
  if ok and ch:match("^%d$") and ch ~= "0" then
    return tonumber(ch) --[[@as integer]]
  end
  if ok and ch ~= "" and ch ~= "\27" then
    api.nvim_feedkeys(vim.keycode(vim.fn.keytrans(ch)), "mi", false) -- front of typeahead, keys re-escaped
  end
  return 1
end

---@param n? integer                       default: read one digit typed right after the key
---@return boolean
function M.accept_n_lines(n)
  local buf = api.nvim_get_current_buf()
  if not fresh(buf) then
    return false
  end
  n = n or read_count()
  close_menu()
  local ok = ghost().accept_n_lines(n, buf)
  M.sync(buf)
  return ok
end

--- Cycle candidates (fetching one more alternative lazily). false when nothing is visible.
---@param dir 1|-1
---@return boolean
function M.cycle(dir)
  local buf = api.nvim_get_current_buf()
  if not fresh(buf) then
    return false
  end
  local st = states[buf]
  local req = st and st.req
  if not req then
    return false
  end
  if req.loading then
    -- the main candidate is still streaming: fetch the alternative once it is done
    req.pending_next = dir > 0 or nil
    return true
  end
  local typed = M.typed(buf, req) or ""
  local n = #remaining(req, typed)
  req.selected = nil -- an explicit cycle picks by position; subsequent typing follows that choice
  if dir > 0 then
    if req.index < n then
      req.index = req.index + 1
    elseif
      M.fetch_more(buf, function(added)
        req.selected = nil
        if added > 0 then
          req.index = #remaining(req, M.typed(buf, req) or "")
        else
          req.index = 1
        end
      end)
    then
      -- shows the loading marker until the alternative arrives
      req.index = n
    else
      req.index = 1
    end
  else
    req.index = req.index > 1 and req.index - 1 or math.max(1, n)
  end
  M.render(buf)
  return true
end

function M.next()
  return M.cycle(1)
end

function M.prev()
  return M.cycle(-1)
end

--- Dismiss the suggestion (no new automatic request until the text changes).
---@return boolean
function M.dismiss()
  local buf = api.nvim_get_current_buf()
  if not M.visible(buf) then
    return false
  end
  M.reset(buf)
  state(buf).suppress_tick = api.nvim_buf_get_changedtick(buf)
  return true
end

--- Candidates at the cursor (remainders), for menu frontends.
---@param buf? integer
---@return string[]
function M.items(buf)
  buf = (buf == nil or buf == 0) and api.nvim_get_current_buf() or buf
  local st = states[buf]
  if not st or not st.req or not current(buf, st.req) then
    return {}
  end
  local req = st.req
  local typed = M.typed(buf, req)
  if not typed then
    return {}
  end
  local out = remaining(req, typed)
  if #out == 0 and req.text ~= "" and #req.text > #typed and req.text:sub(1, #typed) == typed then
    out = { req.text:sub(#typed + 1) } -- still streaming
  end
  return out
end

---@param buf? integer
---@return {state: "idle"|"loading"|"shown", index?: integer, total?: integer, provider: string}
function M.status(buf)
  buf = (buf == nil or buf == 0) and api.nvim_get_current_buf() or buf
  local st = states[buf]
  local req = st and st.req
  local provider = backend().label
  if not req then
    return { state = "idle", provider = provider }
  end
  local status = (req.loading or req.fetching) and "loading" or M.visible(buf) and "shown" or "idle"
  return { state = status, index = req.index, total = req.total or #req.items, provider = provider }
end

--- Clear the prefix cache.
function M.clear_cache()
  if cache then
    cache:clear()
  end
  -- Alternatives write the entire candidate list back. An outstanding
  -- fetch must not restore entries just cleared by :Slop complete cache.
  for _, st in pairs(states) do
    if st.req then
      st.req.cacheable = false
    end
  end
end

--- The last request or cache hit in this buffer. InsertLeave clears the
--- ghost, but leaves this text-free report available in Normal mode.
function M.sources(buf)
  buf = (buf == nil or buf == 0) and api.nvim_get_current_buf() or buf
  local st = states[buf]
  if not st or not st.sources then
    return {}
  end
  -- The auto condition can depend on Insert mode. A read-only query in
  -- Normal mode must not re-run the user's request callback.
  local policy = vim.tbl_extend("force", cfg(), { condition = false })
  if not sources.valid(st.sources, buf, policy) then
    st.sources = nil
    return {}
  end
  return sources.describe(st.sources)
end

--- Reset everything (tests / teardown).
function M.teardown()
  for buf in pairs(states) do
    M.drop(buf)
  end
  states = {}
  M.cfg = nil
  route = nil
  cache = nil
  notified = {}
  unwatch_cmp()
end

-- Autocmds ---------------------------------------------------------------------------------------

--- Create the engine autocmds in augroup "slop.complete".
function M.attach()
  local group = util().augroup("complete")
  -- (InsertChange: <Insert> switched from Replace mode, where nothing is suggested, to Insert mode)
  api.nvim_create_autocmd({ "InsertEnter", "InsertChange" }, {
    group = group,
    desc = "slop: complete schedule",
    callback = function(ev)
      local st = states[ev.buf]
      if st then
        st.suppress_tick = nil
      end
      M.schedule(ev.buf)
    end,
  })
  api.nvim_create_autocmd({ "TextChangedI", "TextChangedP", "CursorMovedI" }, {
    group = group,
    desc = "slop: complete sync",
    callback = function(ev)
      M.sync(ev.buf)
    end,
  })
  api.nvim_create_autocmd({ "InsertLeave", "BufLeave" }, {
    group = group,
    desc = "slop: complete clear",
    callback = function(ev)
      M.reset(ev.buf)
    end,
  })
  -- i_CTRL-C leaves Insert mode without InsertLeave: the ghost would stay in Normal mode, the request running.
  -- (<Insert> switches to Replace mode: no suggestions there either, see in_insert())
  api.nvim_create_autocmd("ModeChanged", {
    group = group,
    pattern = "i*:[^i]*",
    desc = "slop: complete clear (Insert mode left)",
    callback = function(ev)
      M.reset(ev.buf)
    end,
  })
  -- show_with_cmp_menu = false: the native popup menu opened over the suggestion, or closed
  api.nvim_create_autocmd({ "CompleteChanged", "CompleteDone" }, {
    group = group,
    desc = "slop: complete hide / show with the popup menu",
    callback = function(ev)
      if cfg().show_with_cmp_menu == false then
        vim.schedule(function()
          M.render(ev.buf)
        end)
      end
    end,
  })
  api.nvim_create_autocmd({ "BufUnload", "BufWipeout" }, {
    group = group,
    desc = "slop: complete forget buffer",
    callback = function(ev)
      M.drop(ev.buf)
    end,
  })
  api.nvim_create_autocmd("User", {
    group = group,
    pattern = "SlopConfigChanged",
    desc = "slop: complete reconfigure",
    callback = function()
      local config = require("slop.config")
      local ok, c = pcall(config.get, "complete")
      -- an invalid config was reported by config.get(); applying it would throw on every keystroke
      if ok and c and c.enabled and #config.errors("complete") == 0 and #config.errors("ai") == 0 then
        M.configure(c)
        if c.frontend ~= "virtualtext" then
          require("slop.modules.complete.cmp").ensure() -- (the source is only registered for a cmp frontend)
        elseif package.loaded["slop.modules.complete.cmp"] then
          require("slop.modules.complete.cmp").unregister()
        end
        -- changed keys are mapped right away too (the registry applies keymaps only when a module loads)
        local skip = {}
        for name in pairs((require("slop.manifest").complete or {}).keys or {}) do
          skip[name] = true -- (plugin/slop.lua maps these)
        end
        require("slop.core.keymaps").refresh("complete", require("slop.modules.complete"), c, { skip_lhs = skip })
      else
        -- Retain the last good settings and destination, but no stale
        -- prompt, cache entry or source name from the previous policy.
        for buf, st in pairs(states) do
          M.reset(buf)
          st.sources = nil
        end
        M.clear_cache()
      end
    end,
  })
end

return M
