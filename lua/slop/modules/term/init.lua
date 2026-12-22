--- term: toggled float/split terminals and named sessions at the project root, send selection.
--- OWNER: term. Behaviour lives in modules/term/actions.lua (required lazily); the primitive in core/term.lua.
local function actions()
  -- Also guard a reference to the API retained across :Slop modules disable.
  local loaded, err = require("slop.core.registry").load("term", { silent = true })
  if not loaded then
    error("slop: module 'term' is unavailable (" .. tostring(err) .. ")", 2)
  end
  return require("slop.modules.term.actions")
end

local LAYOUTS = { "float", "split", "vsplit" }

local function is_size(v)
  return type(v) == "function" or (type(v) == "number" and v > 0)
end

local api = {}

--- Select or start a named session in this project, or pick a running one.
---@param name? string
---@return slop.Term|slop.picker.Handle|nil
function api.use(name)
  return actions().use(name)
end

--- Running sessions in this project.
---@return {name: string, term: slop.Term, selected: boolean}[]
function api.list()
  return actions().list()
end

--- Toggle the terminal; `layout` forces float|split|vsplit (moves it when visible elsewhere).
---@param layout? slop.term.Layout
---@return slop.Term?
function api.toggle(layout)
  return actions().toggle(layout)
end

--- Show and focus the terminal.
---@param layout? slop.term.Layout
---@return slop.Term?
function api.show(layout)
  return actions().show(layout)
end

function api.hide()
  actions().hide()
end

--- Send text or lines (paste multiline or tabbed input, <CR> appended) and reveal the terminal.
---@param data string|string[]
---@param opts? slop.term.SendOpts
---@return boolean
function api.send(data, opts)
  return actions().send(data, opts)
end

--- Send the current/last visual selection.
---@return boolean
function api.send_selection()
  return actions().send_selection()
end

--- Run a command line in the terminal (`%`, `#`, `<cword>`... expanded like |:!|).
---@param cmd string
---@return boolean
function api.exec(cmd)
  return actions().exec(cmd)
end

--- Kill the terminal (job stopped, buffer wiped).
function api.kill()
  actions().kill()
end

--- The module's terminal object (core.term slop.Term), if alive.
---@return slop.Term?
function api.term()
  return actions().current()
end

local function complete_layout(lead, args)
  if #args > 1 then
    return {}
  end
  return require("slop.core.util").complete_prefix(LAYOUTS, lead)
end

--- The text after `:Slop term <sub>` exactly as typed: re-joined fargs would collapse runs of blanks (even inside
--- quotes) and eat backslashes, which shell command lines need.
---@param args string[]
---@param cmd? vim.api.keyset.create_user_command.command_args
---@return string
local function typed(args, cmd)
  local raw = cmd and type(cmd.args) == "string" and cmd.args:match("^%s*%S+%s+%S+%s+(.*)$")
  return raw or table.concat(args, " ")
end

---@type slop.ModuleSpec
return {
  name = "term",
  description = "Named project terminals in floats or splits, send selection",
  defaults = {
    enabled = true,
    layout = "float", -- "float" | "split" | "vsplit"
    float = {
      width = function()
        return vim.o.columns - 20
      end,
      height = function()
        return vim.o.lines - 10
      end,
      min_width = 20,
      min_height = 5,
      title = true, -- true = session name (shell name for default), string, or false
      title_pos = "center",
      border = false, -- false = config ui.border ("rounded")
      winblend = 0,
    },
    split = { size = 0.3 }, -- rows: (0,1] fraction of the editor, > 1 cells, or fun(columns, lines)
    vsplit = { size = 0.4 }, -- columns
    shell = vim.o.shell, -- string ("zsh -l" ok), string[] or fun(): string|string[]
    cwd = "root", -- "root" (core.project) | "cwd" | path | fun(): string
    start_insert = true,
    persist_mode = true,
    hide_on_leave = true, -- floats only
    close_on_exit = true, -- true | "success" | false
    keymaps = {
      toggle = "<leader>\\",
      send = "<leader>\\", -- visual mode
      normal_mode = "<esc><esc>", -- terminal mode, buffer-local
      split = "<leader>|-",
      vsplit = "<leader>||",
    },
  },
  schema = function(cfg, check)
    check("layout", cfg.layout, function(v)
      return vim.tbl_contains(LAYOUTS, v)
    end, false, "'float'|'split'|'vsplit'")
    check("float", cfg.float, "table")
    local f = cfg.float or {}
    check("float.width", f.width, is_size, false, "positive number or function")
    check("float.height", f.height, is_size, false, "positive number or function")
    check("float.min_width", f.min_width, "number")
    check("float.min_height", f.min_height, "number")
    check("float.title", f.title, { "boolean", "string" })
    check("float.title_pos", f.title_pos, function(v)
      return v == "left" or v == "center" or v == "right"
    end, false, "'left'|'center'|'right'")
    check("float.border", f.border, function(v)
      return v == false or type(v) == "string" or type(v) == "table"
    end, false, "false (= ui.border), border name or list")
    check("float.winblend", f.winblend, "number")
    check("split", cfg.split, "table")
    check("split.size", (cfg.split or {}).size, is_size, false, "positive number or function")
    check("vsplit", cfg.vsplit, "table")
    check("vsplit.size", (cfg.vsplit or {}).size, is_size, false, "positive number or function")
    check("shell", cfg.shell, { "string", "table", "function" })
    check("cwd", cfg.cwd, { "string", "function" })
    check("start_insert", cfg.start_insert, "boolean")
    check("persist_mode", cfg.persist_mode, "boolean")
    check("hide_on_leave", cfg.hide_on_leave, "boolean")
    check("close_on_exit", cfg.close_on_exit, function(v)
      return type(v) == "boolean" or v == "success"
    end, false, "boolean or 'success'")
  end,
  setup = function()
    require("slop.modules.term.actions").setup()
  end,
  teardown = function()
    require("slop.modules.term.actions").teardown()
  end,
  commands = {
    use = {
      desc = "use [name]: select or start a project terminal, or pick a running session",
      impl = function(args)
        if #args > 1 then
          require("slop.core.log").scope("term").notify("usage: :Slop term use [name]", vim.log.levels.WARN)
          return
        end
        api.use(args[1])
      end,
      complete = function(lead, args)
        if #args > 1 then
          return {}
        end
        local names = { "default" }
        for _, item in ipairs(require("slop.modules.term.actions").list()) do
          if item.name ~= "default" then
            names[#names + 1] = item.name
          end
        end
        return require("slop.core.util").complete_prefix(names, lead)
      end,
    },
    toggle = {
      desc = "toggle [float|split|vsplit]",
      default = true,
      impl = function(args)
        api.toggle(args[1])
      end,
      complete = complete_layout,
    },
    send = {
      desc = "[range] send [text]: lines of the range, the text, or the current line",
      impl = function(args, cmd)
        if cmd and cmd.range and cmd.range > 0 then
          actions().send_lines(cmd.line1, cmd.line2)
        elseif #args > 0 then
          api.send(typed(args, cmd))
        else
          local row = vim.api.nvim_win_get_cursor(0)[1]
          actions().send_lines(row, row)
        end
      end,
    },
    exec = {
      desc = "exec {cmd...}: run a command line in the terminal",
      impl = function(args, cmd)
        api.exec(typed(args, cmd))
      end,
      complete = function(lead)
        return vim.fn.getcompletion(lead, "shellcmd")
      end,
    },
    kill = {
      desc = "kill the selected terminal job",
      impl = function(args)
        if #args > 0 then
          local log = require("slop.core.log").scope("term")
          log.notify("usage: :Slop term kill (selected session)", vim.log.levels.WARN)
          return
        end
        api.kill()
      end,
    },
  },
  keymaps = {
    toggle = {
      mode = "n",
      desc = "toggle terminal",
      rhs = function()
        api.toggle()
      end,
    },
    send = {
      mode = "x",
      desc = "send selection to terminal",
      rhs = function()
        api.send_selection()
      end,
    },
    split = {
      mode = "n",
      desc = "terminal in a split",
      rhs = function()
        api.toggle("split")
      end,
    },
    vsplit = {
      mode = "n",
      desc = "terminal in a vsplit",
      rhs = function()
        api.toggle("vsplit")
      end,
    },
    normal_mode = { mode = "t", buffer = true, desc = "terminal normal mode", rhs = "<C-\\><C-n>" },
  },
  highlights = {
    SlopTermNormal = { link = "Normal" },
    SlopTermBorder = { link = "SlopBorder" },
    SlopTermTitle = { link = "SlopTitle" },
  },
  health = function()
    local cfg = require("slop.config").get("term")
    local ok, cmd = pcall(function()
      return require("slop.modules.term.actions").shell_cmd(cfg.shell)
    end)
    if not ok or not cmd[1] then
      vim.health.error("term.shell could not be resolved: " .. tostring(cmd))
    elseif vim.fn.executable(cmd[1]) == 1 then
      vim.health.ok(("shell: %s"):format(table.concat(cmd, " ")))
    else
      vim.health.error(("shell %q is not executable"):format(cmd[1]))
    end
    local border = require("slop.core.ui.float").border(cfg.float.border or nil)
    vim.health.info(("layout: %s, border: %s"):format(cfg.layout, vim.inspect(border)))
    local core = package.loaded["slop.core.term"]
    local list = core and core.list({ hidden = true }) or {}
    if #list == 0 then
      vim.health.info("no terminals running")
    end
    for _, t in ipairs(list) do
      vim.health.info(
        ("terminal %d %s (%s) cwd=%s %s"):format(
          t.id,
          t.name,
          t.owner,
          t.cwd,
          t:is_running() and "running" or ("exited " .. tostring(t.exit_code))
        )
      )
    end
  end,
  api = api,
}
