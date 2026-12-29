--- provider: switch every AI module to another setup at once (`ai.profiles`), and see what the requests used.
local api = {}

local function config()
  return require("slop.config")
end

local function backend()
  return require("slop.services.ai.backend")
end

local function notify(msg, level)
  require("slop.core.log").scope("provider").notify(msg, level)
end

--- "default" (the options as written), then the names in ai.profiles.
---@return string[]
function api.list()
  local profiles = config().get("ai").profiles
  local names = {}
  for name in pairs(type(profiles) == "table" and profiles or {}) do
    if type(name) == "string" and name ~= "default" then
      names[#names + 1] = name
    end
  end
  table.sort(names)
  return vim.list_extend({ "default" }, names)
end

--- Name of the profile in use, for a statusline.
---@return string
function api.current()
  return config().profile() or "default"
end

--- Where the requests of a module go with a profile (without `task`: those of modules without their own provider).
---@param name string
---@param task? string
---@return string
local function route(name, task)
  local to = backend().resolve_in(task or "ai", name ~= "default" and name or nil)
  return to and backend().describe(to) or "off"
end

local function can_switch()
  if not config().enabled("provider") then
    return false
  elseif #config().errors("ai") > 0 then
    notify("invalid AI configuration (see :checkhealth slop)", vim.log.levels.WARN)
    return false
  end
  return true
end

--- Send the requests of every AI module where another profile says, until Neovim exits. Running ones go on.
---@param name string  a name in ai.profiles, or "default"
---@return boolean
function api.switch(name)
  if not can_switch() then
    return false
  elseif not vim.tbl_contains(api.list(), name) then
    local have = table.concat(api.list(), ", ")
    notify(("no profile '%s' in ai.profiles (have: %s)"):format(name, have), vim.log.levels.WARN)
    return false
  end
  config().set_profile(name)
  require("slop.core.events").emit("provider", "Changed", { name = name })
  local shared = route(name)
  notify(name .. (shared ~= "undefined" and " · " .. shared or ""))
  return true
end

local picker ---@type slop.picker.Handle?
local previewed ---@type table?
local generation = 0

-- Compare the AI options as written, independent of which profile is active.
local function picker_options()
  local opts = config().with_profile(nil)
  local out = { ai = opts.ai }
  for _, task in ipairs(config().ai_modules) do
    out[task] = opts[task]
  end
  return out
end

local function close_picker()
  generation = generation + 1 -- a selection may already be scheduled
  previewed = nil
  if picker then
    picker.close()
    picker = nil
  end
end

local function close_stale_picker()
  if previewed and not vim.deep_equal(previewed, picker_options()) then
    close_picker()
  end
end

--- Choose a profile. The preview lists where each module goes.
---@return slop.picker.Handle?
function api.pick()
  if not can_switch() then
    return
  end
  local names = api.list()
  if #names == 1 then
    return notify("nothing to switch to: add ai.profiles (see :help slop-ai-profiles)", vim.log.levels.WARN)
  end
  close_picker()
  previewed = picker_options()
  local id, width = generation, 0
  for _, name in ipairs(names) do
    width = math.max(width, #name)
  end
  picker = require("slop.core.ui.picker").pick(names, {
    prompt = "AI provider",
    format = function(name)
      return {
        { name == api.current() and "● " or "  ", "SlopMatch" },
        { name .. (" "):rep(width - #name + 2) },
        { route(name), "Comment" },
      }
    end,
    preview = function(name)
      local lines = {}
      for _, task in ipairs(config().ai_modules) do
        lines[#lines + 1] = ("%-10s %s"):format(task, route(name, task))
      end
      return { lines = lines }
    end,
    on_select = function(name)
      close_stale_picker() -- setup() may have run with User autocmds suppressed
      if id ~= generation then
        return
      end
      if picker then
        picker, previewed = nil, nil -- external pickers can resume after a choice
      end
      if name and name ~= api.current() then
        api.switch(name)
      end
    end,
  })
  return picker
end

--- Tokens and costs per module and model, the largest first.
---@param period? "session"|"today"|"week"|"month"  default "today"
---@return slop.provider.Row[]
function api.usage(period)
  return require("slop.modules.provider.usage").rows(period or "today")
end

local function show_usage(period)
  local usage = require("slop.modules.provider.usage")
  if not config().get("provider").usage then
    return notify("not counting (provider.usage = false)", vim.log.levels.WARN)
  elseif not vim.tbl_contains(usage.periods, period) then
    return notify("usage: :Slop provider usage [" .. table.concat(usage.periods, "|") .. "]", vim.log.levels.WARN)
  end
  require("slop.modules.provider.view").open(period)
end

---@type slop.ModuleSpec
return {
  name = "provider",
  description = "Switch the AI provider of every module and count what the requests use",
  services = { "ai" },
  defaults = {
    enabled = true,
    usage = true, -- keep token counts per module and model (never any text)
    keymaps = { pick = "<leader>am" },
  },
  schema = function(cfg, check)
    check("usage", cfg.usage, "boolean")
  end,
  setup = function()
    local group = require("slop.core.util").augroup("provider")
    local events = require("slop.core.events")
    events.on(nil, "ConfigChanged", close_stale_picker, { group = group, desc = "slop: close a stale provider picker" })
    events.on("ai", "RequestFinished", function(data)
      if config().get("provider").usage then
        require("slop.modules.provider.usage").record(data)
      end
    end, { group = group, desc = "slop: count the tokens of a request" })
    vim.api.nvim_create_autocmd("VimLeavePre", {
      group = group,
      desc = "slop: save the token counts",
      callback = function()
        require("slop.modules.provider.usage").flush()
      end,
    })
  end,
  teardown = function()
    pcall(vim.api.nvim_del_augroup_by_name, "slop.provider")
    close_picker()
    local view = package.loaded["slop.modules.provider.view"]
    if view then
      view.close()
    end
    require("slop.modules.provider.usage").close()
  end,
  commands = {
    switch = {
      default = true,
      desc = "[name]: switch the AI provider of every module",
      impl = function(args)
        if args[1] then
          api.switch(table.concat(args, " "))
        else
          api.pick()
        end
      end,
      complete = function(lead)
        return require("slop.core.util").complete_prefix(api.list(), lead)
      end,
    },
    usage = {
      desc = "[session|today|week|month]: tokens and costs per module and model",
      impl = function(args)
        show_usage(args[1] or "today")
      end,
      complete = function(lead)
        return require("slop.core.util").complete_prefix(require("slop.modules.provider.usage").periods, lead)
      end,
    },
  },
  keymaps = {
    pick = { mode = "n", desc = "switch AI provider", rhs = api.pick },
  },
  highlights = {
    SlopProviderHead = { link = "Comment" },
    SlopProviderTotal = { link = "Title" },
  },
  health = function()
    vim.health.info("Profile: " .. api.current() .. " (" .. table.concat(api.list(), ", ") .. ")")
    local dir = vim.fs.joinpath(vim.fn.stdpath("state"), "slop", "usage")
    vim.health.info(config().get("provider").usage and "Token counts: " .. dir or "Token counts: off")
  end,
  api = api,
}
