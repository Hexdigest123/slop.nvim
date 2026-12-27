--- Keep Doc's original text recoverable across generation, async edits and other inline reviews.
local M = {}
local api = vim.api
local target = require("slop.modules.doc.target")
local proposals = setmetatable({}, { __mode = "k" })

-- A diff is already in the buffer. Do not send it as the original doc or implicitly accept it
-- by showing another review over it. Unknown ranges cannot safely be ruled out.
local function overlaps(t)
  local diff = package.loaded["slop.core.ui.diff"]
  local found = {}
  local first, last = math.min(t.range[1], t.rows[1]), t.rows[2] + 1
  for _, h in ipairs(diff and diff.list(t.buf) or {}) do
    local r = h:range()
    if not r or (r[1] < last and (r[2] > first or r[1] == first)) then
      found[#found + 1] = h
    end
  end
  return found
end

local function same_item(a, b)
  return a and b and a.lang == b.lang and a.type == b.type and a.kind == b.kind and a.name == b.name
end

local function resolve(t, delta)
  local pos = { t.pos[1] + delta, t.pos[2] }
  local fresh = target.find(t.buf, pos, t.kind)
  if same_item(fresh, t) and fresh.filetype == t.filetype and vim.deep_equal(fresh.pos, pos) then
    return fresh
  end
end

local settle = "accept or reject the overlapping review before generating a doc comment"

-- Only an untouched Doc proposal for this exact item may be withdrawn automatically. A partial
-- decision, edited proposal or another module's review belongs to the user.
function M.prepare(buf, pos, kind)
  local t, err = target.find(buf, pos, kind)
  if not t then
    return nil, err
  end
  local pending = overlaps(t)
  if #pending == 0 then
    return t
  end
  local h = pending[1]
  local proposal = proposals[h]
  if
    #pending ~= 1
    or not same_item(proposal, t)
    or not vim.deep_equal(proposal.lines, t.doc)
    or not vim.deep_equal(h:range(), t.range)
  then
    return nil, settle
  end
  for _, hunk in ipairs(h:hunks()) do
    if hunk.state ~= "pending" then
      return nil, settle
    end
  end
  local before = api.nvim_buf_line_count(buf)
  local ok, why = h:reject_all()
  if not ok then
    return nil, "could not withdraw the previous doc review: " .. (why or settle)
  end
  -- The cursor may have been inside a removed comment. Look up the declaration, including its
  -- original doc, at its restored position. Python's docstring is after the declaration.
  local fresh = resolve(t, t.docstring and 0 or api.nvim_buf_line_count(buf) - before)
  if not fresh or #overlaps(fresh) > 0 then
    return nil, "the target changed while withdrawing its review; place the cursor on it and retry"
  end
  return fresh
end

-- Compare the entire item as well as the doc. A directive or a `pass` line alone cannot tell
-- whether the previous declaration was deleted or renamed. Rows inserted above may move both.
function M.current(job, r, item)
  local t, buf = job.target, job.buf
  if not r or not item or r[2] ~= 0 or r[4] ~= 0 or item[2] ~= 0 or item[4] ~= 0 then
    return false
  end
  local delta = item[1] - t.rows[1]
  if
    r[1] ~= t.range[1] + delta
    or r[3] ~= t.range[2] + delta
    or not vim.deep_equal(job.old, api.nvim_buf_get_lines(buf, r[1], r[3], false))
    or not vim.deep_equal(job.code, api.nvim_buf_get_lines(buf, item[1], item[3], false))
    or not vim.bo[buf].modifiable
  then
    return false
  end
  local fresh = resolve(t, delta)
  if not fresh or fresh.rows[1] ~= item[1] or fresh.rows[2] + 1 ~= item[3] or fresh.range[2] ~= r[3] then
    return false
  end
  if fresh.range[1] ~= r[1] then
    -- Preserve plain Lua notes added just above the range. A newly attached doc or directive
    -- needs a new request; inserting under it could duplicate the doc or detach the directive.
    if t.lang ~= "lua" or fresh.range[1] > r[1] then
      return false
    end
    for _, l in ipairs(api.nvim_buf_get_lines(buf, fresh.range[1], r[1], false)) do
      if not l:match("^%s*%-%-%s") or l:match("^%s*%-%-%s*@") then
        return false
      end
    end
  end
  if #overlaps(fresh) > 0 then
    return false, settle
  end
  return true
end

function M.show(t, range, lines, opts)
  local handle = require("slop.core.ui.diff").show(t.buf, range, lines, opts)
  if handle and handle.is_active and handle:is_active() then
    proposals[handle] = { lang = t.lang, type = t.type, kind = t.kind, name = t.name, lines = lines }
  end
  return handle
end

function M.close_all()
  for handle in pairs(proposals) do
    if handle:is_active() then
      handle:close()
    end
  end
end

return M
