--- review: comments on lines of code, your own or those of an AI review, and an edit that resolves each of them.
--- comments.lua keeps and shows them, run.lua asks for a review, fix.lua hands them to Edit.
local api = vim.api

local function comments()
  return require("slop.modules.review.comments")
end

local function fixer()
  return require("slop.modules.review.fix")
end

local function reviewer()
  return require("slop.modules.review.run")
end

local function enabled()
  return require("slop.config").enabled("review")
end

local function notify(msg, level)
  require("slop.core.log").scope("review").notify(msg, level or vim.log.levels.WARN)
end

--- The lines a command or key is about: its range, the Visual selection or the cursor line (1-based).
---@return integer first, integer last, boolean chosen  chosen: not just the cursor line
local function lines(cmd)
  if cmd and cmd.range and cmd.range > 0 then
    return cmd.line1, cmd.line2, true
  end
  local exclusive = vim.fn.mode() == "v" and vim.o.selection == "exclusive"
  local range = require("slop.core.util").take_visual_region(api.nvim_get_current_buf())
  if range then
    if exclusive and range[4] == 0 and range[3] > range[1] then
      return range[1] + 1, range[3], true -- ends at the start of the next line
    end
    return range[1] + 1, range[3] + 1, true
  end
  local row = api.nvim_win_get_cursor(0)[1]
  return row, row, false
end

local M = {}

---@class slop.review.CommentOpts
---@field buf? integer
---@field lines? {[1]: integer, [2]: integer}  1-based, inclusive

--- Comment on lines (default: the cursor line). Without `text` a prompt opens, to change the comment that is on the
--- cursor line already or to write a new one.
---@param text? string
---@param opts? slop.review.CommentOpts
function M.comment(text, opts, cmd)
  if not enabled() then
    return
  end
  opts = opts or {}
  local buf = opts.buf and opts.buf ~= 0 and opts.buf or api.nvim_get_current_buf()
  local path = comments().path(buf)
  if not path then
    return notify("comments go on files: open the file itself (in a diff, its current version)")
  end
  local first, last, chosen
  if opts.lines then
    first, last, chosen = opts.lines[1], opts.lines[2], true
  else
    first, last, chosen = lines(cmd)
  end
  local count = api.nvim_buf_line_count(buf)
  if first < 1 or last < first or last > count then
    return notify("no such lines")
  end
  if text and text:find("%S") then
    return comments().add({ path = path, first = first, last = last, text = vim.trim(text) }).id
  end
  local old = not chosen and comments().list(buf, first, last)[1] or nil
  if old then
    first, last = old.first, old.last
  end
  local take = not old and comments().track(buf, first, last) or nil
  require("slop.core.ui.input").open({
    title = old and "Slop Review · Edit comment" or "Slop Review · Comment",
    default = old and old.text or nil,
    anchor = { buf = buf, row = first - 1, end_row = last - 1 },
    footer = "<Enter> save · <C-c> cancel",
    submit_on_enter = true,
    on_submit = function(new)
      if old then
        return comments().update(old, new)
      end
      local selected = take and take()
      if not selected then
        return notify("the lines to comment on were removed while the prompt was open")
      end
      M.comment(new, { buf = buf, lines = selected })
    end,
    on_cancel = take,
  })
end

--- Comments on the lines in question, or on none of them: then say how many there are elsewhere.
local function here(cmd)
  local first, last = lines(cmd)
  local list = comments().list(api.nvim_get_current_buf(), first, last)
  if #list == 0 then
    local count = #comments().list()
    notify("no review comment here" .. (count > 0 and (" (%d elsewhere, see :Slop review list)"):format(count) or ""))
  end
  return list
end

--- Ask Edit to resolve comments: those on the cursor line or in the selection, or all of them.
---@param all? boolean
function M.fix(all, cmd)
  if not enabled() then
    return
  elseif not require("slop.config").enabled("edit") then
    return notify("the edit module makes the changes, and it is disabled")
  end
  local list = all and comments().list() or here(cmd)
  if #list == 0 then
    return all and notify("no review comments", vim.log.levels.INFO)
  end
  local groups = fixer().groups(list)
  if #groups == 0 then
    return notify("an edit for this is running or waits for your decision already", vim.log.levels.INFO)
  end
  if #groups > 1 then
    local count = 0
    for _, group in ipairs(groups) do
      count = count + #group.comments
    end
    local question = ("Send %d edit requests for %d review comments?"):format(#groups, count)
    if vim.fn.confirm(question, "&Yes\n&No", 1) ~= 1 then
      return
    end
  end
  fixer().start(groups)
end

--- Let the AI review the changes since the last commit, or since the branch left `base`.
---@param base? string
function M.run(base)
  if enabled() then
    reviewer().start(base)
  end
end

--- Delete the comments on the cursor line or in the selection, or all of them.
---@param all? boolean
function M.delete(all, cmd)
  local ids = {}
  for _, c in ipairs(all and {} or here(cmd)) do
    ids[c.id] = true
  end
  comments().remove(function(c)
    return all or ids[c.id]
  end)
end

--- All comments, by file and line.
---@return slop.review.Comment[]
function M.list()
  return vim.deepcopy(comments().list())
end

function M.cancel()
  return reviewer().cancel()
end

---@param dir 1|-1
---@param name? string  of the key
local function jump(dir, name)
  return function()
    if comments().jump(dir) then
      return
    end
    local key = name and vim.wo.spell and require("slop.config").get("review").keymaps[name]
    if key == "]r" or key == "[r" then
      -- in a file without comments the keys are still Neovim's: to the next or previous rare word
      return vim.cmd.normal({ vim.v.count1 .. key, bang = true })
    end
    local count = #comments().list()
    notify("no review comment in this file" .. (count > 0 and " (:Slop review list has " .. count .. ")" or ""))
  end
end

local function all_or_here(fn)
  return {
    impl = function(args, cmd)
      if args[1] and args[1] ~= "all" then
        return notify("expected `all` or nothing")
      end
      fn(args[1] == "all", cmd)
    end,
    complete = function(lead)
      return require("slop.core.util").complete_prefix({ "all" }, lead)
    end,
  }
end

---@type slop.ModuleSpec
return {
  name = "review",
  description = "Comment on code or have your changes reviewed, and let the AI resolve the comments",
  services = { "ai" },
  open_keys = { "provider", "api", "acp" },
  defaults = {
    enabled = true,
    instructions = "", -- added to the request for a review
    max_diff_chars = 60000, -- of the changes, per review
    max_tokens = 8192,
    timeout = 120000, -- ms without an answer
    keymaps = {
      comment = "<leader>ar",
      fix = "<leader>af",
      next = "]r",
      prev = "[r",
    },
  },
  schema = function(cfg, check)
    require("slop.services.ai.backend").schema("review", cfg, check)
    check("instructions", cfg.instructions, "string")
    for _, key in ipairs({ "max_diff_chars", "max_tokens", "timeout" }) do
      check(key, cfg[key], function(v)
        return type(v) == "number" and v > 0 and v == math.floor(v)
      end, false, "positive integer")
    end
  end,
  setup = function()
    local group = require("slop.core.util").augroup("review")
    local function on(events, desc, fn)
      api.nvim_create_autocmd(events, {
        group = group,
        desc = "slop: " .. desc,
        callback = function(ev)
          fn(ev.buf)
        end,
      })
    end
    on({ "TextChanged", "InsertLeave" }, "keep review comments on their lines", comments().refresh)
    on("BufReadPost", "show the review comments of a file", comments().load)
    on("BufUnload", "keep the review comments of a closed file", comments().unload)
    on("BufFilePost", "keep the review comments of a renamed file", comments().rename)
    require("slop.core.events").on("edit", "Done", function(data)
      fixer().done(data.id, data.result)
    end, { group = group, desc = "slop: resolve review comments" })
  end,
  teardown = function()
    pcall(api.nvim_del_augroup_by_name, "slop.review")
    reviewer().cancel()
    comments().remove(function()
      return true
    end)
  end,
  commands = {
    run = {
      default = true,
      desc = "[base]: let the AI review your changes since the last commit or a branch",
      impl = function(args)
        if #args > 1 then
          return notify("expected one branch, tag or commit (to comment on a line: :Slop review comment)")
        end
        M.run(args[1])
      end,
      complete = function(lead)
        local ok, res = pcall(function()
          local args = { "git", "for-each-ref", "--format=%(refname:short)", "refs/heads", "refs/remotes", "refs/tags" }
          return vim.system(args, { text = true, timeout = 1000 }):wait()
        end)
        local names = ok and res.code == 0 and vim.split(res.stdout, "\n", { trimempty = true }) or {}
        return require("slop.core.util").complete_prefix(names, lead)
      end,
    },
    comment = {
      desc = "[range] [text]: comment on the current line or the range",
      impl = function(args, cmd)
        M.comment(table.concat(args, " "), nil, cmd)
      end,
    },
    fix = vim.tbl_extend("error", all_or_here(M.fix), {
      desc = "[range] [all]: let the AI resolve the comments here, or all of them",
    }),
    delete = vim.tbl_extend("error", all_or_here(M.delete), {
      desc = "[range] [all]: delete the comments here, or all of them",
    }),
    list = {
      desc = "all comments in the quickfix list",
      nargs = 0,
      impl = function()
        local items = reviewer().items()
        if #items == 0 then
          return notify("no review comments", vim.log.levels.INFO)
        end
        reviewer().quickfix(items)
      end,
    },
    next = { desc = "go to the next comment in this file", nargs = 0, impl = jump(1) },
    prev = { desc = "go to the previous comment in this file", nargs = 0, impl = jump(-1) },
    cancel = {
      desc = "stop the running review",
      nargs = 0,
      impl = function()
        notify(M.cancel() and "cancelled" or "no review is running", vim.log.levels.INFO)
      end,
    },
  },
  keymaps = {
    comment = {
      mode = { "n", "x" },
      desc = "comment on this line or the selection",
      rhs = function()
        M.comment()
      end,
    },
    fix = {
      mode = { "n", "x" },
      desc = "let the AI resolve the comments here",
      rhs = function()
        M.fix()
      end,
    },
    next = { mode = "n", desc = "next review comment", rhs = jump(1, "next") },
    prev = { mode = "n", desc = "previous review comment", rhs = jump(-1, "prev") },
  },
  highlights = {
    SlopReviewError = { link = "DiagnosticError" },
    SlopReviewWarn = { link = "DiagnosticWarn" },
    SlopReviewInfo = { link = "DiagnosticInfo" },
  },
  health = function()
    require("slop.services.ai.backend").health("review", require("slop.config").get("review"))
    if not require("slop.config").enabled("edit") then
      vim.health.warn("Comments cannot be resolved while the edit module is disabled")
    end
  end,
  api = M,
}
