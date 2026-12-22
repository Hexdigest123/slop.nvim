--- Local inspection of the messages Commit hands to the AI backend. No provider lookup or transport.
local M = {}

---@class slop.commit.Preview
---@field messages slop.ai.ChatMessage[]
---@field source string
---@field amend boolean
---@field file_count integer
---@field diff_bytes integer
---@field max_diff_chars integer
---@field cut boolean

---@param ctx table
---@return slop.commit.Preview
function M.build(ctx)
  return {
    messages = require("slop.modules.commit.prompt").build(ctx),
    source = ctx.source,
    amend = ctx.amend == true,
    file_count = #ctx.files,
    diff_bytes = #ctx.diff,
    max_diff_chars = ctx.max_diff_chars,
    cut = ctx.cut,
  }
end

---@param result slop.commit.Preview
function M.open(result)
  local scratch = require("slop.core.ui.scratch")
  local lines = {
    ("Source: %s   Amend: %s   Files: %d"):format(result.source, result.amend and "yes" or "no", result.file_count),
    ("Diff: %d/%d bytes  Shortened: %s"):format(result.diff_bytes, result.max_diff_chars, result.cut and "yes" or "no"),
  }
  for _, message in ipairs(result.messages) do
    vim.list_extend(lines, { "", "## " .. message.role, "", message.content })
  end
  local buf, win = scratch.open("commit/preview", {
    layout = "vsplit",
    enter = true,
    filetype = "markdown",
    winbar = " Commit prompt  ·  local preview  ·  q close",
    bo = { bufhidden = "wipe", modeline = false },
    wo = {
      wrap = true,
      linebreak = true,
      conceallevel = 0,
      foldenable = false,
      number = false,
      relativenumber = false,
    },
  })
  scratch.set_lines(buf, lines)
  vim.api.nvim_win_set_cursor(win, { 1, 0 })
  vim.keymap.set("n", "q", "<cmd>close<cr>", { buffer = buf, silent = true, desc = "slop: close commit preview" })
end

return M
