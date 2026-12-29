--- Ephemeral highlights for the lines Neovim draws, including the first redraw of an edit.
local convert = require("slop.modules.color.convert")
local lsp = require("slop.modules.color.lsp")
local parse = require("slop.modules.color.parse")
local util = require("slop.core.util")
local api = vim.api
local ns = util.ns("color")
local M = {}

-- Use the fixed xterm cube or gray ramp, whichever is closer. Recheck contrast on the approximated shade.
local function palette(rgb)
  local r, g, b = convert.channels(rgb)
  local function level(v)
    local i = v < 48 and 0 or math.max(1, math.floor((v - 35) / 40))
    return i, i == 0 and 0 or 55 + i * 40
  end
  local ri, cr = level(r)
  local gi, cg = level(g)
  local bi, cb = level(b)
  local i = math.max(0, math.min(23, math.floor(((r + g + b) / 3 - 3) / 10)))
  local gray = 8 + i * 10
  if (r - gray) ^ 2 + (g - gray) ^ 2 + (b - gray) ^ 2 < (r - cr) ^ 2 + (g - cg) ^ 2 + (b - cb) ^ 2 then
    return 232 + i, gray * 0x010101
  end
  return 16 + ri * 36 + gi * 6 + bi, cr * 65536 + cg * 256 + cb
end

-- Neovim never frees a highlight group name (E849). Bound the number even when scrolling through
-- generated palettes. Equivalent spellings and alpha blends with the same result share a group.
local groups, count, checked = {}, 0, {}
local function group(rgb)
  if not groups[rgb] and count >= 4096 then
    rgb = select(2, palette(rgb))
  end
  local name = groups[rgb]
  if name then
    -- :highlight clear and :noautocmd colorscheme bypass ColorScheme. Check each visible shade once per redraw.
    if checked[rgb] or next(api.nvim_get_hl(0, { name = name, create = false })) then
      checked[rgb] = true
      return name
    end
  else
    name = ("SlopColor%06X"):format(rgb)
    groups[rgb], count = name, count + 1
  end
  local index, approx = palette(rgb)
  util.hl({
    [name] = {
      fg = convert.foreground(rgb),
      bg = rgb,
      ctermfg = convert.foreground(approx) == 0 and 16 or 231,
      ctermbg = index,
    },
  })
  checked[rgb] = true
  return name
end

local config, enabled
local base, resolved

local function on_start()
  if not enabled then
    return false
  end
  lsp.prune()
  local normal = api.nvim_get_hl(0, { name = "Normal", link = false })
  base = normal.bg or (vim.o.background == "light" and 0xffffff or 0)
  resolved, checked = {}, {}
end

local function on_win(_, _, buf)
  local bo = vim.bo[buf]
  if bo.buftype ~= "" or bo.binary or vim.tbl_contains(config.exclude, bo.filetype) then
    lsp.clear(buf)
    return false
  end
  resolved[buf] = lsp.current(buf)
end

local function on_line(_, win, buf, row)
  -- Check offsets before copying a potentially megabyte-long minified line into Lua.
  local limit = config.max_line_len
  if limit and api.nvim_buf_get_offset(buf, row + 1) - api.nvim_buf_get_offset(buf, row) > limit + 1 then
    return
  end
  local line = api.nvim_buf_get_lines(buf, row, row + 1, false)[1]
  if not line or (limit and #line > limit) then
    return
  end
  local sources = resolved[buf]
  local masks
  local function draw(col, end_col, rgb)
    if not masks then
      local cloak = package.loaded["slop.modules.cloak.render"]
      masks = cloak and cloak.masked_spans(win, buf, row, line) or {}
    end
    for _, span in ipairs(masks) do
      if span.col < end_col and span.end_col > col then
        return
      end
    end
    api.nvim_buf_set_extmark(buf, ns, row, col, {
      end_col = end_col,
      hl_group = group(rgb),
      ephemeral = true,
      -- Neovim gives documentColor marks priority 4096 and renders them as opaque.
      priority = sources and 4097 or 160,
    })
    return true
  end
  if not sources then
    return parse.scan(line, base, draw)
  end
  -- A server may color an entire expression containing a literal, e.g. bg-[#ff0000]/50.
  local ranges = {}
  lsp.each(sources, buf, row, line, function(col, end_col, c)
    ranges[#ranges + 1] = { col, end_col }
    return draw(col, end_col, convert.over(base, c.alpha or 1, c.red, c.green, c.blue))
  end)
  table.sort(ranges, function(a, b)
    return a[1] < b[1]
  end)
  local i = 1
  parse.scan(line, base, function(col, end_col, rgb)
    while ranges[i] and ranges[i][2] <= col do
      i = i + 1
    end
    if not ranges[i] or ranges[i][1] >= end_col then
      draw(col, end_col, rgb)
    end
  end)
end

function M.refresh(cfg)
  config = cfg
  api.nvim__redraw({ valid = false, flush = false })
end

function M.is_enabled()
  return enabled == true
end

function M.set_enabled(value)
  if config and enabled ~= value then
    enabled = value
    if not value then
      lsp.stop()
    end
    M.refresh(config)
  end
end

function M.start(cfg)
  enabled = true
  api.nvim_create_autocmd("BufUnload", {
    group = util.augroup("color"),
    callback = function(ev)
      lsp.clear(ev.buf)
    end,
  })
  api.nvim_set_decoration_provider(ns, { on_start = on_start, on_win = on_win, on_line = on_line })
  M.refresh(cfg)
end

function M.stop()
  enabled, resolved = false, nil
  api.nvim_set_decoration_provider(ns, {})
  lsp.stop()
  M.refresh(nil)
end

return M
