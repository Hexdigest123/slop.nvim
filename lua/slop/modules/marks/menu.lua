--- marks quick menu: an editable float with one path per line (reorder / delete / add by editing lines).
--- The list is saved when the menu closes (close keys, leaving the window, toggling, VimLeavePre). OWNER: marks.
local M = {}

local api = vim.api
local store = require("slop.modules.marks.store")

---@class slop.marks.MenuSession
---@field list slop.marks.List
---@field handle slop.float.Handle
---@field buf integer
---@field lines string[]        last known buffer content (the buffer may be gone when we save)
---@field initial string[]      stored paths when the menu opened
---@field done boolean

local sess = nil ---@type slop.marks.MenuSession?

local function cfg()
  return require("slop.config").get("marks")
end

local function ns()
  return require("slop.core.util").ns("marks")
end

--- Disambiguate literal names from home-relative paths and blank lines.
---@param path string
---@return string
local function shown(path)
  return (path:sub(1, 1) == "~" or path:match("^%s+$")) and ("./" .. path) or path
end

local function resolve(list, p)
  if p == "~" or p:sub(1, 2) == "~/" then
    p = (vim.uv.os_homedir() or "~") .. p:sub(2)
  end
  return store.rel(list, p)
end

--- Stored path of a menu line: nil for a blank line and for what cannot be a mark (store.valid()).
---@param list slop.marks.List
---@param line string
---@return string?
local function line_path(list, line)
  local p = vim.trim(line)
  if p == "" or not store.valid(line) then
    return nil
  end
  -- Prefer an exact file or existing mark (even a missing one) over incidental padding.
  if p ~= line then
    local exact = resolve(list, line)
    if store.index(list, exact) or vim.uv.fs_stat(store.abs(list, exact)) then
      return exact
    end
  end
  return resolve(list, p)
end

--- Parse menu lines into stored paths (blank lines skipped, duplicates dropped).
---@param list slop.marks.List
---@param lines string[]
---@return string[] paths, table<integer, integer> index_of_line
function M.parse(list, lines)
  local paths, idx, seen = {}, {}, {}
  for n, line in ipairs(lines) do
    local rel = line_path(list, line)
    if rel and not seen[rel] then
      seen[rel] = true
      paths[#paths + 1] = rel
      idx[n] = #paths
    end
  end
  return paths, idx
end

--- Label shown at the right of entry `i`: its index and select key.
---@param i integer
---@return string
local function label(i)
  local key = cfg().keymaps["select_" .. i]
  return type(key) == "string" and key ~= "" and ("%d  %s"):format(i, key) or tostring(i)
end

---@param s slop.marks.MenuSession
local function render(s)
  if not api.nvim_buf_is_valid(s.buf) then
    return
  end
  s.lines = api.nvim_buf_get_lines(s.buf, 0, -1, false)
  local n = ns()
  api.nvim_buf_clear_namespace(s.buf, n, 0, -1)
  local paths, idx = M.parse(s.list, s.lines)
  for lnum, i in pairs(idx) do
    local chunks = {}
    if vim.fn.filereadable(store.abs(s.list, paths[i])) == 0 then
      chunks[#chunks + 1] = { "missing ", "SlopMarksMissing" }
    end
    chunks[#chunks + 1] = { label(i), "SlopMarksIndex" }
    api.nvim_buf_set_extmark(s.buf, n, lnum - 1, 0, { virt_text = chunks, virt_text_pos = "right_align" })
  end
end

--- Apply the edited lines to the list and write it (only when the paths changed).
---@param s slop.marks.MenuSession
---@return boolean saved, string[]? paths  the order visible when a select key was pressed
local function save(s)
  if s.done then
    return true
  end
  s.done = true
  if api.nvim_buf_is_valid(s.buf) then
    s.lines = api.nvim_buf_get_lines(s.buf, 0, -1, false)
  end
  local paths = M.parse(s.list, s.lines)
  if vim.deep_equal(paths, s.initial) then
    return true, paths
  end
  local list = s.list
  store.sync(list)
  local old, initial = {}, {}
  for _, p in ipairs(s.initial) do
    initial[p] = true
  end
  for _, item in ipairs(list.items) do
    old[item.path] = item
  end
  -- Merge membership against the opening snapshot. Deletions on either side win; entries the menu never
  -- showed are appended in disk order, unless the user gave one a specific place in the edited menu.
  local items, kept = {}, {}
  for _, p in ipairs(paths) do
    if old[p] or not initial[p] then
      items[#items + 1] = old[p] or { path = p, row = 1, col = 0 }
      kept[p] = true
    end
  end
  for _, item in ipairs(list.items) do
    if not initial[item.path] and not kept[item.path] then
      items[#items + 1] = item
      kept[item.path] = true
    end
  end
  list.items = items
  if not store.save(list) then
    return false
  end
  require("slop.modules.marks.actions").changed(list, "menu")
  return true, paths
end

---@return boolean
function M.is_open()
  return sess ~= nil and not sess.done and sess.handle:is_valid()
end

--- The menu has an unnamed buffer. Resolving its project afresh would use the cwd.
---@return slop.marks.List?
function M.focused_list()
  if M.is_open() and api.nvim_get_current_buf() == sess.buf then
    return sess.list
  end
end

--- Close the menu (saving it).
---@return boolean saved, string[]? paths
function M.close()
  local s = sess
  if not s then
    return true
  end
  sess = nil
  local ok, paths = save(s)
  s.handle:close()
  return ok, paths
end

--- The key hints of the bottom border, as many as fit into `width` cells (open and close first).
---@param width integer
---@return string
local function footer(width)
  local km = cfg().keymaps
  local parts = {} ---@type {text: string, rank: integer, on?: boolean}[]  in display order
  for _, k in ipairs({
    { "menu_open", "open", 1 },
    { "menu_vsplit", "vsplit", 3 },
    { "menu_split", "split", 4 },
    { "menu_tab", "tab", 5 },
  }) do
    if type(km[k[1]]) == "string" then
      parts[#parts + 1] = { text = km[k[1]] .. " " .. k[2], rank = k[3] }
    end
  end
  local close = cfg().menu.close_keys[1]
  if close then
    parts[#parts + 1] = { text = close .. " close", rank = 2 }
  end
  local function text()
    local on = {}
    for _, part in ipairs(parts) do
      if part.on then
        on[#on + 1] = part.text
      end
    end
    return table.concat(on, "  ")
  end
  local by_rank = vim.list_extend({}, parts)
  table.sort(by_rank, function(a, b)
    return a.rank < b.rank
  end)
  for _, part in ipairs(by_rank) do
    part.on = true
    -- (the float puts a blank on either side)
    if vim.fn.strdisplaywidth(text()) + 2 > width then
      part.on = false
    end
  end
  return text()
end

--- Open the menu for the current project's list.
function M.open()
  if M.is_open() then
    ---@cast sess slop.marks.MenuSession
    sess.handle:focus()
    return
  end
  local list = store.current()
  if list.read_error then
    require("slop.core.log").notify("cannot read marks: " .. list.read_error, vim.log.levels.ERROR, { scope = "marks" })
    return
  end
  local cur = vim.fs.normalize(api.nvim_buf_get_name(0), { expand_env = false })
  local initial, lines, cursor = {}, {}, 1
  for i, item in ipairs(list.items) do
    initial[i] = item.path
    lines[i] = shown(item.path)
    if vim.bo.buftype == "" and store.abs(list, item.path) == cur then
      cursor = i
    end
  end
  local mcfg = cfg().menu
  local s ---@type slop.marks.MenuSession
  local width = 40
  for _, line in ipairs(lines) do
    width = math.max(width, vim.fn.strdisplaywidth(line) + 16)
  end
  -- (room for every key hint of the footer, which is cut off otherwise)
  width = math.max(width, vim.fn.strdisplaywidth(footer(math.huge)) + 2)
  local float = require("slop.core.ui.float")
  ---@type slop.float.Opts
  local opts = {
    width = mcfg.width,
    min_width = math.min(width, vim.o.columns - 4),
    height = mcfg.height or math.min(math.max(#initial + 1, 5), math.floor(vim.o.lines * 0.6)),
    title = ("marks: %s [%s]"):format(vim.fn.fnamemodify(list.root, ":t"), list.name),
    close_keys = mcfg.close_keys,
    close_on_leave = true,
    wo = { cursorline = true },
    bo = { filetype = "slopmarks" },
    on_close = function()
      if sess == s then
        sess = nil
      end
      save(s)
    end,
  }
  opts.footer = footer(float.config(opts).width)
  local handle = float.open(opts)
  local buf = handle.buf
  -- `done` until the buffer is filled: a menu that could not be filled must never be saved (as an empty list)
  s = { list = list, handle = handle, buf = buf, lines = lines, initial = initial, done = true }
  sess = s
  local ok, err = pcall(function()
    -- the fill must not be undoable: one `u` too many would empty the menu and save an empty list
    local undolevels = vim.bo[buf].undolevels
    vim.bo[buf].undolevels = -1
    api.nvim_buf_set_lines(buf, 0, -1, false, lines)
    vim.bo[buf].undolevels = undolevels
    vim.bo[buf].modified = false
  end)
  if not ok then
    sess = nil
    handle:close()
    local msg = tostring(err):gsub("^[^\n]-:%d+: ", "")
    require("slop.core.log").notify("cannot show the menu: " .. msg, vim.log.levels.ERROR, { scope = "marks" })
    return
  end
  s.done = false
  pcall(api.nvim_win_set_cursor, handle.win, { cursor, 0 })
  render(s)
  local group = require("slop.core.util").augroup("marks")
  api.nvim_create_autocmd({ "TextChanged", "TextChangedI" }, {
    group = group,
    buffer = buf,
    desc = "slop: marks menu labels",
    callback = function()
      render(s)
    end,
  })
  api.nvim_create_autocmd("BufWipeout", {
    group = group,
    buffer = buf,
    desc = "slop: save marks menu",
    callback = function()
      if sess == s then
        sess = nil
      end
      save(s)
    end,
  })
  require("slop.core.keymaps").apply_buf("marks", buf)
end

function M.toggle()
  if M.is_open() then
    M.close()
  else
    M.open()
  end
end

--- Open the entry under the cursor (closing and saving the menu first).
---@param cmd? slop.marks.OpenCmd
function M.open_entry(cmd)
  local s = sess
  if not s or api.nvim_get_current_buf() ~= s.buf then
    return
  end
  local lnum = api.nvim_win_get_cursor(0)[1]
  -- the path of the line itself: also on the second of two equal lines (only the first one counts as an entry)
  local line = api.nvim_buf_get_lines(s.buf, lnum - 1, lnum, false)[1]
  local path = line and line_path(s.list, line)
  if M.close() and path then
    -- by path, not index: another instance may have changed the stored order while the menu was open
    require("slop.modules.marks.actions").select_path(s.list, path, { cmd = cmd })
  end
end

return M
