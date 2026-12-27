--- doc: one generation per buffer (target -> redacted prompt -> ai.chat -> parse -> inline diff review).
---@class slop.doc.request
local M = {}

local api = vim.api
local review = require("slop.modules.doc.review")

---@class slop.doc.Job
---@field buf integer
---@field target slop.doc.Target
---@field mark integer                region of the doc range (tracks edits while in flight)
---@field item integer                region of the item's rows (is the cursor still in it when the answer comes?)
---@field old string[]                lines of the doc range when the request started
---@field code string[]               full source snapshot, including directives and Python docstrings
---@field label string                redacted display label
---@field unload? integer             buffer lifetime guard
---@field handle? slop.http.Handle
---@field spinner? slop.Spinner
---@field progress? slop.Progress
---@field vline? integer              spinner virt_line extmark

local jobs = {} ---@type table<integer, slop.doc.Job>

local function log()
  return require("slop.core.log").scope("doc")
end

local function cfg()
  return require("slop.config").get("doc")
end

local function ns()
  return require("slop.core.util").ns("doc")
end

---@param buf? integer
---@return integer
local function bufnr(buf)
  return (buf == nil or buf == 0) and api.nvim_get_current_buf() or buf
end

--- Stop the spinner/progress and drop the job's extmarks.
---@param job slop.doc.Job
---@param status? "success"|"failed"|"cancel"
---@param msg? string
local function finish(job, status, msg)
  if jobs[job.buf] == job then
    jobs[job.buf] = nil
  end
  if job.unload then
    pcall(api.nvim_del_autocmd, job.unload)
    job.unload = nil
  end
  if job.spinner then
    job.spinner:stop()
    job.spinner = nil
  end
  if job.progress then
    pcall(job.progress.finish, job.progress, status or "success", msg)
    job.progress = nil
  end
  if api.nvim_buf_is_valid(job.buf) then
    pcall(api.nvim_buf_del_extmark, job.buf, ns(), job.mark)
    pcall(api.nvim_buf_del_extmark, job.buf, ns(), job.item)
    if job.vline then
      pcall(api.nvim_buf_del_extmark, job.buf, ns(), job.vline)
    end
  end
end

---@param job slop.doc.Job
---@param frame string
local function draw(job, frame)
  local r = require("slop.core.util").mark_range(job.buf, ns(), job.mark)
  if not r then
    return
  end
  local text = ("%s slop doc: writing the doc comment… (:Slop doc cancel)"):format(frame)
  -- a line above the first line of the buffer is not shown (only with topfill): there the spinner goes behind it
  local opts = r[1] > 0 and { virt_lines = { { { text, "SlopSpinner" } } }, virt_lines_above = true }
    or { virt_text = { { "  " .. text, "SlopSpinner" } }, virt_text_pos = "eol" }
  opts.id = job.vline
  local ok, id = pcall(api.nvim_buf_set_extmark, job.buf, ns(), r[1], 0, opts)
  if ok then
    job.vline = id
  end
end

--- May the cursor be moved onto the review? Only when that cannot get in the way: the current window shows the
--- buffer, Normal mode with nothing pending (not Insert / Visual / operator-pending, no count typed), and the cursor
--- still is in the item (or on its doc), where it was when the comment was asked for.
---@param job slop.doc.Job
---@param s integer  first row of the doc range
---@param e integer  end row of the doc range (exclusive)
---@return boolean
local function at_item(job, s, e)
  if api.nvim_get_current_buf() ~= job.buf then
    return false
  end
  local mode = api.nvim_get_mode()
  if mode.mode ~= "n" or mode.blocking then
    return false
  end
  local row = api.nvim_win_get_cursor(0)[1] - 1
  local it = require("slop.core.util").mark_range(job.buf, ns(), job.item)
  local first, last = s, math.max(e, s)
  if it then
    first, last = math.min(first, it[1]), math.max(last, it[4] > 0 and it[3] or it[3] - 1)
  end
  return row >= first and row <= last
end

--- Apply a parsed answer: re-check the tracked region, then open the inline diff.
---@param job slop.doc.Job
---@param lines string[]
---@return boolean shown
---@return string? note  for the progress message, instead of "done"
local function apply(job, lines)
  local buf = job.buf
  local util = require("slop.core.util")
  local r = util.mark_range(buf, ns(), job.mark)
  local current, why = review.current(job, r, util.mark_range(buf, ns(), job.item))
  if not current then
    log().notify((why or "the target changed while waiting") .. "; doc comment discarded", vim.log.levels.WARN)
    return false
  end
  local s, e = r[1], r[3]
  -- The review keys (ga / gr / gA / gR) only act on the review; anywhere else they keep their meaning, so from
  -- the item's body, where the cursor usually is, `gR` started Virtual Replace mode and `gr` replaced a character.
  -- The cursor goes to the comment (with a jumplist entry: `` comes back).
  local jump = at_item(job, s, e)
  if jump then
    pcall(vim.cmd, "normal! m'")
  end
  local ok, handle = pcall(review.show, job.target, { s, e }, lines, { title = "slop doc: " .. job.label, jump = jump })
  if not ok then
    log().notify("diff preview failed: " .. tostring(handle), vim.log.levels.ERROR)
    return false
  end
  if type(handle) == "table" and type(handle.is_active) == "function" and not handle:is_active() then
    log().notify(("the doc comment of %s is up to date"):format(job.label), vim.log.levels.INFO)
    return true, "unchanged"
  end
  if not jump then
    -- the cursor is elsewhere (another buffer, another function, Insert mode): say where the review is and how
    -- to get onto it, the keys do nothing from here
    local key = (require("slop.core.ui.diff").default_keymaps or {}).next
    local where = "at line " .. (s + 1)
    if vim.fn.bufwinid(buf) == -1 then
      where = "in " .. require("slop.core.secrets").redact_text(vim.fn.bufname(buf), buf)
    end
    log().notify(
      ("doc comment of %s ready for review %s%s"):format(
        job.label,
        where,
        (key and api.nvim_get_current_buf() == buf) and (" (%s jumps to it)"):format(key) or ""
      ),
      vim.log.levels.INFO
    )
  end
  return true
end

---@class slop.doc.GenerateOpts
---@field buf? integer
---@field pos? {[1]: integer, [2]: integer}  0-based {row, col}; default cursor

--- Document the item at the cursor. Returns false (after notifying) when nothing was sent.
---@param kind? slop.doc.Kind  nil: the innermost documentable item
---@param opts? slop.doc.GenerateOpts
---@return boolean started
function M.generate(kind, opts)
  if not require("slop.config").enabled("doc") then
    return false
  end
  opts = opts or {}
  local buf = bufnr(opts.buf)
  local util = require("slop.core.util")
  if not util.buf_valid(buf) then
    log().notify(("invalid buffer %s"):format(tostring(buf)), vim.log.levels.WARN)
    return false
  end
  local c = cfg()
  local backend = require("slop.services.ai.backend")
  if not backend.resolve("doc", c).provider then
    log().notify(backend.missing, vim.log.levels.WARN)
    return false
  end
  local secrets = require("slop.core.secrets")
  if secrets.is_blocked(buf) then
    log().notify("this file is blocked by core.secrets; refusing to send it", vim.log.levels.ERROR)
    return false
  end
  if not vim.bo[buf].modifiable then
    log().notify("the buffer is not modifiable: a doc comment could not be inserted", vim.log.levels.WARN)
    return false
  end
  local target, terr = review.prepare(buf, opts.pos, kind)
  if not target then
    log().notify(terr or "nothing to document here", vim.log.levels.WARN)
    return false
  end
  local langs = require("slop.modules.doc.langs")
  local prompt = require("slop.modules.doc.prompt")
  -- the item's language: embedded code (a <script> of a svelte file) has its own comment syntax and style
  local ft = target.filetype or vim.bo[buf].filetype
  local cs = langs.commentstring(buf, ft)
  local syntax = langs.syntax_for(ft, cs)
  if not syntax and not target.docstring then
    log().notify(("no comment syntax known for filetype '%s' (set 'commentstring')"):format(ft), vim.log.levels.WARN)
    return false
  end
  M.cancel(buf)

  local system = prompt.system(target, prompt.style(ft, c.styles, cs), c.instructions)
  local user, name = prompt.message(target, { context_lines = c.context_lines, max_chars = c.max_chars })
  local code = api.nvim_buf_get_lines(buf, target.rows[1], target.rows[2] + 1, false)
  local s, e = target.range[1], target.range[2]
  ---@type slop.doc.Job
  local job = {
    buf = buf,
    target = target,
    -- right gravity at the start too: a line opened right above the doc range (or above the item when there is no
    -- doc) moves it down instead of becoming part of it
    mark = util.region_mark(buf, ns(), { s, 0, e, 0 }, { right_gravity = true }),
    item = util.region_mark(buf, ns(), { target.rows[1], 0, target.rows[2] + 1, 0 }, {
      right_gravity = true,
      end_right_gravity = false,
    }),
    old = target.doc,
    code = code,
    label = (target.kind == "func" and "function" or target.kind) .. (name and (" `" .. name .. "`") or ""),
  }
  jobs[buf] = job
  job.unload = api.nvim_create_autocmd({ "BufUnload", "BufWipeout" }, {
    group = util.augroup("doc.requests"),
    buffer = buf,
    once = true,
    callback = function()
      if jobs[buf] == job then
        M.cancel(buf)
      end
    end,
  })

  local spinner = require("slop.core.ui.spinner")
  job.spinner = spinner.new({
    on_tick = function(frame)
      if jobs[buf] == job then
        draw(job, frame)
      end
    end,
  })
  job.spinner:start()
  job.progress = spinner.progress({
    title = "slop doc",
    message = "documenting " .. job.label .. "…",
    on_cancel = function()
      if jobs[buf] == job then
        M.cancel(buf)
      end
    end,
  })
  -- Progress is synchronous: a listener may have cancelled this job
  -- before spinner.progress returned the handle to finish.
  if jobs[buf] ~= job then
    finish(job, "cancel", "cancelled")
    return false
  end

  local ok, err = pcall(function()
    job.handle = require("slop.services.ai.backend").request("doc", c, {
      buf = buf,
      progress_id = job.progress and job.progress.id,
      is_cancelled = function()
        return jobs[buf] ~= job
      end,
      system = system,
      messages = { { role = "user", content = user } },
      max_tokens = c.max_tokens,
      temperature = c.temperature,
      timeout = c.timeout,
      stream = false,
      on_done = function(text, aerr)
        if jobs[buf] ~= job then
          return -- cancelled or superseded
        end
        if aerr then
          if type(aerr) == "table" and aerr.kind == "cancelled" then
            return finish(job, "cancel", "cancelled")
          end
          finish(job, "failed", "failed")
          -- Even a syntactically valid comment may be a partial answer (timeout or token limit).
          local msg = type(aerr) == "table" and (aerr.message or aerr.kind or "unknown error") or aerr
          log().notify("AI request failed: " .. secrets.redact_text(tostring(msg), buf), vim.log.levels.ERROR)
          return
        end
        if not util.buf_valid(buf) then
          return finish(job, "cancel", "buffer closed")
        end
        local lines, perr = prompt.parse(text or "", target, code, syntax)
        if not lines then
          finish(job, "failed", "failed")
          log().debug("rejected %s answer (%d bytes)", target.lang, #(text or ""))
          local hint = target.docstring and "one triple-quoted docstring" or "a complete standalone comment"
          log().notify(
            perr .. "; nothing inserted. Request " .. hint .. " only (see :help slop-doc-flow)",
            vim.log.levels.ERROR
          )
          return
        end
        -- the existing doc was sent redacted: writing the placeholder back would destroy the real value
        local ph = require("slop.core.secrets").placeholder()
        if table.concat(lines, "\n"):find(ph, 1, true) and not table.concat(job.old, "\n"):find(ph, 1, true) then
          finish(job, "failed", "failed")
          log().notify(
            ("the AI answer contains the secret placeholder %s (the doc or code hides a secret); nothing inserted"):format(
              ph
            ),
            vim.log.levels.ERROR
          )
          return
        end
        local shown, note = apply(job, lines)
        if shown then
          finish(job, "success", note or "done")
        else
          finish(job, "failed", "discarded")
        end
      end,
    })
  end)
  if not ok then
    finish(job, "failed", "failed")
    log().notify("AI request failed: " .. tostring(err), vim.log.levels.ERROR)
    return false
  end
  return true
end

--- Cancel the running request of `buf` (default current).
---@param buf? integer
---@return boolean cancelled
function M.cancel(buf)
  buf = bufnr(buf)
  local job = jobs[buf]
  if not job then
    return false
  end
  jobs[buf] = nil
  if job.handle then
    pcall(job.handle.cancel, job.handle)
  end
  finish(job, "cancel", "cancelled")
  return true
end

---@param buf? integer
---@return boolean
function M.is_running(buf)
  return jobs[bufnr(buf)] ~= nil
end

--- Cancel everything (teardown).
function M.reset()
  -- (the keys only: a job holds a uv timer and a process handle, which vim.deepcopy() refuses, so disabling the
  -- module while a request ran threw and left the request running)
  for _, buf in ipairs(vim.tbl_keys(jobs)) do
    M.cancel(buf)
  end
  review.close_all()
end

return M
