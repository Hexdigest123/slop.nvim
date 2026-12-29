--- progress: event sources -> store. LspProgress, Progress (nvim_echo kind="progress") and the AI service's
--- User SlopAiRequestStarted / SlopAiRequestFinished. Also owns the 'messagesopt' echo suppression.
---@class slop.progress.sources
local M = {}

local api = vim.api
local store = require("slop.modules.progress.store")
local spinner = require("slop.core.ui.spinner")

local cfg ---@type table
local on_change = function(_) end
local ids = {} ---@type integer[]
local linked = {} ---@type table<integer, string>  AI request id -> native item key it was merged into
local mopt = nil ---@type {saved: string, set: string}?

local STATUS = { running = "running", success = "success", failed = "failed", cancel = "cancel" }

---@param group string
---@return boolean
local function ignored(group)
  return vim.tbl_contains(cfg.ignore, group)
end

---@param item slop.progress.Item
---@return string
local function source_name(item)
  return item.raw_group or item.group
end

--- Key part of an LSP progress token / a message id: both are `integer | string`, and 1 is not "1".
---@param id any
---@return string
local function token(id)
  return (type(id) == "number" and "n:" or "s:") .. tostring(id)
end

--- A percentage as the window shows it: an integer in 0..100 (servers also send floats and values out of range).
---@param v any
---@return integer?
local function percentage(v)
  if type(v) ~= "number" or v ~= v then
    return nil
  end
  return math.max(0, math.min(100, math.floor(v)))
end

-- LSP -----------------------------------------------------------------------------------------------

---@param ev {data?: {client_id: integer, params: lsp.ProgressParams}}
function M.lsp(ev)
  local data = ev.data
  if not (cfg.sources.lsp and type(data) == "table" and type(data.params) == "table") then
    return
  end
  local value = data.params.value
  if type(value) ~= "table" or type(value.kind) ~= "string" then
    return
  end
  local client = vim.lsp.get_client_by_id(data.client_id)
  local group = client and client.name or ("lsp " .. tostring(data.client_id))
  if ignored(group) then
    return
  end
  local key = ("lsp:%s:%s"):format(tostring(data.client_id), token(data.params.token))
  -- optional fields a server sends as JSON null arrive as vim.NIL (truthy userdata): keep real strings/numbers only
  local title = type(value.title) == "string" and value.title or nil
  local message = type(value.message) == "string" and value.message or nil
  local percent = percentage(value.percentage)
  if value.kind == "end" then
    -- `end` of a task we never saw: nothing to show
    if store.get(key) and store.finish(key, "success", { message = message }) then
      on_change(true)
    end
    return
  end
  if value.kind == "report" then
    -- Only a `begin` starts (or restarts) a task: a report nobody will ever `end` would spin for good.
    local item = store.get(key)
    if item then
      if item.status ~= "running" then
        return -- late: it arrived after the `end`
      end
    elseif title == nil then
      -- Unknown token. Neovim copies the title of the pending `begin` into every report: with one, the begin was
      -- only missed here (module loaded or window cleared mid-task); without, the task ended or never began.
      return
    end
  elseif value.kind == "begin" then
    title, message = title or "", message or ""
  else
    return -- partial results are not work-done reports
  end
  local _, created = store.update(key, {
    origin = "lsp",
    group = group,
    client_id = data.client_id,
    title = title,
    message = message,
    percent = percent,
  }, value.kind == "begin")
  on_change(created)
end

--- Finish LSP items whose client stopped (no `end` will ever arrive).
---@return boolean changed
function M.sweep()
  local changed = false
  for _, item in ipairs(store.items()) do
    if item.origin == "lsp" and item.status == "running" then
      local client = vim.lsp.get_client_by_id(item.client_id)
      if not client or client:is_stopped() then
        store.finish(item.key, "cancel")
        changed = true
      end
    end
  end
  return changed
end

-- Native progress messages ----------------------------------------------------------------------------

---@param ev {match?: string, data?: vim.event.progress.data}
function M.native(ev)
  local d = ev.data
  if not (cfg.sources.native and type(d) == "table" and d.id ~= nil) then
    return
  end
  local source = (type(d.source) == "string" and d.source ~= "") and d.source or ev.match or "?"
  if ignored(source) or (cfg.sources.lsp and vim.tbl_contains(cfg.lsp_mirror_sources, source)) then
    return
  end
  local text = type(d.text) == "table" and table.concat(d.text) or tostring(d.text or "")
  local title = type(d.title) == "string" and d.title ~= "" and d.title or nil
  local fields = {
    origin = "native",
    group = source,
    title = title,
    message = text,
    progress_id = type(d.id) == "string" and d.id or nil,
  }
  local key = "native:" .. token(d.id)
  local status = STATUS[d.status] or "running"
  if source == "nvim" and status == "running" then
    -- Synchronous file I/O cannot draw until it finishes. A failed :write (E212) may never send a final.
    return
  end
  local old = store.get(key)
  if status == "cancel" and (d.text == nil or spinner.is_active(d.id) or (old and old.status ~= "running")) then
    -- A UI can request cancellation even when the owner cannot or will not cancel. A slop spinner removes
    -- itself from the active set before echoing its actual final status.
    return
  end
  if old and old.status ~= "running" then
    -- A late cancel or an identical final is a duplicate. Different results with the same ID are new tasks,
    -- as is every Neovim write (even if the file, line count and byte count did not change).
    if
      source ~= "nvim"
      and source_name(old) == source
      and old.status == status
      and store.now() - old.finished < cfg.linger
      and (not title or old.title == store.single_line(title))
      and (text == "" or old.message == store.single_line(text))
    then
      return
    end
    store.remove(key)
    old = nil
  end
  if not old and source == "slop" and fields.progress_id then
    -- The AI event may have arrived first, including when a spinner was scheduled from a fast event.
    local ai = store.find(function(i)
      return i.origin == "ai" and i.status == "running" and i.progress_id == d.id
    end)
    if ai then
      linked[ai.ai_id] = key
      local moved = store.rekey(ai, key)
      moved.title, moved.message = "", "" -- the spinner supplies both; keep the AI detail for history
    end
  end
  if status == "cancel" and not store.get(key) then
    return -- no running native or paired AI task to cancel
  end
  if status == "running" then
    local item = store.update(key, fields)
    -- 0.12 supplies 0 for an unknown percentage; 0.13 leaves it unset.
    item.percent = (type(d.percent) == "number" and d.percent > 0) and percentage(d.percent) or nil
  else
    if text == "" then
      fields.message = nil
    end
    store.finish(key, status, fields)
  end
  local now = status ~= "running" or not old
  if source == "nvim" then
    -- Neovim's own messages (bufwrite: '"f" 4L, 116B written') still sit in IObuff during the autocmd and
    -- nvim_buf_set_lines reuses IObuff ("'replacement string' item"), so drawing now clobbers the echo
    vim.schedule(function()
      on_change(now)
    end)
  else
    on_change(now)
  end
end

-- AI requests -------------------------------------------------------------------------------------

---@param d {id: integer, kind: string, provider?: string, model?: string, source?: string, progress_id?: string}
function M.ai_started(d)
  if not require("slop.config").ai_enabled() then
    return
  end
  if type(d) ~= "table" or type(d.id) ~= "number" or not cfg.sources.ai[d.kind] or ignored("slop") then
    return
  end
  local parts = {}
  for _, s in ipairs({ d.provider or "", d.model or "" }) do
    if type(s) == "string" and s ~= "" and s ~= parts[1] then
      parts[#parts + 1] = s
    end
  end
  local detail = table.concat(parts, " · ")
  local progress_id = type(d.progress_id) == "string" and d.progress_id ~= "" and d.progress_id or nil
  local native = progress_id and store.get("native:" .. token(progress_id))
  if native and source_name(native) == "slop" and native.status == "running" and not native.ai_id then
    linked[d.id] = native.key
    store.update(native.key, { ai_id = d.id, ai_kind = d.kind, detail = detail })
    return
  end
  store.update("ai:" .. d.id, {
    origin = "ai",
    group = "slop",
    title = d.source or "ai",
    message = detail,
    ai_id = d.id,
    ai_kind = d.kind,
    progress_id = progress_id,
    detail = detail,
  })
  on_change(true)
end

---@param d {id: integer, error?: string}
function M.ai_finished(d)
  if type(d) ~= "table" or type(d.id) ~= "number" then
    return
  end
  local key = linked[d.id] or "ai:" .. d.id
  linked[d.id] = nil
  local item = store.get(key)
  if not item or item.ai_id ~= d.id or item.status ~= "running" then
    return
  end
  if item.progress_id and d.error == "cancelled" then
    spinner.transport_cancelled(item.progress_id)
  end
  if item.origin == "native" then
    return -- the spinner owns the final message
  end
  local status = d.error == nil and "success" or (d.error == "cancelled" and "cancel" or "failed")
  store.finish(key, status, d.error and status == "failed" and { message = d.error } or nil)
  on_change(true)
end

--- Prefer the spinner's owner so it can also clean up local state. Fall back
--- to the linked AI handle while its transport is still running.
---@param item slop.progress.Item
---@return string?
function M.cancel_id(item)
  if item.status ~= "running" then
    return nil
  end
  if item.progress_id and spinner.can_cancel(item.progress_id, source_name(item)) then
    return item.progress_id
  end
  if
    item.ai_id
    and (item.origin == "ai" or linked[item.ai_id] == item.key)
    and require("slop.config").ai_enabled()
    and type(require("slop.services.ai").cancel) == "function"
  then
    return tostring(item.ai_id)
  end
end

--- Never synthesize a final event: a cancellation can be refused, ignored, or race with completion.
---@param item slop.progress.Item
---@param id string
---@return boolean
function M.cancel(item, id)
  if store.get(item.key) ~= item or M.cancel_id(item) ~= id then
    return false
  end
  if id == item.progress_id and spinner.can_cancel(id, source_name(item)) then
    return spinner.cancel(id)
  end
  local ok, dispatched = pcall(require("slop.services.ai").cancel, item.ai_id)
  return ok and dispatched == true
end

-- 'messagesopt' -----------------------------------------------------------------------------------

--- The 'messagesopt' value with its "progress:" item set to `value`.
---@param opt string
---@param value string
---@return string
function M.with_progress(opt, value)
  local parts, found = {}, false
  for _, p in ipairs(vim.split(opt, ",", { trimempty = true })) do
    if p:match("^progress:") then
      found = true
      p = "progress:" .. value
    end
    parts[#parts + 1] = p
  end
  if not found then
    parts[#parts + 1] = "progress:" .. value
  end
  return table.concat(parts, ",")
end

--- Hide (true) or restore (false) Neovim's own cmdline echo of progress messages.
---@param on boolean
function M.suppress_echo(on)
  -- no UI (--headless, nvim -l): nobody sees the window and the echo goes to stdout, keep it (UIEnter re-checks)
  if on and #api.nvim_list_uis() == 0 then
    on = false
  end
  if on and not mopt then
    local saved = vim.o.messagesopt
    local new = M.with_progress(saved, "")
    if new ~= saved and pcall(function()
      vim.o.messagesopt = new
    end) then
      mopt = { saved = saved, set = new }
    end
  elseif not on and mopt then
    if vim.o.messagesopt == mopt.set then
      pcall(function()
        vim.o.messagesopt = mopt.saved
      end)
    end
    mopt = nil
  end
end

---@return boolean
function M.suppressing()
  return mopt ~= nil
end

--- 'messagesopt' is global: with an ignore list we cannot suppress only the groups the window covers.
function M.sync_echo()
  if not cfg then
    return
  end
  M.suppress_echo(
    cfg.suppress_echo
      and cfg.sources.native
      and cfg.linger > 0
      and #cfg.ignore == 0
      and vim.fn.getcmdwintype() == ""
      and require("slop.modules.progress.view").visible()
  )
end

-- Lifecycle ---------------------------------------------------------------------------------------

--- Does the config (still) track a task? `ignore` and `sources` may change with a later setup().
---@param item slop.progress.Item
---@return boolean
local function tracked(item)
  local group = source_name(item)
  if ignored(group) then
    return false
  elseif item.origin == "lsp" then
    return cfg.sources.lsp
  elseif item.origin == "native" then
    return cfg.sources.native and not (cfg.sources.lsp and vim.tbl_contains(cfg.lsp_mirror_sources, group))
  end
  return require("slop.config").ai_enabled() and cfg.sources.ai[item.ai_kind]
end

---@param c table             merged module config
function M.configure(c)
  cfg = c
  -- the events of a task the new config drops are no longer handled: it would never be seen to end
  for _, item in ipairs(store.items()) do
    if not tracked(item) then
      store.remove(item.key)
    end
  end
  M.sync_echo()
end

--- Create the autocmds (in augroup "slop.progress", where the registry replays the lazy-load trigger).
---@param changed fun(now: boolean?)  called after the store changed (now = an item appeared/finished)
---@param ui fun()             re-layout (VimResized / TabEnter / 'laststatus' / 'cmdheight')
function M.start(changed, ui)
  on_change = changed
  local util = require("slop.core.util")
  local group = util.augroup("progress")
  local function au(event, opts)
    opts.group = group
    ids[#ids + 1] = api.nvim_create_autocmd(event, opts)
  end
  au("LspProgress", { desc = "slop: progress lsp", callback = M.lsp })
  au("Progress", { desc = "slop: progress messages", callback = M.native })
  local events = require("slop.core.events")
  au("User", {
    pattern = events.pattern("ai", "RequestStarted"),
    desc = "slop: progress ai",
    callback = function(ev)
      M.ai_started(ev.data)
    end,
  })
  au("User", {
    pattern = events.pattern("ai", "RequestFinished"),
    desc = "slop: progress ai",
    callback = function(ev)
      M.ai_finished(ev.data)
    end,
  })
  au({ "VimResized", "TabEnter" }, { desc = "slop: progress layout", callback = ui })
  au("OptionSet", { pattern = { "laststatus", "cmdheight" }, desc = "slop: progress layout", callback = ui })
  -- The progress float cannot open in the command-line window. Let native
  -- messages through even when they finish and expire before the user leaves.
  au("CmdwinEnter", {
    desc = "slop: progress in the command-line window",
    callback = function()
      M.suppress_echo(false)
    end,
  })
  au({ "UIEnter", "UILeave", "CmdwinLeave" }, {
    desc = "slop: progress echo",
    callback = function()
      vim.schedule(function() -- the UI list and cmdwin state are final on the next tick
        if #ids > 0 then -- not stopped meanwhile
          M.sync_echo()
        end
      end)
    end,
  })
end

--- Delete our autocmds and restore 'messagesopt'. The spinner's own cancel listener stays active.
function M.stop()
  for _, id in ipairs(ids) do
    pcall(api.nvim_del_autocmd, id)
  end
  ids, linked = {}, {}
  on_change = function(_) end
  cfg = nil
  M.suppress_echo(false)
end

return M
