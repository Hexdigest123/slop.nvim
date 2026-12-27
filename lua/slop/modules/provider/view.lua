--- The window of :Slop provider usage.
local usage = require("slop.modules.provider.usage")

local api = vim.api
local M = {}

---@param n number
---@return string
function M.tokens(n)
  if n >= 1e6 then
    return ("%.1fM"):format(n / 1e6)
  elseif n >= 1000 then
    return ("%.1fk"):format(n / 1000)
  end
  return ("%d"):format(n)
end

local SIGNS = { USD = "$", EUR = "€", GBP = "£" }

--- "$0.0123", or "≥$0.0123" when some of the requests named no price. "" without any.
---@param row slop.provider.Row
---@return string
function M.cost(row)
  local out = {}
  for currency, amount in vim.spairs(row.cost) do
    local digits = (amount >= 1 or amount == 0) and 2 or amount >= 0.01 and 3 or 4
    local text = ("%." .. digits .. "f"):format(amount)
    if amount > 0 and tonumber(text) == 0 then
      text = "<0.0001"
    end
    local sign = SIGNS[currency]
    out[#out + 1] = sign and text:gsub("^<?", "%0" .. sign) or text .. " " .. currency
  end
  local text = table.concat(out, " + ")
  return text ~= "" and row.unpriced > 0 and "≥" .. text or text
end

--- Requests whose tokens nobody reported, by reason.
local function uncounted(total)
  local out = {}
  for _, reason in ipairs({
    { total.cancelled, "cancelled" },
    { total.failed, "failed" },
    { total.silent, "answered without naming them" },
  }) do
    if reason[1] > 0 then
      out[#out + 1] = ("%d %s"):format(reason[1], reason[2])
    end
  end
  return #out > 0 and "Without token counts: " .. table.concat(out, ", ") .. "." or nil
end

---@param rows slop.provider.Row[]
---@param width integer  columns to fit into
---@return string[] lines, integer? total  row of the sum (0-based)
function M.lines(rows, width)
  if #rows == 0 then
    return { "No requests." }
  end
  local total = usage.total(rows)
  local cells = { { "module", "model", "requests", "input", "cached", "output", "cost" } }
  for _, row in ipairs(#rows > 1 and vim.list_extend(vim.list_slice(rows), { total }) or rows) do
    local counted = row.input + row.output > 0
    cells[#cells + 1] = {
      row.module,
      row.provider ~= "" and row.provider .. " · " .. row.model or row.model,
      tostring(row.requests),
      counted and M.tokens(row.input) or "",
      row.cached > 0 and M.tokens(row.cached) or "",
      counted and M.tokens(row.output) or "",
      M.cost(row),
    }
  end
  local cols, used = {}, 0
  for i = 1, #cells[1] do
    cols[i] = 0
    for _, row in ipairs(cells) do
      cols[i] = math.max(cols[i], api.nvim_strwidth(row[i]))
    end
    used = used + cols[i] + 2
  end
  -- the model gives way first: its end tells models apart, so the start is cut
  cols[2] = math.max(12, math.min(cols[2], cols[2] - (used - width)))
  local lines = {}
  for i, row in ipairs(cells) do
    local out = {}
    for c, text in ipairs(row) do
      local over = api.nvim_strwidth(text) - cols[c]
      if over > 0 then
        text = "…" .. vim.fn.strcharpart(text, over + 1)
      end
      local fill = (" "):rep(cols[c] - api.nvim_strwidth(text))
      out[c] = c <= 2 and text .. fill or fill .. text
    end
    if #rows > 1 and i == #cells then
      lines[#lines + 1] = ""
    end
    lines[#lines + 1] = (table.concat(out, "  "):gsub("%s+$", ""))
  end
  local last = #rows > 1 and #lines - 1 or nil
  local note = uncounted(total)
  if note then
    vim.list_extend(lines, { "", note })
  end
  return lines, last
end

local titles = {
  session = "this session",
  today = "today",
  week = "last 7 days",
  month = os.date("%B %Y"),
}

local window ---@type slop.float.Handle?

function M.close()
  if window then
    window:close()
    window = nil
  end
end

--- Show the counts of a period. s, t, w and m switch it.
---@param period "session"|"today"|"week"|"month"
---@return slop.float.Handle
function M.open(period)
  M.close()
  titles.month = os.date("%B %Y") --[[@as string]]
  local lines, total = M.lines(usage.rows(period), math.max(40, vim.o.columns - 6))
  local width = 44
  for _, line in ipairs(lines) do
    width = math.max(width, api.nvim_strwidth(line))
  end
  local h = require("slop.core.ui.float").open({
    title = "AI usage · " .. titles[period],
    footer = "session · today · week · month (s t w m)",
    width = width,
    height = function(_, rows)
      return math.max(1, math.min(#lines, rows - 6))
    end,
    close_keys = { "q", "<Esc>" },
    bo = { filetype = "slopusage" },
    wo = { wrap = false },
    on_close = function()
      window = nil
    end,
  })
  api.nvim_buf_set_lines(h.buf, 0, -1, false, lines)
  vim.bo[h.buf].modifiable = false
  local ns = require("slop.core.util").ns("provider")
  if #lines > 1 then
    api.nvim_buf_set_extmark(h.buf, ns, 0, 0, { end_row = 1, hl_group = "SlopProviderHead" })
  end
  if total then
    api.nvim_buf_set_extmark(
      h.buf,
      ns,
      total,
      0,
      { end_row = total + 1, hl_group = "SlopProviderTotal", strict = false }
    )
  end
  for _, other in ipairs(usage.periods) do
    vim.keymap.set("n", other:sub(1, 1), function()
      M.open(other)
    end, { buf = h.buf, nowait = true, desc = "slop: usage of " .. titles[other] })
  end
  window = h
  return h
end

return M
