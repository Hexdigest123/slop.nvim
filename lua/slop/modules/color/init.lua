--- Color literals stay editable. Only their foreground and background change.
local api = {}

local function render()
  return require("slop.modules.color.render")
end

function api.is_enabled()
  return render().is_enabled()
end

function api.enable()
  render().set_enabled(true)
end

function api.disable()
  render().set_enabled(false)
end

function api.toggle()
  render().set_enabled(not api.is_enabled())
end

---@type slop.ModuleSpec
return {
  name = "color",
  description = "Highlight color literals with readable black or white text",
  defaults = {
    enabled = true,
    exclude = {},
    max_line_len = 4096,
    keymaps = { toggle = false },
  },
  schema = function(cfg, check)
    check("exclude", cfg.exclude, function(v)
      return type(v) == "table"
        and vim.islist(v)
        and vim.iter(v):all(function(ft)
          return type(ft) == "string"
        end)
    end, false, "list of filetypes")
    check("max_line_len", cfg.max_line_len, function(v)
      return v == false or (type(v) == "number" and v > 0 and v % 1 == 0)
    end, false, "positive integer or false")
  end,
  setup = function(cfg)
    local group = require("slop.core.util").augroup("color")
    render().start(cfg)
    vim.api.nvim_create_autocmd("User", {
      group = group,
      pattern = "SlopConfigChanged",
      desc = "slop: refresh color options",
      callback = function()
        local config = require("slop.config")
        if config.enabled("color") and #config.errors("color") == 0 then
          render().refresh(config.get("color"))
        end
      end,
    })
  end,
  teardown = function()
    render().stop()
    pcall(vim.api.nvim_del_augroup_by_name, "slop.color")
  end,
  commands = {
    toggle = { desc = "toggle color highlights", default = true, impl = api.toggle },
    enable = { desc = "show color highlights", impl = api.enable },
    disable = { desc = "hide color highlights", impl = api.disable },
  },
  keymaps = {
    toggle = { mode = "n", desc = "toggle color highlights", rhs = api.toggle },
  },
  health = function()
    vim.health.info("Color literals use RGB highlights and a 256-color fallback. See :help slop-color.")
  end,
  api = api,
}
