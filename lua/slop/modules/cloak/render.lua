--- cloak: on-screen masking via a decoration provider (drawn rows only, no flash on open/paste/reload). Marks are
--- made in on_line, which runs for the rows Neovim draws: on_win's row range spans closed folds (100k rows after
--- `zM`), on_line gets a closed fold's first line only, the one its fold line shows.
---
--- overlay (default): ephemeral `virt_text_pos = "overlay"` marks created inside the redraw that shows the
---   text; masks are sized by display width (tabs, wide chars). Windows get local 'nowrap' (an overlay cannot
---   cover continuation rows), restored when the buffer is uncloaked. While a window wraps anyway (its first
---   frame when it got the buffer without autocommands, `nowrap = false`), a line longer than the window is
---   masked with one overlay per character.
--- conceal: persistent `conceal = ""` + inline virt_text marks reconciled for the drawn rows (ephemeral
---   inline virt_text does not render), windows get conceallevel=2 / concealcursor=nvic (restored later).
---   Until a window has both options (it got the buffer without BufWinEnter), overlay masks are drawn.
--- Both modes give windows a local foldtext="" (fold lines are drawn with their masks) and turn 'inccommand'
--- off while a ":" command is typed over a masked buffer (the live preview shows substituted text).
---
--- Display state: a global flag plus a per-buffer override (vim.b.slop_cloak_enabled). It never affects
--- core.secrets redaction (computed from text by the provider registered in init.lua).
local M = {}

local api = vim.api

---@class slop.cloak.BufState
---@field path string
---@field rules slop.cloak.Rule[]
---@field keys? table<integer, slop.secrets.Span[]>
---@field multiline? "shell"|"dotenv"  a quoted assignment may continue on the next line
---@field display boolean        display providers of core.secrets may add spans
---@field has_spans? boolean     a span was drawn (display-only buffers get side effects only then)
---@field tick integer
---@field tabs? string           display width settings the row cache was computed with
---@field ts? integer
---@field vts? integer[]
---@field ctl? boolean           tabs are drawn as ^I or <09> ('list' without "tab:" in 'listchars')
---@field rows table<integer, slop.cloak.RowSpan[]>
---@field drawn table<integer, string>  conceal mode: row -> key of what is drawn

---@class slop.cloak.RowSpan
---@field col integer
---@field end_col integer
---@field text string      the mask
---@field width integer    display width of the masked text
---@field vcol integer     screen column the masked text starts at
---@field pieces? {[1]: integer, [2]: string}[]  { col, mask } per character, for windows that wrap

local S = {
  cfg = nil, ---@type table?
  ---@type fun(path: string): slop.cloak.Rule[]
  rules = function()
    return {}
  end,
  global = true,
  bufs = {}, ---@type table<integer, slop.cloak.BufState|false>
  bufs_key = {}, ---@type table<integer, string>  what an entry was computed for (see buf_state())
  reveal = {}, ---@type table<integer, {buf: integer, srow: integer, erow: integer, ids: integer[]}>
  saved = {}, ---@type table<integer, table<integer, table<string, any>>>  win -> buf -> options (empty = restored)
  --- buf -> option -> cloak set it to `to` in place of the user's `from` (other windows may copy `to` along with the
  --- buffer, see apply_win)
  orig = {}, ---@type table<integer, table<string, {from: any, to: any}>>
  completion = {}, ---@type table<integer, boolean>  buffers whose completion we disabled
  unlisted = {}, ---@type table<integer, boolean>  nobuflisted: buffer -> it was listed before
  split_src = nil, ---@type integer?  window being split (WinNewPre)
  icm = nil, ---@type string?  'inccommand' saved while a ":" cmdline is open over a masked buffer
  leave_au = nil, ---@type integer?  cloak_on_leave autocmd
  fallback_path = nil, ---@type fun(win: integer, buf: integer): string?
  ns = nil, ---@type integer?
  ns_conceal = nil, ---@type integer?
  active = false,
}

M._state = S

local function ns()
  S.ns = S.ns or require("slop.core.util").ns("cloak")
  return S.ns
end

local function ns_conceal()
  S.ns_conceal = S.ns_conceal or require("slop.core.util").ns("cloak.conceal")
  return S.ns_conceal
end

local function render_mode()
  return S.cfg and S.cfg.render or "overlay"
end

--- Cells of a tab at screen column `vcol` ('vartabstop' wins over 'tabstop', as in Vim's tabstop_padding()).
---@param vcol integer
---@param ts integer
---@param vts? integer[]
---@param ctl? boolean
---@return integer
local function tab_width(vcol, ts, vts, ctl)
  if ctl then
    return vim.o.display:find("uhex", 1, true) and 4 or 2
  end
  if not vts or #vts == 0 or vts[1] == 0 then -- 'vartabstop' accepts "0" to use 'tabstop'
    ts = ts > 0 and ts or 8
    return ts - (vcol % ts)
  end
  local stop = 0
  for _, w in ipairs(vts) do
    stop = stop + w
    if stop > vcol then
      return stop - vcol
    end
  end
  local last = vts[#vts]
  return last - ((vcol - stop) % last)
end

--- Display width of text without tabs. An invalid byte is drawn as <xx>, and what follows it starts a new character
--- (a combining character gets a cell of its own there), which strdisplaywidth() of the whole text does not count.
---@param text string
---@return integer
local function text_width(text)
  if not text:find("[\128-\255]") then
    return vim.fn.strdisplaywidth(text)
  end
  local w, from, i, n = 0, 1, 1, #text
  while i <= n do
    if text:byte(i) < 0x80 then
      i = i + 1
    else
      local last = vim.str_utf_end(text, i)
      if last == 0 then -- a lone byte: invalid
        if i > from then
          w = w + vim.fn.strdisplaywidth(text:sub(from, i - 1))
        end
        w = w + vim.fn.strdisplaywidth(text:sub(i, i))
        from = i + 1
      end
      i = i + last + 1
    end
  end
  if from <= n then
    w = w + vim.fn.strdisplaywidth(text:sub(from))
  end
  return w
end

--- Display width of `s` starting at screen column `vcol`: tabs expand per 'tabstop'/'vartabstop' (`ctl`: they are
--- drawn as ^I or <09>), the rest as Neovim draws it (wide chars, ^X for control chars, <xx> for invalid bytes;
--- nvim_strwidth() says 1 for ^X).
---@param s string
---@param vcol integer
---@param ts integer
---@param vts? integer[]
---@param ctl? boolean
---@return integer
function M.width(s, vcol, ts, vts, ctl)
  if not s:find("[\t\128-\255%c]") then
    return #s
  end
  local w = 0
  for text, tab in s:gmatch("([^\t]*)(\t?)") do
    if text ~= "" then
      w = w + text_width(text)
    end
    if tab ~= "" then
      w = w + tab_width(vcol + w, ts, vts, ctl)
    end
  end
  return w
end

--- The characters of `s` as Neovim draws them (a base character with what combines with it), each with its byte
--- offset in `s` and its display width at screen column `vcol`.
---@param s string
---@param vcol integer
---@param ts integer
---@param vts? integer[]
---@param ctl? boolean
---@return {[1]: integer, [2]: integer}[]
local function chars_of(s, vcol, ts, vts, ctl)
  local out, w = {}, 0
  local function add(off, cw)
    out[#out + 1] = { off, cw }
    w = w + cw
  end
  --- A stretch without tabs and invalid bytes.
  local function run(off, text)
    if not text:find("[\128-\255%c]") then
      for i = 0, #text - 1 do
        add(off + i, 1)
      end
      return
    end
    for _, ch in ipairs(vim.fn.split(text, "\\zs")) do
      add(off, vim.fn.strdisplaywidth(ch))
      off = off + #ch
    end
  end
  local pos = 0
  for text, tab in s:gmatch("([^\t]*)(\t?)") do
    local from, i, n = 1, 1, #text
    while i <= n do
      local last = text:byte(i) < 0x80 and -1 or vim.str_utf_end(text, i)
      if last == 0 then -- an invalid byte: <xx>
        if i > from then
          run(pos + from - 1, text:sub(from, i - 1))
        end
        add(pos + i - 1, vim.fn.strdisplaywidth(text:sub(i, i)))
        from = i + 1
      end
      i = i + math.max(last, 0) + 1
    end
    if from <= n then
      run(pos + from - 1, text:sub(from))
    end
    pos = pos + n
    if tab ~= "" then
      add(pos, tab_width(vcol + w, ts, vts, ctl))
      pos = pos + 1
    end
  end
  return out
end

--- The screen cells of a mask text. A wide character takes two: its second one is "", and `half` has what to draw in
--- one of its cells alone ("*" for a mask character, a blank for padding or a prefix).
---@param text string
---@return string[] cells, table<integer, string> half
local function cells_of(text)
  local out, half = {}, {}
  if not text:find("[\128-\255%c]") then
    for i = 1, #text do
      out[i] = text:sub(i, i)
    end
    return out, half
  end
  local char = S.cfg and S.cfg.cloak_character
  for _, ch in ipairs(vim.fn.split(text, "\\zs")) do
    out[#out + 1] = ch
    for _ = 2, vim.fn.strdisplaywidth(ch) do
      half[#out], half[#out + 1] = ch == char and "*" or " ", ch == char and "*" or " "
      out[#out + 1] = ""
    end
  end
  return out, half
end

--- Neovim anchors an overlay whose start scrolled off the left at the first visible cell. Remove the
--- invisible cells too, or the end of the overlay covers the public text that follows the secret.
local function visible_mask(s, leftcol)
  local skip = math.max(0, leftcol - s.vcol)
  if skip >= s.width then
    return nil
  end
  local text = s.text
  local pad = s.width - api.nvim_strwidth(text) -- exact conceal masks used as overlays during the first frame
  if pad > 0 then
    text = text .. (" "):rep(pad)
  end
  if skip == 0 then
    return text
  elseif not text:find("[\128-\255%c]") then
    return text:sub(skip + 1)
  end
  local cells, half = cells_of(text)
  local first = skip + 1
  return (cells[first] == "" and half[first] or "") .. table.concat(cells, "", first)
end

--- A span's mask as one overlay per character of the masked text. An overlay ends with its screen row: in a window
--- that wraps, a single one leaves the rows below the first unmasked.
---@param line string
---@param s slop.cloak.RowSpan
---@param st slop.cloak.BufState
---@return {[1]: integer, [2]: string}[]  { col, text }
local function pieces(line, s, st)
  local cells, half = cells_of(s.text)
  local out, c = {}, 1 -- c: the next mask cell
  local ts = st.ts or 8
  for _, ch in ipairs(chars_of(line:sub(s.col + 1, s.end_col), s.vcol, ts, st.vts, st.ctl)) do
    local w = ch[2]
    if w > 0 then
      local t = {}
      for k = c, c + w - 1 do
        local cell = cells[k]
        if cell == nil then
          cell = " " -- no mask left (conceal-mode masks are exact)
        elseif (cell == "" and k == c) or (cell ~= "" and cells[k + 1] == "" and k == c + w - 1) then
          cell = half[k] -- one cell of a wide mask character: the other one belongs to the next overlay
        end
        t[#t + 1] = cell
      end
      out[#out + 1] = { s.col + ch[1], table.concat(t) }
      c = c + w
    end
  end
  -- a mask longer than the value (cloak_length, a `replace` prefix) goes on after its last character
  if #out > 0 and cells[c] then
    local rest = table.concat(cells, "", c)
    out[#out][2] = out[#out][2] .. (cells[c] == "" and half[c] or "") .. rest
  end
  return out
end

--- Tab settings of a buffer, plus a key for options that change cell widths without an edit.
---@param buf integer
---@return integer ts, integer[]? vts, string key
local function tabs_of(buf)
  local ts, vts = vim.bo[buf].tabstop, vim.bo[buf].vartabstop
  local list = vts ~= "" and vim.tbl_map(tonumber, vim.split(vts, ",", { plain = true })) or nil
  return ts, list, ts .. "|" .. vts .. "|" .. vim.o.ambiwidth .. "|" .. vim.o.display
end

--- Mask text for a span (cloak.nvim determine_replacement, by display width).
---@param prefix string
---@param width integer  display width of the masked text
---@param exact boolean  conceal mode: no padding, cloak_length exact
---@return string
function M.mask(prefix, width, exact)
  local cfg = S.cfg or {}
  local char = cfg.cloak_character or "*"
  local cw = math.max(api.nvim_strwidth(char), 1)
  local pw = api.nvim_strwidth(prefix)
  local n = cfg.cloak_length and tonumber(cfg.cloak_length) or nil
  local count = n and math.max(math.floor(n), 0) or math.max(math.floor((width - pw) / cw), 0)
  local s = prefix .. char:rep(count)
  if not exact then
    local rest = width - api.nvim_strwidth(s)
    if rest > 0 then
      s = s .. (" "):rep(rest)
    end
  end
  return s
end

-- Buffer state ---------------------------------------------------------------------------------

local function has_display_providers()
  for _, p in ipairs(require("slop.core.secrets").providers()) do
    if p.display then
      return true
    end
  end
  return false
end

---@param buf integer
---@param win? integer
---@return string
local function path_of(buf, win)
  local p = vim.b[buf].slop_secret_path
  if type(p) == "string" and p ~= "" then
    return p
  end
  local name = api.nvim_buf_get_name(buf)
  if name == "" and win and S.fallback_path then
    local ok, fp = pcall(S.fallback_path, win, buf)
    if ok and type(fp) == "string" then
      return fp
    end
  end
  return name
end

--- Cloak state of a buffer, nil when no rule applies. Recomputed when the effective path changes, and when a
--- secrets provider is registered or unregistered (a display provider may come late).
---@param buf integer
---@param win? integer
---@return slop.cloak.BufState?
function M.buf_state(buf, win)
  if not api.nvim_buf_is_valid(buf) then
    S.bufs[buf] = nil
    return nil
  end
  local path = path_of(buf, win)
  local key = require("slop.core.secrets").generation() .. "\0" .. path
  local patterns = require("slop.modules.cloak.patterns")
  local keys = patterns.private_keys(buf, path, S.cfg)
  local st = S.bufs[buf]
  if st ~= nil and S.bufs_key[buf] == key and (st and st.keys or nil) == keys then
    return st or nil
  end
  -- An unnamed buffer's fallback path (fzf-lua preview) needs a window. A window-less lookup (apply_buf,
  -- is_cloaked) would read "" and clobber what on_win found, rebuilding the state on every redraw.
  if st and win == nil and path == "" and st.path ~= "" then
    return st or nil
  end
  S.bufs_key[buf] = key
  local rules = path ~= "" and S.rules(path) or {}
  local display = path ~= "" and has_display_providers()
  if #rules == 0 and not display and not keys then
    S.bufs[buf] = false
    return nil
  end
  st = {
    path = path,
    rules = rules,
    keys = keys,
    multiline = patterns.multiline(rules),
    display = display,
    tick = -1,
    rows = {},
    drawn = {},
  }
  S.bufs[buf] = st
  return st
end

--- Is the buffer cloaked (a rule applies) — regardless of display state?
---@param buf integer
---@return boolean
function M.is_cloaked(buf)
  local st = M.buf_state(buf)
  return st ~= nil and (#st.rules > 0 or st.keys ~= nil)
end

--- Display state of a buffer (global flag, per-buffer override).
---@param buf? integer
---@return boolean
function M.is_enabled(buf)
  buf = (buf == nil or buf == 0) and api.nvim_get_current_buf() or buf
  -- A pinned Context header is a copy of the source, including its per-buffer display override.
  local src = api.nvim_buf_is_valid(buf) and vim.b[buf].slop_context_source
  if type(src) == "number" and api.nvim_buf_is_valid(src) then
    buf = src
  end
  local o = api.nvim_buf_is_valid(buf) and vim.b[buf].slop_cloak_enabled
  if o == true or o == false then
    return o
  end
  return S.global
end

local function shown(buf, st)
  return st ~= nil and M.is_enabled(buf)
end

--- Window options, completion and listing only change where something is masked: a cloak rule applies, or a
--- display provider produced a span (one display provider must not touch every buffer).
---@param buf integer
---@param st slop.cloak.BufState?
---@return boolean
local function affected(buf, st)
  if not shown(buf, st) then
    return false
  end
  ---@cast st slop.cloak.BufState
  -- The shell builtin covers ordinary scripts too. Leave those alone until a credential is drawn;
  -- an explicit nobuflisted policy still protects hidden buffers before any of their rows are drawn.
  local shell_only = #st.rules == 1 and st.multiline == "shell" and not S.cfg.nobuflisted
  return (#st.rules > 0 and not shell_only) or st.keys ~= nil or st.has_spans == true
end

--- Spans (with mask text) of one row, cached per changedtick.
---@param buf integer
---@param st slop.cloak.BufState
---@param row integer
---@param line string
local function row_spans(buf, st, row, line)
  local cached = st.rows[row]
  if cached then
    return cached
  end
  local cfg = S.cfg or {}
  local spans = require("slop.modules.cloak.patterns").compute(st.rules, { line }, row, cfg, buf, st.keys)
  if st.display then
    local extra = require("slop.core.secrets").spans(st.path, { line }, row, { display = true })
    for _, e in ipairs(extra) do
      spans[#spans + 1] = { row = row, col = e.col, end_col = e.end_col, prefix = "" }
    end
    if #extra > 0 then
      table.sort(spans, function(a, b)
        return a.col < b.col
      end)
      local merged = {}
      for _, s in ipairs(spans) do
        local last = merged[#merged]
        if last and s.col < last.end_col then
          last.end_col = math.max(last.end_col, s.end_col)
        else
          merged[#merged + 1] = s
        end
      end
      spans = merged
    end
  end
  local ts, vts, ctl = st.ts or vim.bo[buf].tabstop, st.vts, st.ctl
  local exact = render_mode() == "conceal"
  local out = {}
  local col, cells = 0, 0
  for _, s in ipairs(spans) do
    local ec = math.min(s.end_col, #line)
    if ec > s.col then
      local vcol = cells + M.width(line:sub(col + 1, s.col), cells, ts, vts, ctl)
      local w = M.width(line:sub(s.col + 1, ec), vcol, ts, vts, ctl)
      col, cells = ec, vcol + w
      out[#out + 1] = { col = s.col, end_col = ec, text = M.mask(s.prefix or "", w, exact), width = w, vcol = vcol }
    end
  end
  if #out > 0 then
    st.has_spans = true
  end
  st.rows[row] = out
  return out
end

local function revealed(win, buf, row)
  local r = S.reveal[win]
  return r ~= nil and r.buf == buf and row >= r.srow and row <= r.erow
end

local function revealed_any(buf, row)
  for win, r in pairs(S.reveal) do
    if r.buf == buf and row >= r.srow and row <= r.erow and api.nvim_win_is_valid(win) then
      return true
    end
  end
  return false
end

-- Decoration provider -------------------------------------------------------------------------

local schedule_win -- forward
local focused ---@type integer?  nil between WinLeave and WinEnter

-- A split copies its source's window-local overrides. Keep the corresponding user
-- values even for a :noautocmd split first discovered by the decoration provider.
local function inherit(win, src)
  local buf = api.nvim_win_get_buf(win)
  local orig = S.orig[buf]
  if not orig then
    return
  end
  local function source(w)
    local saved = S.saved[w] and S.saved[w][buf]
    if saved and next(saved) and api.nvim_win_is_valid(w) and api.nvim_win_get_buf(w) == buf then
      return saved
    end
  end
  local from = src and source(src)
  if not from then
    for _, w in ipairs(vim.fn.win_findbuf(buf)) do
      if w ~= win and w ~= focused then
        from = source(w)
        if from then
          break
        end
      end
    end
  end
  -- A preview can already have its own values. For inherited overrides, prefer
  -- the source's snapshot and fall back to orig if that window has closed.
  local copy = {}
  for opt in pairs(from or orig) do
    local cur = vim.wo[win][0][opt]
    if not orig[opt] or cur ~= orig[opt].to then
      copy[opt] = cur
    elseif from then
      copy[opt] = from[opt]
    else
      copy[opt] = orig[opt].from
    end
  end
  S.saved[win] = { [buf] = copy }
  return copy
end

---@class slop.cloak.Drawing
---@field buf integer
---@field st slop.cloak.BufState
---@field tick integer
---@field hl string
---@field conceal boolean        conceal marks (else overlays)
---@field wrap integer|false     overlays in a window that wraps: the width of its text area
---@field leftcol integer        cells scrolled off the left of this window

---@type table<integer, slop.cloak.Drawing>
local drawing = {} -- window -> what on_line draws for it in the current redraw

-- Editing an opening or closing delimiter changes masks on rows Neovim would otherwise leave untouched.
-- Invalidate synchronously, including when a previously ordinary buffer acquires its first key.
local watched = {}
local function watch(buf)
  if watched[buf] then
    return
  end
  watched[buf] = api.nvim_buf_attach(buf, false, {
    on_lines = function(_, b, tick, first, _, last)
      if not S.active then
        watched[b] = nil
        return true
      end
      M.end_reveal(nil, b) -- a row number may now refer to a different secret (e.g. after dd)
      local st = S.bufs[b]
      local keys = S.cfg.builtin_patterns and require("slop.core.secrets")._keys_changed(b, tick, first, last)
      if keys or (st and st.multiline) then
        if st and st.multiline then
          require("slop.modules.cloak.patterns").changed(b, tick, first)
        end
        if keys and render_mode() == "conceal" then
          api.nvim_buf_clear_namespace(b, ns_conceal(), 0, -1)
        end
        api.nvim__redraw({ buf = b, valid = false, flush = false })
        if st and st.keys then
          vim.schedule(function()
            if S.active and api.nvim_buf_is_valid(b) and not M.is_cloaked(b) then
              M.refresh(b) -- the last key is gone: restore completion and window options
            end
          end)
        end
      end
    end,
    on_reload = function()
      M.end_reveal(nil, buf)
    end,
    on_detach = function()
      M.end_reveal(nil, buf)
      watched[buf] = nil
    end,
  })
end

local function on_win(_, win, buf)
  drawing[win] = nil
  watch(buf)
  local st = M.buf_state(buf, win)
  if not shown(buf, st) then
    return false
  end
  if not S.saved[win] and S.orig[buf] then
    inherit(win, focused)
  end
  ---@cast st slop.cloak.BufState
  local tick = api.nvim_buf_get_changedtick(buf)
  local ts, vts, tabs = tabs_of(buf)
  -- 'list' without "tab:" in 'listchars' draws a tab as ^I (or <09> with 'display' containing uhex)
  local ctl = vim.wo[win].list and not ("," .. vim.wo[win].listchars):find(",tab:", 1, true)
  if ctl then
    tabs = tabs .. "|^I"
  end
  if st.tick ~= tick or st.tabs ~= tabs then
    -- Both overlay text and persistent inline marks depend on the display widths.
    st.tick, st.tabs, st.ts, st.vts, st.ctl, st.rows, st.drawn = tick, tabs, ts, vts, ctl, {}, {}
  end
  local conceal = render_mode() == "conceal" and vim.wo[win].conceallevel == 2 and vim.wo[win].concealcursor == "nvic"
  local info = not conceal and vim.fn.getwininfo(win)[1]
  drawing[win] = {
    buf = buf,
    st = st,
    tick = tick,
    hl = (S.cfg and S.cfg.highlight_group) or "SlopCloakMask",
    -- Without 'concealcursor' the cursor line shows both inline text and the original. A noautocmd
    -- preview only gets these options from schedule_win: draw overlays until then.
    conceal = conceal,
    -- overlays in a window that wraps (until schedule_win sets 'nowrap', or with `nowrap = false`): the width of
    -- its text area, beyond which a line needs one overlay per character
    wrap = not conceal and vim.wo[win].wrap and (info.width - info.textoff),
    leftcol = info and info.leftcol or 0,
  }
  if affected(buf, st) then
    schedule_win(win, buf)
  end
  -- the rows are drawn in on_line: on_win's top..bot spans closed folds (100k rows after `zM`), which are
  -- never drawn and must not be fetched or matched
  return true
end

--- Other decoration providers may run first. Share this redraw's masks so a background highlight
--- cannot reveal a hidden value through the overlay, regardless of provider order.
function M.masked_spans(win, buf, row, line)
  local d = drawing[win]
  if not d or d.buf ~= buf then
    return
  end
  local st = d.st
  local had = st.has_spans
  local spans = row_spans(buf, st, row, line)
  -- The first span of a display-only buffer also enables the window and completion safeguards.
  if not had and st.has_spans and affected(buf, st) then
    schedule_win(win, buf)
  end
  return spans
end

-- Keep CursorLine and Visual under ordinary masks. An overlapping highlight (e.g. a native
-- documentColor mark) can encode the masked value in its background, so cover it completely.
local function mask_mode(buf, row, s)
  local marks = api.nvim_buf_get_extmarks(buf, -1, { row, s.col }, { row, s.end_col - 1 }, {
    overlap = true,
    type = "highlight",
    limit = 1,
  })
  return #marks == 0 and "combine" or "replace"
end

local function on_line(_, win, buf, row)
  local d = drawing[win]
  if not d or d.buf ~= buf then
    return
  end
  local st = d.st
  local line = api.nvim_buf_get_lines(buf, row, row + 1, false)[1]
  if not line then
    return
  end
  if render_mode() == "conceal" then
    local nsc = ns_conceal()
    -- Inline text is buffer-wide. Remove it on the fallback frame too, or it pushes the
    -- original text past the end of the overlay in a new view of an already drawn buffer.
    local inline = d.conceal and not revealed_any(buf, row)
    local key = d.tick .. (inline and "" or "r") .. line
    if st.drawn[row] ~= key then
      st.drawn[row] = key
      for _, m in ipairs(api.nvim_buf_get_extmarks(buf, nsc, { row, 0 }, { row, -1 }, {})) do
        api.nvim_buf_del_extmark(buf, nsc, m[1])
      end
      if inline then
        for _, s in ipairs(M.masked_spans(win, buf, row, line)) do
          pcall(api.nvim_buf_set_extmark, buf, nsc, row, s.col, {
            end_col = s.end_col,
            conceal = "",
            virt_text = { { s.text, d.hl } },
            virt_text_pos = "inline",
            invalidate = true,
            undo_restore = false,
            priority = 200,
          })
        end
      end
    end
    if d.conceal then
      return
    end
  end
  if not revealed(win, buf, row) then
    local nso = ns()
    local spans = M.masked_spans(win, buf, row, line)
    -- a line that does not fit the window continues on the next screen row, where one overlay cannot follow
    local wraps = false
    if d.wrap and #spans > 0 then
      spans.line_width = spans.line_width or M.width(line, 0, st.ts or 8, st.vts, st.ctl)
      wraps = spans.line_width > d.wrap
    end
    for _, s in ipairs(spans) do
      local mode = mask_mode(buf, row, s)
      if wraps then
        s.pieces = s.pieces or pieces(line, s, st)
        for _, p in ipairs(s.pieces) do
          pcall(api.nvim_buf_set_extmark, buf, nso, row, p[1], {
            virt_text = { { p[2], d.hl } },
            virt_text_pos = "overlay",
            hl_mode = mode,
            ephemeral = true,
            priority = 200,
          })
        end
      else
        local text = visible_mask(s, d.leftcol)
        if text then
          pcall(api.nvim_buf_set_extmark, buf, nso, row, s.col, {
            virt_text = { { text, d.hl } },
            virt_text_pos = "overlay",
            hl_mode = mode,
            ephemeral = true,
            priority = 200,
          })
        end
      end
    end
  end
end

-- Window options / completion side effects -----------------------------------------------------

local function win_opts_wanted()
  -- a closed fold shows its first line: with foldtext() as raw text, with foldtext="" drawn with its masks
  -- (diff mode folds every unchanged region)
  if render_mode() == "conceal" then
    return { conceallevel = 2, concealcursor = "nvic", foldtext = "" }
  end
  if S.cfg and S.cfg.nowrap == false then
    return { foldtext = "" }
  end
  return { wrap = false, foldtext = "" }
end

local applying = false -- apply_win() sets options, which fires the OptionSet handler that calls it

---@param win integer
---@param buf integer
---@param opt string
---@param val any
local function save_opt(win, buf, opt, val)
  S.saved[win] = S.saved[win] or {}
  S.saved[win][buf] = S.saved[win][buf] or {}
  if S.saved[win][buf][opt] == nil then
    S.saved[win][buf][opt] = val
  end
end

---@param win integer
---@param saved? table<string, any>
local function restore_opts(win, saved)
  for opt, val in pairs(saved or {}) do
    pcall(function()
      if vim.wo[win][0][opt] ~= val then
        vim.wo[win][0][opt] = val
      end
    end)
  end
end

---@param win integer
---@param entered? boolean  the window just got the buffer (BufWinEnter)
local function apply_win(win, entered)
  local buf = api.nvim_win_get_buf(win)
  local st = M.buf_state(buf, win)
  local saved = S.saved[win] and S.saved[win][buf]
  -- A window that gets a buffer copies its window-local options from another window showing it, or from the
  -- window info Neovim keeps per buffer (also of closed windows): cloak's values arrive without passing here
  -- first. `orig` tells which values are cloak's, so they are restored there too.
  local orig = S.orig[buf] or {}
  if S.active and affected(buf, st) then
    local want = win_opts_wanted()
    -- options of an earlier config (render mode or nowrap changed live) go back to the user's value
    for opt, val in pairs(vim.deepcopy(saved or {})) do
      if want[opt] == nil then
        pcall(function()
          vim.wo[win][0][opt] = val
        end)
        saved[opt] = nil
      end
    end
    for opt, val in pairs(want) do
      local cur = vim.wo[win][0][opt]
      -- A pre-existing split can already have exactly the requested value. Only a
      -- newly entered view without its own snapshot may have copied our override.
      if entered and not saved and cur == val and orig[opt] and orig[opt].to == val then
        save_opt(win, buf, opt, orig[opt].from)
      else
        save_opt(win, buf, opt, cur)
      end
      if cur ~= val then
        S.orig[buf] = S.orig[buf] or {}
        S.orig[buf][opt] = { from = cur, to = val }
        vim.wo[win][0][opt] = val
      end
    end
  else
    restore_opts(win, saved)
    for opt, o in pairs(entered and not saved and orig or {}) do
      if vim.wo[win][0][opt] == o.to then
        pcall(function()
          vim.wo[win][0][opt] = o.from -- copied from a cloaked window, never saved here
        end)
      end
    end
    if saved and next(saved) then
      S.saved[win][buf] = {} -- the user's own view, including changes while the display is off
    end
    if saved or entered then
      -- This window has the user's values again, and the next window to show the buffer copies them from here:
      -- an option that has cloak's value from now on is the user's own choice (`:setlocal nowrap` while the masks
      -- are off), not a copy to undo.
      S.orig[buf] = nil
    end
  end
end

--- Apply or restore the window-local options for the buffer currently shown in `win`.
---@param win integer
---@param entered? boolean  the window just got the buffer (BufWinEnter)
function M.apply_win(win, entered)
  if not api.nvim_win_is_valid(win) then
    S.saved[win] = nil
    return
  end
  if applying then
    return
  end
  applying = true
  local ok, err = pcall(apply_win, win, entered)
  applying = false
  if not ok then
    error(err, 0)
  end
end

local pending_wins = {}
schedule_win = function(win, buf)
  local want = win_opts_wanted()
  local need = false
  for opt, val in pairs(want) do
    if vim.wo[win][opt] ~= val then
      need = true
    end
  end
  local cfg = S.cfg or {}
  -- (`:bdelete` drops the buffer's variables and `:edit` lists it again: both are applied once more)
  local completion = cfg.disable_completion and (not S.completion[buf] or vim.b[buf].completion ~= false)
  local listing = cfg.nobuflisted and (S.unlisted[buf] == nil or vim.bo[buf].buflisted)
  if need or completion or listing then
    if not pending_wins[win] then
      pending_wins[win] = true
      vim.schedule(function()
        pending_wins[win] = nil
        M.apply_win(win)
        if api.nvim_win_is_valid(win) then
          M.apply_buf(api.nvim_win_get_buf(win))
        end
      end)
    end
  end
end

--- Is something masked in the buffer right now (see affected())?
---@param buf integer
---@return boolean
local function masked(buf)
  return S.active and S.cfg ~= nil and affected(buf, M.buf_state(buf))
end

--- Opt-in (`nobuflisted`): the b/u sources of 'complete' skip unlisted buffers, so other buffers' <C-n> /
--- 'autocomplete' stop offering the cloaked values. Also a buffer that is only in the buffer list (arglist, session,
--- :badd), and one that `:edit` listed again.
---@param buf integer
---@param hit boolean  something is masked in it
local function apply_listing(buf, hit)
  if hit and S.cfg.nobuflisted == true then
    if vim.bo[buf].buflisted then
      S.unlisted[buf] = true -- only a buffer we unlisted is listed again
      vim.bo[buf].buflisted = false
    elseif S.unlisted[buf] == nil then
      S.unlisted[buf] = false
    end
  elseif S.unlisted[buf] ~= nil then
    if S.unlisted[buf] then
      vim.bo[buf].buflisted = true
    end
    S.unlisted[buf] = nil
  end
end

--- Disable/restore completion (and, with nobuflisted, the listing) of a buffer per its cloak display state.
---@param buf integer
function M.apply_buf(buf)
  if not api.nvim_buf_is_valid(buf) then
    S.completion[buf], S.unlisted[buf] = nil, nil
    return
  end
  local integ = require("slop.modules.cloak.integrations")
  local hit = masked(buf)
  local want = hit and S.cfg.disable_completion ~= false
  -- (`:bdelete` drops the buffer's variables and local options while it keeps its number: disabled once more)
  if want and (not S.completion[buf] or vim.b[buf].completion ~= false) then
    S.completion[buf] = true
    integ.completion(buf, false)
  elseif not want and S.completion[buf] then
    S.completion[buf] = nil
    integ.completion(buf, true)
  end
  apply_listing(buf, hit)
end

-- Redraw / state changes ----------------------------------------------------------------------

--- Redraw every window showing `buf` (all windows when nil), re-applying side effects.
---@param buf? integer  0 = current buffer
function M.refresh(buf)
  buf = buf == 0 and api.nvim_get_current_buf() or buf
  for b, st in pairs(S.bufs) do
    if (buf == nil or b == buf) and st then
      st.rows, st.tick, st.drawn = {}, -1, {}
      if (render_mode() ~= "conceal" or not shown(b, st)) and api.nvim_buf_is_valid(b) then
        api.nvim_buf_clear_namespace(b, ns_conceal(), 0, -1)
      end
    end
  end
  local wins = api.nvim_list_wins()
  -- A :noautocmd split can be disabled or reconfigured before its first redraw.
  -- Capture its source before restoring any of the other windows.
  if next(S.orig) then
    for _, win in ipairs(wins) do
      if not S.saved[win] then
        inherit(win, focused)
      end
    end
  end
  for _, win in ipairs(wins) do
    local b = api.nvim_win_get_buf(win)
    if buf == nil or b == buf then
      M.apply_win(win)
      M.apply_buf(b)
      pcall(api.nvim__redraw, { win = win, valid = false, flush = false })
    end
  end
  -- hidden buffers get their completion / listing back too (display toggled off, teardown)
  for b in pairs(vim.tbl_extend("force", {}, S.completion, S.unlisted)) do
    if buf == nil or b == buf then
      M.apply_buf(b)
    end
  end
  -- and a cloaked buffer that no window shows is unlisted like the others
  if S.active and S.cfg and S.cfg.nobuflisted then
    for _, b in ipairs(buf and { buf } or api.nvim_list_bufs()) do
      if api.nvim_buf_is_valid(b) then
        apply_listing(b, masked(b))
      end
    end
  end
end

--- Forget cached state (rules changed, buffer renamed...).
---@param buf? integer  0 = current buffer
function M.invalidate(buf)
  buf = buf == 0 and api.nvim_get_current_buf() or buf
  require("slop.modules.cloak.patterns").forget(buf)
  if buf then
    S.bufs[buf], S.bufs_key[buf] = nil, nil
    if api.nvim_buf_is_valid(buf) then
      api.nvim_buf_clear_namespace(buf, ns_conceal(), 0, -1)
    end
  else
    for b in pairs(S.bufs) do
      if api.nvim_buf_is_valid(b) then
        api.nvim_buf_clear_namespace(b, ns_conceal(), 0, -1)
      end
    end
    S.bufs, S.bufs_key = {}, {}
  end
end

---@param enabled boolean
---@param scope? "global"|"buffer"
---@param buf? integer
function M.set_enabled(enabled, scope, buf)
  buf = (buf == nil or buf == 0) and api.nvim_get_current_buf() or buf
  if scope == "buffer" then
    vim.b[buf].slop_cloak_enabled = enabled
  else
    S.global = enabled
    for _, b in ipairs(api.nvim_list_bufs()) do
      if api.nvim_buf_is_valid(b) and vim.b[b].slop_cloak_enabled ~= nil then
        vim.b[b].slop_cloak_enabled = nil
      end
    end
  end
  if not enabled then
    M.end_reveal()
  end
  M.refresh()
  require("slop.core.events").emit(
    "cloak",
    "Toggled",
    { enabled = enabled, buf = scope == "buffer" and buf or nil, scope = scope or "global" }
  )
end

-- Preview line --------------------------------------------------------------------------------

--- End reveal(s): one window, one buffer across all windows, or all.
---@param win? integer
---@param buf? integer
function M.end_reveal(win, buf)
  for w, r in pairs(S.reveal) do
    if (win == nil or w == win) and (buf == nil or r.buf == buf) then
      for _, id in ipairs(r.ids) do
        pcall(api.nvim_del_autocmd, id)
      end
      S.reveal[w] = nil
      if api.nvim_buf_is_valid(r.buf) then
        local st = S.bufs[r.buf]
        if st then
          st.drawn = {}
        end
        pcall(api.nvim__redraw, { buf = r.buf, valid = false, flush = false })
      end
    end
  end
end

-- Also check before drawing: a noautocmd window/buffer change skips the leave events.
local function check_reveals()
  for win, r in pairs(S.reveal) do
    if
      win ~= api.nvim_get_current_win()
      or r.buf ~= api.nvim_get_current_buf()
      or not revealed(win, r.buf, api.nvim_win_get_cursor(win)[1] - 1)
    then
      M.end_reveal(win)
    end
  end
end

--- Reveal `count` rows from the cursor in the current window until the cursor leaves them / the window /
--- the buffer, or the text changes. No-op when the buffer is not cloaked or display is off.
---@param count? integer
---@return boolean revealed
function M.preview_line(count)
  local win, buf = api.nvim_get_current_win(), api.nvim_get_current_buf()
  local st = M.buf_state(buf, win)
  if not shown(buf, st) then
    return false
  end
  watch(buf) -- preview_line() can run even before the buffer's first redraw
  M.end_reveal(win)
  local row = api.nvim_win_get_cursor(win)[1] - 1
  local n = math.max((count or 1), 1)
  local r = { buf = buf, srow = row, erow = row + n - 1, ids = {} }
  S.reveal[win] = r
  local group = require("slop.core.util").augroup("cloak")
  r.ids[#r.ids + 1] = api.nvim_create_autocmd({ "CursorMoved", "CursorMovedI" }, {
    group = group,
    buffer = buf,
    desc = "slop: cloak re-cloak previewed line",
    callback = check_reveals,
  })
  r.ids[#r.ids + 1] = api.nvim_create_autocmd({ "BufLeave", "WinLeave" }, {
    group = group,
    buffer = buf,
    desc = "slop: cloak re-cloak previewed line",
    callback = function()
      if api.nvim_get_current_win() == win then
        M.end_reveal(win)
      end
    end,
  })
  if st then
    st.drawn = {}
  end
  pcall(api.nvim__redraw, { buf = buf, valid = false, flush = false })
  return true
end

-- Lifecycle -----------------------------------------------------------------------------------

--- (Re)create the cloak_on_leave autocmd for the current config (none when off or stopped).
local function set_on_leave()
  if S.leave_au then
    pcall(api.nvim_del_autocmd, S.leave_au)
    S.leave_au = nil
  end
  if not (S.active and S.cfg and S.cfg.cloak_on_leave) then
    return
  end
  S.leave_au = api.nvim_create_autocmd("BufWinLeave", {
    group = require("slop.core.util").augroup("cloak"),
    desc = "slop: cloak_on_leave",
    callback = function(ev)
      if not vim.b[ev.buf].slop_context_float and M.is_cloaked(ev.buf) and not M.is_enabled(ev.buf) then
        vim.b[ev.buf].slop_cloak_enabled = nil
        M.set_enabled(true)
      end
    end,
  })
end

local function restore_icm()
  if S.icm ~= nil then
    vim.o.inccommand, S.icm = S.icm, nil
  end
end

---@param cfg table
---@param rules_for fun(path: string): slop.cloak.Rule[]
function M.start(cfg, rules_for)
  S.cfg, S.rules, S.active = cfg, rules_for, true
  focused, S.split_src = api.nvim_get_current_win(), nil
  local secrets = require("slop.core.secrets")
  local generation, display = secrets.generation(), has_display_providers()
  -- nvim_open_win may keep its initial buffer without firing WinEnter or BufWinEnter.
  -- Reapply once in that case, before even the first fold line is drawn.
  local opening = {}
  local function finish_copy(win)
    local buf = opening[win]
    opening[win] = nil
    if buf and api.nvim_win_is_valid(win) and api.nvim_win_get_buf(win) == buf then
      M.apply_win(win)
    end
  end
  api.nvim_set_decoration_provider(ns(), {
    on_start = function()
      check_reveals()
      -- Registration changes no buffer text. Invalidate persistent masks and repaint
      -- unchanged rows too; a removed provider may leave no on_line work to do.
      if generation ~= secrets.generation() then
        local previous = display
        generation, display = secrets.generation(), has_display_providers()
        if previous or display then
          M.invalidate()
          api.nvim__redraw({ valid = false, flush = false })
          vim.schedule(function()
            if S.active then
              M.refresh() -- restore window options and completion, including hidden buffers
            end
          end)
        end
      end
      for win in pairs(opening) do
        finish_copy(win)
      end
    end,
    on_win = on_win,
    on_line = on_line,
  })
  local group = require("slop.core.util").augroup("cloak")
  -- Neovim saves window options for a hidden buffer before BufWinLeave. Put the user's values
  -- back before that snapshot: teardown can't reach it once no window shows the buffer.
  local leaving
  api.nvim_create_autocmd({ "BufLeave", "WinLeave" }, {
    group = group,
    desc = "slop: cloak restore options before hiding a buffer",
    callback = function(ev)
      local win = api.nvim_get_current_win()
      if ev.event == "BufLeave" then
        local saved = S.saved[win] and S.saved[win][ev.buf]
        if saved and next(saved) then
          leaving = { win = win, buf = ev.buf, view = vim.fn.winsaveview() }
          restore_opts(win, saved)
          -- Neovim will remember this view's own options, even if they coincide with
          -- another split's overrides. Don't infer a copy when it comes back.
          S.saved[win][ev.buf] = {}
        end
      else
        focused, S.split_src = nil, win
        if leaving and leaving.win == win and leaving.buf == ev.buf then
          -- Just switching focus: the window still displays the buffer. Restoring 'wrap' reset leftcol.
          M.apply_win(win)
          vim.fn.winrestview(leaving.view)
          leaving = nil
        end
      end
    end,
  })
  api.nvim_create_autocmd("BufWinEnter", {
    group = group,
    desc = "slop: cloak window options",
    callback = function(ev)
      leaving = nil
      local cur = api.nvim_get_current_win() -- the window the buffer entered
      for _, win in ipairs(vim.fn.win_findbuf(ev.buf)) do
        M.apply_win(win, win == cur)
      end
      M.apply_buf(ev.buf)
    end,
  })
  api.nvim_create_autocmd({ "BufFilePost", "BufReadPost", "BufNewFile" }, {
    group = group,
    desc = "slop: cloak path changed",
    callback = function(ev)
      M.invalidate(ev.buf)
      M.refresh(ev.buf)
    end,
  })
  api.nvim_create_autocmd("BufWipeout", {
    group = group,
    desc = "slop: cloak forget buffer",
    callback = function(ev)
      S.bufs[ev.buf], S.bufs_key[ev.buf], S.completion[ev.buf], S.unlisted[ev.buf] = nil, nil, nil, nil
      S.orig[ev.buf] = nil
      for _, bufs in pairs(S.saved) do
        bufs[ev.buf] = nil
      end
      require("slop.modules.cloak.patterns").forget(ev.buf)
    end,
  })
  -- nobuflisted: a cloaked buffer that only enters the buffer list (:badd, :args, a session), or that `:edit` lists
  -- again. Scheduled: the buffer is in the middle of that command.
  api.nvim_create_autocmd("BufAdd", {
    group = group,
    desc = "slop: cloak nobuflisted",
    callback = function(ev)
      if S.cfg and S.cfg.nobuflisted then
        vim.schedule(function()
          if S.active and S.cfg and api.nvim_buf_is_valid(ev.buf) then
            apply_listing(ev.buf, masked(ev.buf))
          end
        end)
      end
    end,
  })
  api.nvim_create_autocmd("WinClosed", {
    group = group,
    desc = "slop: cloak forget window",
    callback = function(ev)
      local w = tonumber(ev.match)
      if w then
        M.end_reveal(w)
        if S.saved[w] and api.nvim_win_is_valid(w) then
          restore_opts(w, S.saved[w][api.nvim_win_get_buf(w)])
        end
        S.saved[w], drawing[w], opening[w] = nil, nil, nil
      end
    end,
  })
  -- a split / float of a cloaked window inherits its local options, cloak's overrides included: give it the
  -- source's saved values too, or they would never be restored (WinNew runs with the new window current)
  api.nvim_create_autocmd("WinEnter", {
    group = group,
    desc = "slop: cloak remember the source for tab splits and floats",
    callback = function()
      focused, S.split_src = api.nvim_get_current_win(), nil
      finish_copy(focused)
    end,
  })
  api.nvim_create_autocmd("WinNewPre", {
    group = group,
    desc = "slop: cloak remember the split window",
    callback = function()
      S.split_src = api.nvim_get_current_win()
    end,
  })
  api.nvim_create_autocmd("WinNew", {
    group = group,
    desc = "slop: cloak options inherited by a new window",
    callback = function()
      local new, src = api.nvim_get_current_win(), S.split_src
      S.split_src = nil
      local buf = api.nvim_win_get_buf(new)
      -- nvim_open_win skips WinNewPre for floats and splits of a non-current
      -- window. Only the float copies the focused window in that case.
      if not src and api.nvim_win_get_config(new).relative ~= "" then
        src = focused
      end
      local from = inherit(new, src)
      if from and focused then
        -- nvim_open_win creates a copy before WinLeave and may immediately replace
        -- its buffer without BufLeave. Keep the overrides out of that hidden snapshot.
        -- WinEnter or the first redraw will reapply them if the copy stays visible.
        restore_opts(new, from)
        opening[new] = buf
      end
    end,
  })
  -- `:set wrap` & co. on a cloaked window are undone before the redraw that would show them (OptionSet runs
  -- with the changed window current); schedule_win() would only fix it one frame later
  api.nvim_create_autocmd("OptionSet", {
    group = group,
    pattern = { "wrap", "conceallevel", "concealcursor", "foldtext" },
    desc = "slop: cloak keep window options",
    callback = function()
      M.apply_win(api.nvim_get_current_win())
    end,
  })
  -- 'inccommand' shows the substituted text live (in the window and the "[Preview]" split), which the rules
  -- may no longer match (`:%s/=/: /` turns KEY=secret into KEY: secret): off while a ":" command is typed
  -- over a masked buffer
  api.nvim_create_autocmd("CmdlineEnter", {
    group = group,
    pattern = ":",
    desc = "slop: cloak no live :s preview of secrets",
    callback = function()
      local win, buf = api.nvim_get_current_win(), api.nvim_get_current_buf()
      if S.icm == nil and vim.o.inccommand ~= "" and affected(buf, M.buf_state(buf, win)) then
        S.icm = vim.o.inccommand
        vim.o.inccommand = ""
      end
    end,
  })
  api.nvim_create_autocmd("CmdlineLeave", {
    group = group,
    pattern = ":",
    desc = "slop: cloak restore 'inccommand'",
    callback = restore_icm,
  })
  set_on_leave()
  M.refresh()
end

function M.stop()
  S.active = false
  M.end_reveal()
  pcall(api.nvim_set_decoration_provider, ns(), {})
  restore_icm()
  set_on_leave() -- deletes it (not active)
  M.refresh() -- restores window options, completion and listing (active = false)
  M.invalidate()
  S.completion, S.saved, S.unlisted, S.orig = {}, {}, {}, {}
  drawing = {}
end

---@param cfg table
function M.reconfigure(cfg)
  S.cfg = cfg
  set_on_leave()
  M.invalidate()
  M.refresh()
end

return M
