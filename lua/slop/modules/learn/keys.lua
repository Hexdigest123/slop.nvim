--- Key drills run in Normal mode. Compare input locally; never replay it or run an Ex line.
local M = {}

-- @module.action follows the user's Slop mapping. An action can still be
-- practised with the default keys when the module or mapping is off.
---@param keys string
---@return string? sequence, boolean? off
function M.resolve(keys)
  local name, action = keys:match("^@([a-z]+)%.([%w_.]+)$")
  if not name then
    return keys, false
  end
  local config = require("slop.config")
  local entry = require("slop.manifest")[name]
  if not entry then
    return nil -- let the course validator report the unknown reference
  end
  local spec = entry.keys and entry.keys[action]
  local get = require("slop.core.util").tbl_get
  local default = spec and spec.lhs or get(config.defaults(name).keymaps, action)
  local opts = config.raw()[name]
  local lhs
  if type(opts) == "table" and type(opts.keymaps) == "table" then
    lhs = opts.keymaps
    for part in action:gmatch("[^.]+") do
      if type(lhs) ~= "table" then
        break -- e.g. edit.keymaps.diff = false disables the entire group
      end
      lhs = lhs[part]
    end
  end
  local off = not config.enabled(name) or (spec and spec.ai and not config.ai_enabled()) or lhs == false or lhs == ""
  local sequence = type(lhs) == "string" and lhs ~= "" and lhs or default
  if type(sequence) == "string" and sequence ~= "" then
    return sequence, off
  end
  return nil, true
end

local names = { cr = "Enter", space = "Space", tab = "Tab", lt = "<", bslash = "\\", bar = "|", esc = "Esc" }

function M.keytrans(raw)
  -- keycode() escapes a K_SPECIAL byte even inside a UTF-8 character.
  return vim.fn.keytrans((raw:gsub("\128\254X", "\128")))
end

function M.label(sequence)
  -- Keep words readable, but don't lose leading, trailing or repeated spaces
  -- when trimming the padding around special keys.
  local label = sequence:gsub("()([%s%c]+)", function(i, spaces)
    if spaces ~= " " or i == 1 or i == #sequence then
      return M.keytrans(spaces)
    end
  end)
  label = label:gsub("<(%a+)>", function(key)
    key = key:lower()
    if key == "leader" or key == "localleader" then
      return M.keytrans(vim.keycode("<" .. key .. ">")) .. " "
    end
  end)
  label = label:gsub("<([^>]+)>", function(key)
    return " " .. (names[key:lower()] or key:gsub("^C%-", "Ctrl-"):gsub("^M%-", "Alt-")) .. " "
  end)
  return vim.trim((label:gsub(" +", " ")))
end

-- keytrans escapes a literal < as <lt>. Keep modified keys together.
local function split(sequence)
  local parts = {}
  local i = 1
  while i <= #sequence do
    local part = sequence:match("^<[^>]+>", i) or sequence:match("^.[\128-\191]*", i)
    parts[#parts + 1] = part
    i = i + #part
  end
  return parts
end

function M.capture(map, book, on_key)
  local singles = { ["<Esc>"] = true, ["<BS>"] = true, ["<CR>"] = true, ["<C-C>"] = true }
  singles["<Left>"], singles["<Right>"] = true, true
  for i = 32, 126 do
    singles[vim.fn.keytrans(string.char(i))] = true
  end
  for _, page in ipairs(book.pages) do
    for _, step in ipairs(page.steps or {}) do
      local sequence = M.resolve(step[1])
      if sequence and (step[1]:sub(1, 1) ~= ":" or sequence:find("[\128-\255]")) then
        for _, part in ipairs(split(M.keytrans(vim.keycode(sequence)))) do
          singles[part] = true
        end
      end
    end
  end

  -- <nowait> only wins while Nvim is waiting. With several keys already
  -- queued, a longer global mapping can win. Shadow those whole mappings too.
  for _, global in ipairs(vim.api.nvim_get_keymap("n")) do
    local lhs = M.keytrans(global.lhsraw)
    local parts = split(lhs)
    if #parts > 1 and singles[parts[1]] then
      map(lhs, function()
        for _, part in ipairs(parts) do
          if not on_key(vim.keycode(part), part) then
            break
          end
        end
      end)
    end
  end
  for part in pairs(singles) do
    local key = vim.keycode(part)
    map(part, function()
      on_key(key, part)
    end)
  end
end

return M
