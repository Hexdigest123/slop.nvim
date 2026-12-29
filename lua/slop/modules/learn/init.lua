--- The workbook and the user's lessons load on demand, even with AI off.
local api = {}

local function workbook()
  return require("slop.modules.learn.workbook")
end

function api.open(topic)
  if require("slop.config").enabled("learn") then
    return workbook().open(topic)
  end
end

function api.close()
  local view = package.loaded["slop.modules.learn.workbook"]
  if view then
    view.close()
  end
end

local function complete(lead, args)
  if #args > 1 then
    return {}
  end
  local book = require("slop.modules.learn.book").build()
  return require("slop.core.util").complete_prefix(vim.tbl_keys(book.index), lead)
end

---@type slop.ModuleSpec
return {
  name = "learn",
  description = "Learn Slop with short, hands-on lessons",
  defaults = { enabled = true, save = true, course = "" },
  schema = function(cfg, check)
    check("save", cfg.save, "boolean")
    check("course", cfg.course, "string")
  end,
  setup = function() end,
  teardown = api.close,
  commands = {
    open = {
      default = true,
      desc = "resume or open a lesson",
      complete = complete,
      impl = function(args)
        api.open(#args > 0 and table.concat(args, " ") or nil)
      end,
    },
    list = {
      desc = "pick a lesson",
      nargs = 0,
      impl = function()
        api.open("list")
      end,
    },
    reset = {
      desc = "clear progress and start again",
      nargs = 0,
      impl = function()
        api.open("reset")
      end,
    },
  },
  api = api,
}
