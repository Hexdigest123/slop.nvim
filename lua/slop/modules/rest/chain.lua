--- Request chaining: dependencies from `# @depends a, b` plus `{{name.response...}}` references (also inside the
--- file variables a request uses, transitively), and a topological run plan for the missing ones. Pure.
---@class slop.rest.chain
local M = {}

local vars = require("slop.modules.rest.vars")

--- Names this request depends on (explicit first, then inferred; unique, self excluded).
---@param req slop.rest.Request
---@param file_vars? table<string, string>  file variables visible to the request
---@param env? table
---@param defaults? table<string, string>
---@return string[], table<string, table> details  required fields and whether only comment-like lines refer to them
function M.deps(req, file_vars, env, defaults)
  local out, details, prompted = {}, {}, {}
  local function add(name, ref, comment)
    if not name or name == "" or name == req.name then
      return
    end
    if not details[name] then
      details[name] = { refs = {}, comment = true }
      out[#out + 1] = name
    end
    local d = details[name]
    d.comment = d.comment and comment == true
    if ref then
      d.refs[ref] = true
    end
  end
  for _, d in ipairs(req.meta and req.meta.depends or {}) do
    add(d)
  end
  for _, p in ipairs(req.meta and req.meta.prompt or {}) do
    prompted[p.name] = true
  end
  -- Track both uses: a variable mentioned in a comment can also be used in a real header.
  local visited = { [true] = {}, [false] = {} }
  local function scan(text, comment)
    for _, ref in ipairs(vars.refs(text)) do
      local cname = vars.chain_ref(ref)
      if cname then
        add(cname, ref, comment)
      elseif not prompted[ref] and not visited[comment][ref] and ref:sub(1, 1) ~= "$" then
        visited[comment][ref] = true
        local value = file_vars and file_vars[ref]
        if value == nil and env and env[ref] ~= nil then
          value = vars.stringify(env[ref])
        end
        if value then
          scan(value, comment)
        end
      end
    end
  end
  scan(req.url, false)
  local has = {}
  for _, h in ipairs(req.headers or {}) do
    has[h[1]:lower()] = true
    scan(h[1], false)
    scan(h[2], false)
  end
  local names = vim.tbl_keys(defaults or {})
  table.sort(names)
  for _, name in ipairs(names) do
    if not has[name:lower()] then
      has[name:lower()] = true
      scan(defaults[name], false)
    end
  end
  for line in (req.body or ""):gmatch("[^\n]+") do
    if not line:match("^<%s+%S") then -- raw file inclusions have no expansion
      scan(line, line:match("^%s*#") ~= nil or line:match("^%s*//") ~= nil)
    end
  end
  return out, details
end

---@class slop.rest.ChainOpts
---@field lookup fun(name: string, from: slop.rest.Request): slop.rest.Request?, string?  resolve a dependency name
---@field has_response? fun(req: slop.rest.Request): boolean
---@field file_vars? fun(req: slop.rest.Request): table<string, string>
---@field context? fun(req: slop.rest.Request): slop.rest.VarCtx
---@field headers? table<string,string>

---@param req slop.rest.Request
---@return string
local function label(req)
  return req.name or ((req.file and vim.fs.basename(req.file) or "?") .. ":" .. tostring(req.line))
end

---@param req slop.rest.Request
---@return string
local function key(req)
  return (req.file or "") .. ":" .. tostring(req.line)
end

--- Run plan for `target`: missing dependencies first (depth-first, topological), `target` last.
--- Without has_response the caller gets the full graph, to validate cached inputs in dependency order.
---@param target slop.rest.Request
---@param opts slop.rest.ChainOpts
---@return slop.rest.Request[]? plan, string? err, table? edges
function M.plan(target, opts)
  local order, done, onstack, path, edges = {}, {}, {}, {}, {}

  local function visit(req, is_target)
    local k = key(req)
    if done[k] then
      return true
    end
    if onstack[k] then
      local cyc = {}
      local started = false
      for _, p in ipairs(path) do
        if key(p) == k then
          started = true
        end
        if started then
          cyc[#cyc + 1] = label(p)
        end
      end
      cyc[#cyc + 1] = label(req)
      return false, "dependency cycle: " .. table.concat(cyc, " -> ")
    end
    if not is_target and opts.has_response and opts.has_response(req) then
      done[k] = req
      return true
    end
    onstack[k] = true
    path[#path + 1] = req
    local ctx = opts.context and opts.context(req) or {}
    local fv = ctx.file or (opts.file_vars and opts.file_vars(req) or nil)
    local names, details = M.deps(req, fv, ctx.env, opts.headers)
    edges[req] = {}
    for _, name in ipairs(names) do
      local dep, lerr = opts.lookup(name, req)
      if not dep then
        onstack[k] = nil
        return false, lerr or ("unknown dependency '%s' of '%s'"):format(name, label(req))
      end
      local ok, err = visit(dep, false)
      if not ok then
        return false, err
      end
      local edge = details[name]
      edge.req = done[key(dep)] -- canonical node, also for diamonds across files
      table.insert(edges[req], edge)
    end
    path[#path] = nil
    onstack[k] = nil
    done[k] = req
    order[#order + 1] = req
    return true
  end

  local ok, err = visit(target, true)
  if not ok then
    return nil, err
  end
  return order, nil, edges
end

return M
