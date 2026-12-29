--- Edit UI: region tracking, dimmed in-flight region, spinner/status virt_lines, result sinks (float, scratch).
---@class slop.edit.ui
local M = {}

local api = vim.api
local util = require("slop.core.util")

local function ns_region()
  return util.ns("edit.region")
end
local function ns_status()
  return util.ns("edit.status")
end
M.ns_region = ns_region

local function log()
  return require("slop.core.log").scope("edit")
end

local function line(buf, row)
  return api.nvim_buf_get_lines(buf, row, row + 1, false)[1] or ""
end

-- Region tracking -----------------------------------------------------------------------------------
-- A region is followed by three extmarks:
--   mark  a range (start left gravity, end right gravity): it grows with whatever replaces its text or is typed
--         into it, and it is invalidated when all of its text is deleted
--   head  a point on its first position, right gravity: whole lines inserted in front of an intact first line push
--         it down, which tells them from text that replaced that line
--   tail  a point on its last position, left gravity: what is typed behind an intact last line (a line break and
--         more) leaves it at the end of that line
-- The two points are invalidated when the line they are on is deleted. The range alone cannot tell text added
-- next to the region from text that replaced its first or last line: it would take both in.

---@class slop.edit.Track
---@field buf integer
---@field ns integer
---@field linewise boolean
---@field lines string[]                   the region's text when it was marked
---@field last_line string                 the full line at the tail
---@field last_row? integer                position of that row until it is removed
---@field cut? boolean                     a whole-row deletion included the tail (also on redo)
---@field mark? integer
---@field head? integer
---@field tail? integer
---@field status_id? integer
---@field at? slop.Range                   where range() saw the region last
---@field hl? string                       highlight group of the region while it is tracked
---@field dim? integer                     the extmark that draws it (kept on range())

---@param t slop.edit.Track
---@param r slop.Range
local function dim(t, r)
  if not t.hl then
    return
  end
  local ok, id = pcall(api.nvim_buf_set_extmark, t.buf, t.ns, r[1], r[2], {
    id = t.dim,
    end_row = r[3],
    end_col = r[4],
    hl_group = t.hl,
    priority = 150,
    strict = false,
  })
  if ok then
    t.dim = id
  end
end

---@param t slop.edit.Track
local function undim(t)
  if t.dim then
    pcall(api.nvim_buf_del_extmark, t.buf, t.ns, t.dim)
    t.dim = nil
  end
end

---@param t slop.edit.Track
---@param r slop.Range
local function place(t, r)
  t.last_row = r[3]
  t.cut = nil
  t.mark = util.region_mark(t.buf, t.ns, r, { invalidate = true })
  local point = { right_gravity = true, invalidate = true, strict = false }
  t.head = api.nvim_buf_set_extmark(t.buf, t.ns, r[1], r[2], point)
  point.right_gravity = false
  t.tail = api.nvim_buf_set_extmark(t.buf, t.ns, r[3], r[4], point)
  dim(t, r)
end

---@param t slop.edit.Track
local function unplace(t)
  if api.nvim_buf_is_valid(t.buf) then
    for _, id in ipairs({ t.mark or false, t.head or false, t.tail or false }) do
      if id then
        pcall(api.nvim_buf_del_extmark, t.buf, t.ns, id)
      end
    end
    undim(t)
  end
  t.mark, t.head, t.tail, t.dim = nil, nil, nil, nil
end

--- Position of an extmark, also of one that was invalidated (it stays where its text was).
---@param t slop.edit.Track
---@param id integer?
---@return slop.Range? range, boolean gone  gone: invalidated or missing
local function raw(t, id)
  if not id then
    return nil, true
  end
  local ok, m = pcall(api.nvim_buf_get_extmark_by_id, t.buf, t.ns, id, { details = true })
  if not ok or type(m) ~= "table" or not m[1] then
    return nil, true
  end
  local d = m[3] or {}
  return { m[1], m[2], d.end_row or m[1], d.end_col or m[2] }, d.invalid == true
end

--- An end at column 0 is the start of the next line, unless the original empty last line is still there.
--- Lines added above it can change the range's length; the tail mark handles line breaks typed below it.
---@param t slop.edit.Track
---@param r slop.Range
---@param tail_gone boolean
---@return slop.Range?
local function whole(t, r, tail_gone)
  local lc = api.nvim_buf_line_count(t.buf)
  if r[4] == 0 and r[3] > r[1] and (t.last_line ~= "" or tail_gone) then
    r[3] = r[3] - 1
  end
  -- (the mark of a deleted last line of the buffer stays behind the new last line)
  r[3] = math.min(r[3], lc - 1)
  if r[1] > r[3] then
    return nil
  end
  r[2], r[4] = 0, #line(t.buf, r[3])
  return r
end

--- The range without what was added right next to the region (see the marks above).
---@param t slop.edit.Track
---@param r slop.Range
---@return slop.Range?, boolean? below  trimmed an insertion beyond the tail
local function trimmed(t, r)
  local head, head_gone = raw(t, t.head)
  local tail, tail_gone = raw(t, t.tail)
  if tail and not tail_gone and tail[1] == r[3] then
    t.last_row = tail[1]
  elseif tail_gone and tail and t.last_row == tail[1] and line(t.buf, tail[1]) == t.last_line then
    tail_gone = false
  end
  -- lines in front: the head is still the start of its line, further down than the range begins
  local above = head ~= nil and not head_gone and head[2] == 0 and head[1] > r[1]
  -- lines behind: the tail is still the end of its line, further up than the range ends
  local below = tail ~= nil and not tail_gone and tail[1] < r[3] and tail[2] == #line(t.buf, tail[1])
  -- On a blank line both points can move apart. Only a whole-line insertion ends before
  -- the new head; Enter splits the selected line and leaves the selection at the tail.
  if above and below and head and tail and head[1] > tail[1] and t.last_row ~= head[1] then
    above = false
  end
  if t.linewise then
    local w = whole(t, r, tail_gone)
    if not w then
      return nil
    end
    if #t.lines == 1 and head_gone and tail_gone then
      return nil -- the region's only line was deleted: the range holds what was typed behind it before
    end
    if above and head and head[1] <= w[3] then
      w[1] = head[1]
    end
    if below and tail and tail[1] >= w[1] and tail[1] < w[3] then
      w[3] = tail[1]
      w[4] = #line(t.buf, w[3])
    end
    return w, below
  end
  if above and head and head[1] <= r[3] then
    r[1], r[2] = head[1], 0
  end
  if below and tail and (tail[1] > r[1] or (tail[1] == r[1] and tail[2] >= r[2])) then
    r[3], r[4] = tail[1], tail[2]
  end
  return r, below
end

local function reanchor(t, r)
  unplace(t)
  place(t, r)
  t.at = r
  return r
end

--- The region's text was deleted. When the very same text stands there again, that is the region: mark it anew.
--- Undo then redo of the change that typed the text does this (redo does not bring extmarks back): the dead range
--- mark then spans the text again. So does a rewrite of more than the region that leaves it where it was (redo of
--- a bigger change, a filter over the whole buffer): the text is looked for where the region was seen last.
---@param t slop.edit.Track
---@param r slop.Range  where the invalidated range mark is now
---@return slop.Range?
local function revive(t, r)
  local lc = api.nvim_buf_line_count(t.buf)
  -- Replacing the preceding row or undoing an insertion can invalidate a zero-width range
  -- while its right-gravity head still points to the original, untouched line.
  if #t.lines == 1 and t.lines[1] == "" then
    if t.cut and r[1] == r[3] and r[2] == r[4] then
      return nil
    end
    if t.last_line == "" and t.last_row == r[1] and r[1] < lc and line(t.buf, r[1]) == "" then
      return reanchor(t, { r[1], 0, r[1], 0 })
    end
    local head, deleted = raw(t, t.head)
    if head and not deleted and head[2] == 0 and head[1] < lc and (not t.linewise or line(t.buf, head[1]) == "") then
      -- Keep the marks' undo information when only the preceding line was cut.
      if vim.deep_equal(r, head) then
        util.region_mark(t.buf, t.ns, head, { id = t.mark, invalidate = true })
        t.last_row = head[1]
        return head
      end
      return reanchor(t, head)
    end
    if not t.linewise then
      -- Redo of a paste may restore the whole row. The empty selection alone
      -- would match anything, so require its original surroundings as well.
      local at = t.at
      if at and at[1] >= r[1] and at[1] < r[3] and at[1] < lc and line(t.buf, at[1]) == t.last_line then
        return reanchor(t, at)
      end
      return nil
    end
  end
  -- A deleted line collapses to the start of its neighbour, even when both lines were identical.
  if r[1] == r[3] and r[2] == r[4] then
    return nil
  end
  if t.linewise and r[1] <= lc - 1 then
    if r[4] == 0 and r[3] > r[1] then
      r[3] = r[3] - 1
    end
    r[3] = math.min(r[3], lc - 1)
    r[2], r[4] = 0, #line(t.buf, r[3])
  end
  for _, c in ipairs({ r, t.at or false }) do
    local ok, text = pcall(function()
      if not c or c[1] < r[1] or c[3] > r[3] or c[3] >= lc then
        return nil
      end
      -- t.at's old end column could match just a prefix of a longer replacement.
      if t.linewise then
        return api.nvim_buf_get_lines(t.buf, c[1], c[3] + 1, true)
      end
      return util.range_text(t.buf, c)
    end)
    if ok and text and vim.deep_equal(text, t.lines) then
      return reanchor(t, { c[1], c[2], c[3], c[4] })
    end
  end
  return nil
end

-- A re-opened buffer can have the same number AND the same extmark ids. Drop all tracking (also
-- pending prompts and status lines) while the marks still belong to this load of the buffer.
local tracked = {} ---@type table<integer, table<slop.edit.Track, true>>
local preview = {} ---@type table<integer, {tick: integer, eof: boolean}>

-- Deleting the last of two blank rows and deleting the one above it are the
-- same set_text splice. Remember which one Edit means if another track is
-- watching. The bottom hunk of a preview is applied first.
---@param buf integer
---@param range slop.Range
---@param lines string[]
function M.before_preview(buf, range, lines)
  if not tracked[buf] or not next(tracked[buf]) then
    return
  end
  local last_row = api.nvim_buf_line_count(buf) - 1
  if range[3] < last_row - 1 or line(buf, last_row) ~= "" then
    return
  end
  local eof = range[3] == last_row
  if #lines > 0 then
    if line(buf, range[3]) ~= "" or (eof and lines[#lines] ~= "") then
      return
    end
    local old = api.nvim_buf_get_lines(buf, range[1], range[3] + 1, true)
    local hunks = require("slop.core.ui.diff").compute(old, lines)
    local last = hunks[#hunks]
    if not last or last.new_count ~= 0 then
      return
    end
    eof = eof and last.old_start + last.old_count == #old
  elseif eof and range[1] == 0 then
    return -- deleting the whole buffer leaves no original row
  end
  preview[buf] = { tick = api.nvim_buf_get_changedtick(buf) + 1, eof = eof }
end

local function watch(buf)
  if not tracked[buf] then
    local tracks = {}
    local splice_tick, cut_rows, only_newlines
    local function invalidate()
      preview[buf] = nil
      for t in pairs(tracks) do
        M.untrack(t)
      end
    end
    assert(api.nvim_buf_attach(buf, false, {
      on_bytes = function(_, _, tick, _, col, _, old_rows, old_col, old_bytes, new_rows, new_col)
        splice_tick = tick
        -- set_text can remove a whole row up to column zero of the next one.
        cut_rows = col == 0 and old_rows > 0 and old_col == 0 and new_rows == 0 and new_col == 0
        only_newlines = old_bytes == old_rows
      end,
      on_lines = function(_, _, tick, first, last, new_last)
        local moved = splice_tick and tick == splice_tick + 1
        local hint = preview[buf]
        preview[buf] = nil
        local kept
        if moved and cut_rows and new_last > first then
          if hint and hint.tick == tick then
            kept = hint.eof and first or last - 1
          elseif not only_newlines or new_last < api.nvim_buf_line_count(buf) or line(buf, first) ~= "" then
            kept = last - 1
          end
          -- An external splice between identical blanks at EOF is ambiguous.
          -- Leave kept nil so neither can receive the other's pending answer.
        end
        for t in pairs(tracks) do
          -- Removing the newline *after* a row (including undo of Enter)
          -- invalidates even point marks on it. on_lines distinguishes that
          -- from deleting the row itself, including next to another blank.
          if t.last_row and t.last_row >= first then
            if t.last_row >= last then
              t.last_row = t.last_row + new_last - last
            elseif moved and cut_rows and new_last > first then
              t.cut = t.last_row ~= kept
              if kept ~= first or t.cut then
                t.last_row = nil
              end
            elseif t.last_row ~= first or new_last == first then
              t.last_row = nil
            end
          end
          -- Trim new neighbours before another edit can delete the selection.
          -- Undo/redo reports lines *before* moving extmarks: wait for on_changedtick
          -- instead of reanchoring at the previous undo state's coordinates.
          if moved then
            local head, deleted = raw(t, t.head)
            if new_last > last or (head and not deleted and head[1] == new_last and head[2] == 0) then
              M.range(t)
            end
          end
        end
      end,
      on_changedtick = function()
        for t in pairs(tracks) do
          M.range(t)
        end
      end,
      on_reload = invalidate,
      on_detach = function()
        invalidate()
        tracked[buf] = nil
      end,
    }))
    tracked[buf] = tracks
  end
  return tracked[buf]
end

--- Track `range` of `buf` through edits. `opts.hl` dims it (the highlight follows range()).
---@param buf integer
---@param range slop.Range
---@param linewise boolean
---@param opts? {ns?: integer, hl?: string}
---@return slop.edit.Track
function M.track(buf, range, linewise, opts)
  opts = opts or {}
  buf = buf == 0 and api.nvim_get_current_buf() or buf
  local lines = util.range_text(buf, range)
  local tracks = watch(buf)
  ---@type slop.edit.Track
  local t = {
    buf = buf,
    ns = opts.ns or ns_region(),
    linewise = linewise == true,
    lines = lines,
    last_line = line(buf, range[3]),
    at = { range[1], range[2], range[3], range[4] },
    hl = opts.hl,
  }
  place(t, range)
  tracks[t] = true
  return t
end

--- Where the tracked region is now (whole lines for a whole-line region); nil when it was deleted.
---@param t slop.edit.Track?
---@return slop.Range?
function M.range(t)
  if not t or not t.mark or not util.buf_valid(t.buf) then
    return nil
  end
  local r, gone = raw(t, t.mark)
  if r then
    if gone then
      r = revive(t, r)
    else
      local first, below = r[1], nil
      r, below = trimmed(t, r)
      if r and (r[1] > first or below) then
        return reanchor(t, r)
      end
    end
  end
  if r then
    t.at = { r[1], r[2], r[3], r[4] }
    dim(t, r)
  else
    undim(t)
  end
  return r
end

--- Stop tracking (removes the marks).
---@param t slop.edit.Track?
function M.untrack(t)
  if t and t.mark then
    tracked[t.buf][t] = nil
    if t.status_id then
      pcall(api.nvim_buf_del_extmark, t.buf, ns_status(), t.status_id)
      t.status_id = nil
    end
    unplace(t)
  end
end

local function truncate(s, width)
  s = s:gsub("[\r\n\t]", " ")
  if api.nvim_strwidth(s) <= width then
    return s
  end
  return vim.fn.strcharpart(s, 0, math.max(1, width - 1)) .. "…"
end

local function win_width(buf)
  for _, w in ipairs(api.nvim_list_wins()) do
    if api.nvim_win_get_buf(w) == buf then
      return api.nvim_win_get_width(w)
    end
  end
  return vim.o.columns
end

--- Tail of the streamed answer: last non-empty line.
---@param text string
---@return string?
local function tail(text)
  if not text or text == "" then
    return nil
  end
  local last
  for line in text:gmatch("[^\n]+") do
    if line:find("%S") and not line:find("slop:replacement", 1, true) then
      last = line
    end
  end
  return last
end

---@class slop.edit.StatusView
---@field buf integer
---@field track slop.edit.Track?
---@field status_id integer?
---@field agent string
---@field status string
---@field message string
---@field started integer
---@field cancel_key string|false

--- Draw / update the status virt_lines of a request (above the region; below it when the region starts at row 0).
---@param v slop.edit.StatusView
---@param frame string
function M.render_status(v, frame)
  if not util.buf_valid(v.buf) then
    return
  end
  local r = M.range(v.track)
  if not r then
    return
  end
  local width = win_width(v.buf) - 4
  local secs = math.floor((vim.uv.now() - v.started) / 1000)
  local head = ("%s · %s · %ds"):format(v.agent, v.status, secs)
  if v.cancel_key then
    head = head .. " · " .. v.cancel_key .. " cancel"
  end
  local lines = { { { frame .. " ", "SlopEditSpinner" }, { truncate(head, width), "SlopEditStatus" } } }
  local t = tail(v.message)
  if t then
    lines[2] = { { "  │ " .. truncate(vim.trim(t), width - 4), "SlopEditStatus" } }
  end
  local row, above = r[1], true
  if r[1] == 0 then
    row, above = r[3], false
  end
  local ok, id = pcall(api.nvim_buf_set_extmark, v.buf, ns_status(), row, 0, {
    id = v.status_id,
    virt_lines = lines,
    virt_lines_above = above,
  })
  if ok then
    v.status_id = id
    v.track.status_id = id
  end
end

--- Remove the region marks and status lines of a request.
---@param v {buf: integer, track: slop.edit.Track?, status_id: integer?}
function M.clear(v)
  M.untrack(v.track)
  v.track, v.status_id = nil, nil
end

--- A short-lived error line at `row`.
---@param buf integer
---@param row integer
---@param msg string
function M.flash_error(buf, row, msg)
  if not util.buf_valid(buf) then
    return
  end
  row = math.max(0, math.min(row, api.nvim_buf_line_count(buf) - 1))
  local ok, id = pcall(api.nvim_buf_set_extmark, buf, ns_status(), row, 0, {
    virt_lines = { { { "✗ slop edit: " .. truncate(msg, win_width(buf) - 16), "SlopEditError" } } },
    virt_lines_above = row > 0,
  })
  if ok then
    local tracks = watch(buf)
    vim.defer_fn(function()
      if tracks == tracked[buf] then
        pcall(api.nvim_buf_del_extmark, buf, ns_status(), id)
      end
    end, 5000)
  end
end

-- Result windows --------------------------------------------------------------------------------------
-- A result arrives whenever the agent is done: the user may be typing then (in the buffer, in the prompt of another
-- edit, on the command line). A window taking the focus would get their keystrokes, and a prompt that loses the
-- focus is cancelled. So result windows open only while the user is idle, and wait for that otherwise.

local waiting = {} ---@type fun()[]
local idle_group ---@type integer?

--- Is the user in the middle of something a new window would disturb? Anything but Normal mode in a normal
--- window: Insert/Visual/Operator-pending/Cmdline mode, a prompt, a float (prompt, picker, another result), the
--- command-line window (no window can be opened from it).
---@return boolean
function M.busy()
  local mode = api.nvim_get_mode()
  if mode.blocking or (mode.mode ~= "n" and mode.mode ~= "nt") then
    return true
  end
  if vim.fn.getcmdwintype() ~= "" then
    return true
  end
  return api.nvim_win_get_config(0).relative ~= ""
end

local function flush()
  while #waiting > 0 and not M.busy() do
    local ok, err = pcall(table.remove(waiting, 1))
    if not ok then
      log().error("showing a result failed: %s", err)
    end
  end
  if #waiting == 0 and idle_group then
    pcall(api.nvim_del_augroup_by_id, idle_group)
    idle_group = nil
  end
end

--- Run `fn` now when the user is idle, else as soon as they are (in the order of the calls).
---@param fn fun()
---@return boolean now
function M.when_idle(fn)
  if #waiting == 0 and not M.busy() then
    fn()
    return true
  end
  waiting[#waiting + 1] = fn
  if not idle_group then
    idle_group = util.augroup("edit.idle", true)
    -- whatever ends being busy: leaving a mode, a prompt or the command-line window; moving on in Normal mode
    local events = { "ModeChanged", "WinEnter", "WinClosed", "CmdwinLeave", "CursorMoved", "CursorHold" }
    api.nvim_create_autocmd(events, {
      group = idle_group,
      desc = "slop: show edit results once the user is idle",
      callback = function()
        vim.schedule(flush) -- (after the event: the mode and the current window are settled then)
      end,
    })
  end
  return false
end

--- Markdown answer in a float (explain sink). Opens (and takes the focus) when the user is idle.
---@param title string
---@param text string
---@return boolean shown  false: it waits for the user to be idle
function M.show_float(title, text)
  local lines = vim.split(vim.trim(text), "\n", { plain = true })
  local function open()
    local buf = api.nvim_create_buf(false, true)
    api.nvim_buf_set_lines(buf, 0, -1, false, lines)
    vim.bo[buf].bufhidden = "wipe"
    vim.bo[buf].filetype = "markdown"
    vim.bo[buf].modifiable = false
    local float = require("slop.core.ui.float")
    local width = math.max(40, math.min(100, vim.o.columns - 10))
    local height = math.max(3, math.min(#lines + 1, math.floor(vim.o.lines * 0.7)))
    local ok, h = pcall(float.open, {
      buf = buf,
      title = title,
      width = width,
      height = function()
        return height
      end,
      close_keys = { "q", "<Esc>" },
      wo = { wrap = true, linebreak = true, conceallevel = 2 },
    })
    if not ok then
      pcall(api.nvim_buf_delete, buf, { force = true })
      log().error("cannot open float: %s", h)
    end
  end
  return M.when_idle(open)
end

--- Lines in a named scratch buffer (core.ui.scratch), shown in a vsplit. The buffer exists at once; its window
--- opens when the user is idle and takes the focus only with `opts.enter`. Never throws: a result must not be lost
--- (nor a failing request left unfinished) because no window can be opened.
---@param name string
---@param lines string[]
---@param filetype? string
---@param opts? {modifiable?: boolean, secret_path?: string, enter?: boolean}
---@return integer? buf, boolean shown  shown = false: its window waits for the user to be idle
function M.show_scratch(name, lines, filetype, opts)
  opts = opts or {}
  local has_scratch, scratch = pcall(require, "slop.core.ui.scratch")
  local ok, buf = pcall(function()
    if has_scratch then
      local id = scratch.get(name, {
        filetype = filetype,
        modifiable = opts.modifiable ~= false,
        secret_path = opts.secret_path,
      })
      scratch.set_lines(id, lines)
      return id
    end
    -- fallback when core.ui.scratch is unavailable
    local id = api.nvim_create_buf(false, true)
    vim.bo[id].buftype = "nofile"
    vim.bo[id].bufhidden = "hide"
    vim.bo[id].swapfile = false
    pcall(api.nvim_buf_set_name, id, "slop://" .. name)
    api.nvim_buf_set_lines(id, 0, -1, false, lines)
    if filetype then
      vim.bo[id].filetype = filetype
    end
    return id
  end)
  if not ok then
    log().error("cannot create the buffer slop://%s: %s", name, buf)
    return nil, false
  end
  local function open()
    if not api.nvim_buf_is_valid(buf) then
      return
    end
    local shown, err = pcall(function()
      if has_scratch then
        scratch.open(name, { layout = "vsplit", enter = opts.enter == true })
      else
        api.nvim_open_win(buf, opts.enter == true, { split = "right", win = -1 })
      end
    end)
    if not shown then
      -- e.g. E36 (no room for another window)
      log().notify(
        ("no window could be opened for slop://%s (%s); see it with :buffer %d"):format(
          name,
          (tostring(err):gsub("^.-(E%d+:)", "%1")),
          buf
        ),
        vim.log.levels.WARN
      )
    end
  end
  return buf, M.when_idle(open)
end

return M
