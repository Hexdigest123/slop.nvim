--- Module keymaps.
---
--- A module declares `spec.keymaps` as a table (or `fun(cfg): table`) of name -> slop.KeymapSpec.
--- The lhs always comes from config: `cfg.keymaps[<name>]` (dotted names reach nested tables, e.g.
--- "diff.accept" -> cfg.keymaps.diff.accept). Setting it to `false` disables that keymap.
---
--- Kinds (each also gets a global `<Plug>(slop-<module>-<name>)`, the way to map it yourself):
---   * global (default): `<Plug>(slop-<module>-<name>)` + lhs -> <Plug> (only if lhs is free and the user
---     has not mapped the <Plug> themselves). Global keymaps listed in the manifest are created at startup by
---     plugin/slop.lua; the rest when the module loads.
---   * `ft = { ... }`: buffer-local in buffers of those filetypes (applied on FileType + already-open buffers).
---   * `buffer = true`: buffer-local, created only when the module calls `keymaps.apply_buf(module, buf)`.
---   * `fallthrough = true` (insert-mode style): rhs returning `false` falls through to the mapping the lhs had
---     before (the user's own, or a plugin's) or to the native key. Mapped directly on the lhs; the rhs gets the
---     lhs as its argument. Its `<Plug>` runs the handler (without argument) and does nothing when it returns
---     false. Applied again, the mapping is kept as it is (refresh() follows changed keys).
---
--- Handlers installed by apply() only run while their module is loaded and enabled: mappings outlive
--- `:Slop modules disable` and failed setups, and must not keep running a torn-down module.
---
--- Rules: never bind <Tab> by default; `desc` is required (shown with a "slop: " prefix).
---@class slop.keymaps
local M = {}

local api = vim.api

---@class slop.KeymapSpec
---@field mode string|string[]       Mode(s), e.g. "n", { "n", "x" }, "i", "t".
---@field rhs (fun(): any)|string     Handler (module is loaded when it runs). For expr maps, returns keys.
---@field desc string                Required.
---@field lhs? string                Default lhs when cfg.keymaps has no entry for this name (rare; prefer config).
---@field expr? boolean
---@field buffer? boolean            Buffer-local; module applies it with keymaps.apply_buf().
---@field ft? string[]               Buffer-local in these filetypes.
---@field fallthrough? boolean       rhs returning false falls through to the previous mapping / native key.
---@field nowait? boolean
---@field silent? boolean            default true

---@class slop.ResolvedKeymap
---@field module string
---@field name string
---@field lhs string|false
---@field key string|false            raw keys when resolved, before a possible leader change
---@field modes string[]
---@field spec slop.KeymapSpec
---@field plug string
---@field plugs? table<string, function|string>  installed <Plug> rhs per mode
---@field locals? table<integer, table<string, {key?: string, rhs?: function|string}>>  nil rhs while suspended

local applied = {} ---@type table<string, {mode: string, lhs: string, rhs: string}[]>  global maps per module
local resolved = {} ---@type table<string, slop.ResolvedKeymap[]>
local local_autocmds = {} ---@type table<string, integer[]>  buffer keymap autocmds per module
local module_maps = {} ---@type table<string, table<string, slop.keymaps.Fallthrough>>  by module, then name/mode/buffer

--- `<Plug>(slop-<module>-<name>)`; "_" and "." become "-".
---@param module string
---@param name string
---@return string
function M.plug(module, name)
  return ("<Plug>(slop-%s-%s)"):format(module, (name:gsub("[_.]", "-")))
end

-- Multiple messages during BufReadPost can stop startup at a hit-enter
-- prompt. Report explicit conflicts once, together, after startup.
local conflicts, warned = {}, {}
function M.warn_conflict(mode, lhs, plug)
  local detail = ("%s %s already mapped; use %s"):format(mode, lhs, plug)
  if warned[detail] then
    return
  end
  warned[detail] = true
  conflicts[#conflicts + 1] = detail
  if #conflicts == 1 then
    vim.schedule(function()
      local batch = conflicts
      conflicts = {}
      local message = "slop: " .. batch[1]
      if #batch > 1 or vim.fn.strdisplaywidth(message) > vim.o.columns - 15 then
        local log = require("slop.core.log").scope("keymaps")
        for _, item in ipairs(batch) do
          log.info("%s", item)
        end
        message = ("slop: %d key conflict(s); see :Slop log"):format(#batch)
      end
      vim.notify_once(message, vim.log.levels.WARN)
    end)
  end
end

local function modes(m)
  return type(m) == "table" and m or { m }
end

--- Resolve a module's keymaps against its config.
---@param module string
---@param spec slop.ModuleSpec
---@param cfg table
---@return slop.ResolvedKeymap[]
function M.resolve(module, spec, cfg)
  local km = spec.keymaps
  if type(km) == "function" then
    km = km(cfg)
  end
  local out = {}
  for name, definition in pairs(km or {}) do
    -- A keymaps(cfg) function may reuse and edit a table between calls.
    -- Keep the actual modes, handler and scope of the installed mapping.
    local k = vim.deepcopy(definition)
    local lhs = require("slop.core.util").tbl_get(cfg.keymaps or {}, name)
    if lhs == nil then
      lhs = k.lhs
    end
    if type(lhs) ~= "string" or lhs == "" then
      lhs = false
    end
    out[#out + 1] = {
      module = module,
      name = name,
      lhs = lhs,
      key = lhs and vim.keycode(lhs) or false,
      modes = modes(k.mode),
      spec = k,
      plug = M.plug(module, name),
    }
  end
  table.sort(out, function(a, b)
    return a.name < b.name
  end)
  return out
end

--- vim.keymap.set wrapper: requires desc, prefixes it with "slop: ", silent by default.
---@param mode string|string[]
---@param lhs string
---@param rhs string|function
---@param opts {desc: string, buf?: integer, expr?: boolean, nowait?: boolean, silent?: boolean, remap?: boolean}
function M.set(mode, lhs, rhs, opts)
  assert(opts and type(opts.desc) == "string" and opts.desc ~= "", "slop: keymaps.set requires opts.desc")
  local desc = vim.startswith(opts.desc, "slop: ") and opts.desc or ("slop: " .. opts.desc)
  vim.keymap.set(mode, lhs, rhs, {
    desc = desc,
    buf = opts.buf,
    expr = opts.expr,
    nowait = opts.nowait,
    silent = opts.silent ~= false,
    remap = opts.remap,
  })
end

--- Buffer-local keymap helper (`opts` as for set(), e.g. `nowait = true`).
---@param buf integer
---@param mode string|string[]
---@param lhs string
---@param rhs string|function
---@param opts {desc: string, expr?: boolean, nowait?: boolean, silent?: boolean}
function M.set_buf(buf, mode, lhs, rhs, opts)
  opts = vim.tbl_extend("force", {}, opts, { buf = buf == 0 and api.nvim_get_current_buf() or buf })
  M.set(mode, lhs, rhs, opts)
end

-- Fall-through ---------------------------------------------------------------------------------

---@class slop.keymaps.Fallthrough     one fall-through mapping
---@field mode string
---@field lhs string
---@field key string                   raw keys of the lhs
---@field buf? integer                 nil: a global mapping
---@field cb? fun()                    the mapped callback
---@field handler fun(lhs: string): boolean?
---@field nowait? boolean
---@field captured? table              the mapping it replaced when it was set (keymap dict)
---@field retired? boolean             replaced by a newer one, or its key was given up: it only passes the key on
---@field name? string                 keymap name, for a module's keymap (apply())

-- The callback holds the map and the map refers back to it. Weak keys alone
-- keep that whole cycle alive in LuaJIT after a buffer has been wiped.
local ours = setmetatable({}, { __mode = "kv" }) ---@type table<function, slop.keymaps.Fallthrough>
local running = {} ---@type table<function, true>  fall-through callbacks handing their key over right now

-- key codes (keycodes.h): a chord is K_SPECIAL KS_MODIFIER <modifier mask> <key>
local K_SPECIAL, KS_MODIFIER = "\128", "\252"
local MOD_ALT, MOD_META = 0x08, 0x10
local TWIN = "<Plug>(slop-fallthrough)"

--- Keys in typeahead format (vim.keycode(), nvim_replace_termcodes()) to the front of the typeahead.
---@param keys string
---@param remap boolean
local function feed(keys, remap)
  api.nvim_feedkeys(keys, remap and "mi" or "ni", false)
end

--- Keys as an <expr> mapping returns them without `replace_keycodes`: special keys are key codes already, the
--- rest is escaped for the typeahead the way Vim does it.
---@param keys string
---@param remap boolean
local function feed_raw(keys, remap)
  api.nvim_feedkeys(keys, remap and "mi" or "ni", true)
end

local function norm(lhs)
  return vim.keycode(lhs)
end

--- A rhs in <> notation (as keymap dicts have it) as typeahead. Not vim.keycode(): that reads its argument as a
--- lhs, where "#1" at the start is <F1>.
---@param rhs string
---@return string
local function termcodes(rhs)
  return api.nvim_replace_termcodes(rhs, false, true, true)
end

--- First mapping of raw keys `key` in `buf` (buffer-local first) or global, except those `skip(m)` rejects.
---@param skip fun(m: table): boolean
local function lookup(mode, key, buf, skip)
  local function find(maps)
    for _, m in ipairs(maps) do
      if norm(m.lhs) == key and not skip(m) then
        return m
      end
    end
  end
  return (buf and find(api.nvim_buf_get_keymap(buf, mode))) or find(api.nvim_get_keymap(mode))
end

--- The mapping of raw keys `key` in one scope: buffer-local in `buf`, or global.
---@param mode string
---@param key string
---@param buf? integer
---@return table?
local function slot(mode, key, buf)
  for _, m in ipairs(buf and api.nvim_buf_get_keymap(buf, mode) or api.nvim_get_keymap(mode)) do
    if norm(m.lhs) == key then
      return m
    end
  end
end

local function handing_over(m)
  return m.callback ~= nil and running[m.callback] ~= nil
end

--- The mapping a pressed fall-through hands over to when it replaced none itself. For a buffer-local one: the
--- global mapping of the key, looked up now (it may be (re)defined later; also a slop fall-through map: a commit
--- message's `<C-y>` hands over to the AI completion's global one), but none that is handing over already.
--- Never the mapping in its own scope: that is the fall-through itself, or a mapping that wraps it. nvim-cmp maps
--- its keys over the mapping it finds and calls that one as its fallback: handed the key back, it would call the
--- fall-through again, without end.
---@param mode string
---@param key string
---@param buf? integer
---@return table?
local function previous(mode, key, buf)
  if not buf then
    return nil
  end
  local m = slot(mode, key, nil)
  return m and not handing_over(m) and m or nil
end

--- Does another mapping (in `buf` or global, not the one with callback `self`) start with raw `key` and go on?
local function continued(mode, key, buf, self)
  local function scan(maps)
    for _, m in ipairs(maps) do
      local k = norm(m.lhs)
      if #k > #key and k:sub(1, #key) == key and m.callback ~= self then
        return true
      end
    end
    return false
  end
  return (buf ~= nil and scan(api.nvim_buf_get_keymap(buf, mode))) or scan(api.nvim_get_keymap(mode))
end

--- The next typed key, in typeahead format like a lhs (getcharstr() gives special keys as key codes). nil when
--- 'timeout' is set and nothing came within 'timeoutlen': Vim stops waiting for a longer mapping then too.
---@return string?
local function next_key()
  local c = ""
  if not vim.o.timeout then
    local ok, k = pcall(vim.fn.getcharstr)
    c = ok and k or "\3"
  else
    vim.wait(vim.o.timeoutlen, function()
      local ok, k = pcall(vim.fn.getcharstr, 0)
      c = ok and k or "\3"
      return c ~= ""
    end, 5)
  end
  if c == "" then
    return nil
  elseif c == "\27" or c == "\3" then
    return c
  end
  return norm(vim.fn.keytrans(c))
end

--- Count and register the key was typed with (Normal and Visual mode), for keys handed over by feeding.
---@return string
local function typed_prefix()
  local mode = vim.fn.mode(1)
  if not mode:match("^[nvV\22]") or mode:match("^no") then
    return ""
  end
  local p = (vim.v.register ~= "" and vim.v.register ~= '"') and ('"' .. vim.v.register) or ""
  return vim.v.count > 0 and (p .. vim.v.count) or p
end

--- The key of a single ALT (META) chord without the modifier (`<M-w>` -> "w", `<A-CR>` -> <CR>), else nil.
---@param key string  raw keys
---@return string?
local function alt_key(key)
  if key:sub(1, 2) ~= K_SPECIAL .. KS_MODIFIER then
    return nil
  end
  local mod, rest = key:byte(3), key:sub(4)
  if mod ~= MOD_ALT and mod ~= MOD_META then
    return nil
  end
  if rest:sub(1, 1) == K_SPECIAL then
    return #rest == 3 and rest or nil -- a special key (<M-F5>)
  end
  local char = rest:gsub("\128\254X", "\128") -- (a K_SPECIAL byte inside the character is escaped)
  return vim.fn.strchars(char) == 1 and rest or nil
end

--- Run the key as if it had no mapping.
---@param key string raw keys captured when the mapping was installed
local function native(key)
  local alt = alt_key(key)
  if alt and api.nvim_get_mode().mode:sub(1, 1) ~= "t" then
    -- |i_META|: a typed ALT chord without a mapping acts like <Esc>{key}, in every mode but Terminal. Vim does
    -- that for typed keys only: fed, the chord would insert its bare key (`<M-w>` types "w").
    feed("\27" .. alt, true)
    return
  end
  feed(typed_prefix() .. key, false)
end

--- Run a mapping that has a string rhs the way Vim does (an <expr> evaluated in its own script, <silent> and
--- <script> honoured): a copy of it under a private <Plug> is fed. Evaluated here and fed as keys, the special
--- keys of an <expr> result came out as text ("\<Down>" typed "kd").
---@param mode string
---@param prev table  keymap dict
local function run_rhs(mode, prev)
  local twin = vim.deepcopy(prev)
  twin.lhs, twin.lhsraw, twin.lhsrawalt = TWIN, norm(TWIN), nil
  twin.buf, twin.buffer = nil, 0
  if pcall(vim.fn.mapset, mode, false, twin) then
    feed(typed_prefix() .. norm(TWIN), true)
    return
  end
  -- (mapset() refused the dict: feed the rhs, which is right for a plain one)
  local remap = prev.noremap ~= 1
  if prev.expr ~= 1 then
    feed(typed_prefix() .. termcodes(prev.rhs), remap)
    return
  end
  -- (the expression is the rhs as Vim stores it: without the <> notation and typeahead escaping of the dict)
  local ok, res = pcall(api.nvim_eval, (termcodes(prev.rhs):gsub("\128\254X", "\128")))
  if ok and type(res) == "string" and res ~= "" then
    if prev.replace_keycodes == 1 then
      feed(typed_prefix() .. termcodes(res), remap)
    else
      feed_raw(typed_prefix() .. res, remap)
    end
  end
end

---@param mode string
---@param prev table?  keymap dict; nil: the native key
---@param key string
local function run_previous(mode, prev, key)
  if not prev then
    native(key)
  elseif prev.callback then
    local res = prev.callback()
    if prev.expr == 1 and type(res) == "string" and res ~= "" then
      -- as Vim treats an <expr> result: <> notation only with replace_keycodes, else the keys are key codes
      local remap = prev.noremap ~= 1
      if prev.replace_keycodes == 1 then
        feed(typed_prefix() .. termcodes(res), remap)
      else
        feed_raw(typed_prefix() .. res, remap)
      end
    end
  elseif prev.rhs and prev.rhs ~= "" then
    run_rhs(mode, prev)
  end
  -- (an empty rhs is <Nop>: the key was disabled on purpose, so nothing runs, not even the native key)
end

--- Map `lhs` so that `handler(lhs)` runs first; when it returns `false` the key falls through to the mapping
--- that was there before (kept when this one is set; for a buffer-local one also the key's global mapping,
--- looked up when pressed) or to the native key, with its count. A mapping set over this one later that calls it
--- as its fallback (nvim-cmp) is never handed the key back.
--- With `nowait`, when other mappings go on from `lhs` (a review's buffer-local `gr` and the 0.11+ global `grn`,
--- `grr`, ...) the following keys are read as if this map did not exist: the longest mapping matching them runs,
--- else they are typed natively (`gr{char}`); <Esc>/<C-c> cancels, 'timeoutlen' applies. (Without `nowait` Vim
--- itself has waited for a longer mapping before this one ran.)
--- The handler runs outside textlock (it may edit the buffer).
---@param mode string
---@param lhs string
---@param handler fun(lhs: string): boolean?
---@param opts {desc: string, buf?: integer, nowait?: boolean}
---@return fun() fallback, slop.keymaps.Fallthrough map  fallback: call to perform the fall-through manually
function M.fallthrough(mode, lhs, handler, opts)
  local buf = opts.buf and (opts.buf == 0 and api.nvim_get_current_buf() or opts.buf) or nil
  local key = norm(lhs)
  ---@type slop.keymaps.Fallthrough
  local map = { mode = mode, lhs = lhs, key = key, buf = buf, handler = handler, nowait = opts.nowait }
  -- the mapping this one replaces is kept to hand over to
  local old = slot(mode, key, buf)
  local mine = old and old.callback and ours[old.callback] or nil
  if mine then
    -- its own old version (set again): what that one replaced is still behind this one. The old callback may
    -- live on in a mapping that wraps it: it only passes the key on from now on.
    map.captured = mine.captured
    mine.retired = true
  else
    map.captured = old
  end
  local cb
  local function hand_over()
    local prev = map.captured or previous(mode, key, buf)
    if not (map.nowait and continued(mode, key, buf, cb)) then
      run_previous(mode, prev, key)
      return
    end
    local typed = key
    while continued(mode, typed, buf, cb) do
      local c = next_key()
      if c == "\27" or c == "\3" then
        return -- <Esc> / <C-c>
      elseif not c then
        break
      end
      typed = typed .. c
    end
    -- the longest mapping that matches the start of the keys runs, the rest is typed on (mappings apply)
    for n = #typed, #key + 1, -1 do
      local m = lookup(mode, typed:sub(1, n), buf, handing_over)
      if m then
        if n < #typed then
          feed(typed:sub(n + 1), true)
        end
        run_previous(mode, m, key)
        return
      end
    end
    if #typed > #key then
      feed(typed:sub(#key + 1), true)
    end
    run_previous(mode, prev, key)
  end
  local function fallback()
    if running[cb] then
      -- called back by the mapping the key was handed to (one that wraps this fall-through): no further
      native(key)
      return
    end
    running[cb] = true -- (lookups skip it while the key goes on down the chain)
    local ok, err = pcall(hand_over)
    running[cb] = nil
    if not ok then
      error(err, 0)
    end
  end
  cb = function()
    local res = false ---@type boolean?
    if not map.retired then
      local ok
      ok, res = pcall(map.handler, map.lhs)
      if not ok then
        require("slop.core.log").error("keymap %s: %s", lhs, res)
        res = false
      end
    end
    if res == false then
      fallback()
    end
  end
  map.cb = cb
  ours[cb] = map
  M.set(mode, lhs, cb, { desc = opts.desc, buf = buf, nowait = opts.nowait })
  return fallback, map
end

--- For `expr = true` mappings: returns a function that calls `handler()` and yields `lhs` (the original key)
--- when it returns false, else "". The handler runs under textlock: it must not edit buffers directly
--- (schedule edits, or use keymaps.fallthrough()).
---@param lhs string
---@param handler fun(): boolean?
---@return fun(): string
function M.expr_fallthrough(lhs, handler)
  return function()
    local ok, res = pcall(handler)
    if ok and res ~= false then
      return ""
    end
    return lhs
  end
end

-- Applying module keymaps -----------------------------------------------------------------------

--- `fn` that only runs while the module is loaded and enabled. Otherwise a fall-through key passes the key
--- on (returns false) and any other key goes through registry.run_keymap(), which loads the module (e.g. a
--- failed one after the config was fixed) or says why it can't. Names the registry doesn't know (apply()
--- used directly) are not guarded.
---@param km slop.ResolvedKeymap
---@param fn function
---@param fallthrough? boolean
---@return function
local function guarded(km, fn, fallthrough)
  return function(...)
    local reg = require("slop.core.registry")
    local status = reg.status(km.module)
    if status == "missing" or ((status == "loaded" or status == "loading") and reg.is_enabled(km.module)) then
      return fn(...)
    end
    if fallthrough then
      return false
    end
    return reg.run_keymap(km.module, km.name, { expr = km.spec.expr == true })
  end
end

-- The API reports strings with expanded leaders and canonical key names
-- (<esc> becomes <Esc>, <Nop> becomes ""). Remember that form for removal.
local function installed_rhs(mode, key, buf, rhs)
  if type(rhs) == "function" then
    return rhs
  end
  local m = slot(mode, key, buf)
  return m and m.rhs or rhs
end

--- `<Plug>(slop-<module>-<name>)` for every keymap kind (global, ft, buffer, fallthrough).
---@param km slop.ResolvedKeymap
---@param old? slop.ResolvedKeymap
local function define_plug(km, old)
  local s = km.spec
  local rhs = s.rhs
  if type(rhs) == "function" then
    local handler = rhs
    local fn = handler
    if s.fallthrough then
      -- there is nothing to fall through to behind a <Plug>: `false` (nothing to do) does nothing
      fn = function()
        local ok, err = pcall(handler)
        if not ok then
          require("slop.core.log").error("keymap %s: %s", km.plug, err)
        end
      end
    end
    rhs = guarded(km, fn)
  end
  km.plugs = {}
  for _, mode in ipairs(km.modes) do
    -- unmap() removed our implementation. A replacement installed by the user stays.
    if not (old and vim.tbl_contains(old.modes, mode) and slot(mode, norm(km.plug))) then
      vim.keymap.set(mode, km.plug, rhs, { desc = "slop: " .. s.desc:gsub("^slop: ", ""), expr = s.expr })
      -- A later mode can fail; cleanup must still know about the successful ones.
      km.plugs[mode] = installed_rhs(mode, norm(km.plug), nil, rhs)
    end
  end
end

--- Give up the key of a fall-through: its mapping goes and the one it replaced is back. When another mapping
--- took the key meanwhile that one stays (it may wrap the fall-through, which only passes the key on from now on).
---@param map slop.keymaps.Fallthrough
local function retire(map)
  map.retired = true
  if map.buf and not api.nvim_buf_is_valid(map.buf) then
    return
  end
  local m = slot(map.mode, map.key, map.buf)
  if not (m and m.callback == map.cb) then
    return
  end
  pcall(vim.keymap.del, map.mode, m.lhs, { buf = map.buf })
  if map.captured then
    pcall(api.nvim_buf_call, map.buf or api.nvim_get_current_buf(), function()
      vim.fn.mapset(map.mode, false, map.captured)
    end)
  end
end

local function map_id(km, mode, buf)
  return ("%s\0%s\0%d"):format(km.name, mode, buf or 0)
end

local function release_local(km, buf)
  for mode, owned in pairs(km.locals[buf]) do
    if owned.rhs then
      local m = api.nvim_buf_is_valid(buf) and slot(mode, owned.key, buf)
      if m and (m.callback or m.rhs) == owned.rhs then
        vim.keymap.del(mode, m.lhs, { buf = buf })
        owned.rhs = nil
      else
        km.locals[buf][mode] = nil -- never restore a mapping that was taken over
      end
    end
  end
end

local function apply_local(km, buf, restore)
  if buf then
    -- Keep track of where apply_buf() was requested even when a key is
    -- temporarily disabled. A later refresh doesn't rerun module setup.
    km.locals = km.locals or {}
    km.locals[buf] = km.locals[buf] or {}
    if not km.lhs or km.spec.fallthrough then
      for _, mode in ipairs(km.modes) do
        if not restore or restore[mode] then
          km.locals[buf][mode] = {}
        end
      end
    end
  end
  if not km.lhs then
    return
  end
  local rhs = km.spec.rhs
  for _, mode in ipairs(km.modes) do
    if km.spec.fallthrough then
      local handler = guarded(km, rhs --[[@as fun(): boolean?]], true)
      local maps = module_maps[km.module] or {}
      module_maps[km.module] = maps
      local id = map_id(km, mode, buf)
      local old = maps[id]
      local current = old and not old.retired and old.key == km.key and slot(mode, old.key, buf)
      local opts = { desc = km.spec.desc, buf = buf, nowait = km.spec.nowait }
      if current then
        -- applied again (the module enabled again, setup() run again): the mapping stays, with what it replaced
        -- behind it. Set anew it would take a mapping that wraps it (nvim-cmp's) for the one it replaces.
        old.handler, old.lhs, old.nowait = handler, km.lhs, opts.nowait
        if current.callback == old.cb then
          M.set(mode, km.lhs, old.cb, opts)
        end
      else
        if old then
          retire(old)
        end
        local _, map = M.fallthrough(mode, km.lhs, handler, opts)
        map.name = km.name
        maps[id] = map
      end
    elseif not restore or (restore[mode] and not slot(mode, norm(km.lhs), buf)) then
      local handler = type(rhs) == "function" and guarded(km, rhs) or rhs
      M.set(mode, km.lhs, handler, {
        desc = km.spec.desc,
        buf = buf,
        expr = km.spec.expr,
        nowait = km.spec.nowait,
        silent = km.spec.silent,
      })
      local key = norm(km.lhs)
      km.locals[buf][mode] = { key = key, rhs = installed_rhs(mode, key, buf, handler) }
    end
  end
end

--- Give up owned keys, retaining the per-buffer requests and fall-through
--- chains for the next install. Only a temporary disable needs lazy stubs.
local function unmap(module, clear_plugs)
  for _, m in ipairs(applied[module] or {}) do
    local cur = slot(m.mode, norm(m.lhs))
    if cur and cur.rhs == m.rhs then
      pcall(vim.keymap.del, m.mode, m.lhs)
    end
  end
  applied[module] = nil
  M.suspend(module, clear_plugs)
  for _, id in ipairs(local_autocmds[module] or {}) do
    pcall(api.nvim_del_autocmd, id)
  end
  local_autocmds[module] = nil
end

local function scope(spec)
  return spec.ft and "ft" or spec.buffer and "buffer" or "global"
end

---@param module string
---@param list slop.ResolvedKeymap[]
---@param opts? {skip_lhs?: table<string, boolean>}  names whose lhs plugin/slop.lua already manages
---@return slop.ResolvedKeymap[]
local function install(module, list, opts)
  opts = opts or {}
  -- Refreshing keys or re-enabling a module without teardown does not call
  -- setup() again. Restore only the buffers where it had called apply_buf().
  local previous, restore = {}, false
  if resolved[module] then
    unmap(module, true)
    local registry = require("slop.core.registry")
    restore = registry.is_loaded(module) or registry.status(module) == "missing"
    for _, old in ipairs(resolved[module]) do
      previous[old.name] = old
    end
  end
  resolved[module] = list
  applied[module] = {}
  local ids = {}
  local_autocmds[module] = ids
  for _, km in ipairs(list) do
    if km.spec.buffer or (km.lhs and km.spec.ft) then
      ids[1] = api.nvim_create_autocmd("BufWipeout", {
        group = require("slop.core.util").augroup(module),
        desc = "slop: forget " .. module .. " buffer keymaps",
        callback = function(ev)
          local buf = ev.buf
          vim.schedule(function()
            if not api.nvim_buf_is_valid(buf) then -- a rename also fires BufWipeout
              for _, entry in ipairs(list) do
                if entry.locals then
                  entry.locals[buf] = nil
                end
              end
              for id, map in pairs(module_maps[module] or {}) do
                if map.buf == buf then
                  module_maps[module][id] = nil
                end
              end
            end
          end)
        end,
      })
      break
    end
  end
  -- nor keep the fall-through maps of keys that changed or were turned off
  local wanted = {}
  for _, km in ipairs(list) do
    local old = previous[km.name]
    if km.spec.fallthrough and km.lhs and old and scope(km.spec) == scope(old.spec) then
      for _, mode in ipairs(km.modes) do
        wanted[km.name .. "\0" .. mode] = km
      end
    end
  end
  for id, map in pairs(module_maps[module] or {}) do
    local km = wanted[map.name .. "\0" .. map.mode]
    if map.buf and not api.nvim_buf_is_valid(map.buf) then
      module_maps[module][id] = nil
    elseif
      not km
      or km.key ~= map.key
      or (map.buf and km.spec.ft and not vim.tbl_contains(km.spec.ft, vim.bo[map.buf].filetype))
    then
      retire(map)
      module_maps[module][id] = nil
    end
  end
  for _, km in ipairs(list) do
    local s = km.spec
    local old = previous[km.name]
    local buffers = {}
    if restore and old and old.locals and scope(old.spec) == scope(s) then
      buffers = old.locals
      -- A dynamic spec can add a mode while keeping the same key.
      for _, mode in ipairs(km.modes) do
        if not vim.tbl_contains(old.modes, mode) then
          for _, maps in pairs(buffers) do
            maps[mode] = {}
          end
        end
      end
    end
    define_plug(km, old)
    if s.ft then
      if km.lhs then
        local function sync_filetype(buf, previous)
          if vim.tbl_contains(s.ft, vim.bo[buf].filetype) then
            if not (km.locals and km.locals[buf]) then
              apply_local(km, buf, previous)
            end
          elseif km.locals and km.locals[buf] then
            release_local(km, buf)
            km.locals[buf] = nil
            for _, mode in ipairs(km.modes) do
              local id = map_id(km, mode, buf)
              local maps = module_maps[module]
              if maps and maps[id] then
                retire(maps[id])
                maps[id] = nil
              end
            end
          end
        end
        table.insert(
          ids,
          api.nvim_create_autocmd("FileType", {
            group = require("slop.core.util").augroup(module),
            pattern = "*",
            desc = "slop: " .. module .. " keymap " .. km.name,
            callback = function(ev)
              sync_filetype(ev.buf)
            end,
          })
        )
        for _, b in ipairs(api.nvim_list_bufs()) do
          if api.nvim_buf_is_loaded(b) then
            sync_filetype(b, buffers[b])
          end
        end
      end
    elseif s.fallthrough and not s.buffer then
      apply_local(km, nil)
    elseif s.buffer then
      for buf, maps in pairs(buffers) do
        if api.nvim_buf_is_loaded(buf) then
          apply_local(km, buf, maps)
        end
      end
    elseif km.lhs and not (opts.skip_lhs and opts.skip_lhs[km.name]) then
      for _, mode in ipairs(km.modes) do
        local current = slot(mode, km.key)
        if not current and vim.fn.hasmapto(km.plug, mode) == 0 then
          vim.keymap.set(mode, km.lhs, km.plug, { remap = true, desc = "slop: " .. s.desc:gsub("^slop: ", "") })
          local set = assert(slot(mode, km.key))
          -- the lhs as mapped (<leader> expanded): remove() must find it after a mapleader change
          table.insert(applied[module], { mode = mode, lhs = set.lhs or km.lhs, rhs = set.rhs })
        elseif current and current.rhs ~= km.plug then
          local raw = require("slop.config").raw()[module]
          if type(raw) == "table" and require("slop.core.util").tbl_get(raw.keymaps or {}, km.name) == km.lhs then
            M.warn_conflict(mode, km.lhs, km.plug)
          end
        end
      end
    end
  end
  return list
end

--- Apply a loaded module's keymaps (called by the registry before spec.setup()).
---@param module string
---@param spec slop.ModuleSpec
---@param cfg table
---@param opts? {skip_lhs?: table<string, boolean>}
---@return slop.ResolvedKeymap[]
function M.apply(module, spec, cfg, opts)
  return install(module, M.resolve(module, spec, cfg), opts)
end

--- Apply a loaded module's `buffer = true` keymaps to `buf` (all, or only `names`).
---@param module string
---@param buf integer
---@param names? string[]
function M.apply_buf(module, buf, names)
  buf = buf == 0 and api.nvim_get_current_buf() or buf
  for _, km in ipairs(resolved[module] or {}) do
    if km.spec.buffer and (not names or vim.tbl_contains(names, km.name)) then
      apply_local(km, buf)
    end
  end
end

--- Resolved keymaps of a loaded module (for health / docs).
---@param module string
---@return slop.ResolvedKeymap[]
function M.get(module)
  return resolved[module] or {}
end

--- Apply a loaded module's keymaps again when a key changed (setup() run again with other `keymaps`): the lhs
--- maps of the old keys go (what a fall-through one replaced is back), the new keys are mapped. The registry
--- applies keymaps when a module loads; a module whose keys should follow the config calls this on
--- `User SlopConfigChanged`.
---@param module string
---@param spec slop.ModuleSpec
---@param cfg table
---@param opts? {skip_lhs?: table<string, boolean>}
---@return boolean changed
function M.refresh(module, spec, cfg, opts)
  local list = M.resolve(module, spec, cfg)
  local function keys(list)
    local out = {}
    for _, km in ipairs(list) do
      out[km.name] = { km.key, km.spec }
    end
    return out
  end
  if resolved[module] and vim.deep_equal(keys(resolved[module]), keys(list)) then
    return false
  end
  install(module, list, opts)
  return true
end

--- String mappings lack the guard in guarded(). Use a lazy stub on disable
--- or failure. On removal, withdraw only mappings still owned by this spec.
---@param module string
---@param forget? boolean
function M.suspend(module, forget)
  for _, km in ipairs(resolved[module] or {}) do
    for mode, rhs in pairs(km.plugs or {}) do
      if forget or type(rhs) == "string" then
        local m = slot(mode, norm(km.plug))
        if m and (m.callback or m.rhs) == rhs then
          if forget then
            vim.keymap.del(mode, km.plug)
          else
            local function run()
              return require("slop.core.registry").run_keymap(module, km.name, { expr = km.spec.expr })
            end
            vim.keymap.set(mode, km.plug, run, { desc = m.desc, expr = km.spec.expr })
            km.plugs[mode] = run
          end
        end
      end
    end
    for buf in pairs(km.locals or {}) do
      release_local(km, buf)
    end
  end
end

--- Remove the global lhs mappings created by apply() for a module.
---@param module string
---@param forget? boolean  the implementation was removed or replaced
function M.remove(module, forget)
  unmap(module, forget)
  if forget then
    for _, map in pairs(module_maps[module] or {}) do
      retire(map)
    end
    resolved[module], module_maps[module] = nil, nil
  end
end

return M
