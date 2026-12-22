--- Eligibility and provenance of completion context. Keep file identities separate
--- from prompt text: history, cached results and the sources command outlive a request.
local M = {}
local api = vim.api
local secrets = require("slop.core.secrets")
local project = require("slop.core.project")

-- A new file has no realpath yet. Resolve its parent, but never treat a dangling
-- symlink or an unresolvable directory as evidence of project membership.
local function canonical(path)
  if path:sub(1, 1) ~= "/" and not path:match("^%a:[/\\]") then
    return nil
  end
  local real = vim.uv.fs_realpath(path)
  if not real and not vim.uv.fs_lstat(path) then
    local dir = vim.uv.fs_realpath(vim.fs.dirname(path))
    real = dir and vim.fs.joinpath(dir, vim.fs.basename(path))
  end
  return real and vim.fs.normalize(real, { expand_env = false }) or nil
end

function M.identity(buf)
  local path = secrets.effective_path(buf)
  return { name = api.nvim_buf_get_name(buf), path = path, real = canonical(path) }
end

local function directory(path)
  local ok, dir = pcall(project.find_root, path)
  if not ok then
    return nil -- a custom marker failed, so project membership is unknown
  end
  dir = dir or vim.fs.dirname(path)
  local prefix = dir:sub(-1) == "/" and dir or dir .. "/"
  return vim.startswith(path, prefix) and dir or nil
end

local function root(id)
  -- project.root() falls back to cwd even for an unrelated file. Without
  -- markers only siblings may share context. An unnamed buffer stands alone.
  if id.name == "" or not id.real then
    return nil
  end
  local dir = directory(id.real)
  if id.name ~= id.path then
    local real = canonical(id.name)
    if not real or directory(real) ~= dir then
      return nil
    end
  end
  return dir
end

--- Hard limits shared by the target buffer and all additional sources.
function M.allowed(buf, c)
  if not require("slop.core.util").buf_valid(buf) then
    return false, "invalid buffer"
  end
  local bo = vim.bo[buf]
  if vim.tbl_contains(c.exclude.buftypes, bo.buftype) then
    return false, "buftype " .. bo.buftype
  end
  if not bo.modifiable then
    return false, "not modifiable"
  end
  if not (vim.tbl_contains(c.filetypes, "*") or vim.tbl_contains(c.filetypes, bo.filetype)) then
    return false, "filetype not enabled"
  end
  if vim.tbl_contains(c.exclude.filetypes, bo.filetype) then
    return false, "filetype excluded"
  end
  if api.nvim_buf_line_count(buf) > c.exclude.max_lines then
    return false, "too many lines"
  end
  local name = api.nvim_buf_get_name(buf)
  if name ~= "" and vim.fn.getfsize(name) > c.exclude.max_filesize then
    return false, "file too large"
  end
  if secrets.is_blocked(buf) or (name ~= secrets.effective_path(buf) and secrets.is_blocked(name)) then
    return false, "blocked by secrets rules"
  end
  -- The first secrets lookup may have loaded Cloak and disabled completion.
  if vim.b[buf].completion == false then
    return false, "vim.b.completion = false"
  end
  return true
end

function M.new(buf)
  local id = M.identity(buf)
  return { buf = buf, origin = id, dir = root(id), generation = secrets.generation(), entries = {} }
end

--- A source can be looked up several times per prompt (neighbours, edits and
--- ring). Check it once for this prompt, including any newly applied exclusions.
function M.filter(buf, c, report)
  if not c then
    local config = require("slop.config")
    c = #config.errors("complete") == 0 and config.get("complete") or nil
  end
  local origin = (report or M.new(buf)).dir
  local checked = {}
  local function check(b)
    if not origin or not c or not M.allowed(b, c) or vim.b[b].slop_complete == false or vim.bo[b].buftype ~= "" then
      return false
    end
    if require("slop.services.ai.context").git_message(b) then
      return false
    end
    local id = M.identity(b)
    if root(id) ~= origin then
      return false
    end
    if b ~= buf and type(c.condition) == "function" then
      local ok, allow = pcall(c.condition, b)
      if not ok or not allow then
        return false
      end
    end
    return id
  end
  return function(b, recorded)
    if checked[b] == nil then
      checked[b] = check(b)
    end
    return checked[b] and (not recorded or vim.deep_equal(checked[b], recorded))
  end
end

--- Record one entry per contributing buffer and kind, after packing.
function M.add(report, kind, buf)
  for _, entry in ipairs(report.entries) do
    if entry.buf == buf and entry.kind == kind then
      return
    end
  end
  local id = buf == report.buf and report.origin or M.identity(buf)
  report.entries[#report.entries + 1] = { kind = kind, buf = buf, id = id }
end

--- Validate a saved prompt before requesting an alternative, using a cache
--- entry or disclosing its source names.
function M.valid(report, buf, c)
  if not report or report.buf ~= buf or report.generation ~= secrets.generation() or not M.allowed(buf, c) then
    return false
  end
  if not vim.deep_equal(report.origin, M.identity(buf)) or root(report.origin) ~= report.dir then
    return false
  end
  local eligible
  for _, entry in ipairs(report.entries) do
    if entry.buf ~= buf or entry.kind == "recent_edit" or entry.kind == "ring" then
      eligible = eligible or M.filter(buf, c, report)
      if not eligible(entry.buf, entry.id) then
        return false
      end
    end
  end
  return true
end

--- Use the same safe relative names in the prompt and the report. Both paths
--- are canonical: slice directly so "$NAME" in a file name stays literal
--- (vim.fs.relpath expands environment variables).
function M.path(report, id)
  local dir = report.dir
  if not dir or not id.real then
    return nil
  end
  local prefix = dir:sub(-1) == "/" and dir or dir .. "/"
  if not vim.startswith(id.real, prefix) then
    return nil
  end
  local path = id.real:sub(#prefix + 1)
  if path == "" or path:find("[%c:@?#=]") or select(2, secrets.redact_text(path, id.path)) ~= 0 then
    return nil
  end
  return path
end

--- Public projection. Never return private identities or prompt text.
function M.describe(report)
  local out = {}
  for _, entry in ipairs(report.entries) do
    out[#out + 1] = { kind = entry.kind, buf = entry.buf, path = M.path(report, entry.id) }
  end
  return out
end

return M
