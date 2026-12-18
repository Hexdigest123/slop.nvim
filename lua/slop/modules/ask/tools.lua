--- Read-only context for Ask. Search and LSP supply candidates; only redacted project text reaches a prompt.
local M = {}
local api = vim.api
local secrets = require("slop.core.secrets")
local context = require("slop.services.ai.context")
local MAX_FILE = 512 * 1024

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

--- Resolve a project-relative path from a search, a language server or a model citation.
--- Check the target too, including on every jump (a link may have changed since the answer).
function M.path(root, rel)
  if type(rel) ~= "string" then
    return
  end
  rel = rel:gsub("^%./", "")
  if not visible(rel) then
    return
  end
  local path = vim.fs.joinpath(root, rel)
  local base, real = vim.uv.fs_realpath(root), vim.uv.fs_realpath(path)
  if not base or not real then
    return
  end
  if package.config:sub(1, 1) == "\\" then
    base, real = base:gsub("\\", "/"), real:gsub("\\", "/")
  end
  if not visible(relative(base, real)) then
    return
  end
  local stat = vim.uv.fs_stat(path)
  if stat and stat.type == "file" and not secrets.is_blocked(path) and not secrets.is_blocked(real) then
    return path
  end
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
  local ok, content = pcall(context.file, path, { root = job.root, max_bytes = MAX_FILE })
  if ok and content then
    return vim.split(content.text, "\n", { plain = true })
  end
end

local function excerpt(rel, source, first, last)
  local out = {}
  for i = first, math.min(#source, last) do
    out[#out + 1] = ("%s:%d: %s"):format(rel, i, clip(source[i], 400))
  end
  return clip(table.concat(out, "\n"), 8000)
end

--- The cursor and buffer belong to the window where the question was asked, not the answer split.
function M.editor(job)
  local buf, pos = job.buf, job.cursor
  if
    not api.nvim_buf_is_loaded(buf)
    or vim.bo[buf].buftype ~= ""
    or context.git_message(buf)
    or secrets.is_blocked(buf)
  then
    return ""
  end
  local path = api.nvim_buf_get_name(buf)
  local rel = relative(job.root, path)
  if path ~= "" and not M.path(job.root, rel) then
    return ""
  end
  if rel then
    job.allowed[rel] = true
  end
  rel = rel or "[unnamed]"
  local row = pos[1] - 1
  local first = math.max(0, row - 12)
  local source = api.nvim_buf_get_lines(buf, first, row + 13, false)
  local safe, hidden = secrets.redact_lines(buf, source, first)
  local here = row - first + 1
  if safe[here] and source[here] == safe[here] and rel then
    job.line = safe[here]
    job.tick = api.nvim_buf_get_changedtick(buf)
  end
  local out = { ("Cursor: %s:%d:%d (%s)"):format(rel, row + 1, pos[2] + 1, vim.bo[buf].filetype) }
  local parsed, scope = pcall(require("slop.core.ts").scope, buf, { row, pos[2] })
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
  return clip(table.concat(out, "\n"), 8000)
end

local skip = {}
for word in
  (
    "and are can class code could defined definition does explain file find for from function how "
    .. "implementation implemented implement into method please project show that the this what when where which why "
    .. "with would you"
  ):gmatch("%w+")
do
  skip[word] = true
end

function M.terms(question)
  local terms = {}
  for word in question:gmatch("[%w_]+") do
    if #word >= 3 and #word <= 80 and not skip[word:lower()] and not vim.tbl_contains(terms, word) then
      terms[#terms + 1] = word
      if #terms == 3 then
        break
      end
    end
  end
  return terms
end

local function matches(text, terms)
  text = text:lower()
  for _, q in ipairs(terms) do
    if text:find(q:lower(), 1, true) then
      return true
    end
  end
end

--- Scan redacted, live text, including unsaved edits. Slice the fallback walk across event-loop turns.
local function scan(job, paths, terms, fallback, cb)
  local paths_by_name, other, seen = {}, {}, {}
  local function add(rel)
    if visible(rel) and not seen[rel] then
      seen[rel] = true
      local list = matches(rel, terms) and paths_by_name or other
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
  local results, i = {}, 0
  local limit = math.min(#candidates, fallback and 1000 or 60)
  local function step()
    if job.cancelled then
      return
    end
    local deadline = vim.uv.hrtime() + 6e6
    while i < limit and #results < 24 do
      i = i + 1
      local rel = candidates[i]
      local source = lines(job, rel)
      local count = 0
      for n, line in ipairs(source or {}) do
        if matches(line, terms) then
          job.allowed[rel] = true
          results[#results + 1] = ("%s:%d: %s"):format(rel, n, clip(line, 320))
          count = count + 1
          if count == 4 or #results == 24 then
            break
          end
        end
      end
      if vim.uv.hrtime() > deadline then
        return vim.defer_fn(step, 1)
      end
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
      if result.code > 1 then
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
local function locations(job, responses)
  local results = {}
  for _, response in pairs(responses) do
    local symbols = type(response.result) == "table" and response.result or {}
    if symbols.uri then
      symbols = { symbols }
    end
    for i = 1, math.min(#symbols, 50) do
      local s = symbols[i]
      local loc = s.location or s
      local uri = loc.uri or loc.targetUri
      local line = vim.tbl_get(loc.targetSelectionRange or loc.range or {}, "start", "line")
      if type(uri) == "string" and uri:match("^file:") and type(line) == "number" then
        local rel = relative(job.root, vim.uri_to_fname(uri))
        local path = M.path(job.root, rel)
        if path then
          job.allowed[rel] = true
          local name = type(s.name) == "string" and s.name or "definition at cursor"
          results[#results + 1] = ("%s:%d: %s"):format(rel, line + 1, clip(secrets.redact_text(name, path), 150))
          if #results == 12 then
            return table.concat(results, "\n")
          end
        end
      end
    end
  end
  return table.concat(results, "\n")
end

--- No query: look up the definition at the original cursor position, if it is still current.
function M.lsp(job, query, cb)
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

function M.run(job, call, cb)
  local q = call.query
  if call.tool == "read" then
    local rel = call.path
    -- A follow-up can refer to an earlier search hit. Recheck its path and read its live text.
    local known = job.allowed[rel]
    for _, turn in ipairs(job.history) do
      known = known or turn.allowed[rel]
    end
    local source = known and lines(job, rel)
    local start = tonumber(call.line) or 1
    if not source or start < 1 or start > #source or start ~= math.floor(start) then
      return cb("Unavailable path or line. Use a project path found by the tools.")
    end
    job.allowed[rel] = true
    return cb(excerpt(rel, source, start, start + 59))
  elseif call.tool == "definition" then
    return M.lsp(job, nil, cb)
  end
  if type(q) ~= "string" or not q:find("%S") or q:find("%c") or #q > 128 then
    return cb("Expected a short literal query.")
  end
  if call.tool == "search" then
    return M.search(job, { q }, cb)
  elseif call.tool == "symbols" then
    return M.lsp(job, q, cb)
  elseif call.tool == "files" then
    local found = {}
    for _, rel in ipairs(context.files(job.root)) do
      if matches(rel, { q }) and M.path(job.root, rel) then
        job.allowed[rel] = true
        found[#found + 1] = rel
        if #found == 40 then
          break
        end
      end
    end
    return cb(clip(table.concat(found, "\n"), 4000))
  end
  cb("Unknown tool.")
end

return M
