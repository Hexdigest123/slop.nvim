--- progress: LSP / native / AI progress in a small bottom-right window. Replaces fidget.nvim.
--- OWNER: progress. store.lua = task model + history, sources.lua = autocmds, view.lua = window (all lazy).
local function store()
  return require("slop.modules.progress.store")
end

local function view()
  return require("slop.modules.progress.view")
end

local function sources()
  return require("slop.modules.progress.sources")
end

local CLEAR = { "items", "history", "all" }
local BORDERS = { "", "none", "single", "double", "rounded", "solid", "shadow", "bold" }
local au_config ---@type integer?

local api = {}

--- Current tasks (running and lingering), in display order.
---@return slop.progress.Item[]
function api.items()
  store().prune()
  local items = store().items()
  for _, item in ipairs(items) do
    item.cancel_id = sources().cancel_id(item)
  end
  return items
end

--- Finished tasks, oldest first (ring buffer of `history_size`).
---@return slop.progress.Item[]
function api.history()
  return store().history()
end

--- Clear the window ("items", default), the history ("history") or both ("all").
---@param what? "items"|"history"|"all"
function api.clear(what)
  store().clear(what)
  view().render()
end

--- Show/hide the window; tasks are still tracked while hidden.
---@return boolean visible
function api.toggle()
  local visible = view().toggle()
  sources().sync_echo()
  return visible
end

--- Request cancellation by cancel_id, or open a picker. Keep the original live object for a stale-choice
--- check: a different run may already be using the same key when the picker returns.
---@param id? string|integer
---@return boolean dispatched_or_opened
function api.cancel(id)
  local choices, owners = {}, {}
  for _, item in ipairs(api.items()) do
    if item.cancel_id then
      choices[#choices + 1] = item
      owners[item.cancel_id] = store().get(item.key)
    end
  end
  local function dispatch(target)
    local owner = owners[target]
    if owner and sources().cancel(owner, target) then
      return true
    end
    require("slop.core.log").notify("progress: task unavailable or cancellation refused", vim.log.levels.WARN)
    return false
  end
  if id ~= nil then
    return dispatch(tostring(id))
  end
  if #choices == 0 then
    require("slop.core.log").notify("progress: no cancellable tasks")
    return false
  end
  require("slop.core.ui.picker").pick(choices, {
    prompt = "Cancel progress task",
    format = function(item)
      local text = ("%s  %s  %s"):format(item.cancel_id, item.title, item.message)
      return require("slop.core.ui.spinner").truncate(text, vim.o.columns)
    end,
    on_select = function(item)
      if item then
        dispatch(item.cancel_id)
      end
    end,
  })
  return true
end

--- Open the history in a float.
function api.show_history()
  view().show_history()
end

local function configure(cfg)
  store().configure(cfg)
  view().configure(cfg, sources().sweep)
  sources().configure(cfg)
end

local function is_ms(v)
  return type(v) == "number" and v >= 0
end

local function is_integer(v)
  return type(v) == "number" and v % 1 == 0
end

-- nvim_open_win() repeats shorter lists. A missing corner is valid only beside a missing edge.
local function is_border(v)
  if type(v) ~= "table" then
    return vim.tbl_contains(BORDERS, v)
  end
  if not vim.islist(v) or #v == 0 or 8 % #v ~= 0 then
    return false
  end
  local present = {}
  for i = 1, 8 do
    local char = v[(i - 1) % #v + 1]
    if type(char) == "table" then
      local hl = char[2]
      if not vim.islist(char) or #char > 2 or (hl ~= nil and type(hl) ~= "string" and not is_integer(hl)) then
        return false
      end
      char = char[1]
    end
    if type(char) ~= "string" or char:find("%z") or (char ~= "" and vim.api.nvim_strwidth(char) ~= 1) then
      return false
    end
    present[i] = char ~= ""
  end
  for i = 1, 7, 2 do
    if not present[i] and present[i == 1 and 8 or i - 1] and present[i + 1] then
      return false
    end
  end
  return true
end

---@type slop.ModuleSpec
return {
  name = "progress",
  description = "LSP, native and AI progress in a corner window (fidget replacement)",
  defaults = {
    enabled = true,
    sources = {
      lsp = true, -- LspProgress ($/progress)
      native = true, -- Progress autocmd: nvim_echo({ kind = "progress" }) from slop and other plugins
      ai = { chat = true, fim = false }, -- User SlopAiRequestStarted/Finished, per request kind
    },
    ignore = {}, -- group names to drop: LSP client names, Progress sources, "slop" (AI)
    lsp_mirror_sources = { "vim.lsp" }, -- Progress sources that only mirror LSP progress (dropped while lsp = true)
    dedupe_ms = 500, -- deprecated; accepted for compatibility. Pairing uses only the explicit progress_id.
    linger = 2000, -- ms a finished task stays visible
    history_size = 100,
    max_items = 8, -- per group
    suppress_echo = true, -- hide Neovim's cmdline echo of progress messages ('messagesopt' progress:)
    spinner = false, -- false = config ui.spinner, or a core.ui.spinner style name
    interval = 100, -- ms per spinner frame
    icons = { success = "✓", failed = "✗", cancel = "⊘" },
    window = {
      border = "none",
      winblend = 100,
      zindex = 45,
      max_width = 0.5, -- (0, 1] fraction of the editor, > 1 cells
      x_padding = 1, -- columns from the right edge
      y_padding = 0, -- rows above the statusline
    },
  },
  schema = function(cfg, check)
    check("sources", cfg.sources, "table")
    local s = cfg.sources or {}
    check("sources.lsp", s.lsp, "boolean")
    check("sources.native", s.native, "boolean")
    check("sources.ai", s.ai, "table")
    check("sources.ai.chat", (s.ai or {}).chat, "boolean")
    check("sources.ai.fim", (s.ai or {}).fim, "boolean")
    check("ignore", cfg.ignore, vim.islist, false, "list of strings")
    check("lsp_mirror_sources", cfg.lsp_mirror_sources, vim.islist, false, "list of strings")
    check("dedupe_ms", cfg.dedupe_ms, is_ms, false, "number >= 0")
    check("linger", cfg.linger, is_ms, false, "number >= 0")
    check("history_size", cfg.history_size, is_ms, false, "number >= 0")
    check("max_items", cfg.max_items, function(v)
      return is_integer(v) and v >= 1
    end, false, "integer >= 1")
    check("suppress_echo", cfg.suppress_echo, "boolean")
    check("spinner", cfg.spinner, function(v)
      return v == false or type(v) == "string"
    end, false, "false or a spinner style name")
    check("interval", cfg.interval, function(v)
      return type(v) == "number" and v >= 10
    end, false, "number >= 10")
    check("icons", cfg.icons, "table")
    for _, k in ipairs({ "success", "failed", "cancel" }) do
      check("icons." .. k, (cfg.icons or {})[k], function(v)
        return type(v) == "string" and not v:find("[%z\r\n\t]")
      end, false, "single-line string without tabs or NUL")
    end
    check("window", cfg.window, "table")
    local w = cfg.window or {}
    check(
      "window.border",
      w.border,
      is_border,
      false,
      "a border style (" .. table.concat(BORDERS, "|", 2) .. ") or a list of border chars"
    )
    check("window.winblend", w.winblend, function(v)
      return is_integer(v) and v >= 0 and v <= 100
    end, false, "integer 0-100")
    check("window.zindex", w.zindex, function(v)
      return is_integer(v) and v >= 1
    end, false, "positive integer")
    check("window.max_width", w.max_width, function(v)
      return type(v) == "number" and v > 0
    end, false, "positive number")
    check("window.x_padding", w.x_padding, is_ms, false, "number >= 0")
    check("window.y_padding", w.y_padding, is_ms, false, "number >= 0")
  end,
  setup = function(cfg)
    configure(cfg)
    sources().start(function(now)
      view().request(now)
    end, function()
      view().render()
    end)
    au_config = require("slop.core.events").on(nil, "ConfigChanged", function()
      local config = require("slop.config")
      -- an invalid config is reported by config.get(); applying it would break the window (keep the last one)
      local new = config.get("progress")
      if require("slop.core.registry").is_loaded("progress") and #config.errors("progress") == 0 then
        configure(new)
        view().render()
      end
    end, { desc = "slop: progress reconfigure" })
  end,
  teardown = function()
    if au_config then
      require("slop.core.events").off(au_config)
      au_config = nil
    end
    sources().stop()
    view().stop()
    store().reset()
  end,
  commands = {
    history = {
      desc = "show finished tasks",
      default = true,
      impl = function()
        api.show_history()
      end,
    },
    cancel = {
      desc = "cancel a running task [id]",
      impl = function(args)
        if #args > 1 then
          require("slop.core.log").notify("usage: :Slop progress cancel [id]", vim.log.levels.WARN)
          return
        end
        api.cancel(args[1])
      end,
      complete = function(lead, args)
        if #args > 1 or not require("slop.core.registry").is_loaded("progress") then
          return {}
        end
        local ids = {}
        for _, item in ipairs(api.items()) do
          if item.cancel_id then
            ids[#ids + 1] = item.cancel_id
          end
        end
        return require("slop.core.util").complete_prefix(ids, lead)
      end,
    },
    clear = {
      desc = "clear [items|history|all]",
      impl = function(args)
        local what = args[1] or "items"
        if not vim.tbl_contains(CLEAR, what) then
          require("slop.core.log").notify(
            ("slop: progress: clear expects items|history|all, got %s"):format(what),
            vim.log.levels.WARN
          )
          return
        end
        api.clear(what)
      end,
      complete = function(lead, args)
        if #args > 1 then
          return {}
        end
        return require("slop.core.util").complete_prefix(CLEAR, lead)
      end,
    },
    toggle = {
      desc = "show/hide the progress window",
      impl = function()
        api.toggle()
      end,
    },
  },
  highlights = {
    SlopProgressNormal = { link = "Comment" },
    SlopProgressBorder = { link = "SlopBorder" },
    SlopProgressGroup = { link = "Title" },
    SlopProgressTitle = { link = "Question" },
    SlopProgressMessage = { link = "Comment" },
    SlopProgressPercent = { link = "Number" },
    SlopProgressSpinner = { link = "SlopSpinner" },
    SlopProgressDone = { link = "DiagnosticOk" },
    SlopProgressError = { link = "DiagnosticError" },
    SlopProgressCancel = { link = "DiagnosticWarn" },
  },
  health = function()
    local h = vim.health
    local cfg = require("slop.config").get("progress")
    local s = cfg.sources
    local on = {}
    for _, name in ipairs({ "lsp", "native" }) do
      if s[name] then
        on[#on + 1] = name
      end
    end
    for _, kind in ipairs({ "chat", "fim" }) do
      if s.ai[kind] and require("slop.config").ai_enabled() then
        on[#on + 1] = "ai." .. kind
      end
    end
    h.ok(("sources: %s"):format(#on > 0 and table.concat(on, ", ") or "none"))
    if #cfg.ignore > 0 then
      h.info("ignored groups: " .. table.concat(cfg.ignore, ", "))
    end
    h.info(("'messagesopt' = %q (suppress_echo = %s)"):format(vim.o.messagesopt, tostring(cfg.suppress_echo)))
    if not require("slop.core.registry").is_loaded("progress") then
      h.info("not loaded yet (loads on the first LspProgress / Progress / AI request)")
      return
    end
    local running, total = store().count()
    h.info(
      ("%d task(s), %d running, %d in history; window %s"):format(
        total,
        running,
        #store().history(),
        view().visible() and "shown" or "hidden (:Slop progress toggle)"
      )
    )
  end,
  api = api,
}
