--- Thin wrappers over `User Slop<Module><Event>` autocmds.
---
---   events.emit("term", "Open", { id = 1 })      -- fires User SlopTermOpen with data
---   events.on("term", "Open", function(data, ev) ... end)
---   events.emit(nil, "ModuleLoaded", { name = "term" })  -- core event: User SlopModuleLoaded
---
--- Event names are PascalCase. Module names are converted: "my_mod" -> "MyMod".
--- Core events: SlopConfigChanged, SlopModuleLoaded {name}, SlopModuleDisabled {name}.
---@class slop.events
local M = {}

local group = nil ---@type integer?
local silent = false

local function pascal(s)
  return (s:gsub("[_%-.]+(%w)", string.upper):gsub("^%l", string.upper))
end

--- The autocmd pattern for an event.
---@param module string?  nil/"" for core events
---@param event string
---@return string
function M.pattern(module, event)
  return "Slop" .. ((module and module ~= "") and pascal(module) or "") .. pascal(event)
end

local function report(pattern, err)
  -- An ERROR notification inside an Ex command can itself abort the command.
  local log = require("slop.core.log")
  local reason = tostring(err):match("^[^\n]*"):gsub("^Lua callback: ", "")
  vim.schedule(function()
    -- The default vim.notify also sets v:errmsg. Preserve any error raised since dispatch.
    local saved = vim.v.errmsg
    pcall(log.notify, ("slop: %s handler failed: %s"):format(pattern, reason), vim.log.levels.ERROR)
    vim.v.errmsg = saved
  end)
end

--- Preserve an explicit :silent Slop while dispatching its synchronous User events.
---@private
function M._silent(fn, ...)
  local saved = silent
  silent = true
  local ok, result = pcall(fn, ...)
  silent = saved
  if not ok then
    error(result, 0)
  end
  return result
end

--- Fire `User Slop<Module><Event>`. Safe from fast contexts (scheduled there).
---@param module string?
---@param event string
---@param data? any  passed as `ev.data` (must be serialisable: no functions/userdata)
function M.emit(module, event, data)
  local pattern = M.pattern(module, event)
  local function fire()
    -- An error in a native User autocmd can fail the enclosing :Slop and skip the other listeners.
    -- pcall(nvim_exec_autocmds, ...) misses it. :silent! keeps dispatch going; :unsilent restores
    -- ordinary messages. Keep the payload in Lua and restore the outer dispatch on nested emits.
    local events = require("slop.core.events")
    local previous, saved = events._fire, vim.v.errmsg
    events._fire = function()
      vim.api.nvim_exec_autocmds("User", { pattern = pattern, modeline = false, data = data })
    end
    vim.v.errmsg = ""
    local mods = silent and "silent!" or "silent! unsilent"
    local ok, err = pcall(vim.api.nvim_exec2, mods .. " lua require('slop.core.events')._fire()", {})
    local message = vim.v.errmsg
    events._fire, vim.v.errmsg = previous, saved
    -- Vimscript errors such as E492 reach us only through v:errmsg, including in a successful exec2.
    if not ok or message ~= "" then
      report(pattern, ok and message or err)
    end
  end
  if vim.in_fast_event() then
    vim.schedule(fire)
  else
    fire()
  end
end

---@class slop.events.OnOpts
---@field once? boolean
---@field group? integer|string  default: augroup "slop.events"
---@field desc? string

--- Subscribe to `User Slop<Module><Event>`.
---@param module string?
---@param event string
---@param cb fun(data: any, ev: vim.api.keyset.create_autocmd.callback_args): boolean?  return true to unsubscribe
---@param opts? slop.events.OnOpts
---@return integer autocmd_id
function M.on(module, event, cb, opts)
  opts = opts or {}
  if not opts.group then
    group = group or vim.api.nvim_create_augroup("slop.events", { clear = false })
  end
  return vim.api.nvim_create_autocmd("User", {
    group = opts.group or group,
    pattern = M.pattern(module, event),
    once = opts.once,
    desc = opts.desc or ("slop: " .. M.pattern(module, event)),
    callback = function(ev)
      local ok, result = pcall(cb, ev.data, ev)
      if not ok then
        report(ev.match, result)
        return
      end
      return result
    end,
  })
end

--- Unsubscribe.
---@param id integer
function M.off(id)
  pcall(vim.api.nvim_del_autocmd, id)
end

M.pascal = pascal

return M
