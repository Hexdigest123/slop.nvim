--- Spinner frames + ticking timer (main-loop callbacks), and native progress messages. OWNER: edit.
---
---   spinner.new({ on_tick = function(frame) ... end }):start()   -- redraw your virt_text in on_tick
---   local p = spinner.progress({ title = "slop edit", on_cancel = cancel })
---   p:update("reading foo.lua", 30) ... p:finish("success", "done")
---
--- Progress uses `nvim_echo(..., { kind = "progress" })` (Neovim 0.12): the default statusline shows it via
--- vim.ui.progress_status(), the TUI emits OSC 9;4. Updates are never written to :messages; the final state of
--- finish() is (history only on finish). Progress objects may be used from fast events (luv callbacks).
---@class slop.ui.spinner
local M = {}

local uv = vim.uv

local STYLES = {
  dots = { "⠋", "⠙", "⠹", "⠸", "⠼", "⠴", "⠦", "⠧", "⠇", "⠏" },
  line = { "-", "\\", "|", "/" },
  arc = { "◜", "◠", "◝", "◞", "◡", "◟" },
  circle = { "◐", "◓", "◑", "◒" },
  bounce = { "⠁", "⠂", "⠄", "⡀", "⢀", "⠠", "⠐", "⠈" },
  moon = { "🌑", "🌒", "🌓", "🌔", "🌕", "🌖", "🌗", "🌘" },
}

local function default_style()
  local ok, ui = pcall(function()
    return require("slop.config").get("ui")
  end)
  return ok and ui and ui.spinner or "dots"
end

--- Available style names.
---@return string[]
function M.styles()
  local out = vim.tbl_keys(STYLES)
  table.sort(out)
  return out
end

--- Frames of a style (default: config ui.spinner; unknown styles fall back to "dots").
---@param style? string
---@return string[]
function M.frames(style)
  return vim.deepcopy(STYLES[style or default_style()] or STYLES.dots)
end

---@class slop.spinner.Opts
---@field style? string                    default config ui.spinner ("dots")
---@field interval? integer                ms, default 80
---@field on_tick fun(frame: string)       called on the main loop

---@class slop.Spinner
---@field private _frames string[]
---@field private _i integer
---@field private _timer uv.uv_timer_t?
---@field private _opts slop.spinner.Opts
local Spinner = {}
Spinner.__index = Spinner

function Spinner:start()
  if self._timer then
    return
  end
  local timer = assert(uv.new_timer())
  self._timer = timer
  local interval = self._opts.interval or 80
  timer:start(
    0,
    interval,
    vim.schedule_wrap(function()
      if self._timer ~= timer then
        return
      end
      self._i = self._i % #self._frames + 1
      local ok, err = pcall(self._opts.on_tick, self._frames[self._i])
      if not ok then
        self:stop()
        require("slop.core.log").error("spinner on_tick: %s", err)
      end
    end)
  )
end

function Spinner:stop()
  local timer = self._timer
  self._timer = nil
  if timer then
    timer:stop()
    if not timer:is_closing() then
      timer:close()
    end
  end
end

---@return string
function Spinner:frame()
  return self._frames[math.max(1, self._i)]
end

---@return boolean
function Spinner:is_running()
  return self._timer ~= nil
end

---@param opts slop.spinner.Opts
---@return slop.Spinner
function M.new(opts)
  assert(type(opts) == "table" and type(opts.on_tick) == "function", "slop: spinner.new needs on_tick")
  return setmetatable({ _frames = M.frames(opts.style), _i = 0, _opts = opts }, Spinner)
end

-- Native progress ---------------------------------------------------------------------------------

---@class slop.spinner.ProgressOpts
---@field title? string                    default "slop"
---@field message? string                  initial message
---@field source? string                   Progress autocmd pattern (default "slop")
---@field percent? number                  0-100 (rounded down, clamped)
---@field on_cancel? fun()                 the UI asked to cancel (Progress event with status "cancel")

---@class slop.Progress
---@field id string
---@field private _opts slop.spinner.ProgressOpts
---@field private _done boolean
---@field private _cancelling? boolean
---@field private _transport_cancelled? boolean
---@field private _au integer?
---@field private _msg string
---@field private _percent integer?        last percentage (kept by message-only updates)
local Progress = {}
Progress.__index = Progress

local counter = 0
local active = setmetatable({}, { __mode = "v" }) ---@type table<string, slop.Progress>

--- A UI's "cancel" is a request. Only the owner calling finish() confirms it.
---@param id string|integer
---@return boolean
function M.is_active(id)
  return active[id] ~= nil
end

--- Only the spinner that registered a callback can handle a request for its ID.
---@param id string
---@param source? string
---@return boolean
function M.can_cancel(id, source)
  local p = active[id]
  return p ~= nil
    and not p._done
    and not p._cancelling
    and type(p._opts.on_cancel) == "function"
    and (not source or (p._opts.source or "slop") == source)
end

--- Dispatch on the main loop. The owner still reports the outcome via :finish().
---@param id string
---@return boolean
function M.cancel(id)
  if not M.can_cancel(id) then
    return false
  end
  local p = active[id]
  p._cancelling = true
  local ok, result = pcall(p._opts.on_cancel)
  p._cancelling = false
  if not ok then
    require("slop.core.log").error("spinner on_cancel: %s", result)
  end
  return ok and result ~= false
end

--- A paired transport can confirm cancellation before the owner reports a generic failure (REST).
--- Preserve that result in the native echo too, without finishing a still-running spinner.
---@param id string
function M.transport_cancelled(id)
  local p = active[id]
  if p and not p._done and not p._opts.on_cancel then
    p._transport_cancelled = true
  end
end

--- Clip one line to a cell budget. Measure at most a screenful, even for a long tool title or provider error.
--- strcharpart(..., 1) keeps composing characters with their base.
---@param text string
---@param width integer
---@return string
function M.truncate(text, width)
  if width < 1 then
    return ""
  end
  local fn = vim.fn
  local prefix = #text > width and fn.strcharpart(text, 0, width, 1) or text
  if prefix == text and fn.strdisplaywidth(prefix) <= width then
    return text
  end
  local room = width - fn.strdisplaywidth("…")
  if room < 0 then
    return ""
  end
  local lo, hi = 0, room
  while lo < hi do
    local mid = math.ceil((lo + hi) / 2)
    if fn.strdisplaywidth(fn.strcharpart(prefix, 0, mid, 1)) <= room then
      lo = mid
    else
      hi = mid - 1
    end
  end
  return fn.strcharpart(prefix, 0, lo, 1) .. "…"
end

--- nvim_echo() only takes an integer in 0..100; anything else would make it throw and drop the whole update.
---@param p any
---@return integer?
local function to_percent(p)
  if type(p) ~= "number" or p ~= p then
    return nil
  end
  return math.max(0, math.min(100, math.floor(p)))
end

--- nvim_echo()/nvim_create_autocmd() fail in fast events (E5560, e.g. a luv callback): run there on the main loop.
---@param fn fun()
local function main(fn)
  require("slop.core.util").main(fn)
end

---@param status string
---@param message string
---@param percent? integer
---@param history boolean
function Progress:_echo(status, message, percent, history)
  local o = self._opts
  -- The progress window may be disabled or hidden. Leave room for Neovim's "title: 100% " prefix so even
  -- a multiline ACP tool name fits on the command line without interrupting typing with a hit-enter prompt.
  local width = math.min(vim.v.echospace, vim.o.columns - 1) - (percent and 5 or 0)
  local title = vim.trim(((o.title or "slop"):gsub("[%c%s]+", " ")))
  local text = vim.trim((message:gsub("[%c%s]+", " ")))
  if text == "" then
    text = title
  end
  title = M.truncate(title, math.floor((width - 2) / 2))
  text = M.truncate(text, math.max(1, width - (title ~= "" and vim.fn.strdisplaywidth(title) + 2 or 0)))
  pcall(vim.api.nvim_echo, { { text } }, history, {
    kind = "progress",
    id = self.id,
    title = title,
    source = o.source or "slop",
    status = status,
    percent = percent,
  })
end

--- Update the message (and optionally the percentage: rounded down and clamped to 0-100; omitted = keep the last
--- one). Safe to call from fast events.
---@param message string
---@param percent? number
function Progress:update(message, percent)
  if self._done then
    return
  end
  self._msg = message or self._msg
  self._percent = to_percent(percent) or self._percent
  local msg, pct = self._msg, self._percent
  main(function()
    -- a finish() may have run before this scheduled update: never go back to "running"
    if not self._done then
      self:_echo("running", msg, pct, false)
    end
  end)
end

--- Finish: status "success" (default) | "failed" | "cancel". The final state goes to the message history.
---@param status? "success"|"failed"|"cancel"
---@param message? string
function Progress:finish(status, message)
  if self._done then
    return
  end
  self._done = true
  status = status or "success"
  if self._transport_cancelled and status == "failed" then
    status, message = "cancel", "cancelled"
  end
  local msg, pct = message or self._msg, status == "success" and 100 or self._percent
  main(function()
    active[self.id] = nil
    if self._au then
      pcall(vim.api.nvim_del_autocmd, self._au)
      self._au = nil
    end
    self:_echo(status, msg, pct, true)
  end)
end

---@return boolean
function Progress:is_done()
  return self._done
end

--- Start a native progress message.
---@param opts? slop.spinner.ProgressOpts
---@return slop.Progress
function M.progress(opts)
  opts = opts or {}
  counter = counter + 1
  local source = opts.source or "slop"
  local self = setmetatable({
    id = ("slop.%s.%d"):format(source:gsub("[^%w_.-]", "_"), counter),
    _opts = opts,
    _done = false,
    _msg = opts.message or "",
    _percent = to_percent(opts.percent),
  }, Progress)
  local msg, pct = self._msg, self._percent
  main(function()
    if self._done then
      return -- finished before this got to run on the main loop
    end
    active[self.id] = self
    if opts.on_cancel then
      local ok, au = pcall(vim.api.nvim_create_autocmd, "Progress", {
        group = require("slop.core.util").augroup("ui.spinner"),
        pattern = "*",
        desc = "slop: progress cancel",
        callback = function(ev)
          local d = ev.data
          -- Progress sources are literal names, including any autocmd pattern characters.
          if ev.match ~= source or type(d) ~= "table" or (d.source and d.source ~= source) then
            return
          end
          if d.id == self.id and d.status == "cancel" then
            M.cancel(self.id)
          end
        end,
      })
      self._au = ok and au or nil
    end
    self:_echo("running", msg, pct, false)
  end)
  return self
end

return M
