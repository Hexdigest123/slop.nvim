--- Hand review comments to Edit: one request per piece of code, however many comments it has.
local M = {}
local api = vim.api
local comments = require("slop.modules.review.comments")

local MAX_SCOPE = 150 -- lines of a function that is replaced as a whole
local AROUND = 20 -- lines above and below a comment elsewhere

--- The code an edit may replace to resolve a comment: the outermost function around it that is not too long, as the
--- cause can be outside of the callback that has the comment.
---@param buf integer
---@param c slop.review.Comment
---@return integer first, integer last  1-based
local function region(buf, c)
  local indent = (c.lines[1] or ""):match("^%s*")
  local ok, scopes = pcall(require("slop.core.ts").scopes, buf, { c.first - 1, #indent }, {
    kinds = { "function", "method" },
  })
  for _, scope in ipairs(ok and scopes or {}) do
    local r = scope.range
    local first, last = r[1] + 1, r[3] + (r[4] == 0 and 0 or 1)
    if first <= c.first and last >= c.last and last - first < MAX_SCOPE then
      return first, last
    end
  end
  return math.max(1, c.first - AROUND), math.min(api.nvim_buf_line_count(buf), c.last + AROUND)
end

---@class slop.review.Group
---@field buf integer
---@field first integer  1-based
---@field last integer
---@field comments slop.review.Comment[]

--- Comments whose code overlaps share a group: two edits of the same lines would undo each other.
---@param list slop.review.Comment[]
---@return slop.review.Group[]
function M.groups(list)
  comments.remove(function(c)
    return not c.buf and not vim.uv.fs_stat(c.path)
  end)
  local all = {}
  for _, c in ipairs(list) do
    if not c.fixing and (c.buf or vim.uv.fs_stat(c.path)) then
      if not c.buf then
        local buf = vim.fn.bufadd(c.path)
        vim.bo[buf].buflisted = true
        vim.fn.bufload(buf)
        comments.load(buf)
      end
      local first, last = region(c.buf, c)
      all[#all + 1] = { buf = c.buf, first = first, last = last, comments = { c } }
    end
  end
  table.sort(all, function(a, b)
    if a.buf ~= b.buf then
      return a.buf < b.buf
    end
    return a.first < b.first
  end)
  local out = {}
  for _, g in ipairs(all) do
    local prev = out[#out]
    if prev and prev.buf == g.buf and g.first <= prev.last then
      prev.last = math.max(prev.last, g.last)
      vim.list_extend(prev.comments, g.comments)
    else
      out[#out + 1] = g
    end
  end
  return out
end

--- Edit attaches the file for every "@name" that follows a blank. Only the user may choose files to send: not a model
--- that was asked about someone's changes, nor a line of code.
---@param c slop.review.Comment
---@return string
local function words(c)
  return c.ai and (" " .. c.text):gsub("(%s)(@%S+)", "%1`%2`"):sub(2) or c.text
end

---@param c slop.review.Comment
---@return string
local function place(c)
  local where = c.first == c.last and "line " .. c.first or ("lines %d-%d"):format(c.first, c.last)
  local code = vim.trim(c.lines[1] or ""):gsub("%s@.*", " …")
  if code == "" then
    return where
  end
  return ("%s (`%s`)"):format(where, require("slop.services.ai.context").take_head({ code }, 100)[1])
end

--- (Edit shows the start of it above the changes: the comment comes first.)
---@param group slop.review.Group
---@return string
function M.instruction(group)
  local list = group.comments
  if #list == 1 then
    local text = "Review comment: %s\nIt is on %s. Resolve it and change nothing else."
    return text:format(words(list[1]), place(list[1]))
  end
  table.sort(list, function(a, b)
    return a.first < b.first or (a.first == b.first and a.id < b.id)
  end)
  local out = { "Review comments:" }
  for i, c in ipairs(list) do
    out[#out + 1] = ("%d. On %s: %s"):format(i, place(c), (words(c):gsub("\n", "\n   ")))
  end
  out[#out + 1] = "Resolve them and change nothing else."
  return table.concat(out, "\n")
end

--- Start the requests. Edit shows each answer as an inline diff to accept or reject.
---@param groups slop.review.Group[]
---@return integer started
function M.start(groups)
  local edit = require("slop").edit
  for i, group in ipairs(groups) do
    local id = edit.start({
      buf = group.buf,
      lines = { group.first - 1, group.last - 1 },
      instruction = M.instruction(group),
    })
    -- (without an id, or if it failed right away, Edit has said why; that holds for the others, too)
    local running = id and vim.iter(edit.requests()):any(function(r)
      return r.id == id
    end)
    if not running then
      return i - 1
    end
    for _, c in ipairs(group.comments) do
      comments.set_fixing(c, id)
    end
  end
  return #groups
end

--- An edit is over: its comments are resolved if (part of) it was accepted, otherwise they are open again.
---@param id integer
---@param result string
function M.done(id, result)
  local resolved = result == "accepted" or result == "partial"
  -- The preview can have deleted the lines of a comment, hiding it from list().
  comments.remove(function(c)
    if c.fixing ~= id then
      return false
    end
    if not resolved then
      comments.set_fixing(c, nil, result == "rejected")
    end
    return resolved
  end)
end

return M
