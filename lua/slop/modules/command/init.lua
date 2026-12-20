--- Project shell commands, ready to review on Neovim's :! command line.
local project = require("slop.core.project")
local log = require("slop.core.log").scope("command")
local api = {}

--- A checked-out project can supply links to files outside the project.
---@return string? path, boolean? exists
local function commands_file()
  local path = project.dir("commands.txt")
  local dir = vim.fs.dirname(path)
  local parent = vim.uv.fs_lstat(dir)
  if parent and parent.type ~= "directory" then
    log.warn("expected a directory at %s, found %s", dir, parent.type)
    return
  end
  local stat, err, code = vim.uv.fs_lstat(path)
  if stat and stat.type ~= "file" then
    log.warn("expected a regular file at %s, found %s", path, stat.type)
    return
  elseif not stat and code ~= "ENOENT" then
    log.warn("cannot access %s: %s", path, err)
    return
  end
  return path, stat ~= nil
end

--- Open a normal file buffer. The first :write saves the list.
function api.edit()
  local path = commands_file()
  if path then
    vim.fn.mkdir(vim.fs.dirname(path), "p")
    vim.cmd.edit({ args = { path }, magic = { file = false, bar = false } })
  end
end

local function on_select(command)
  if not command then
    return
  end
  -- Only feed the keys to open the prompt. Project text (even <CR> or a tab) is always literal.
  vim.api.nvim_create_autocmd("CmdlineEnter", {
    group = require("slop.core.util").augroup("command", true),
    pattern = ":",
    once = true,
    callback = function()
      vim.fn.setcmdline("!" .. command)
    end,
  })
  vim.api.nvim_feedkeys(vim.keycode("<C-\\><C-n>:"), "ni", false)
end

--- Read the saved list afresh for the current buffer's project.
function api.pick()
  local path, exists = commands_file()
  if not path then
    return
  end
  local items = {}
  if exists then
    local ok, lines = pcall(vim.fn.readfile, path)
    if not ok then
      return log.warn("cannot read %s: %s", path, lines)
    end
    for i, line in ipairs(lines) do
      -- readfile strips CRLF and represents embedded NULs as newlines. Allow tabs only.
      if line:find("[\1-\8\10-\31\127]") then
        return log.warn("control character in %s:%d; fix it with :Slop command edit", path, i)
      end
      if not line:match("^%s*$") and not line:match("^%s*#") then
        items[#items + 1] = line
      end
    end
  end
  if #items == 0 then
    return log.notify("No commands yet. Use :Slop command edit to add one per line.")
  end
  return require("slop.core.ui.picker").pick(items, { prompt = "Project commands", on_select = on_select })
end

---@type slop.ModuleSpec
return {
  name = "command",
  description = "Pick a project shell command and prefill :!",
  defaults = { enabled = true, keymaps = { pick = "<leader>!" } },
  setup = function() end,
  teardown = function()
    pcall(vim.api.nvim_del_augroup_by_name, "slop.command")
  end,
  commands = {
    pick = { desc = "pick a shell command", default = true, impl = api.pick },
    edit = { desc = "edit the project's commands.txt", impl = api.edit },
  },
  keymaps = {
    pick = { mode = "n", desc = "pick a shell command", rhs = api.pick },
  },
  api = api,
}
