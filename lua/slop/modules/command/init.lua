--- Project shell commands, ready to review on Neovim's :! command line.
local project = require("slop.core.project")
local log = require("slop.core.log").scope("command")
local review = require("slop.modules.command.review")
local util = require("slop.core.util")
local api = {}
local generation = 0
local picker

local function refuse(message)
  log.notify(message, vim.log.levels.WARN)
end

--- A checked-out project can supply links to files outside the project.
---@return string? path, boolean? exists
local function commands_file(root)
  local dir, reason = project.checked_dir({ root = root })
  if not dir then
    return refuse(reason)
  end
  local path = vim.fs.joinpath(dir, "commands.txt")
  local stat, err, code = vim.uv.fs_lstat(path)
  if stat and stat.type ~= "file" then
    return refuse(("expected a regular file at %s, found %s"):format(path, stat.type))
  elseif not stat and code ~= "ENOENT" then
    return refuse(("cannot access %s: %s"):format(path, err))
  end
  return path, stat ~= nil
end

local function cancel()
  generation = generation + 1
  if picker then
    picker.close()
    picker = nil
  end
  review.close()
end

local function edit(path)
  -- :edit on the current buffer would reload the file or fail on an unsaved list.
  for _, win in ipairs(vim.api.nvim_tabpage_list_wins(0)) do
    local buf = vim.api.nvim_win_get_buf(win)
    if
      vim.api.nvim_buf_get_name(buf) == path
      and vim.bo[buf].buftype == ""
      and not vim.wo[win].winfixbuf
      and vim.api.nvim_win_get_config(win).relative == ""
    then
      vim.api.nvim_set_current_win(win)
      return
    end
  end
  local ok, reason = util.focus_file_window()
  if not ok then
    return refuse(reason)
  end
  vim.fn.mkdir(vim.fs.dirname(path), "p")
  local open = vim.bo.modified and vim.cmd.split or vim.cmd.edit
  open({ args = { path }, magic = { file = false, bar = false } })
end

--- Resolve the project before leaving the help, terminal or result window.
function api.edit()
  -- The picker's prompt is an unnamed scratch buffer. Its cwd can belong
  -- to another project, so return to the source before choosing the list.
  cancel()
  local path = commands_file(project.root())
  if path then
    local ok, err = pcall(edit, path)
    if not ok then
      refuse("cannot edit commands.txt: " .. (tostring(err):match("E%d+: .*$") or tostring(err)))
    end
  end
end

-- readfile strips CRLF and represents embedded NULs as newlines. Allow tabs only.
local control = "[%z\1-\8\10-\31\127]"
local placeholder = "{{([%a_][%w_]*)}}"

-- shellescape() supplies its own quotes. Reject placeholders inside simple shell quotes
-- or behind an escape before collecting any answers.
local function arguments(command)
  local names, i = {}, 1
  for first, name, after in command:gmatch("()" .. placeholder .. "()") do
    local quote
    while i < first do
      local c = command:sub(i, i)
      if c == "\\" and quote ~= "'" then
        i = i + 1
      elseif c == quote then
        quote = nil
      elseif not quote and (c == "'" or c == '"' or c == "`") then
        quote = c
      end
      i = i + 1
    end
    if quote or i > first then
      return nil, name
    end
    names[#names + 1] = name
    i = after
  end
  return util.uniq(names)
end

local function select_command(line, root, id)
  if id ~= generation then
    return
  end
  -- Opt in with @ so plain shell commands (including :: and literal braces) keep their meaning.
  local label, command = line:match("^%s*@(%S.-)%s+::%s+(%S.*)$")
  if not command then
    return review.open(line, root)
  end
  local names, invalid = arguments(command)
  if not names then
    return refuse("use {{" .. invalid .. "}} as an unquoted argument in commands.txt")
  end
  local values = {}
  local function ask(i)
    local name = names[i]
    if not name then
      -- One pass: neither % in an answer nor {{braces}} in it are replacement instructions.
      return review.open((command:gsub(placeholder, values)), root)
    end
    vim.ui.input({ prompt = label .. " / " .. name .. ": " }, function(value)
      if value == nil or id ~= generation then
        return
      end
      -- A floating input provider can submit from its Insert-mode mapping too.
      review.in_normal_mode(function()
        if value:find(control) then
          return refuse("argument must be a single line without control characters")
        end
        values[name] = vim.fn.shellescape(value, true) -- also escape Ex expansions in :!
        ask(i + 1)
      end)
    end)
  end
  ask(1)
end

--- Read the saved lists afresh, with the current buffer's project first.
function api.pick()
  -- Return to the source before resolving its project, even if the new list is empty.
  cancel()
  local root = project.root()
  local path, exists = commands_file(root)
  if not path then
    return
  end
  local files = exists and { path } or {}
  local global = project.global_file("commands.txt")
  if global and global ~= path then
    files[#files + 1] = global
  end
  local items, seen = {}, {}
  for _, file in ipairs(files) do
    local ok, lines = pcall(vim.fn.readfile, file)
    if not ok then
      return refuse(("cannot read %s: %s"):format(file, lines))
    end
    for i, line in ipairs(lines) do
      if line:find(control) then
        return refuse(("control character in %s:%d"):format(file, i))
      end
      if not seen[line] and not line:match("^%s*$") and not line:match("^%s*#") then
        seen[line] = true
        items[#items + 1] = line
      end
    end
  end
  if #items == 0 then
    return log.notify("No commands yet. Use :Slop command edit to add one per line.")
  end
  local id = generation
  local title = "Project commands · cwd: " .. vim.fn.strtrans(vim.fn.pathshorten(vim.fn.getcwd()))
  picker = require("slop.core.ui.picker").pick(items, {
    prompt = "Project commands",
    title = vim.fn.strdisplaywidth(title) <= vim.o.columns * 0.8 and title or nil,
    sync_accept = true,
    on_select = function(line)
      if id ~= generation then
        return
      end
      picker = nil
      if line then
        review.in_normal_mode(function()
          select_command(line, root, id)
        end)
      end
    end,
  })
  return picker
end

---@type slop.ModuleSpec
return {
  name = "command",
  description = "Pick a project shell command and prefill :!",
  defaults = { enabled = true, keymaps = { pick = "<leader>!" } },
  setup = function() end,
  teardown = cancel,
  commands = {
    pick = { desc = "pick a shell command", default = true, impl = api.pick },
    edit = { desc = "edit the project's commands.txt", impl = api.edit },
  },
  keymaps = {
    pick = { mode = "n", desc = "pick a shell command", rhs = api.pick },
  },
  api = api,
}
