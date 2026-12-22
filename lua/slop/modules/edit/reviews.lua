--- Navigate every module's inline reviews. A picker backend may persist its items: keep
--- handles (which contain unredacted buffer text), titles and previews out of them.
local M = {}
local api = vim.api
local diff = require("slop.core.ui.diff")
local util = require("slop.core.util")
local secrets = require("slop.core.secrets")

local function notify(msg, level)
  require("slop.core.log").scope("edit").notify(msg, level or vim.log.levels.WARN)
end

local function name(buf)
  local path = api.nvim_buf_get_name(buf)
  if path == "" or path:match("^%a[%w+.-]*://") then
    return ("[buffer %d]"):format(buf)
  end
  local _, masked = secrets.redact_text(path, buf)
  if masked > 0 or secrets.is_blocked(buf) or secrets.is_blocked(path) then
    return ("[protected buffer %d]"):format(buf)
  end
  return (vim.fn.fnamemodify(path, ":~:."):gsub("%c", "?"))
end

---@class slop.edit.Review
---@field id integer
---@field buf integer
---@field name string
---@field line? integer                     1-based preview position, when known
---@field range? {[1]: integer, [2]: integer}  0-based, end-exclusive preview rows
---@field count integer                       pending hunks

---@return slop.edit.Review[]
function M.list()
  local items = {}
  for _, r in ipairs(diff.pending()) do
    items[#items + 1] = {
      id = r.handle.id,
      buf = r.buf,
      name = name(r.buf),
      line = r.range and math.min(r.range[1] + 1, api.nvim_buf_line_count(r.buf)),
      range = r.range,
      count = r.count,
    }
  end
  return items
end

local function focus(buf)
  if api.nvim_get_current_buf() == buf and api.nvim_win_get_config(0).relative == "" then
    return true
  end
  for _, win in ipairs(api.nvim_tabpage_list_wins(0)) do
    if api.nvim_win_get_buf(win) == buf and api.nvim_win_get_config(win).relative == "" then
      api.nvim_set_current_win(win)
      return true
    end
  end
  local ok, err = util.focus_file_window()
  if not ok then
    return false, err
  end
  if not util.buf_valid(buf) then
    return false
  end
  local hidden = vim.bo.bufhidden
  if (vim.bo.modified and not vim.o.hidden) or (hidden ~= "" and hidden ~= "hide") then
    vim.cmd.sbuffer(buf)
  else
    api.nvim_set_current_buf(buf)
  end
  return true
end

-- BufEnter may have settled the review. Navigate the remaining hunks even when a rewrite
-- made the enclosing range uncertain, or the original first hunk was already accepted.
local function first_hunk(handle)
  local first = handle:is_active() and handle:hunk_at(0)
  if not handle:is_active() then
    return false
  end
  api.nvim_win_set_cursor(0, { 1, 0 })
  if first then
    vim.cmd("normal! zv")
    return true
  end
  return handle:next()
end

--- Resolve by review id, never by the old row: the hunk may have moved or been decided in the picker.
---@param id integer
---@return boolean
function M.jump(id)
  for _, r in ipairs(diff.pending()) do
    if r.handle.id == id then
      local ok, focused, err = pcall(focus, r.buf)
      if not ok or not focused or api.nvim_get_current_buf() ~= r.buf then
        local code = tostring(ok and err or focused):match("E%d+")
        notify("Cannot open a window for this review" .. (code and " (" .. code .. ")" or ""))
        return false
      end
      if first_hunk(r.handle) then
        return true
      end
      break
    end
  end
  notify("This review is no longer pending")
  return false
end

---@return slop.picker.Handle?
function M.pick()
  local items = M.list()
  if #items == 0 then
    notify("No pending inline reviews", vim.log.levels.INFO)
    return
  end
  return require("slop.core.ui.picker").pick(items, {
    prompt = "Pending inline reviews",
    format = function(r)
      return ("#%d %s:%s · %d %s"):format(r.id, r.name, r.line or "?", r.count, r.count == 1 and "hunk" or "hunks")
    end,
    on_select = function(item)
      if item then
        M.jump(item.id)
      end
    end,
  })
end

return M
