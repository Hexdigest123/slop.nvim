--- context: the floats. One state per source window: a text float pinned over the window's text area (row 0) and a
--- gutter float over its number/sign columns. Lines are the source rows; highlights are copied from the source
--- buffer (treesitter captures of its active highlighter + highlight extmarks such as semantic tokens), never
--- re-parsed. Floats are raw borderless windows on purpose: they must line up cell for cell with the window.
local M = {}

local api = vim.api
local uv = vim.uv

---@class slop.context.WinState
---@field buf? integer   text float buffer
---@field fwin? integer  text float window
---@field gbuf? integer  gutter float buffer
---@field gwin? integer  gutter float window
---@field tkey? string   what the text float shows (skip identical redraws)
---@field gkey? string   what the gutter float shows
---@field groups slop.context.Group[]
---@field cursor? integer  cursor line and source tick at the last draw
---@field tick? integer
---@field winline? integer  cursor screen row at the last update
---@field first_rel? integer  first header's relative distance when the gutter depends on it
---@field src? integer   source buffer the cached captures belong to
---@field caps? table<string, {segs: slop.context.Seg[], ms: number}>  treesitter captures per header (row + text)
---@field ncaps? integer
---@field slow? number   ms the copy of the shown headers' captures took, when that was slow (see M.SLOW_MS)
---@field slow_until? number  uv.now() before which no further slow copy is made

local S = {
  cfg = nil, ---@type table?
  enabled = true,
  wins = {}, ---@type table<integer, slop.context.WinState>
  timer = nil, ---@type uv.uv_timer_t?
  last = 0,
  drawing = false, -- draw() sets options (tabstop, list, wrap, ...) that OptionSet listens for
  closing = false, -- close_win() is closing a float: its WinClosed is not a float closed from outside
  tokens = nil, ---@type slop.util.Debounced?  extmark highlights changed (semantic tokens, diagnostics)
  recolor = nil, ---@type slop.util.Debounced?  the text changed: copy the treesitter captures again
  late = nil, ---@type slop.util.Debounced?  captures left out after a slow copy
  seen_buf = nil, ---@type integer?  buffer and changedtick of the last request()
  seen_tick = nil, ---@type integer?
  pending = nil, ---@type {win: integer, buf: integer, force?: boolean|string}?  update waiting for a parse
  announced = false, -- an update is scheduled for the end of that parse
}
M._state = S

M.THROTTLE_MS = 30
-- pause after the last text change before the captures of the shown headers are copied again
M.RECOLOR_MS = 150
-- Copying the captures of one header costs a query over the tree: ~0.1 ms, but 40 ms where a node on the header's
-- row has 50k children (a data table, a big JSON array). Slower than this is "slow": such captures are kept until
-- the header itself changes, and at most one slow copy is made per SLOW_PAUSE_MS (20x its own time if longer).
M.SLOW_MS = 15
M.SLOW_PAUSE_MS = 1000

local function ns()
  return require("slop.core.util").ns("context")
end

local function log()
  return require("slop.core.log").scope("context")
end

local function scopes()
  return require("slop.modules.context.scopes")
end

local function valid_win(w)
  return w ~= nil and api.nvim_win_is_valid(w)
end

local function valid_buf(b)
  return b ~= nil and api.nvim_buf_is_valid(b)
end

-- Windows --------------------------------------------------------------------------------------

--- Close a float. False when it is still there: closing fails while the command-line window is open (E11) and
--- under textlock.
---@param w integer?
---@return boolean closed
local function close_win(w)
  if valid_win(w) then
    S.closing = true
    pcall(api.nvim_win_close, w, true)
    S.closing = false
  end
  return not valid_win(w)
end

--- Hide the context of `win` (its buffers are kept for the next show).
---@param win integer
function M.close(win)
  local st = S.wins[win]
  if not st then
    return
  end
  -- a float that could not be closed keeps its handle: the next update tries again
  if close_win(st.fwin) then
    st.fwin = nil
  end
  if close_win(st.gwin) then
    st.gwin = nil
  end
  st.tkey, st.gkey, st.groups = nil, nil, {}
  st.winline, st.first_rel = nil, nil
end

--- Hide and forget the context of `win` (WinClosed).
---@param win integer
function M.free(win)
  local st = S.wins[win]
  if not st then
    return
  end
  M.close(win)
  if st.fwin or st.gwin then
    return -- not closed (see close_win): sweep() frees it with the next update
  end
  for _, b in ipairs({ st.buf, st.gbuf }) do
    if valid_buf(b) then
      pcall(api.nvim_buf_delete, b, { force = true })
    end
  end
  S.wins[win] = nil
end

function M.close_all()
  for win in pairs(S.wins) do
    M.close(win)
  end
end

--- Free the contexts of windows that are gone and close the floats of every window except the current one.
--- WinClosed / WinLeave do that, but they never arrive for a window closed or left with
--- `:noautocmd`, under 'eventignore' or from inside another autocmd (autocmds do not nest by default): the floats
--- of a closed window stayed on screen for good, re-anchored to the top left corner of the editor.
---@param keep integer
local function sweep(keep)
  for win, st in pairs(S.wins) do
    if not valid_win(win) then
      M.free(win)
    elseif win ~= keep and (st.fwin or st.gwin) then
      M.close(win)
    end
  end
end

local function scratch()
  local b = api.nvim_create_buf(false, true)
  vim.bo[b].bufhidden = "hide"
  vim.bo[b].undolevels = -1
  vim.b[b].slop_context_float = true
  return b
end

--- Why `win` shows no context (nil = it may).
---@param win integer
---@return string?
function M.hidden(win)
  local cfg = S.cfg
  if not cfg or not S.enabled then
    return "disabled"
  end
  if not valid_win(win) then
    return "invalid window"
  end
  if api.nvim_win_get_config(win).relative ~= "" then
    return "floating window"
  end
  local buf = api.nvim_win_get_buf(win)
  if vim.bo[buf].buftype ~= "" then
    return "buftype " .. vim.bo[buf].buftype
  end
  if vim.b[buf].slop_context == false then
    return "vim.b.slop_context = false"
  end
  if api.nvim_win_get_height(win) < math.max(cfg.min_window_height, 2) then
    return "window too small"
  end
  return nil
end

---@param cfg table
---@return string|string[]
local function border(cfg)
  local sep = cfg.separator
  if sep then
    return { "", "", "", "", sep, sep, sep, "" }
  end
  return "none"
end

--- Set an option only when it differs: every write fires OptionSet (ours and other plugins' handlers).
---@param name string
---@param value any
---@param o vim.api.keyset.option
local function set_option(name, value, o)
  if api.nvim_get_option_value(name, o) ~= value then
    api.nvim_set_option_value(name, value, o)
  end
end

--- Open or move a float.
---@param w integer?
---@param buf integer
---@param conf vim.api.keyset.win_config
---@param winhl string
---@return integer?
local function place(w, buf, conf, winhl)
  if valid_win(w) then
    ---@cast w integer
    if api.nvim_win_get_buf(w) ~= buf then
      api.nvim_win_set_buf(w, buf)
    end
    api.nvim_win_set_config(w, conf)
    return w
  end
  local open = vim.tbl_extend("force", conf, { style = "minimal", noautocmd = true })
  local ok, nw = pcall(api.nvim_open_win, buf, false, open)
  if not ok then
    log().debug("open float: %s", nw)
    return nil
  end
  local o = { win = nw, scope = "local" }
  -- The source may be bound to a diff or another split. Neither scratch window belongs to that group.
  api.nvim_set_option_value("scrollbind", false, o)
  api.nvim_set_option_value("cursorbind", false, o)
  api.nvim_set_option_value("winhighlight", winhl, o)
  api.nvim_set_option_value("wrap", false, o)
  api.nvim_set_option_value("foldenable", false, o)
  api.nvim_set_option_value("spell", false, o)
  api.nvim_set_option_value("sidescrolloff", 0, o)
  api.nvim_set_option_value("winblend", 0, o)
  return nw
end

-- Highlights -----------------------------------------------------------------------------------

---@class slop.context.Seg
---@field [1] integer row (relative to the first row of its header; in the float buffer once placed)
---@field [2] integer col
---@field [3] integer end col
---@field [4] integer|string|string[] hl group
---@field [5] integer priority
---@field [6]? integer order

--- Add the part of the highlight (sr, sc) .. (er, ec) that lies on source rows [srow, srow + #lines) to `segs`.
---@param segs slop.context.Seg[]
---@param srow integer
---@param lines string[]
local function clip(segs, srow, lines, sr, sc, er, ec, hl, prio)
  for row = math.max(sr, srow), math.min(er, srow + #lines - 1) do
    local len = #lines[row - srow + 1]
    local s = row == sr and sc or 0
    local e = math.min(row == er and ec or len, len)
    if e > s then
      segs[#segs + 1] = { row - srow, s, e, hl, prio }
    end
  end
end

--- Treesitter captures of source rows [srow, srow + #lines): the buffer's own highlighter queries.
---@param src integer
---@param srow integer
---@param lines string[]
---@return slop.context.Seg[]
local function captures(src, srow, lines)
  local segs = {}
  local erow = srow + #lines -- exclusive
  local hl = vim.treesitter.highlighter.active[src]
  if not hl then
    return segs
  end
  hl.tree:for_each_tree(function(tstree, ltree)
    if not tstree then
      return
    end
    local root = tstree:root()
    local rsr, _, rer = root:range()
    if rer < srow or rsr >= erow then
      return
    end
    local ok, q = pcall(hl.get_query, hl, ltree:lang())
    local query = ok and q and q:query()
    if not query then
      return
    end
    for id, node, metadata in query:iter_captures(root, src, srow, erow) do
      local name = query.captures[id]
      if name ~= "spell" and name ~= "nospell" then
        local hlid = q:get_hl_from_capture(id)
        if hlid and hlid ~= 0 then
          local r = vim.treesitter.get_range(node, src, metadata[id])
          local prio = tonumber(metadata.priority or (metadata[id] and metadata[id].priority))
            or vim.hl.priorities.treesitter
          clip(segs, srow, lines, r[1], r[2], r[4], r[5], hlid, prio)
        end
      end
    end
  end)
  return segs
end

--- Extmark highlights of every namespace on those rows (semantic tokens, diagnostics, other plugins).
---@param src integer
---@param srow integer
---@param lines string[]
---@return slop.context.Seg[]
local function marks(src, srow, lines)
  local segs = {}
  local own = ns()
  local ok, found = pcall(
    api.nvim_buf_get_extmarks,
    src,
    -1,
    { srow, 0 },
    { srow + #lines - 1, -1 },
    { details = true, overlap = true, type = "highlight" }
  )
  for _, m in ipairs(ok and found or {}) do
    local d = m[4]
    if d.hl_group and d.ns_id ~= own and not d.invalid and d.end_row then
      clip(segs, srow, lines, m[2], m[3], d.end_row, d.end_col or 0, d.hl_group, d.priority or 4096)
    end
  end
  return segs
end

--- Set the collected segments on `buf`, re-ranked by (priority, order) so equal priorities stay deterministic.
---@param buf integer
---@param segs slop.context.Seg[]
local function apply(buf, segs)
  table.sort(segs, function(a, b)
    if a[5] ~= b[5] then
      return a[5] < b[5]
    end
    return a[6] < b[6]
  end)
  local n = ns()
  for i, s in ipairs(segs) do
    pcall(api.nvim_buf_set_extmark, buf, n, s[1], s[2], {
      end_col = s[3],
      hl_group = s[4],
      priority = math.min(i, 60000),
    })
  end
end

---@param buf integer
---@param row integer
local function bottom(buf, row)
  pcall(api.nvim_buf_set_extmark, buf, ns(), row, 0, {
    end_row = row + 1,
    end_col = 0,
    hl_group = "SlopContextBottom",
    hl_eol = true,
    priority = 65000,
  })
end

-- Gutter ---------------------------------------------------------------------------------------

--- The relative number Neovim shows for `lnum`: the count `k` / `j` needs to get there, so a closed fold between
--- that line and the cursor counts as one line (v:relnum; plain `|lnum - cursor|` overshoots by the folded lines).
---@param win integer
---@param lnum integer
---@param cursor integer
---@return integer
local function relnum(win, lnum, cursor)
  local ok, res = pcall(api.nvim_eval_statusline, "%{v:relnum}", { winid = win, use_statuscol_lnum = lnum })
  return ok and res and tonumber(res.str) or math.abs(lnum - cursor)
end

--- Gutter text (+ highlights) of one source line, `width` cells wide.
---@param win integer
---@param lnum integer
---@param cursor integer cursor lnum
---@param width integer
---@return string text, {[1]: integer, [2]: integer, [3]: string|string[]}[] hls  {col, end_col, group(s)}
local function gutter_line(win, lnum, cursor, width)
  local wo = vim.wo[win]
  local stc = wo.statuscolumn
  if stc ~= "" then
    local ok, res = pcall(api.nvim_eval_statusline, stc, {
      winid = win,
      use_statuscol_lnum = lnum,
      highlights = true,
      maxwidth = width,
    })
    if ok and res then
      local text = res.str .. (" "):rep(math.max(0, width - res.width))
      local hls = {}
      for i, h in ipairs(res.highlights or {}) do
        local e = res.highlights[i + 1] and res.highlights[i + 1].start or #res.str
        -- `groups` (stacked, highest priority last; an extmark hl_group takes the list): the deprecated `group`
        -- is only the last one, e.g. a sign's texthl without its SignColumn background
        local hl = (type(h.groups) == "table" and #h.groups > 0) and h.groups or h.group
        if e > h.start and hl and hl ~= "" then
          hls[#hls + 1] = { h.start, e, hl }
        end
      end
      return text, hls
    end
  end
  local num = ""
  if wo.relativenumber and lnum ~= cursor then
    num = tostring(relnum(win, lnum, cursor))
  elseif wo.number or wo.relativenumber then
    num = tostring(lnum)
  end
  if num == "" then
    return (" "):rep(width), {}
  end
  local pad = width - 1 - #num
  if pad < 0 then
    return num:sub(-width), {}
  end
  return (" "):rep(pad) .. num .. " ", {}
end

-- Update ---------------------------------------------------------------------------------------

---@param win integer
---@return integer
local function leftcol(win)
  return api.nvim_win_call(win, function()
    return vim.fn.winsaveview().leftcol
  end)
end

--- Fill the text float buffer: the source rows of every group and their highlights. The treesitter captures of a
--- header are copied once and kept until its row or text changes (`force == true`: copied again): the copy is a
--- query over the tree, and that is what made every redraw cost 40 ms in a 50k-field table.
---@param st slop.context.WinState
---@param src integer
---@param groups slop.context.Group[]
---@param rows string[][]  source lines per group
---@param force? boolean|string
local function fill_text(st, src, groups, rows, force)
  local cfg = assert(S.cfg)
  if not valid_buf(st.buf) then
    st.buf = scratch()
  end
  local buf = st.buf ---@cast buf integer
  if st.src ~= src then
    st.src, st.caps, st.ncaps, st.slow, st.slow_until = src, {}, 0, nil, nil
  elseif force == true or not st.caps then
    st.caps, st.ncaps = {}, 0
  end
  local lines, segs, dst = {}, {}, 0
  local late, worst = false, 0
  for i, g in ipairs(groups) do
    local r = rows[i]
    local key = g.row .. "\n" .. table.concat(r, "\n")
    local cap = st.caps[key]
    if not cap then
      if force ~= true and st.slow_until and uv.now() < st.slow_until then
        late = true -- too soon after a slow copy: the text now, its colors later
      else
        local t0 = uv.hrtime()
        cap = { segs = captures(src, g.row, r), ms = 0 }
        cap.ms = (uv.hrtime() - t0) / 1e6
        if cap.ms > M.SLOW_MS then
          st.slow_until = uv.now() + math.max(M.SLOW_PAUSE_MS, 20 * cap.ms)
        end
        if st.ncaps >= 64 then
          st.caps, st.ncaps = {}, 0
        end
        st.caps[key], st.ncaps = cap, st.ncaps + 1
      end
    end
    if cap then
      worst = math.max(worst, cap.ms)
      for _, s in ipairs(cap.segs) do
        segs[#segs + 1] = { dst + s[1], s[2], s[3], s[4], s[5], #segs }
      end
    end
    for _, s in ipairs(marks(src, g.row, r)) do
      segs[#segs + 1] = { dst + s[1], s[2], s[3], s[4], s[5], #segs }
    end
    vim.list_extend(lines, r)
    dst = dst + #r
  end
  st.slow = worst > M.SLOW_MS and worst or nil
  if late and S.late then
    S.late()
  end
  -- Set the display policy before exposing any text, including when reusing another file's scratch buffer.
  vim.b[buf].slop_context_source = src
  vim.b[buf].slop_secret_path = require("slop.core.secrets").effective_path(src)
  api.nvim_buf_clear_namespace(buf, ns(), 0, -1)
  api.nvim_buf_set_lines(buf, 0, -1, false, lines)
  set_option("tabstop", vim.bo[src].tabstop, { buf = buf })
  set_option("vartabstop", vim.bo[src].vartabstop, { buf = buf })
  apply(buf, segs)
  if not cfg.separator then
    bottom(buf, #lines - 1)
  end
end

--- Fill the gutter float buffer: the number / sign columns of the context rows.
---@param st slop.context.WinState
---@param win integer
---@param groups slop.context.Group[]
---@param cursor integer
---@param width integer
local function fill_gutter(st, win, groups, cursor, width)
  local cfg = assert(S.cfg)
  if not valid_buf(st.gbuf) then
    st.gbuf = scratch()
  end
  local gbuf = st.gbuf ---@cast gbuf integer
  local glines, ghls = {}, {}
  for _, g in ipairs(groups) do
    for lnum = g.row + 1, g.row + g.rows do
      local text, hls = gutter_line(win, lnum, cursor, width)
      glines[#glines + 1] = text
      ghls[#glines] = hls
    end
  end
  api.nvim_buf_clear_namespace(gbuf, ns(), 0, -1)
  api.nvim_buf_set_lines(gbuf, 0, -1, false, glines)
  for row, hls in pairs(ghls) do
    for _, h in ipairs(hls) do
      pcall(api.nvim_buf_set_extmark, gbuf, ns(), row - 1, h[1], { end_col = h[2], hl_group = h[3] })
    end
  end
  if not cfg.separator then
    bottom(gbuf, #glines - 1)
  end
end

--- Draw `groups` over `win`. The two floats are redrawn independently, each only when what it shows changed: a
--- cursor move with 'relativenumber' changes the numbers, not the text (and not its highlights).
---@param win integer
---@param info vim.fn.getwininfo.ret.item
---@param groups slop.context.Group[]
---@param height integer
---@param force? boolean|string  true: redraw and copy the captures again; "soft": redraw with the captures kept
local function draw(win, info, groups, height, force)
  local cfg = assert(S.cfg)
  local src = info.bufnr
  local width = info.width - info.textoff
  if width <= 0 then
    M.close(win)
    return
  end
  local gutter = cfg.line_numbers and info.textoff > 0
  local cursor = api.nvim_win_get_cursor(win)[1]
  local lc = leftcol(win)
  local st = S.wins[win]
  if not st then
    st = { groups = {} }
    S.wins[win] = st
  end
  st.groups = groups
  st.cursor, st.tick = cursor, api.nvim_buf_get_changedtick(src)
  st.winline = vim.fn.winline()

  -- the text is part of the key, not the buffer's changedtick: typing below the headers changes neither float
  local rows, shape, text = {}, {}, {}
  for i, g in ipairs(groups) do
    rows[i] = api.nvim_buf_get_lines(src, g.row, g.row + g.rows, false)
    shape[i] = g.row .. "+" .. g.rows
    text[i] = table.concat(rows[i], "\n")
  end
  local layout = table.concat({ src, height, info.textoff, tostring(cfg.separator), table.concat(shape, ",") }, ":")
  local conf = {
    relative = "win",
    win = win,
    row = 0,
    col = info.textoff,
    width = width,
    height = height,
    focusable = false,
    zindex = cfg.zindex,
    border = border(cfg),
  }

  -- text
  local tkey = table.concat({ layout, width, lc, vim.bo[src].tabstop, table.concat(text, "\n") }, ":")
  if force or st.tkey ~= tkey or not valid_win(st.fwin) then
    st.tkey = nil
    fill_text(st, src, groups, rows, force)
    st.fwin = place(
      st.fwin,
      st.buf,
      conf,
      "Normal:SlopContext,NormalNC:SlopContext,EndOfBuffer:SlopContext,FloatBorder:SlopContextSeparator"
    )
    if not st.fwin then
      M.close(win)
      return
    end
    local fo = { win = st.fwin }
    set_option("list", vim.wo[win].list, fo)
    set_option("listchars", vim.wo[win].listchars, fo)
    api.nvim_win_call(st.fwin, function()
      vim.fn.winrestview({ topline = 1, lnum = 1, col = 0, leftcol = lc })
    end)
    st.tkey = tkey
  end

  -- gutter
  if not gutter then
    if close_win(st.gwin) then
      st.gwin = nil
    end
    st.gkey, st.first_rel = nil, nil
    return
  end
  local moving = vim.wo[win].relativenumber or vim.wo[win].statuscolumn ~= ""
  st.first_rel = moving and relnum(win, groups[1].row + 1, cursor) or nil
  local gkey = layout .. ":" .. (moving and cursor or "") .. ":" .. (st.first_rel or "")
  if force or st.gkey ~= gkey or not valid_win(st.gwin) then
    st.gkey = nil
    fill_gutter(st, win, groups, cursor, info.textoff)
    conf.col, conf.width = 0, info.textoff
    st.gwin = place(
      st.gwin,
      st.gbuf,
      conf,
      "Normal:SlopContextLineNumber,NormalNC:SlopContextLineNumber,EndOfBuffer:SlopContextLineNumber,"
        .. "FloatBorder:SlopContextSeparator"
    )
    st.gkey = st.gwin and gkey or nil
  end
end

--- Typing an unfinished `if ... then` can turn an enclosing Lua function into an ERROR. Keep only unchanged
--- headers inside that error, while still typing on the same line or adding a line. pick() reapplies the
--- current screen and cursor limits. Navigation always uses the parser's actual scopes.
---@param win integer
---@param cands slop.context.Candidate[]
---@param first integer
local function recover(win, cands, first)
  local st = S.wins[win]
  local src = api.nvim_win_get_buf(win)
  if not st or st.src ~= src or not st.tkey or not valid_win(st.fwin) or not valid_buf(st.buf) then
    return
  end
  local cursor = api.nvim_win_get_cursor(win)[1]
  if cursor ~= st.cursor and (cursor - 1 ~= st.cursor or api.nvim_buf_get_changedtick(src) == st.tick) then
    return
  end
  local present = {}
  for _, c in ipairs(cands) do
    present[c.row] = true
  end
  local offset = 0
  for _, g in ipairs(st.groups) do
    local last = g.row + g.rows
    if last > cursor - 1 then
      break
    end
    if g.row >= first and not present[g.row] then
      local old = api.nvim_buf_get_lines(st.buf, offset, offset + g.rows, false)
      if not vim.deep_equal(old, api.nvim_buf_get_lines(src, g.row, last, false)) then
        break
      end
      cands[#cands + 1] = { row = g.row, col = g.col, last = last - 1 }
    end
    offset = offset + g.rows
  end
  table.sort(cands, function(a, b)
    return a.row < b.row
  end)
end

--- The parse an update waited for is done: update (once, however many updates waited).
local function parsed()
  if S.announced then
    return
  end
  S.announced = true
  vim.schedule(function()
    S.announced = false
    if S.cfg and S.pending then
      M.update()
    end
  end)
end

--- While a command line is typed Neovim draws the windows only when the command line asks for it ('incsearch'
--- does, before CmdlineChanged): a float changed from there would show on the next key at the earliest.
local function show_now()
  if api.nvim_get_mode().mode:sub(1, 1) == "c" then
    if not pcall(api.nvim__redraw, { flush = true }) then
      pcall(vim.cmd, "redraw")
    end
  end
end

local update

--- Recompute and redraw the context of `win` (default: current window).
---@param win? integer
---@param force? boolean|string  redraw even when nothing changed: true = the highlights may have (the treesitter
---  captures are copied again), "soft" = only the extmark highlights may have
---@param sync? boolean  parse an outdated tree now instead of in the background (see scopes.parser)
function M.update(win, force, sync)
  update(win, force, sync)
  show_now()
end

---@param win? integer
---@param force? boolean|string
---@param sync? boolean
function update(win, force, sync)
  local current = api.nvim_get_current_win()
  sweep(current)
  if win and win ~= 0 and win ~= current then
    return
  end
  win = current
  if M.hidden(win) then
    M.close(win)
    return
  end
  local cfg = assert(S.cfg)
  local info = vim.fn.getwininfo(win)[1]
  if not info then
    return
  end
  local st = S.wins[win]
  if st and st.src ~= info.bufnr then
    M.close(win) -- a buffer switch without BufLeave: never carry its header across an async parse
  end
  local pending = S.pending
  S.pending = nil
  if pending and pending.win == win and pending.buf == info.bufnr then
    -- the update that waited for the parse wanted this much (true beats "soft")
    force = (force == true or pending.force == true) and true or force or pending.force
  end
  local limit = info.height - 1 - (cfg.separator and 1 or 0)
  local ok, groups, height = pcall(scopes().compute, win, cfg, limit, not sync and parsed or nil, recover)
  if not ok then
    log().debug("compute: %s", groups)
    M.close(win)
    return
  end
  if win ~= api.nvim_get_current_win() or info.bufnr ~= api.nvim_get_current_buf() then
    M.close(win)
    return
  end
  if groups == false then
    -- the buffer is being parsed: what is shown stays (while typing in a scope its context does not change),
    -- unless it would cover the cursor line now
    S.pending = { win = win, buf = info.bufnr, force = force }
    if st and valid_win(st.fwin) and api.nvim_win_get_height(st.fwin) > height then
      M.close(win)
    end
    return
  end
  if not groups or height == 0 then
    M.close(win)
    if groups and st and st.src == info.bufnr then
      -- A closed fold can leave no space at all (e.g. with a separator). Notice it reopening, too.
      st.winline = vim.fn.winline()
      st.cursor, st.tick = api.nvim_win_get_cursor(win)[1], api.nvim_buf_get_changedtick(st.src)
    end
    return
  end
  S.drawing = true
  local dok, err = pcall(draw, win, info, groups, height, force)
  S.drawing = false
  if not dok then
    log().debug("draw: %s", err)
    M.close(win)
  end
end

--- Context groups currently shown over `win`.
---@param win? integer
---@return slop.context.Group[]
function M.groups(win)
  win = (win == nil or win == 0) and api.nvim_get_current_win() or win
  local st = S.wins[win]
  if not st or win ~= api.nvim_get_current_win() or st.src ~= api.nvim_get_current_buf() then
    return {}
  end
  return valid_win(st.fwin) and st.groups or {}
end

--- Leading + trailing throttle of M.update(current window): runs at once unless it ran within THROTTLE_MS, else
--- once at the end of the interval. The last request always runs.
function M.request()
  local timer = S.timer
  if timer and timer:is_active() then
    return
  end
  local now = uv.now()
  local wait = S.last + M.THROTTLE_MS - now
  -- After a text change never at once: a typed character asks twice (CursorMovedI, TextChangedI) and the tree is
  -- outdated until the redraw that follows, in which the highlighter starts parsing. One update per key, after it.
  local buf = api.nvim_get_current_buf()
  local tick = api.nvim_buf_get_changedtick(buf)
  if S.seen_buf == buf and S.seen_tick ~= tick then
    wait = math.max(wait, M.THROTTLE_MS)
  end
  S.seen_buf, S.seen_tick = buf, tick
  if wait <= 0 then
    S.last = now
    M.update()
    return
  end
  if not timer then
    timer = assert(uv.new_timer())
    S.timer = timer
  end
  timer:start(
    wait,
    0,
    vim.schedule_wrap(function()
      S.last = uv.now()
      if S.cfg then
        M.update()
      end
    end)
  )
end

-- Lifecycle ------------------------------------------------------------------------------------

---@param enabled boolean
function M.set_enabled(enabled)
  S.enabled = enabled
  if enabled then
    M.update()
  else
    M.close_all()
  end
end

---@param cfg table
function M.start(cfg)
  S.cfg = cfg
  local util = require("slop.core.util")
  local group = util.augroup("context")
  local function au(events, fn, opts)
    api.nvim_create_autocmd(
      events,
      vim.tbl_extend("force", { group = group, desc = "slop: context", callback = fn }, opts or {})
    )
  end
  au({ "CursorMoved", "CursorMovedI", "WinScrolled" }, function()
    M.request()
  end)
  au({ "TextChanged", "TextChangedI" }, function()
    M.request()
    if S.recolor then
      S.recolor()
    end
  end)
  au({ "BufEnter", "WinEnter", "WinResized", "VimResized", "BufReadPost", "BufNewFile", "InsertLeave" }, function()
    vim.schedule(M.request)
  end)
  -- 'incsearch' moves the view (and the cursor, to the match) while a pattern is typed, without CursorMoved or
  -- WinScrolled: the float kept the header of the function the search started in over the previewed text
  au({ "CmdlineChanged", "CmdlineLeave" }, function()
    vim.schedule(M.request)
  end, { pattern = { "/", "\\?" } })
  local function forced()
    vim.schedule(function()
      if S.cfg then
        M.update(nil, true)
      end
    end)
  end
  -- FileType: the parser / treesitter highlighter usually starts there, after the first BufEnter
  au("FileType", forced)
  -- A rename can put a displayed header under a new cloak rule. Retag the scratch buffer immediately,
  -- even when the next parse will take several frames. A buffer-local toggle also changes its masks.
  local function invalidate_masks(src)
    for _, st in pairs(S.wins) do
      if (not src or st.src == src) and valid_buf(st.buf) and valid_buf(st.src) then
        vim.b[st.buf].slop_secret_path = require("slop.core.secrets").effective_path(st.src)
        st.tkey = nil
        if valid_win(st.fwin) then
          pcall(api.nvim__redraw, { win = st.fwin, valid = false, flush = false })
        end
      end
    end
    vim.schedule(M.request)
  end
  au("BufFilePost", function(ev)
    invalidate_masks(ev.buf)
  end)
  au("User", function(ev)
    invalidate_masks(ev.data and ev.data.buf)
  end, { pattern = "SlopCloakToggled" })

  -- Closing a fold can move the cursor on screen without moving it in the buffer or scrolling the window.
  -- `zE` doesn't change an option, and on 0.12.0 `zM` and `zR` don't fire OptionSet either.
  local fold_pending, after_z = false, false
  local function folds_changed()
    if fold_pending then
      return
    end
    fold_pending = true
    vim.schedule(function()
      fold_pending = false
      if S.cfg then
        local st = S.wins[api.nvim_get_current_win()]
        if st then
          st.gkey = nil -- a statuscolumn may also draw the fold itself
        end
        M.update()
      end
    end)
  end
  vim.on_key(function(key)
    if after_z then
      after_z = false
      if key:match("^[aAcCdDEfFimMnNoOrRvxX]$") then
        folds_changed()
      end
    elseif key == "z" and S.enabled and api.nvim_get_mode().mode:match("^[nvV\22]") then
      after_z = true
    end
  end, ns())
  au("OptionSet", function()
    if not S.drawing and api.nvim_win_get_config(0).relative == "" then
      folds_changed()
    end
  end, { pattern = { "foldenable", "foldlevel", "foldmethod", "foldexpr", "foldminlines", "foldnestmax" } })
  -- :foldclose, :foldopen and fold-column clicks need not change an option, topline or cursor position.
  -- Sample only the screen row and (for a moving gutter) one relative number. Never parse on an idle check.
  au("SafeState", function()
    local win = api.nvim_get_current_win()
    local st = S.wins[win]
    if fold_pending or S.drawing or (S.timer and S.timer:is_active()) then
      return
    end
    if not st or not st.winline or st.src ~= api.nvim_get_current_buf() then
      return
    end
    local cursor = api.nvim_win_get_cursor(win)[1]
    if cursor ~= st.cursor or st.tick ~= api.nvim_buf_get_changedtick(st.src) then
      return
    end
    local first = st.groups[1]
    if
      vim.fn.winline() ~= st.winline
      or (st.first_rel and first and relnum(win, first.row + 1, cursor) ~= st.first_rel)
    then
      st.winline = nil -- disarm until the next completed update, including while a parse is pending
      folds_changed()
    end
  end)
  -- skip draw()'s own option writes on the floats: each one would schedule another forced draw, which
  -- writes them again (an endless, growing loop that starves vim.wait, e.g. conform's format-on-save).
  -- Floats never get a context, so options set on one (progress, pickers, ...) are skipped too: during
  -- OptionSet the current window is the one whose option changed.
  au("OptionSet", function()
    if not S.drawing and api.nvim_win_get_config(0).relative == "" then
      forced()
    end
  end, {
    pattern = {
      "number",
      "relativenumber",
      "numberwidth",
      "signcolumn",
      "foldcolumn",
      "statuscolumn",
      "list",
      "listchars",
      "tabstop",
      "vartabstop",
      "wrap",
    },
  })
  au({ "BufLeave", "WinLeave" }, function()
    S.pending = nil
    M.close(api.nvim_get_current_win())
  end)
  au("WinClosed", function(ev)
    local w = tonumber(ev.match)
    if not w then
      return
    end
    if S.wins[w] then
      M.free(w)
      return
    end
    if S.closing then
      return
    end
    -- one of the floats, closed from outside (`:only`, <C-w>o, a "close all floats" mapping): nothing else would
    -- bring the context back before the cursor moves
    for _, st in pairs(S.wins) do
      if st.fwin == w or st.gwin == w then
        vim.schedule(M.request)
        return
      end
    end
  end)
  S.tokens = S.tokens or util.debounce(function()
    if S.cfg then
      M.update(nil, "soft")
    end
  end, 100)
  -- highlight extmarks of the source rows that change without a text change (the redraw key would skip them)
  au({ "LspTokenUpdate", "DiagnosticChanged" }, function(ev)
    if ev.buf == api.nvim_get_current_buf() then
      S.tokens()
    end
  end)
  -- a text change elsewhere can change how a shown header is highlighted (an unclosed string or comment above
  -- it): its captures are copied again once typing pauses, unless that copy is slow (see M.SLOW_MS)
  S.recolor = S.recolor
    or util.debounce(function()
      local st = S.wins[api.nvim_get_current_win()]
      if S.cfg and st and valid_win(st.fwin) and not st.slow then
        M.update(nil, true)
      end
    end, M.RECOLOR_MS)
  S.late = S.late
    or util.debounce(function()
      if S.cfg then
        M.update(nil, "soft")
      end
    end, M.SLOW_PAUSE_MS)
  vim.schedule(function()
    if S.cfg then
      M.update()
    end
  end)
end

---@param cfg table
function M.reconfigure(cfg)
  S.cfg = cfg
  for _, st in pairs(S.wins) do
    st.tkey, st.gkey = nil, nil
  end
  M.update()
end

function M.stop()
  vim.on_key(nil, ns())
  for _, win in ipairs(vim.tbl_keys(S.wins)) do
    M.free(win)
  end
  if S.timer then
    S.timer:stop()
    if not S.timer:is_closing() then
      S.timer:close()
    end
    S.timer = nil
  end
  for _, name in ipairs({ "tokens", "recolor", "late" }) do
    if S[name] then
      S[name]:close()
      S[name] = nil
    end
  end
  pcall(api.nvim_del_augroup_by_name, "slop.context")
  S.cfg, S.enabled, S.last = nil, true, 0
  S.seen_buf, S.seen_tick, S.pending = nil, nil, nil
end

return M
