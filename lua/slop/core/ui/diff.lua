--- Inline diff review with per-hunk accept/reject. OWNER: edit.
--- Used by edit (agent replacement) and rest (AI gen/fix into a possibly non-current buffer).
---
--- APPLIED PREVIEW: `show()` writes the new lines into the buffer right away (per hunk, bottom-to-top with
--- nvim_buf_set_text). Added/changed lines are real buffer text highlighted `SlopDiffAdd` (syntax stays);
--- the removed lines are drawn as virt_lines (`SlopDiffDelete`) above their hunk.
---   accept(i)  keeps the hunk (only its decoration goes away)
---   reject(i)  restores the hunk's old lines
--- The whole review (apply + every reject) is ONE undo block (undojoin while our change is the newest undo state).
--- `reject_all()` with nothing accepted and nothing else changed undoes the block (buffer not left 'modified').
--- If the user undoes that block with `u`, the hunk rejected last comes back for review (_revive); with no rejected
--- hunk left the handle closes as "rejected" without touching the buffer again.
---
--- Hunks are tracked with extmarks, repaired after changes that replace whole lines (see "Tracking repair"). A
--- reload of the buffer from its file ends the review: its rows are not the rows of the new text.
---
--- Buffer-local keymaps (normal mode, nowait) exist while at least one handle is active in the buffer; they act on
--- the hunk (or review region) under the cursor (]h/[h: relative to the pending hunks) and fall through to the key's
--- previous/native meaning everywhere else.
---@class slop.ui.diff
local M = {}

local api = vim.api
local util = require("slop.core.util")

---@class slop.diff.Hunk
---@field index integer
---@field old_start integer                0-based row in the original range
---@field old_count integer
---@field old_lines string[]
---@field display_lines? string[]          masked old lines for virtual text only
---@field new_start integer                0-based row in the new lines
---@field new_count integer
---@field new_lines string[]
---@field state "pending"|"accepted"|"rejected"
---@field mark? integer                    tracking extmark (internal)
---@field paired? boolean                  the mark has an end: rows of the hunk are in the buffer (internal)
---@field eof? boolean                     pure deletion at the end of the buffer (internal)
---@field seq? integer                     undo number of the change that rejected it (internal)
---@field order? integer                   when it was rejected, among the rejects of its review (internal)
---@field rank? integer                    document order across reviews, to break ties between adjacent deletions
---@field text? string[]                   its lines as last seen in the buffer (internal)
---@field pad? integer[]                   rows between it and the two ends of the region, then (internal)
---@field ctx? table                       deleted lines: the lines they were between, then (internal)
---@field locate? table                    its rows were rewritten: it is to be found among them (internal)
---@field lost? integer                    undo number of the change that rewrote it beyond tracking (internal)

---@class slop.diff.Opts
---@field keymaps? table<string, string|false>|false  accept, reject, accept_all, reject_all, next, prev, refine
---                                        (buffer-local); `false` instead of the table: no review keys at all
---@field on_refine? fun(handle: slop.diff.Handle)
---@field on_done? fun(result: "accepted"|"rejected"|"partial"|"unchanged", handle: slop.diff.Handle)
---@field conflict? boolean                region changed while in flight: show a warning line
---@field title? string                    label shown above the first hunk
---@field hints? boolean                   key hints as eol text on each hunk (default true)
---@field jump? boolean                    move the cursor to the first hunk when the buffer is current and the user is
---                                        in Normal mode (default false)

M.default_keymaps = {
  accept = "ga",
  reject = "gr",
  accept_all = "gA",
  reject_all = "gR",
  next = "]h",
  prev = "[h",
  refine = "<C-r>",
}

util.hl({
  SlopDiffAdd = { link = "DiffAdd" },
  SlopDiffDelete = { link = "DiffDelete" },
  SlopDiffHint = { link = "Comment" },
  SlopDiffTitle = { link = "Title" },
  SlopDiffWarn = { link = "DiagnosticWarn" },
})

local function ns_decor()
  return util.ns("diff")
end
local function ns_track()
  return util.ns("diff.track")
end

---@class slop.diff.BufState
---@field maps table<string, {action: string, saved: table?}>
---@field group integer
---@field fix table<table, table>  the rows noted for hunks (by hunk) and regions (by handle), see sync()
---@field prev table?          the last whole-row deletion / insertion (maybe half of a :move, a filter, a Vp)
---@field last table?          the last change that moved rows: its on_bytes numbers, changenr(), and whether it
---                            was an undo if that is known (see changed())
---@field epoch integer        counts the bursts of changes (the main loop ran in between)
---@field waiting boolean      a flush is scheduled
---@field touched boolean?     rows changed since settle() last looked at the undo state
---@field dirty boolean?       the text changed since settle() last read what the hunks hold
---@field seq_cur integer?     undotree() numbers when it last did
---@field seq_last integer?

local by_buf = {} ---@type table<integer, slop.diff.Handle[]>
local buf_state = {} ---@type table<integer, slop.diff.BufState>
local attached = {} ---@type table<integer, true>  buffers with our nvim_buf_attach() callbacks
local editing = {} ---@type table<integer, true>  buffers a review is changing right now (Handle:_edit)
local lost = {} ---@type table<integer, integer>  hunks given up per buffer, not reported yet
local next_id = 0

local function notify(msg, level)
  require("slop.core.log").notify(msg, level)
end

--- The message of an error, without its traceback and positions ("…/diff.lua:123: Buffer is not 'modifiable'").
---@return string
local function reason(err)
  local text = tostring(err):gsub("\nstack traceback:.*", "")
  return text:match("E%d+:[^\n]*") or (text:gsub("^.*:%d+: ", ""))
end

-- Pure diff ---------------------------------------------------------------------------------------

local function join(lines)
  if #lines == 0 then
    return ""
  end
  return table.concat(lines, "\n") .. "\n"
end

--- Pure: line hunks between two line lists (vim.text.diff indices, histogram).
---@param old string[]
---@param new string[]
---@return slop.diff.Hunk[]
function M.compute(old, new)
  local idx = vim.text.diff(join(old), join(new), { result_type = "indices", algorithm = "histogram" }) --[[@as integer[][] ]]
  local hunks = {}
  for i, h in ipairs(idx) do
    local sa, ca, sb, cb = h[1], h[2], h[3], h[4]
    local old_start = ca == 0 and sa or sa - 1
    local new_start = cb == 0 and sb or sb - 1
    hunks[i] = {
      index = i,
      old_start = old_start,
      old_count = ca,
      old_lines = vim.list_slice(old, old_start + 1, old_start + ca),
      new_start = new_start,
      new_count = cb,
      new_lines = vim.list_slice(new, new_start + 1, new_start + cb),
      state = "pending",
    }
  end
  return hunks
end

-- Buffer helpers -----------------------------------------------------------------------------------

local function get_line(buf, row)
  return api.nvim_buf_get_lines(buf, row, row + 1, false)[1] or ""
end

--- Replace rows [s, e) of `buf` with `lines` using nvim_buf_set_text (extmarks on other lines survive).
---@param buf integer
---@param s integer
---@param e integer
---@param lines string[]
local function replace_rows(buf, s, e, lines)
  local lc = api.nvim_buf_line_count(buf)
  if #lines > 0 then
    if e > s then
      api.nvim_buf_set_text(buf, s, 0, e - 1, #get_line(buf, e - 1), lines)
    elseif s < lc then
      local t = vim.list_extend(vim.list_slice(lines), { "" })
      api.nvim_buf_set_text(buf, s, 0, s, 0, t)
    else
      local last = #get_line(buf, lc - 1)
      api.nvim_buf_set_text(buf, lc - 1, last, lc - 1, last, vim.list_extend({ "" }, lines))
    end
  elseif e > s then
    if e < lc then
      api.nvim_buf_set_text(buf, s, 0, e, 0, { "" })
    elseif s > 0 then
      api.nvim_buf_set_text(buf, s - 1, #get_line(buf, s - 1), e - 1, #get_line(buf, e - 1), { "" })
    else
      api.nvim_buf_set_lines(buf, 0, -1, false, {})
    end
  end
end

local function undotree(buf)
  return api.nvim_buf_call(buf, function()
    return vim.fn.undotree()
  end)
end

--- Is the change with undo number `seq` part of the buffer's current state (on the undo-tree path to `seq_cur`,
--- which undotree() lists at the top level)? 0 (no undo information) and changes undo can no longer reach count as
--- applied.
---@param ut table  undotree()
---@param seq integer
---@return boolean
local function applied(ut, seq)
  if seq <= 0 then
    return true
  elseif seq > ut.seq_cur then
    return false
  end
  local entries = ut.entries or {}
  if #entries == 0 or seq < entries[1].seq then
    return true
  end
  for _, e in ipairs(entries) do
    if e.seq == seq then
      return true
    end
  end
  return false
end

--- Where a tracking mark is: its start (row, column) and its end (a mark without an end: its start again).
---@return integer? sr, integer? sc, integer? er, integer? ec
local function mark_pos(buf, id)
  local m = api.nvim_buf_get_extmark_by_id(buf, ns_track(), id, { details = true })
  if not m or not m[1] then
    return nil
  end
  local sr, sc, d = m[1], m[2], m[3] or {}
  local er, ec = d.end_row or sr, d.end_col or sc
  if er < sr or (er == sr and ec < sc) then
    -- rows put exactly at an empty hunk moved its start (right gravity) past its end: it is where its end is
    sr, sc = er, ec
  end
  return sr, sc, er, ec
end

--- The rows [s, e) of a range from sr:sc to er:ec: a row it shares with the text after it counts.
---@return integer s, integer e
local function span(sr, sc, er, ec)
  if er == sr and ec == sc then
    return sr, sr
  end
  return sr, (ec > 0 and er + 1 or er)
end

--- Rows [s, e) currently covered by a tracking mark.
---@return integer? s, integer? e
local function mark_rows(buf, id, eof)
  local sr, sc, er, ec = mark_pos(buf, id)
  if not sr then
    return nil
  elseif eof then
    -- a point after the last line (a rewrite of the whole buffer leaves the mark below it)
    sr = math.min(sr, api.nvim_buf_line_count(buf) - 1)
    return sr + 1, sr + 1
  end
  return span(sr, sc, er, ec)
end

local function expand_tabs(s, ts)
  if not s:find("\t", 1, true) then
    return s
  end
  local out, col = {}, 0
  for ch in s:gmatch("[^\t]*\t?") do
    local text = ch:gsub("\t$", "")
    out[#out + 1] = text
    col = col + api.nvim_strwidth(text)
    if ch:sub(-1) == "\t" then
      local n = ts - (col % ts)
      out[#out + 1] = (" "):rep(n)
      col = col + n
    end
  end
  return table.concat(out)
end

local function width_for(buf)
  for _, win in ipairs(api.nvim_list_wins()) do
    if api.nvim_win_get_buf(win) == buf then
      return api.nvim_win_get_width(win)
    end
  end
  return vim.o.columns
end

--- virt_lines above buffer line 1 are only drawn as filler lines ('topfill'): show them when `win` is at the top.
---@param buf integer
---@param win integer
local function show_top(buf, win)
  local n = 0
  for _, m in ipairs(api.nvim_buf_get_extmarks(buf, ns_decor(), { 0, 0 }, { 0, -1 }, { details = true })) do
    local d = m[4]
    if d.virt_lines and d.virt_lines_above then
      n = n + #d.virt_lines
    end
  end
  if n == 0 then
    return
  end
  api.nvim_win_call(win, function()
    if vim.fn.line("w0") == 1 and vim.fn.winsaveview().topfill < n then
      vim.fn.winrestview({ topfill = n })
    end
  end)
end
M._show_top = show_top

--- How many undo states a review remembers the rows of (see recall(); 'undolevels' is 1000 by default).
M._states = 1000

-- Tracking repair ---------------------------------------------------------------------------------
-- Extmarks follow ordinary edits. A change that REPLACES whole lines at the edge of a hunk (a formatter on :w, gcc,
-- :move, :%!filter) they cannot follow: the start mark has right gravity (a line opened above the hunk is not part
-- of it) and is sent to the end of the new text, the end mark to its start. Rejecting such a hunk would leave
-- proposed lines behind, or remove other lines.
--   * on_bytes reports every change before the marks move: where a hunk is after a replacement is worked out there
--     (map_pos). From then on it is followed by arithmetic (the text is already the new one when on_bytes runs: no
--     mark can be set there), until its mark is put there when rows are next asked for (sync).
--   * A hunk or a region with an end inside the replaced text (a formatter rewrote the lines around it, or the whole
--     buffer) is looked for in the new text (relocate). A hunk that is not found is given up: it stays as it is,
--     like an accepted one (lose). A region that is not found is not known any more (Handle:range()).
--   * Undo and redo return to rows that were seen before: they are remembered per undo state (recall, remember).
--     For a state that is not remembered, undo leaves the marks where Nvim puts them back.

---@class slop.diff.Splice  the text from r0:c0 to r1:c1 became the text from r0:c0 to r2:c2

--- Where position x:c is after a change; nil when it was inside replaced text. 3rd result: its mark would not get
--- there (the marks of a range go to the wrong ends of a replacement).
---@param x integer
---@param c integer
---@param sp slop.diff.Splice
---@param closing? boolean  the end of a range (text put exactly at it is after it; at a start: before it)
---@return integer? row, integer? col, boolean moved
local function map_pos(x, c, sp, closing)
  if x < sp.r0 or (x == sp.r0 and c < sp.c0) then
    return x, c, false
  elseif x > sp.r1 or (x == sp.r1 and c > sp.c1) then
    return x + sp.r2 - sp.r1, x == sp.r1 and c + sp.c2 - sp.c1 or c, false
  elseif sp.r1 == sp.r0 and sp.c1 == sp.c0 then
    if closing then
      return x, c, false
    end
    return sp.r2, sp.c2, false
  elseif sp.r2 == sp.r0 and sp.c2 == sp.c0 then
    return sp.r0, sp.c0, false -- only deleted: where the deleted text started
  elseif x == sp.r0 and c == sp.c0 then
    return x, c, true -- the replaced text started here: so does the new text
  elseif x == sp.r1 and c == sp.c1 then
    return sp.r2, sp.c2, true -- it ended here: after the new text
  end
  return nil, nil, true
end

--- Undo number of the change being made (inside on_bytes): the newest one, or the one being redone. 0 for a change
--- being undone (nothing is to be brought back when it is undone "again"). (undotree() lists every undo state of
--- the buffer: not to be asked for each of the thousand changes of a formatter, see changed().)
local function change_seq(buf)
  local ut = vim.fn.undotree(buf)
  for _, e in ipairs(ut.entries or {}) do
    if e.curhead then
      return e.seq > ut.seq_cur and e.seq or 0
    end
  end
  return ut.seq_last
end

--- Is change `b` (r0, c0, dr1, dc1, b1, dr2, dc2, b2 of on_bytes) what undoes change `a`?
local function reverses(a, b)
  return a[1] == b[1]
    and a[2] == b[2]
    and a[3] == b[6]
    and a[4] == b[7]
    and a[5] == b[8]
    and a[6] == b[3]
    and a[7] == b[4]
    and a[8] == b[5]
end

---@class slop.diff.Tracked  a hunk (`h` nil: the review region of `hd`) from s:sc to er:ec, which is rows [s, e)
---@field hd slop.diff.Handle
---@field h? slop.diff.Hunk
---@field s integer
---@field e integer
---@field sc? integer  (default 0)
---@field er? integer  (default: `e`)
---@field ec? integer  (default 0)
---@field f? table     what is noted for it already (BufState.fix)

--- Note where a tracked range is after change `sp`.
---@param st slop.diff.BufState
---@param t slop.diff.Tracked
---@param sp slop.diff.Splice
---@param undone fun(): boolean  is the change being undone?
---@param seq fun(): integer     its undo number (change_seq())
local function plan(st, t, sp, undone, seq)
  local hd, h, s, e = t.hd, t.h, t.s, t.e
  local key = h or hd
  local sc, er, ec = t.sc or 0, t.er or e, t.ec or 0
  local s2, sc2, ms = map_pos(s, sc, sp, false)
  local e2, ec2, me = s2, sc2, ms
  if er ~= s or ec ~= sc then
    e2, ec2, me = map_pos(er, ec, sp, true)
  elseif s == sp.r0 and sc == sp.c0 and sp.r1 == s and sp.c1 == sc then
    s2, sc2, e2, ec2 = s, sc, s, sc -- text put exactly at an empty range goes below it (as its marks have it)
  end
  if s2 and e2 and not (ms or me or t.f) then
    return -- the marks follow this change
  elseif undone() then
    -- a change being undone: Nvim puts every mark it displaced back where it was (and recall() knows the rows of
    -- the state). Rows worked out here would be in its way: the marks are not where they will be until it is done.
    st.fix[key] = nil
    return
  elseif s2 and e2 then
    local rs, re = span(s2, sc2, e2, ec2)
    st.fix[key] = { hd = hd, h = h, s = rs, e = re, sc = sc2, er = e2, ec = ec2, locate = t.f and t.f.locate }
    return
  end
  local was = t.f and t.f.locate
  if not was then
    was = h and h.locate or (not h and hd._locate) or nil
  end
  was = (was and was.o) and was or nil
  -- An end is inside the replaced text: only the new text can tell where the range is (relocate()).
  if e == s then
    -- (deleted lines have no text to be found by: the text around them has to tell. A region of nothing but
    -- deleted lines is where those are.)
    st.fix[key] = h and { hd = hd, h = h, lost = seq(), row = s }
      or { hd = hd, s = s, e = s, locate = { gone = true, seq = seq() } }
    return
  end
  -- Until the text is read the range stands for all the rewritten rows as well (a row shared with the text after
  -- them counts).
  local a = sp.r0
  local b1 = sp.r1 + (sp.c1 > 0 and 1 or 0)
  local b2 = sp.r2 + ((sp.c1 > 0 or sp.c2 > 0) and 1 or 0)
  local top = math.min(s, a)
  was = was or { o = 0, k = e - s, n = e - s }
  st.fix[key] = {
    hd = hd,
    h = h,
    s = top,
    e = e2 and (ec2 > 0 and e2 + 1 or e2) or b2,
    -- where the range was in these rows, how many rows it had, and how many rows they were before the rewrite
    locate = { o = was.o + s - top, k = was.k, n = was.n + (s - top) + (math.max(e, b1) - e), seq = seq() },
  }
end

--- Give a hunk up: its rows are not known any more. Its text stays (as if accepted); undoing change `seq` brings it
--- back (_sync_undo).
---@param hd slop.diff.Handle
---@param h slop.diff.Hunk
---@param seq integer
local function lose(hd, h, seq)
  h.state, h.lost, h.locate = "accepted", seq, nil
  hd:_clear_decor(h)
  hd._stale = true
  lost[hd.buf] = (lost[hd.buf] or 0) + 1
end

--- Move the tracking mark of a hunk to rows [s, e) (the same mark: undo can still put it back where it was).
--- With `sc`, `er`, `ec`: from s:sc to er:ec (ends inside a line, after lines were joined).
---@param buf integer
---@param h slop.diff.Hunk
---@param s integer
---@param e integer
---@param sc? integer
---@param er? integer
---@param ec? integer
local function set_rows(buf, h, s, e, sc, er, ec)
  local o = { id = h.mark, right_gravity = false, strict = false }
  if h.paired then
    o.end_row, o.end_col, o.right_gravity, o.end_right_gravity = er or e, ec or 0, true, false
  end
  pcall(api.nvim_buf_set_extmark, buf, ns_track(), s, sc or 0, o)
end

--- Options of a review region's mark over rows [s, e) (`ec`: up to e:ec). Both ends take text put exactly at them
--- as outside (a line opened above the review, text typed at the start of the line below it): what the review
--- itself restores at its edges is added by _revert().
---@param id? integer
---@param e integer
---@param ec? integer
local function region_opts(id, e, ec)
  return { id = id, end_row = e, end_col = ec or 0, right_gravity = true, end_right_gravity = false, strict = false }
end

-- A deletion at EOF lives at the last byte, logically one row below it.
-- Another review (or undo) can move the same point back inside the file.
local function place_region(hd, first, last)
  local buf = hd.buf
  local lc = api.nvim_buf_line_count(buf)
  hd._region_eof = first == last and first >= lc or nil
  if hd._region_eof then
    hd._region = api.nvim_buf_set_extmark(buf, ns_track(), lc - 1, #get_line(buf, lc - 1), {
      id = hd._region,
      right_gravity = true,
    })
  else
    hd._region = api.nvim_buf_set_extmark(buf, ns_track(), math.min(first, lc - 1), 0, region_opts(hd._region, last))
  end
end

--- Put the marks at the rows noted for them. Not inside on_bytes (see above): before rows are read. Only marks
--- are touched, never the text.
---@param buf integer
local function sync(buf)
  local st = buf_state[buf]
  if not st or next(st.fix) == nil then
    return
  end
  local fix = st.fix
  st.fix = {}
  for _, f in pairs(fix) do
    local hd, h = f.hd, f.h
    if not hd._done and not h then
      if hd._region and not hd._region_eof then
        local o = region_opts(hd._region, f.er or f.e, f.ec)
        pcall(api.nvim_buf_set_extmark, buf, ns_track(), f.s, f.sc or 0, o)
        hd._locate = f.locate or hd._locate
      end
    elseif not hd._done and h and h.state == "pending" and h.mark and not h.eof then
      if f.lost then
        -- (only the text around it can tell where it is: relocate())
        h.locate = { gone = true, seq = f.lost, row = f.row }
      else
        set_rows(buf, h, f.s, f.e, f.sc, f.er, f.ec)
        h.locate = f.locate or h.locate
      end
      hd._stale = true -- (its decorations were moved by the change as well)
    end
  end
end

--- Drop what is noted for a handle (its marks are being set anew, or it is closing).
local function forget(hd)
  local st = buf_state[hd.buf]
  for key, f in pairs(st and st.fix or {}) do
    if f.hd == hd then
      st.fix[key] = nil
    end
  end
end

--- A line without its white space: what a formatter leaves of it.
local function squeeze(line)
  return (line:gsub("%s+", ""))
end

--- Is line `m` what line `l` was (both without white space)? The same, or with something around it that is no
--- word: commented (gc), or with the comma or the brackets a formatter adds.
---@param l string
---@param m string
---@return boolean
local function same_line(l, m)
  if l == m then
    return true
  elseif l == "" or m == "" then
    return false
  end
  local long, short = m, l
  if #l > #m then
    long, short = l, m
  end
  local p = long:find(short, 1, true)
  return p ~= nil and not (long:sub(1, p - 1) .. long:sub(p + #short)):find("%w")
end

--- Do the rows `cur` hold the lines of `was`, row by row (lines without white space)? Its first, its last, and
--- half of them at least.
---@param was string[]
---@param cur string[]
---@return boolean
local function in_place(was, cur)
  if #was ~= #cur or #was == 0 or not (same_line(was[1], cur[1]) and same_line(was[#was], cur[#cur])) then
    return false
  end
  local n = 0
  for i, l in ipairs(was) do
    n = n + (same_line(l, cur[i]) and 1 or 0)
  end
  return n * 2 >= #cur
end

--- Do the rows `cur` look like `was` (lines without white space)? In place, or with two thirds of the lines of
--- both the same: a formatter joins and splits some lines, and changes a few.
---@param was string[]
---@param cur string[]
---@return boolean
local function alike(was, cur)
  if #cur == 0 then
    return #was == 0
  elseif in_place(was, cur) then
    return true
  end
  local same = #cur
  for _, d in ipairs(vim.text.diff(join(was), join(cur), { result_type = "indices" })) do
    same = same - d[4]
  end
  return same * 3 >= math.max(#was, #cur) * 2
end

--- The runs of rows in `bare` that are the text of `want` whatever the line breaks (both: lines without white
--- space), as { first, last }. Blank lines at the ends of `want` are part of a run as far as they are there.
---@param bare string[]
---@param want string[]
---@return {[1]: integer, [2]: integer}[]
local function runs(bare, want)
  local lead, trail = 0, 0
  while lead < #want and want[lead + 1] == "" do
    lead = lead + 1
  end
  if lead == #want then
    return {} -- nothing but blank lines: those are everywhere
  end
  while want[#want - trail] == "" do
    trail = trail + 1
  end
  local text = table.concat(want, "", lead + 1, #want - trail)
  local out = {}
  for i, l in ipairs(bare) do
    if l ~= "" and text:sub(1, #l) == l then
      local pos, j = 1, i
      while j and pos <= #text do
        l = bare[j]
        if l and text:sub(pos, pos + #l - 1) == l then
          pos, j = pos + #l, j + 1
        else
          j = nil
        end
      end
      if j then
        local s, e = i, j - 1
        for _ = 1, lead do
          s = (s > 1 and bare[s - 1] == "") and s - 1 or s
        end
        for _ = 1, trail do
          e = bare[e + 1] == "" and e + 1 or e
        end
        out[#out + 1] = { s, e }
      end
    end
  end
  return out
end

--- Find the rows that hold the lines `was` now, among rows [a, b) of the buffer: the rows a rewrite left (plan()),
--- which were `loc.n` rows with `was` in the `loc.k` rows from the `loc.o`-th on.
---   1. The run of rows that is `was` but for white space and line breaks. Of several, the only one about where it
---      was, if there is one; a short text has to be about where it was in any case.
---   2. As many rows as before, and the rows it was at still hold its lines: there.
---   3. The only run that starts and ends like it, looks like it and is about where it was.
---@param buf integer
---@param a integer
---@param b integer
---@param loc table
---@param was string[]
---@return integer? s, integer? e, boolean? exact  (exact: by 1.)
local function find(buf, a, b, loc, was)
  if #was == 0 then
    return nil
  end
  local d = math.abs((b - a) - loc.n) -- rows added or removed: how far it has gone, if all of them were above it
  local at = a + loc.o
  local lo, hi = math.max(a, at - 2000), math.min(b, at + loc.k + 2000)
  local rows = api.nvim_buf_get_lines(buf, lo, hi, false)
  local bare, want = vim.tbl_map(squeeze, rows), vim.tbl_map(squeeze, was)
  local function near(i)
    return math.abs(lo + i - 1 - at) <= d
  end
  local same = runs(bare, want)
  if #same > 1 then
    same = vim.tbl_filter(function(r)
      return near(r[1])
    end, same)
    if #same ~= 1 then
      return nil -- its text is there more than once: nobody can tell which it is
    end
  end
  -- (far from where it was, a line like "end" or "}" is not it for being the only one: its own may have changed)
  if #same == 1 and (near(same[1][1]) or #table.concat(want) >= 16) then
    return lo + same[1][1] - 1, lo + same[1][2], true
  end
  local i0 = at - lo + 1
  if d == 0 and in_place(want, vim.list_slice(bare, i0, i0 + loc.k - 1)) then
    return at, at + loc.k
  end
  local found, n = nil, 0
  for i = 1, (want[1] ~= "" and want[#want] ~= "") and #rows or 0 do -- (a blank line is no end to know it by)
    if bare[i] == want[1] and near(i) then
      -- (it had loc.k rows, give or take the rows added or removed)
      for j = math.max(i, i + loc.k - 1 - d), math.min(#rows, i + loc.k - 1 + d) do
        if bare[j] == want[#want] and alike(want, vim.list_slice(bare, i, j)) then
          found, n = { lo + i - 1, lo + j }, n + 1
        end
      end
    end
  end
  if n == 1 and found then
    return found[1], found[2]
  end
end

--- Where the row boundaries of the lines `was` are in the lines `cur`, which are `was` but for line breaks (both:
--- lines without white space): a function from a boundary of `was` (0: before its first line) to one of `cur`.
--- nil when they are not the same text.
---@param was string[]
---@param cur string[]
---@return (fun(p: integer, closing: boolean?): integer)?
local function aligned(was, cur)
  if table.concat(was) ~= table.concat(cur) then
    return nil
  end
  local cum, n = { [0] = 0 }, 0 -- the text before each boundary of `cur`
  for r, l in ipairs(cur) do
    n = n + #l
    cum[r] = n
  end
  return function(p, closing)
    -- the text before the boundary, and the blank lines right before (i) and after it (j)
    local c, i, j = 0, 0, 0
    for t = 1, p do
      c = c + #was[t]
    end
    while i < p and was[p - i] == "" do
      i = i + 1
    end
    while was[p + j + 1] == "" do
      j = j + 1
    end
    local lo = 0
    while cum[lo] < c do
      lo = lo + 1
    end
    if cum[lo] > c then
      return closing and lo or lo - 1 -- inside a line (two were joined): that line belongs to the range
    end
    -- the boundaries with that much text before them: blank lines lie between them. A range keeps its own.
    local hi = lo
    while cum[hi + 1] == c do
      hi = hi + 1
    end
    if closing then
      return lo + math.min(i, hi - lo)
    end
    return hi - math.min(j, hi - lo)
  end
end

--- The same for lines a rewrite changed: unchanged lines keep the boundaries between them, and so do lines that
--- were only joined or split, or changed one for one. nil for a boundary among lines that became other lines.
--- (Lines put exactly at a boundary are after the end of a range and before its start, as for its marks.)
--- 2nd result: how many lines of `cur` are lines of `was`.
---@param was string[]
---@param cur string[]
---@return fun(p: integer, closing: boolean?): integer?
---@return integer same
local function rebase(was, cur)
  local blocks = vim.text.diff(join(was), join(cur), { result_type = "indices", algorithm = "histogram" })
  local same = #cur
  for _, d in ipairs(blocks) do
    same = same - d[4]
  end
  local function map(p, closing)
    local delta = 0
    for _, d in ipairs(blocks) do
      local an, bn = d[2], d[4]
      local a0, b0 = an == 0 and d[1] or d[1] - 1, bn == 0 and d[3] or d[3] - 1 -- the boundaries before the block
      if p < a0 or (p == a0 and an == 0 and closing) then
        break
      elseif p > a0 + an or an == 0 then
        delta = b0 + bn - (a0 + an)
      else
        -- at the changed lines, or among them (which blank lines are "changed" is the diff's choice: at their
        -- ends as well, the text tells)
        local at = aligned(vim.list_slice(was, a0 + 1, a0 + an), vim.list_slice(cur, b0 + 1, b0 + bn))
        if at then
          return b0 + at(p - a0, closing)
        elseif p == a0 then
          break
        elseif p == a0 + an then
          delta = b0 + bn - (a0 + an)
        else
          return an == bn and b0 + p - a0 or nil
        end
      end
    end
    return p + delta
  end
  return map, same
end

--- How many of `rows` (the lines next to a hunk, the nearest first) hold the text of `part` (the lines of the region
--- that were there, the nearest first), whatever the line breaks; nil when their text is another. (All: lines
--- without white space.) Blank lines at the far end of `part` count as far as they are there.
---@param rows string[]
---@param part string[]
---@return integer?
local function reach(rows, part)
  local text = table.concat(part)
  local i, pos = 1, 1
  while pos <= #text do
    local l = rows[i]
    if not l or text:sub(pos, pos + #l - 1) ~= l then
      return nil
    end
    pos, i = pos + #l, i + 1
  end
  local far = 0
  while far < #part and part[#part - far] == "" do
    far = far + 1
  end
  while far > 0 and rows[i] == "" do
    i, far = i + 1, far - 1
  end
  return i - 1
end

--- Find the place of deleted lines again by the lines they were between (`ctx`, see note()): the only place where
--- the one is above the other, with nothing but blank lines in between. `row`: about where to look.
---@param buf integer
---@param row integer
---@param ctx {up: string, ub: integer, down: string}
---@return integer?
local function find_point(buf, row, ctx)
  local lo = math.max(0, row - 2000)
  local bare = vim.tbl_map(squeeze, api.nvim_buf_get_lines(buf, lo, row + 2000, false))
  local found, n = nil, 0
  for i, l in ipairs(bare) do
    if l == ctx.up then
      local j = i + 1
      while bare[j] == "" do
        j = j + 1
      end
      if bare[j] == ctx.down then
        -- (as many blank lines above it as there were, if they are there)
        found, n = lo + i + math.min(ctx.ub, j - i - 1), n + 1
      end
    end
  end
  return n == 1 and found or nil
end

--- A rewrite replaced rows of a review (plan(): the marks of what it hit cover all the rewritten rows since). Find
--- its region and its hunks again:
---   * the region by its text (find());
---   * the hunks by where their lines are in the region now (rebase()), and by their own text (find());
---   * a region that is not the text it was: its lines before its first hunk are right above that hunk, those after
---     its last hunk right below it (reach(); else: as many rows as there were).
--- A hunk that is not found is given up (lose()).
---@param hd slop.diff.Handle
local function relocate(hd)
  local buf, loc = hd.buf, hd._locate
  hd._locate = nil
  local a, b ---@type integer?, integer?
  if hd._region and not hd._region_eof then
    a, b = mark_rows(buf, hd._region)
  end
  local was = hd._text and vim.tbl_map(squeeze, hd._text)
  -- the rows of the region, are they certain, and where it is by its looks if they are not
  local rs, re, sure, guess = a, b, a ~= nil, nil
  if loc and a then
    local s, e, exact
    if not loc.gone then
      s, e, exact = find(buf, a, b, loc, hd._text or {})
    end
    rs, re, sure = exact and s or nil, exact and e or nil, exact == true
    guess = (s and not exact) and { s, e } or nil
  end
  local todo = {} ---@type slop.diff.Hunk[]
  for _, h in ipairs(hd._hunks) do
    if h.locate and h.state == "pending" then
      todo[#todo + 1] = h
    end
  end
  local function put(h, s, e)
    set_rows(buf, h, s, e)
    h.locate = nil
    return false -- (done: not to do any more)
  end

  --- by the text of the region, which is at rows [rs, re) (if those rows still look like it)
  ---@param points boolean  also the deleted lines: they have no text of their own to be checked by, the rows of the
  ---                       region have to be certain
  local function by_region(points)
    if not (rs and was) or #was == 0 or #todo == 0 then
      return
    end
    local cur = vim.tbl_map(squeeze, api.nvim_buf_get_lines(buf, rs, re, false))
    local map, same = rebase(was, cur)
    if same * 2 < #cur and not in_place(was, cur) then
      return
    end
    todo = vim.tbl_filter(function(h)
      local pad = h.pad
      if not pad or pad[1] < 0 or pad[2] < 0 or pad[1] + pad[2] > #was then
        return true
      elseif pad[1] + pad[2] == #was then
        local s = points and map(pad[1], true) -- no rows: a point
        return not s or put(h, rs + s, rs + s)
      end
      local s, e = map(pad[1], false), map(#was - pad[2], true)
      if not (s and e and e > s) then
        return true
      end
      local old, new = vim.list_slice(was, pad[1] + 1, #was - pad[2]), vim.list_slice(cur, s + 1, e)
      if table.concat(old) == table.concat(new) then
        return put(h, rs + s, rs + e)
      elseif same_line(old[1], new[1]) and same_line(old[#old], new[#new]) and alike(old, new) then
        h.locate.guess = { rs + s, rs + e } -- (unless its own text is somewhere else)
      end
      return true
    end, todo)
  end

  if sure then
    by_region(true)
  end
  todo = vim.tbl_filter(function(h)
    local hs, he = mark_rows(buf, h.mark)
    local s, e, exact
    if h.locate.gone then
      s = (h.ctx and h.locate.row) and find_point(buf, h.locate.row, h.ctx) or nil
      e, exact = s, true
    elseif hs then
      s, e, exact = find(buf, hs, he, h.locate, h.text or h.new_lines)
    end
    local g = h.locate.guess
    if s and (exact or not g) then
      return put(h, s, e)
    end
    return not g or put(h, g[1], g[2])
  end, todo)
  if loc and a and not sure then
    -- the pending hunks that are known: the first and the last
    local first, last, fs, le
    for _, h in ipairs(hd._hunks) do
      local pad = h.pad
      if h.state == "pending" and h.mark and not h.eof and not h.locate and pad and pad[1] >= 0 and pad[2] >= 0 then
        local hs, he = mark_rows(buf, h.mark)
        if hs and (not fs or hs < fs) then
          first, fs = h, hs
        end
        if hs and (not le or he > le) then
          last, le = h, he
        end
      end
    end
    was = was or (loc.gone and {} or nil)
    if first and was then
      local head, tail = {}, vim.list_slice(was, #was - last.pad[2] + 1)
      for i = first.pad[1], 1, -1 do
        head[#head + 1] = was[i]:reverse()
      end
      local above, n = {}, 2 * #head + 20
      for _, l in ipairs(api.nvim_buf_get_lines(buf, math.max(a, fs - n), fs, false)) do
        table.insert(above, 1, squeeze(l):reverse())
      end
      n = 2 * #tail + 20
      local up = reach(above, head)
      local down = reach(vim.tbl_map(squeeze, api.nvim_buf_get_lines(buf, le, math.min(b, le + n), false)), tail)
      if up and down then
        rs, re, sure = fs - up, le + down, true
      elseif not guess then
        -- (as many rows as there were: not to be relied on, see Handle:range())
        rs, re, hd._vague = fs - (up or #head), le + (down or #tail), true
      end
    end
    if not rs and guess then
      rs, re = guess[1], guess[2]
    end
    if rs and not loc.gone then
      rs = math.max(a, math.min(rs, b)) -- (it is among the rewritten rows)
      re = math.max(rs, math.min(re, b))
    end
    if rs then
      by_region(sure)
    end
  end
  local seq = {} ---@type table<slop.diff.Hunk, integer>
  for _, h in ipairs(hd._hunks) do
    seq[h] = h.locate and h.locate.seq or nil
  end
  for _, h in ipairs(todo) do
    local g = h.locate.guess
    h.locate = nil
    if g then
      set_rows(buf, h, g[1], g[2])
    else
      lose(hd, h, seq[h])
    end
  end
  -- hunks follow each other as they did: one that was found among the rows of another was not found
  local prev, pe ---@type slop.diff.Hunk?, integer?
  for _, h in ipairs(hd._hunks) do
    if h.state == "pending" and h.mark then
      local hs, he = mark_rows(buf, h.mark, h.eof)
      if prev and hs and hs < pe then
        for _, x in ipairs({ prev, h }) do
          if seq[x] and x.state == "pending" then
            lose(hd, x, seq[x])
          end
        end
      end
      if hs and h.state == "pending" then
        prev, pe = h, he
      end
    end
  end
  if loc and a then
    if not rs then
      -- nobody knows where it is: what is left of it for the keys is the rows of its hunks
      hd._vague = true
      for _, h in ipairs(hd._hunks) do
        if h.state == "pending" and h.mark then
          local hs, he = mark_rows(buf, h.mark, h.eof)
          rs, re = math.min(rs or hs, hs), math.max(re or he, he)
        end
      end
    elseif sure or guess then
      hd._vague = nil
    end
    if rs then
      pcall(api.nvim_buf_set_extmark, buf, ns_track(), rs, 0, region_opts(hd._region, re))
    end
  end
end

--- The rows of a review's hunks (by index; 0: its region) as its marks give them; 3rd: the hunk is given up, by the
--- change with that undo number (the region: its rows are a guess).
---@param hd slop.diff.Handle
---@return table<integer, {[1]: integer, [2]: integer, [3]: integer?}>
local function rows_of(hd)
  local out = {}
  for _, h in ipairs(hd._hunks) do
    if h.mark then
      local s, e = mark_rows(hd.buf, h.mark, h.eof)
      out[h.index] = s and { s, e, h.state == "accepted" and h.lost or nil } or nil
    end
  end
  if hd._region then
    local s, e = mark_rows(hd.buf, hd._region, hd._region_eof)
    out[0] = s and { s, e, hd._vague } or nil
  end
  return out
end

--- Undo and redo give every row back to the line it held, but only undo puts displaced marks back, and neither
--- knows what the repair made of them. So the rows of each review are remembered per undo state (remember()), and
--- a state reached by undo or redo gets the rows it had. Returns whether the buffer is in such a state.
---@param buf integer
---@param st slop.diff.BufState
---@return boolean back
local function recall(buf, st)
  local ut = undotree(buf)
  local back = ut.seq_cur ~= ut.seq_last or (ut.seq_last == st.seq_last and ut.seq_cur ~= st.seq_cur)
  st.seq_last, st.seq_cur = ut.seq_last, ut.seq_cur
  local lc = back and api.nvim_buf_line_count(buf) or 0
  for _, hd in ipairs(back and by_buf[buf] or {}) do
    local seen = not hd._done and hd._seen[ut.seq_cur]
    for index, r in pairs(seen or {}) do
      local h = hd._hunks[index]
      if index == 0 then
        place_region(hd, r[1], r[2])
        hd._locate, hd._vague = nil, r[3]
      elseif h.mark then
        if h.eof or (r[1] == r[2] and r[1] >= lc) then
          hd:_place(h, r[1], r[2] - r[1])
        else
          set_rows(buf, h, r[1], r[2])
        end
        h.locate = nil
        if r[3] and h.state == "pending" then
          lose(hd, h, r[3]) -- (the change that rewrote it beyond tracking was redone)
        end
      end
      hd._stale = true
    end
  end
  return back
end

--- Remember the rows of the undo state the buffer is in (a new one: not after recall()).
---@param buf integer
---@param st slop.diff.BufState
---@param back boolean
local function remember(buf, st, back)
  for _, hd in ipairs(by_buf[buf] or {}) do
    if not hd._done then
      if not back then
        if not hd._seen[st.seq_cur] then
          hd._seen_n = hd._seen_n + 1
          if hd._seen_n > M._states then
            -- the older half goes (undo that far back has what the marks say)
            local seqs, keep = vim.tbl_keys(hd._seen), math.floor(M._states / 2)
            table.sort(seqs)
            for i = 1, #seqs - keep do
              hd._seen[seqs[i]] = nil
            end
            hd._seen_n = keep + 1
          end
        end
        hd._seen[st.seq_cur] = rows_of(hd)
      end
    end
  end
end

--- The lines a place between rows is between (without white space; blank lines are no lines to know a place by:
--- `ub` of them are right above it). nil at the ends of the buffer.
---@param buf integer
---@param row integer
---@return {up: string, ub: integer, down: string}?
local function around(buf, row)
  local above = api.nvim_buf_get_lines(buf, math.max(0, row - 50), row, false)
  local below = api.nvim_buf_get_lines(buf, row, row + 50, false)
  local i, j = #above, 1
  while above[i] and not above[i]:find("%S") do
    i = i - 1
  end
  while below[j] and not below[j]:find("%S") do
    j = j + 1
  end
  if above[i] and below[j] then
    return { up = squeeze(above[i]), ub = #above - i, down = squeeze(below[j]) }
  end
end

--- Note what the hunks and the regions of `buf` hold now, and how far each hunk is from the ends of its region:
--- what they are found by after a rewrite of their rows (find()).
---@param buf integer
local function note(buf)
  for _, hd in ipairs(by_buf[buf] or {}) do
    local rs, re
    -- (a region nobody knows the rows of has no text: what is at its guessed rows is not to be found again as it)
    if not hd._done and hd._region and not hd._region_eof and not hd._vague then
      rs, re = mark_rows(buf, hd._region)
    end
    hd._text = (rs and re - rs <= 5000) and api.nvim_buf_get_lines(buf, rs, re, false) or nil
    for _, h in ipairs(not hd._done and hd._hunks or {}) do
      if h.state == "pending" and h.mark and not h.eof then
        local s, e = mark_rows(buf, h.mark)
        h.text = (s and h.paired and e - s <= 5000) and api.nvim_buf_get_lines(buf, s, e, false) or nil
        h.pad = (s and rs) and { s - rs, re - e } or nil -- (negative: outside the region)
        h.ctx = (s and e == s) and around(buf, s) or nil
      end
    end
  end
end

--- Bring the hunks of `buf` up to date before they are used: repaired rows, the rows of an undo state, hunks found
--- again after a rewrite or given up. (Only states and marks change; flush() redraws and reports.)
---@param buf integer
local function settle(buf)
  local st = buf_state[buf]
  if not st then
    return
  end
  sync(buf)
  local back
  if st.touched then
    st.touched = nil
    back = recall(buf, st)
  end
  local moved = back
  for _, hd in ipairs(by_buf[buf] or {}) do
    local rewritten = hd._locate ~= nil
    for _, h in ipairs(hd._hunks) do
      rewritten = rewritten or (h.locate ~= nil and h.state == "pending")
    end
    if rewritten and not hd._done then
      relocate(hd)
      moved = true
    end
  end
  if moved then
    st.prev = nil -- (the rows it holds are those before the marks were put elsewhere)
  end
  if back ~= nil then
    remember(buf, st, back)
  end
  if st.dirty then
    st.dirty = nil
    note(buf)
  end
end

--- After a burst of changes (scheduled): redraw the reviews whose hunks were repaired, close those with no pending
--- hunk left, and say which hunks were given up.
---@param buf integer
local function flush(buf)
  if util.buf_valid(buf) then
    settle(buf)
    for _, hd in ipairs(M.list(buf)) do
      if hd._stale and not hd._done then
        hd:_maybe_finish()
      end
    end
  end
  local n = lost[buf]
  lost[buf] = nil
  if n then
    local kept = n == 1 and "1 review hunk: it is kept as it is" or (n .. " review hunks: they are kept as they are")
    -- undo brings a given-up hunk back only into a review that is still open
    local hint = #M.list(buf) > 0 and "undo that change to review again" or "no hunk was left, the review is closed"
    local msg = ("another change rewrote the lines of %s now (%s)"):format(kept, hint)
    notify(msg, vim.log.levels.WARN)
  end
end

--- Pending hunks and review regions of `buf` as they are before the change on_bytes reports: where it is noted
--- that they are, else where their marks are.
---@param buf integer
---@param st slop.diff.BufState
---@return slop.diff.Tracked[]
local function tracked(buf, st)
  local out = {}
  local function add(hd, h, id)
    local f = st.fix[h or hd]
    local sr, sc, er, ec
    if not f then
      sr, sc, er, ec = mark_pos(buf, id)
    elseif not f.lost then
      sr, sc, er, ec = f.s, f.sc or 0, f.er or f.e, f.ec or 0
    end
    if sr then
      local _, e = span(sr, sc, er, ec)
      out[#out + 1] = { hd = hd, h = h, s = sr, e = e, sc = sc, er = er, ec = ec, f = f }
    end
  end
  for _, hd in ipairs(by_buf[buf] or {}) do
    if not hd._done then
      for _, h in ipairs(hd._hunks) do
        if h.state == "pending" and h.mark and not h.eof then
          add(hd, h, h.mark)
        end
      end
      if hd._region and not hd._region_eof then
        add(hd, nil, hd._region)
      end
    end
  end
  return out
end

--- One change of the buffer (nvim_buf_attach on_bytes): the text from r0:c0 over dr1 rows / dc1 columns (b1 bytes)
--- became text over dr2 rows / dc2 columns (b2 bytes).
local function changed(buf, st, r0, c0, dr1, dc1, b1, dr2, dc2, b2)
  st.dirty = true -- (the text the hunks are known by is read again: note())
  if dr1 == 0 and dr2 == 0 then
    return -- inside one line: no row moves
  end
  st.touched = true
  -- Two changes are the halves of one (a :move, a filter, a Vp) only when one command made them: in the same
  -- burst, with the same undo number (an undo and the redo after it, or dd and then P, are not one change). A
  -- review's own change is never half of something: rows it restores where the user just deleted rows are not a
  -- replacement of those.
  local own = editing[buf]
  local nr = buf == api.nvim_get_current_buf() and vim.fn.changenr() or -1
  local prev = st.prev
  st.prev = nil
  if own or (prev and (prev.epoch ~= st.epoch or prev.nr ~= nr)) then
    prev = nil
  end
  -- Is this change being undone? change_seq() knows, at a price. The changes of one undo block, those of its undo
  -- and those of its redo each come with one changenr(): while that number stays, the answer does. One case looks
  -- the same and is not, the block just made being undone: its undo starts with the reverse of the change before.
  local ev = { r0, c0, dr1, dc1, b1, dr2, dc2, b2, nr = nr }
  local last = st.last
  st.last = ev
  if nr >= 0 and last and last.nr == nr and last.undo ~= nil and (last.undo or not reverses(last, ev)) then
    ev.undo = last.undo
  end
  local seq
  local function change()
    seq = seq or change_seq(buf)
    return seq
  end
  local function undone()
    if ev.undo == nil then
      ev.undo = change() == 0
    end
    return ev.undo
  end
  local all = tracked(buf, st)
  local sp = {
    r0 = r0,
    c0 = c0,
    r1 = r0 + dr1,
    c1 = dr1 == 0 and c0 + dc1 or dc1,
    r2 = r0 + dr2,
    c2 = dr2 == 0 and c0 + dc2 or dc2,
  }
  for _, t in ipairs(all) do
    plan(st, t, sp, undone, change)
  end
  local old, new = dr1 > 0 or dc1 > 0, dr2 > 0 or dc2 > 0
  local whole_rows = not (old and new) and c0 == 0 and dc1 == 0 and dc2 == 0
  if whole_rows and old then
    -- whole rows deleted: alone the marks follow, but it may be half of a replacement or of a move
    local b = r0 + dr1
    if prev and prev.ins and prev.row == b then
      -- a filter (:%!fmt) puts its output below the rows it then deletes. Rows below the output are counted as
      -- before it was inserted.
      local n = prev.n
      local filter = { r0 = r0, c0 = 0, r1 = b, c1 = 0, r2 = r0 + n, c2 = 0 }
      for _, t in ipairs(all) do
        local s, e = t.s >= b + n and t.s - n or t.s, t.e >= b + n and t.e - n or t.e
        plan(st, { hd = t.hd, h = t.h, s = s, e = e, f = t.f }, filter, undone, change)
      end
    end
    if not own then
      -- (also after a filter's insertion: these rows may turn out to be moved, which then counts)
      local items = {}
      for _, t in ipairs(all) do
        if t.s <= b and t.e >= r0 then
          items[#items + 1] = t
        end
      end
      st.prev = { epoch = st.epoch, nr = nr, r0 = r0, n = dr1, bytes = b1, items = items }
    end
  elseif whole_rows and prev and not prev.ins then
    local a, b, n = prev.r0, prev.r0 + prev.n, prev.n
    if a == r0 then
      -- rows put where rows were just deleted (Vp): a replacement of those
      local put = { r0 = a, c0 = 0, r1 = b, c1 = 0, r2 = a + dr2, c2 = 0 }
      for _, t in ipairs(prev.items) do
        plan(st, t, put, undone, change)
      end
    elseif n == dr2 and prev.bytes == b2 and not undone() then
      -- the same rows somewhere else (:move; the marks inside them travelled along): rows moved within a hunk are
      -- still its rows, rows moved out of it are not. (Not for a change being undone, see plan(): as many rows
      -- with as many bytes are not always the same rows.)
      local function cut(x)
        return x <= a and x or (x <= b and a or x - n)
      end
      for _, t in ipairs(prev.items) do
        local s, e = cut(t.s), cut(t.e)
        if t.e == t.s then
          s = r0 < s and s + n or s
          e = s
        elseif t.s <= a and b <= t.e and r0 >= s and r0 <= e then
          e = e + n
        else
          s, e = r0 <= s and s + n or s, r0 < e and e + n or e
        end
        st.fix[t.h or t.hd] = { hd = t.hd, h = t.h, s = s, e = math.max(s, e), locate = t.f and t.f.locate }
      end
    end
  elseif whole_rows and not own then
    st.prev = { epoch = st.epoch, nr = nr, ins = true, row = r0, n = dr2 }
  end
  if not st.waiting then
    st.waiting = true
    vim.schedule(function()
      st.waiting = false
      st.epoch = st.epoch + 1
      st.prev = nil
      flush(buf)
    end)
  end
end

--- The buffer was read again from its file (:checktime with 'autoread', "Load" at the W11/W12 prompt): the marks
--- still say the rows of the old text. There is nothing to restore: the reviews end, the new text is not touched.
local function reloaded(buf)
  local list = M.list(buf)
  if #list == 0 then
    return
  end
  for _, hd in ipairs(list) do
    hd._active = false
    forget(hd) -- (what the reload's own changes made of the marks does not matter any more)
  end
  vim.schedule(function()
    for _, hd in ipairs(list) do
      hd:_finish("rejected")
    end
    notify("the buffer was reloaded from its file: its review is closed, the text is as loaded", vim.log.levels.WARN)
  end)
end

--- Watch the changes of a reviewed buffer (once: the callbacks serve whatever reviews it has, and go when a change
--- finds none).
local function attach(buf)
  if attached[buf] then
    return
  end
  local warned = false
  attached[buf] = api.nvim_buf_attach(buf, false, {
    on_bytes = function(_, _, _, r0, c0, _, dr1, dc1, b1, dr2, dc2, b2)
      local st = buf_state[buf]
      if not st then
        attached[buf] = nil
        return true -- detach
      end
      local ok, err = pcall(changed, buf, st, r0, c0, dr1, dc1, b1, dr2, dc2, b2)
      if not ok and not warned then
        warned = true -- (once: this runs on every change)
        vim.schedule(function()
          require("slop.core.log").error("diff: tracking a change failed: %s", err)
        end)
      end
    end,
    on_reload = function()
      reloaded(buf)
    end,
    on_detach = function()
      attached[buf] = nil
    end,
  }) or nil
end

-- Handle --------------------------------------------------------------------------------------------

---@class slop.diff.Handle
---@field id integer
---@field buf integer
---@field opts slop.diff.Opts
---@field private _hunks slop.diff.Hunk[]
---@field private _active boolean
---@field private _seq integer?          undo seq of our latest change
---@field private _seq_base integer?     undo seq right after the initial apply
---@field private _row0 integer          first row of the replaced range (as the buffer was before the preview)
---@field private _old_count integer     rows of the replaced range
---@field private _rejects integer       counts the rejects (which one was last)
---@field private _region integer?       tracking mark of the whole preview
---@field private _region_eof boolean?   an empty preview at the end of the buffer (the region is a point)
---@field private _decor table<integer, integer[]>
---@field private _stale boolean?        hunks were repaired or given up: redraw (flush())
---@field private _locate table?         its region was rewritten: it is to be found among those rows (relocate())
---@field private _text string[]?        the lines of its region as last seen in the buffer
---@field private _vague boolean?        nobody knows where its region is since a rewrite (range())
---@field private _seen table<integer, table>  the rows of its hunks per undo state (remember())
---@field private _seen_n integer
---@field private _done boolean
local Handle = {}
Handle.__index = Handle

---@return slop.diff.Hunk[]
function Handle:hunks()
  if self._active then
    settle(self.buf) -- (a hunk rewritten since may have been given up)
  end
  return self._hunks
end

---@return boolean
function Handle:is_active()
  return self._active
end

--- Current rows of the whole preview (end-exclusive). nil when closed, and when a rewrite of its lines left no way
--- to tell where it is (its hunks are still known: `hunk_at()`).
---@return {[1]: integer, [2]: integer}?
function Handle:range()
  local r = self:_range()
  return not self._vague and r or nil
end

--- The rows the review is taken to have (see range()): a guess after some rewrites.
---@return {[1]: integer, [2]: integer}?
function Handle:_range()
  if not self._region or not util.buf_valid(self.buf) then
    return nil
  end
  settle(self.buf)
  local s, e = mark_rows(self.buf, self._region, self._region_eof)
  if not s then
    return nil
  end
  return { s, e }
end

---@param h slop.diff.Hunk
---@return integer? s, integer? e
function Handle:_rows(h)
  if not h.mark then
    return nil
  end
  sync(self.buf)
  return mark_rows(self.buf, h.mark, h.eof)
end

--- The pending hunk at buffer row `row` (0-based), if any.
---@param row integer
---@return slop.diff.Hunk?
function Handle:hunk_at(row)
  settle(self.buf)
  for _, h in ipairs(self._hunks) do
    if h.state == "pending" then
      local s, e = self:_rows(h)
      if s then
        if (e > s and row >= s and row < e) or (e == s and (row == s or (h.eof and row == s - 1))) then
          return h
        end
      end
    end
  end
end

--- Nearest pending hunk to `row`.
---@param row integer
---@return slop.diff.Hunk?
function Handle:_nearest(row)
  local best, dist
  for _, h in ipairs(self._hunks) do
    if h.state == "pending" then
      local s, e = self:_rows(h)
      if s then
        local d = row < s and s - row or (row >= math.max(e, s + 1) and row - math.max(e, s + 1) + 1 or 0)
        if not dist or d < dist then
          best, dist = h, d
        end
      end
    end
  end
  return best
end

--- Is `row` a row of the preview? An empty preview (everything deleted) is the row its removed lines are drawn at:
--- the row below them, at the end of the buffer the last row.
---@return boolean
function Handle:_contains(row)
  local r = self:_range()
  if not r then
    return false
  elseif r[2] > r[1] then
    return row >= r[1] and row < r[2]
  end
  return row == (self._region_eof and r[1] - 1 or r[1])
end

--- Run a buffer edit, joining it with our previous change when that is still the newest undo state. An error of
--- `fn` is raised again after the undo block is closed.
function Handle:_edit(fn)
  local buf = self.buf
  local before, ok, err
  api.nvim_buf_call(buf, function()
    local joined = false
    local ut = vim.fn.undotree()
    before = ut.seq_last
    if self._seq and ut.seq_last == self._seq and ut.seq_cur == self._seq then
      joined = pcall(vim.cmd.undojoin)
    end
    if not joined then
      -- start a fresh undo block: changes to non-current buffers are not synced by the main loop
      vim.cmd("let &g:undolevels = &g:undolevels")
    end
    editing[buf] = true
    ok, err = pcall(fn)
    editing[buf] = nil
    vim.cmd("let &g:undolevels = &g:undolevels")
  end)
  local last = undotree(buf).seq_last
  if last ~= before then
    self._seq = last -- (unchanged: joined, nothing was changed, or no undo information)
  end
  if not ok then
    error(err, 0)
  end
end

function Handle:_cursor_row()
  if api.nvim_get_current_buf() ~= self.buf then
    return nil
  end
  return api.nvim_win_get_cursor(0)[1] - 1
end

---@param index? integer
---@return slop.diff.Hunk?
function Handle:_target(index)
  if index then
    local h = self._hunks[index]
    return h and h.state == "pending" and h or nil
  end
  local row = self:_cursor_row()
  if not row then
    return nil
  end
  return self:hunk_at(row) or self:_nearest(row)
end

function Handle:_clear_decor(h)
  for _, id in ipairs(self._decor[h.index] or {}) do
    pcall(api.nvim_buf_del_extmark, self.buf, ns_decor(), id)
  end
  self._decor[h.index] = nil
end

function Handle:_pending_count()
  local n = 0
  for _, h in ipairs(self._hunks) do
    if h.state == "pending" then
      n = n + 1
    end
  end
  return n
end

local function keys_of(opts)
  if opts.keymaps == false then
    return {} -- no review keys at all
  end
  local km = vim.tbl_extend("force", M.default_keymaps, opts.keymaps or {})
  if not opts.on_refine then
    km.refine = false
  end
  return km
end

--- (Re)place the tracking mark of a hunk: `count` rows of it are in the buffer, from `row` on.
---@param h slop.diff.Hunk
---@param row integer
---@param count integer
function Handle:_place(h, row, count)
  local buf, track = self.buf, ns_track()
  if h.mark then
    pcall(api.nvim_buf_del_extmark, buf, track, h.mark)
  end
  local lc = api.nvim_buf_line_count(buf)
  h.paired, h.eof, h.locate = false, nil, nil
  if count > 0 then
    h.paired = true
    h.mark = api.nvim_buf_set_extmark(buf, track, row, 0, {
      end_row = row + count,
      end_col = 0,
      right_gravity = true, -- a line opened right above the hunk is not part of it
      end_right_gravity = false,
      strict = false,
    })
  elseif row >= lc then
    h.eof = true
    -- right gravity: text inserted at the very end later (another hunk's revert, typing on an empty last
    -- line) must stay above the deleted EOF lines
    h.mark = api.nvim_buf_set_extmark(buf, track, lc - 1, #get_line(buf, lc - 1), { right_gravity = true })
  else
    h.mark = api.nvim_buf_set_extmark(buf, track, row, 0, { right_gravity = false })
  end
end

--- (Re)place every tracking mark. The buffer holds the preview as show() / _revive() wrote it: the new lines of
--- each hunk, the old lines of the rejected ones.
function Handle:_track()
  local buf, track = self.buf, ns_track()
  forget(self)
  local s, len = self._row0, self._old_count
  local delta = 0
  for _, h in ipairs(self._hunks) do
    local count = h.state == "rejected" and h.old_count or h.new_count
    self:_place(h, s + h.old_start + delta, count)
    h.text, h.pad, h.ctx = nil, nil, nil
    delta = delta + count - h.old_count
  end
  len = len + delta
  self._seen, self._seen_n, self._locate, self._text, self._vague = {}, 0, nil, nil, nil
  if self._region then
    pcall(api.nvim_buf_del_extmark, buf, track, self._region)
    self._region = nil
  end
  place_region(self, s, s + len)
end

--- A review inside a closed fold would not be seen: open the folds over its pending hunks.
---@param win? integer  in this window only (default: in every window showing the buffer)
function Handle:_unfold(win)
  local buf = self.buf
  for _, w in ipairs(win and { win } or api.nvim_list_wins()) do
    if api.nvim_win_is_valid(w) and api.nvim_win_get_buf(w) == buf and vim.wo[w].foldenable then
      api.nvim_win_call(w, function()
        local lc = api.nvim_buf_line_count(buf)
        for _, h in ipairs(self._hunks) do
          local s, e = nil, nil
          if h.state == "pending" then
            s, e = self:_rows(h)
          end
          if s then
            local first = math.min(s, lc - 1) + 1
            pcall(vim.cmd, ("silent! %d,%dfoldopen!"):format(first, math.max(first, math.min(e, lc))))
          end
        end
      end)
    end
  end
end

--- Put the cursor of the current window on a row of its buffer, where it can be seen (folds, the removed lines
--- above buffer line 1).
---@param row integer
local function go(row)
  local buf = api.nvim_get_current_buf()
  api.nvim_win_set_cursor(0, { math.min(row, api.nvim_buf_line_count(buf) - 1) + 1, 0 })
  vim.cmd("normal! zv")
  if row == 0 then
    show_top(buf, api.nvim_get_current_win())
  end
end

function Handle:_render()
  if not self._active or not util.buf_valid(self.buf) then
    return
  end
  self._stale = nil
  local buf = self.buf
  local ts = vim.bo[buf].tabstop
  local width = width_for(buf)
  local km = keys_of(self.opts)
  local total = #self._hunks
  local first = true
  for _, h in ipairs(self._hunks) do
    self:_clear_decor(h)
    if h.state == "pending" then
      local ids = {}
      local s, e = self:_rows(h)
      if s then
        local lc = api.nvim_buf_line_count(buf)
        local vl = {}
        if first then
          if self.opts.title and self.opts.title ~= "" then
            vl[#vl + 1] = { { self.opts.title, "SlopDiffTitle" } }
          end
          if self.opts.conflict then
            vl[#vl + 1] = {
              { "⚠ the region changed while the request was running: review carefully", "SlopDiffWarn" },
            }
          end
        end
        for _, l in ipairs(h.display_lines or h.old_lines) do
          local text = expand_tabs(l, ts)
          local pad = math.max(0, width - api.nvim_strwidth(text))
          vl[#vl + 1] = { { text .. (" "):rep(pad), "SlopDiffDelete" } }
        end
        local hint
        if self.opts.hints ~= false then
          local parts = { ("hunk %d/%d"):format(h.index, total) }
          if km.accept then
            parts[#parts + 1] = km.accept .. " accept"
          end
          if km.reject then
            parts[#parts + 1] = km.reject .. " reject"
          end
          if km.accept_all and km.reject_all then
            parts[#parts + 1] = km.accept_all .. "/" .. km.reject_all .. " all"
          end
          if km.refine then
            parts[#parts + 1] = km.refine .. " refine"
          end
          hint = "  " .. table.concat(parts, " · ")
        end
        if e > s then
          ids[#ids + 1] = api.nvim_buf_set_extmark(buf, ns_decor(), s, 0, {
            end_row = e - 1,
            line_hl_group = "SlopDiffAdd",
            priority = 200,
          })
          if hint then
            ids[#ids + 1] = api.nvim_buf_set_extmark(buf, ns_decor(), s, 0, {
              virt_text = { { hint, "SlopDiffHint" } },
              virt_text_pos = "eol",
              priority = 200,
            })
          end
          if #vl > 0 then
            ids[#ids + 1] = api.nvim_buf_set_extmark(buf, ns_decor(), s, 0, {
              virt_lines = vl,
              virt_lines_above = true,
            })
          end
        else
          if hint then
            vl[#vl + 1] = { { hint, "SlopDiffHint" } }
          end
          if #vl > 0 then
            local row, above = s, true
            if h.eof or s >= lc then
              row, above = lc - 1, false
            end
            ids[#ids + 1] = api.nvim_buf_set_extmark(buf, ns_decor(), row, 0, {
              virt_lines = vl,
              virt_lines_above = above,
            })
          end
        end
      end
      self._decor[h.index] = ids
      first = false
    end
  end
  for _, win in ipairs(api.nvim_list_wins()) do
    if api.nvim_win_get_buf(win) == buf then
      show_top(buf, win)
    end
  end
end

function Handle:_result()
  local acc, rej = 0, 0
  for _, h in ipairs(self._hunks) do
    if h.state == "accepted" then
      acc = acc + 1
    elseif h.state == "rejected" then
      rej = rej + 1
    end
  end
  if rej == 0 then
    return "accepted"
  elseif acc == 0 then
    return "rejected"
  end
  return "partial"
end

--- Tear down marks/maps and fire on_done once.
---@param result? string
function Handle:_finish(result)
  if self._done then
    return
  end
  self._done = true
  self._active = false
  forget(self)
  if util.buf_valid(self.buf) then
    for _, h in ipairs(self._hunks) do
      self:_clear_decor(h)
      if h.mark then
        pcall(api.nvim_buf_del_extmark, self.buf, ns_track(), h.mark)
      end
    end
    if self._region then
      pcall(api.nvim_buf_del_extmark, self.buf, ns_track(), self._region)
    end
  end
  M._unregister(self)
  if self.opts.on_done then
    local ok, err = pcall(self.opts.on_done, result or self:_result(), self)
    if not ok then
      require("slop.core.log").error("diff on_done: %s", err)
    end
  end
end

function Handle:_maybe_finish()
  if self:_pending_count() == 0 then
    self:_finish()
  else
    self:_render()
  end
end

--- Accept a hunk (default: the hunk under / nearest to the cursor). Returns false when there is none.
---@param index? integer
---@return boolean
function Handle:accept(index)
  if not self._active then
    return false
  end
  settle(self.buf)
  local h = self:_target(index)
  if not h then
    return false
  end
  h.state = "accepted"
  self:_clear_decor(h)
  self:_maybe_finish()
  return true
end

-- Replacing rows also touches the newline on one side. Two adjacent reviews
-- can therefore share an extmark position (especially two deletions at EOF).
-- Keep the positions of *other* reviews across our edits. Their text belongs
-- outside the replacement even when Neovim moves both marks to its last byte.
-- Recompute document order on show; keep only numbers on live hunks.
local function preserve_neighbors(self, s, e, reverting)
  local buf = self.buf
  local pins, positions = {}, {}
  local before = api.nvim_buf_line_count(buf)
  sync(buf)
  for _, hd in ipairs(by_buf[buf] or {}) do
    if hd ~= self and hd._active then
      for _, h in ipairs(hd._hunks) do
        if h.state == "pending" and h.mark then
          local a, b = mark_rows(buf, h.mark, h.eof)
          if a then
            local pin = { hd = hd, h = h, a = a, b = b }
            pins[#pins + 1] = pin
            positions[#positions + 1] = pin
          end
        end
      end
      if hd._region and not hd._vague then
        local a, b = mark_rows(buf, hd._region, hd._region_eof)
        if a then
          pins[#pins + 1] = { hd = hd, a = a, b = b }
        end
      end
    end
  end
  if not reverting then
    table.sort(positions, function(x, y)
      if x.a ~= y.a then
        return x.a < y.a
      end
      return (x.h.rank or 0) < (y.h.rank or 0)
    end)
    local offset = 0
    for i, p in ipairs(positions) do
      if p.a < e then
        offset = i
        p.h.rank = i
      else
        p.h.rank = i + #self._hunks
      end
    end
    for i, h in ipairs(self._hunks) do
      h.rank = offset + i
    end
  end
  return function()
    if #pins == 0 then
      return
    end
    sync(buf)
    local lc = api.nvim_buf_line_count(buf)
    local delta = lc - before
    for _, p in ipairs(pins) do
      local a, b, hd, h = p.a, p.b, p.hd, p.h
      local below = a >= e
      if a == b and a == s and s == e and reverting then
        below = ((h or hd._hunks[1]).rank or 0) > (reverting.rank or 0)
      end
      if below then
        a, b = a + delta, b + delta
      elseif a <= s and b >= e and b > s then
        b = b + delta
      elseif b > s then
        -- A real overlap is handled by the takeover plan, not an adjacency.
        a = nil
      end
      if a and a >= 0 and b >= a and b <= lc and not hd._done then
        local eof = a == b and a == lc
        if h then
          if (h.eof or false) ~= eof then
            hd:_place(h, a, b - a)
          elseif not eof then
            set_rows(buf, h, a, b)
          end
        else
          place_region(hd, a, b)
        end
      end
    end
  end
end

---@param h slop.diff.Hunk
function Handle:_revert(h)
  local s, e = self:_rows(h)
  if h.state ~= "pending" then
    return -- (given up while its rows were brought up to date)
  end
  if s then
    local r = self:_range()
    -- hunks emptied at the same point (the user deleted the lines of several hunks at once): the restored rows go
    -- above the hunks that come after this one and below those before it, whatever the gravity of their marks
    local twins = {}
    for _, o in ipairs(e == s and self._hunks or {}) do
      if o ~= h and o.state == "pending" and o.mark and not o.eof then
        local os, oe = self:_rows(o)
        if os == s and oe == s then
          twins[#twins + 1] = o
        end
      end
    end
    local restore = preserve_neighbors(self, s, e, h)
    replace_rows(self.buf, s, e, h.old_lines)
    restore()
    for _, o in ipairs(twins) do
      local row = o.index > h.index and s + #h.old_lines or s
      set_rows(self.buf, o, row, row)
    end
    if r and not self._region_eof and s >= r[1] and e <= r[2] then
      -- the restored lines are the review's, also at its edges, where its marks take them for someone else's
      -- (a line the user opens above the review is not part of it): it starts where it did, and ends as many rows
      -- later as were added
      sync(self.buf)
      pcall(
        api.nvim_buf_set_extmark,
        self.buf,
        ns_track(),
        r[1],
        0,
        region_opts(self._region, r[2] + #h.old_lines - (e - s))
      )
    end
  end
  h.state = "rejected"
  self:_clear_decor(h)
end

--- Reject a hunk (restore its old lines). Returns false when there is none, and false with the reason when the
--- buffer could not be changed ('nomodifiable'): the hunk stays pending.
---@param index? integer
---@return boolean ok, string? err
function Handle:reject(index)
  if not self._active then
    return false
  end
  settle(self.buf)
  local h = self:_target(index)
  if not h then
    return false
  end
  if util.buf_valid(self.buf) then
    local ok, err = pcall(self._edit, self, function()
      self:_revert(h)
    end)
    if not ok then
      return false, reason(err)
    end
    h.seq = self._seq -- undo/redo of this change is followed (_sync_undo)
  else
    h.state = "rejected"
  end
  self._rejects = self._rejects + 1
  h.order = self._rejects
  self:_maybe_finish()
  return true
end

function Handle:accept_all()
  if not self._active then
    return
  end
  for _, h in ipairs(self._hunks) do
    if h.state == "pending" then
      h.state = "accepted"
    end
  end
  self:_finish()
end

--- Reject every pending hunk and close the review. False with the reason when the buffer could not be changed
--- ('nomodifiable'): the review stays open, with the hunks that are still pending.
---@return boolean ok, string? err
function Handle:reject_all()
  if not self._active then
    return true
  end
  local buf = self.buf
  if util.buf_valid(buf) then
    settle(buf)
    local any_accepted = false
    for _, h in ipairs(self._hunks) do
      any_accepted = any_accepted or h.state == "accepted"
    end
    local ut = undotree(buf)
    -- effective 'undolevels': with a (buffer-local) -1 `silent undo` silently does nothing
    local can_undo = api.nvim_buf_call(buf, function()
      return vim.o.undolevels
    end) >= 0
    local undone = false
    -- undo only while the newest undo state is still the initial apply (plus joined rejects): after a user edit a
    -- reject gets its own undo block, and undoing just that block would bring the rejected hunk back
    if
      not any_accepted
      and can_undo
      and self._seq
      and self._seq == self._seq_base
      and ut.seq_last == self._seq
      and ut.seq_cur == self._seq
    then
      self._active = false -- the TextChanged watcher must not treat our own undo as the user's
      local views = {}
      for _, win in ipairs(api.nvim_list_wins()) do
        if api.nvim_win_get_buf(win) == buf then
          views[win] = api.nvim_win_call(win, vim.fn.winsaveview)
        end
      end
      local range = self:_range()
      local restore = range and preserve_neighbors(self, range[1], range[2], self._hunks[1])
      local ok, err = pcall(api.nvim_buf_call, buf, function()
        vim.cmd("silent undo")
      end)
      if ok and restore then
        restore()
      end
      for win, view in pairs(views) do
        pcall(api.nvim_win_call, win, function()
          vim.fn.winrestview(view)
        end)
      end
      self._active = true
      if not ok then
        return false, reason(err)
      end
      undone = undotree(buf).seq_cur ~= ut.seq_cur -- (else nothing was undone: restore the hunks one by one)
    end
    if undone then
      for _, h in ipairs(self._hunks) do
        if h.state == "pending" then
          h.state = "rejected"
        end
      end
    else
      -- bottom-to-top so earlier rows stay valid
      local ok, err = pcall(self._edit, self, function()
        for i = #self._hunks, 1, -1 do
          local h = self._hunks[i]
          if h.state == "pending" then
            self:_revert(h)
          end
        end
      end)
      if not ok then
        self:_maybe_finish() -- (the hunks restored before the error are rejected)
        return false, reason(err)
      end
    end
  else
    for _, h in ipairs(self._hunks) do
      if h.state == "pending" then
        h.state = "rejected"
      end
    end
  end
  self:_finish()
  return true
end

--- `u` after rejecting hunks undoes the whole preview: the rejects were joined to its undo block. What that `u`
--- takes back is the hunk rejected last: write the preview again (a new undo block) with that hunk pending. False
--- when the change just undone is not exactly that block, or it holds no reject.
---@param ut table  undotree() of the buffer
---@return boolean
function Handle:_revive(ut)
  local base = self._seq_base
  if not base or self._seq ~= base or ut.seq_last ~= base then
    return false -- changes were made after the preview: this is not just our block
  end
  local head = false
  for _, e in ipairs(ut.entries or {}) do
    head = head or (e.seq == base and e.curhead ~= nil)
  end
  local last
  for _, h in ipairs(self._hunks) do
    if h.state == "rejected" and h.seq == base and (not last or (h.order or 0) > (last.order or 0)) then
      last = h
    end
  end
  if not (head and last) then
    return false
  end
  -- the buffer is as it was before show(): the hunks are where their old rows say
  local buf, s = self.buf, self._row0
  forget(self)
  self._seq = nil
  local ok = pcall(self._edit, self, function()
    for i = #self._hunks, 1, -1 do
      local h = self._hunks[i]
      if h.state ~= "rejected" or h == last then
        replace_rows(buf, s + h.old_start, s + h.old_start + h.old_count, h.new_lines)
      end
    end
  end)
  if not ok then
    return false -- ('nomodifiable' by now: the review closes as rejected, the buffer is the original text)
  end
  last.state, last.seq, last.order = "pending", nil, nil
  self._seq_base = self._seq
  for _, h in ipairs(self._hunks) do
    if h.state == "rejected" then
      h.seq = self._seq_base
    end
  end
  self:_track()
  buf_state[buf].touched, buf_state[buf].dirty = true, true
  settle(buf)
  self:_render()
  self:_unfold()
  if api.nvim_get_current_buf() == buf and api.nvim_get_mode().mode == "n" then
    local row = self:_rows(last)
    if row then
      go(row)
    end
  end
  return true
end

--- Follow undo/redo of the review's own changes (on TextChanged): undoing the preview brings the hunk rejected
--- last back (_revive), or closes the review as "rejected" without touching the buffer again; undoing a reject that
--- got its own undo block (the buffer changed in between) brings its hunk back for review, redoing it rejects the
--- hunk again. A hunk given up after a rewrite comes back when that rewrite is undone.
---@param ut table  undotree() of the buffer
function Handle:_sync_undo(ut)
  if self._seq_base and not applied(ut, self._seq_base) then
    if self:_revive(ut) then
      return
    end
    self._active = false -- user undid the preview: no further edits
    for _, h in ipairs(self._hunks) do
      if h.state == "pending" then
        h.state = "rejected"
      end
    end
    self:_finish("rejected")
    return
  end
  local changed_state = false
  for _, h in ipairs(self._hunks) do
    if h.seq and h.seq ~= self._seq_base then -- (a reject joined to the preview goes with it)
      local reverted = applied(ut, h.seq)
      if h.state == "rejected" and not reverted then
        h.state, changed_state = "pending", true
      elseif h.state ~= "rejected" and reverted then
        h.state, changed_state = "rejected", true
        self:_clear_decor(h)
      end
    elseif h.lost and h.state == "accepted" and not applied(ut, h.lost) then
      h.state, h.lost, changed_state = "pending", nil, true -- (its rows are those of that undo state again)
    end
  end
  if changed_state then
    self:_maybe_finish()
  end
end

--- Would rejecting hunk rows [hs, he) touch new text in rows [s, e)? An empty range is a point between rows.
local function overlaps(hs, he, s, e)
  if hs == he then
    return s < hs and hs < e -- a deletion: at an edge of the new rows its lines would come back next to them
  elseif s == e then
    return hs < s and s < he -- an insertion inside the hunk
  end
  return hs < e and s < he
end

--- Identify overlapping hunks while their marks still describe the original rows. Commit the takeover only
--- after the new edit succeeds; on failure the user can still reject the old proposal.
---@param s integer
---@param e integer
---@return fun()?
function Handle:_plan_supersede(s, e)
  local pending = {}
  for _, h in ipairs(self._hunks) do
    if h.state == "pending" then
      local hs, he = self:_rows(h)
      if hs and overlaps(hs, he, s, e) then
        pending[#pending + 1] = h
      end
    end
  end
  if #pending == 0 then
    return nil
  end
  return function()
    for _, h in ipairs(pending) do
      h.state = "accepted"
      self:_clear_decor(h)
    end
    self:_maybe_finish()
  end
end

--- Close the review; pending hunks are rejected. False with the reason when they could not be (see reject_all()).
---@return boolean ok, string? err
function Handle:close()
  if self._active then
    return self:reject_all()
  end
  return true
end

---@param dir 1|-1
function Handle:_jump(dir)
  local row = self:_cursor_row()
  if not row then
    return false
  end
  settle(self.buf)
  local rows = {}
  for _, h in ipairs(self._hunks) do
    if h.state == "pending" then
      local s = self:_rows(h)
      if s then
        rows[#rows + 1] = s
      end
    end
  end
  return M._jump_rows(rows, row, dir)
end

function Handle:next()
  return self:_jump(1)
end

function Handle:prev()
  return self:_jump(-1)
end

-- Registry / keymaps ------------------------------------------------------------------------------

function M._jump_rows(rows, row, dir)
  if #rows == 0 then
    return false
  end
  table.sort(rows)
  local target
  if dir > 0 then
    for _, r in ipairs(rows) do
      if r > row then
        target = r
        break
      end
    end
    target = target or rows[1]
  else
    for i = #rows, 1, -1 do
      if rows[i] < row then
        target = rows[i]
        break
      end
    end
    target = target or rows[#rows]
  end
  go(target)
  return true
end

--- Active diff handles in a buffer.
---@param buf integer
---@return slop.diff.Handle[]
function M.list(buf)
  buf = buf == 0 and api.nvim_get_current_buf() or buf
  return vim.list_slice(by_buf[buf] or {})
end

--- All active reviews, ordered by buffer and creation. No proposal text is copied.
---@return {buf: integer, range: integer[]?, handle: slop.diff.Handle, count: integer}[]
function M.pending()
  local result = {}
  local bufs = vim.tbl_keys(by_buf)
  table.sort(bufs)
  for _, buf in ipairs(bufs) do
    if util.buf_valid(buf) then
      settle(buf)
      for _, hd in ipairs(M.list(buf)) do
        if hd:is_active() and hd:_pending_count() > 0 then
          result[#result + 1] = { buf = buf, handle = hd, count = hd:_pending_count(), range = hd:range() }
        end
      end
    end
  end
  return result
end

--- Close (reject pending) every handle of `buf`, or of all buffers.
---@param buf? integer
function M.close_all(buf)
  local bufs = buf and { buf == 0 and api.nvim_get_current_buf() or buf } or vim.tbl_keys(by_buf)
  for _, b in ipairs(bufs) do
    for _, hd in ipairs(M.list(b)) do
      hd:close()
    end
  end
end

--- Handle whose pending hunk (else whose review region) is under `row`; nil elsewhere, so the keys fall through.
local function handle_at(buf, row)
  settle(buf)
  local list = by_buf[buf] or {}
  for _, hd in ipairs(list) do
    if hd:hunk_at(row) then
      return hd
    end
  end
  for _, hd in ipairs(list) do
    if hd:_contains(row) then
      return hd
    end
  end
end

--- The key was ours, but the buffer could not be changed: say why (the review stays as it is).
local function failed(err)
  notify("the old text could not be restored: " .. err, vim.log.levels.ERROR)
end

local function dispatch(buf, action)
  local row = api.nvim_win_get_cursor(0)[1] - 1
  if action == "next" or action == "prev" then
    settle(buf)
    local rows = {}
    for _, hd in ipairs(by_buf[buf] or {}) do
      for _, h in ipairs(hd._hunks) do
        if h.state == "pending" then
          local s = hd:_rows(h)
          if s then
            rows[#rows + 1] = s
          end
        end
      end
    end
    return M._jump_rows(rows, row, action == "next" and 1 or -1)
  end
  local hd = handle_at(buf, row)
  if not hd then
    return false
  end
  if action == "accept" or action == "reject" then
    local h = hd:hunk_at(row) or hd:_nearest(row)
    if not h then
      return false
    end
    local ok, err = hd[action](hd, h.index)
    if err then
      failed(err)
      return true
    end
    return ok
  elseif action == "accept_all" then
    hd:accept_all()
  elseif action == "reject_all" then
    local _, err = hd:reject_all()
    if err then
      failed(err)
    end
  elseif action == "refine" then
    if not hd.opts.on_refine then
      return false
    end
    hd.opts.on_refine(hd)
  end
  return true
end

local function setup_buf(buf, handle)
  local st = buf_state[buf]
  if not st then
    st = { maps = {}, group = util.augroup("diff.buf" .. buf, true), fix = {}, epoch = 0, waiting = false }
    buf_state[buf] = st
    api.nvim_create_autocmd({ "BufWipeout", "BufUnload" }, {
      group = st.group,
      buffer = buf,
      callback = function()
        for _, hd in ipairs(M.list(buf)) do
          hd._active = false
          hd:_finish("rejected")
        end
      end,
    })
    api.nvim_create_autocmd("BufWritePre", {
      group = st.group,
      buffer = buf,
      desc = "slop: warn about saving live previews",
      callback = function()
        settle(buf)
        for _, hd in ipairs(M.list(buf)) do
          if hd:is_active() and hd:_pending_count() > 0 then
            notify(
              ("slop: writing buffer %d with unreviewed changes; write again after rejecting them"):format(buf),
              vim.log.levels.WARN
            )
            break
          end
        end
      end,
    })
    api.nvim_create_autocmd({ "TextChanged", "TextChangedI" }, {
      group = st.group,
      buffer = buf,
      callback = function()
        local list = by_buf[buf]
        if not list or #list == 0 then
          return
        end
        settle(buf)
        local ut = undotree(buf)
        for _, hd in ipairs(vim.list_slice(list)) do
          if hd._active then
            hd:_sync_undo(ut)
          end
        end
      end,
    })
    -- what a window showing the buffer may not draw by itself: hunks in closed folds, removed lines above line 1
    api.nvim_create_autocmd("BufWinEnter", {
      group = st.group,
      buffer = buf,
      callback = function()
        local win = api.nvim_get_current_win()
        if api.nvim_win_get_buf(win) == buf then
          for _, hd in ipairs(M.list(buf)) do
            hd:_unfold(win)
          end
          show_top(buf, win)
        end
      end,
    })
    api.nvim_create_autocmd("WinScrolled", {
      group = st.group,
      callback = function()
        -- a window that came to the top of the buffer (scrolling inside the filler lines is left alone)
        for id, ev in pairs(vim.v.event) do
          local win = tonumber(id)
          if
            win
            and type(ev) == "table"
            and ev.topline ~= 0
            and api.nvim_win_is_valid(win)
            and api.nvim_win_get_buf(win) == buf
          then
            show_top(buf, win)
          end
        end
      end,
    })
  end
  attach(buf)
  local keymaps = require("slop.core.keymaps")
  for action, lhs in pairs(keys_of(handle.opts)) do
    if type(lhs) == "string" and lhs ~= "" and not st.maps[lhs] then
      -- the reviewed buffer's own mapping (it may not be the current buffer: async doc/edit/rest results)
      local saved = api.nvim_buf_call(buf, function()
        return vim.fn.maparg(lhs, "n", false, true)
      end)
      if not (type(saved) == "table" and (saved.buf or saved.buffer) == 1) then
        saved = nil
      end
      st.maps[lhs] = { action = action, saved = saved }
      -- nowait: 0.11+ defines global grn/grr/gra/gri/grt/grx, which would make `gr` wait for 'timeoutlen'
      keymaps.fallthrough("n", lhs, function()
        return dispatch(buf, action)
      end, { desc = "diff " .. action:gsub("_", " "), buf = buf, nowait = true })
    end
  end
end

local function teardown_buf(buf)
  local st = buf_state[buf]
  if not st then
    return
  end
  buf_state[buf] = nil -- (the change watcher detaches when the next change finds no state)
  pcall(api.nvim_del_augroup_by_id, st.group)
  if not api.nvim_buf_is_valid(buf) then
    return
  end
  for lhs, m in pairs(st.maps) do
    pcall(vim.keymap.del, "n", lhs, { buf = buf })
    if m.saved then
      pcall(api.nvim_buf_call, buf, function()
        vim.fn.mapset("n", false, m.saved)
      end)
    end
  end
end

function M._unregister(handle)
  local list = by_buf[handle.buf]
  if not list then
    return
  end
  for i, hd in ipairs(list) do
    if hd == handle then
      table.remove(list, i)
      break
    end
  end
  if #list == 0 then
    by_buf[handle.buf] = nil
    teardown_buf(handle.buf)
  end
end

-- show ------------------------------------------------------------------------------------------------

--- Preview replacing rows [range[1], range[2]) (0-based, end-exclusive; equal = pure insertion) of `buf`
--- with `new_lines`. `buf` may be any buffer (bufload()ed if needed). See the module doc (applied preview).
---@param buf integer
---@param range {[1]: integer, [2]: integer}
---@param new_lines string[]
---@param opts? slop.diff.Opts
---@return slop.diff.Handle
function M.show(buf, range, new_lines, opts)
  opts = opts or {}
  buf = buf == 0 and api.nvim_get_current_buf() or buf
  if not api.nvim_buf_is_loaded(buf) then
    vim.fn.bufload(buf)
  end
  local lc = api.nvim_buf_line_count(buf)
  local s = math.max(0, math.min(range[1], lc))
  local e = math.max(s, math.min(range[2], lc))
  if lc == 1 and get_line(buf, 0) == "" then
    s, e = 0, 1 -- empty buffer: replace its only line instead of appending below it
  end
  local old = api.nvim_buf_get_lines(buf, s, e, false)
  if #new_lines == 0 and s == 0 and e == lc then
    -- deleting everything leaves Nvim's mandatory empty line: preview exactly that line, so a reject restores
    -- the buffer without an extra empty line (and an already empty buffer stays "unchanged")
    new_lines = { "" }
  end
  next_id = next_id + 1
  local self = setmetatable({
    id = next_id,
    buf = buf,
    opts = opts,
    _hunks = M.compute(old, new_lines),
    _active = true,
    _row0 = s,
    _old_count = #old,
    _rejects = 0,
    _decor = {},
    _done = false,
  }, Handle)

  if #self._hunks == 0 then
    self._active = false
    self._done = true
    if opts.on_done then
      vim.schedule(function()
        opts.on_done("unchanged", self)
      end)
    end
    return self
  end

  -- Cloak draws on buffer rows, not virtual lines. Redact before applying, while the original surrounding
  -- rows are available for multi-line secrets. `old_lines` must remain exact for rejection and undo.
  local display, masked = require("slop.core.secrets").redact_lines(buf, old, s)
  if masked > 0 then
    for _, h in ipairs(self._hunks) do
      h.display_lines = vim.list_slice(display, h.old_start + 1, h.old_start + h.old_count)
    end
  end

  settle(buf)
  local takeovers = {}
  for _, other in ipairs(M.list(buf)) do
    takeovers[#takeovers + 1] = other:_plan_supersede(s, e)
  end

  local restore = preserve_neighbors(self, s, e)
  -- apply bottom-to-top (one tick -> one undo block)
  self:_edit(function()
    for i = #self._hunks, 1, -1 do
      local h = self._hunks[i]
      replace_rows(buf, s + h.old_start, s + h.old_start + h.old_count, h.new_lines)
    end
  end)
  self._seq_base = self._seq
  restore()
  for _, commit in ipairs(takeovers) do
    commit()
  end

  -- tracking marks at the hunks' rows in the new text
  self:_track()

  by_buf[buf] = by_buf[buf] or {}
  table.insert(by_buf[buf], self)
  setup_buf(buf, self)
  -- (the rows of this undo state are remembered, and what the hunks hold: remember(), note())
  buf_state[buf].touched, buf_state[buf].dirty = true, true
  settle(buf)
  self:_render()
  self:_unfold()
  -- (only for someone who is looking at it and not typing: a cursor that moves under Insert or Visual mode is worse
  -- than a review further up)
  if opts.jump and api.nvim_get_current_buf() == buf and api.nvim_get_mode().mode == "n" then
    local row = self:_rows(self._hunks[1])
    if row then
      vim.cmd("normal! m'")
      go(row)
    end
  end
  return self
end

return M
