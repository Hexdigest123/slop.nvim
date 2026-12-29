--- Read Neovim's existing textDocument/documentColor replies. Neovim owns requests, cancellation,
--- position encoding and colorPresentation. Its public style callback is global and discards alpha.
--- Keep the optional, read-only access to the 0.12/0.13 result cache here; without it the native
--- highlighter still works and Slop can still preview numeric literals.
local api = vim.api
local M = {}
local buffers = {}

-- Neovim replaces hl_info on each reply. Index each response once and only anchor tokens we actually display.
local function index(id, infos)
  local rows = {}
  for i, info in ipairs(infos) do
    local r = info.range
    if r and r.start_row and r.start_row == r.end_row and info.lsp_info and info.lsp_info.color then
      local list = rows[r.start_row] or {}
      list[#list + 1] = i
      rows[r.start_row] = list
    end
  end
  return { ns = api.nvim_create_namespace("slop.color.lsp." .. id), infos = infos, rows = rows, text = {} }
end

function M.clear(buf)
  local sources = buffers[buf]
  if sources and api.nvim_buf_is_loaded(buf) then
    for _, source in pairs(sources) do
      api.nvim_buf_clear_namespace(buf, source.ns, 0, -1)
    end
  end
  buffers[buf] = nil
end

function M.stop()
  for buf in pairs(buffers) do
    M.clear(buf)
  end
end

local function client_states(buf)
  local caps = package.loaded["vim.lsp._capability"]
  local states = caps and vim.tbl_get(caps, "all", "document_color", "active", buf, "client_state")
  if type(states) == "table" and vim.lsp.util.buf_versions then
    return states
  end
end

local function stale(state, source)
  return not state or state.hl_info ~= source.infos
end

function M.current(buf)
  local states = client_states(buf)
  if not states then
    if buffers[buf] then
      M.clear(buf)
      api.nvim__redraw({ buf = buf, valid = false, flush = false })
    end
    return
  end
  local sources = buffers[buf] or {}
  local refresh = false
  for id, source in pairs(sources) do
    if stale(states[id], source) then
      api.nvim_buf_clear_namespace(buf, source.ns, 0, -1)
      sources[id] = nil
      refresh = true
    end
  end
  for id, state in pairs(states) do
    local current = state.processed_version == vim.lsp.util.buf_versions[buf]
    if current and not sources[id] and type(state.hl_info) == "table" and #state.hl_info > 0 then
      sources[id] = index(id, state.hl_info)
      refresh = true
    end
    if sources[id] then
      sources[id].current = current
    end
  end
  if refresh then
    -- A function-style LSP renderer may set no marks, leaving all the window's lines marked valid.
    api.nvim__redraw({ buf = buf, valid = false, flush = false })
  end
  buffers[buf] = next(sources) and sources or nil
  return sources
end

-- Detaching or resetting a custom style can leave every line valid, skipping on_win entirely.
function M.prune()
  for buf, sources in pairs(buffers) do
    local states = client_states(buf)
    for id, source in pairs(sources) do
      if stale(states and states[id], source) then
        if api.nvim_buf_is_loaded(buf) then
          M.current(buf)
        else
          buffers[buf] = nil
        end
        break
      end
    end
  end
end

-- Insertions at an anchor's edges stay outside the mark. Track adjoining identifier characters
-- so extending #F00 to #F00FF0 releases the old range, while whitespace edits leave it intact.
local function edge(line, pos)
  local byte = line:byte(pos)
  if byte and byte >= 128 then
    -- On the left pos is the final byte, on the right it is the first.
    local char = line:sub(pos + vim.str_utf_start(line, pos), pos + vim.str_utf_end(line, pos))
    return vim.fn.charclass(char) > 1 and char or " "
  end
  return line:sub(pos, pos):match("[#%w_%-]") or " "
end

local function token(line, first, last)
  return edge(line, first) .. line:sub(first + 1, last) .. edge(line, last + 1)
end

function M.each(sources, buf, row, line, emit)
  for _, source in pairs(sources) do
    if source.current then
      for _, i in ipairs(source.rows[row] or {}) do
        local info = source.infos[i]
        local first, last = info.range.start_col, info.range.end_col
        if first >= 0 and last > first and last <= #line and emit(first, last, info.lsp_info.color) then
          if not source.text[i] then
            api.nvim_buf_set_extmark(buf, source.ns, row, first, {
              id = i,
              end_col = last,
              invalidate = true,
              undo_restore = false,
            })
            source.text[i] = token(line, first, last)
          end
        end
      end
    else
      -- While the next reply is pending, follow unchanged tokens through edits. The anchors have
      -- no highlighting, so a changed or newly masked value can immediately lose its old color.
      for _, mark in ipairs(api.nvim_buf_get_extmarks(buf, source.ns, { row, 0 }, { row, -1 }, { details = true })) do
        local i, first, d = mark[1], mark[3], mark[4]
        if not d.invalid and d.end_row == row and source.text[i] == token(line, first, d.end_col) then
          emit(first, d.end_col, source.infos[i].lsp_info.color)
        end
      end
    end
  end
end

return M
