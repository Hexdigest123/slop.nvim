--- edit: selection -> prompt -> API or ACP -> live in-region progress -> inline diff accept/reject.
---
--- <leader>aa (x: the selection, n: the enclosing treesitter scope) opens the prompt float; the request runs in
--- its own session on a long-lived agent (default "vibe"); the answer comes back as a <slop:replacement> block and
--- is reviewed with core.ui.diff (ga/gr/gA/gR/]h/[h, <C-r> refine). See doc/slop-edit.txt.
--- Heavy code lives in request/prompt/replacement/context/ui/presets.lua and is required lazily.
local api = vim.api

local state = {
  cfg = nil, ---@type table?
  agent = nil, ---@type string?  runtime override (<leader>ag / :Slop edit agent)
  profile = nil, ---@type string?  the entry of ai.profiles it was chosen in: another one has its own routes
}

local function cfg()
  return state.cfg or require("slop.config").get("edit")
end

local function log()
  return require("slop.core.log").scope("edit")
end

local function presets()
  return require("slop.modules.edit.presets").all(cfg().presets)
end

local function backend(agent)
  return require("slop.services.ai.backend").resolve("edit", cfg(), agent or state.agent)
end

--- Agent of a single request. A preset's own agent belongs to the options as written, not to a profile.
---@param preset slop.edit.Preset?
---@param opts slop.edit.StartOpts
---@return string?
local function agent_for(preset, opts)
  local own = preset and preset.agent
  return own and not require("slop.config").profile() and own or opts.agent
end

local function current_agent()
  return backend().label
end

local function agent_names()
  local ok, agents = pcall(function()
    return require("slop.config").get("ai").agents
  end)
  local names = ok and vim.tbl_keys(agents or {}) or {}
  table.sort(names)
  return names
end

local function get_line(buf, row)
  return api.nvim_buf_get_lines(buf, row, row + 1, false)[1] or ""
end

local function source_buf(buf)
  buf = buf and buf ~= 0 and buf or api.nvim_get_current_buf()
  if require("slop.core.util").buf_valid(buf) then
    return buf
  end
  log().notify("edit: the source buffer is no longer loaded", vim.log.levels.WARN)
end

--- Region for the current mode: visual selection (exits visual mode) or the enclosing scope.
---@param buf integer
---@return slop.Range range, boolean linewise
local function region_from_mode(buf)
  local r, linewise = require("slop.core.util").take_visual_region(buf)
  if r then
    return r, linewise
  end
  local row = api.nvim_win_get_cursor(0)[1] - 1
  local lc = api.nvim_buf_line_count(buf)
  local srow, erow
  if cfg().context == "line" then
    srow, erow = row, row
  else
    local ok, scope = pcall(function()
      return require("slop.core.ts").scope(buf, { row, api.nvim_win_get_cursor(0)[2] })
    end)
    if ok and scope and scope.range then
      srow, erow = scope.range[1], scope.range[3]
      if scope.range[4] == 0 and erow > srow then
        erow = erow - 1
      end
    else
      local n = tonumber(cfg().surrounding) or 50
      srow, erow = math.max(0, row - n), math.min(lc - 1, row + n)
    end
  end
  -- The implicit scope can extend well beyond a short commit message. Explicit selections
  -- and a cursor inside the verbose diff are refused by the request instead.
  local limit = require("slop.modules.edit.context").git_limit(buf)
  if limit and row < limit then
    erow = math.min(erow, limit - 1)
  end
  return { srow, 0, erow, #get_line(buf, erow) }, true
end

--- Track `range` while a prompt or picker is open: another request's preview, an LSP edit or a reload may move
--- it before the request starts. Returns a function that drops the mark and yields the current range (nil when the
--- region was deleted).
---@param buf integer
---@param range slop.Range
---@param linewise boolean
---@return fun(): slop.Range?
local function track(buf, range, linewise)
  local ui = require("slop.modules.edit.ui")
  local ok, t = pcall(ui.track, buf, range, linewise, { ns = require("slop.core.util").ns("edit.pending") })
  local taken, r = false, nil
  return function()
    if taken then
      return r
    end
    taken = true
    if not ok then
      return nil
    end
    r = ui.range(t)
    ui.untrack(t)
    return r
  end
end

local function region_gone()
  log().notify("edit: the region was deleted while the prompt was open", vim.log.levels.WARN)
end

---@class slop.edit.StartOpts
---@field buf? integer
---@field range? slop.Range                charwise 0-based range (end exclusive)
---@field lines? {[1]: integer, [2]: integer}  0-based inclusive rows (linewise), e.g. from a :range
---@field linewise? boolean
---@field instruction? string             skip the prompt float
---@field preset? string
---@field agent? string

local api_tbl = {}

--- Start an edit. Without `instruction` (and without an input-less preset) the prompt float opens first.
---@param opts? slop.edit.StartOpts
---@return integer? id                     request id when started synchronously
function api_tbl.start(opts)
  if not require("slop.config").enabled("edit") then
    return
  end
  opts = opts or {}
  local buf = source_buf(opts.buf)
  if not buf then
    return nil
  end
  local range, linewise = opts.range, opts.linewise
  if opts.lines then
    local s, e = opts.lines[1], opts.lines[2]
    range, linewise = { s, 0, e, #get_line(buf, e) }, true
  elseif not range then
    range, linewise = region_from_mode(buf)
  end
  if linewise == nil then
    linewise = range[2] == 0 and range[4] >= #get_line(buf, range[3])
  end
  local all = presets()
  if opts.preset and not all[opts.preset] then
    log().notify(("unknown preset '%s'"):format(opts.preset), vim.log.levels.WARN)
    return nil
  end

  ---@param text string?    the instruction; from the prompt it may start with "#preset"
  ---@param forced string?  the preset the caller named: `text` is taken as it is (a name is never parsed back out
  ---                       of "#name text": "#fix.types" would run `fix`)
  local function go(text, forced)
    if not require("slop.config").enabled("edit") then
      return
    end
    local P = require("slop.modules.edit.presets")
    local pname, rest
    if forced then
      pname, rest = forced, text or ""
    else
      pname, rest = P.parse(text or "", all)
      pname = pname or opts.preset
    end
    local preset = pname and all[pname] or nil
    if pname and not preset then
      log().notify(("unknown preset '%s'"):format(pname), vim.log.levels.WARN)
      return nil
    end
    rest = vim.trim(rest or "")
    if not preset and rest == "" then
      return nil
    end
    if preset and rest == "" and (type(preset.prompt) ~= "string" or preset.prompt == "") then
      log().notify(("preset '%s' has no prompt (set edit.presets.%s.prompt)"):format(pname, pname), vim.log.levels.WARN)
      return nil
    end
    local override = agent_for(preset, opts)
    local route = backend(override)
    if not route.provider then
      log().notify(require("slop.services.ai.backend").missing, vim.log.levels.WARN)
      return nil
    end
    local req = require("slop.modules.edit.request").new({
      buf = buf,
      range = range,
      linewise = linewise,
      instruction = rest,
      preset = preset,
      agent = route.label,
      backend = route,
      resolve = function()
        return backend(override)
      end,
      cfg = cfg(),
    })
    local ok, err = req:start()
    if not ok then
      if req.state ~= "cancelled" then
        log().notify("edit: " .. tostring(err), vim.log.levels.WARN)
      end
      return nil
    end
    return req.id
  end

  local preset = opts.preset and all[opts.preset]
  if opts.instruction or (preset and not preset.input) then
    return go(opts.instruction or "", opts.preset)
  end
  local route = backend(agent_for(preset, opts))
  if not route.provider then
    log().notify(require("slop.services.ai.backend").missing, vim.log.levels.WARN)
    return nil
  end
  local context = require("slop.modules.edit.context")
  local root = context.root(buf)
  local take = track(buf, range, linewise)
  local original = cfg()
  local function unchanged()
    return original == cfg() and vim.deep_equal(route, backend(agent_for(preset, opts)))
  end
  require("slop.core.ui.input").open({
    title = ("slop edit · %s"):format(route.label),
    default = opts.preset and ("#" .. opts.preset .. " ") or nil,
    anchor = { buf = buf, row = range[1], end_row = range[3] },
    history = "edit",
    history_filter = function(text)
      if unchanged() and api.nvim_buf_is_loaded(buf) then
        return require("slop.core.secrets").redact_text(text, buf)
      end
    end,
    footer = "<C-s> submit · <Esc> cancel · #preset · @file",
    complete = function(lead)
      return context.complete(lead, all, root)
    end,
    on_submit = function(text)
      local r = take()
      if not unchanged() then
        return log().notify("Edit configuration changed. Reopen the prompt before sending.", vim.log.levels.WARN)
      end
      if not r then
        return region_gone()
      end
      range = r
      return go(text)
    end,
    on_cancel = function()
      take()
    end,
  })
end

--- Pick a preset and run it on the current region (input presets open the prompt prefilled).
---@param name? string
---@param opts? slop.edit.StartOpts
function api_tbl.preset(name, opts)
  opts = vim.tbl_extend("force", {}, opts or {})
  local buf = source_buf(opts.buf)
  if not buf then
    return nil
  end
  opts.buf = buf
  if not opts.range and not opts.lines then
    opts.range, opts.linewise = region_from_mode(buf)
  end
  if name then
    opts.preset = name
    return api_tbl.start(opts)
  end
  local all = presets()
  local names = vim.tbl_keys(all)
  table.sort(names)
  if opts.lines then
    local s, e = opts.lines[1], opts.lines[2]
    opts.range, opts.linewise, opts.lines = { s, 0, e, #get_line(buf, e) }, true, nil
  end
  local linewise = opts.linewise
  if linewise == nil then
    linewise = opts.range[2] == 0 and opts.range[4] >= #get_line(buf, opts.range[3])
  end
  local take = track(buf, opts.range, linewise)
  local original, agent = cfg(), state.agent
  local function chosen(item)
    local r = take()
    if item then
      if original ~= cfg() or agent ~= state.agent then
        return log().notify("Edit configuration changed. Choose the preset again.", vim.log.levels.WARN)
      end
      if not r then
        return region_gone()
      end
      opts.preset, opts.range, opts.linewise = item, r, linewise
      api_tbl.start(opts)
    end
  end
  local ok = pcall(function()
    require("slop.core.ui.picker").pick(names, {
      prompt = "Edit preset",
      format = function(n)
        return { { ("%-10s"):format(n), "SlopMatch" }, { " " .. (all[n].desc or "") } }
      end,
      on_select = chosen,
    })
  end)
  if not ok then
    vim.ui.select(names, {
      prompt = "Edit preset",
      format_item = function(n)
        return n .. " — " .. (all[n].desc or "")
      end,
    }, chosen)
  end
end

--- Get or set the agent used by new requests (nil -> picker).
---@param name? string
---@return string current
function api_tbl.agent(name)
  if name then
    if not vim.tbl_contains(agent_names(), name) then
      log().notify(("unknown agent '%s' (configure ai.agents.%s)"):format(name, name), vim.log.levels.WARN)
      return current_agent()
    end
    state.agent, state.profile = name, require("slop.config").profile()
    log().notify("edit agent: " .. name, vim.log.levels.INFO)
    return name
  end
  return current_agent()
end

function api_tbl.pick_agent()
  local names = agent_names()
  if #names == 0 then
    log().notify("No named ACP agents. Set ai.agents; see :help slop-edit-agents", vim.log.levels.WARN)
    return
  end
  local function chosen(item)
    if item then
      api_tbl.agent(item)
    end
  end
  local ok = pcall(function()
    require("slop.core.ui.picker").pick(names, {
      prompt = "Edit agent (current: " .. current_agent() .. ")",
      on_select = chosen,
    })
  end)
  if not ok then
    vim.ui.select(names, { prompt = "Edit agent" }, chosen)
  end
end

--- Running/reviewing requests.
---@return {id: integer, buf: integer, agent: string, state: string, instruction: string}[]
function api_tbl.requests()
  local out = {}
  for _, r in ipairs(require("slop.modules.edit.request").list()) do
    out[#out + 1] = { id = r.id, buf = r.buf, agent = r.agent, state = r.state, instruction = r:label() }
  end
  return out
end

--- Pending inline reviews across all buffers, including those started by other modules.
---@return slop.edit.Review[]
function api_tbl.reviews()
  return require("slop.modules.edit.reviews").list()
end

---@param id integer
---@return boolean
function api_tbl.jump_review(id)
  return require("slop.modules.edit.reviews").jump(id)
end

---@return slop.picker.Handle?
function api_tbl.pick_review()
  return require("slop.modules.edit.reviews").pick()
end

--- Cancel a request: id, "all", or (nil) the one under the cursor / the only one / a picker.
---@param target? integer|"all"
---@return boolean
function api_tbl.cancel(target)
  local mod = require("slop.modules.edit.request")
  local running = vim.tbl_filter(function(r)
    return r:is_running()
  end, mod.list())
  if target == "all" then
    for _, r in ipairs(running) do
      r:cancel()
    end
    return #running > 0
  end
  if type(target) == "number" then
    local r = mod.active[target]
    return r ~= nil and r:cancel()
  end
  if #running == 0 then
    log().notify("no running edit", vim.log.levels.INFO)
    return false
  end
  local buf = api.nvim_get_current_buf()
  local pos = api.nvim_win_get_cursor(0)
  local row, col = pos[1] - 1, pos[2]
  local ui = require("slop.modules.edit.ui")
  for _, r in ipairs(running) do
    local rg = r.buf == buf and ui.range(r.track)
    if
      rg
      and row >= rg[1]
      and row <= rg[3]
      and (
        r.linewise
        or (rg[1] == rg[3] and rg[2] == rg[4] and col == rg[2])
        or ((row > rg[1] or col >= rg[2]) and (row < rg[3] or col < rg[4]))
      )
    then
      return r:cancel()
    end
  end
  if #running == 1 then
    return running[1]:cancel()
  end
  local function chosen(item)
    if item then
      item:cancel()
    end
  end
  local function fmt(r)
    local name = api.nvim_buf_is_valid(r.buf) and vim.fn.fnamemodify(api.nvim_buf_get_name(r.buf), ":t") or "[closed]"
    return ("#%d %s:%d %s · %s"):format(r.id, name, (ui.range(r.track) or { 0 })[1] + 1, r.agent, r:label())
  end
  local ok = pcall(function()
    require("slop.core.ui.picker").pick(running, { prompt = "Cancel edit", format = fmt, on_select = chosen })
  end)
  if not ok then
    vim.ui.select(running, { prompt = "Cancel edit", format_item = fmt }, chosen)
  end
  return true
end

--- Effective presets.
---@return table<string, slop.edit.Preset>
function api_tbl.presets()
  return presets()
end

local function cmd_lines(cmd)
  if cmd and cmd.range and cmd.range > 0 then
    return { cmd.line1 - 1, cmd.line2 - 1 }
  end
end

--- `:[range]Slop edit [run] [instruction]`
local function cmd_run(args, cmd)
  local text = table.concat(args or {}, " ")
  api_tbl.start({ lines = cmd_lines(cmd), instruction = text ~= "" and text or nil })
end

---@type slop.ModuleSpec
return {
  name = "edit",
  description = "AI edits of a selection, reviewed as an inline diff",
  services = { "ai" },
  open_keys = { "provider", "api", "acp", "agent", "presets" },
  defaults = {
    enabled = true,
    apply = "diff",
    context = "scope",
    surrounding = 50,
    presets = {},
    rules_files = { ".nvim/rules.md", "AGENTS.md", "CLAUDE.md" },
    permissions = { allow = { "read", "search", "fetch", "think" } },
    keymaps = {
      edit = "<leader>aa",
      preset = "<leader>ap",
      agent = "<leader>ag",
      cancel = "<leader>as",
      diff = {
        accept = "ga",
        reject = "gr",
        accept_all = "gA",
        reject_all = "gR",
        next = "]h",
        prev = "[h",
        refine = "<C-r>",
      },
    },
  },
  schema = function(c, check)
    require("slop.services.ai.backend").schema("edit", c, check)
    check("agent", c.agent, "string", true)
    check("apply", c.apply, function(v)
      return v == "diff" or v == "auto"
    end, false, "'diff'|'auto'")
    check("context", c.context, function(v)
      return v == "scope" or v == "line"
    end, false, "'scope'|'line'")
    check("surrounding", c.surrounding, function(v)
      return type(v) == "number" and v >= 0
    end, false, "number >= 0")
    check("presets", c.presets, "table")
    check("rules_files", c.rules_files, function(v)
      return vim.islist(v) and #vim.tbl_filter(function(name)
        return type(name) ~= "string"
      end, v) == 0
    end, false, "list of file names")
    check("permissions", c.permissions, "table")
    check("permissions.allow", type(c.permissions) == "table" and c.permissions.allow or nil, function(v)
      return vim.islist(v)
    end, false, "list of tool kinds")
    local builtin = require("slop.modules.edit.presets").builtin
    for name, p in pairs(type(c.presets) == "table" and c.presets or {}) do
      -- only overrides of a built-in preset may leave `prompt` out (they keep the built-in prompt)
      check("presets." .. name, p, function(v)
        return v == false
          or (type(v) == "table" and (type(v.prompt) == "string" or (v.prompt == nil and builtin[name] ~= nil)))
      end, false, "false|{prompt, desc?, sink?, diagnostics?, input?, agent?} (prompt required for new presets)")
      if type(p) == "table" and p.sink ~= nil then
        check("presets." .. name .. ".sink", p.sink, function(v)
          return v == "diff" or v == "float" or v == "scratch"
        end, false, "'diff'|'float'|'scratch'")
      end
      if type(p) == "table" then
        for field, t in pairs({ desc = "string", agent = "string", diagnostics = "boolean", input = "boolean" }) do
          check("presets." .. name .. "." .. field, p[field], t, true)
        end
      end
    end
    for k, v in pairs(type(c.keymaps) == "table" and type(c.keymaps.diff) == "table" and c.keymaps.diff or {}) do
      check("keymaps.diff." .. k, v, function(x)
        return x == false or type(x) == "string"
      end, false, "string|false")
    end
  end,
  setup = function(c)
    state.cfg = c
    require("slop.core.events").on(nil, "ConfigChanged", function()
      state.cfg = nil
      local moved = state.profile ~= require("slop.config").profile()
      if state.agent and (moved or not vim.tbl_contains(agent_names(), state.agent)) then
        state.agent, state.profile = nil, nil
      end
    end, { group = require("slop.core.util").augroup("edit") })
  end,
  teardown = function()
    state.agent, state.profile, state.cfg = nil, nil, nil
    pcall(api.nvim_del_augroup_by_name, "slop.edit")
    local requests = package.loaded["slop.modules.edit.request"]
    if requests then
      requests.reset()
    end
  end,
  highlights = {
    SlopEditRegion = { link = "SlopDim" },
    SlopEditStatus = { link = "Comment" },
    SlopEditSpinner = { link = "SlopSpinner" },
    SlopEditError = { link = "DiagnosticError" },
  },
  commands = {
    run = {
      desc = "[range] run [instruction]: edit the selection/scope (prompt float without instruction)",
      default = true,
      impl = cmd_run,
    },
    preset = {
      desc = "[range] preset [name]: run a preset",
      impl = function(args, cmd)
        local lines = cmd_lines(cmd)
        local opts = lines and { lines = lines } or nil
        if not opts then
          local buf = api.nvim_get_current_buf()
          local r, lw = region_from_mode(buf)
          opts = { range = r, linewise = lw }
        end
        api_tbl.preset(args[1] and table.concat(args, " ") or nil, opts)
      end,
      complete = function(lead)
        local ok, names = pcall(function()
          return require("slop.modules.edit.presets").names(require("slop.config").get("edit").presets)
        end)
        return require("slop.core.util").complete_prefix(ok and names or {}, lead)
      end,
    },
    agent = {
      desc = "agent [name]: show or switch the agent",
      impl = function(args)
        if args[1] then
          api_tbl.agent(args[1])
        else
          api_tbl.pick_agent()
        end
      end,
      complete = function(lead)
        return require("slop.core.util").complete_prefix(agent_names(), lead)
      end,
    },
    cancel = {
      desc = "cancel [all|id]: cancel the request under the cursor / pick one / all / that one",
      impl = function(args, cmd)
        if #args > 1 or (args[1] and args[1] ~= "all" and not tonumber(args[1])) then
          -- not a way to say what to cancel: an instruction that starts with the word (`cancel the timer when ...`)
          return cmd_run(vim.list_extend({ "cancel" }, args), cmd)
        end
        api_tbl.cancel(args[1] == "all" and "all" or tonumber(args[1]))
      end,
      complete = function(lead)
        return require("slop.core.util").complete_prefix({ "all" }, lead)
      end,
    },
    reviews = {
      desc = "pick a pending inline review across buffers",
      nargs = 0,
      impl = api_tbl.pick_review,
    },
    list = {
      desc = "list running edits",
      nargs = 0, -- `:Slop edit list all users` is an instruction (core.commands hands it to `run`)
      impl = function()
        local reqs = api_tbl.requests()
        if #reqs == 0 then
          log().notify("no edit requests", vim.log.levels.INFO)
          return
        end
        local lines = {}
        for _, r in ipairs(reqs) do
          lines[#lines + 1] = ("#%d [%s] %s: %s"):format(r.id, r.state, r.agent, r.instruction)
        end
        log().notify(table.concat(lines, "\n"), vim.log.levels.INFO)
      end,
    },
  },
  keymaps = {
    edit = {
      mode = { "n", "x" },
      desc = "AI edit",
      rhs = function()
        api_tbl.start()
      end,
    },
    preset = {
      mode = { "n", "x" },
      desc = "AI edit preset",
      rhs = function()
        api_tbl.preset()
      end,
    },
    agent = {
      mode = "n",
      desc = "select AI agent",
      rhs = function()
        api_tbl.pick_agent()
      end,
    },
    cancel = {
      mode = "n",
      desc = "cancel AI edit",
      rhs = function()
        api_tbl.cancel()
      end,
    },
  },
  health = function()
    local h = vim.health
    local c = require("slop.config").get("edit")
    require("slop.services.ai.backend").health("edit", c, state.agent)
    h.info(
      ("apply = %s, context = %s, presets: %s"):format(
        c.apply,
        c.context,
        table.concat(require("slop.modules.edit.presets").names(c.presets), ", ")
      )
    )
    local acp = package.loaded["slop.services.ai.acp"]
    for _, cl in ipairs(acp and acp.clients() or {}) do
      h.info(("ACP client `%s`: %s%s"):format(cl.agent, cl.state, cl:is_running() and " (running)" or ""))
    end
  end,
  api = api_tbl,
}
