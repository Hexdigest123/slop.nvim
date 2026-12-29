--- Ghost text (virtual text suggestions) + partial accept. OWNER: complete.
--- Used by complete (insert mode) and commit (gitcommit buffer, line 1). One suggestion per buffer.
---
--- Rendering: one extmark per buffer in namespace "slop.ghost": the first line is `inline` virt_text at
--- (row, col), lines 2.. are virt_lines below; hl_mode = "combine"; tabs are expanded for display. An optional
--- counter ("(i/n)") / loading marker is appended to the last displayed line in SlopGhostCounter. With
--- `above = true` every line is a virtual line above `row` and nothing is inline (an anchor line that has text
--- stays as it is); accepting inserts at (row, col) all the same.
---
--- Accepting inserts with nvim_buf_set_text after an undo break (one undo step) and moves the cursor to the end of
--- the inserted text when the buffer is shown in the current window. Partial accepts keep the remainder visible at
--- the new position. Under textlock (called from an <expr> mapping) the accept is done right after the mapping.
--- A suggestion that cannot be inserted stays. The accept-word pattern is ported from zbirenbaum/copilot.lua (MIT,
--- (c) Zach Birenbaum).
---@class slop.ui.ghost
local M = {}

local api = vim.api

---@class slop.ghost.Opts
---@field hl? string                       default "SlopGhost"
---@field on_accept? fun(text: string, kind: "all"|"word"|"line"|"lines"|"chars")  after insertion
---@field on_clear? fun(reason: "clear"|"accept"|"replace")  the ghost went away
---@field id? any                          caller tag (e.g. request id) returned by get()
---@field counter? {[1]: integer, [2]: integer}|string  "(i/n)" shown when n > 1; a string is shown verbatim
---@field loading? boolean                 append " …"
---@field priority? integer
---@field above? boolean                   draw every line above `row` (virt_lines_above), nothing inline

---@class slop.ghost.State
---@field buf integer
---@field row integer                      0-based (follows the extmark)
---@field col integer                      0-based byte col (follows the extmark)
---@field lines string[]
---@field text string
---@field id? any
---@field counter? {[1]: integer, [2]: integer}|string
---@field opts slop.ghost.Opts

local states = {} ---@type table<integer, {mark: integer, lines: string[], opts: slop.ghost.Opts}>
local hl_done = false

local function ns()
  return require("slop.core.util").ns("ghost")
end

local function ensure_hl()
  if hl_done then
    return
  end
  hl_done = true
  local util = require("slop.core.util")
  api.nvim_create_autocmd("BufUnload", {
    group = util.augroup("ghost", true),
    desc = "slop: release the unloaded buffer's suggestion",
    callback = function(ev)
      M.clear(ev.buf)
    end,
  })
  util.hl({
    SlopGhost = { link = "Comment" },
    SlopGhostCounter = { link = "SlopDim" },
    SlopDim = { link = "NonText" },
  })
end

local function resolve(buf)
  if buf == nil or buf == 0 then
    return api.nvim_get_current_buf()
  end
  return buf
end

--- Display form of `s` when it starts at display column `col`: virtual text shows a tab as one cell, so tabs are
--- expanded to the next tab stop (as the text will look once accepted) and other control characters made printable.
---@param s string
---@param buf integer
---@param col? integer
---@return string text, integer col  display column after the text
local function display(s, buf, col)
  col = col or 0
  if not s:find("%c") then
    return s, col + api.nvim_strwidth(s)
  end
  local function tab_width()
    return vim.fn.strdisplaywidth("\t", col)
  end
  local out = {}
  for seg, tab in s:gmatch("([^\t]*)(\t?)") do
    if seg:find("%c") then
      seg = vim.fn.strtrans(seg)
    end
    out[#out + 1] = seg
    col = col + api.nvim_strwidth(seg)
    if tab ~= "" then
      -- Neovim also accounts for 'vartabstop' and the window's 'list' settings.
      local n = buf == api.nvim_get_current_buf() and tab_width() or api.nvim_buf_call(buf, tab_width)
      out[#out + 1] = (" "):rep(n)
      col = col + n
    end
  end
  return table.concat(out), col
end

local function counter_text(c, loading)
  local t = ""
  if type(c) == "string" then
    t = c ~= "" and (" " .. c) or ""
  elseif type(c) == "table" and (c[2] or 0) > 1 then
    t = (" (%d/%d)"):format(c[1], c[2])
  end
  if loading then
    t = t .. " …"
  end
  return t
end

local function to_lines(text)
  if type(text) == "table" then
    return vim.deepcopy(text)
  end
  return vim.split(text or "", "\n", { plain = true })
end

local function empty(lines)
  return #lines == 0 or (#lines == 1 and lines[1] == "")
end

--- Virtual lines above the first buffer line are filler lines above a window's top line: a window that shows
--- line 1 at its top draws them only when its 'topfill' (winsaveview()) says so.
---@param buf integer
---@param n integer  virtual lines
local function fill_above(buf, n)
  for _, win in ipairs(vim.fn.win_findbuf(buf)) do
    pcall(api.nvim_win_call, win, function()
      local view = vim.fn.winsaveview()
      if view.topline == 1 and view.topfill < n then
        vim.fn.winrestview({ topfill = n })
      end
    end)
  end
end

local fill_watch = false

--- Scrolling (`gg` back to the top) resets 'topfill', and a window may show the buffer later: fill again.
local function watch_fill()
  if fill_watch then
    return
  end
  fill_watch = true
  api.nvim_create_autocmd({ "WinScrolled", "BufWinEnter" }, {
    group = require("slop.core.util").augroup("ghost"),
    desc = "slop: keep ghost text above the first line drawn",
    callback = function()
      for buf, st in pairs(states) do
        if st.opts.above and api.nvim_buf_is_valid(buf) then
          local pos = api.nvim_buf_get_extmark_by_id(buf, ns(), st.mark, {})
          if pos[1] == 0 then
            fill_above(buf, #st.lines)
          end
        end
      end
    end,
  })
end

local function render(buf, row, col, lines, opts, mark)
  ensure_hl()
  local hl = opts.hl or "SlopGhost"
  local extra = counter_text(opts.counter, opts.loading)
  local line = api.nvim_buf_get_lines(buf, row, row + 1, false)[1] or ""
  col = math.max(0, math.min(col, #line))
  local o = {
    id = mark,
    virt_text_pos = "inline",
    hl_mode = "combine",
    priority = opts.priority or 4096,
    right_gravity = true,
    undo_restore = false,
    invalidate = false,
  }
  if opts.above then
    local vl = {}
    for i, l in ipairs(lines) do
      local chunks = { { display(l, buf), hl } }
      if i == #lines and extra ~= "" then
        chunks[#chunks + 1] = { extra, "SlopGhostCounter" }
      end
      vl[i] = chunks
    end
    o.virt_lines, o.virt_lines_above = vl, true
    local id = api.nvim_buf_set_extmark(buf, ns(), row, col, o)
    if row == 0 then
      fill_above(buf, #lines)
      watch_fill()
    end
    return id
  end
  -- the first line continues the buffer line at `col`: its tabs stop where they will once inserted there
  local _, start = display(line:sub(1, col), buf)
  local first = display(lines[1] or "", buf, start)
  local vt = {}
  if first ~= "" then
    vt[#vt + 1] = { first, hl }
  end
  if #lines > 1 then
    local vl = {}
    for i = 2, #lines do
      local chunks = { { display(lines[i], buf), hl } }
      if i == #lines and extra ~= "" then
        chunks[#chunks + 1] = { extra, "SlopGhostCounter" }
      end
      vl[#vl + 1] = chunks
    end
    o.virt_lines = vl
  elseif extra ~= "" then
    vt[#vt + 1] = { extra, "SlopGhostCounter" }
  end
  if #vt > 0 then
    o.virt_text = vt
  end
  return api.nvim_buf_set_extmark(buf, ns(), row, col, o)
end

--- Show `text` at (row, col) in `buf`, replacing any current ghost text there.
---@param buf integer
---@param row integer                      0-based
---@param col integer                      0-based byte col
---@param text string|string[]
---@param opts? slop.ghost.Opts
function M.show(buf, row, col, text, opts)
  buf = resolve(buf)
  if not api.nvim_buf_is_loaded(buf) then
    return
  end
  opts = opts or {}
  local lines = to_lines(text)
  local prev = states[buf]
  if empty(lines) then
    M.clear(buf)
    return
  end
  local mark = prev and prev.mark or nil
  local ok, id = pcall(render, buf, row, col, lines, opts, mark)
  if not ok then
    require("slop.core.log").debug("ghost: render failed: %s", id)
    M.clear(buf)
    return
  end
  states[buf] = { mark = id, lines = lines, opts = opts }
  if prev and prev.opts ~= opts and prev.opts.id ~= opts.id and prev.opts.on_clear then
    pcall(prev.opts.on_clear, "replace")
  end
end

--- Update the counter / loading marker of the visible ghost.
---@param buf integer
---@param counter? {[1]: integer, [2]: integer}|string
---@param loading? boolean
function M.set_counter(buf, counter, loading)
  buf = resolve(buf)
  local st = M.get(buf)
  if not st then
    return
  end
  st.opts.counter = counter
  st.opts.loading = loading
  M.show(buf, st.row, st.col, st.lines, st.opts)
end

local function drop(buf, reason)
  local st = states[buf]
  if not st then
    return
  end
  states[buf] = nil
  if api.nvim_buf_is_valid(buf) then
    pcall(api.nvim_buf_del_extmark, buf, ns(), st.mark)
  end
  if st.opts.on_clear then
    pcall(st.opts.on_clear, reason)
  end
end

---@param buf? integer                     default current
function M.clear(buf)
  drop(resolve(buf), "clear")
end

---@param buf? integer
---@return slop.ghost.State?
function M.get(buf)
  buf = resolve(buf)
  local st = states[buf]
  if not st then
    return nil
  end
  if not api.nvim_buf_is_loaded(buf) then
    M.clear(buf)
    return nil
  end
  local pos = api.nvim_buf_get_extmark_by_id(buf, ns(), st.mark, {})
  -- Deleting the final line can leave its extmark one row past the buffer.
  if not pos[1] or pos[1] >= api.nvim_buf_line_count(buf) then
    M.clear(buf)
    return nil
  end
  return {
    buf = buf,
    row = pos[1],
    col = pos[2],
    lines = vim.deepcopy(st.lines),
    text = table.concat(st.lines, "\n"),
    id = st.opts.id,
    counter = st.opts.counter,
    opts = st.opts,
  }
end

---@param buf? integer
---@return boolean
function M.is_visible(buf)
  return M.get(buf) ~= nil
end

-- Partial-accept splitting (pure) ----------------------------------------------------------------

--- Byte length of the part of `text` that each accept kind takes.
---@param text string
---@param kind "all"|"word"|"line"|"lines"
---@param n? integer                       for "lines"
---@return integer
function M.split_len(text, kind, n)
  if kind == "all" or text == "" then
    return #text
  end
  if kind == "word" then
    -- copilot.lua (MIT): "%s*%p*[^%s%p]*%s*", but trailing whitespace stops at a newline
    local _, e = text:find("^%s*%p*[^%s%p]*[ \t]*")
    if not e or e == 0 then
      e = 1
    end
    return e
  end
  n = math.max(1, n or 1)
  local lines = vim.split(text, "\n", { plain = true })
  local k = n
  if lines[1] == "" and #lines > 1 then
    k = n + 1
  end
  k = math.min(k, #lines)
  local len = 0
  for i = 1, k do
    len = len + #lines[i] + (i > 1 and 1 or 0)
  end
  return len
end

-- Accepting --------------------------------------------------------------------------------------

local function break_undo(buf)
  -- setting 'undolevels' closes the current undo block (also mid-insert): the accept becomes its own step.
  -- Set only the global value, with `buf` current: `vim.o` (= :set) would copy a buffer-local 'undolevels'
  -- (e.g. -1) into the global one and clear the local one.
  api.nvim_buf_call(buf, function()
    vim.go.undolevels = vim.go.undolevels
  end)
end

local function insert(buf, row, col, part)
  local lines = vim.split(part, "\n", { plain = true })
  local line = api.nvim_buf_get_lines(buf, row, row + 1, false)[1] or ""
  col = math.min(col, #line)
  break_undo(buf)
  api.nvim_buf_set_text(buf, row, col, row, col, lines)
  local erow = row + #lines - 1
  local ecol = #lines == 1 and (col + #lines[1]) or #lines[#lines]
  local win = api.nvim_get_current_win()
  if api.nvim_win_get_buf(win) == buf then
    local mode = api.nvim_get_mode().mode
    local c = ecol
    if not mode:match("^[iR]") and ecol > 0 then
      -- on the last inserted character: its first byte (inside a multibyte character, typing would split it)
      local text = api.nvim_buf_get_lines(buf, erow, erow + 1, false)[1] or ""
      c = math.max(0, vim.fn.byteidx(text, vim.fn.charidx(text, ecol - 1)))
    end
    pcall(api.nvim_win_set_cursor, win, { erow + 1, c })
  end
  return erow, ecol
end

local DEFERRED = "<Plug>(slop-ghost-accept)"
local deferred ---@type fun()?  an accept that met textlock: run by DEFERRED
local deferred_map = false

--- Run `again` right after the mapping that is being evaluated, in front of the keys typed since.
---@param again fun()
local function defer(again)
  if not deferred_map then
    deferred_map = true
    vim.keymap.set({ "n", "i", "x", "s" }, DEFERRED, function()
      local fn = deferred
      deferred = nil
      if fn then
        fn()
      end
    end, { desc = "slop: accept the suggestion (after an <expr> mapping)" })
  end
  deferred = again
  api.nvim_feedkeys(vim.keycode(DEFERRED), "mi", false)
end

---@param buf integer
---@param len integer
---@param kind string
---@param again? fun()                     the same accept, for when the text cannot be changed right now (textlock)
---@return boolean
local function accept_len(buf, len, kind, again)
  local st = M.get(buf)
  if not st then
    return false
  end
  local text = st.text
  len = math.max(0, math.min(len, #text))
  if kind == "chars" and len < #text then
    len = len + vim.str_utf_start(text, len + 1)
  end
  if len == 0 then
    return false
  end
  local part, rest = text:sub(1, len), text:sub(len + 1)
  local opts = st.opts
  local raw = states[buf]
  -- the native popup menu is closed with an empty completion
  local menu = api.nvim_get_mode().mode:match("^[iR]") ~= nil
    and vim.fn.pumvisible() == 1
    and pcall(vim.fn.complete, vim.fn.col("."), {})
  -- (the mark moves behind the inserted text: it is replaced below)
  local ok, erow, ecol = pcall(insert, buf, st.row, st.col, part)
  if menu then
    -- That empty completion is still active (mode "ic"), from in front of the accepted text: its <C-e>, <C-n> and
    -- <C-p> would go back to "the typed text" and delete what was accepted. i_CTRL-X_CTRL-Z ends it and keeps
    -- the text, before the next typed key.
    api.nvim_feedkeys(vim.keycode("<C-x><C-z>"), "ni", false)
  end
  if not ok then
    -- nothing was inserted: the suggestion stays
    if again and tostring(erow):find("E565", 1, true) then
      defer(again) -- textlock (the caller is an <expr> mapping)
    else
      require("slop.core.log").error("ghost: accept failed: %s", erow)
    end
    return true
  end
  states[buf] = nil
  pcall(api.nvim_buf_del_extmark, buf, ns(), raw.mark)
  if rest ~= "" then
    local id = render(buf, erow, ecol, vim.split(rest, "\n", { plain = true }), opts, nil)
    states[buf] = { mark = id, lines = vim.split(rest, "\n", { plain = true }), opts = opts }
  elseif opts.on_clear then
    pcall(opts.on_clear, "accept")
  end
  if opts.on_accept then
    local cok, cerr = pcall(opts.on_accept, part, kind)
    if not cok then
      require("slop.core.log").error("ghost: on_accept failed: %s", cerr)
    end
  end
  return true
end

--- Insert the whole suggestion. Returns false when nothing is visible (so keymaps can fall through).
---@param buf? integer
---@return boolean
function M.accept(buf)
  buf = resolve(buf)
  local st = M.get(buf)
  return st ~= nil
    and accept_len(buf, #st.text, "all", function()
      local now = M.get(buf)
      return now ~= nil and accept_len(buf, #now.text, "all")
    end)
end

---@param buf? integer
---@return boolean
function M.accept_word(buf)
  buf = resolve(buf)
  local st = M.get(buf)
  return st ~= nil
    and accept_len(buf, M.split_len(st.text, "word"), "word", function()
      local now = M.get(buf)
      return now ~= nil and accept_len(buf, M.split_len(now.text, "word"), "word")
    end)
end

--- Accept the current line (or, when the suggestion starts with a line break, the next line).
---@param buf? integer
---@return boolean
function M.accept_line(buf)
  return M.accept_n_lines(1, buf, "line")
end

---@param n? integer                       default vim.v.count1 (never prompts)
---@param buf? integer
---@param kind? "line"|"lines"             reported to on_accept (default "lines")
---@return boolean
function M.accept_n_lines(n, buf, kind)
  buf = resolve(buf)
  n = n or vim.v.count1
  kind = kind or "lines"
  local st = M.get(buf)
  return st ~= nil
    and accept_len(buf, M.split_len(st.text, "lines", n), kind, function()
      local now = M.get(buf)
      return now ~= nil and accept_len(buf, M.split_len(now.text, "lines", n), kind)
    end)
end

--- Accept up to `n` bytes of the suggestion, keeping UTF-8 characters whole.
---@param buf? integer
---@param n integer
---@return boolean
function M.accept_text(buf, n)
  buf = resolve(buf)
  return accept_len(buf, n, "chars", function()
    return accept_len(buf, n, "chars")
  end)
end

return M
