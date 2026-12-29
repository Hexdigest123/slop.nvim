--- Review comments: kept in memory while Neovim runs, shown in the buffers of their files as a sign and as text at
--- the end of the line. (Lines of their own would push the two sides of a diff apart.)
local M = {}
local api = vim.api
local util = require("slop.core.util")
local ns = util.ns("review")
local prompt = util.ns("review.prompt")

---@class slop.review.Comment
---@field id integer
---@field path string
---@field text string
---@field first integer      1-based, as last seen
---@field last integer
---@field lines string[]     the text of these lines: they are found by it after a reload or a rejected edit
---@field around string[]    the line before and the one after them, to tell the same lines in several places apart
---@field severity? "error"|"warning"|"info"  of a finding
---@field ai? boolean        a finding of an AI review
---@field fixing? integer    id of the edit request that is at work on it
---@field buf? integer       while the file is loaded
---@field mark? integer      follows its lines, from the start of the first to the start of the line after the last
---@field shown? integer     the sign and the text: signs would be on that line, too
---@field hidden? boolean    its lines were deleted (undo brings them back)

local comments = {} ---@type slop.review.Comment[]
local last_id = 0

--- The file that comments on `buf` belong to; nil if it is none (a terminal, an old version in a diff, no name yet).
---@param buf integer
---@return string?
function M.path(buf)
  local name = api.nvim_buf_get_name(buf)
  if name ~= "" and vim.bo[buf].buftype == "" and not name:find("^%a[%w+.-]*://") then
    return vim.fs.normalize(name, { expand_env = false })
  end
end

local function loaded(path)
  for _, buf in ipairs(api.nvim_list_bufs()) do
    if api.nvim_buf_is_loaded(buf) and M.path(buf) == path then
      return buf
    end
  end
end

---@param c slop.review.Comment
function M.highlight(c)
  return c.severity == "error" and "SlopReviewError" or c.severity == "warning" and "SlopReviewWarn" or "SlopReviewInfo"
end

local function anchor(c, namespace)
  c.mark = api.nvim_buf_set_extmark(c.buf, namespace, c.first - 1, 0, {
    id = c.mark,
    end_row = c.last,
    end_col = 0,
    strict = false,
    invalidate = true,
  })
end

---@param c slop.review.Comment
local function draw(c)
  local line = c.text:match("^[^\n]*")
  line = (c.fixing and "⋯ " or "● ") .. line:gsub("%c", " ") .. (#line < #c.text and " …" or "")
  anchor(c, ns)
  c.shown = api.nvim_buf_set_extmark(c.buf, ns, c.first - 1, 0, {
    id = c.shown,
    end_row = c.last - 1,
    end_col = 0,
    invalidate = true,
    sign_text = "▎",
    sign_hl_group = M.highlight(c),
    virt_text = { { "  " .. line, c.fixing and "Comment" or M.highlight(c) } },
    virt_text_pos = "eol",
    hl_mode = "combine",
  })
end

local function squeeze(lines)
  return vim.tbl_map(function(line)
    return (line:gsub("%s+", ""))
  end, lines)
end

--- The start of `want` in `have`: where most of `around` is the same, too, then the one nearest to line `near`.
local function find(have, want, around, near, lo, hi)
  local best, most
  for at = lo, hi do
    local i = 1
    while want[i] and have[at + i - 1] == want[i] do
      i = i + 1
    end
    if not want[i] then
      -- read() represents the edges of the file by empty strings, too.
      local same = ((have[at - 1] or "") == around[1] and 1 or 0) + ((have[at + #want] or "") == around[2] and 1 or 0)
      if not best or same > most or (same == most and math.abs(at - near) < math.abs(best - near)) then
        best, most = at, same
      end
    end
  end
  return best
end

--- Remember the text at a saved comment's or a draft's lines.
---@param c {first: integer, last: integer, lines?: string[], around?: string[]}
---@param buf integer
local function read(c, buf)
  local first, last = c.first - 1, c.last
  c.lines = api.nvim_buf_get_lines(buf, first, last, false)
  local before = first > 0 and api.nvim_buf_get_lines(buf, first - 1, first, false)[1]
  c.around = { before or "", api.nvim_buf_get_lines(buf, last, last + 1, false)[1] or "" }
end

--- Find the lines again, whatever their indentation is now. If they are gone, stay where the comment was.
---@param c slop.review.Comment
---@param have string[]        squeeze() of the file
---@param lo? integer        look in these lines only
---@param hi? integer
---@param require_all? boolean  leave the comment alone unless all its lines are found
---@return boolean
local function locate(c, have, lo, hi, require_all)
  lo, hi = lo or 1, hi or #have
  local want, around = squeeze(c.lines), squeeze(c.around)
  local first = find(have, want, around, c.first, lo, hi)
  if require_all and not first then
    return false
  end
  if not first and #want > 1 and want[1] ~= "" then
    first = find(have, { want[1] }, around, c.first, lo, hi)
  end
  c.first = first or math.max(lo, math.min(c.first, hi))
  c.last = math.min(c.first + #want - 1, first and #have or hi)
  return true
end

local function place(c, buf, squeezed)
  if c.lines then
    locate(c, squeezed or squeeze(api.nvim_buf_get_lines(buf, 0, -1, false)))
  end
  c.buf, c.hidden = buf, nil
  read(c, buf)
  draw(c)
end

--- A replacement in one edit inverts the mark. A later insertion at a deleted range does too, but its
--- comment is already hidden and should wait for undo.
local function follow(c, namespace, rejected)
  local mark = api.nvim_buf_get_extmark_by_id(c.buf, namespace, c.mark, { details = true })
  local row, stop = mark[1], mark[3] and mark[3].end_row
  local count = api.nvim_buf_line_count(c.buf)
  if not row or (not mark[3].invalid and (row >= count or stop > count)) then
    -- Undoing :edit! can leave the marks from the reload beyond the end of the buffer.
    return locate(c, squeeze(api.nvim_buf_get_lines(c.buf, 0, -1, false)), 1, count, namespace == prompt)
  end
  if rejected and row ~= stop then
    -- Rejecting individual hunks reinserts their lines outside the surviving (or inverted) mark.
    -- Restore a complete match overlapping that mark, never a duplicate elsewhere in the file.
    local first, last = math.min(row, stop) + 1, math.max(row, stop)
    local have = squeeze(api.nvim_buf_get_lines(c.buf, 0, -1, false))
    if locate(c, have, math.max(1, first - #c.lines + 1), last, true) then
      return true
    end
  end
  if not mark[3].invalid then
    c.first, c.last = row + 1, math.max(row + 1, stop)
  elseif not c.hidden and row > stop then
    if not table.concat(api.nvim_buf_get_lines(c.buf, stop, row, false)):find("%S") then
      return false
    end
    -- A draft is only checked on submission. A deletion and a later insertion can look like a replacement.
    return locate(c, squeeze(api.nvim_buf_get_lines(c.buf, 0, -1, false)), stop + 1, row, namespace == prompt)
  else
    return false
  end
  return true
end

--- Follow a selection just like a saved comment while its prompt is open.
function M.track(buf, first, last)
  local draft = { buf = buf, first = first, last = last }
  read(draft, buf)
  anchor(draft, prompt)
  return function()
    if util.buf_valid(buf) then
      local found = follow(draft, prompt)
      api.nvim_buf_del_extmark(buf, prompt, draft.mark)
      if found then
        return { draft.first, draft.last }
      end
    end
  end
end

local function refresh(c, rejected)
  if not follow(c, ns, rejected) then
    c.hidden = true
    return
  end
  c.hidden = nil
  if not c.fixing then
    read(c, c.buf) -- keep the original text until the edit preview is accepted or rejected
  end
  draw(c)
end

--- Follow the text of a buffer: lines that moved, changed, went away or came back.
---@param buf integer
function M.refresh(buf)
  for _, c in ipairs(comments) do
    if c.buf == buf and c.mark then
      refresh(c)
    end
  end
end

--- A file was read: show its comments, or find their lines again.
---@param buf integer
function M.load(buf)
  local path, squeezed = M.path(buf), nil
  for _, c in ipairs(path and comments or {}) do
    if c.path == path then
      squeezed = squeezed or squeeze(api.nvim_buf_get_lines(buf, 0, -1, false))
      place(c, buf, squeezed)
    end
  end
end

--- A buffer goes away. Comments wait for the file to be opened again, except on lines that were deleted.
---@param buf integer
function M.unload(buf)
  M.refresh(buf)
  comments = vim.tbl_filter(function(c)
    if c.buf ~= buf then
      return true
    end
    c.buf, c.mark, c.shown = nil, nil, nil
    if c.fixing then
      c.hidden = nil -- the preview may be discarded by the reload
    end
    return not c.hidden
  end, comments)
  api.nvim_buf_clear_namespace(buf, ns, 0, -1) -- `:edit!` keeps marks, at the old line numbers
  api.nvim_buf_clear_namespace(buf, prompt, 0, -1) -- let follow() find a draft's text again, too
end

--- The buffer got another name.
---@param buf integer
function M.rename(buf)
  local path = M.path(buf)
  for _, c in ipairs(comments) do
    if c.buf == buf then
      c.path = path or c.path
    end
  end
end

--- `lines` and `around` are needed if the file is not loaded, or if `first` and `last` count the lines of another
--- version of it.
---@param new {path: string, first: integer, last: integer, text: string, lines?: string[], around?: string[], severity?: string, ai?: boolean}
---@param disk? string[] current file contents for a finding in a closed file
---@return slop.review.Comment
function M.add(new, disk)
  last_id = last_id + 1
  local c = vim.tbl_extend("force", { id = last_id }, new) --[[@as slop.review.Comment]]
  comments[#comments + 1] = c
  local buf = loaded(c.path)
  if buf then
    place(c, buf)
  elseif disk then
    -- The same lines can now be a different occurrence, even at the original line number.
    local around = { disk[c.first - 1] or "", disk[c.last + 1] or "" }
    if not vim.deep_equal(around, c.around) or not vim.deep_equal(vim.list_slice(disk, c.first, c.last), c.lines) then
      locate(c, squeeze(disk))
    end
  end
  return c
end

---@param c slop.review.Comment
---@param text string
function M.update(c, text)
  c.text = text
  if c.buf and vim.tbl_contains(comments, c) then
    refresh(c) -- the comment may have moved or been removed while the prompt was open
  end
end

--- An edit request took the comment on, or gave it back.
---@param c slop.review.Comment
---@param id integer?
---@param rejected? boolean
function M.set_fixing(c, id, rejected)
  c.fixing = id
  if not c.buf or not api.nvim_buf_is_loaded(c.buf) then
    c.buf, c.mark, c.shown = nil, nil, nil
  elseif id then
    draw(c)
  else
    refresh(c, rejected)
  end
end

---@param gone fun(c: slop.review.Comment): boolean
---@return integer count
function M.remove(gone)
  local before = #comments
  comments = vim.tbl_filter(function(c)
    if not gone(c) then
      return true
    end
    if c.buf and c.mark and api.nvim_buf_is_valid(c.buf) then
      api.nvim_buf_del_extmark(c.buf, ns, c.mark)
      api.nvim_buf_del_extmark(c.buf, ns, c.shown)
    end
    return false
  end, comments)
  return before - #comments
end

--- Comments by file and line, without those on deleted lines.
---@param buf? integer    only of this buffer ...
---@param first? integer  ... that touch these lines
---@param last? integer
---@return slop.review.Comment[]
function M.list(buf, first, last)
  local seen = {}
  for _, c in ipairs(comments) do
    if c.buf and not seen[c.buf] and api.nvim_buf_is_loaded(c.buf) then
      seen[c.buf] = true
      M.refresh(c.buf)
    end
  end
  local out = vim.tbl_filter(function(c)
    return not c.hidden
      and (not buf or c.buf == buf)
      and (not first or (c.first <= (last or first) and c.last >= first))
  end, comments)
  table.sort(out, function(a, b)
    if a.path ~= b.path then
      return a.path < b.path
    elseif a.first ~= b.first then
      return a.first < b.first
    end
    return a.id < b.id
  end)
  return out
end

--- Go to the next (1) or previous (-1) comment of the current buffer; it goes on at the other end.
---@param dir 1|-1
---@return slop.review.Comment?
function M.jump(dir)
  local list = M.list(api.nvim_get_current_buf())
  local row = api.nvim_win_get_cursor(0)[1]
  local target = list[dir == 1 and 1 or #list]
  for i = 1, #list do
    local c = list[dir == 1 and i or #list - i + 1]
    if dir * (c.first - row) > 0 then
      target = c
      break
    end
  end
  if target then
    vim.cmd("normal! m'")
    api.nvim_win_set_cursor(0, { target.first, 0 })
    vim.cmd("normal! ^zv")
  end
  return target
end

return M
