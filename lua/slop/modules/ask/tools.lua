--- Read-only context for Ask. Search and LSP supply candidates; only redacted project text reaches a prompt.
local M = {}
local api = vim.api
local secrets = require("slop.core.secrets")
local util = require("slop.core.util")
local context = require("slop.services.ai.context")
local windows = vim.fn.has("win32") == 1
local MAX_FILE = 512 * 1024
local MAX_SELECTION_LINES, MAX_SELECTION_BYTES = 1000, 8000
local selection_ns = util.ns("ask.selection")

local function relative(root, path)
  -- vim.fs.relpath expands $NAME in a filename. Treat all filenames literally.
  local prefix = root:gsub("/+$", "") .. "/"
  if vim.startswith(path, prefix) then
    return path:sub(#prefix + 1)
  end
end

local function visible(rel)
  return rel
    and rel ~= ""
    and not rel:find("[\\:%c]")
    and rel:sub(1, 1) ~= "/"
    and not ("/" .. rel):find("/.", 1, true)
    and not ("/" .. rel):find("/node_modules/", 1, true)
    and vim.fs.basename(rel):lower() ~= "http-client.private.env.json"
end

-- A named file must have its own project. For a launch buffer, help, quickfix, etc.,
-- look for a marker above the working directory, never above the help or scratch file.
function M.source(buf)
  local project = require("slop.core.project")
  local path = api.nvim_buf_get_name(buf)
  local effective = secrets.effective_path(buf)
  local file = path ~= "" and vim.bo[buf].buftype == "" and vim.fn.isdirectory(path) == 0
  local anchor = file and path or vim.fn.getcwd()
  local root = anchor ~= "" and project.find_root(anchor)
  if
    root
    and (
      (root ~= anchor and not relative(root, anchor))
      or ((file or effective ~= path) and not relative(root, effective))
    )
  then
    root = nil
  end
  local fallback = not root and project.root(buf)
  -- An existing loose file can be outside cwd. Use its parent solely for
  -- validating this file; this grants no project search or agent access.
  if not root and file and not relative(fallback, path) and vim.fn.filereadable(path) == 1 then
    fallback = vim.fs.dirname(path)
  end
  -- A launch buffer may be wiped or reused by :edit. It contributed no
  -- source; never read its replacement as part of the original conversation.
  local project_only = root
    and not file
    and effective == path
    and (
      vim.bo[buf].buftype ~= ""
      or vim.fn.isdirectory(path) == 1
      or (api.nvim_buf_line_count(buf) == 1 and api.nvim_buf_get_lines(buf, 0, 1, false)[1] == "")
    )
  return {
    buf = buf,
    path = path,
    effective = effective,
    anchor = anchor,
    from_cwd = not file,
    project_only = project_only,
    root = root or fallback,
    source_only = not root,
  }
end

function M.same_project(origin)
  if origin.source_only then
    return true -- never upgrade the original buffer-only grant
  end
  local project = require("slop.core.project")
  if project.find_root(origin.anchor) ~= origin.root then
    return false
  end
  if origin.from_cwd then
    local cwd = vim.fn.getcwd(api.nvim_win_is_valid(origin.win) and origin.win or 0)
    return cwd ~= "" and project.find_root(cwd) == origin.root
  end
  return true
end

-- A live buffer may be new. In that case check the existing directory and the prospective
-- filename together. A dangling symlink or an inaccessible file is not a new file.
local function checked_path(root, rel, allow_new)
  if type(rel) ~= "string" then
    return
  end
  rel = rel:gsub("^%./", "")
  if not visible(rel) then
    return
  end
  local path = vim.fs.joinpath(root, rel)
  local base, real = vim.uv.fs_realpath(root), vim.uv.fs_realpath(path)
  if real then
    local stat = vim.uv.fs_stat(path)
    if not stat or stat.type ~= "file" then
      return
    end
  elseif allow_new then
    local _, _, code = vim.uv.fs_lstat(path)
    local parent = vim.uv.fs_realpath(vim.fs.dirname(path))
    if code == "ENOENT" and parent then
      real = vim.fs.joinpath(parent, vim.fs.basename(path))
    end
  end
  if not base or not real then
    return
  end
  if windows then
    base, real = base:gsub("\\", "/"), real:gsub("\\", "/")
  end
  if not visible(relative(base, real)) then
    return
  end
  if not secrets.is_blocked(path) and not secrets.is_blocked(real) then
    return path
  end
end

--- Searches and citations always require an existing file. Recheck on every jump.
function M.path(root, rel)
  return checked_path(root, rel, false)
end

local function clip(s, bytes)
  if #s <= bytes then
    return s
  end
  return context.take_head({ s }, bytes)[1] .. "…"
end

--- Replay redacted questions and final answers, with a byte limit even for long ACP responses.
function M.messages(history)
  local messages = {}
  for _, turn in ipairs(history) do
    messages[#messages + 1] = { role = "user", content = "Question: " .. clip(turn.question, 2000) }
    messages[#messages + 1] = { role = "assistant", content = clip(turn.answer, 8000) }
  end
  return messages
end

local function lines(job, rel)
  local path = M.path(job.root, rel)
  local stat = path and vim.uv.fs_stat(path)
  if not stat or stat.size > MAX_FILE then
    return
  end
  local ok, content = pcall(context.file, path, { root = job.root, max_bytes = MAX_FILE, skip_reviews = true })
  if ok and content then
    return vim.split(content.text, "\n", { plain = true })
  end
end

-- Extmark gravity alone cannot distinguish replacing a boundary character from typing
-- beside it. Follow the half-open interval through each splice; keep no source text.
-- Neovim restores displaced boundaries on undo, even across several partial deletions.
-- A replacement can shrink or invert the mark, so keep the calculated range in that case.
local function tracked_range(buf, selection)
  local range = selection.range
  local mark = (range or selection.deleted) and util.mark_range(buf, selection_ns, selection.region)
  if not mark then
    return range
  elseif not range then
    -- Undo can restore a mark that was already shortened or invalid before
    -- deletion. Reuse the wider calculated range only for the same mark.
    local deleted = selection.deleted
    selection.range = vim.deep_equal(mark, deleted.mark) and deleted.range or mark
    selection.deleted = nil
  else
    -- One edge can be restored while the other still borders a replacement.
    if mark[1] < range[1] or (mark[1] == range[1] and mark[2] < range[2]) then
      range[1], range[2] = mark[1], mark[2]
    end
    if mark[3] > range[3] or (mark[3] == range[3] and mark[4] > range[4]) then
      range[3], range[4] = mark[3], mark[4]
    end
  end
  return selection.range, mark
end

local function splice(buf, selections, row, col, old_rows, old_cols, old_bytes, new_rows, new_cols, new_bytes)
  -- :%delete leaves Neovim's single empty placeholder line behind.
  if row == 0 and old_rows > 0 and new_rows == 1 and new_bytes == 1 and api.nvim_buf_line_count(buf) == 1 then
    new_rows = 0
  end
  local old_end, new_end = row + old_rows, row + new_rows
  local old_col = old_rows == 0 and col + old_cols or old_cols
  local new_col = new_rows == 0 and col + new_cols or new_cols
  local function move(r, c, closing)
    if r < row or (r == row and (c < col or (c == col and (closing or old_bytes > 0)))) then
      return r, c
    elseif r > old_end or (r == old_end and c >= old_col) then
      return r + new_rows - old_rows, r == old_end and c + new_col - old_col or c
    end
    -- A change crossing an edge: keep only the surviving part of the selection.
    if closing then
      return row, col
    end
    return new_end, new_col
  end
  for selection in pairs(selections) do
    local r = tracked_range(buf, selection)
    if r then
      local first, left = move(r[1], r[2], false)
      local last, right = move(r[3], r[4], true)
      if first > last or (first == last and left >= right) then
        selection.deleted = { range = r, mark = util.mark_range(buf, selection_ns, selection.region) }
        selection.range = nil
      else
        -- A join across an edge leaves that edge inside a line. Keep its byte
        -- position until extraction so undo can separate the neighbour again.
        if selection.linewise and r[2] == 0 and row >= r[1] then
          left = 0
        end
        r[1], r[2], r[3], r[4] = first, left, last, right
      end
    end
  end
end

local function set_region(buf, id, range)
  return api.nvim_buf_set_extmark(buf, selection_ns, range[1], range[2], {
    id = id,
    end_row = range[3],
    end_col = range[4],
    invalidate = true,
  })
end

-- A new question and the last successful conversation can both track the same buffer.
local watched = {}
local function watch(buf)
  if watched[buf] then
    return watched[buf]
  end
  local selections = {}
  local function invalidate()
    for selection in pairs(selections) do
      selection.range, selection.deleted, selections[selection] = nil, nil, nil
    end
  end
  -- A replacement may shorten or invalidate the mark. Give Neovim the
  -- calculated boundaries to restore if the *next* edit is undone.
  local function sync()
    for selection in pairs(selections) do
      local range, mark = tracked_range(buf, selection)
      if range and not vim.deep_equal(range, mark) then
        set_region(buf, selection.region, range)
      end
    end
  end
  api.nvim_buf_attach(buf, false, {
    on_bytes = function(_, _, _, row, col, _, ...)
      if not next(selections) then
        watched[buf] = nil
        return true
      end
      splice(buf, selections, row, col, ...)
    end,
    on_lines = sync,
    on_changedtick = sync, -- undo and redo finish moving marks after on_lines
    on_reload = invalidate,
    on_detach = function()
      invalidate()
      watched[buf] = nil
    end,
  })
  watched[buf] = selections
  return selections
end

-- Keep positions, never a copy of the source. Follow-ups read and redact the current text again.
local next_mark = 0
function M.track_selection(origin, range)
  local buf = origin.buf
  -- Don't reuse a cursor mark id after :bdelete and reopening the same buffer.
  next_mark = next_mark + 2
  local r = origin.linewise and { range[1], 0, range[3] + 1, 0 } or vim.list_slice(range)
  origin.selection = {
    cursor = api.nvim_buf_set_extmark(buf, selection_ns, origin.cursor[1] - 1, origin.cursor[2], {
      id = next_mark,
      invalidate = true,
    }),
    region = set_region(buf, next_mark - 1, r),
    linewise = origin.linewise,
    range = r,
  }
  watch(buf)[origin.selection] = true
end

function M.selection_range(origin)
  local buf = origin.buf
  local r = origin.selection and tracked_range(buf, origin.selection)
  if not r or not util.buf_valid(buf) then
    return
  end
  -- Deleting the tail of a characterwise selection can put its exclusive
  -- end just past EOF. Keep the last surviving line, including its text.
  if origin.linewise or (r[4] == 0 and r[3] == api.nvim_buf_line_count(buf)) then
    local last = r[3] - (r[4] == 0 and 1 or 0)
    local text = api.nvim_buf_get_lines(buf, last, last + 1, false)[1]
    if text then
      return { r[1], origin.linewise and 0 or r[2], last, #text }
    end
  else
    return vim.list_slice(r)
  end
end

function M.untrack_selection(origin)
  if not origin.selection then
    return
  end
  if watched[origin.buf] then
    watched[origin.buf][origin.selection] = nil
  end
  if util.buf_valid(origin.buf) then
    api.nvim_buf_del_extmark(origin.buf, selection_ns, origin.selection.cursor)
    api.nvim_buf_del_extmark(origin.buf, selection_ns, origin.selection.region)
  end
  origin.selection = nil
end

local function selection_text(buf, range)
  local first, left, last, right = unpack(range)
  local from = math.max(0, first - secrets.LOOKBACK)
  local stop = math.min(last + 1, first + MAX_SELECTION_LINES)
  local source = api.nvim_buf_get_lines(buf, from, stop, false)
  -- Detect secrets on whole lines before slicing: the selection may start or end inside a token.
  local spans = {}
  for _, s in ipairs(secrets.spans(buf, source, from)) do
    local lo = s.row == first and left or 0
    local hi = s.row == last and right or math.huge
    if s.row >= first and s.end_col > lo and s.col < hi then
      s.col, s.end_col = math.max(s.col, lo) - lo, math.min(s.end_col, hi) - lo
      spans[#spans + 1] = s
    end
  end
  local selected = vim.list_slice(source, first - from + 1)
  if stop > last then
    selected[#selected] = selected[#selected]:sub(1, right)
  end
  selected[1] = selected[1]:sub(left + 1)
  local safe = context.apply_spans(selected, spans, first, secrets.placeholder())
  local text = table.concat(safe, "\n")
  return clip(text, MAX_SELECTION_BYTES), stop <= last or #text > MAX_SELECTION_BYTES
end

--- The cursor and buffer belong to the window where the question was asked, not the answer split.
function M.editor(job, range)
  local buf, pos = job.buf, job.cursor
  if
    job.project_only
    or not api.nvim_buf_is_loaded(buf)
    or context.in_review(buf)
    or vim.bo[buf].buftype ~= ""
    or context.git_message(buf)
    or secrets.is_blocked(buf)
  then
    return ""
  end
  local path = api.nvim_buf_get_name(buf)
  local rel = relative(job.root, path)
  if path ~= "" and not checked_path(job.root, rel, true) then
    return ""
  end
  local effective = secrets.effective_path(buf)
  if effective ~= path and not checked_path(job.root, relative(job.root, effective), true) then
    return ""
  end
  rel = rel or "[unnamed]"
  local selection, truncated = "", false
  if range then
    local cursor = util.mark_range(buf, selection_ns, job.selection.cursor)
    if cursor then
      pos = { cursor[1] + 1, cursor[2] }
    end
    local text
    text, truncated = selection_text(buf, range)
    selection = ("Selection: %s:%d:%d\n%s%s\n\n"):format(
      rel,
      range[1] + 1,
      range[2] + 1,
      text,
      truncated and "\n[Selection truncated]" or ""
    )
  end
  -- A deletion or reload may have removed the original cursor position.
  local row = math.min(pos[1], api.nvim_buf_line_count(buf)) - 1
  local first = math.max(0, row - 12)
  local source = api.nvim_buf_get_lines(buf, first, row + 13, false)
  local safe, hidden = secrets.redact_lines(buf, source, first)
  local here = row - first + 1
  local col = math.min(pos[2], math.max(0, #source[here] - 1))
  if col > 0 then
    col = col + vim.str_utf_start(source[here], col + 1)
  end
  job.cursor = { row + 1, col }
  if safe[here] and source[here] == safe[here] and rel then
    job.line = safe[here]
    job.tick = api.nvim_buf_get_changedtick(buf)
  end
  local out = { ("Cursor: %s:%d:%d (%s)"):format(rel, row + 1, col + 1, vim.bo[buf].filetype) }
  local parsed, scope = pcall(require("slop.core.ts").scope, buf, { row, col })
  if parsed and scope then
    local header = secrets.redact_lines(buf, scope.header, scope.range[1])
    out[#out + 1] = ("Tree-sitter %s at %s:%d: %s"):format(
      scope.kind,
      rel,
      scope.range[1] + 1,
      clip(table.concat(header, " "), 500)
    )
  end
  for i, line in ipairs(safe) do
    out[#out + 1] = ("%s:%d: %s"):format(rel, first + i, clip(line, 320))
  end
  -- Diagnostics may quote a secret from a different line in the same window.
  local count = 0
  for _, d in ipairs(hidden == 0 and vim.diagnostic.get(buf) or {}) do
    local i = d.lnum - first + 1
    if safe[i] and safe[i] == source[i] then
      local msg = secrets.redact_text(d.message or "", buf)
      out[#out + 1] = ("Diagnostic at %s:%d: %s"):format(rel, d.lnum + 1, clip(msg, 300))
      count = count + 1
      if count == 5 then
        break
      end
    end
  end
  return selection .. clip(table.concat(out, "\n"), 8000), truncated
end

local skip = {}
for word in
  (
    "and are can class code could defined definition does explain file find for from function how "
    .. "implementation implemented implement into method please project show that the this what when where which why "
    .. "with would you who calls callers called call use uses used its them they there else files other anywhere "
    .. "these those their about also any did has have should change changing logic need want here make tell"
  ):gmatch("%w+")
do
  skip[word] = true
end

local pronouns = { it = true, its = true, that = true, this = true, they = true, them = true, their = true }

function M.terms(question, history)
  local terms = {}
  local function add(text, limit)
    local function take(word)
      if #terms >= limit then
        return
      end
      if #word >= 3 and #word <= 80 and not skip[word:lower()] and not vim.tbl_contains(terms, word) then
        terms[#terms + 1] = word
      end
    end
    -- Reserve the first (LSP) slot for code identifiers in natural-language questions.
    for word in text:gmatch("[%w_]+") do
      if word:find("_") or word:find("%l%u") then
        take(word)
      end
    end
    for word in text:gmatch("[%w_]+") do
      if #terms >= limit then
        break
      end
      take(word)
    end
  end
  -- Keep the previous subject first for LSP, even if "it" is accompanied by a new term.
  local refers = false
  for word in question:lower():gmatch("[%w_]+") do
    if pronouns[word] then
      refers = true
      break
    end
  end
  if not refers then
    add(question, 3)
  end
  local limit = refers and 2 or 3
  for i = #(history or {}), 1, -1 do
    if terms[1] then
      break
    end
    local turn = history[i]
    add(clip(turn.question, 2000), limit)
    for code in clip(turn.answer, 8000):gmatch("`([^`\n]+)`") do
      if #terms == limit then
        break
      end
      local name = code:match("^([%w_]+)%(?%)?$") or code:match("([%w_]+)%.[%w_]+:%d+")
      if name then
        add(name, limit)
      end
    end
  end
  if refers then
    add(question, 3)
  end
  return terms
end

local function score(text, terms)
  local lower, points = text:lower(), 0
  for _, q in ipairs(terms) do
    local needle = q:lower()
    if lower:find(needle, 1, true) then
      points = points + 1
      -- A definition of clockwork should not outrank a call to clock.
      local at = lower:find("%f[%w_]" .. vim.pesc(needle) .. "%f[^%w_]")
      if at then
        if text:sub(at, at + #q - 1) == q then
          points = points + 2
        end
        local before = text:sub(1, at - 1)
        if
          before:find("%f[%w_]function%s+[%w_%.:]*$")
          or before:find("%f[%w_]def%s+$")
          or before:find("%f[%w_]class%s+$")
          or before:find("%f[%w_]local%s+$")
          or before:find("%f[%w_]func%s+$")
          or before:find("%f[%w_]fn%s+$")
        then
          points = points + 5
        end
      end
    end
  end
  return points
end

--- Scan redacted, live text, including unsaved edits. Slice the fallback walk across event-loop turns.
local function scan(job, paths, terms, fallback, cb)
  local paths_by_name, other, seen = {}, {}, {}
  local function add(rel)
    if visible(rel) and not seen[rel] then
      seen[rel] = true
      local list = score(rel, terms) > 0 and paths_by_name or other
      list[#list + 1] = rel
    end
  end
  for _, b in ipairs(api.nvim_list_bufs()) do
    if
      api.nvim_buf_is_loaded(b)
      and vim.bo[b].buftype == ""
      and vim.bo[b].modified
      and not context.git_message(b)
      and not secrets.is_blocked(b)
    then
      add(relative(job.root, api.nvim_buf_get_name(b)))
    end
  end
  for _, path in ipairs(paths) do
    add((path:gsub("^%./", "")))
  end
  local candidates = vim.list_extend(paths_by_name, other)
  local hits, i, matched = {}, 0, 0
  local limit = math.min(#candidates, fallback and 1000 or 60)
  local function better(a, b)
    if a.score ~= b.score then
      return a.score > b.score
    elseif a.file ~= b.file then
      return a.file < b.file
    end
    return a.row < b.row
  end
  local function step()
    if job.cancelled then
      return
    end
    local deadline = vim.uv.hrtime() + 6e6
    while i < limit and matched < 60 do
      i = i + 1
      local rel = candidates[i]
      local source = lines(job, rel)
      local best = {}
      for n, line in ipairs(source or {}) do
        local points = score(line, terms)
        if points > 0 and (#best < 4 or points > best[4].score) then
          best[math.min(#best + 1, 4)] = { score = points, file = i, row = n, line = clip(line, 320) }
          table.sort(best, better)
        end
      end
      if #best > 0 then
        matched = matched + 1
        vim.list_extend(hits, best)
      end
      if vim.uv.hrtime() > deadline then
        return vim.defer_fn(step, 1)
      end
    end
    table.sort(hits, better)
    local results = {}
    for n = 1, math.min(24, #hits) do
      local hit = hits[n]
      results[n] = ("%s:%d: %s"):format(candidates[hit.file], hit.row, hit.line)
    end
    cb(#results > 0 and clip(table.concat(results, "\n"), 8000) or "No text matches found.")
  end
  step()
end

function M.search(job, terms, cb)
  if job.cancelled then
    return
  end
  if not terms[1] then
    return cb("")
  end
  local function fallback()
    scan(job, context.files(job.root), terms, true, cb)
  end
  if vim.fn.executable("rg") == 0 then
    return fallback()
  end
  -- Ask rg for filenames only. A matching line alone may belong to a multiline secret.
  local cmd = { "rg", "--no-config", "-0", "-l", "-i", "-F", "--max-filesize", "512K", "-g", "!node_modules" }
  -- Tie breaks and cutoffs must not depend on rg worker scheduling.
  vim.list_extend(cmd, { "--sort", "path" })
  for _, q in ipairs(terms) do
    vim.list_extend(cmd, { "-e", q })
  end
  vim.list_extend(cmd, { "--", "." })
  local ok, proc = pcall(
    vim.system,
    cmd,
    { cwd = job.root, timeout = 4000 },
    vim.schedule_wrap(function(result)
      if job.cancelled then
        return
      end
      job.stop = nil
      -- rg can report a read error for one directory and still return useful paths.
      if result.code > 1 and not (result.code == 2 and (result.stdout or ""):find("%z")) then
        return fallback()
      end
      local paths = {}
      for path in (result.stdout or ""):gmatch("[^%z]+") do
        paths[#paths + 1] = path
        if #paths >= 1000 then
          break
        end
      end
      scan(job, paths, terms, false, cb)
    end)
  )
  if ok and proc then
    job.stop = function()
      proc:kill(15)
    end
  else
    fallback()
  end
end

-- SymbolInformation, Location, and LocationLink use different wrappers for the same coordinates.
local function by_location(a, b)
  if a.uri ~= b.uri then
    return a.uri < b.uri
  elseif a.line ~= b.line then
    return a.line < b.line
  end
  return a.name < b.name
end

local function locations(job, responses)
  local results = {}
  for _, response in vim.spairs(responses) do
    local symbols = type(response.result) == "table" and response.result or {}
    if symbols.uri then
      symbols = { symbols }
    end
    -- Sort before either cutoff: a reordered response must yield the same preview.
    -- Keep filesystem checks bounded even when a server returns the whole workspace.
    local candidates = {}
    for _, s in ipairs(symbols) do
      local loc = s.location or s
      local uri = loc.uri or loc.targetUri
      local line = vim.tbl_get(loc.targetSelectionRange or loc.range or {}, "start", "line")
      if type(uri) == "string" and uri:match("^file:") and type(line) == "number" then
        local name = type(s.name) == "string" and s.name or "definition at cursor"
        candidates[#candidates + 1] = { uri = uri, line = line, name = name }
      end
    end
    table.sort(candidates, by_location)
    for i = 1, math.min(#candidates, 50) do
      local item = candidates[i]
      local rel = relative(job.root, vim.uri_to_fname(item.uri))
      local path = M.path(job.root, rel)
      if path then
        local name = clip(secrets.redact_text(item.name, path), 150)
        results[#results + 1] = ("%s:%d: %s"):format(rel, item.line + 1, name)
        if #results == 12 then
          return table.concat(results, "\n")
        end
      end
    end
  end
  return table.concat(results, "\n")
end

--- No query: look up the definition at the original cursor position, if it is still current.
function M.lsp(job, query, cb)
  -- A timed-out lookup contributed nothing to this preview. Don't introduce
  -- previously unseen symbols when the user confirms it.
  if job.lsp_timeout or job.project_only then
    return cb("")
  end
  local method = query and "workspace/symbol" or "textDocument/definition"
  if not api.nvim_buf_is_loaded(job.buf) or #vim.lsp.get_clients({ bufnr = job.buf, method = method }) == 0 then
    return cb("")
  end
  local params = { query = query }
  if not query then
    if not job.line or api.nvim_buf_get_changedtick(job.buf) ~= job.tick then
      return cb("")
    end
    params = function(client)
      return {
        textDocument = { uri = vim.uri_from_bufnr(job.buf) },
        position = {
          line = job.cursor[1] - 1,
          character = vim.str_utfindex(job.line, client.offset_encoding or "utf-16", job.cursor[2], false),
        },
      }
    end
  end
  local finished, cancel, timer
  local function stop()
    finished = true
    if timer and not timer:is_closing() then
      timer:close()
    end
    if cancel then
      pcall(cancel)
    end
    job.stop = nil
  end
  job.stop = stop
  timer = vim.defer_fn(function()
    if finished then
      return
    end
    stop()
    job.lsp_timeout = true
    cb("")
  end, 800)
  local ok
  ok, cancel = pcall(vim.lsp.buf_request_all, job.buf, method, params, function(responses)
    if finished or job.cancelled then
      return
    end
    stop()
    local valid, result = pcall(locations, job, responses)
    cb(valid and result or "")
  end)
  if not ok and not finished then
    stop()
    cb("")
  end
end

return M
