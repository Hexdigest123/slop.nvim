--- Recent-edits log + context ring. OWNER: complete.
---
--- Recent edits: per-buffer baseline snapshot; after an idle period (or on BufLeave / InsertLeave) the diff
--- baseline -> current (vim.text.diff, unified, 3 lines context) is recorded as an event and the baseline moves on.
--- Defaults follow copilot's recentEditsProvider (MIT, (c) Microsoft): max 8 edits, 2000 chars per edit.
---
--- Ring: chunks of recently yanked / visited / saved text (llama.vim-style "ring buffer" idea), deduplicated by
--- Jaccard similarity, used as extra volatile context. A chunk is always whole buffer lines: the rules that find a
--- secret need the text in front of it (`key: value`, a token's prefix), so a yank that starts inside a line is
--- recorded as the lines it covers.
---
--- Only buffers that are not blocked by core.secrets are tracked, and no git message buffer (COMMIT_EDITMSG: with
--- `commit -v` it holds the diff of other files, blocked ones too, under a name no rule matches). Edit diffs are
--- redacted when recorded (hunk-aware, BEFORE they are cut to size: a token cut short is no longer recognised) and
--- again when rendered; ring chunks are redacted when captured (with look-back, the buffer is at hand then) and
--- again when rendered.
---@class slop.ai.context.edits
local M = {}

local api = vim.api
local sources = require("slop.services.ai.context.sources")

M.opts = {
  max_events = 8,
  max_event_chars = 2000,
  max_buffer_bytes = 1024 * 1024,
  debounce = 500,
  ring_size = 16,
  ring_chunk_lines = 64,
  ring_min_lines = 3,
}

local snapshots = {} ---@type table<integer, {tick: integer, lines: string[], id: table}>
local events = {} ---@type {buf: integer, path: string, id: table, diff: string, time: number}[]
local ring = {} ---@type {path: string, id: table, buf: integer, srow: integer, lines: string[], set: table, n: integer, time: number}[]
local timers = {} ---@type table<integer, uv.uv_timer_t>
local attached = false

local function trackable(buf)
  if not api.nvim_buf_is_valid(buf) or not api.nvim_buf_is_loaded(buf) then
    return false
  end
  if vim.bo[buf].buftype ~= "" or api.nvim_buf_get_name(buf) == "" then
    return false
  end
  if vim.b[buf].completion == false or vim.b[buf].slop_complete == false then
    return false
  end
  local bytes = api.nvim_buf_get_offset(buf, api.nvim_buf_line_count(buf))
  if bytes > M.opts.max_buffer_bytes then
    return false
  end
  if require("slop.services.ai.context").git_message(buf) then
    return false
  end
  local config = require("slop.config")
  return #config.errors("complete") == 0 and sources.allowed(buf, config.get("complete"))
end

--- Take a baseline snapshot of `buf` (if it has none).
---@param buf integer
---@param force? boolean
function M.snapshot(buf, force)
  if not trackable(buf) then
    snapshots[buf] = nil
    return
  end
  local id = sources.identity(buf)
  if not force and snapshots[buf] and vim.deep_equal(snapshots[buf].id, id) then
    return
  end
  snapshots[buf] =
    { id = id, tick = api.nvim_buf_get_changedtick(buf), lines = api.nvim_buf_get_lines(buf, 0, -1, false) }
end

--- The first whole lines of `text` within `limit` bytes (at least two: a hunk header and one line of it).
---@param text string
---@param limit integer
---@return string
local function head_lines(text, limit)
  if #text <= limit then
    return text
  end
  local pos, kept, n = 1, 0, 0
  while pos <= #text do
    local nl = text:find("\n", pos, true) or (#text + 1)
    if n >= 2 and nl - 1 > limit then
      break
    end
    kept, n, pos = nl - 1, n + 1, nl + 1
  end
  return text:sub(1, kept)
end

local function truncate_hunks(diff, max)
  if #diff <= max then
    return diff
  end
  local hunks = {}
  for line in vim.gsplit(diff, "\n", { plain = true }) do
    if line:match("^@@") or #hunks == 0 then
      hunks[#hunks + 1] = {}
    end
    table.insert(hunks[#hunks], line)
  end
  local out, n = {}, 0
  for _, hk in ipairs(hunks) do
    local text = table.concat(hk, "\n")
    if n + #text + 1 > max then
      break
    end
    out[#out + 1] = text
    n = n + #text + 1
  end
  if #out == 0 then
    local e = max
    if vim.str_utf_end(diff, e) ~= 0 then -- never end inside a multibyte character (invalid UTF-8 request body)
      e = e + vim.str_utf_start(diff, e) - 1
    end
    return diff:sub(1, e)
  end
  return table.concat(out, "\n")
end

--- Record the pending edit of `buf` now (baseline -> current).
---@param buf integer
function M.flush(buf)
  local snap = snapshots[buf]
  if not snap or not api.nvim_buf_is_valid(buf) then
    return
  end
  if not trackable(buf) then
    -- renamed to a blocked file, or grown past max_buffer_bytes (a diff of megabytes takes seconds): untracked
    snapshots[buf] = nil
    return
  end
  -- :saveas, a retargeted symlink or cloak.attach() may change the rules
  -- for a buffer even without a text change. Never diff across identities.
  local id = sources.identity(buf)
  if not vim.deep_equal(id, snap.id) then
    M.snapshot(buf, true)
    return
  end
  local tick = api.nvim_buf_get_changedtick(buf)
  if tick == snap.tick then
    return
  end
  local cur = api.nvim_buf_get_lines(buf, 0, -1, false)
  local a = table.concat(snap.lines, "\n") .. "\n"
  local b = table.concat(cur, "\n") .. "\n"
  snapshots[buf] = { id = id, tick = tick, lines = cur }
  if a == b then
    return
  end
  local ok, diff = pcall(vim.text.diff, a, b, { ctxlen = 3, result_type = "unified" })
  if not ok or type(diff) ~= "string" or diff == "" then
    return
  end
  -- redact first, then cut to size: a token that the cut shortens is no longer recognised by the rule that hides
  -- it, and its first characters would be sent. Only the head of a huge diff is looked at; that cut is on a line
  -- break, so every rule still sees whole lines. redact_diff is hunk-aware (it sees the lines without their
  -- "+"/"-"/" " prefix: the PEM rule and the path's providers apply); the diff has no file header, `path` names
  -- its file (a header made up from the name would be split wrongly at a " b/" in it).
  local path = id.path
  local head = head_lines(diff, 16 * M.opts.max_event_chars)
  local redacted = require("slop.core.secrets").redact_diff(head, {
    path = path,
    -- Skip two full line-by-line scans in the ordinary case with no markers anywhere.
    old_lines = a:find("PRIVATE KEY", 1, true) and snap.lines or {},
    new_lines = b:find("PRIVATE KEY", 1, true) and cur or {},
  })
  diff = truncate_hunks(redacted, M.opts.max_event_chars)
  if diff == "" then
    return
  end
  events[#events + 1] = { buf = buf, path = path, id = id, diff = diff, time = vim.uv.now() }
  while #events > M.opts.max_events do
    table.remove(events, 1)
  end
end

local function schedule_flush(buf)
  local t = timers[buf]
  if not t then
    t = assert(vim.uv.new_timer())
    timers[buf] = t
  end
  t:stop()
  t:start(
    M.opts.debounce,
    0,
    vim.schedule_wrap(function()
      M.flush(buf)
    end)
  )
end

---@return {buf: integer, path: string, id: table, diff: string, time: number}[]
function M.events()
  return events
end

-- Ring -------------------------------------------------------------------------------------------

--- Add a chunk of text to the ring (deduplicated: a chunk >= 90% similar to an existing one replaces it).
---@param buf integer
---@param srow integer                 0-based first row
---@param lines string[]
function M.ring_add(buf, srow, lines)
  if #lines < M.opts.ring_min_lines or not trackable(buf) then
    return
  end
  -- redact now, with look-back: a chunk/yank that starts inside a PEM block never sees its BEGIN line later
  local secrets = require("slop.core.secrets")
  local from = math.max(0, srow - secrets.LOOKBACK)
  local above = api.nvim_buf_get_lines(buf, from, srow, false)
  local n_above = #above
  lines = vim.list_slice(secrets.redact_lines(buf, vim.list_extend(above, lines), from), n_above + 1)
  local nb = require("slop.services.ai.context.neighbors")
  local set, n = nb.tokens(table.concat(lines, "\n"))
  if n < 3 then
    return
  end
  for i = #ring, 1, -1 do
    if nb.jaccard(set, n, ring[i].set, ring[i].n) > 0.9 then
      table.remove(ring, i)
    end
  end
  local id = sources.identity(buf)
  ring[#ring + 1] = {
    buf = buf,
    id = id,
    path = id.path,
    srow = srow,
    lines = lines,
    set = set,
    n = n,
    time = vim.uv.now(),
  }
  while #ring > M.opts.ring_size do
    table.remove(ring, 1)
  end
end

--- Add the lines a yank covered to the ring. The register text itself is not used: a character-wise or block-wise
--- yank starts inside a line, behind what a rule needs to see (the key of `key: value`, the first characters of a
--- token), and would be stored unredacted.
---@param buf integer
---@param reg string[]      v:event.regcontents
---@param regtype? string   v:event.regtype
function M.ring_yank(buf, reg, regtype)
  if #reg < M.opts.ring_min_lines or not api.nvim_buf_is_valid(buf) then
    return
  end
  -- (the marks are the only position a yank reports)
  local s = api.nvim_buf_get_mark(buf, "[")[1] - 1
  local e = api.nvim_buf_get_mark(buf, "]")[1] - 1
  if s < 0 or e < s then
    return
  end
  local lines = api.nvim_buf_get_lines(buf, s, math.min(e + 1, s + M.opts.ring_chunk_lines), false)
  -- under :lockmarks the marks are those of an earlier change. The 2nd line of a yank is a whole line of the
  -- buffer (a slice of it for a block): when it is not, these are other rows.
  local l2, r2 = lines[2], reg[2]
  local block = (regtype or ""):sub(1, 1) == "\22"
  if not l2 or not (l2 == r2 or (block and l2:find(vim.trim(r2), 1, true))) then
    return
  end
  M.ring_add(buf, s, lines)
end

--- Chunk around the cursor of the current window.
---@param buf integer
function M.ring_cursor(buf)
  local win = api.nvim_get_current_win()
  if api.nvim_win_get_buf(win) ~= buf then
    return
  end
  local row = api.nvim_win_get_cursor(win)[1] - 1
  local half = math.floor(M.opts.ring_chunk_lines / 2)
  local s = math.max(0, row - half)
  M.ring_add(buf, s, api.nvim_buf_get_lines(buf, s, s + M.opts.ring_chunk_lines, false))
end

---@return table[]
function M.ring()
  return ring
end

-- Wiring -----------------------------------------------------------------------------------------

--- Start tracking (idempotent). Takes baselines of loaded buffers lazily (BufEnter / InsertEnter / first change).
function M.attach()
  if attached then
    return
  end
  attached = true
  local group = api.nvim_create_augroup("slop.ai.context", { clear = true })
  api.nvim_create_autocmd({ "BufEnter", "InsertEnter", "BufReadPost", "BufFilePost" }, {
    group = group,
    desc = "slop: ai context baseline",
    callback = function(ev)
      M.snapshot(ev.buf)
    end,
  })
  api.nvim_create_autocmd({ "TextChanged", "TextChangedI" }, {
    group = group,
    desc = "slop: ai context recent edits",
    callback = function(ev)
      if not snapshots[ev.buf] then
        M.snapshot(ev.buf)
        return
      end
      schedule_flush(ev.buf)
    end,
  })
  api.nvim_create_autocmd({ "InsertLeave", "BufLeave" }, {
    group = group,
    desc = "slop: ai context flush edits",
    callback = function(ev)
      M.flush(ev.buf)
      if ev.event == "BufLeave" then
        M.ring_cursor(ev.buf)
      end
    end,
  })
  api.nvim_create_autocmd("BufWritePost", {
    group = group,
    desc = "slop: ai context ring (save)",
    callback = function(ev)
      M.ring_cursor(ev.buf)
    end,
  })
  api.nvim_create_autocmd("TextYankPost", {
    group = group,
    desc = "slop: ai context ring (yank)",
    callback = function(ev)
      local e = vim.v.event
      -- yanks only ("recently yanked"): text that was deleted or changed is not offered back as context
      if e.operator == "y" and type(e.regcontents) == "table" then
        M.ring_yank(ev.buf, e.regcontents, e.regtype)
      end
    end,
  })
  api.nvim_create_autocmd({ "BufWipeout", "BufDelete" }, {
    group = group,
    desc = "slop: ai context cleanup",
    callback = function(ev)
      M.flush(ev.buf)
      snapshots[ev.buf] = nil
      local t = timers[ev.buf]
      if t then
        timers[ev.buf] = nil
        t:stop()
        t:close()
      end
      require("slop.services.ai.context.neighbors").forget(ev.buf)
    end,
  })
  M.snapshot(api.nvim_get_current_buf())
end

--- Stop tracking and forget everything: autocmds, timers, baselines, events and ring (context.untrack(), tests).
function M.reset()
  snapshots, events, ring = {}, {}, {}
  for _, t in pairs(timers) do
    if not t:is_closing() then
      t:stop()
      t:close()
    end
  end
  timers = {}
  attached = false
  pcall(api.nvim_del_augroup_by_name, "slop.ai.context")
end

---@return boolean
function M.is_attached()
  return attached
end

return M
