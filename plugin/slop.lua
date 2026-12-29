-- slop.nvim bootstrap. Sourced eagerly at startup by every plugin manager.
-- Rule: require nothing but `slop.manifest` here. Everything else is required inside callbacks.
if vim.g.loaded_slop then
  return
end
vim.g.loaded_slop = true

if vim.fn.has("nvim-0.12") == 0 then
  vim.notify_once("slop: slop.nvim requires Neovim >= 0.12", vim.log.levels.ERROR)
  return
end

local api = vim.api
local manifest = require("slop.manifest")
local group = api.nvim_create_augroup("slop.bootstrap", { clear = true })

-- Neovim has no *.rest mapping; treat it as http so `ft` triggers fire.
vim.filetype.add({ extension = { rest = "http" } })

-- 1. Core highlight groups. default = true so colorschemes and users win.
--    Modules declare their own groups (Slop<Module><Thing>) in spec.highlights.
local core_hl = {
  SlopNormal = { link = "NormalFloat" },
  SlopBorder = { link = "FloatBorder" },
  SlopTitle = { link = "FloatTitle" },
  SlopFooter = { link = "FloatFooter" },
  SlopGhost = { link = "Comment" },
  SlopDim = { link = "DiagnosticUnnecessary" },
  SlopSpinner = { link = "DiagnosticInfo" },
  SlopDiffAdd = { link = "DiffAdd" },
  SlopDiffDelete = { link = "DiffDelete" },
  SlopDiffChange = { link = "DiffChange" },
  SlopDiffText = { link = "DiffText" },
  SlopMatch = { link = "Special" },
  SlopSelected = { link = "CursorLine" },
  SlopRedacted = { link = "Comment" },
}

local function set_hl()
  for name, val in pairs(core_hl) do
    val.default = true
    api.nvim_set_hl(0, name, val)
  end
  local util = package.loaded["slop.core.util"]
  if util then
    util.reapply_hl()
  end
end
set_hl()
api.nvim_create_autocmd("ColorScheme", { group = group, callback = set_hl, desc = "slop: re-apply highlight links" })

-- 2. The :Slop command.
local function slop(cmd)
  require("slop.core.commands").run(cmd)
end
local slop_opts = {
  nargs = "*",
  range = true,
  bang = true,
  desc = "slop.nvim: :Slop <module> <subcommand> [args]",
  complete = function(arg_lead, cmdline, cursor_pos)
    return require("slop.core.commands").complete(arg_lead, cmdline, cursor_pos)
  end,
}
api.nvim_create_user_command("Slop", slop, slop_opts)

-- vim.g.slop: a table or a function returning one.
local function vim_g()
  local g = vim.g.slop
  if type(g) == "function" then
    local ok, res = pcall(g)
    g = ok and res or nil
  end
  return type(g) == "table" and g or {}
end

-- Raw user options (vim.g.slop < setup()) without loading slop.config unless setup() already did.
local function user_opts()
  local config = package.loaded["slop.config"]
  local g = not config and vim_g() or {}
  if type(g.ai) == "table" and g.ai.profile then
    config = require("slop.config") -- (a profile changes the options of the modules)
  end
  return config and config.raw() or g
end

-- User module specs (`modules` of vim.g.slop and setup()), the same way.
local function user_modules()
  local config = package.loaded["slop.config"]
  if config then
    return config.user_modules()
  end
  local out = {}
  local mods = vim_g().modules
  for name, spec in pairs(type(mods) == "table" and mods or {}) do
    if type(name) == "string" and type(spec) == "table" then
      out[name] = spec
    end
  end
  return out
end

---@return table<string, slop.ManifestEntry>
local function entries()
  local all = {}
  for name, entry in pairs(manifest) do
    all[name] = entry
  end
  for name, spec in pairs(user_modules()) do
    if not all[name] then
      all[name] = type(spec.manifest) == "table" and spec.manifest or { cmd = true }
    end
  end
  return all
end

local function ai_enabled(opts)
  local ai = opts.ai
  return ai == nil or (type(ai) == "table" and (ai.enabled == nil or ai.enabled == true))
end

local function is_enabled(name, entry, opts)
  if entry.ai and not ai_enabled(opts) then
    return false
  end
  local o = opts[name]
  if o == false then
    return false
  elseif type(o) == "table" and o.enabled ~= nil then
    return o.enabled == true
  end
  local spec = not manifest[name] and user_modules()[name]
  if spec and type(spec.defaults) == "table" and spec.defaults.enabled ~= nil then
    return spec.defaults.enabled == true
  end
  return entry.default_enabled ~= false
end

local function modes(m)
  return type(m) == "table" and m or { m }
end

local function plug(name, action)
  return ("<Plug>(slop-%s-%s)"):format(name, (action:gsub("[_.]", "-")))
end

-- A local mapping in the current buffer can hide a global mapping from
-- maparg(). Only scan all globals in that case, keeping startup cheap.
local function global_map(lhs, mode)
  local found = vim.fn.maparg(lhs, mode, false, true)
  if found.buffer ~= 1 then
    return found
  end
  local key = vim.keycode(lhs)
  for _, m in ipairs(api.nvim_get_keymap(mode)) do
    if vim.keycode(m.lhs) == key then
      return m
    end
  end
  return {}
end

--- A broken manifest (a user module's `manifest`: unknown event, bad mode, ...) is reported and skipped: it must
--- stop neither the other modules nor this file. Shown after the current command (this may run inside setup()).
local function report(name, err)
  local log = require("slop.core.log")
  log.deferred(function()
    log.notify(
      ("slop: module '%s' has an invalid manifest: %s"):format(name, (tostring(err):gsub("^[^\n]-:%d+: ", ""))),
      vim.log.levels.ERROR
    )
  end)
end

-- 3. <Plug> stubs and lazy triggers. Both are idempotent per module name.
local installed = {} ---@type table<string, slop.ManifestEntry>
local stubs = {} -- user module mappings still waiting for the first load
local triggers = {} ---@type table<string, integer[]>
local open_checks = {} ---@type table<string, fun()>  load for buffers already open, while the triggers are armed

local function install_plugs(name, entry)
  for action, key in pairs(entry.keys or {}) do
    local expr = key.expr == true
    local function run()
      return require("slop.core.registry").run_keymap(name, action, { expr = expr })
    end
    local lhs = plug(name, action)
    for _, mode in ipairs(modes(key.mode)) do
      if manifest[name] or not next(global_map(lhs, mode)) then
        vim.keymap.set(mode, lhs, run, { desc = key.desc, expr = expr, silent = true })
        if not manifest[name] then
          stubs[name] = stubs[name] or {}
          table.insert(stubs[name], { mode = mode, lhs = lhs, run = run })
        end
      end
    end
  end
end

-- Read events whose buffers were opened before slop was sourced late (lazy.nvim `event = "VeryLazy"`, ...):
-- those files never fire them again, so their modules load right away.
local read_events = { BufReadPre = true, BufReadPost = true, BufRead = true, BufNewFile = true }

---@return integer[] buffers showing a file
local function file_buffers()
  local out = {}
  for _, buf in ipairs(api.nvim_list_bufs()) do
    if api.nvim_buf_is_loaded(buf) and vim.bo[buf].buftype == "" and api.nvim_buf_get_name(buf) ~= "" then
      out[#out + 1] = buf
    end
  end
  return out
end

local function install_triggers(name, entry)
  if triggers[name] then
    -- still armed: a setup() may just have enabled the module, the files already open get it now
    if open_checks[name] then -- (not set when a broken manifest stopped the installation)
      open_checks[name]()
    end
    return
  end
  local ids = {}
  triggers[name] = ids
  --- These triggers are still the live ones (not fired or replaced, plugin not re-sourced).
  local function armed()
    local ok, acs = pcall(api.nvim_get_autocmds, { group = group })
    for _, ac in ipairs(ok and triggers[name] == ids and acs or {}) do
      if ac.id == ids[1] then
        return true
      end
    end
    return false
  end
  ---@param ev table
  ---@param more? table[]  further events to replay (buffers open before the triggers existed)
  local function fire(ev, more)
    if not is_enabled(name, entry, user_opts()) then
      return -- keep the trigger: the module may be enabled later
    end
    for _, id in ipairs(ids) do
      pcall(api.nvim_del_autocmd, id)
    end
    if triggers[name] == ids then
      triggers[name] = nil -- install() arms new ones if this load fails or the module is torn down later
    end
    -- Nothing may escape into the triggering autocmd, not even an error message (invalid config, failed
    -- load): in the BufReadPre of an `:edit` run from Lua it becomes an exception and the file is not read.
    -- So errors are caught and every notification is shown right after.
    local log = require("slop.core.log")
    log.deferred(function()
      local ok, err = xpcall(function()
        local registry = require("slop.core.registry")
        if registry.is_loaded(name) then
          return -- loaded meanwhile (:Slop, a key, require()): its own autocmds see this event anyway
        end
        if registry.load(name, { silent = true, trigger = true }) then
          registry.replay(name, ev)
          for _, e in ipairs(more or {}) do
            registry.replay(name, e)
          end
        end
      end, debug.traceback)
      if not ok then
        log.notify(("slop: lazy-loading %s failed: %s"):format(name, err), vim.log.levels.ERROR)
      end
    end)
  end
  local late = false
  for _, e in ipairs(entry.events or {}) do
    local event, pattern = e:match("^(%S+)%s*(.*)$")
    ids[#ids + 1] = api.nvim_create_autocmd(event, {
      group = group,
      pattern = pattern ~= "" and pattern or nil,
      callback = function(ev)
        fire(ev)
      end,
      desc = "slop: lazy-load " .. name,
    })
    late = late or (read_events[event] and pattern == "") or false
  end
  local ft = entry.ft and #entry.ft > 0
  if ft then
    ids[#ids + 1] = api.nvim_create_autocmd("FileType", {
      group = group,
      pattern = entry.ft,
      callback = function(ev)
        fire(ev)
      end,
      desc = "slop: lazy-load " .. name,
    })
  end
  -- Buffers whose events came before the triggers (slop itself was lazy-loaded late) or while the module was
  -- disabled: files already read and buffers that already have the filetype, all of them see the event.
  -- Scheduled: the plugin manager calls setup() right after sourcing.
  open_checks[name] = function()
    if late and vim.v.vim_did_enter == 1 then
      vim.schedule(function()
        local evs = {}
        for _, buf in ipairs(armed() and file_buffers() or {}) do
          evs[#evs + 1] = { event = "BufReadPost", buf = buf, match = api.nvim_buf_get_name(buf) }
        end
        if #evs > 0 then
          fire(table.remove(evs, 1), evs)
        end
      end)
    end
    if ft then
      vim.schedule(function()
        local evs = {}
        for _, buf in ipairs(armed() and api.nvim_list_bufs() or {}) do
          if api.nvim_buf_is_loaded(buf) and vim.tbl_contains(entry.ft, vim.bo[buf].filetype) then
            evs[#evs + 1] = { event = "FileType", buf = buf, match = vim.bo[buf].filetype }
          end
        end
        if #evs > 0 then
          fire(table.remove(evs, 1), evs)
        end
      end)
    end
  end
  open_checks[name]()
end

local function ask(cmd)
  local mod = require("slop.core.registry").load("ask", { report = true })
  if mod then
    mod.ask(cmd.args, cmd)
  end
end

local ask_commands = {}
local function install()
  local opts = user_opts()
  if is_enabled("ask", manifest.ask, opts) then
    if not ask_commands.SlopAsk and vim.fn.exists(":SlopAsk") ~= 2 then
      -- SlopAsk makes the existing :Sl and :Slo abbreviations ambiguous. Preserve only ones we owned.
      for _, alias in ipairs({ "Sl", "Slo" }) do
        if vim.fn.exists(":" .. alias) == 1 then
          api.nvim_create_user_command(alias, slop, slop_opts)
          ask_commands[alias] = slop
        end
      end
      api.nvim_create_user_command("SlopAsk", ask, { nargs = "*", range = true, desc = "slop: ask about the project" })
      ask_commands.SlopAsk = ask
    end
  elseif ask_commands.SlopAsk then
    local commands = api.nvim_get_commands({})
    for name, callback in pairs(ask_commands) do
      if commands[name] and commands[name].callback == callback then
        api.nvim_del_user_command(name)
      end
    end
    ask_commands = {}
  end
  local current = entries()
  for name, entry in pairs(installed) do
    -- A later setup() can replace a user module before its first event.
    if not manifest[name] and not vim.deep_equal(entry, current[name]) then
      for _, id in ipairs(triggers[name] or {}) do
        pcall(api.nvim_del_autocmd, id)
      end
      for _, m in ipairs(stubs[name] or {}) do
        if global_map(m.lhs, m.mode).callback == m.run then
          pcall(vim.keymap.del, m.mode, m.lhs)
        end
      end
      stubs[name] = nil
      installed[name], triggers[name], open_checks[name] = nil, nil, nil
    end
  end
  for name, entry in pairs(current) do
    local ok, err = pcall(function()
      local registry = package.loaded["slop.core.registry"]
      if not (registry and registry.is_loaded(name)) then
        if not installed[name] or not manifest[name] then
          -- User modules are registered by reference. Keep the manifest
          -- we armed even if setup() gets that same table edited in place.
          installed[name] = installed[name] or manifest[name] or vim.deepcopy(entry)
          install_plugs(name, installed[name])
        end
        install_triggers(name, installed[name])
      end
    end)
    if not ok then
      report(name, err)
    end
  end
end
install()

-- 4. Default keymaps: lhs -> <Plug>. Applied after init.lua (so setup()/mapleader are known) and
--    re-applied whenever the config changes (User SlopConfigChanged, fired by setup() and :Slop modules).
local applied = {} ---@type {mode: string, lhs: string, rhs: string}[]  lhs as mapped (<leader> expanded)

---@param name string
---@param entry slop.ManifestEntry
---@param km table  the user's `keymaps` of the module
local function apply_keys(name, entry, km, ai)
  for action, key in pairs(entry.keys) do
    local lhs = km[action]
    if lhs == nil then
      lhs = key.lhs
    end
    if (ai or not key.ai) and type(lhs) == "string" and lhs ~= "" then
      local rhs = plug(name, action)
      for _, mode in ipairs(modes(key.mode)) do
        local current = global_map(lhs, mode)
        if not next(current) and vim.fn.hasmapto(rhs, mode) == 0 then
          vim.keymap.set(mode, lhs, rhs, { remap = true, desc = key.desc })
          local set = global_map(lhs, mode)
          -- Remember the lhs as mapped: "<leader>" expands to the mapleader of now, and after a
          -- mapleader change the next sync must still find this map to move it.
          applied[#applied + 1] = { mode = mode, lhs = set.lhs or lhs, rhs = set.rhs or rhs }
        elseif km[action] and next(current) and current.rhs ~= rhs then
          require("slop.core.keymaps").warn_conflict(mode, lhs, rhs)
        end
      end
    end
  end
end

local function sync_keys()
  for _, m in ipairs(applied) do
    local cur = global_map(m.lhs, m.mode)
    if cur.rhs == m.rhs then
      pcall(vim.keymap.del, m.mode, m.lhs)
    end
  end
  applied = {}
  local opts = user_opts()
  for name, entry in pairs(entries()) do
    if entry.keys and is_enabled(name, entry, opts) then
      local km = type(opts[name]) == "table" and type(opts[name].keymaps) == "table" and opts[name].keymaps or {}
      local ok, err = pcall(apply_keys, name, entry, km, ai_enabled(opts))
      if not ok then
        report(name, err)
      end
    end
  end
end

if vim.v.vim_did_enter == 1 then
  sync_keys()
else
  api.nvim_create_autocmd(
    "VimEnter",
    { group = group, once = true, callback = sync_keys, desc = "slop: default keymaps" }
  )
end

api.nvim_create_autocmd("User", {
  group = group,
  pattern = "SlopConfigChanged",
  callback = function()
    install()
    if vim.v.vim_did_enter == 1 then
      sync_keys()
    end
  end,
  desc = "slop: re-apply triggers and default keymaps",
})
