--- Read-only parameter checks. The syntax node and its doc come from a single parse of the live buffer.
local M = {}

---@class slop.doc.Check
---@field ok boolean
---@field params string[]       in declaration order
---@field documented string[]   in tag order
---@field missing string[]      in the signature only
---@field stale string[]        in the doc only

local js = { javascript = true, typescript = true, tsx = true }

-- Follow only the binding, never identifiers from a default expression or type annotation.
local function binding(node)
  while node do
    local kind = node:type()
    if kind == "required_parameter" or kind == "optional_parameter" then
      node = node:field("pattern")[1]
    elseif kind == "assignment_pattern" then
      node = node:field("left")[1]
    elseif kind == "rest_pattern" then
      node = node:named_child(node:named_child_count() - 1) -- `... /* comment */ args`
    else
      return node
    end
  end
end

local function parameters(t, node)
  local list = node:field("parameters")[1]
  local single = not list and node:field("parameter")[1] -- `x => ...`
  if not (list or single) or (list or single):has_error() then
    return nil, "cannot read a complete parameter list"
  end
  if single then
    if single:type() == "identifier" then
      return { vim.treesitter.get_node_text(single, t.buf) }
    end
    return nil, "unsupported arrow function parameter"
  end
  local out = {}
  for child in list:iter_children() do
    if child:named() and child:type() ~= "comment" then
      local n = binding(child)
      if n and n:type() == "identifier" then
        out[#out + 1] = vim.treesitter.get_node_text(n, t.buf)
      elseif n and n:type() == "vararg_expression" then
        out[#out + 1] = "..."
      elseif not n or n:type() ~= "this" then
        return nil, "unsupported parameter pattern (destructuring cannot be matched to a single doc name)"
      end
    end
  end
  return out
end

local typed =
  { string = true, number = true, int = true, bool = true, table = true, tab = true, func = true, thread = true }

-- A type or default can contain nested delimiters and quoted literals such as [sep="]"].
local function group(text, close)
  local open, depth, i = text:sub(1, 1), 1, 2
  local quote
  while i <= #text do
    local c = text:sub(i, i)
    if quote then
      if c == "\\" then
        i = i + 1
      elseif c == quote then
        quote = nil
      end
    elseif c == '"' or c == "'" or c == "`" then
      quote = c
    elseif c == open then
      depth = depth + 1
    elseif c == close then
      depth = depth - 1
      if depth == 0 then
        return text:sub(2, i - 1), text:sub(i + 1)
      end
    end
    i = i + 1
  end
end

local identifier = "[%a_$\128-\255][%w_$\128-\255]*"

-- Read a complete parameter name, ignoring JSDoc properties (`options.size`, `items[].id`).
local function tag(kind, rest, lua)
  local name
  if lua then
    if kind ~= "param" and kind ~= "tparam" and not typed[kind] then
      return
    end
    if rest:sub(1, 1) == "[" then
      local _, tail = group(rest, "]")
      rest = tail or ""
    end
    rest = vim.trim(rest)
    if kind == "tparam" then
      rest = rest:match("^%S+%s+(.+)$") or ""
    end
    name = rest:match("^%S+")
  else
    if kind ~= "param" and kind ~= "arg" and kind ~= "argument" then
      return
    end
    rest = vim.trim(rest)
    if rest:sub(1, 1) == "{" then
      local _, tail = group(rest, "}")
      rest = vim.trim(tail or "")
    end
    if rest:sub(1, 1) == "[" then
      local body, tail = group(rest, "]")
      if body and (tail == "" or tail:match("^%s")) then
        name = vim.trim(body:match("^[^=]*"))
      end
    else
      name = rest:match("^%S+")
    end
    name = name and name:gsub("^%.%.%.", "")
    if name and (name:match("^" .. identifier .. "%.%S") or name:match("^" .. identifier .. "%b[]")) then
      return
    end
  end
  name = name and name:gsub("%?$", "")
  if not name or not ((lua and name == "...") or name:match("^" .. identifier .. "$")) then
    return nil, "unsupported parameter tag; expected @param name or @param {type} name"
  end
  return name
end

local function difference(a, b)
  local out, seen = {}, {}
  for _, name in ipairs(b) do
    seen[name] = true
  end
  for _, name in ipairs(a) do
    if not seen[name] then
      out[#out + 1] = name
      seen[name] = true
    end
  end
  return out
end

---@param opts? slop.doc.GenerateOpts
---@return slop.doc.Check? result, string? err
function M.check(opts)
  opts = opts or {}
  local t, err, node = require("slop.modules.doc.target").find(opts.buf, opts.pos, "func")
  if not t or not node then
    return nil, err
  end
  local lua = t.lang == "lua"
  if not lua and not js[t.lang] then
    return nil, ("unsupported language %s: doc check supports LuaLS/LDoc and JS/TS JSDoc"):format(t.lang)
  end
  local params, why = parameters(t, node)
  if not params then
    return nil, why
  end
  local documented = {}
  local head = lua and node:field("name")[1]
  local implicit_self = head and head:type() == "method_index_expression" and not vim.tbl_contains(params, "self")
  for kind, rest in require("slop.modules.doc.langs").tags(t.doc, lua) do
    local name, problem = tag(kind, rest, lua)
    if problem then
      return nil, problem
    end
    if name and not (implicit_self and name == "self") and not (not lua and name == "this") then
      documented[#documented + 1] = name
    end
  end
  local missing, stale = difference(params, documented), difference(documented, params)
  return { ok = #missing + #stale == 0, params = params, documented = documented, missing = missing, stale = stale }
end

function M.run()
  local log = require("slop.core.log").scope("doc")
  local result, err = M.check()
  if not result then
    log.notify(err, vim.log.levels.WARN)
    return
  end
  if result.ok then
    log.notify(("parameter names match (%d)"):format(#result.params), vim.log.levels.INFO)
    return
  end
  local parts = {}
  for _, key in ipairs({ "missing", "stale" }) do
    if #result[key] > 0 then
      parts[#parts + 1] = key .. ": " .. table.concat(result[key], ", ")
    end
  end
  log.notify(require("slop.core.secrets").redact_text(table.concat(parts, "; ")), vim.log.levels.WARN)
end

return M
