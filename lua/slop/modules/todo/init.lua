--- todo: highlight TODO/FIX/HACK/... comments, list them project-wide, jump between them. Replaces
--- todo-comments.nvim. See :h slop-todo.txt.
---
--- init.lua stays cheap: only the pure keyword tables are required up front; render and search load on use.
local keywords = require("slop.modules.todo.keywords")

local state = {
  cfg = nil, ---@type table?
  kw = nil, ---@type slop.todo.Keywords?
}

local function render()
  return require("slop.modules.todo.render")
end

local function log()
  return require("slop.core.log").scope("todo")
end

local function ready()
  if not state.cfg then
    require("slop").load("todo")
  end
  return state.cfg ~= nil
end

local function compile(cfg)
  state.cfg = cfg
  state.kw = keywords.compile(cfg)
  keywords.apply_highlights(state.kw, cfg.colors)
end

--- Words selected by a keyword filter, warning about unknown names.
---@param filter? string|string[]
---@return table<string, slop.todo.Group>
local function words_for(filter)
  local words, unknown = keywords.select(assert(state.kw), keywords.parse_filter(filter))
  if #unknown > 0 then
    log().notify("unknown keyword(s): " .. table.concat(unknown, ", "), vim.log.levels.WARN)
  end
  return words
end

-- API ------------------------------------------------------------------------------------------

local api = {}

---@class slop.todo.ListOpts: slop.todo.SearchOpts
---@field keywords? string|string[]   "TODO,FIX" or { "TODO", "FIX" }; a group name includes its aliases
---@field open? boolean               qf(): open the quickfix window (default true)

--- Search the project (async); `cb(results, err?)` runs on the main loop. Returns a handle whose `cancel()` stops
--- the search (its process is killed, `cb` is not called).
---@param opts? slop.todo.ListOpts
---@param cb fun(results: slop.todo.Result[], err?: string)
---@return slop.todo.Search?
function api.search(opts, cb)
  if not ready() then
    cb({}, "todo is not loaded")
    return nil
  end
  opts = opts or {}
  return require("slop.modules.todo.search").run(opts, words_for(opts.keywords), cb, state.cfg.search)
end

local function search_error(err)
  local no_git = err == require("slop.modules.todo.search").NO_WORKTREE
  log().notify(err, no_git and vim.log.levels.WARN or vim.log.levels.ERROR)
end

local SLICE_MS = 8
local QF_BATCH = 1000 -- items added to the quickfix list per call

--- Run `fn(i)` for i = 1..n, then `done()`, on the main loop and in slices of SLICE_MS per tick: redacting and
--- formatting tens of thousands of results takes over a second.
---@param n integer
---@param fn fun(i: integer)
---@param done fun()
---@param stop? fun(): boolean  give up (the list is no longer wanted)
local function sliced(n, fn, done, stop)
  local i = 0
  local function step()
    if stop and stop() then
      return
    end
    local deadline = vim.uv.hrtime() + SLICE_MS * 1e6
    while i < n do
      i = i + 1
      fn(i)
      if i < n and vim.uv.hrtime() >= deadline then
        -- Chained vim.schedule calls can drain in one turn, starving timers and editor input.
        vim.defer_fn(step, 1)
        return
      end
    end
    done()
  end
  step()
end

local DISPLAY_BYTES = 512

--- Clip only after redaction: a token crossing the limit must still be detected. Never copy a long suffix.
local function excerpt(line, start)
  local first = line:find("%S", start)
  if not first then
    return ""
  end
  local cut = first + DISPLAY_BYTES
  if cut > #line then
    return vim.trim(line:sub(first))
  end
  return line:sub(first, cut - 1 + vim.str_utf_start(line, cut)) .. "…"
end

--- A redaction can move a keyword. Pair occurrences in order, even when a line repeats the same keyword.
--- Missing occurrences (including a fully blocked file) fall back to the redacted line.
local function redacted_offsets(line, red)
  local words = state.kw and state.kw.by_word or {}
  local starts, offsets = {}, {}
  keywords.scan(line, words, function(col, _, w)
    starts[w] = starts[w] or { next = 1 }
    table.insert(starts[w], col)
  end)
  keywords.scan(red, words, function(_, after, w)
    local cols = starts[w]
    if cols and cols[cols.next] then
      offsets[cols[cols.next]] = after
      cols.next = cols.next + 1
    end
  end)
  return offsets
end

local PREVIEW_MAX = 1024 * 1024 -- bytes read in full: what the search reads (`search.args` can raise rg's limit)
local PREVIEW_TAIL = 200 -- lines read below the todo of a bigger file

---@class slop.todo.RedactedFile
---@field path string
---@field stat table
---@field generation integer
---@field lines string[]
---@field source? string[]  only for verifying search hits; never passed to the picker

--- Read from the first line so providers can follow multiline assignments. The list keeps at most one
--- file's source to verify that a search hit still names the same text. The preview caches only safe lines.
---@param r slop.todo.Result
---@param cached? slop.todo.RedactedFile
---@param verify? boolean
---@return slop.todo.RedactedFile?, string?
local function redacted_file(r, cached, verify)
  local stat = vim.uv.fs_stat(r.path)
  if not stat or stat.type ~= "file" then
    return nil
  end
  local secrets = require("slop.core.secrets")
  local old = cached and cached.stat
  if
    cached
    and cached.path == r.path
    and cached.generation == secrets.generation()
    and old.dev == stat.dev
    and old.ino == stat.ino
    and old.size == stat.size
    and vim.deep_equal(old.mtime, stat.mtime)
    and vim.deep_equal(old.ctime, stat.ctime)
  then
    return cached
  end
  local big = stat.size > PREVIEW_MAX
  if big and verify then
    return nil -- no full context within the search budget: keep the placeholder
  end
  local ok, lines
  if big then
    ok, lines = pcall(vim.fn.readfile, r.path, "", r.lnum + PREVIEW_TAIL)
  else
    ok, lines = pcall(vim.fn.readfile, r.path)
  end
  if not ok then
    return nil, ("(%s)"):format((tostring(lines):gsub("^Vim:", "")))
  end
  for i, l in ipairs(lines) do
    if l:find("\n", 1, true) then
      lines[i] = (l:gsub("\n", "\0")) -- readfile() spells NUL "\n", a buffer line "\0"
    end
  end
  local red = secrets.redact_lines(r.path, lines, 0)
  return {
    path = r.path,
    stat = stat,
    generation = secrets.generation(),
    lines = red,
    source = verify and lines or nil,
  }
end

--- Results are sorted by path, line and column. One line of state suffices for a whole list, including
--- when consecutive hits on a long line are formatted in different main-loop slices.
local function display()
  local secrets = require("slop.core.secrets")
  local last, generation, red, offsets, text, context
  return function(r, message)
    if not last or last.path ~= r.path or last.lnum ~= r.lnum or generation ~= secrets.generation() then
      if context and (context.path ~= r.path or generation ~= secrets.generation()) then
        context = nil
      end
      red = secrets.redact_lines(r.path, { r.line }, r.lnum - 1)[1]
      if r.lnum > 1 and red == secrets.placeholder() and not secrets.is_blocked(r.path) then
        -- Cloak conservatively hides detached shell lines. Only accept the fully redacted file's
        -- version of this exact row; changed, absent or unreadable rows stay hidden.
        context = redacted_file(r, context, true)
        if context and context.source[r.lnum] == r.line then
          red = context.lines[r.lnum] or red
        end
      end
      last, generation, offsets, text = r, secrets.generation(), nil, nil
    end
    if not message then
      text = text or excerpt(red, 1)
      return text
    end
    if red == r.line then
      return excerpt(keywords.message_source(r))
    end
    offsets = offsets or redacted_offsets(r.line, red)
    return excerpt(red, offsets[r.col] or 1)
  end
end

--- The picker asks for every item at once. Cache the chunks prepared in slices for this opening.
local function formatter(root)
  local secrets = require("slop.core.secrets")
  local shown, cache, generation = display(), {}, secrets.generation()
  return function(r)
    if generation ~= secrets.generation() then
      cache, generation = {}, secrets.generation()
    end
    if cache[r] then
      return cache[r]
    end
    local g = state.kw and state.kw.groups[r.group]
    local hl = g and g.hl or "Comment"
    local rel = require("slop.modules.todo.search").relative(root, r.path) or vim.fn.fnamemodify(r.path, ":~")
    local message = shown(r, true)
    generation = secrets.generation() -- the first redaction can load providers
    cache[r] = {
      { (g and g.icon ~= "" and g.icon or "") .. r.keyword, hl },
      { " " },
      { ("%s:%d"):format(rel, r.lnum), "SlopDim" },
      { " " .. message },
    }
    return cache[r]
  end
end

local previewed ---@type slop.todo.RedactedFile?

--- Preview of a result: the file's text redacted like the list (the picker would show the file as it is on disk,
--- the secret the list hides included; every line of a blocked file is the placeholder).
---@param r slop.todo.Result
---@return slop.picker.Preview
local function preview(r)
  local p, err = redacted_file(r, previewed)
  if not p then
    return { lines = { err or "(file unavailable)" } }
  end
  previewed = p.stat.size <= PREVIEW_MAX and p or nil
  return { lines = p.lines, path = r.path, lnum = r.lnum }
end

---@param r slop.todo.Result
---@param action? string
local function open(r, action)
  local cmd = ({ vsplit = "vsplit", split = "split", tab = "tabedit" })[action or ""] or "edit"
  if cmd == "edit" then
    local ok, err = require("slop.core.util").focus_file_window()
    if not ok then
      return log().notify(err or "could not open a file window", vim.log.levels.ERROR)
    end
  end
  if vim.fs.normalize(vim.api.nvim_buf_get_name(0), { expand_env = false }) ~= r.path or cmd ~= "edit" then
    -- The path is an argument, never part of an Ex command line: a file name may hold a line break with a command
    -- after it ("x\nlua ..."), and fnameescape() does not stop that line from running.
    -- E37 ('nohidden' + modified buffer), E325 (swap file, "Abort"): an error message, not an exception from the
    -- picker's scheduled callback
    local ok, err = pcall(vim.cmd[cmd], { args = { r.path }, magic = { file = false, bar = false } })
    if not ok then
      local msg = tostring(err)
      log().notify(msg:match("E%d+: .*$") or msg, vim.log.levels.ERROR)
      return
    end
  end
  vim.cmd("normal! m'")
  pcall(vim.api.nvim_win_set_cursor, 0, { r.lnum, r.col - 1 })
  vim.cmd("normal! zv")
end

--- Pick a todo of the project (core.ui.picker) and jump to it.
---@param opts? slop.todo.ListOpts
function api.list(opts)
  if not ready() then
    return
  end
  opts = opts or {}
  local root = require("slop.modules.todo.search").root(opts.root)
  local o = vim.tbl_extend("force", opts, { root = root })
  local active ---@type {search?: slop.todo.Search}?
  local format
  local function close()
    if active and active.search then
      active.search.cancel()
    end
    active = nil
  end
  require("slop.core.ui.picker").pick(function(cb)
    -- fzf-lua resume calls the producer again. Retire the previous search and any unfinished formatting.
    close()
    local opening = {}
    active, format = opening, formatter(root)
    opening.search = api.search(o, function(results, err)
      if active ~= opening then
        return
      end
      if err then
        search_error(err)
      end
      -- the picker formats every item at once when it gets them: have that done before, a slice at a time
      sliced(#results, function(i)
        format(results[i])
      end, function()
        cb(results)
      end, function()
        return active ~= opening
      end)
    end)
  end, {
    prompt = "Todo",
    title = "Todo text matches",
    format = function(r)
      return format(r)
    end,
    preview = preview,
    actions = { ["<C-v>"] = "vsplit", ["<C-s>"] = "split", ["<C-t>"] = "tab" },
    on_select = function(r, action)
      -- closed (picked or cancelled): a search that is still running has nobody to report to
      close()
      if r then
        open(r, action)
      end
    end,
  })
end

--- Put the project's todos in the quickfix list (and open it unless opts.open == false).
---@param opts? slop.todo.ListOpts
---@return slop.todo.Search?
function api.qf(opts)
  opts = opts or {}
  local search
  search = api.search(opts, function(results, err)
    if err then
      return search_error(err)
    end
    -- the list is made with the first batch and grows by its id (the user may make another one meanwhile): one
    -- setqflist() of tens of thousands of items blocks for a few 100 ms
    local id ---@type integer?
    local batch = {}
    local shown = display()
    local function flush()
      if not id then
        vim.fn.setqflist({}, " ", { title = "slop todo", items = batch })
        id = vim.fn.getqflist({ id = 0 }).id
      elseif #batch > 0 then
        vim.fn.setqflist({}, "a", { id = id, items = batch })
      end
      batch = {}
    end
    sliced(#results, function(i)
      local r = results[i]
      batch[#batch + 1] = { filename = r.path, lnum = r.lnum, col = r.col, text = shown(r) }
      if #batch >= QF_BATCH then
        flush()
      end
    end, function()
      flush()
      if #results == 0 then
        log().notify("no todo comments found", vim.log.levels.INFO)
      elseif opts.open ~= false then
        vim.cmd("botright copen")
      end
    end, function()
      return search and search.cancelled
    end)
  end)
  return search
end

---@class slop.todo.JumpOpts
---@field keywords? string|string[]
---@field wrap? boolean    default 'wrapscan'
---@field count? integer   default v:count1

---@param dir 1|-1
---@param opts? slop.todo.JumpOpts
---@return boolean jumped
local function jump(dir, opts)
  if not ready() then
    return false
  end
  opts = opts or {}
  local words = words_for(opts.keywords)
  local wrap = opts.wrap
  if wrap == nil then
    wrap = vim.o.wrapscan
  end
  local buf = vim.api.nvim_get_current_buf()
  local cur = vim.api.nvim_win_get_cursor(0)
  local pos = { cur[1] - 1, cur[2] }
  local found
  for _ = 1, math.max(opts.count or vim.v.count1, 1) do
    local p = render().find(buf, found or pos, dir, words, wrap)
    if not p then
      break
    end
    found = p
  end
  if not found then
    log().notify("no more todo comments to jump to", vim.log.levels.INFO)
    return false
  end
  vim.cmd("normal! m'")
  vim.api.nvim_win_set_cursor(0, { found[1] + 1, found[2] })
  vim.cmd("normal! zv")
  return true
end

--- Jump to the next todo comment of the buffer.
---@param opts? slop.todo.JumpOpts
---@return boolean jumped
function api.jump_next(opts)
  return jump(1, opts)
end

--- Jump to the previous todo comment of the buffer.
---@param opts? slop.todo.JumpOpts
---@return boolean jumped
function api.jump_prev(opts)
  return jump(-1, opts)
end

--- Toggle highlights and signs (all buffers).
function api.toggle()
  if ready() then
    render().set_enabled(not render().is_enabled())
  end
end

function api.enable()
  if ready() then
    render().set_enabled(true)
  end
end

function api.disable()
  if ready() then
    render().set_enabled(false)
  end
end

---@return boolean
function api.is_enabled()
  return state.cfg ~= nil and render().is_enabled()
end

--- Compiled keyword groups (after setup).
---@return slop.todo.Keywords?
function api.keywords()
  ready()
  return state.kw
end

-- Spec -----------------------------------------------------------------------------------------

local function complete_keywords(lead)
  local prefix = lead:match("^keywords=") or ""
  lead = lead:sub(#prefix + 1)
  local names = {}
  local kw = state.kw or keywords.compile(require("slop.config").get("todo"))
  for w in pairs(kw.by_word) do
    names[#names + 1] = w
  end
  -- complete the last item of a comma list: "TODO,FI" -> "TODO,FIX"
  local head, tail = lead:match("^(.*,)([^,]*)$")
  head, tail = head or "", tail or lead
  return vim.tbl_map(function(n)
    return prefix .. head .. n
  end, require("slop.core.util").complete_prefix(names, tail))
end

local function complete_search(lead)
  local names = complete_keywords(lead)
  vim.list_extend(names, require("slop.core.util").complete_prefix({ "author=", "changed" }, lead))
  return names
end

--- Project filters are separate arguments. `keywords=changed` still selects a custom keyword named "changed".
local function project_command(run)
  return function(args)
    local opts = { keywords = {} }
    for _, arg in ipairs(args) do
      if arg == "changed" then
        opts.changed = true
      elseif vim.startswith(arg, "author=") then
        opts.author = arg:sub(8)
        if opts.author == "" then
          return log().notify("author= needs a name", vim.log.levels.WARN)
        end
      else
        table.insert(opts.keywords, arg)
      end
    end
    run(opts)
  end
end

local HL = keywords.highlights

---@type slop.ModuleSpec
return {
  name = "todo",
  description = "Highlight, list and jump between TODO/FIX/HACK/... comments",
  defaults = {
    enabled = true,
    signs = true, -- sign column icons (per keyword: keywords.X.signs = false)
    sign_priority = 8,
    keywords = vim.deepcopy(keywords.defaults), -- add your own; `NAME = false` removes a default group
    colors = vim.deepcopy(keywords.colors), -- color name -> highlight group(s) / "#hex", first existing wins
    highlight = {
      keyword = "wide", -- "wide" | "bg" | "fg" | false: keyword badge (wide = one extra cell each side)
      after = "fg", -- "fg" | false: rest of the comment in the group color
      multiline = true, -- continue onto following comment lines indented past the keyword
      multiline_context = 10, -- max continuation lines
      comments_only = true, -- treesitter comment check (else a 'commentstring' heuristic)
      max_line_len = 400, -- skip longer lines
      exclude = {}, -- filetypes never highlighted
    },
    max_filesize = 1024 * 1024, -- bytes; larger buffers are not highlighted (false = no limit)
    search = {
      backend = "auto", -- "auto" (rg > git grep > lua) | "rg" | "git" | "lua"
      args = {}, -- extra rg arguments, e.g. { "--hidden", "--glob=!.git" }
    },
    keymaps = { list = "<leader>xt", next = false, prev = false },
  },
  open_keys = { "keywords", "colors" },
  schema = function(cfg, check)
    check("signs", cfg.signs, "boolean")
    check("sign_priority", cfg.sign_priority, "number")
    check("colors", cfg.colors, "table")
    check("highlight", cfg.highlight, "table")
    local hc = type(cfg.highlight) == "table" and cfg.highlight or {}
    check("highlight.keyword", hc.keyword, function(v)
      return v == false or v == "wide" or v == "bg" or v == "fg"
    end, false, "'wide'|'bg'|'fg'|false")
    check("highlight.after", hc.after, function(v)
      return v == false or v == "fg"
    end, false, "'fg'|false")
    check("highlight.multiline", hc.multiline, "boolean")
    check("highlight.multiline_context", hc.multiline_context, "number")
    check("highlight.comments_only", hc.comments_only, "boolean")
    check("highlight.max_line_len", hc.max_line_len, "number")
    check("highlight.exclude", hc.exclude, "table")
    check("max_filesize", cfg.max_filesize, function(v)
      return v == false or type(v) == "number"
    end, false, "number or false")
    check("search", cfg.search, "table")
    local sc = type(cfg.search) == "table" and cfg.search or {}
    check("search.backend", sc.backend, function(v)
      return v == "auto" or v == "rg" or v == "git" or v == "lua"
    end, false, "'auto'|'rg'|'git'|'lua'")
    check("search.args", sc.args, "table")
    local errs = vim.list_extend(keywords.validate(cfg.keywords), keywords.validate_colors(cfg.colors))
    if #errs > 0 then
      error("todo." .. table.concat(errs, "\n  todo."), 0)
    end
  end,
  setup = function(cfg)
    compile(cfg)
    render().start(cfg, state.kw)
    local group = require("slop.core.util").augroup("todo")
    vim.api.nvim_create_autocmd("ColorScheme", {
      group = group,
      desc = "slop: todo highlight colors",
      callback = function()
        if state.kw and state.cfg then
          keywords.apply_highlights(state.kw, state.cfg.colors)
        end
      end,
    })
    vim.api.nvim_create_autocmd("User", {
      group = group,
      pattern = "SlopConfigChanged",
      desc = "slop: todo live reconfig",
      callback = function()
        local config = require("slop.config")
        local new = config.get("todo")
        if new.enabled and #config.errors("todo") == 0 and state.cfg then
          compile(new)
          render().reconfigure(new, state.kw)
        end
      end,
    })
  end,
  teardown = function()
    render().stop()
    pcall(vim.api.nvim_del_augroup_by_name, "slop.todo")
    state.cfg, state.kw, previewed = nil, nil, nil
  end,
  commands = {
    list = {
      desc = "pick a project match [KEYWORDS,...] [author=NAME] [changed]",
      default = true,
      impl = project_command(api.list),
      complete = complete_search,
    },
    qf = {
      desc = "project matches in quickfix [KEYWORDS,...] [author=NAME] [changed]",
      impl = project_command(api.qf),
      complete = complete_search,
    },
    next = {
      desc = "jump to the next todo [KEYWORDS,...]",
      impl = function(args)
        api.jump_next({ keywords = args, count = 1 })
      end,
      complete = complete_keywords,
    },
    prev = {
      desc = "jump to the previous todo [KEYWORDS,...]",
      impl = function(args)
        api.jump_prev({ keywords = args, count = 1 })
      end,
      complete = complete_keywords,
    },
    toggle = {
      desc = "toggle todo highlights",
      impl = function()
        api.toggle()
      end,
    },
    enable = {
      desc = "show todo highlights",
      impl = function()
        api.enable()
      end,
    },
    disable = {
      desc = "hide todo highlights",
      impl = function()
        api.disable()
      end,
    },
  },
  keymaps = {
    list = {
      mode = "n",
      desc = "todo list",
      rhs = function()
        api.list()
      end,
    },
    next = {
      mode = "n",
      desc = "next todo comment",
      rhs = function()
        api.jump_next()
      end,
    },
    prev = {
      mode = "n",
      desc = "previous todo comment",
      rhs = function()
        api.jump_prev()
      end,
    },
  },
  highlights = HL,
  health = function()
    local cfg = require("slop.config").get("todo")
    local errs = keywords.validate(cfg.keywords)
    if #errs == 0 then
      local kw = keywords.compile(cfg)
      local n = 0
      for _ in pairs(kw.by_word) do
        n = n + 1
      end
      vim.health.ok(("%d keyword group(s), %d keyword(s): %s"):format(#kw.order, n, table.concat(kw.order, " ")))
    else
      for _, e in ipairs(errs) do
        vim.health.error(e)
      end
    end
    local backend = require("slop.modules.todo.search").backend(cfg.search.backend, vim.fn.getcwd())
    if backend == "rg" then
      vim.health.ok("project search: rg")
    elseif backend == "git" then
      vim.health.ok("project search: git grep (install ripgrep for non-git projects)")
    else
      vim.health.warn("project search: Lua fallback (slow on big trees); install ripgrep")
    end
    vim.health.info(
      ("highlights: keyword=%s, after=%s, comments_only=%s (treesitter, else 'commentstring'), signs=%s"):format(
        tostring(cfg.highlight.keyword),
        tostring(cfg.highlight.after),
        tostring(cfg.highlight.comments_only),
        tostring(cfg.signs)
      )
    )
    if package.loaded["todo-comments"] or vim.fn.exists(":TodoQuickFix") == 2 then
      vim.health.warn("todo-comments.nvim is also installed: remove it (double highlights and signs)")
    end
  end,
  api = api,
}
