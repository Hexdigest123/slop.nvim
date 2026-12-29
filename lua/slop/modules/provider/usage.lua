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
-- A failed append can leave a previous day to retry alongside today's counts.
local pending = {} ---@type table<string, {time: integer, rows: table<string, slop.provider.Row>}>
local current ---@type string?  day of the current batch
local timer ---@type uv.uv_timer_t?
local complained = false

local function label(s)
  return type(s) == "string" and s or nil
end

local function amount(n)
  return type(n) == "number" and n >= 0 and n < math.huge and n or nil
end

local function count(n)
  return amount(n) and n % 1 == 0 and n or nil
end

local function increment(t, key, n)
  if n then
    t[key] = amount((t[key] or 0) + n) or t[key]
  end
end

--- Add `row` (any counts may be missing) to the row of its module and model in `rows`.
---@param rows table<string, slop.provider.Row>
---@param row table
local function add(rows, row)
  local key = vim.json.encode({ row.module, row.provider, row.model })
  local sum = rows[key]
  if not sum then
    sum = { module = row.module, provider = row.provider, model = row.model, cost = {} }
    for _, name in ipairs(COUNTS) do
      sum[name] = 0
    end
    rows[key] = sum
  end
  for _, name in ipairs(COUNTS) do
    increment(sum, name, count(row[name]))
  end
  for currency, cost in pairs(type(row.cost) == "table" and row.cost or {}) do
    if label(currency) then
      increment(sum.cost, currency, amount(cost))
    end
  end
end

---@param time integer
---@return string
local function file(time)
  return vim.fs.joinpath(vim.fn.stdpath("state"), "slop", "usage", os.date("%Y-%m", time) .. ".jsonl")
end

--- One append so lines of several instances do not mix. Return an error on failure.
local function append(time, rows)
  local path = file(time)
  local ok, why = pcall(vim.fn.mkdir, vim.fs.dirname(path), "p", 448) -- 0700
  if not ok then
    return why
  end
  local keys, lines = vim.tbl_keys(rows), {}
  for i, key in ipairs(keys) do
    lines[i] = vim.json.encode(vim.tbl_extend("force", rows[key], { time = time })) .. "\n"
  end
  local fd, err = uv.fs_open(path, "a+", 384) -- 0600
  if not fd then
    return err
  end
  -- A previous write may have stopped in the middle of a line.
  local stat = uv.fs_fstat(fd)
  local prefix = stat and stat.size > 0 and uv.fs_read(fd, 1, stat.size - 1) ~= "\n" and "\n" or ""
  local text = prefix .. table.concat(lines)
  local n, werr = uv.fs_write(fd, text)
  uv.fs_close(fd)
  if n ~= #text then
    -- Retry only the missing rows. A complete JSON object counts even without its newline.
    local left = (n or 0) - #prefix
    for i, line in ipairs(lines) do
      if left < #line - 1 then
        break
      end
      rows[keys[i]], left = nil, left - #line
    end
    return werr or ("short write: " .. path)
  end
end

local function schedule_flush()
  timer = timer or assert(uv.new_timer())
  timer:start(M.FLUSH_MS, 0, vim.schedule_wrap(M.flush))
end

function M.flush()
  if timer then
    timer:stop()
  end
  current = nil
  for day, batch in pairs(pending) do
    local err = append(batch.time, batch.rows)
    if not err or not next(batch.rows) then
      pending[day] = nil
    end
    if err and not complained then
      complained = true
      require("slop.core.log").scope("provider").warn("cannot save the token counts: %s", err)
    end
  end
  if next(pending) then
    schedule_flush()
  end
end

--- Record a finished request.
---@param data table  of User SlopAiRequestFinished
function M.record(data)
  if type(data) ~= "table" then
    return
  end
  local now = os.time()
  local day = os.date("%Y-%m-%d", now) --[[@as string]]
  if current and current ~= day then
    M.flush() -- a line belongs to one day
  end
  local usage = type(data.usage) == "table" and data.usage or {}
  local counted = count(usage.input) or count(usage.output) -- agents can report a price alone
  local cost = amount(usage.cost)
  local model = label(data.model) or label(data.provider) or "?"
  -- a provider without a name of its own goes by its model: its service says more
  local provider = data.provider ~= model and label(data.provider) or label(data.service) or ""
  local row = {
    module = label(data.source) or "other",
    provider = provider,
    model = model,
    requests = 1,
    input = usage.input,
    output = usage.output,
    cached = usage.cached,
    cost = cost and { [label(usage.currency) or "USD"] = cost } or nil,
    unpriced = counted and not cost and 1 or 0,
    cancelled = not counted and data.error == "cancelled" and 1 or 0,
    failed = not counted and data.error and data.error ~= "cancelled" and 1 or 0,
    silent = not counted and not data.error and 1 or 0,
  }
  add(session, row)
  if not current then
    current = day
    pending[day] = pending[day] or { time = now, rows = {} }
    schedule_flush()
  end
  add(pending[day].rows, row)
end

--- Forget the timer and the counts of this session (the files stay).
function M.close()
  M.flush()
  if timer then
    timer:close()
    timer = nil
  end
  session, pending = {}, {}
end

M.periods = { "session", "today", "week", "month" }

--- First second of a period: today, the last seven days, or this month.
---@param period "today"|"week"|"month"
---@param now? integer
---@return integer
function M.start(period, now)
  local d = os.date("*t", now or os.time()) --[[@as osdate]]
  local day = period == "month" and 1 or period == "week" and d.day - 6 or d.day
  local first = { year = d.year, month = d.month, day = day, hour = 0 } -- day <= 0: the month before
  local start = os.time(first)
  local before = os.date("*t", start - 1) --[[@as osdate]]
  if before.day == os.date("*t", start).day then
    -- When midnight occurs twice, os.time may have picked the second one.
    first.isdst = before.isdst
    start = os.time(first)
  end
  return start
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
    local now = os.time()
    local from = M.start(period, now)
    local paths = { [file(from)] = true, [file(now)] = true }
    for _, batch in pairs(pending) do
      if batch.time >= from and batch.time <= now then
        for _, row in pairs(batch.rows) do
          add(rows, row)
        end
      end
    end
    for path in pairs(paths) do
      local f = io.open(path, "r")
      while f do
        local line = f:read()
        if not line then
          break
        end
        -- (a line cut off by a full disk is no reason to lose the others)
        local ok, row = pcall(vim.json.decode, line)
        if ok and type(row) == "table" and type(row.time) == "number" and row.time >= from and row.time <= now then
          if label(row.module) and label(row.provider) and label(row.model) then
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
    elseif a.provider ~= b.provider then
      return a.provider < b.provider
    end
    return a.model < b.model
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
