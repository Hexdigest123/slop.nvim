--- Context gathering for AI requests. OWNER: complete. Everything returned is already redacted via core.secrets.
---
--- FIM context layout (format ported from microsoft/vscode-copilot-chat completions-core, MIT, (c) Microsoft
--- Corporation: comment-prefixed context blocks in front of the prefix, budget split 35/15/35/15):
---
---   <comment> Path: src/app.lua                              -- header        \
---   <comment> Enclosing scope (signatures above the prefix)  -- scope          | stable (35%)
---   <comment> Consider the following lua diagnostics ...     -- diagnostics    |
---   <comment> Compare this snippet from other.lua: ...       -- neighbours    /  (best snippet last)
---   <comment> These are recently edited files. ...           -- recent edits  \  volatile (15%)
---   <comment> Compare this snippet from yanked.lua: ...      -- ring          /
---   ...prefix (cut on line boundaries from the top)           -- prefix (35% + every unused share)
---   suffix (rest of the line + following lines)               -- suffix (15% + unused prefix share)
---
--- Git message buffers (COMMIT_EDITMSG, ...): only the message is context. Nothing from the scissors line on
--- (`git commit -v` puts the diff of the staged files there, blocked ones included, under a name no secrets rule
--- matches) and no comment line of git is sent; such a buffer is no neighbour, and is not tracked for edits / ring.
---@class slop.ai.context
local M = {}

local api = vim.api
local sources = require("slop.services.ai.context.sources")

M.DEFAULT_BUDGET = 16000
M.shares = { prefix = 0.35, suffix = 0.15, stable = 0.35, volatile = 0.15 }
M.window = { before = 3000, after = 1000 } -- max raw lines read around the cursor

---@class slop.ai.Context
---@field prompt string                   assembled prefix side (header + context blocks + prefix)
---@field suffix string
---@field parts table<string, string>     header, scope, diagnostics, neighbors, edits, ring, prefix
---@field blocked? boolean                true when the buffer is blocked (caller must not send)
---@field meta table                      { budget, prefix_row (first row in the prompt), suffix_row (last row),
---                                         prefix_complete, suffix_complete, filetype, indent }

---@class slop.ai.ContextOpts
---@field header? boolean                 default true
---@field scope? boolean
---@field neighbors? boolean
---@field recent_edits? boolean
---@field ring? boolean
---@field diagnostics? boolean
---@field budget? integer|"auto"          characters (auto = 16000)
---@field complete? table                validated completion options for source filtering
---@field report? table                  private collector; raw identities stay out of the returned context

-- Pure helpers ----------------------------------------------------------------------------------

--- Keep whole lines from the END of `lines` within `max` chars (newlines count). The last line is always kept
--- (truncated from the left if it alone is too long).
---@param lines string[]
---@param max integer
---@return string[] kept, boolean complete
function M.take_tail(lines, max)
  local n = #lines
  if n == 0 then
    return {}, true
  end
  local total = #lines[n]
  if total > max then
    local l, i = lines[n], #lines[n] - math.max(max, 0) + 1
    if i <= #l and vim.str_utf_start(l, i) ~= 0 then -- never start inside a multibyte character
      i = i + vim.str_utf_end(l, i) + 1
    end
    return { l:sub(i) }, n == 1 and #lines[n] <= max
  end
  local first = n
  for i = n - 1, 1, -1 do
    local l = #lines[i] + 1
    if total + l > max then
      break
    end
    total = total + l
    first = i
  end
  return vim.list_slice(lines, first, n), first == 1
end

--- Keep whole lines from the START of `lines` within `max` chars. The first line is always kept (truncated).
---@param lines string[]
---@param max integer
---@return string[] kept, boolean complete
function M.take_head(lines, max)
  local n = #lines
  if n == 0 then
    return {}, true
  end
  local total = #lines[1]
  if total > max then
    local l, e = lines[1], math.max(max, 0)
    if e >= 1 and vim.str_utf_end(l, e) ~= 0 then -- never end inside a multibyte character
      e = e + vim.str_utf_start(l, e) - 1
    end
    return { l:sub(1, e) }, false
  end
  local last = 1
  for i = 2, n do
    local l = #lines[i] + 1
    if total + l > max then
      break
    end
    total = total + l
    last = i
  end
  return vim.list_slice(lines, 1, last), last == n
end

--- Prefix every line with the buffer's comment leader (commentstring; "# %s" fallback).
---@param lines string[]
---@param cs? string
---@return string[]
function M.comment(lines, cs)
  if type(cs) ~= "string" or not cs:find("%s", 1, true) then
    cs = "# %s"
  end
  local out = {}
  for i, l in ipairs(lines) do
    local c = cs:gsub("%%s", function()
      return l
    end)
    out[i] = (c:gsub("%s+$", ""))
  end
  return out
end

--- Split `total` into the four shares.
---@param total integer
---@return {prefix: integer, suffix: integer, stable: integer, volatile: integer}
function M.split_budget(total)
  local s = M.shares
  return {
    prefix = math.floor(total * s.prefix),
    suffix = math.floor(total * s.suffix),
    stable = math.floor(total * s.stable),
    volatile = math.floor(total * s.volatile),
  }
end

--- Pack text blocks (priority order) into `max` chars; returns the kept blocks in priority order.
---@param blocks string[]
---@param max integer
---@param on_keep? fun(i: integer)
---@return string[] kept, integer used
function M.pack(blocks, max, on_keep)
  local out, used = {}, 0
  for i, b in ipairs(blocks) do
    if b ~= "" and used + #b + 1 <= max then
      out[#out + 1] = b
      used = used + #b + 1
      if on_keep then
        on_keep(i)
      end
    end
  end
  return out, used
end

--- Apply redaction spans (core.secrets.spans format) to a list of lines.
---@param lines string[]
---@param spans slop.secrets.Span[]
---@param first_row integer
---@param placeholder string
---@return string[]
function M.apply_spans(lines, spans, first_row, placeholder)
  if #spans == 0 then
    return lines
  end
  local by_row = {}
  for _, s in ipairs(spans) do
    local r = s.row - first_row + 1
    by_row[r] = by_row[r] or {}
    table.insert(by_row[r], s)
  end
  local out = vim.list_slice(lines)
  for r, list in pairs(by_row) do
    local l = out[r]
    if l then
      table.sort(list, function(a, b)
        return a.col > b.col
      end)
      for _, s in ipairs(list) do
        l = l:sub(1, s.col) .. placeholder .. l:sub(s.end_col + 1)
      end
      out[r] = l
    end
  end
  return out
end

--- "Indentation: 2 spaces" | "Indentation: tabs" hint for prompts.
---@param buf integer
---@return string
function M.indent_hint(buf)
  if not vim.bo[buf].expandtab then
    return "Indentation: tabs"
  end
  local sw = vim.bo[buf].shiftwidth
  if sw == 0 then
    sw = vim.bo[buf].tabstop
  end
  return ("Indentation: %d spaces"):format(sw)
end

-- Context blocks --------------------------------------------------------------------------------

local function header_block(rel, ft)
  if rel ~= "" then
    return { "Path: " .. rel }
  end
  if ft ~= "" then
    return { "Language: " .. ft }
  end
  return {}
end

local function scope_block(buf, row, col, cut_row)
  local ok, scopes = pcall(function()
    return require("slop.core.ts").scopes(buf, { row, col })
  end)
  if not ok or type(scopes) ~= "table" then
    return {}
  end
  local secrets = require("slop.core.secrets")
  local lines = {}
  for _, s in ipairs(scopes) do
    if s.range[1] < cut_row then
      local header = secrets.redact_lines(buf, s.header, s.range[1])
      vim.list_extend(lines, header)
    end
  end
  if #lines == 0 then
    return {}
  end
  table.insert(lines, 1, "Enclosing scope of the code below:")
  return lines
end

--- Diagnostics near the cursor. A message often quotes the text it is about ("Possible hardcoded password:
--- 'hunter2'"), in a wording no rule recognises: diagnostics of rows that hold a secret (or that are not sent at
--- all) are left out, and a secret value of the window quoted by another message is replaced.
---@param buf integer
---@param row integer
---@param rel string
---@param ft string
---@param sendable fun(row: integer): boolean  the row is part of what may be sent and holds no secret
---@param scrub fun(text: string): string       `text` without the secret values of the window
---@return string[]
local function diagnostics_block(buf, row, rel, ft, sendable, scrub)
  local ok, diags = pcall(vim.diagnostic.get, buf, { severity = { min = vim.diagnostic.severity.WARN } })
  if not ok or #diags == 0 then
    return {}
  end
  table.sort(diags, function(a, b)
    return math.abs(a.lnum - row) < math.abs(b.lnum - row)
  end)
  local secrets = require("slop.core.secrets")
  local lines = { ("Consider the following %s diagnostics from %s:"):format(ft ~= "" and ft or "", rel) }
  for i = 1, math.min(5, #diags) do
    local d = diags[i]
    local clean = math.abs(d.lnum - row) <= 30
    if clean then
      for r = d.lnum, math.max(d.lnum, d.end_lnum or d.lnum) do
        if not sendable(r) then
          clean = false
          break
        end
      end
    end
    if clean then
      local msg = (d.message or ""):gsub("\n.*", "")
      lines[#lines + 1] = ("%d:%d - %s"):format(d.lnum + 1, d.col + 1, scrub((secrets.redact_text(msg, buf))))
    end
  end
  return #lines > 1 and lines or {}
end

local function snippet_block(rel, lines)
  local out = { "Compare this snippet from " .. rel .. ":" }
  vim.list_extend(out, lines)
  return out
end

local function edits_blocks(report, eligible)
  local ev = require("slop.services.ai.context.edits").events()
  local secrets = require("slop.core.secrets")
  local out = {}
  for i = #ev, 1, -1 do -- most recent first (priority)
    local e = ev[i]
    if eligible(e.buf, e.id) then
      -- redacted when it was recorded; again with the rules of now. redact_diff is hunk-aware: it sees the lines
      -- without their "+"/"-"/" " prefix, so the PEM rule and the path's providers apply (redact_text would miss
      -- a pasted key). The diff has no file header: `path` names its file, for both sides.
      local diff = secrets.redact_diff(e.diff, { path = e.path })
      local lines = { "File: " .. (sources.path(report, e.id) or "[file]") }
      vim.list_extend(lines, vim.split(diff:gsub("\n$", ""), "\n", { plain = true }))
      out[#out + 1] = { buf = e.buf, lines = lines }
    end
  end
  return out
end

---@param report table
---@param win_first integer
---@param win_last integer
---@param taken {buf: integer, srow: integer, erow: integer}[]  neighbour snippets that are in the prompt
---@param eligible function
---@return {buf: integer, lines: string[]}[]
local function ring_blocks(report, win_first, win_last, taken, eligible)
  local ring = require("slop.services.ai.context.edits").ring()
  local secrets = require("slop.core.secrets")
  local out = {}
  for i = #ring, 1, -1 do
    local c = ring[i]
    local overlaps = c.buf == report.buf and c.srow <= win_last and (c.srow + #c.lines) >= win_first
    -- most of the chunk is in a neighbour snippet already: the same lines twice only use up the budget
    for _, t in ipairs(taken) do
      local shared = math.min(c.srow + #c.lines - 1, t.erow) - math.max(c.srow, t.srow) + 1
      overlaps = overlaps or (t.buf == c.buf and shared * 2 > #c.lines)
    end
    if not overlaps and eligible(c.buf, c.id) then
      local lines = secrets.redact_lines(c.path, c.lines, c.srow)
      out[#out + 1] = { buf = c.buf, lines = snippet_block(sources.path(report, c.id) or "[file]", lines) }
    end
  end
  return out
end

-- Git message buffers ----------------------------------------------------------------------------

local GIT_MESSAGE =
  { COMMIT_EDITMSG = true, MERGE_MSG = true, TAG_EDITMSG = true, NOTES_EDITMSG = true, EDIT_DESCRIPTION = true }
-- the end of git's scissors line, "<comment string> ------------------------ >8 ------------------------"
local SCISSORS = " " .. ("-"):rep(24) .. " >8 " .. ("-"):rep(24)
-- what core.commentChar = auto chooses from
local COMMENT_CHARS = "#;@!$%^&|:"

--- Is `buf` a message git opened in the editor (filetype gitcommit, or one of git's file names when filetype
--- detection is off)? Its name says nothing about its content: with `git commit -v` it holds the diff of the
--- staged files, so no path rule (block globs, cloak rules) applies to that text.
---@param buf integer
---@return boolean
function M.git_message(buf)
  if not api.nvim_buf_is_valid(buf) then
    return false
  end
  return vim.bo[buf].filetype == "gitcommit" or GIT_MESSAGE[api.nvim_buf_get_name(buf):match("[^/\\]*$")] == true
end

--- What of a git message buffer is the message: the rows above `cut` that do not start with `leader`.
--- `cut` is the row of the scissors line; without one, of a first `diff --git` line (a verbose diff whose scissors
--- line was edited away), else the line count. `leader` is the scissors line's prefix; without one, the first
--- character of git's comment block at the end when that is a comment character (core.commentChar, `auto`
--- included), else "#".
---@param buf integer
---@return {cut: integer, leader: string}
local function git_message_layout(buf)
  local n = api.nvim_buf_line_count(buf)
  local cut, leader, last_text ---@type integer?, string?, string?
  local at = 0
  while at < n and not cut do
    -- in pieces: the message and git's comments are short, the diff below them need not be read at all
    local lines = api.nvim_buf_get_lines(buf, at, at + 500, false)
    for i, l in ipairs(lines) do
      if #l > #SCISSORS and l:sub(-#SCISSORS) == SCISSORS then
        cut, leader = at + i - 1, l:sub(1, #l - #SCISSORS)
        break
      elseif l:sub(1, 11) == "diff --git " then
        cut = at + i - 1
        break
      elseif l:find("%S") then
        last_text = l
      end
    end
    at = at + #lines
  end
  if not leader then
    local c = last_text and last_text:sub(1, 1) or ""
    leader = (c ~= "" and COMMENT_CHARS:find(c, 1, true)) and c or "#"
  end
  return { cut = cut or n, leader = leader }
end

-- FIM --------------------------------------------------------------------------------------------

---@param budget? integer|"auto"
---@return integer
function M.resolve_budget(budget)
  if type(budget) == "number" and budget > 0 then
    return math.floor(budget)
  end
  return M.DEFAULT_BUDGET
end

--- Build FIM context for `buf` at (row, col) (0-based).
---@param buf integer
---@param row integer
---@param col integer
---@param opts? slop.ai.ContextOpts
---@return slop.ai.Context
function M.fim(buf, row, col, opts)
  opts = opts or {}
  buf = buf == 0 and api.nvim_get_current_buf() or buf
  local secrets = require("slop.core.secrets")
  local ft = vim.bo[buf].filetype
  local meta = { filetype = ft, indent = M.indent_hint(buf) }
  if secrets.is_blocked(buf) then
    return { prompt = "", suffix = "", parts = {}, blocked = true, meta = meta }
  end
  local B = M.resolve_budget(opts.budget)
  local share = M.split_budget(B)
  meta.budget = B

  -- raw window around the cursor, redacted with spans computed over the whole window
  local nlines = api.nvim_buf_line_count(buf)
  -- a git message: nothing from the scissors line on is read, and git's comment lines are not sent. With the
  -- cursor in either there is nothing to complete.
  local msg = M.git_message(buf) and git_message_layout(buf) or nil
  local limit = msg and msg.cut or nlines -- rows from `limit` on are no context
  local function git_comment(line)
    return msg ~= nil and vim.startswith(line, msg.leader)
  end
  if msg and (row >= limit or git_comment(api.nvim_buf_get_lines(buf, row, row + 1, false)[1] or "")) then
    return { prompt = "", suffix = "", parts = {}, blocked = true, meta = meta }
  end
  -- read only as many lines as the budget can use (≥ 8 chars per line on average), capped by M.window
  local span = math.floor(B / 8) + 20
  local first = math.max(0, row - math.min(M.window.before, span))
  local last = math.min(limit - 1, row + math.min(M.window.after, span))
  local raw = api.nvim_buf_get_lines(buf, first, last + 1, false)
  -- spans over LOOKBACK more rows above the window: a PEM block that begins above it still covers its rows
  local lb = math.max(0, first - secrets.LOOKBACK)
  local above = api.nvim_buf_get_lines(buf, lb, first, false)
  local spans = vim.tbl_filter(function(s)
    return s.row >= first
  end, secrets.spans(buf, vim.list_extend(above, raw), lb))
  local cur = raw[row - first + 1] or ""
  col = math.min(col, #cur)
  local before_spans, after_spans = {}, {}
  local ph = secrets.placeholder()
  local other = {}
  for _, s in ipairs(spans) do
    if s.row == row then
      if s.end_col <= col then
        before_spans[#before_spans + 1] = s
      elseif s.col >= col then
        after_spans[#after_spans + 1] = { row = s.row, col = s.col - col, end_col = s.end_col - col }
      else -- crosses the cursor: redact the part before it
        before_spans[#before_spans + 1] = { row = s.row, col = s.col, end_col = col }
        after_spans[#after_spans + 1] = { row = s.row, col = 0, end_col = s.end_col - col }
      end
    else
      other[#other + 1] = s
    end
  end
  local red = M.apply_spans(raw, other, first, ph)
  local cur_before = M.apply_spans({ cur:sub(1, col) }, before_spans, row, ph)[1]
  local cur_after = M.apply_spans({ cur:sub(col + 1) }, after_spans, row, ph)[1]
  -- the lines of each side with their rows (not every row of the window is sent: git's comment lines)
  local prefix_lines, prefix_rows, suffix_lines, suffix_rows = {}, {}, { cur_after }, { row }
  for i, l in ipairs(red) do
    local r = first + i - 1
    if r ~= row and not git_comment(raw[i]) then
      local lines, rows = prefix_lines, prefix_rows
      if r > row then
        lines, rows = suffix_lines, suffix_rows
      end
      lines[#lines + 1], rows[#rows + 1] = l, r
    end
  end
  prefix_lines[#prefix_lines + 1], prefix_rows[#prefix_rows + 1] = cur_before, row
  -- for what is derived from the buffer's text (diagnostics): the rows with a secret, and the secrets themselves
  local secret_rows, secret_values = {}, {}
  for _, s in ipairs(spans) do
    secret_rows[s.row] = true
    local value = (raw[s.row - first + 1] or ""):sub(s.col + 1, s.end_col)
    if #value >= 4 then -- (shorter ones would shred every message)
      secret_values[#secret_values + 1] = value
    end
  end
  local function sendable(r)
    return r >= first and r <= last and not secret_rows[r] and not git_comment(raw[r - first + 1])
  end
  local function scrub(text)
    for _, value in ipairs(secret_values) do
      local init = 1
      while true do
        local s, e = text:find(value, init, true)
        if not s then
          break
        end
        text = text:sub(1, s - 1) .. ph .. text:sub(e + 1)
        init = s + #ph
      end
    end
    return text
  end

  local report = opts.report or sources.new(buf)
  local rel = sources.path(report, report.origin) or ""
  local cs = vim.bo[buf].commentstring
  local eligible = sources.filter(buf, opts.complete, report)

  -- suffix (15%)
  local suffix_take, suffix_done = M.take_head(suffix_lines, share.suffix)
  local suffix_used = #table.concat(suffix_take, "\n")

  -- stable context (35%): header > scope > diagnostics > neighbours
  local function block(lines)
    if #lines == 0 then
      return ""
    end
    return table.concat(M.comment(lines, cs), "\n")
  end
  local parts = {}
  local min_prefix = B - suffix_used - share.stable - share.volatile
  local est = M.take_tail(prefix_lines, math.max(min_prefix, share.prefix))
  local cut_row = prefix_rows[#prefix_rows - #est + 1]
  local stable = {}
  if opts.header ~= false then
    parts.header = block(header_block(rel, ft))
    stable[#stable + 1] = parts.header
  end
  if opts.scope ~= false then
    parts.scope = block(scope_block(buf, row, col, cut_row))
    stable[#stable + 1] = parts.scope
  end
  if opts.diagnostics ~= false then
    parts.diagnostics = block(diagnostics_block(buf, row, rel, ft, sendable, scrub))
    stable[#stable + 1] = parts.diagnostics
  end
  local neighbor_blocks = {}
  local snippet_of = {} ---@type slop.ai.Snippet[]
  if opts.neighbors ~= false then
    local ref = table.concat(vim.list_slice(prefix_lines, math.max(1, #prefix_lines - 59)), "\n")
    local ok, snips = pcall(require("slop.services.ai.context.neighbors").snippets, buf, ref, { eligible = eligible })
    if ok then
      -- priority: best first; output order: best last
      for i = #snips, 1, -1 do
        local path = sources.path(report, sources.identity(snips[i].buf)) or "[file]"
        neighbor_blocks[#neighbor_blocks + 1] = block(snippet_block(path, snips[i].lines))
        snippet_of[#snippet_of + 1] = snips[i]
      end
    end
  end
  local stable_kept = {}
  local _, stable_used = M.pack(vim.list_extend(vim.list_slice(stable), neighbor_blocks), share.stable, function(i)
    stable_kept[i] = true
  end)
  -- restore output order: stable blocks in their order, neighbours ascending (best last)
  sources.add(report, "buffer", buf)
  local out_blocks = {}
  for i, b in ipairs(stable) do
    if stable_kept[i] then
      out_blocks[#out_blocks + 1] = b
      if b == parts.scope or b == parts.diagnostics then
        sources.add(report, b == parts.scope and "scope" or "diagnostics", buf)
      end
    end
  end
  local kept_neighbors = {}
  local taken = {} -- the buffer rows the kept snippets show (a ring chunk of the same rows adds nothing)
  for i = #neighbor_blocks, 1, -1 do
    if stable_kept[#stable + i] then
      kept_neighbors[#kept_neighbors + 1] = neighbor_blocks[i]
      out_blocks[#out_blocks + 1] = neighbor_blocks[i]
      local s = snippet_of[i]
      sources.add(report, "neighbor", s.buf)
      taken[#taken + 1] = { buf = s.buf, srow = s.srow, erow = s.srow + #s.lines - 1 }
    end
  end
  parts.neighbors = table.concat(kept_neighbors, "\n")

  -- volatile context (15%): recent edits (most recent first) > ring
  local volatile = {}
  parts.edits = ""
  if opts.recent_edits ~= false then
    local eb = edits_blocks(report, eligible)
    if #eb > 0 then
      -- Pack the actual lines sent. Each one gets its own comment delimiters.
      local intro = block({ "These are recently edited files. Do not suggest code that has been deleted." })
      local outro = block({ "End of recent edits" })
      local budget = share.volatile - #intro - #outro - 2
      local blocks = {}
      for _, edit in ipairs(eb) do
        blocks[#blocks + 1] = block(edit.lines)
      end
      local kept = M.pack(blocks, math.max(0, budget), function(i)
        sources.add(report, "recent_edit", eb[i].buf)
      end)
      if #kept > 0 then
        local lines = { intro }
        for i = #kept, 1, -1 do -- oldest first in the prompt
          lines[#lines + 1] = kept[i]
        end
        lines[#lines + 1] = outro
        parts.edits = table.concat(lines, "\n")
      end
    end
  end
  local volatile_used = parts.edits ~= "" and (#parts.edits + 1) or 0
  if parts.edits ~= "" then
    volatile[#volatile + 1] = parts.edits
  end
  if opts.ring ~= false then
    local rb = {}
    local chunks = ring_blocks(report, first, last, taken, eligible)
    for _, chunk in ipairs(chunks) do
      rb[#rb + 1] = block(chunk.lines)
    end
    local kept, used = M.pack(rb, share.volatile - volatile_used, function(i)
      sources.add(report, "ring", chunks[i].buf)
    end)
    volatile_used = volatile_used + used
    local ring_out = {}
    for i = #kept, 1, -1 do
      ring_out[#ring_out + 1] = kept[i]
    end
    parts.ring = table.concat(ring_out, "\n")
    vim.list_extend(volatile, ring_out)
  end

  -- prefix: everything that is left
  local prefix_budget = B - suffix_used - stable_used - volatile_used
  local prefix_take, prefix_done = M.take_tail(prefix_lines, math.max(prefix_budget, share.prefix))
  local prefix = table.concat(prefix_take, "\n")
  if prefix_done and not suffix_done then
    local extra = prefix_budget - #prefix
    if extra > 0 then
      suffix_take, suffix_done = M.take_head(suffix_lines, suffix_used + extra)
    end
  end
  parts.prefix = prefix

  local ctx_blocks = vim.list_extend(out_blocks, volatile)
  local context = table.concat(
    vim.tbl_filter(function(b)
      return b ~= ""
    end, ctx_blocks),
    "\n"
  )
  meta.prefix_row = prefix_rows[#prefix_rows - #prefix_take + 1]
  meta.suffix_row = suffix_rows[#suffix_take]
  meta.prefix_complete = prefix_done and first == 0
  meta.suffix_complete = suffix_done and last == limit - 1
  return {
    prompt = (context ~= "" and (context .. "\n") or "") .. prefix,
    suffix = table.concat(suffix_take, "\n"),
    parts = parts,
    meta = meta,
  }
end

-- Files / rules (used by edit) -------------------------------------------------------------------

local SKIP_DIRS = {
  [".git"] = true,
  node_modules = true,
  vendor = true,
  target = true,
  dist = true,
  build = true,
  [".venv"] = true,
  venv = true,
  __pycache__ = true,
  [".cache"] = true,
}

local files_cache = {} ---@type table<string, {time: number, files: string[]}>
local files_jobs = {} ---@type table<string, true>  roots with a listing in flight (`git ls-files`, then its filter)
local files_gen = 0 -- invalidations so far: a listing that began before the last one is stored as expired
M.files_ttl = 30000
-- ms the FIRST listing of a root may take: waiting for git, then filtering its list (what is not filtered by
-- then follows in the background). Later listings return the cache at once and refresh it in the background.
M.files_wait = 500
M.files_walk_ms = 300 -- time budget of the directory walk (no git, not a repository, git still running)
M.files_slice_ms = 8 -- main-loop time of one background step of a listing
local files_au = false

local function files_autocmds()
  if files_au then
    return
  end
  files_au = true
  api.nvim_create_autocmd({ "BufNewFile", "BufFilePost", "BufDelete" }, {
    group = api.nvim_create_augroup("slop.ai.context.files", { clear = true }),
    desc = "slop: invalidate project file list",
    callback = function()
      files_cache = {}
      files_gen = files_gen + 1
    end,
  })
end

--- Directory walk fallback, bounded in files and time (it runs on the main loop).
---@param root string
---@return string[]
local function walk(root)
  local out, t0 = {}, vim.uv.hrtime()
  for name, kind in
    require("slop.core.project").entries(root, {
      depth = 20,
      skip = function(dir)
        return not SKIP_DIRS[vim.fs.basename(dir)]
      end,
    })
  do
    if kind == "file" then
      out[#out + 1] = name
      if #out >= 20000 or vim.uv.hrtime() - t0 > M.files_walk_ms * 1e6 then
        break
      end
    end
  end
  return out
end

---@class slop.ai.context.FilterJob
---@field out string[]                    the paths kept so far, in the order they came
---@field files? string[]                 the result (sorted), once step() returned true
---@field step fun(ms: number): boolean   work for about `ms`; true when there is nothing left to do

--- Secrets-filtered, sorted list of `rel` (paths relative to root: a list, or the NUL-separated output of
--- `git ls-files -z`), as a job that works in steps. The filter costs a realpath per file (a link is judged by its
--- target too), about 15 µs each: done in one go, the list of a repository with 50000 files held the main loop
--- for 3/4 s, on the first call and on every refresh.
---@param root string
---@param rel string[]|string
---@return slop.ai.context.FilterJob
local function filter_job(root, rel)
  local job = { out = {} } ---@type slop.ai.context.FilterJob
  local deadline = 0
  local function pause()
    if vim.uv.hrtime() >= deadline then
      coroutine.yield()
    end
  end
  local co = coroutine.create(function()
    local secrets = require("slop.core.secrets")
    local out = job.out
    local runs = { 1 } -- where the sorted runs of `out` start (git lists its files in order: few runs)
    local at = 0
    local next_path = type(rel) == "string" and rel:gmatch("[^%z]+")
      or function()
        at = at + 1
        return rel[at]
      end
    while true do
      local batch, abs, keep = {}, {}, {}
      for i = 1, 256 do
        batch[i] = next_path()
        if not batch[i] then
          break
        end
        abs[i] = vim.fs.joinpath(root, batch[i])
      end
      if #batch == 0 then
        break
      end
      for _, a in ipairs(secrets.filter_paths(abs)) do
        keep[a] = true
      end
      for i, f in ipairs(batch) do
        if keep[abs[i]] then
          if #out > 0 and f < out[#out] then
            runs[#runs + 1] = #out + 1
          end
          out[#out + 1] = f
        end
      end
      pause()
    end
    -- natural merge sort: pairs of runs are merged until one is left (table.sort cannot stop half-way)
    local src, n = out, #out
    runs[#runs + 1] = n + 1
    while #runs > 2 do
      local dst, starts, moved = {}, {}, 0
      local function put(v)
        dst[#dst + 1] = v
        moved = moved + 1
        if moved % 1024 == 0 then
          pause()
        end
      end
      for r = 1, #runs - 1, 2 do
        local a, a_end = runs[r], runs[r + 1] - 1
        local b, b_end = runs[r + 1], (runs[r + 2] or (n + 1)) - 1 -- (no second run: empty)
        starts[#starts + 1] = #dst + 1
        while a <= a_end and b <= b_end do
          if src[b] < src[a] then
            put(src[b])
            b = b + 1
          else
            put(src[a])
            a = a + 1
          end
        end
        for k = a, a_end do
          put(src[k])
        end
        for k = b, b_end do
          put(src[k])
        end
      end
      starts[#starts + 1] = n + 1
      src, runs = dst, starts
    end
    job.files = src
  end)
  function job.step(ms)
    deadline = vim.uv.hrtime() + ms * 1e6
    local ok, err = coroutine.resume(co)
    if not ok then
      -- (fail closed: no list rather than an unfiltered one)
      job.files = {}
      require("slop.core.log").scope("ai").debug("project file list of %s failed: %s", root, err)
    end
    return coroutine.status(co) == "dead"
  end
  return job
end

--- Finish `job` in the background, a few ms at a time, and make its result the cached list of `root`.
---@param root string
---@param job slop.ai.context.FilterJob
---@param gen integer  files_gen when the listing began
local function finish_later(root, job, gen)
  files_jobs[root] = true
  local function step()
    if job.step(M.files_slice_ms) then
      files_jobs[root] = nil
      files_cache[root] = { time = gen == files_gen and vim.uv.now() or 0, files = job.files or {} }
    else
      vim.defer_fn(step, 2) -- (a timer, not vim.schedule: typed keys are handled in between)
    end
  end
  vim.defer_fn(step, 2)
end

--- Start `git ls-files` for `root` without waiting. `on_exit(list)` runs in the luv callback (fast context) with
--- git's output (the relative paths, NUL-separated; splitting megabytes of it is left to the job), or false when
--- git failed (e.g. not a repository). Returns false when git cannot start.
---@param root string
---@param on_exit fun(list: string|false)
---@return boolean started
local function git_ls(root, on_exit)
  if vim.fn.executable("git") ~= 1 then
    return false
  end
  local cmd = { "git", "-C", root, "ls-files", "--cached", "--others", "--exclude-standard", "-z" }
  local ok = pcall(vim.system, cmd, { text = true }, function(res)
    on_exit(res.code == 0 and (res.stdout or "") or false)
  end)
  return ok
end

--- Project files relative to `root` (git ls-files --cached --others --exclude-standard, else a directory walk),
--- secrets-filtered, sorted, cached per root (30 s; invalidated on file create/delete/rename). Never blocks for
--- long: git runs in the background and its list is filtered in steps. The first call per root takes at most
--- `M.files_wait` ms with git's list (in a very large repository it returns the part filtered by then, the rest
--- follows), or returns a walk bounded by `M.files_walk_ms` when git has not answered; later calls return the
--- cache while a new listing replaces it.
---@param root? string                    default core.project.root()
---@return string[]
function M.files(root)
  root = root or require("slop.core.project").root()
  files_autocmds()
  local c = files_cache[root]
  if c and vim.uv.now() - c.time < M.files_ttl then
    return c.files
  end
  local t0, gen = vim.uv.hrtime(), files_gen
  local result ---@type string|false|nil  git's list; false = no list; nil = git still running
  local used = false -- git's answer was taken right here (its scheduled half must not start a second listing)
  if not files_jobs[root] then
    files_jobs[root] = true
    local started = git_ls(root, function(list)
      result = list
      vim.schedule(function()
        if used then
          return
        end
        if list then
          finish_later(root, filter_job(root, list), gen)
        else
          files_jobs[root] = nil
        end
      end)
    end)
    if not started then
      files_jobs[root] = nil
      result = false
    elseif not c then
      -- fast events only (the git exit callback): also safe inside a completion function (textlock)
      vim.wait(M.files_wait, function()
        return result ~= nil
      end, 10, true)
    end
  end
  if result == nil and c then
    return c.files -- stale but instant; the listing in flight replaces it
  end
  used = result ~= nil
  local job, budget
  if result then
    job, budget = filter_job(root, result), math.max(20, M.files_wait - (vim.uv.hrtime() - t0) / 1e6)
  else
    job, budget = filter_job(root, walk(root)), M.files_walk_ms
  end
  local done = job.step(budget)
  local list = job.files
  if not done then
    -- more files than the time allows: those filtered so far now, all of them once the job is through
    list = vim.list_slice(job.out)
    table.sort(list)
  end
  files_cache[root] = { time = vim.uv.now(), files = list or {} }
  if used then -- (else the listing in flight replaces the walk)
    if done then
      files_jobs[root] = nil
    else
      finish_later(root, job, gen)
    end
  end
  return files_cache[root].files
end

--- Invalidate the files cache (all roots or one).
---@param root? string
function M.invalidate_files(root)
  files_gen = files_gen + 1
  if root then
    files_cache[root] = nil
  else
    files_cache = {}
  end
end

---@class slop.ai.FileContent
---@field path string                     absolute
---@field rel string
---@field text string                     redacted
---@field filetype? string
---@field truncated? boolean

--- Normalized path, nothing expanded: `$NAME` in a file name is part of the name ("routes/$id.tsx"), no variable.
---@param path string
---@return string
local function norm(path)
  return vim.fs.normalize(path, { expand_env = false })
end

--- The file a name stands for: absolute, in the home directory (`~/...`), else below `root`. (vim.fs.normalize
--- alone reads every leading "~" as the home directory: "~notes.md" became "<home>notes.md".)
---@param path string
---@param root string
---@return string
local function resolve(path, root)
  local home = path == "~" or path:sub(1, 2) == "~/"
  if not home and path:sub(1, 1) ~= "/" and not path:match("^%a:[/\\]") then
    path = vim.fs.joinpath(root, path)
  end
  return norm(path)
end

---@param s string
---@return boolean
local function valid_utf8(s)
  if not s:find("[\128-\255]") then
    return true
  end
  -- every well-formed sequence becomes a letter: what is left of the high bytes is malformed
  local rest = s:gsub("[\194-\223][\128-\191]", "a")
    :gsub("[\224-\239][\128-\191][\128-\191]", "a")
    :gsub("[\240-\244][\128-\191][\128-\191][\128-\191]", "a")
  return not rest:find("[\128-\255]")
end

--- Content of a project file for prompts (live buffer first, else disk), redacted; blocked files are refused.
---@param path string                      absolute, `~/...`, or relative to root
---@param opts? {root?: string, max_bytes?: integer, skip_reviews?: boolean}
---@return slop.ai.FileContent?, string? err
function M.file(path, opts)
  opts = opts or {}
  local root = opts.root or require("slop.core.project").root()
  local abs = resolve(path, root)
  local secrets = require("slop.core.secrets")
  -- a symlink with an innocent name must not expose a blocked file (block globs and cloak rules match names)
  local real = vim.uv.fs_realpath(abs)
  real = real and norm(real) or nil
  if secrets.is_blocked(abs) or (real and secrets.is_blocked(real)) then
    return nil, "blocked by secrets rules: " .. path
  end
  local max = opts.max_bytes or (100 * 1024)
  local text
  local b = -1 -- exact name match (bufnr() takes a file-pattern and accepts partial matches)
  for _, x in ipairs(api.nvim_list_bufs()) do
    local name = api.nvim_buf_is_loaded(x) and norm(api.nvim_buf_get_name(x))
    if name and (name == abs or name == real) then
      b = x
      break
    end
  end
  if b > 0 then
    if opts.skip_reviews and M.in_review(b) then
      return nil, "pending inline review"
    end
    if secrets.is_blocked(b) then
      return nil, "blocked by secrets rules: " .. path
    end
    text = table.concat(api.nvim_buf_get_lines(b, 0, -1, false), "\n")
  else
    local st = vim.uv.fs_stat(abs)
    if not st or st.type ~= "file" then
      return nil, "no such file: " .. path
    end
    local f = io.open(abs, "rb")
    if not f then
      return nil, "cannot read: " .. path
    end
    text = f:read(max + 1) or ""
    f:close()
  end
  if text:find("%z") then
    return nil, "binary file: " .. path
  end
  local truncated = #text > max
  if truncated then
    text = text:sub(1, max)
    text = text:gsub("[^\n]*$", "")
  end
  -- a file in another encoding, read from disk: as a buffer would hold it ('fileencodings' ends in latin1), not
  -- bytes that make the request invalid UTF-8
  if b <= 0 and not valid_utf8(text) then
    text = vim.iconv(text, "latin1", "utf-8") or text
  end
  local rel = abs
  pcall(function()
    rel = require("slop.core.project").relpath(abs, root)
  end)
  -- the rules of the name and of the file it resolves to
  text = secrets.redact_text(text, abs)
  if real and real ~= abs then
    text = secrets.redact_text(text, real)
  end
  if b > 0 then
    -- A preview buffer can have a separate path for cloak and the secrets policy.
    local effective = secrets.effective_path(b)
    if effective ~= abs and effective ~= real then
      text = secrets.redact_text(text, effective)
    end
  end
  return {
    path = abs,
    rel = rel,
    text = text,
    filetype = vim.filetype.match({ filename = abs }),
    truncated = truncated or nil,
  }
end

-- A live buffer with an inline review contains the proposed text.
function M.in_review(buf)
  local diff = package.loaded["slop.core.ui.diff"]
  return diff ~= nil and #diff.list(buf) > 0
end

--- Rules files (e.g. ".nvim/rules.md", "AGENTS.md", "CLAUDE.md") that exist, redacted, global first.
--- With opts.from (a directory inside root), every directory from root down to `from` is searched
--- (walk-up), root first, so the most specific file comes last.
---@param root? string
---@param names string[]
---@param opts? {from?: string, max_bytes?: integer}
---@return {path: string, rel: string, text: string}[]
function M.rules(root, names, opts)
  opts = opts or {}
  local project = require("slop.core.project")
  root = norm(root or project.root())
  local dirs = { root }
  if opts.from then
    local from = norm(opts.from)
    if vim.startswith(from, root .. "/") then
      local chain = {}
      local d = from
      while d and d ~= root and #d > #root do
        table.insert(chain, 1, d)
        d = vim.fs.dirname(d)
      end
      vim.list_extend(dirs, chain)
    end
  end
  local out, seen = {}, {}
  local function add(path, label)
    if path and not seen[path] then
      seen[path] = true
      local fc = M.file(path, { root = root, max_bytes = opts.max_bytes, skip_reviews = label ~= nil })
      if fc then
        out[#out + 1] = { path = fc.path, rel = label or fc.rel, text = fc.text }
      end
    end
  end
  -- Keep the global names distinct from files an ACP agent reads in the project on its own.
  for _, name in ipairs(names or {}) do
    local relative = name:gsub("^%./", ""):gsub("^%.nvim/", "")
    add(project.global_file(relative), "~/.nvim/" .. relative)
  end
  for _, dir in ipairs(dirs) do
    -- If home is the project, do not retry a rejected link under ~/.nvim as a project rule.
    local home = project.is_home(dir)
    for _, name in ipairs(names or {}) do
      local p = norm(vim.fs.joinpath(dir, name))
      if not (home and vim.startswith(p, dir .. "/.nvim/")) and vim.uv.fs_stat(p) then
        add(p)
      end
    end
  end
  return out
end

-- Tracking -----------------------------------------------------------------------------------------

local trackers = {} ---@type table<string, true>  who asked for tracking
local tracker_au = false

--- The slop module that called track() / untrack().
---@return string?
local function caller_module()
  for level = 3, 8 do
    local info = debug.getinfo(level, "S")
    if not info then
      return nil
    end
    local name = info.source:match("slop[/\\]modules[/\\]([%w_]+)[/\\]")
    if name then
      return name
    end
  end
end

--- Start recent-edits / ring tracking (idempotent; complete calls this in setup). It lasts as long as one of
--- those who asked for it is left: `owner` (default: the calling slop module) leaves with untrack(), a module
--- also when it is disabled (User SlopModuleDisabled). Nothing goes on taking copies of every buffer and diffing
--- every edit for a feature that is off.
---@param owner? string
function M.track(owner)
  trackers[owner or caller_module() or "*"] = true
  if not tracker_au then
    tracker_au = true
    require("slop.core.events").on(nil, "ModuleDisabled", function(data)
      if type(data) == "table" and type(data.name) == "string" then
        M.untrack(data.name)
      end
    end)
  end
  require("slop.services.ai.context.edits").attach()
end

--- Stop tracking for `owner` (default: the calling slop module). With no owner left the autocmds and timers go,
--- and what was recorded (baselines, recent edits, ring, neighbour token sets) is dropped.
---@param owner? string
function M.untrack(owner)
  owner = owner or caller_module() or "*"
  if not trackers[owner] then
    return
  end
  trackers[owner] = nil
  if next(trackers) == nil then
    require("slop.services.ai.context.edits").reset()
    require("slop.services.ai.context.neighbors").reset()
  end
end

return M
