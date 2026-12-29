--- `:Slop <module> <sub> [args]` dispatcher + completion, and the core subcommands.
---
---   :Slop health [module]          :checkhealth slop
---   :Slop log [clear]              open the log (or clear it)
---   :Slop modules [enable|disable <name>]
---   :[range]Slop <module> [sub] [args...]   (module loads on first use)
---@class slop.commands
local M = {}

local util = require("slop.core.util")

local function registry()
  return require("slop.core.registry")
end

local function err(msg)
  require("slop.core.log").notify(msg, vim.log.levels.ERROR)
end

local function echo(lines)
  local chunks = {}
  for i, l in ipairs(lines) do
    chunks[#chunks + 1] = { l .. (i < #lines and "\n" or "") }
  end
  vim.api.nvim_echo(chunks, false, {})
end

---@type table<string, slop.Subcommand>
M.core = {
  health = {
    desc = "run :checkhealth slop",
    impl = function()
      vim.cmd("checkhealth slop")
    end,
  },
  log = {
    desc = "open the slop log (`clear` empties it)",
    impl = function(args)
      local log = require("slop.core.log")
      if args[1] == "clear" then
        log.clear()
        log.notify("log cleared")
      else
        log.open()
      end
    end,
    complete = function(lead, args)
      return #args <= 1 and util.complete_prefix({ "clear" }, lead) or {}
    end,
  },
  modules = {
    desc = "list modules; `enable|disable <name>`",
    impl = function(args)
      local reg = registry()
      local action, name = args[1], args[2]
      if action == "enable" or action == "disable" then
        if not name or reg.kind(name) ~= "module" then
          return err(("slop: unknown module %s"):format(vim.inspect(name)))
        end
        reg[action](name)
        return
      elseif action then
        return err("slop: usage :Slop modules [enable|disable <name>]")
      end
      local lines = { "slop modules:" }
      for _, n in ipairs(reg.names()) do
        local status = reg.status(n)
        lines[#lines + 1] = ("  %-10s %s"):format(n, status)
      end
      echo(lines)
    end,
    complete = function(lead, args)
      if #args <= 1 then
        return util.complete_prefix({ "enable", "disable" }, lead)
      end
      if #args > 2 or (args[1] ~= "enable" and args[1] ~= "disable") then
        return {}
      end
      local reg = registry()
      local want = args[1] == "enable"
      local names = vim.tbl_filter(function(n)
        return reg.is_enabled(n) ~= want and (not reg.entry(n).ai or require("slop.config").ai_enabled())
      end, reg.names())
      return util.complete_prefix(names, lead)
    end,
  },
}

local function usage()
  local names = vim.list_extend(vim.tbl_keys(M.core), registry().names({ enabled = true }))
  table.sort(names)
  err("slop: usage :Slop {" .. table.concat(names, "|") .. "} [subcommand] [args]")
end

---@param cmd vim.api.keyset.create_user_command.command_args
local function dispatch(cmd)
  local name = cmd.fargs[1]
  if not name then
    return usage()
  end
  -- `:Slop commit!` is `:Slop! commit` (the bang typed after the module name, as the help of commit shows it)
  local base = name:match("^(.-)!$")
  if base and base ~= "" and not M.core[name] then
    name = base
    cmd = vim.tbl_extend("force", {}, cmd, { bang = true })
  end
  local rest = vim.list_slice(cmd.fargs, 2)
  local core = M.core[name]
  if core then
    return core.impl(rest, cmd)
  end
  local reg = registry()
  local status = reg.status(name)
  if status == "missing" then
    return err(("slop: unknown module or command %q"):format(name))
  end
  if status == "disabled" then
    if reg.entry(name).ai and not require("slop.config").ai_enabled() then
      return err("slop: AI is disabled in your slop configuration")
    end
    return err(("slop: module '%s' is disabled (enable it with :Slop modules enable %s)"):format(name, name))
  end
  local key = (reg.entry(name).keys or {})[rest[1]]
  if key and key.ai and not require("slop.config").ai_enabled() then
    return err("slop: AI is disabled in your slop configuration")
  end
  if not reg.load(name, { report = true }) then
    return
  end
  local spec = reg.spec(name)
  local cmds = spec and spec.commands or {}
  local subname = rest[1]
  local sub = subname and cmds[subname]
  local args = vim.list_slice(rest, 2)
  if sub and sub.nargs == 0 and #args > 0 then
    -- a subcommand without arguments followed by more words is the start of the default's text
    -- (`:Slop edit cancel the timer` is an instruction, not `cancel`)
    for _, c in pairs(cmds) do
      if c.default then
        sub, args, subname = c, rest, nil
        break
      end
    end
  end
  if not sub then
    for _, c in pairs(cmds) do
      if c.default then
        sub = c
        args = rest
        break
      end
    end
  end
  if not sub then
    local subs = vim.tbl_keys(cmds)
    table.sort(subs)
    if subname then
      return err(("slop: %s has no subcommand %q (have: %s)"):format(name, subname, table.concat(subs, ", ")))
    end
    return err(("slop: usage :Slop %s {%s}"):format(name, table.concat(subs, "|")))
  end
  local ok, e = xpcall(sub.impl, debug.traceback, args, cmd)
  if not ok then
    err(("slop: %s %s failed: %s"):format(name, subname or "", e))
  end
end

--- Entry point of the :Slop user command.
---@param cmd vim.api.keyset.create_user_command.command_args
function M.run(cmd)
  if cmd.smods and cmd.smods.silent then
    return require("slop.core.events")._silent(dispatch, cmd)
  end
  return dispatch(cmd)
end

--- Words of a command line the way Nvim splits <f-args>: blanks separate words unless escaped with a backslash
--- (`my\ file` is one word, kept as typed; `\\` is an escaped backslash). A trailing blank starts an empty word (the
--- one being typed).
---@param s string
---@return string[]
local function words_of(s)
  local out, start, i = {}, 1, 1
  while i <= #s do
    local c = s:sub(i, i)
    if c == "\\" then
      i = i + 2
    elseif c:match("%s") then
      out[#out + 1] = s:sub(start, i - 1)
      i = (s:find("%S", i) or #s + 1)
      start = i
    else
      i = i + 1
    end
  end
  out[#out + 1] = s:sub(start)
  return out
end

--- Completion for :Slop. Handles a range prefix ("'<,'>Slop ..."), bang and abbreviations (":Sl ...").
--- Level 1: core subcommands + enabled modules; level 2: the module's subcommands (spec loaded, no setup) and what
--- its default subcommand completes; level 3+: the subcommand's complete(arg_lead, args_after_sub, cmdline).
---@param arg_lead string
---@param cmdline string
---@param cursor_pos? integer  bytes before the cursor (Nvim passes the whole line); 0/nil: at the end
---@return string[]
function M.complete(arg_lead, cmdline, cursor_pos)
  if type(cursor_pos) == "number" and cursor_pos > 0 and cursor_pos < #cmdline then
    -- completing in the middle of the line: what follows the cursor is not part of it (Nvim's arg_lead for a Lua
    -- completion runs on to the end of the line, but only the word before the cursor is replaced)
    cmdline = cmdline:sub(1, cursor_pos)
    local all = words_of(cmdline)
    arg_lead = all[#all]
  end
  -- the command as typed: user commands may be abbreviated (":Sl", ":Slo")
  local rest = cmdline:match("%f[%a]Sl%a*!?%s+(.*)$") or ""
  local words = words_of(rest)
  if #words <= 1 then
    local names = vim.list_extend(vim.tbl_keys(M.core), registry().names({ enabled = true }))
    return util.complete_prefix(names, arg_lead)
  end
  local first = words[1]
  if not M.core[first] then
    first = first:match("^(.-)!$") or first -- `:Slop commit! ...`
  end
  local core = M.core[first]
  if core then
    return core.complete and core.complete(arg_lead, vim.list_slice(words, 2), cmdline) or {}
  end
  local reg = registry()
  if reg.kind(first) ~= "module" or not reg.is_enabled(first) then
    return {}
  end
  local spec = reg.spec(first)
  local cmds = spec and spec.commands or {}
  if not require("slop.config").ai_enabled() then
    cmds = vim.tbl_extend("force", {}, cmds)
    for action, key in pairs(reg.entry(first).keys or {}) do
      if key.ai then
        cmds[action] = nil
      end
    end
  end
  local function complete(sub, first)
    local ok, res = pcall(sub.complete, arg_lead, vim.list_slice(words, first), cmdline)
    return ok and type(res) == "table" and res or {}
  end
  if #words == 2 then
    local names = vim.tbl_keys(cmds)
    for _, sub in pairs(cmds) do
      if sub.default and sub.complete then
        vim.list_extend(names, complete(sub, 2)) -- (the subcommand itself may be left out)
      end
    end
    return util.uniq(util.complete_prefix(names, arg_lead))
  end
  local sub = cmds[words[2]]
  return sub and sub.complete and complete(sub, 3) or {}
end

return M
