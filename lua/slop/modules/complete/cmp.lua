--- nvim-cmp source "slop" (frontend = "cmp" | "both"). OWNER: complete.
---
--- * frontend "both": the source serves the suggestion the ghost-text engine already has (no second request).
--- * frontend "cmp": the source drives requests itself (cmp already debounces; no ghost text).
--- Keyword pattern never matches, so cmp only asks on trigger characters or a manual complete — an LLM source never
--- blocks the menu on ordinary typing. Registered with pcall, only when cmp is loaded. Users add { name = "slop" }.
---@class slop.complete.cmp
local M = {}

local api = vim.api
local registered = false
local source_id ---@type integer? cmp.register_source() result, for unregister_source()
local waiting ---@type integer? autocmd registering the source once nvim-cmp is loaded

local function engine()
  return require("slop.modules.complete.engine")
end

local source = {}
source.__index = source

function source.new()
  return setmetatable({}, source)
end

function source:get_debug_name()
  return "slop"
end

-- cmp may keep the source object after a frontend change or teardown.
local function frontend()
  if require("slop.core.registry").is_loaded("complete") then
    return engine().cfg and engine().cfg.frontend
  end
end

function source:is_available()
  local mode = frontend()
  if mode ~= "cmp" and mode ~= "both" then
    return false
  end
  return (engine().allowed(api.nvim_get_current_buf(), true))
end

function source:get_keyword_pattern()
  return [[\%(\)]] -- matches nothing: only trigger characters / manual completion
end

function source:get_trigger_characters()
  return { "@", ".", "(", "[", ":", " ", "{" }
end

function source:get_position_encoding_kind()
  return "utf-16"
end

local function insertion_point(ctx)
  -- cmp exposes both an LSP position (UTF-16) and a one-based byte column.
  -- Capture the request position before the asynchronous provider runs.
  local at = ctx and ctx.cursor
  if at and at.line and at.character then
    return { line = at.line, character = at.character }
  end
  local row, byte = unpack(api.nvim_win_get_cursor(0))
  if at and at.row and at.col then
    row, byte = at.row, at.col - 1
  end
  local line = ctx and ctx.cursor_line or api.nvim_get_current_line()
  return { line = row - 1, character = vim.str_utfindex(line, "utf-16", byte, false) }
end

--- cmp items from completion remainders.
---@param items string[]
---@param buf integer
---@param pos? lsp.Position
---@return table[]
function M.make_items(items, buf, pos)
  pos = pos or insertion_point()
  local ft = vim.bo[buf].filetype
  local out = {}
  for _, text in ipairs(items) do
    local first = text:match("^[^\n]*")
    local multi = text:find("\n", 1, true) ~= nil
    if first == "" and multi then
      first = (text:match("\n%s*([^\n]*)") or "") .. " ⏎"
    end
    out[#out + 1] = {
      label = first .. (multi and " …" or ""),
      insertText = text,
      -- A completion is an insertion. Otherwise cmp can infer that the
      -- leading ':' of ':string' replaces the ':' already in 'std:'.
      textEdit = { newText = text, range = { start = vim.deepcopy(pos), ["end"] = vim.deepcopy(pos) } },
      filterText = "",
      kind = 1, -- Text
      documentation = { kind = "markdown", value = ("```%s\n%s\n```"):format(ft, text) },
      cmp = { kind_text = "slop", kind_hl_group = "SlopCompleteCmpKind" },
    }
  end
  return out
end

function source:complete(params, callback)
  local buf = (params.context and params.context.bufnr) or api.nvim_get_current_buf()
  local mode = frontend()
  if (mode ~= "cmp" and mode ~= "both") or not api.nvim_buf_is_valid(buf) or vim.b[buf].completion == false then
    return callback({ items = {}, isIncomplete = false })
  end
  local eng = engine()
  local pos = insertion_point(params.context)
  local have = eng.items(buf)
  if #have > 0 then
    return callback({ items = M.make_items(have, buf, pos), isIncomplete = true })
  end
  if mode ~= "cmp" then
    return callback({ items = {}, isIncomplete = true })
  end
  local manual = params.context and params.context.option and params.context.option.reason == "manual"
  local done = false
  eng.trigger(buf, {
    manual = manual,
    no_render = true,
    on_items = function(items)
      if done then
        return
      end
      done = true
      callback({ items = M.make_items(items, buf, pos), isIncomplete = true })
    end,
  })
end

--- Register the source if nvim-cmp is loaded. Returns true once registered.
---@return boolean
function M.register()
  if registered then
    return true
  end
  local cmp = package.loaded["cmp"]
  if type(cmp) ~= "table" or type(cmp.register_source) ~= "function" then
    return false
  end
  -- set first: cmp.register_source() fires `User CmpRegisterSource` before it returns, and ensure()'s autocmd
  -- (every User event) would come back here and register the source again, and again from in there
  registered = true
  local ok, res = pcall(cmp.register_source, "slop", source.new())
  if not ok then
    registered = false
    require("slop.core.log").scope("complete").debug("cmp.register_source failed: %s", res)
    return false
  end
  source_id = type(res) == "number" and res or nil
  return true
end

--- Register the source now, or as soon as nvim-cmp is loaded (module setup, and a config change to a cmp frontend).
function M.ensure()
  if M.register() or waiting then
    return
  end
  local id
  id = api.nvim_create_autocmd({ "InsertEnter", "User" }, {
    group = require("slop.core.util").augroup("complete"),
    desc = "slop: register the cmp source once nvim-cmp is loaded",
    callback = function()
      if waiting ~= id then
        return
      end
      if M.register() then
        waiting = nil
        pcall(api.nvim_del_autocmd, id) -- (returning true would only drop the event that fired)
      end
    end,
  })
  waiting = id
end

--- Open nvim-cmp's menu with only this source (the manual trigger of frontend "cmp", which has no ghost text).
---@return boolean started
function M.complete()
  local cmp = package.loaded["cmp"]
  if not (M.register() and type(cmp) == "table" and type(cmp.complete) == "function") then
    return false
  end
  local ok, err = pcall(cmp.complete, { config = { sources = { { name = "slop" } } } })
  if not ok then
    require("slop.core.log").scope("complete").debug("cmp.complete failed: %s", err)
  end
  return ok
end

--- Unregister the source (module teardown; a later setup() registers it again).
function M.unregister()
  local cmp = package.loaded["cmp"]
  if waiting then
    pcall(api.nvim_del_autocmd, waiting)
  end
  if registered and source_id and type(cmp) == "table" and type(cmp.unregister_source) == "function" then
    pcall(cmp.unregister_source, source_id)
  end
  registered, source_id, waiting = false, nil, nil
end

---@return boolean
function M.is_registered()
  return registered
end

M.source = source

return M
