--- Keep the execution context visible alongside the editable :! line.
local api = vim.api
local M = {}
local group
local hint
local pending
local restore

-- :stopinsert is pending until the end of the current mapping. Opening a floating input
-- before then defeats its :startinsert; 'showmode' can also erase a refusal. Run a fixed
-- continuation ahead of typeahead, keeping project text and answers out of the key stream.
function M.in_normal_mode(fn)
  if api.nvim_get_mode().mode == "n" then
    return fn()
  end
  pending = fn
  local keys = [[<C-\><C-n><Cmd>lua require("slop.modules.command.review").resume()<CR>]]
  api.nvim_feedkeys(vim.keycode(keys), "ni", false)
end

function M.resume()
  local fn = pending
  pending = nil
  if fn then
    fn()
  end
end

local expansions = {
  { "!", "previous shell command" },
  { "%", "current file" },
  { "#", "alternate file, buffer or arguments" },
}

-- Never evaluate project text to preview it. Ex recognizes these even in shell quotes;
-- a backslash immediately before the character suppresses the expansion.
local function details(root, command)
  local cwd = vim.fn.getcwd()
  local lines = { "cwd: " .. (cwd ~= "" and vim.fn.strtrans(cwd) or "(unavailable)") }
  if cwd ~= root then
    lines[#lines + 1] = "Different project root: " .. vim.fn.strtrans(root)
  end
  local raw = command:gsub("\\[!%%#]", "")
  for _, item in ipairs(expansions) do
    if raw:find(item[1], 1, true) then
      lines[#lines + 1] = "Ex expands " .. item[1] .. " to " .. item[2]
    end
  end
  return lines
end

function M.close()
  pending = nil
  if group then
    pcall(api.nvim_del_augroup_by_id, group)
    group = nil
  end
  if hint then
    hint:close()
    hint = nil
  end
  if restore then
    local reset = restore
    restore = nil
    reset()
  end
end

-- At cmdheight=0 the first row of a wrapped :! can disappear. Reserve a row
-- while reviewing, even when it is an edit that will make the command wrap.
local function reserve_row()
  if vim.o.cmdheight ~= 0 then
    return
  end
  -- ui2 and external command-line UIs already own their layout. Resizing
  -- the native command line underneath them can scroll the source window.
  local ui2 = package.loaded["vim._core.ui2"] or package.loaded["vim._extui"]
  if type(ui2) == "table" and ui2.cmd and ui2.cfg and ui2.cfg.enable ~= false then
    return
  end
  for _, ui in ipairs(api.nvim_list_uis()) do
    if ui.ext_cmdline then
      return
    end
  end
  local win, buf, view = api.nvim_get_current_win(), api.nvim_get_current_buf(), vim.fn.winsaveview()
  local opts = api.nvim_get_option_info2("cmdheight", {}).scope == "tab" and { tab = api.nvim_get_current_tabpage() }
    or {}
  api.nvim_set_option_value("cmdheight", 1, opts)
  restore = function()
    if opts.tab and not api.nvim_tabpage_is_valid(opts.tab) then
      return
    end
    if api.nvim_get_option_value("cmdheight", opts) ~= 1 then
      return
    end
    api.nvim_set_option_value("cmdheight", 0, opts)
    -- The resize settles after CmdlineLeave. Don't undo a subsequent jump or edit.
    vim.schedule(function()
      if api.nvim_get_current_win() == win and api.nvim_get_current_buf() == buf and vim.o.cmdheight == 0 then
        local cursor = api.nvim_win_get_cursor(win)
        if cursor[1] == view.lnum and cursor[2] == view.col then
          vim.fn.winrestview(view)
        end
      end
    end)
  end
end

local function show(lines)
  local width = 24
  for _, line in ipairs(lines) do
    width = math.max(width, vim.fn.strdisplaywidth(line))
  end
  local height = #lines
  hint = require("slop.core.ui.float").open({
    title = #lines > 1 and "Review :! · warning" or "Review :!",
    row = 0,
    width = width,
    height = function()
      return height
    end,
    enter = false,
    focusable = false,
    noautocmd = true,
    wo = { wrap = true, winfixbuf = true },
  })
  api.nvim_buf_set_lines(hint.buf, 0, -1, false, lines)
  vim.bo[hint.buf].modifiable = false
  -- The float's VimResized handler adjusts its width first, changing how many rows wrap.
  local function fit()
    if hint and hint:is_valid() then
      local rows = api.nvim_win_text_height(hint.win, {}).all
      if rows ~= height then
        height = rows
        hint:update()
      end
    end
  end
  fit()
  api.nvim_create_autocmd("VimResized", { group = group, callback = fit })
end

function M.open(command, root)
  M.close()
  group = require("slop.core.util").augroup("command", true)
  api.nvim_create_autocmd("CmdlineEnter", {
    group = group,
    pattern = ":",
    once = true,
    callback = function()
      api.nvim_create_autocmd("CmdlineLeave", { group = group, pattern = ":", once = true, callback = M.close })
      reserve_row()
      -- A resumed picker or an argument prompt can have a different window-local cwd.
      show(details(root, command))
      -- Neovim can redraw just the command line until the next Normal-mode key. Draw the
      -- hint first so a long command can still wrap onto as many rows as it needs.
      vim.cmd.redraw()
      vim.fn.setcmdline("!" .. command)
    end,
  })
  -- Only feed the keys to open the prompt. Even a tab or <CR> in the command stays literal.
  api.nvim_feedkeys(vim.keycode("<C-\\><C-n>:"), "ni", false)
end

return M
