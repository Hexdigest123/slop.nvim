--- Unified diffs of git as text: made safe to send, and cut to a size. (core.ui.diff shows diffs in buffers.)
--- OWNER: commit.
---
---   local diff, dropped = patch.redact(raw, { root = root, markers = markers })   -- markers: git.key_markers()
---   local text, files, cut = patch.budget(diff, { max_chars = 20000 })
---@class slop.patch
local M = {}

--- Drop every diff section whose header core.secrets.diff_paths() cannot read (no a/ b/ prefixes, a broken quote)
--- and any text before the first section, so core.secrets.redact_diff always knows which file a line belongs to.
--- Names that git C-quoted (`"a/we\"ird.txt"`) are read like the others.
---@param diff string
---@return string diff, integer dropped
function M.sanitize(diff)
  local paths = require("slop.core.secrets").diff_paths
  local out, keep, dropped, started = {}, false, 0, false
  for _, l in ipairs(vim.split(diff or "", "\n", { plain = true })) do
    if vim.startswith(l, "diff --git ") then
      started = true
      local a, b = paths(l)
      -- Git doesn't quote spaces alone. With two unquoted " b/" separators even a forced-prefix
      -- diff could apply the wrong path's rules. C-quoted names have an explicit boundary.
      keep = a ~= nil and b ~= nil and (l:find('"', 1, true) ~= nil or not b:find(" b/", 1, true))
      if not keep then
        dropped = dropped + 1
        out[#out + 1] = "[slop: diff of a file with an unreadable path omitted]"
      end
    end
    if started and keep then
      out[#out + 1] = l
    end
  end
  return table.concat(out, "\n"), dropped
end

--- A hunk header without what git appends after the closing "@@": the nearest line above the hunk that starts with
--- a letter (the "function context"). It is a line of the file, outside the hunk, and no redaction rule ever saw
--- it: an API key or a line of a private key four lines above a change would be sent as it is.
---@param line string  "@@ -a,b +c,d @@ context"
---@return string
local function hunk_header(line)
  return line:match("^(@@+ [-+%d, ]+ @@+)") or "@@"
end

--- Defence in depth after core.secrets.redact_diff (which works line by line): re-run the secret rules over each
--- hunk's content as a whole, so multi-line rules (PEM private-key blocks) also apply inside diffs, and drop the
--- function context of the hunk headers (see hunk_header).
---@param diff string  a/ b/ headers (see sanitize)
---@param root? string  the repository the paths are relative to (their rules are looked up by absolute path)
---@return string diff, integer n
function M.redact_hunks(diff, root)
  local secrets = require("slop.core.secrets")
  local out, n = {}, 0
  local path, signs, bodies = nil, {}, {}
  local function flush()
    if #bodies > 0 then
      local red, k = secrets.redact_lines(path, bodies, 0)
      n = n + k
      for i, b in ipairs(red) do
        out[#out + 1] = signs[i] .. b
      end
    end
    signs, bodies = {}, {}
  end
  local in_hunk = false
  for _, l in ipairs(vim.split(diff, "\n", { plain = true })) do
    local sign, body = l:match("^([+%- ])(.*)$")
    if in_hunk and sign then
      signs[#signs + 1], bodies[#bodies + 1] = sign, body
    else
      flush()
      if vim.startswith(l, "diff --git ") then
        -- (the new path, unquoted where git quoted it; a header that cannot be read has no file's rules)
        local _, b = secrets.diff_paths(l)
        path = b and ((root and not vim.startswith(b, "/")) and vim.fs.joinpath(root, b) or b) or nil
        in_hunk = false
      elseif vim.startswith(l, "@@") then
        in_hunk = true
        l = hunk_header(l)
      elseif not sign and l ~= "" and not vim.startswith(l, "\\") then
        in_hunk = false
      end
      out[#out + 1] = l
    end
  end
  flush()
  return table.concat(out, "\n"), n
end

--- All that a diff from git needs before it may be sent: sections whose file is unknown are dropped, blocked files
--- omitted and secrets replaced (see core.secrets.redact_diff() for `root` and `markers`).
---@param diff string
---@param opts? {root?: string, markers?: table}
---@return string diff, integer dropped  sections with a header that cannot be read
function M.redact(diff, opts)
  local safe, dropped = M.sanitize(diff)
  safe = require("slop.core.secrets").redact_diff(safe, opts)
  return (M.redact_hunks(safe, opts and opts.root)), dropped
end

local function summary(f, why)
  -- (under the section's own header line: git quoted the names in it where they need it)
  return ("%s\n[slop: diff omitted (%s): +%d -%d lines]\n"):format(f.text:match("^[^\n]*"), why, f.added, f.removed)
end

local function truncate(f, limit)
  local note = ("[slop: diff truncated: +%d -%d lines in this file]\n"):format(f.added, f.removed)
  limit = limit - #note
  local out, size = {}, 0
  for _, l in ipairs(vim.split(f.text, "\n", { plain = true, trimempty = true })) do
    if size + #l + 1 > limit then
      break
    end
    out[#out + 1] = l
    size = size + #l + 1
  end
  -- Without even the header, the note would look like part of the preceding file.
  if #out > 0 then
    return table.concat(out, "\n") .. "\n" .. note
  end
end

-- room kept for fold_note() (it is shorter: six directory names of at most 40 bytes)
local FOLD_RESERVE = 500

--- One note for the files whose summaries no longer fit: how many, their changed lines and where most of them are.
---@param files slop.git.FileDiff[]
---@return string
local function fold_note(files)
  local added, removed, count, dirs = 0, 0, {}, {}
  for _, f in ipairs(files) do
    added, removed = added + f.added, removed + f.removed
    local dir = f.path:gsub("%c", "?"):match("^(.*)/[^/]*$") or "." -- (an unquoted name may hold a line break)
    dir = dir:match("^([^/]+/[^/]+)") or dir -- two levels say enough
    if not count[dir] then
      count[dir] = 0
      dirs[#dirs + 1] = dir
    end
    count[dir] = count[dir] + 1
  end
  table.sort(dirs, function(a, b)
    if count[a] ~= count[b] then
      return count[a] > count[b]
    end
    return a < b
  end)
  local top = {}
  for i = 1, math.min(#dirs, 6) do
    local d = dirs[i]
    if #d > 40 then
      d = d:sub(1, 40 + vim.str_utf_start(d, 41)) .. "…"
    end
    local name = d == "." and "the top level" or (d .. "/")
    top[i] = ("%s (%d)"):format(name, count[dirs[i]])
  end
  return ("[slop: %d more files not shown: +%d -%d lines; in %s%s]\n"):format(
    #files,
    added,
    removed,
    table.concat(top, ", "),
    #dirs > 6 and ", …" or ""
  )
end

---@class slop.patch.BudgetOpts
---@field max_chars integer
---@field summarize? string[]   globs (core.secrets.match_glob) of files only summarised (lock/generated files)
---@field min_file_chars? integer  below this share a file is summarised instead of truncated (default 400)

---@class slop.patch.FileInfo
---@field path string
---@field added integer
---@field removed integer
---@field note? "summarized"|"truncated"|"omitted"
---@field folded? boolean  not even its summary is in the diff (it is part of the "more files" note)

--- Fit a (redacted) diff into `max_chars`: lock/generated files are summarised; when the rest is still too big
--- the budget is shared per file (small files kept whole, big ones truncated, tiny shares summarised). `max_chars`
--- is a hard limit: summaries that do not fit either are folded into one note.
---@param diff string
---@param opts slop.patch.BudgetOpts
---@return string diff, slop.patch.FileInfo[] files, boolean cut
function M.budget(diff, opts)
  local git = require("slop.core.git")
  local match = require("slop.core.secrets").match_glob
  local files = git.split_diff(diff)
  local items, infos, cut = {}, {}, false
  for i, f in ipairs(files) do
    local info = { path = f.path, added = f.added, removed = f.removed }
    local text = f.text
    for _, g in ipairs(opts.summarize or {}) do
      if match(g, f.path) then
        text, info.note, cut = summary(f, "generated or lock file"), "summarized", true
        break
      end
    end
    items[i] = { f = f, text = text, fixed = info.note ~= nil }
    infos[i] = info
  end
  local total = 0
  for _, it in ipairs(items) do
    total = total + #it.text
  end
  local note
  if total > opts.max_chars then
    cut = true
    local budget = opts.max_chars - FOLD_RESERVE
    local flex = {}
    for i, it in ipairs(items) do
      if it.fixed then
        budget = budget - #it.text
      else
        flex[#flex + 1] = i
      end
    end
    table.sort(flex, function(a, b)
      return #items[a].text < #items[b].text
    end)
    local n = #flex
    local min = opts.min_file_chars or 400
    local room = math.floor(opts.max_chars / 4) -- left for the summaries of the files that do not fit
    for _, i in ipairs(flex) do
      local it = items[i]
      local share = math.floor(math.max(budget, 0) / n)
      -- (a file smaller than `min` stays whole while there is room: its summary would be about as long)
      if #it.text > share and not (#it.text <= min and budget - #it.text >= room) then
        local shortened = share >= min and truncate(it.f, share)
        if shortened then
          it.text, infos[i].note = shortened, "truncated"
        else
          it.text, infos[i].note = summary(it.f, "too large"), "omitted"
        end
      end
      budget = budget - #it.text
      n = n - 1
    end
    -- Every file still costs a summary line, and those were not shared out: with thousands of files (the first
    -- commit of a project, vendored code, a mass rename) they alone exceed the budget many times. The summaries of
    -- the files with the fewest changed lines are folded into one note.
    local size, rest = 0, {}
    for i, it in ipairs(items) do
      size = size + #it.text
      if infos[i].note == "summarized" or infos[i].note == "omitted" then
        rest[#rest + 1] = i
      end
    end
    table.sort(rest, function(a, b)
      local ca, cb = items[a].f.added + items[a].f.removed, items[b].f.added + items[b].f.removed
      if ca ~= cb then
        return ca < cb
      end
      return a > b
    end)
    local folded = {}
    for _, i in ipairs(rest) do
      if size + FOLD_RESERVE <= opts.max_chars then
        break
      end
      size = size - #items[i].text
      items[i].text, infos[i].folded = "", true
      folded[#folded + 1] = items[i].f
    end
    note = #folded > 0 and fold_note(folded) or nil
    if note and size + #note > opts.max_chars then
      -- A caller can give us less than FOLD_RESERVE for the entire diff.
      local short = ("[slop: %d files omitted]\n"):format(#folded)
      note = size + #short <= opts.max_chars and short or nil
    end
  end
  local out = {}
  for _, it in ipairs(items) do
    out[#out + 1] = it.text
  end
  out[#out + 1] = note
  return table.concat(out), infos, cut
end

return M
