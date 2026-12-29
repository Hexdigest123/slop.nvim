--- Result view: one reused scratch buffer "slop://rest/result" holding the (pretty-printed) body in its real
--- filetype; status, time and size in the winbar; `H` toggles the response headers: real lines above the body (as
--- virtual lines they could not be scrolled to, wrapped, searched or yanked).
---@class slop.rest.view
local M = {}

local api = vim.api

M.NAME = "rest/result"
M.MAX_FORMAT = 1024 * 1024

local current ---@type table?  last shown entry
local formatters = {}

local function stop_formatters()
  M._token = nil
  for handle in pairs(formatters) do
    pcall(handle.kill, handle, 15)
  end
  formatters = {}
end

--- Filetype for a Content-Type value.
---@param ctype? string
---@return string
function M.filetype(ctype)
  local t = (ctype or ""):lower():match("^%s*([^;]+)") or ""
  t = vim.trim(t)
  if t:match("json") then
    return "json"
  elseif t:match("xml") then
    return "xml"
  elseif t:match("html") then
    return "html"
  elseif t:match("javascript") or t:match("ecmascript") then
    return "javascript"
  elseif t:match("css") then
    return "css"
  elseif t:match("yaml") then
    return "yaml"
  elseif t:match("graphql") then
    return "graphql"
  end
  return "text"
end

---@param body string
---@param ctype? string
---@return boolean
function M.is_binary(body, ctype)
  local t = (ctype or ""):lower()
  -- image/svg+xml (like every +xml type) is text
  local text = t:match("[/+]xml") ~= nil
  if
    not text
    and (t:match("^image/") or t:match("octet%-stream") or t:match("^audio/") or t:match("^video/") or t:match("pdf"))
  then
    return true
  end
  return body:sub(1, 1024):find("%z") ~= nil
end

---@param n number
---@return string
function M.human_size(n)
  n = n or 0
  if n < 1024 then
    return ("%d B"):format(n)
  elseif n < 1024 * 1024 then
    return ("%.1f KiB"):format(n / 1024)
  end
  return ("%.1f MiB"):format(n / 1024 / 1024)
end

---@param ms number
---@return string
function M.human_time(ms)
  if not ms then
    return "?"
  end
  if ms < 1000 then
    return ("%d ms"):format(math.floor(ms + 0.5))
  end
  return ("%.2f s"):format(ms / 1000)
end

--- Pure fallback pretty-printer for JSON (key order is not preserved by vim.json). Numbers of 16+ digits are
--- shown as the server sent them (vars.json_decode()), not as the nearest double in exponent notation.
---@param body string
---@return string?
function M.json_pretty(body)
  local vars = require("slop.modules.rest.vars")
  local ok, data = pcall(vars.json_decode, body)
  if not ok then
    return nil
  end
  local eok, out = pcall(vars.json_encode, data, { indent = "  ", sort_keys = true })
  return eok and out or nil
end

--- Did a formatter keep the long numbers of `body`? jq before 1.7 prints 1234567890123456789 as
--- 1234567890123456800.
---@param body string
---@param out string
---@return boolean
local function numbers_kept(body, out)
  -- Compare numeric tokens in order: the same digits may also occur inside a string.
  local long_numbers = require("slop.modules.rest.vars").long_numbers
  local literals = long_numbers(body)
  return #literals == 0 or vim.deep_equal(literals, long_numbers(out))
end

--- Pretty-print `body` for `ft` asynchronously (jq / xmllint when available). cb(text) on the main loop.
---@param body string
---@param ft string
---@param enabled boolean
---@param cb fun(text: string)
function M.format(body, ft, enabled, cb)
  if not enabled or #body > M.MAX_FORMAT or body == "" then
    return cb(body)
  end
  local cmd
  if ft == "json" and vim.fn.executable("jq") == 1 then
    cmd = { "jq", "." }
  elseif ft == "xml" and vim.fn.executable("xmllint") == 1 then
    cmd = { "xmllint", "--format", "-" }
  end
  if not cmd then
    if ft == "json" then
      return cb(M.json_pretty(body) or body)
    end
    return cb(body)
  end
  local ok, handle
  ok, handle = pcall(vim.system, cmd, { stdin = body, text = true, timeout = 5000 }, function(r)
    vim.schedule(function()
      if not formatters[handle] then
        return
      end
      formatters[handle] = nil
      if r.code == 0 and r.stdout and r.stdout ~= "" and (ft ~= "json" or numbers_kept(body, r.stdout)) then
        cb((r.stdout:gsub("\n$", "")))
      elseif ft == "json" then
        cb(M.json_pretty(body) or body)
      else
        cb(body)
      end
    end)
  end)
  if ok then
    formatters[handle] = true
  else
    cb(ft == "json" and M.json_pretty(body) or body)
  end
end

local function esc(s)
  return (tostring(s or ""):gsub("%%", "%%%%"))
end

local MASK = "•••"

--- Display form of a request URL: path + query. Dropped or masked: the host (with `user:password@`), the values
--- in `hide` (what the variables took from .env, private env files, the process environment and prompts: the
--- .http file only shows `{{API_KEY}}`, the winbar must not show its value either) and the values of query
--- parameters with a sensitive name.
---@param url string
---@param hide? string[]  longest first
---@return string
local function short_url(url, hide)
  url = url or ""
  local rest = url:match("^%a[%w+.-]*://[^/?#]*(.*)$")
  local out = rest and (rest ~= "" and rest or "/") or url
  for _, v in ipairs(hide or {}) do
    -- (also as the runner sends it: spaces are %20)
    for _, needle in ipairs({ v, (v:gsub(" ", "%%20")) }) do
      out = out:gsub(vim.pesc(needle), MASK)
    end
  end
  local sensitive = require("slop.modules.rest.ai").sensitive
  return (
    out:gsub("([?&;])([^=&#;]+)=([^&#;]*)", function(sep, name, value)
      if value ~= "" and value ~= MASK and not value:match("^{{.-}}$") and sensitive(name) then
        return sep .. name .. "=" .. MASK
      end
    end)
  )
end

--- Pure: winbar text for an entry { req, res?, err?, env?, running?, hide? }.
---@param e table
---@return string
function M.winbar(e)
  local req = e.req or {}
  local target = esc(
    ((e.resolved and e.resolved.method) or req.method or "")
      .. " "
      .. short_url((e.resolved and e.resolved.url) or req.url or "", e.hide)
  )
  local parts
  if e.running then
    parts = { "%#SlopRestRunning# ⏳ " .. esc(e.running == true and "running" or e.running) .. " %*", target }
  elseif e.err then
    parts = { "%#SlopRestError# ✗ " .. esc(e.err) .. " %*", target }
  elseif e.res then
    local s = e.res.status or 0
    local hl = s >= 500 and "SlopRestError" or s >= 400 and "SlopRestWarn" or "SlopRestOk"
    local mark = s >= 400 and "✗" or "✓"
    parts = {
      ("%%#%s# %s %d %s %%*"):format(hl, mark, s, esc(e.res.reason or "")),
      target,
      M.human_time(e.res.time_ms),
      M.human_size(e.res.size),
    }
  else
    parts = { target }
  end
  if e.env then
    parts[#parts + 1] = "[" .. esc(e.env) .. "]"
  end
  return table.concat(parts, " · ") .. "%=%#SlopDim#H headers%*"
end

local function cfg()
  return require("slop.config").get("rest")
end

---@return integer buf, integer win
local function open()
  local c = cfg()
  local scratch = require("slop.core.ui.scratch")
  local buf, win = scratch.open(M.NAME, {
    layout = c.result.layout,
    enter = c.result.focus == true,
    size = c.result.size,
  })
  -- not only for a new buffer: :bdelete keeps the buffer but clears its mappings (and variables)
  if not vim.b[buf].slop_rest_keys then
    pcall(require("slop.core.keymaps").apply_buf, "rest", buf)
    vim.b[buf].slop_rest_keys = true
  end
  return buf, win
end

local function ns()
  return require("slop.core.util").ns("rest.result")
end

--- The headers block of an entry: status line, headers and a blank line ({} when there is no response).
---@param e? table
---@return string[]
local function header_lines(e)
  if not (e and e.res) then
    return {}
  end
  local res = e.res
  local out = { (("HTTP/%s %d %s"):format(res.version or "?", res.status or 0, res.reason or ""):gsub("%s+$", "")) }
  for _, h in ipairs(res.headers or {}) do
    out[#out + 1] = (h[1] .. ": " .. h[2]):gsub("\n", " ")
  end
  out[#out + 1] = ""
  return out
end

--- Put the headers block above the body (or take it away), as real buffer lines: they scroll, wrap, can be
--- searched and yanked like the body. `vim.b.slop_rest_header_lines` is the number of lines the block has now.
---@param buf integer
local function render_headers(buf)
  api.nvim_buf_clear_namespace(buf, ns(), 0, -1)
  local old = vim.b[buf].slop_rest_header_lines or 0
  local lines = vim.b[buf].slop_rest_headers == true and header_lines(current) or {}
  if old > 0 or #lines > 0 then
    local modifiable = vim.bo[buf].modifiable
    vim.bo[buf].modifiable = true
    api.nvim_buf_set_lines(buf, 0, old, false, lines)
    vim.bo[buf].modifiable = modifiable
    vim.bo[buf].modified = false
  end
  vim.b[buf].slop_rest_header_lines = #lines
  -- (above the body's syntax: these lines are no JSON)
  local function hl(row, s, e, group)
    if e > s then
      api.nvim_buf_set_extmark(buf, ns(), row, s, { end_col = e, hl_group = group, priority = 200 })
    end
  end
  for i, l in ipairs(lines) do
    if i == 1 then
      hl(0, 0, #l, "SlopRestStatus")
    elseif l ~= "" then
      local colon = l:find(":", 1, true) or #l
      hl(i - 1, 0, colon - 1, "SlopRestHeaderName")
      hl(i - 1, colon - 1, math.min(colon + 1, #l), "SlopDim")
      hl(i - 1, math.min(colon + 1, #l), #l, "SlopRestHeaderValue")
    end
  end
  for _, w in ipairs(api.nvim_list_wins()) do
    if api.nvim_win_get_buf(w) == buf then
      api.nvim_win_call(w, function()
        vim.fn.winrestview({ topline = 1 })
      end)
    end
  end
end

--- Replace the body lines of the result buffer (the headers block is put back above them when it is on).
---@param buf integer
---@param lines string[]
local function set_body(buf, lines)
  require("slop.core.ui.scratch").set_lines(buf, lines)
  vim.b[buf].slop_rest_header_lines = 0
  render_headers(buf)
end

--- Toggle the headers block of the result buffer.
function M.toggle_headers()
  local buf = require("slop.core.ui.scratch").find(M.NAME)
  if not buf then
    return
  end
  vim.b[buf].slop_rest_headers = not (vim.b[buf].slop_rest_headers == true)
  render_headers(buf)
end

--- Show "running" state for an entry.
---@param e table { req, resolved?, env?, running = true|string }
function M.running(e)
  stop_formatters()
  current = e
  local buf = open()
  if current == e then -- opening the window can itself replace the run
    require("slop.core.ui.scratch").set_winbar(buf, M.winbar(e))
    set_body(buf, {}) -- the previous response belongs to a different entry
  end
end

--- The request shown as running will never finish (cancelled): say so in the winbar. Nothing is (re)opened.
---@param msg string
function M.stopped(msg)
  if not (current and current.running) then
    return
  end
  -- Cancellation can arrive while running() is still opening the window.
  current.running, current.err = false, msg
  local buf = require("slop.core.ui.scratch").find(M.NAME)
  if buf then
    require("slop.core.ui.scratch").set_winbar(buf, M.winbar(current))
  end
end

--- Show a finished entry: { req, resolved?, res?, err?, env? } (with both err and res: the response is shown).
---@param e table
---@param on_shown? fun(buf: integer)
function M.show(e, on_shown)
  stop_formatters()
  current = e
  -- a pretty-print of an older response still running must not overwrite this one
  local token = {}
  M._token = token
  local scratch = require("slop.core.ui.scratch")
  local buf = open()
  scratch.set_winbar(buf, M.winbar(e))
  if e.err and not e.res then
    scratch.get(M.NAME, { filetype = "text" })
    local lines = vim.split(e.err, "\n", { plain = true })
    vim.list_extend(lines, { "", "(" .. (e.req.method or "") .. " " .. (e.req.url or "") .. ")" })
    set_body(buf, lines)
    if on_shown then
      on_shown(buf)
    end
    return
  end
  local res = e.res
  if res.body ~= "" and M.is_binary(res.body, res.content_type) then
    scratch.get(M.NAME, { filetype = "text" })
    set_body(buf, { ("(binary response: %s, %s)"):format(res.content_type or "?", M.human_size(#res.body)) })
    if on_shown then
      on_shown(buf)
    end
    return
  end
  local ft = M.filetype(res.content_type)
  M.format(res.body, ft, cfg().result.format, function(text)
    if M._token ~= token or scratch.find(M.NAME) ~= buf or not api.nvim_buf_is_loaded(buf) then
      return
    end
    scratch.get(M.NAME, { filetype = ft })
    -- CRLF bodies would show ^M on every line; the final newline is not an extra empty line
    text = text:gsub("\r\n", "\n"):gsub("\n$", "")
    set_body(buf, vim.split(text, "\n", { plain = true }))
    if on_shown then
      on_shown(buf)
    end
  end)
end

--- Entry currently shown (or nil).
---@return table?
function M.current()
  return current
end

function M.close()
  require("slop.core.ui.scratch").close(M.NAME)
end

function M.plan(lines)
  local scratch = require("slop.core.ui.scratch")
  local buf = scratch.open("rest/plan", { layout = "split", enter = true, filetype = "text" })
  scratch.set_lines(buf, lines)
  vim.keymap.set("n", "q", function()
    scratch.close("rest/plan")
  end, { buf = buf, desc = "slop: close request plan" })
end

function M.teardown()
  stop_formatters()
  current = nil
  local scratch = require("slop.core.ui.scratch")
  for _, name in ipairs({ M.NAME, "rest/plan" }) do
    local buf = scratch.find(name)
    if buf and vim.bo[buf].buftype == "nofile" and not vim.bo[buf].modifiable then
      pcall(scratch.delete, name)
    end
  end
end

return M
