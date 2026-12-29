--- progress: the task model (no UI). Items are keyed per source ("lsp:<client>:<s|n>:<token>", "native:<s|n>:<id>",
--- "ai:<id>"; s|n = string or number token); finished items linger `linger` ms, then drop out. Every finished item goes
--- to the history ring.
---@class slop.progress.store
local M = {}

---@alias slop.progress.Status "running"|"success"|"failed"|"cancel"

---@class slop.progress.Item
---@field key string
---@field origin "lsp"|"native"|"ai"
---@field group string                 display group: LSP client name, Progress source, "slop"
---@field raw_group? string            exact source name when it differs from the single-line label
---@field title string
---@field message string
---@field percent? integer
---@field status slop.progress.Status
---@field started number               ms (monotonic)
---@field finished? number             ms (monotonic)
---@field ms? integer                  duration, once finished
---@field time? integer                os.time() at finish
---@field client_id? integer           origin "lsp"
---@field ai_id? integer               origin "ai", or a native item merged with an AI request
---@field ai_kind? string             chat or fim, for source filtering
---@field progress_id? string         native spinner ID, also supplied by its AI request
---@field cancel_id? string           available cancellation target on public items()
---@field detail? string               extra info kept for the history ("provider · model")

local items = {} ---@type table<string, slop.progress.Item>
local seq = {} ---@type table<string, integer>  key -> insertion number (display order)
local group_seq = {} ---@type table<string, integer>
local counter = 0
local history = {} ---@type slop.progress.Item[]
local cfg = { linger = 2000, history_size = 100 }

--- Monotonic milliseconds (overridable in tests).
---@return number
function M.now()
  return vim.uv.hrtime() / 1e6
end

---@param c {linger: integer, history_size: integer}
function M.configure(c)
  -- A longer linger must not revive results that expired between two ticks.
  if c.linger > cfg.linger then
    M.prune()
  end
  cfg = c
  while #history > cfg.history_size do
    table.remove(history, 1)
  end
end

-- field -> the type it must have. Anything else is ignored, so no source can poison an item: LSP JSON null arrives
-- as vim.NIL (truthy userdata) and the view concatenates the text fields and %d-formats the percentage.
local FIELDS = {
  group = "string",
  title = "string",
  message = "string",
  detail = "string",
  origin = "string",
  percent = "number",
  client_id = "number",
  ai_id = "number",
  ai_kind = "string",
  progress_id = "string",
}

--- One window line per item. Match each run of whitespace once, including long indentation without a newline.
---@param s string
---@return string
function M.single_line(s)
  -- A NUL also turns a Lua string into a Blob for strdisplaywidth().
  return vim.trim((s:gsub("[%s%z]+", function(ws)
    return ws:find("[\r\n]") and " " or string.rep(" ", #ws)
  end)))
end

---@param item slop.progress.Item
---@param fields table
local function apply(item, fields)
  for f, want in pairs(FIELDS) do
    local v = fields[f]
    if want == "string" and type(v) == "number" then
      v = tostring(v)
    end
    if type(v) == want then
      if want == "string" and f ~= "progress_id" then
        local raw = v
        v = M.single_line(v)
        if f == "group" then
          item.raw_group = raw ~= v and raw or nil
        end
      end
      item[f] = v
    end
  end
  -- An update or final message can be the first event from this group.
  if not group_seq[item.group] then
    counter = counter + 1
    group_seq[item.group] = counter
  end
end

---@param key string
---@param fields table
---@return slop.progress.Item
local function create(key, fields)
  local item = {
    key = key,
    origin = "native", -- defaults: apply() sets the given (well-typed) origin / group
    group = "slop",
    title = "",
    message = "",
    status = "running",
    started = M.now(),
  }
  apply(item, fields)
  counter = counter + 1
  items[key] = item
  seq[key] = counter
  return item
end

--- Create or update a running item. A finished item with the same key is revived.
---@param key string
---@param fields table  any slop.progress.Item field (origin/group needed on creation)
---@param restart? boolean start a new run even if the previous end was missed
---@return slop.progress.Item item, boolean created
function M.update(key, fields, restart)
  local item = items[key]
  if not item then
    return create(key, fields), true
  end
  if restart or item.status ~= "running" then
    -- A pending picker retains the old object. Keep the display order, but give this run a fresh identity.
    item = vim.deepcopy(item)
    items[key] = item
    item.status, item.finished, item.ms, item.time = "running", nil, nil, nil
    -- a new run: the percentage of the finished one (100 after a success) is not its progress
    item.percent = nil
    item.started = M.now()
  end
  apply(item, fields)
  return item, false
end

--- Finish an item (created first when unknown and `fields` has an origin). Pushes a copy to the history.
---@param key string
---@param status slop.progress.Status
---@param fields? table
---@return slop.progress.Item?
function M.finish(key, status, fields)
  local item = items[key]
  if not item then
    if not (fields and type(fields.origin) == "string") then
      return nil
    end
    item = create(key, fields)
  elseif item.status ~= "running" then
    return item
  else
    apply(item, fields or {})
  end
  local t = M.now()
  item.status = status
  item.finished = t
  item.ms = math.floor(t - item.started)
  item.time = os.time()
  if status == "success" and item.percent then
    item.percent = 100
  end
  history[#history + 1] = vim.deepcopy(item)
  while #history > cfg.history_size do
    table.remove(history, 1)
  end
  return item
end

---@param key string
---@return slop.progress.Item?
function M.get(key)
  return items[key]
end

---@param key string
function M.remove(key)
  items[key], seq[key] = nil, nil
end

--- Transfer a task to its spinner without restarting it or moving it past newer tasks.
--- Give it a new identity so a pending cancellation picker cannot follow a change of owner.
---@param item slop.progress.Item
---@param key string
---@return slop.progress.Item
function M.rekey(item, key)
  local moved = vim.deepcopy(item)
  moved.key = key
  items[key], seq[key] = moved, seq[item.key]
  M.remove(item.key)
  return moved
end

--- First item matching `pred` (live object, not a copy).
---@param pred fun(item: slop.progress.Item): boolean
---@return slop.progress.Item?
function M.find(pred)
  local best
  for key, item in pairs(items) do
    if pred(item) and (not best or seq[key] < seq[best.key]) then
      best = item
    end
  end
  return best
end

--- Drop finished items older than `linger`. Returns true when something was removed.
---@param t? number
---@return boolean
function M.prune(t)
  t = t or M.now()
  local changed = false
  for key, item in pairs(items) do
    if item.finished and t - item.finished >= cfg.linger then
      M.remove(key)
      changed = true
    end
  end
  if not next(items) then
    group_seq = {}
  end
  return changed
end

---@return integer running, integer total
function M.count()
  local running, total = 0, 0
  for _, item in pairs(items) do
    total = total + 1
    if item.status == "running" then
      running = running + 1
    end
  end
  return running, total
end

--- Current items (copies) in display order: by group (first seen), then by start.
---@return slop.progress.Item[]
function M.items()
  local out = {}
  for _, item in pairs(items) do
    out[#out + 1] = item
  end
  table.sort(out, function(a, b)
    local ga, gb = group_seq[a.group] or 0, group_seq[b.group] or 0
    if ga ~= gb then
      return ga < gb
    end
    return seq[a.key] < seq[b.key]
  end)
  return vim.deepcopy(out)
end

--- Finished items, oldest first (copies).
---@return slop.progress.Item[]
function M.history()
  return vim.deepcopy(history)
end

--- Clear the current items ("items", default), the history ("history") or both ("all").
---@param what? "items"|"history"|"all"
function M.clear(what)
  what = what or "items"
  if what == "items" or what == "all" then
    items, seq, group_seq = {}, {}, {}
  end
  if what == "history" or what == "all" then
    history = {}
  end
end

--- Forget everything (teardown / tests).
function M.reset()
  items, seq, group_seq, history, counter = {}, {}, {}, {}, 0
end

return M
