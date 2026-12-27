--- Tokens and costs per module, provider and model, as the providers report them.
---
---   stdpath("state")/slop/usage/<YYYY-MM>.jsonl
---
--- Every line holds what one Neovim added for one model since its last line. Lines are only ever appended, so
--- instances that run side by side do not overwrite each other. They hold counts and names, never any text.
local M = {}

local uv = vim.uv

M.FLUSH_MS = 5 * 60 * 1000

---@class slop.provider.Row
---@field module string
---@field provider string
---@field model string
---@field requests integer
---@field input integer                 tokens, cached ones included
---@field output integer
---@field cached integer
---@field cost table<string, number>    currency -> amount
---@field unpriced integer              requests with counts but without a cost
---@field cancelled integer             requests without counts ...
---@field failed integer
---@field silent integer                ... that were answered all the same

local COUNTS = { "requests", "input", "output", "cached", "unpriced", "cancelled", "failed", "silent" }

local session = {} ---@type table<string, slop.provider.Row>
local pending = {} ---@type table<string, slop.provider.Row>  not written yet
local since ---@type integer?  time of the oldest pending request
local timer ---@type uv.uv_timer_t?
local complained = false

--- Add `row` (any counts may be missing) to the row of its module and model in `rows`.
---@param rows table<string, slop.provider.Row>
---@param row table
local function add(rows, row)
  local key = table.concat({ row.module, row.provider, row.model }, "\0")
  local sum = rows[key]
  if not sum then
    sum = { module = row.module, provider = row.provider, model = row.model, cost = {} }
    for _, name in ipairs(COUNTS) do
      sum[name] = 0
    end
    rows[key] = sum
  end
  for _, name in ipairs(COUNTS) do
    sum[name] = sum[name] + (type(row[name]) == "number" and row[name] or 0)
  end
  for currency, amount in pairs(type(row.cost) == "table" and row.cost or {}) do
    if type(amount) == "number" then
      sum.cost[currency] = (sum.cost[currency] or 0) + amount
    end
  end
end

---@param time integer
---@return string
local function file(time)
  return vim.fs.joinpath(vim.fn.stdpath("state"), "slop", "usage", os.date("%Y-%m", time) .. ".jsonl")
end

--- Write what is pending (one append: lines of several instances do not mix).
function M.flush()
  if timer then
    timer:stop()
  end
  if not since then
    return
  end
  local lines = {}
  for _, row in pairs(pending) do
    lines[#lines + 1] = vim.json.encode(vim.tbl_extend("force", row, { time = since })) .. "\n"
  end
  local path = file(since)
  pending, since = {}, nil
  vim.fn.mkdir(vim.fs.dirname(path), "p", 448) -- 0700
  local fd, err = uv.fs_open(path, "a", 384) -- 0600
  if fd then
    _, err = uv.fs_write(fd, table.concat(lines))
    uv.fs_close(fd)
  end
  if err and not complained then
    complained = true
    require("slop.core.log").scope("provider").warn("cannot save the token counts: %s", err)
  end
end

--- Record a finished request.
---@param data table  of User SlopAiRequestFinished
function M.record(data)
  local now = os.time()
  if since and os.date("%Y-%m-%d", since) ~= os.date("%Y-%m-%d", now) then
    M.flush() -- a line belongs to one day
  end
  local usage = type(data.usage) == "table" and data.usage or {}
  local counted = usage.input ~= nil or usage.output ~= nil or usage.cost ~= nil
  local model = data.model or data.provider or "?"
  -- a provider without a name of its own goes by its model: its service says more
  local provider = data.provider ~= model and data.provider or data.service or ""
  local row = {
    module = data.source or "other",
    provider = provider,
    model = model,
    requests = 1,
    input = usage.input,
    output = usage.output,
    cached = usage.cached,
    cost = usage.cost and { [usage.currency or "USD"] = usage.cost } or nil,
    unpriced = counted and not usage.cost and 1 or 0,
    cancelled = not counted and data.error == "cancelled" and 1 or 0,
    failed = not counted and data.error and data.error ~= "cancelled" and 1 or 0,
    silent = not counted and not data.error and 1 or 0,
  }
  add(session, row)
  add(pending, row)
  if not since then
    since = now
    timer = timer or assert(uv.new_timer())
    timer:start(M.FLUSH_MS, 0, vim.schedule_wrap(M.flush))
  end
end

--- Forget the timer and the counts of this session (the files stay).
function M.close()
  M.flush()
  if timer then
    timer:close()
    timer = nil
  end
  session = {}
end

M.periods = { "session", "today", "week", "month" }

--- First second of a period: today, the last seven days, or this month.
---@param period "today"|"week"|"month"
---@return integer
function M.start(period)
  local d = os.date("*t") --[[@as osdate]]
  local day = period == "month" and 1 or period == "week" and d.day - 6 or d.day
  return os.time({ year = d.year, month = d.month, day = day, hour = 0 }) -- (day <= 0: the month before)
end

--- Sums per module and model, the largest first.
---@param period "session"|"today"|"week"|"month"
---@return slop.provider.Row[]
function M.rows(period)
  local rows = {}
  if period == "session" then
    rows = vim.deepcopy(session)
  else
    M.flush()
    local from = M.start(period)
    local paths = { [file(from)] = true, [file(os.time())] = true }
    for path in pairs(paths) do
      local f = io.open(path, "r")
      for line in f and f:lines() or function() end do
        -- (a line cut off by a full disk is no reason to lose the others)
        local ok, row = pcall(vim.json.decode, line)
        if ok and type(row) == "table" and type(row.time) == "number" and row.time >= from then
          local named = type(row.module) == "string" and type(row.provider) == "string"
          if named and type(row.model) == "string" then
            add(rows, row)
          end
        end
      end
      if f then
        f:close()
      end
    end
  end
  local out = vim.tbl_values(rows)
  table.sort(out, function(a, b)
    local x, y = a.input + a.output, b.input + b.output
    if x ~= y then
      return x > y
    elseif a.module ~= b.module then
      return a.module < b.module
    end
    return a.provider .. a.model < b.provider .. b.model
  end)
  return out
end

--- One row that sums up all of `rows`.
---@param rows slop.provider.Row[]
---@return slop.provider.Row
function M.total(rows)
  local sum = {}
  for _, row in ipairs(rows) do
    add(sum, vim.tbl_extend("force", row, { module = "total", provider = "", model = "" }))
  end
  local _, total = next(sum)
  if not total then
    add(sum, { module = "total", provider = "", model = "" })
    _, total = next(sum)
  end
  return total
end

return M
