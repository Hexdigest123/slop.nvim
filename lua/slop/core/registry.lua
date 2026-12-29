--- Module + service registry: discovery, enable/disable, contract validation, load-once.
---
--- Modules: `lua/slop/modules/<name>/init.lua` (built-in, discovered on the runtimepath) or
--- `opts.modules = { <name> = spec }` (user modules). Services: `lua/slop/services/<name>/init.lua`.
---@class slop.registry
local M = {}

local api = vim.api

---@class slop.Subcommand
---@field impl fun(args: string[], cmd: vim.api.keyset.create_user_command.command_args)
---@field complete? fun(arg_lead: string, args: string[], cmdline: string): string[]  args = words after the sub
---@field desc? string
---@field default? boolean  run when `:Slop <module>` is given without a subcommand
---@field nargs? 0           takes no arguments: followed by words, they are the default subcommand's text

---@class slop.ModuleSpec
---@field name string                     must equal the directory / opts.modules key
---@field description string
---@field defaults table                  merged under opts[<name>]; must include `enabled` (boolean)
---@field schema? fun(cfg: table, check: fun(path: string, value: any, validator: any, optional?: boolean, message?: string))
---@field services? string[]              e.g. { "ai" }; set up before this module's setup()
---@field setup fun(cfg: table)           called on first use, once per load (again after teardown)
---@field commands? table<string, slop.Subcommand>
---@field keymaps? table<string, slop.KeymapSpec>|fun(cfg: table): table<string, slop.KeymapSpec>
---@field health? fun()                   its section in :checkhealth slop (must not require setup())
---@field api? table                      exposed as require("slop").<name>
---@field highlights? table<string, vim.api.keyset.highlight>  Slop<Module><Thing> groups (default = true)
---@field open_keys? string[]             accepted option paths, including those with no default; children are free-form
---@field teardown? fun()                 undo setup() (enables :Slop modules disable without restart)
---@field manifest? slop.ManifestEntry    user modules only: lazy triggers (default { cmd = true })

---@class slop.ServiceSpec
---@field name string
---@field description string
---@field defaults? table                 merged under opts[<name>]
---@field schema? fun(cfg: table, check: function)
---@field setup? fun(cfg: table)          called once, before the first module that declares it is set up
---@field health? fun()
---@field open_keys? string[]

M.RESERVED = { health = true, log = true, modules = true, config = true, setup = true, load = true, version = true }

local SPEC_FIELDS = {
  name = true,
  description = true,
  defaults = true,
  schema = true,
  services = true,
  setup = true,
  commands = true,
  keymaps = true,
  health = true,
  api = true,
  highlights = true,
  open_keys = true,
  teardown = true,
  manifest = true,
}

---@class slop.registry.State
---@field status "loading"|"loaded"|"failed"
---@field api? table
---@field error? string
---@field kept? boolean  disabled without a teardown; setup is still in effect

local state = {} ---@type table<string, slop.registry.State>
local specs = {} ---@type table<string, slop.ModuleSpec|false>
local spec_errors = {} ---@type table<string, string>
local services = {} ---@type table<string, {spec: slop.ServiceSpec, ready: boolean}>
local discovered = nil ---@type string[]?

local function log()
  return require("slop.core.log")
end

local function config()
  return require("slop.config")
end

--- Built-in module names found on the runtimepath (lua/slop/modules/*/init.lua).
---@return string[]
function M.discover()
  if discovered then
    return discovered
  end
  local seen, out = {}, {}
  for _, f in ipairs(api.nvim_get_runtime_file("lua/slop/modules/*/init.lua", true)) do
    local name = f:match("modules[/\\]([^/\\]+)[/\\]init%.lua$")
    if name and not seen[name] then
      seen[name] = true
      out[#out + 1] = name
    end
  end
  table.sort(out)
  discovered = out
  return out
end

--- All module names: manifest ∪ discovered ∪ user modules (sorted).
---@param opts? {enabled?: boolean}  only enabled ones
---@return string[]
function M.names(opts)
  local seen, out = {}, {}
  local function add(n)
    if type(n) == "string" and not seen[n] then
      seen[n] = true
      if not (opts and opts.enabled) or M.is_enabled(n) then
        out[#out + 1] = n
      end
    end
  end
  for n in pairs(require("slop.manifest")) do
    add(n)
  end
  for _, n in ipairs(M.discover()) do
    add(n)
  end
  for n in pairs(config().user_modules()) do
    add(n)
  end
  table.sort(out)
  return out
end

-- LuaRocks installs the Lua sources on package.path, separately from
-- plugin/ and doc/ on the runtimepath. Recognize shipped services without
-- requiring them or depending on Neovim's runtime file search.
local builtin_services = { ai = true }

local function has_service(name)
  return builtin_services[name]
    or services[name] ~= nil
    or #api.nvim_get_runtime_file("lua/slop/services/" .. name .. "/init.lua", false) > 0
end

--- Shipped services and service names found on the runtimepath.
---@return string[]
function M.service_names()
  local seen = vim.deepcopy(builtin_services)
  for _, f in ipairs(api.nvim_get_runtime_file("lua/slop/services/*/init.lua", true)) do
    local name = f:match("services[/\\]([^/\\]+)[/\\]init%.lua$")
    if name then
      seen[name] = true
    end
  end
  local out = vim.tbl_keys(seen)
  table.sort(out)
  return out
end

--- "module" | "service" | nil
---@param name string
---@return "module"|"service"|nil
function M.kind(name)
  if type(name) ~= "string" or name == "" or M.RESERVED[name] then
    return nil
  end
  if require("slop.manifest")[name] or config().user_modules()[name] then
    return "module"
  end
  if vim.tbl_contains(M.discover(), name) then
    return "module"
  end
  if has_service(name) then
    return "service"
  end
  return nil
end

--- Manifest entry (built-in) or spec.manifest (user module); `{ cmd = true }` otherwise.
---@param name string
---@return slop.ManifestEntry
function M.entry(name)
  local e = require("slop.manifest")[name]
  if e then
    return e
  end
  local um = config().user_modules()[name]
  if um and type(um.manifest) == "table" then
    return um.manifest
  end
  return { cmd = true }
end

---@param name string
---@return boolean
---@return string? err
function M.is_enabled(name)
  return config().enabled(name)
end

local function is_list_of_strings(v)
  if type(v) ~= "table" or not vim.islist(v) then
    return false
  end
  for _, s in ipairs(v) do
    if type(s) ~= "string" then
      return false
    end
  end
  return true
end

local function modes_of(m)
  local list = type(m) == "table" and vim.deepcopy(m) or { m }
  table.sort(list)
  return list
end

--- Contract validation of a module spec. Returns a list of human-readable errors (empty = valid).
---@param spec any
---@param name string
---@return string[]
function M.validate_spec(spec, name)
  local errs = {}
  local function err(fmt, ...)
    errs[#errs + 1] = ("%s: " .. fmt):format(name, ...)
  end
  if type(spec) ~= "table" then
    err("spec must be a table, got %s", type(spec))
    return errs
  end
  if M.RESERVED[name] then
    err("'%s' is a reserved name", name)
  end
  if not name:match("^[%l][%l%d_]*$") then
    err("module names must match ^[a-z][a-z0-9_]*$")
  end
  for k in pairs(spec) do
    if not SPEC_FIELDS[k] then
      err("unknown spec field '%s'", tostring(k))
    end
  end
  if spec.name ~= name then
    err("spec.name must be '%s', got %s", name, vim.inspect(spec.name))
  end
  if type(spec.description) ~= "string" or spec.description == "" then
    err("spec.description must be a non-empty string")
  end
  if type(spec.defaults) ~= "table" then
    err("spec.defaults must be a table")
  elseif type(spec.defaults.enabled) ~= "boolean" then
    err("spec.defaults.enabled must be a boolean")
  end
  if type(spec.setup) ~= "function" then
    err("spec.setup must be a function")
  end
  for _, f in ipairs({ "schema", "health", "teardown" }) do
    if spec[f] ~= nil and type(spec[f]) ~= "function" then
      err("spec.%s must be a function", f)
    end
  end
  for _, f in ipairs({ "api", "highlights", "manifest" }) do
    if spec[f] ~= nil and type(spec[f]) ~= "table" then
      err("spec.%s must be a table", f)
    end
  end
  if spec.services ~= nil then
    if not is_list_of_strings(spec.services) then
      err("spec.services must be a list of strings")
    else
      for _, s in ipairs(spec.services) do
        if not has_service(s) then
          err("unknown service '%s'", s)
        end
      end
    end
  end
  if spec.open_keys ~= nil and not is_list_of_strings(spec.open_keys) then
    err("spec.open_keys must be a list of strings")
  end
  for hl in pairs(type(spec.highlights) == "table" and spec.highlights or {}) do
    if type(hl) ~= "string" or not hl:match("^Slop%u") then
      err("highlight group '%s' must be named Slop<Module><Thing>", tostring(hl))
    end
  end
  if spec.commands ~= nil then
    if type(spec.commands) ~= "table" then
      err("spec.commands must be a table")
    else
      for sub, c in pairs(spec.commands) do
        if type(sub) ~= "string" or sub:find("%s") then
          err("command name %s is invalid", vim.inspect(sub))
        elseif type(c) ~= "table" or type(c.impl) ~= "function" then
          err("command '%s' needs an impl function", sub)
        elseif c.complete ~= nil and type(c.complete) ~= "function" then
          err("command '%s': complete must be a function", sub)
        end
      end
    end
  end
  local km = spec.keymaps
  if km ~= nil then
    if type(km) == "function" and type(spec.defaults) == "table" then
      local ok, res = pcall(km, vim.deepcopy(spec.defaults))
      if not ok then
        err("keymaps(cfg) failed with defaults: %s", tostring(res))
        km = nil
      else
        km = res
      end
    end
    if km ~= nil and type(km) ~= "table" then
      err("spec.keymaps must be a table or fun(cfg): table")
    elseif km then
      local util = require("slop.core.util")
      for kname, k in pairs(km) do
        if type(kname) ~= "string" or kname == "" then
          err("keymap name must be a non-empty string")
        elseif type(k) ~= "table" then
          err("keymap '%s' must be a table", tostring(kname))
        else
          if type(k.desc) ~= "string" or k.desc == "" then
            err("keymap '%s' needs a desc", kname)
          end
          if type(k.rhs) ~= "function" and type(k.rhs) ~= "string" then
            err("keymap '%s' needs an rhs function|string", kname)
          end
          if type(k.mode) ~= "string" and not is_list_of_strings(k.mode) then
            err("keymap '%s' needs mode string|string[]", kname)
          end
          local lhs = type(spec.defaults) == "table" and util.tbl_get(spec.defaults.keymaps or {}, kname)
          if lhs == nil then
            lhs = k.lhs
          end
          if lhs ~= nil and lhs ~= false and type(lhs) ~= "string" then
            err("default lhs of keymap '%s' must be string|false", kname)
          end
          if type(lhs) == "string" and vim.keycode(lhs) == vim.keycode("<Tab>") then
            err("keymap '%s' must not default to <Tab>", kname)
          end
        end
      end
    end
  end
  -- Built-in modules: manifest consistency.
  local entry = require("slop.manifest")[name]
  if entry and type(spec.defaults) == "table" then
    if (entry.default_enabled ~= false) ~= (spec.defaults.enabled ~= false) then
      err("manifest default_enabled does not match spec.defaults.enabled")
    end
    local util = require("slop.core.util")
    for action, mk in pairs(entry.keys or {}) do
      local k = type(km) == "table" and km[action] or nil
      if type(k) ~= "table" then
        err("manifest key '%s' has no spec.keymaps entry", action)
      else
        local lhs = util.tbl_get(spec.defaults.keymaps or {}, action)
        if lhs ~= mk.lhs then
          err(
            "manifest key '%s' lhs %s ~= defaults.keymaps.%s %s",
            action,
            vim.inspect(mk.lhs),
            action,
            vim.inspect(lhs)
          )
        end
        local valid_mode = type(k.mode) == "string" or is_list_of_strings(k.mode)
        if valid_mode and not vim.deep_equal(modes_of(mk.mode), modes_of(k.mode)) then
          err("manifest key '%s' mode differs from spec.keymaps", action)
        end
        if k.buffer or k.ft or k.fallthrough then
          err("manifest key '%s' must be a global keymap in spec.keymaps", action)
        end
      end
    end
  end
  return errs
end

--- Contract validation of a service spec.
---@param spec any
---@param name string
---@return string[]
function M.validate_service(spec, name)
  local errs = {}
  if type(spec) ~= "table" then
    return { name .. ": service must return a table" }
  end
  if spec.name ~= name then
    errs[#errs + 1] = ("%s: spec.name must be '%s'"):format(name, name)
  end
  if type(spec.description) ~= "string" then
    errs[#errs + 1] = name .. ": spec.description must be a string"
  end
  if spec.defaults ~= nil and type(spec.defaults) ~= "table" then
    errs[#errs + 1] = name .. ": spec.defaults must be a table"
  end
  for _, f in ipairs({ "schema", "setup", "health" }) do
    if spec[f] ~= nil and type(spec[f]) ~= "function" then
      errs[#errs + 1] = ("%s: spec.%s must be a function"):format(name, f)
    end
  end
  return errs
end

--- The module's spec (required + contract-validated, NOT set up). nil + error when missing/invalid.
---@param name string
---@return slop.ModuleSpec?, string? err
function M.spec(name)
  if specs[name] ~= nil then
    return specs[name] or nil, spec_errors[name]
  end
  local spec = config().user_modules()[name]
  local path = spec == nil and "slop.modules." .. name or nil
  local function invalid(err)
    -- Lua can cache both a failed require and a successfully returned but malformed spec.
    -- Keep our diagnostic until an explicit retry, without pinning the bad file in package.loaded.
    if path then
      package.loaded[path] = nil
    end
    specs[name], spec_errors[name] = false, err
    return nil, err
  end
  if path then
    local ok, res = pcall(require, path)
    if not ok then
      return invalid(tostring(res))
    end
    spec = res
  end
  local errs = M.validate_spec(spec, name)
  if #errs > 0 then
    return invalid("invalid module spec:\n  " .. table.concat(errs, "\n  "))
  end
  specs[name] = spec
  return spec
end

--- The service's spec (required + validated, NOT set up).
---@param name string
---@return slop.ServiceSpec?, string? err
function M.service_spec(name)
  if services[name] then
    return services[name].spec
  end
  local ok, spec = pcall(require, "slop.services." .. name)
  if not ok then
    return nil, tostring(spec)
  end
  local errs = M.validate_service(spec, name)
  if #errs > 0 then
    return nil, table.concat(errs, "; ")
  end
  services[name] = { spec = spec, ready = false }
  return spec
end

--- Get a service, running its setup(cfg) once. Errors are raised.
---@param name string
---@return table service
function M.service(name)
  local spec, err = M.service_spec(name)
  if not spec then
    error(("slop: service '%s' unavailable: %s"):format(name, err), 2)
  end
  local s = services[name]
  if not s.ready then
    s.ready = true -- a service may refer to itself during setup
    if spec.setup then
      local ok, why = pcall(function()
        spec.setup(config().get(name))
      end)
      if not ok then
        s.ready = false
        error(why, 0)
      end
    end
  end
  return spec
end

--- Whether setup is still in effect, including a disabled module without teardown.
--- Use status() for availability.
---@param name string
---@return boolean
function M.is_loaded(name)
  return state[name] ~= nil and state[name].status == "loaded"
end

--- "loaded" | "loading" | "failed" | "disabled" | "available" | "missing"
---@param name string
---@return string status, string? err
function M.status(name)
  if M.kind(name) ~= "module" then
    return "missing"
  end
  -- Read the switch before the cached API, even when setup could not be undone.
  local enabled, err = M.is_enabled(name)
  if err then
    return "failed", err
  end
  if not enabled then
    return "disabled"
  end
  local st = state[name]
  if st then
    return st.status, st.error
  end
  return "available"
end

--- Skip actions whose lhs plugin/slop.lua manages (manifest keys).
---@param name string
---@return table<string, boolean>
local function manifest_keys(name)
  local skip = {}
  for action in pairs(M.entry(name).keys or {}) do
    skip[action] = true
  end
  return skip
end

--- Load a module once: validate spec + config, set up services, apply keymaps/highlights, call setup(cfg).
--- Returns its api table (spec.api or {}), or nil + error. Disabled modules return nil, "disabled".
---@param name string
---@param opts? {silent?: boolean, report?: boolean, trigger?: boolean}  silent: don't notify when disabled;
---  report: say so again when it failed earlier (explicit user actions: :Slop, keys); trigger: loaded by a
---  lazy-load autocmd (SlopModuleLoaded fires after it, see below)
---@return table? api, string? err
function M.load(name, opts)
  opts = opts or {}
  local status = M.status(name)
  if status == "missing" then
    return nil, "unknown module"
  end
  if status == "disabled" then
    if not opts.silent then
      log().notify(("slop: module '%s' is disabled"):format(name), vim.log.levels.WARN)
    end
    return nil, "disabled"
  end
  local st = state[name]
  if st then
    if st.status == "failed" then
      if opts.report then
        -- the user asked for this module again: a silent no-op would look like a broken key
        local reason = spec_errors[name] or (st.error or "?"):match("^[^\n]*")
        log().notify(
          ("slop: module '%s' is unavailable (failed to load: %s)"):format(name, reason),
          vim.log.levels.ERROR
        )
      end
      return nil, st.error
    end
    return st.api
  end
  local function fail(err)
    state[name] = { status = "failed", error = err }
    log().notify(("slop: module '%s' failed to load: %s"):format(name, err), vim.log.levels.ERROR)
    return nil, err
  end
  local spec, err = M.spec(name)
  if not spec then
    return fail(err or "spec not found")
  end
  local cfg = config().get(name)
  local cerrs = config().errors(name)
  if #cerrs > 0 then
    return fail("invalid config:\n  " .. table.concat(cerrs, "\n  "))
  end
  state[name] = { status = "loading", api = spec.api or {} }
  for _, svc in ipairs(spec.services or {}) do
    local ok, serr = pcall(M.service, svc)
    if not ok then
      return fail(tostring(serr))
    end
  end
  if spec.highlights then
    -- unprotected, a bad group would leave the module "loading" forever (load() returning its api as if ready)
    local ok, herr = pcall(require("slop.core.util").hl, spec.highlights)
    if not ok then
      return fail("highlights: " .. tostring(herr))
    end
  end
  --- Undo what a failed setup may have left running (its autocmds, timers, providers). Keymaps stay: they
  --- are guarded (keymaps.lua) and report the failure, or load the module once it can.
  ---@param teardown boolean
  local function cleanup(teardown)
    require("slop.core.keymaps").suspend(name)
    if teardown and spec.teardown then
      pcall(spec.teardown)
    end
    pcall(api.nvim_del_augroup_by_name, "slop." .. name)
  end
  local ok, kerr = pcall(require("slop.core.keymaps").apply, name, spec, cfg, { skip_lhs = manifest_keys(name) })
  if not ok then
    cleanup(false)
    return fail("keymaps: " .. tostring(kerr))
  end
  local sok, serr = xpcall(spec.setup, debug.traceback, cfg)
  if not sok then
    cleanup(true)
    return fail(tostring(serr))
  end
  local loaded = { status = "loaded", api = spec.api or {} }
  state[name] = loaded
  local events = require("slop.core.events")
  if opts.trigger then
    -- An error in a user handler would become an exception of the triggering command: in BufReadPre an
    -- `:edit` run from Lua (pickers, vim.cmd) then skips reading the file. Fire it after that event.
    vim.schedule(function()
      if state[name] == loaded and M.is_enabled(name) then
        events.emit(nil, "ModuleLoaded", { name = name })
      end
    end)
  else
    events.emit(nil, "ModuleLoaded", { name = name })
  end
  -- A ModuleLoaded handler can itself disable the module.
  if state[name] ~= loaded or not M.is_enabled(name) then
    return nil, "disabled"
  end
  return loaded.api
end

--- Load every enabled module whose manifest entry `provides` the capability (e.g. "secrets").
---@param cap string
function M.load_capability(cap)
  for _, name in ipairs(M.names()) do
    local e = M.entry(name)
    if e.provides and vim.tbl_contains(e.provides, cap) and not state[name] and M.is_enabled(name) then
      M.load(name, { silent = true })
    end
  end
end

--- Keys that press `<Plug>(slop-<name>-<action>)` again with the count, register and pending operator of
--- the current key press (consumed by the stub that ran first).
---@param name string
---@param action string
---@return string
local function press_again(name, action)
  local keys = vim.keycode(require("slop.core.keymaps").plug(name, action))
  local mode = vim.fn.mode(1)
  if not mode:match("^[nvV\22]") then
    return keys -- insert, cmdline, terminal, select: no count/register prefix
  end
  local prefix = ""
  if vim.v.register ~= "" and vim.v.register ~= '"' then
    prefix = '"' .. vim.v.register
  end
  if vim.v.count > 0 then
    prefix = prefix .. vim.v.count
  end
  if mode:match("^no") then
    prefix = prefix .. vim.v.operator
  end
  return prefix .. keys
end

--- Handler behind `<Plug>(slop-<module>-<action>)`: the stubs created at startup, and module keymaps whose
--- module is not (or no longer) loaded and enabled. Loads the module on first use.
---@param name string
---@param action string
---@param opts? {expr?: boolean}  called from an expr mapping (textlock: setup() cannot run now)
---@return any
function M.run_keymap(name, action, opts)
  local expr = opts and opts.expr
  local nothing = expr and "" or nil
  if M.status(name) == "disabled" then
    -- also covers a module disabled at runtime that is still loaded (no teardown)
    log().notify(("slop: module '%s' is disabled"):format(name), vim.log.levels.WARN)
    return nothing
  end
  if expr and not M.is_loaded(name) then
    -- under textlock setup() could not open a window or edit a buffer: load outside of it, then press again
    local keys = press_again(name, action)
    vim.schedule(function()
      if M.load(name, { report = true }) then
        api.nvim_feedkeys(keys, "mi", false)
      end
    end)
    return ""
  end
  if not M.load(name, { report = true }) then
    return nothing
  end
  local spec = M.spec(name)
  local km = spec and spec.keymaps
  if type(km) == "function" then
    km = km(config().get(name))
  end
  local k = km and km[action]
  if not k then
    log().notify(("slop: %s has no keymap '%s'"):format(name, action), vim.log.levels.ERROR)
    return nothing
  end
  local rhs = k.rhs
  if expr then
    if type(rhs) == "string" then
      return k.expr and api.nvim_eval(rhs) or rhs
    end
    return rhs()
  end
  if type(rhs) == "string" or k.expr then
    -- loading defined the real <Plug>: press it again, so this first press works like the later ones
    -- (before the keys typed after it, noremap, with count/register/operator)
    api.nvim_feedkeys(press_again(name, action), "mi", false)
    return
  end
  return rhs()
end

--- Was `ev` fired for its buffer, i.e. is its <amatch> derived from the buffer (file name, 'filetype',
--- 'syntax')? LspProgress (pattern = kind), Progress (= source), OptionSet, ... are not.
---@param ev {event: string, buf?: integer, match?: string}
---@return boolean
local function buffer_event(ev)
  if ev.event == "User" or not (ev.buf and api.nvim_buf_is_valid(ev.buf)) then
    return false
  end
  if ev.event == "FileType" then
    return ev.match == vim.bo[ev.buf].filetype
  elseif ev.event == "Syntax" then
    return ev.match == vim.bo[ev.buf].syntax
  end
  return ev.match == nil or ev.match == api.nvim_buf_get_name(ev.buf)
end

--- Run `fn` inside a Vim `:try`. An error of an autocmd callback run by nvim_exec_autocmds() is no Lua error of that
--- call (pcall() never sees it): inside another command, e.g. the BufReadPre of an `:edit` run from Lua (pickers,
--- vim.cmd), it fails that command and the file is not read. The `:try` catches it here instead.
---@param fn fun()
---@return string? err
local function vim_try(fn)
  local reg = require("slop.core.registry") -- the table the `:lua` lines below reach
  local saved = reg._trying
  local job = { fn = fn } ---@type {fn: fun(), err?: string}
  reg._trying = job
  local ok, err = pcall(
    api.nvim_exec2,
    table.concat({
      "try",
      "lua require('slop.core.registry')._try(true)",
      "catch",
      "lua require('slop.core.registry')._try(false, vim.v.exception)",
      "endtry",
    }, "\n"),
    {}
  )
  reg._trying = saved
  return job.err or (not ok and tostring(err) or nil)
end

--- vim_try() helper, called from its `:try` block.
---@private
function M._try(run, exception)
  local job = M._trying
  if not job then
    return
  end
  if run then
    job.fn()
  else
    job.err = exception
  end
end

--- After an event-triggered load, re-fire the event for the module's own augroup ("slop.<name>"),
--- because autocmds created while an event runs do not see that event.
---@param name string
---@param ev {event: string, buf?: integer, match?: string, data?: any}
function M.replay(name, ev)
  local grp = "slop." .. name
  local ok, acs = pcall(api.nvim_get_autocmds, { group = grp, event = ev.event })
  if not ok or #acs == 0 then
    return
  end
  local o = { group = grp, modeline = false, data = ev.data }
  if buffer_event(ev) then
    o.buffer = ev.buf
  else
    -- with `buffer` the match would become the buffer's file name and pattern handlers would miss the event
    o.pattern = ev.match
  end
  -- runs inside the triggering event: a failing handler must not fail it, and what the handlers report is shown
  -- after it (see log.deferred())
  log().deferred(function()
    local err = vim_try(function()
      api.nvim_exec_autocmds(ev.event, o)
    end)
    if err then
      log().notify(
        ("slop: module '%s': its %s handler failed: %s"):format(name, ev.event, (err:gsub("^Vim%(%a*%):", ""))),
        vim.log.levels.ERROR
      )
    end
  end)
end

--- Enable at runtime (config override) and load.
---@param name string
---@return table? api, string? err
function M.enable(name)
  if M.entry(name).ai and not config().ai_enabled() then
    log().notify("slop: AI is disabled in your slop configuration", vim.log.levels.WARN)
    return nil, "disabled"
  end
  -- Retry a broken spec even when only completion or health has inspected it. ConfigChanged
  -- subscribers must see the corrected module, so clear the failure before changing the switch.
  if specs[name] == false then
    specs[name], spec_errors[name] = nil, nil
  end
  if state[name] and state[name].status == "failed" then
    state[name] = nil
  end
  config().set_enabled(name, true)
  if M.is_loaded(name) then
    local spec = M.spec(name)
    if spec then
      local keys = require("slop.core.keymaps")
      local apply = state[name].kept and keys.apply or keys.refresh
      apply(name, spec, config().get(name), { skip_lhs = manifest_keys(name) })
    end
    state[name].kept = nil
    return state[name].api
  end
  return M.load(name)
end

--- Unload a module that was disabled: remove its global keymaps, call spec.teardown() when present (then the
--- module can be set up again later), otherwise warn that a restart is needed to fully unload it.
---@param name string
---@param forget? boolean  the implementation was removed or replaced
local function unload(name, forget)
  require("slop.core.keymaps").remove(name, forget)
  if M.is_loaded(name) then
    local spec = M.spec(name)
    if spec and spec.teardown then
      local ok, err = pcall(spec.teardown)
      if not ok then
        log().notify(("slop: %s teardown failed: %s"):format(name, err), vim.log.levels.ERROR)
      end
      state[name] = nil
    elseif not state[name].kept then
      state[name].kept = true -- (said once: a later setup() that leaves it disabled does not repeat it)
      log().notify(("slop: %s has no teardown; restart Neovim to fully unload it"):format(name), vim.log.levels.WARN)
    end
  end
  if forget then
    state[name], specs[name] = nil, nil
  end
  require("slop.core.events").emit(nil, "ModuleDisabled", { name = name })
end

--- Disable at runtime. Calls spec.teardown() when present (then the module can be set up again later);
--- otherwise removes its global keymaps and warns that a restart is needed to fully unload it.
---@param name string
function M.disable(name)
  config().set_enabled(name, false)
  unload(name)
end

--- Called by config.setup(): unload the loaded modules it disabled, forget failed loads and cached specs of
--- user modules.
---@param changed? table<string, boolean>  user module registrations that changed during setup()
function M.on_config_changed(changed)
  changed = changed or {}
  -- A failed setup or an earlier disable can also have left lazy mappings.
  local keys = package.loaded["slop.core.keymaps"]
  for name in pairs(changed) do
    if keys and not M.is_loaded(name) then
      keys.remove(name, true)
    end
  end
  for name, st in pairs(state) do
    if st.status == "failed" then
      state[name] = nil
    end
  end
  -- `<module> = false` in a later setup(): like :Slop modules disable (its autocmds would go on otherwise)
  local off = {}
  for name, st in pairs(state) do
    if st.status == "loaded" and (changed[name] or (not st.kept and not M.is_enabled(name))) then
      off[#off + 1] = name
    end
  end
  table.sort(off)
  for _, name in ipairs(off) do
    unload(name, changed[name])
  end
  -- keys changed by this setup(): move the loaded modules' mappings now (an invalid config keeps the old ones)
  for name, st in pairs(state) do
    if st.status == "loaded" and M.is_enabled(name) and specs[name] then
      pcall(function()
        local cfg = config().get(name)
        if #config().errors(name) == 0 then
          local keys = require("slop.core.keymaps")
          -- Disable removed the keys even if the mapping options are unchanged.
          local apply = st.kept and keys.apply or keys.refresh
          apply(name, specs[name], cfg, { skip_lhs = manifest_keys(name) })
          st.kept = nil
        end
      end)
    end
  end
  for name in pairs(specs) do
    if not M.is_loaded(name) then
      specs[name] = nil
      spec_errors[name] = nil
    end
  end
  discovered = nil
end

--- Test helper: forget everything.
function M._reset()
  state, specs, spec_errors, services, discovered = {}, {}, {}, {}, nil
end

return M
