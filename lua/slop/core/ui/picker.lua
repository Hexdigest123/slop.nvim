--- Generic picker: fzf-lua (with preview) when installed, else a built-in float picker
--- (prompt + list + preview, matchfuzzypos), vim.ui.select as last resort. Backend from config ui.picker.
--- OWNER: rest.
---
---   picker.pick(items, {
---     prompt = "Requests", format = function(it) return it.label end,
---     preview = function(it) return { path = it.file, lnum = it.line } end,
---     actions = { ["<C-v>"] = "vsplit" },
---     on_select = function(item, action) ... end,   -- item nil when cancelled; always called exactly once
---   })
---@class slop.ui.picker
local M = {}

local api = vim.api

---@class slop.picker.Preview
---@field lines? string[]                 literal preview content
---@field path? string                    or preview a file ... (with `lines`: the file they come from, so cloak
---                                       masks them like that file)
---@field lnum? integer                   ... at this line (1-based)
---@field filetype? string                default: detected from `path`

---@alias slop.picker.Chunks {[1]: string, [2]: string?}[]

---@class slop.picker.Opts
---@field prompt? string
---@field title? string
---@field format? fun(item: any): string|slop.picker.Chunks  display text or {text, hl} chunks
---                                       default: item.text or tostring(item)
---@field preview? fun(item: any): slop.picker.Preview?
---@field on_select fun(item: any?, action: string?)  item nil when cancelled; action = value from `actions`
---@field sync_accept? boolean            builtin/select: hand off typeahead before the next key (e.g. to :!)
---@field actions? table<string, string>  extra keys -> action name passed to on_select, e.g. { ["<C-v>"] = "vsplit" }
---@field backend? "auto"|"fzf"|"builtin"|"select"  override config ui.picker
---@field multi? boolean                  on_select receives a list of items (marked, else the current one)
---@field initial? string                 initial query

---@class slop.picker.Handle
---@field close fun()                     cancel (on_select(nil))

local PREVIEW_MAX_BYTES = 1024 * 1024

-- Helpers --------------------------------------------------------------------------------------

---@param item any
---@param opts? slop.picker.Opts
---@return string|slop.picker.Chunks
local function formatted(item, opts)
  if opts and opts.format then
    return opts.format(item)
  end
  if type(item) == "table" and item.text ~= nil then
    return tostring(item.text)
  end
  return tostring(item)
end

---@param f string|slop.picker.Chunks
---@return string text, {[1]: integer, [2]: integer, [3]: string}[] hls  (byte start, byte end, group)
local function flatten(f)
  if type(f) == "string" then
    return (f:gsub("\n", " ")), {}
  end
  local parts, hls, len = {}, {}, 0
  for _, chunk in ipairs(f) do
    local t = tostring(chunk[1] or ""):gsub("\n", " ")
    parts[#parts + 1] = t
    if chunk[2] and #t > 0 then
      hls[#hls + 1] = { len, len + #t, chunk[2] }
    end
    len = len + #t
  end
  return table.concat(parts), hls
end

--- Display text of an item (chunks joined).
---@param item any
---@param opts? slop.picker.Opts
---@return string
function M.text(item, opts)
  return (flatten(formatted(item, opts)))
end

--- Resolved backend for `opts` (pure apart from probing fzf-lua).
---@param opts? slop.picker.Opts
---@return "fzf"|"builtin"|"select"
function M.backend(opts)
  local want = opts and opts.backend
  if not want then
    local ok, ui = pcall(require("slop.config").get, "ui")
    want = ok and ui and ui.picker or "auto"
  end
  if want == "select" or want == "builtin" then
    return want
  end
  local has_fzf = pcall(require, "fzf-lua")
  if has_fzf then
    return "fzf"
  end
  if want == "fzf" then
    require("slop.core.log").debug("picker: fzf-lua not installed, using the builtin picker")
  end
  return "builtin"
end

---@class slop.picker.Match
---@field item any
---@field index integer                  index in the original list
---@field text string
---@field positions integer[]            0-based BYTE offsets of matched characters
---@field chars? integer[]               the same as character indices, until a row is drawn (builtin picker)

--- Byte offsets (0-based) of the characters matchfuzzypos() reports.
---@param text string
---@param chars integer[]
---@return integer[]
local function byte_positions(text, chars)
  if not text:find("[\128-\255]") then
    return chars -- ASCII: a character is a byte
  end
  local pos = {}
  for _, cidx in ipairs(chars) do
    local b = vim.fn.byteidx(text, cidx)
    pos[#pos + 1] = b >= 0 and b or cidx
  end
  return pos
end

--- Fuzzy-filter prepared entries (`{ text, index }`, in the order of `items`). The matched positions stay
--- character indices (`chars`): only the rows that get drawn need byte offsets.
---@param entries {text: string, index: integer}[]
---@param items any[]
---@param query string
---@return slop.picker.Match[]
local function fuzzy(entries, items, query)
  local res = vim.fn.matchfuzzypos(entries, query, { key = "text" })
  local out = {}
  for i, e in ipairs(res[1]) do
    out[i] = { item = items[e.index], index = e.index, text = e.text, chars = res[2][i] or {} }
  end
  return out
end

--- Pure fuzzy filter (matchfuzzypos). Empty query keeps the original order.
---@param items any[]
---@param query string
---@param opts? slop.picker.Opts
---@return slop.picker.Match[]
function M.filter(items, query, opts)
  local entries = {}
  for i, item in ipairs(items) do
    entries[i] = { text = M.text(item, opts), index = i }
  end
  local out = {}
  if not query or vim.trim(query) == "" then
    for i, e in ipairs(entries) do
      out[i] = { item = items[e.index], index = e.index, text = e.text, positions = {} }
    end
    return out
  end
  out = fuzzy(entries, items, query)
  for _, m in ipairs(out) do
    m.positions, m.chars = byte_positions(m.text, m.chars), nil
  end
  return out
end

--- Lines of a file for the preview. Never throws: directories and unreadable files give a message line.
---@param path string
---@return string[] lines, boolean content  false when `lines` is a message
local function read_preview(path)
  local stat = vim.uv.fs_stat(path)
  if not stat then
    return { "(file not found: " .. path .. ")" }, false
  elseif stat.type == "directory" then
    return { "(directory: " .. path .. ")" }, false
  end
  local ok, lines
  if stat.size > PREVIEW_MAX_BYTES then
    ok, lines = pcall(vim.fn.readfile, path, "", 2000)
  else
    ok, lines = pcall(vim.fn.readfile, path)
  end
  if not ok then
    return { ("(%s)"):format((tostring(lines):gsub("^Vim:", ""))) }, false
  end
  -- readfile() returns NUL bytes as "\n", which nvim_buf_set_lines() rejects; the API spells NUL "\0"
  for i, l in ipairs(lines) do
    if l:find("\n", 1, true) then
      lines[i] = (l:gsub("\n", "\0"))
    end
  end
  return lines, true
end

--- Fill a buffer with a preview (lines, or a file read from disk) and return the line to show.
---@param buf integer
---@param pv slop.picker.Preview?
---@return integer? lnum
local function fill_preview(buf, pv)
  local lines = { "" }
  local ft
  if type(pv) ~= "table" then
    pv = nil -- preview() returned something unusable: show nothing rather than throw
  end
  local path = pv and type(pv.path) == "string" and pv.path ~= "" and pv.path or nil
  if pv then
    if pv.lines then
      -- nvim_buf_set_lines() rejects items containing "\n": split them into lines
      lines = {}
      for _, l in ipairs(pv.lines) do
        vim.list_extend(lines, vim.split(tostring(l), "\n", { plain = true }))
      end
      ft = path and vim.filetype.match({ filename = path }) or nil
    elseif path then
      local content
      lines, content = read_preview(path)
      ft = content and vim.filetype.match({ filename = path }) or nil
    end
    ft = pv.filetype or ft
  end
  -- cloak masks the preview like the file it shows (lines from a file too), not like a file shown before
  vim.b[buf].slop_secret_path = path
  vim.bo[buf].modifiable = true
  api.nvim_buf_set_lines(buf, 0, -1, false, lines)
  vim.bo[buf].modifiable = false
  ft = ft or ""
  if vim.bo[buf].filetype ~= ft then
    pcall(function()
      vim.bo[buf].filetype = ft
    end)
  end
  return pv and pv.lnum
end

local function preview_for(preview, item)
  local ok, result = pcall(preview, item)
  if not ok then
    return { lines = { "preview error: " .. tostring(result) } }
  end
  return result -- nil is a valid, empty preview
end

--- Deliver one result per opening. A cancellation never needs to take over pending input.
---@param on_select fun(item: any?, action: string?)
---@param sync_accept? boolean
---@return fun(item: any?, action: string?)
local function once(on_select, sync_accept)
  local done = false
  return function(item, action)
    if done then
      return
    end
    done = true
    if sync_accept and item ~= nil and not vim.in_fast_event() then
      return on_select(item, action)
    end
    vim.schedule(function()
      on_select(item, action)
    end)
  end
end

-- vim.ui.select backend --------------------------------------------------------------------------

local function pick_select(items, opts)
  local finish = once(opts.on_select, opts.sync_accept)
  local function run(list)
    vim.ui.select(list, {
      prompt = opts.prompt or opts.title,
      format_item = function(item)
        return M.text(item, opts)
      end,
    }, function(choice)
      -- A lazy loader can install fzf-lua inside vim.ui.select itself. Only
      -- this provider reuses the callback on a later :FzfLua resume.
      local provider = package.loaded["fzf-lua.providers.ui_select"]
      if type(provider) == "table" and provider.ui_select == vim.ui.select then
        vim.schedule(function()
          finish = once(opts.on_select, opts.sync_accept)
        end)
      end
      if opts.multi then
        finish(choice ~= nil and { choice } or nil)
      else
        finish(choice)
      end
    end)
  end
  if type(items) == "function" then
    items(vim.schedule_wrap(run))
  else
    run(items)
  end
end

-- fzf-lua backend --------------------------------------------------------------------------------

--- "<C-v>" -> "ctrl-v", "<M-x>" -> "alt-x", "<CR>" -> "enter".
---@param key string
---@return string
function M.fzf_key(key)
  local k = key:lower()
  local special = { ["<cr>"] = "enter", ["<esc>"] = "esc", ["<bs>"] = "bspace", ["<space>"] = "space" }
  if special[k] then
    return special[k]
  end
  local m, c = k:match("^<([cma])%-(.+)>$")
  if m then
    local name = ({ c = "ctrl", m = "alt", a = "alt" })[m]
    return name .. "-" .. (special["<" .. c .. ">"] or c)
  end
  return k
end

local function ansi(text, hls)
  if #hls == 0 then
    return text
  end
  local utils = require("fzf-lua.utils")
  local out, pos = {}, 0
  for _, h in ipairs(hls) do
    if h[1] > pos then
      out[#out + 1] = text:sub(pos + 1, h[1])
    end
    out[#out + 1] = (utils.ansi_from_hl(h[3], text:sub(h[1] + 1, h[2])))
    pos = h[2]
  end
  out[#out + 1] = text:sub(pos + 1)
  return table.concat(out)
end

local function fzf_previewer(preview, by_index)
  local base = require("fzf-lua.previewer.builtin").base
  local P = base:extend()
  function P:new(o, popts, fzf_win)
    P.super.new(self, o, popts, fzf_win)
    setmetatable(self, P)
    return self
  end
  function P:populate_preview_buf(entry_str)
    local idx = tonumber((entry_str or ""):match("^(%d+)\t"))
    local buf = self:get_tmp_buffer()
    local item = idx and by_index[idx]
    local lnum = fill_preview(buf, item ~= nil and preview_for(preview, item) or nil)
    self:set_preview_buf(buf)
    local win = self.win and self.win.preview_winid
    if lnum and win and api.nvim_win_is_valid(win) then
      pcall(api.nvim_win_set_cursor, win, { lnum, 0 })
      pcall(api.nvim_win_call, win, function()
        vim.cmd("normal! zz")
      end)
    end
    if self.win and self.win.update_preview_scrollbar then
      pcall(self.win.update_preview_scrollbar, self.win)
    end
  end
  return P
end

local function pick_fzf(items, opts)
  local fzf = require("fzf-lua")
  local by_index = {}
  -- fzf-lua reuses the options and producer on :FzfLua resume. A pending close or producer from
  -- the old window must never cancel the new search or replace its index.
  local finish, owner
  local function start(co)
    owner = co
    local current
    current = once(function(item, action)
      if current == finish then
        opts.on_select(item, action)
      end
    end)
    finish = current
    if type(items) == "function" then
      for i = #by_index, 1, -1 do
        by_index[i] = nil
      end
    end
  end
  start()
  local function stale_process()
    local co = coroutine.running()
    return owner and co and co ~= owner
  end

  local key_action = {} ---@type table<string, string>
  local noop = function() end
  local fzf_actions = { ["enter"] = noop, ["esc"] = noop, ["ctrl-c"] = noop }
  for key, name in pairs(opts.actions or {}) do
    local k = M.fzf_key(key)
    key_action[k] = name
    fzf_actions[k] = noop
  end

  local function to_lines(list)
    local lines = {}
    for i, item in ipairs(list) do
      by_index[i] = item
      local text, hls = flatten(formatted(item, opts))
      lines[i] = i .. "\t" .. ansi(text, hls)
    end
    return lines
  end

  local contents
  if type(items) == "function" then
    contents = function(cb)
      local current = finish
      items(function(list)
        vim.schedule(function()
          if current ~= finish then
            return cb(nil)
          end
          coroutine.wrap(function()
            for _, l in ipairs(to_lines(list)) do
              cb(l)
            end
            cb(nil)
          end)()
        end)
      end)
    end
  else
    contents = to_lines(items)
  end

  local fzf_opts = { ["--delimiter"] = "\t", ["--with-nth"] = "2..", ["--ansi"] = true }
  if opts.multi then
    fzf_opts["--multi"] = true
  end
  if opts.initial and opts.initial ~= "" then
    fzf_opts["--query"] = opts.initial
  end

  fzf.fzf_exec(contents, {
    -- The hide profile runs the placeholder actions in place and never delivers the selection to fn_selected.
    no_hide = true,
    -- One coroutine per opening, including fzf-tmux (which creates no Neovim window).
    cb_co = start,
    prompt = (opts.prompt or "") .. "> ",
    winopts = {
      title = opts.title and (" " .. opts.title .. " ") or nil,
      border = require("slop.core.ui.float").border(),
      on_create = function()
        if not owner then -- fzf-lua versions without cb_co
          start()
        end
      end,
      on_close = function()
        if stale_process() then
          return
        end
        -- fallback for closes that never reach fn_selected (e.g. the window was closed by the user)
        local closed = finish
        vim.defer_fn(function()
          closed(nil)
        end, 300)
      end,
    },
    fzf_opts = fzf_opts,
    previewer = opts.preview and fzf_previewer(opts.preview, by_index) or nil,
    actions = fzf_actions,
    fn_selected = function(selected)
      if stale_process() then
        return -- a previous fzf process finished after resume
      end
      if not selected or #selected == 0 then
        return finish(nil)
      end
      local key = selected[1]
      local chosen = {}
      for i = 2, #selected do
        local idx = tonumber(selected[i]:match("^(%d+)\t"))
        if idx and by_index[idx] ~= nil then
          chosen[#chosen + 1] = by_index[idx]
        end
      end
      if key == "esc" or key == "ctrl-c" or key == "ctrl-q" or #chosen == 0 then
        return finish(nil)
      end
      local action = key_action[key]
      if opts.multi then
        finish(chosen, action)
      else
        finish(chosen[1], action)
      end
    end,
  })
end

-- Builtin float backend --------------------------------------------------------------------------

---@param has_preview boolean
local function layout(has_preview)
  local cols, lines = vim.o.columns, math.max(1, vim.o.lines - vim.o.cmdheight)
  local W = math.max(20, math.min(cols - 4, math.floor(cols * 0.85)))
  local H = math.max(5, math.min(lines - 4, math.floor(lines * 0.75)))
  local show_preview = has_preview and W >= 70
  local lw = show_preview and math.floor(W * 0.45) or W
  local row = math.max(0, math.floor((lines - H - 2) / 2))
  local col = math.max(0, math.floor((cols - W - 2) / 2))
  return {
    prompt = { row = row, col = col, width = lw, height = 1 },
    list = { row = row + 3, col = col, width = lw, height = math.max(1, H - 3) },
    -- outer height H + 2 = prompt (1 + 2) + list (H - 3 + 2): both columns end on the same row
    preview = show_preview and { row = row, col = col + lw + 2, width = W - lw - 2, height = H } or nil,
  }
end

---@param n integer
---@return fun(): integer
local function const(n)
  return function()
    return n
  end
end

local function pick_builtin(items, opts)
  local float = require("slop.core.ui.float")
  local km = require("slop.core.keymaps")
  local ns = require("slop.core.util").ns("picker")
  local finish = once(opts.on_select, opts.sync_accept)

  local state = {
    items = {},
    entries = {}, ---@type {text: string, index: integer}[]  what matchfuzzypos() filters, one per item
    hls = {}, ---@type table<integer, table[]>  the highlights of an item's chunks
    all = {}, ---@type slop.picker.Match[]  every item in order: the matches of an empty query
    loading = type(items) == "function",
    matches = {}, ---@type slop.picker.Match[]
    query = nil, ---@type string?  the query `matches` was filtered with
    sel = 1,
    top = 0, -- matches above the first row of the list window
    marks = {}, ---@type table<integer, boolean>
    closing = false,
    preview_tick = 0,
  }

  --- `format` (the caller's code) and the flattening run once per item, not once per item and key.
  local function set_items(list)
    state.items, state.entries, state.hls, state.all = list, {}, {}, {}
    state.query = nil -- (nothing is filtered yet: no narrowing from an older list)
    for i, item in ipairs(list) do
      local text, hls = flatten(formatted(item, opts))
      state.entries[i] = { text = text, index = i }
      state.hls[i] = hls
      state.all[i] = { item = item, index = i, text = text, positions = {} }
    end
  end
  local L = layout(opts.preview ~= nil)
  local handles = {}

  local function close_all()
    state.closing = true
    -- only end Insert mode when the prompt is focused: a user who left it for another window (a mouse click in
    -- Insert mode) stays in the mode they are in there
    local focused = handles.prompt ~= nil
      and handles.prompt:is_valid()
      and api.nvim_get_current_win() == handles.prompt.win
    for _, h in pairs(handles) do
      if h:is_valid() then
        h:close()
      end
    end
    if focused and api.nvim_get_mode().mode:sub(1, 1) == "i" then
      vim.cmd("stopinsert")
      -- :stopinsert ends Insert mode after the current key, in the window we are back in now, and moves its cursor
      -- one character left (like <Esc>): one character right first, so it stays where it was
      local win = api.nvim_get_current_win()
      local cur = api.nvim_win_get_cursor(win)
      local line = api.nvim_buf_get_lines(api.nvim_win_get_buf(win), cur[1] - 1, cur[1], false)[1] or ""
      if cur[2] < #line then
        pcall(api.nvim_win_set_cursor, win, { cur[1], cur[2] + 1 })
      end
    end
  end
  local function cancel()
    if state.closing then
      return
    end
    close_all()
    finish(nil)
  end

  local list_buf = api.nvim_create_buf(false, true)
  local prompt_buf = api.nvim_create_buf(false, true)
  local preview_buf = L.preview and api.nvim_create_buf(false, true) or nil
  for _, b in ipairs({ list_buf, prompt_buf, preview_buf }) do
    vim.bo[b].bufhidden = "wipe"
  end

  local function on_close()
    if not state.closing then
      vim.schedule(cancel)
    end
  end

  -- never leave half-built floats behind (invalid action keys, a throwing producer or format(), ...): close what
  -- exists, wipe the buffers and let the caller see the error
  local function guard(fn)
    local ok, err = pcall(fn)
    if ok then
      return
    end
    close_all()
    for _, b in ipairs({ list_buf, prompt_buf, preview_buf }) do
      if api.nvim_buf_is_valid(b) then
        pcall(api.nvim_buf_delete, b, { force = true })
      end
    end
    error(err, 0)
  end

  guard(function()
    if L.preview then
      handles.preview = float.open({
        buf = preview_buf,
        enter = false,
        focusable = false,
        row = L.preview.row,
        col = L.preview.col,
        width = const(L.preview.width),
        height = const(L.preview.height),
        title = "Preview",
        zindex = 60,
        responsive = false,
        wo = { wrap = false, number = true, cursorline = true, winfixbuf = true },
        on_close = on_close,
      })
    end
    handles.list = float.open({
      buf = list_buf,
      enter = false,
      focusable = false,
      row = L.list.row,
      col = L.list.col,
      width = const(L.list.width),
      height = const(L.list.height),
      zindex = 60,
      responsive = false,
      wo = { wrap = false, cursorline = false, winfixbuf = true },
      on_close = on_close,
    })
    handles.prompt = float.open({
      buf = prompt_buf,
      enter = true,
      row = L.prompt.row,
      col = L.prompt.col,
      width = const(L.prompt.width),
      height = const(1),
      title = opts.title or opts.prompt or "Pick",
      title_pos = "left",
      zindex = 61,
      responsive = false,
      -- winfixbuf: `:e`, `<C-^>` or `gf` in the prompt would put another buffer into the float and wipe the prompt
      -- (its keys and autocmds with it), leaving the picker open with nothing to close it
      wo = { winfixbuf = true },
      on_close = on_close,
    })
  end)

  local function current()
    return state.matches[state.sel]
  end

  local function render_preview()
    if not (preview_buf and handles.preview and handles.preview:is_valid()) then
      return
    end
    local m = current()
    local lnum = fill_preview(preview_buf, m and preview_for(opts.preview, m.item))
    local win = handles.preview.win
    local count = api.nvim_buf_line_count(preview_buf)
    pcall(api.nvim_win_set_cursor, win, { math.min(math.max(lnum or 1, 1), count), 0 })
    api.nvim_win_call(win, function()
      vim.cmd("normal! " .. (lnum and "zz" or "zt"))
    end)
  end

  local function render_list()
    if not api.nvim_buf_is_valid(list_buf) then
      return
    end
    local n = #state.matches
    local lines = {}
    if state.loading then
      lines = { "  loading…" }
    elseif n == 0 then
      lines = { "  (no matches)" }
    else
      -- only the rows the window shows are written and highlighted (this runs on every key, also for a list of
      -- 50000 todos): `top` scrolls them so that the selection stays in view
      local height = handles.list:is_valid() and api.nvim_win_get_height(handles.list.win) or L.list.height
      height = math.max(1, height)
      if state.sel <= state.top then
        state.top = state.sel - 1
      elseif state.sel > state.top + height then
        state.top = state.sel - height
      end
      state.top = math.max(0, math.min(state.top, n - height))
      for row = 1, math.min(height, n - state.top) do
        local m = state.matches[state.top + row]
        local mark = opts.multi and (state.marks[m.index] and "● " or "  ") or ""
        lines[row] = mark .. m.text
      end
    end
    vim.bo[list_buf].modifiable = true
    api.nvim_buf_set_lines(list_buf, 0, -1, false, lines)
    vim.bo[list_buf].modifiable = false
    api.nvim_buf_clear_namespace(list_buf, ns, 0, -1)
    if state.loading or n == 0 then
      api.nvim_buf_set_extmark(list_buf, ns, 0, 0, { end_col = #lines[1], hl_group = "SlopDim" })
    else
      for row = 1, #lines do
        local m = state.matches[state.top + row]
        local prefix = opts.multi and #(state.marks[m.index] and "● " or "  ") or 0
        for _, h in ipairs(state.hls[m.index] or {}) do
          pcall(api.nvim_buf_set_extmark, list_buf, ns, row - 1, h[1] + prefix, {
            end_col = h[2] + prefix,
            hl_group = h[3],
            priority = 100,
          })
        end
        m.positions = m.positions or byte_positions(m.text, m.chars or {})
        for _, p in ipairs(m.positions) do
          local len = #(vim.fn.strcharpart(m.text:sub(p + 1), 0, 1))
          pcall(api.nvim_buf_set_extmark, list_buf, ns, row - 1, p + prefix, {
            end_col = p + prefix + math.max(len, 1),
            hl_group = "SlopMatch",
            priority = 110,
          })
        end
      end
      local row = state.sel - state.top
      api.nvim_buf_set_extmark(list_buf, ns, row - 1, 0, { line_hl_group = "SlopSelected", priority = 90 })
      if handles.list:is_valid() then
        pcall(api.nvim_win_set_cursor, handles.list.win, { row, 0 })
      end
    end
    if handles.prompt:is_valid() then
      local footer = state.loading and "…" or ("%d/%d"):format(n, #state.items)
      handles.prompt:update({ footer = footer, footer_pos = "right" })
    end
  end

  local function typed()
    return api.nvim_buf_is_valid(prompt_buf) and (api.nvim_buf_get_lines(prompt_buf, 0, 1, false)[1] or "") or ""
  end

  local function refresh()
    local query, last = typed(), state.query
    state.query = query
    if state.loading then
      state.matches = {}
    elseif vim.trim(query) == "" then
      state.matches = state.all
    else
      local pool = state.entries
      if last and vim.trim(last) ~= "" and #query > #last and vim.startswith(query, last) then
        -- typed on: what matches the longer query matched the shorter one. Filter those only, in the order of
        -- the items (matchfuzzypos() keeps it among equal scores).
        local keep = {}
        for _, m in ipairs(state.matches) do
          keep[m.index] = true
        end
        pool = {}
        for i, e in ipairs(state.entries) do
          if keep[i] then
            pool[#pool + 1] = e
          end
        end
      end
      state.matches = fuzzy(pool, state.items, query)
    end
    state.sel, state.top = 1, 0
    render_list()
    render_preview()
  end

  --- The list is filtered on TextChangedI, which does not fire while typed keys are waiting: a <CR> right behind
  --- the query (fast typing on a slow list, a paste, a macro, a mapping) would act on the list of an older query.
  local function catch_up()
    if state.query ~= typed() then
      refresh()
    end
  end

  local function move(delta)
    catch_up()
    local n = #state.matches
    if n == 0 then
      return
    end
    state.sel = ((state.sel - 1 + delta) % n) + 1
    render_list()
    render_preview()
  end

  local function accept(action)
    if state.closing then
      return
    end
    catch_up()
    local m = current()
    if not m then
      return
    end
    close_all()
    if opts.multi then
      local chosen = {}
      for i, item in ipairs(state.items) do
        if state.marks[i] then
          chosen[#chosen + 1] = item
        end
      end
      finish(#chosen > 0 and chosen or { m.item }, action)
    else
      finish(m.item, action)
    end
  end

  local function scroll_preview(dir)
    if handles.preview and handles.preview:is_valid() then
      api.nvim_win_call(handles.preview.win, function()
        vim.cmd(("normal! %s"):format(vim.keycode(dir > 0 and "<C-d>" or "<C-u>")))
      end)
    end
  end

  local maps = {
    {
      { "<C-n>", "<Down>" },
      function()
        move(1)
      end,
      "picker next",
    },
    {
      { "<C-p>", "<Up>" },
      function()
        move(-1)
      end,
      "picker previous",
    },
    {
      { "<CR>" },
      function()
        accept(nil)
      end,
      "picker select",
    },
    { { "<Esc>", "<C-c>" }, cancel, "picker cancel" },
    {
      { "<C-d>" },
      function()
        scroll_preview(1)
      end,
      "picker scroll preview down",
    },
    {
      { "<C-u>" },
      function()
        scroll_preview(-1)
      end,
      "picker scroll preview up",
    },
  }
  if opts.multi then
    maps[#maps + 1] = {
      { "<C-Space>" },
      function()
        catch_up()
        local m = current()
        if m then
          state.marks[m.index] = not state.marks[m.index] or nil
          move(1)
        end
      end,
      "picker toggle mark",
    }
  end
  for key, name in pairs(opts.actions or {}) do
    maps[#maps + 1] = {
      { key },
      function()
        accept(name)
      end,
      "picker " .. name,
    }
  end
  guard(function()
    for _, m in ipairs(maps) do
      for _, lhs in ipairs(m[1]) do
        km.set_buf(prompt_buf, { "i", "n" }, lhs, m[2], { desc = m[3], nowait = true })
      end
    end
    km.set_buf(prompt_buf, "n", "q", cancel, { desc = "picker cancel", nowait = true })

    api.nvim_create_autocmd({ "TextChangedI", "TextChanged" }, {
      buffer = prompt_buf,
      desc = "slop: picker filter",
      callback = catch_up,
    })
    api.nvim_create_autocmd("WinLeave", {
      buffer = prompt_buf,
      desc = "slop: picker close on leave",
      callback = function()
        vim.schedule(function()
          if not state.closing and handles.prompt:is_valid() and api.nvim_get_current_win() ~= handles.prompt.win then
            cancel()
          end
        end)
      end,
    })

    if opts.initial and opts.initial ~= "" then
      api.nvim_buf_set_lines(prompt_buf, 0, -1, false, { (opts.initial:gsub("\n", " ")) })
    end
    if type(items) == "table" then
      set_items(items)
    end
    refresh()

    if state.loading then
      items(function(list)
        vim.schedule(function()
          if state.closing then
            return
          end
          set_items(list or {})
          state.loading = false
          refresh()
        end)
      end)
    end
    -- last: a failure above must not leave a pending Insert mode behind
    vim.cmd("startinsert!")
  end)

  ---@type slop.picker.Handle
  local handle = {
    close = cancel,
    -- test hooks
    _state = state,
    _handles = handles,
    _bufs = { prompt = prompt_buf, list = list_buf, preview = preview_buf },
    _move = move,
    _accept = accept,
  }
  return handle
end

-- Entry point ------------------------------------------------------------------------------------

--- Pick one of `items` (list, or a function producing them asynchronously: fun(cb: fun(items: any[]))).
---@param items any[]|fun(cb: fun(items: any[]))
---@param opts slop.picker.Opts
---@return slop.picker.Handle?
function M.pick(items, opts)
  assert(type(opts) == "table" and type(opts.on_select) == "function", "slop: picker.pick needs opts.on_select")
  local backend = M.backend(opts)
  if backend == "fzf" then
    local ok, err = pcall(pick_fzf, items, opts)
    if ok then
      return nil
    end
    require("slop.core.log").warn("picker: fzf-lua failed (%s), using the builtin picker", tostring(err))
    backend = "builtin"
  end
  if backend == "select" then
    pick_select(items, opts)
    return nil
  end
  return pick_builtin(items, opts)
end

return M
