--# selene: allow(global_usage)
-- Minimal busted-style test runner for Neovim (no busted/nlua needed).
--
--   nvim --headless --clean -u NONE -l spec/runner.lua [path ...]   (or ./scripts/test [path ...])
--   ./scripts/test --report [--lines=FIRST:LAST] spec/path_spec.lua
-- --report adds one @@CASE JSON record per test for editors. Lines are 1-based, inclusive.
--
-- Paths may be spec files, directories, or substrings of spec paths. Default: every spec/**/*_spec.lua.
-- Each spec FILE runs in its own `nvim --headless --clean -u NONE` child process (isolation), with
-- HOME and XDG_{DATA,STATE,CACHE,CONFIG}_HOME in a fresh temp dir. Files run in parallel (SLOP_TEST_JOBS).
-- A file whose stderr reports an unhandled error (scheduled callback, timer, autocmd: "vim.schedule callback:",
-- "Lua callback:", "stack traceback:", "E5108:", "Error in ...", "Error executing ...") fails even when every test
-- passed; set vim.g.slop_test_allow_stderr = true in a spec that provokes such output on purpose.
--
-- Globals inside specs (busted-compatible subset):
--   describe(name, fn)  it(name, fn)  pending(name)  before_each(fn)  after_each(fn)
--   assert(v, msg)  assert.equal/equals(expected, actual)  assert.are.same / assert.same / assert.eq (deep)
--   assert.truthy/falsy  assert.is_true/is_false/is_nil/not_nil
--   assert.has_error/errors(fn, pattern?)  (pattern = Lua pattern, matched against the error message)
--   assert.matches(pattern, str)  assert.not_equal(a, b)  assert.not_same(a, b)
-- Helpers for specs: require("helpers") (spec/helpers.lua).

local uv = vim.uv
local script = vim.fs.normalize(vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":p"))
local ROOT = vim.fs.dirname(vim.fs.dirname(script))

local args = _G.arg or {}
local report = args[1] == "--report"
local options = {}
local first, last
if report then
  table.insert(options, table.remove(args, 1))
  if args[1] and args[1]:match("^%-%-lines=") then
    local range = table.remove(args, 1)
    first, last = range:match("^%-%-lines=(%d+):(%d+)$")
    first, last = tonumber(first), tonumber(last)
    assert(first and first > 0 and last >= first, "Expected --lines=FIRST:LAST")
    table.insert(options, range)
  end
end

---------------------------------------------------------------------------------------------------
-- Child mode: run one spec file in this process.
---------------------------------------------------------------------------------------------------
local function run_child(file)
  vim.opt.rtp:prepend(ROOT)
  package.path = ROOT .. "/spec/?.lua;" .. ROOT .. "/lua/?.lua;" .. ROOT .. "/lua/?/init.lua;" .. package.path
  vim.g.mapleader = " "

  local root_suite = { name = "", children = {}, before = {}, after = {} }
  local current = root_suite
  local running_case

  _G.describe = function(name, fn)
    local suite = { name = name, children = {}, before = {}, after = {}, parent = current }
    table.insert(current.children, suite)
    local prev = current
    current = suite
    local ok, err = pcall(fn)
    current = prev
    if not ok then
      table.insert(suite.children, {
        name = "(describe body)",
        fn = function()
          error(err, 0)
        end,
      })
    end
  end
  _G.it = function(name, fn)
    local line = report and debug.getinfo(fn, "S").linedefined
    if not first or (line >= first and line <= last) then
      table.insert(current.children, { name = name, fn = fn, line = line })
    end
  end
  _G.pending = function(name)
    if running_case then
      -- `return pending("no parser")` inside it() skips this case. Registering
      -- a new case here counted the skipped test as both passed and pending.
      running_case.skip = name or "skipped"
      return
    end
    local line = report and debug.getinfo(2, "l").currentline
    if not first or (line >= first and line <= last) then
      table.insert(current.children, { name = name, pending = true, line = line })
    end
  end
  _G.before_each = function(fn)
    table.insert(current.before, fn)
  end
  _G.after_each = function(fn)
    table.insert(current.after, fn)
  end

  -- assertions ---------------------------------------------------------------------------------
  local function fail(msg, level)
    error(msg, (level or 1) + 2)
  end
  local function show(v)
    return vim.inspect(v)
  end
  local A = {}
  function A.equal(expected, actual, msg)
    if expected ~= actual then
      fail((msg and msg .. "\n" or "") .. ("expected: %s\n  actual: %s"):format(show(expected), show(actual)))
    end
  end
  A.equals = A.equal
  function A.same(expected, actual, msg)
    if not vim.deep_equal(expected, actual) then
      fail((msg and msg .. "\n" or "") .. ("expected (deep): %s\n  actual: %s"):format(show(expected), show(actual)))
    end
  end
  A.eq = A.same
  function A.not_equal(a, b, msg)
    if a == b then
      fail(msg or ("expected values to differ: %s"):format(show(a)))
    end
  end
  function A.not_same(a, b, msg)
    if vim.deep_equal(a, b) then
      fail(msg or ("expected values to differ (deep): %s"):format(show(a)))
    end
  end
  function A.truthy(v, msg)
    if not v then
      fail(msg or ("expected truthy, got %s"):format(show(v)))
    end
  end
  function A.falsy(v, msg)
    if v then
      fail(msg or ("expected falsy, got %s"):format(show(v)))
    end
  end
  function A.is_true(v, msg)
    A.equal(true, v, msg)
  end
  function A.is_false(v, msg)
    A.equal(false, v, msg)
  end
  function A.is_nil(v, msg)
    A.equal(nil, v, msg)
  end
  function A.not_nil(v, msg)
    if v == nil then
      fail(msg or "expected non-nil")
    end
  end
  A.is_not_nil = A.not_nil
  function A.has_error(fn, pattern, msg)
    local ok, err = pcall(fn)
    if ok then
      fail(msg or "expected an error")
    end
    if pattern and not tostring(err):find(pattern) then
      fail(msg or ("error %s does not match %s"):format(show(tostring(err)), show(pattern)))
    end
  end
  A.errors = A.has_error
  A.error = A.has_error
  function A.matches(pattern, str, msg)
    if type(str) ~= "string" or not str:find(pattern) then
      fail(msg or ("%s does not match pattern %s"):format(show(str), show(pattern)))
    end
  end
  A.are = { same = A.same, equal = A.equal, equals = A.equal }
  A.is = { ["true"] = A.is_true, ["false"] = A.is_false, truthy = A.truthy, falsy = A.falsy, ["nil"] = A.is_nil }
  A.are_not = { same = A.not_same, equal = A.not_equal }
  _G.assert = setmetatable(A, {
    __call = function(_, v, msg, ...)
      if not v then
        fail(msg or "assertion failed!")
      end
      return v, msg, ...
    end,
  })

  -- load + run -----------------------------------------------------------------------------------
  local results = { passed = 0, failed = 0, pending = 0, failures = {} }
  local chunk, lerr = loadfile(file)
  if not chunk then
    io.write(("  ✗ load error: %s\n"):format(lerr))
    io.write("@@RESULT 0 1 0\n")
    return 1
  end
  local ok, err = pcall(chunk)
  if not ok then
    io.write(("  ✗ load error: %s\n"):format(err))
    io.write("@@RESULT 0 1 0\n")
    return 1
  end

  local function chain(suite, field)
    local list = {}
    local s = suite
    local stack = {}
    while s do
      table.insert(stack, 1, s)
      s = s.parent
    end
    for _, x in ipairs(stack) do
      for _, f in ipairs(x[field]) do
        table.insert(list, f)
      end
    end
    if field == "after" then
      local rev = {}
      for i = #list, 1, -1 do
        rev[#rev + 1] = list[i]
      end
      return rev
    end
    return list
  end

  local function record(child, status, message)
    if report then
      io.write("@@CASE " .. vim.json.encode({
        path = file,
        line = child.line,
        status = status,
        message = message and tostring(message) or nil,
      }) .. "\n")
    end
  end

  local function run_suite(suite, names)
    for _, child in ipairs(suite.children) do
      local full = vim.list_extend(vim.deepcopy(names), { child.name })
      if child.children then
        run_suite(child, full)
      elseif child.pending then
        record(child, "skipped")
        results.pending = results.pending + 1
        io.write(("  - %s (pending)\n"):format(table.concat(full, " › ")))
      else
        local tok, terr = true, nil
        running_case = child
        for _, f in ipairs(chain(suite, "before")) do
          if tok and not child.skip then
            tok, terr = xpcall(f, debug.traceback)
          end
        end
        if tok and not child.skip then
          tok, terr = xpcall(child.fn, debug.traceback)
        end
        for _, f in ipairs(chain(suite, "after")) do
          local aok, aerr = xpcall(f, debug.traceback)
          if tok and not aok then
            tok, terr = false, aerr
          end
        end
        running_case = nil
        if tok and child.skip then
          record(child, "skipped", child.skip)
          results.pending = results.pending + 1
          io.write(("  - %s: %s (pending)\n"):format(table.concat(full, " › "), child.skip))
        elseif tok then
          record(child, "passed")
          results.passed = results.passed + 1
          io.write(("  ✓ %s\n"):format(table.concat(full, " › ")))
        else
          record(child, "failed", terr)
          results.failed = results.failed + 1
          io.write(("  ✗ %s\n      %s\n"):format(table.concat(full, " › "), tostring(terr):gsub("\n", "\n      ")))
        end
      end
    end
  end
  run_suite(root_suite, {})
  if vim.g.slop_test_allow_stderr then
    io.write("@@ALLOW_STDERR\n")
  end
  io.write(("@@RESULT %d %d %d\n"):format(results.passed, results.failed, results.pending))
  return results.failed > 0 and 1 or 0
end

---------------------------------------------------------------------------------------------------
-- Parent mode: discover spec files and run each in a child nvim.
---------------------------------------------------------------------------------------------------
local function discover(filters)
  local all = vim.fs.find(function(name)
    return name:match("_spec%.lua$") ~= nil
  end, { path = ROOT .. "/spec", type = "file", limit = math.huge })
  table.sort(all)
  if #filters == 0 then
    return all
  end
  local out, seen = {}, {}
  for _, f in ipairs(filters) do
    local abs = vim.fs.normalize(vim.fn.fnamemodify(f, ":p"))
    for _, file in ipairs(all) do
      if
        not seen[file] and (file == abs or vim.startswith(file, abs:gsub("/$", "") .. "/") or file:find(f, 1, true))
      then
        seen[file] = true
        out[#out + 1] = file
      end
    end
  end
  return out
end

--- Errors raised in scheduled callbacks, timers and autocmds never reach a spec's pcall: Neovim prints them to
--- stderr. A passing file whose stderr shows one of these still fails (opt out: vim.g.slop_test_allow_stderr).
local STDERR_ERRORS =
  { "vim.schedule callback:", "Lua callback:", "stack traceback:", "E5108:", "Error in ", "Error executing" }

---@param stderr string?
---@return string? line  the first line that reports an unhandled error
local function stderr_error(stderr)
  for line in (stderr or ""):gmatch("[^\n]+") do
    for _, pat in ipairs(STDERR_ERRORS) do
      if line:find(pat, 1, true) then
        return line
      end
    end
  end
end

local function run_parent(filters)
  local files = discover(filters)
  if #files == 0 then
    io.write("no spec files found\n")
    return 1
  end
  local nvim = vim.v.progpath
  local parsers = vim.fn.expand("~/.local/share/nvim/site/parser")
  local jobs = tonumber(os.getenv("SLOP_TEST_JOBS") or "") or math.max(1, math.min(8, #uv.cpu_info()))
  local queue, running, results = vim.list_slice(files), 0, {}
  local total = { passed = 0, failed = 0, pending = 0 }
  local start = uv.hrtime()

  local function start_next()
    local file = table.remove(queue, 1)
    if not file then
      return
    end
    running = running + 1
    local home = vim.fn.tempname()
    vim.fn.mkdir(home .. "/home", "p")
    -- Some specs opt in to locally installed Tree-sitter parsers. Keep the rest of HOME isolated.
    if uv.fs_stat(parsers) then
      local site = home .. "/home/.local/share/nvim/site"
      vim.fn.mkdir(site, "p")
      uv.fs_symlink(parsers, site .. "/parser", { dir = true })
    end
    local env = {
      HOME = home .. "/home",
      XDG_DATA_HOME = home .. "/data",
      XDG_STATE_HOME = home .. "/state",
      XDG_CACHE_HOME = home .. "/cache",
      XDG_CONFIG_HOME = home .. "/config",
      SLOP_TEST_TMP = home,
    }
    local cmd = vim.list_extend({ nvim, "--headless", "--clean", "-u", "NONE", "-l", script }, options)
    vim.list_extend(cmd, { "--child", file })
    vim.system(cmd, {
      cwd = ROOT,
      env = env,
      text = true,
      timeout = 120000,
    }, function(res)
      results[file] = res
      running = running - 1
      vim.schedule(function()
        vim.fn.delete(home, "rf")
        start_next()
      end)
    end)
  end
  for _ = 1, jobs do
    start_next()
  end
  vim.wait(600000, function()
    return running == 0 and #queue == 0
  end, 20)

  local failed_files = {}
  for _, file in ipairs(files) do
    local res = results[file]
    local rel = file:sub(#ROOT + 2)
    io.write(rel .. "\n")
    local out = (res and res.stdout or "") .. ""
    local p, f, pe = out:match("@@RESULT (%d+) (%d+) (%d+)")
    local allow = out:find("@@ALLOW_STDERR", 1, true) ~= nil
    io.write((out:gsub("@@RESULT[^\n]*\n?", ""):gsub("@@ALLOW_STDERR\n?", "")))
    local err_line = not allow and stderr_error(res and res.stderr) or nil
    if res and res.stderr and res.stderr ~= "" and (not p or res.code ~= 0 or err_line) then
      io.write("  stderr: " .. res.stderr:gsub("\n", "\n  ") .. "\n")
    end
    if not p then
      total.failed = total.failed + 1
      io.write(("  ✗ crashed (exit %s, signal %s)\n"):format(res and res.code, res and res.signal))
    else
      total.passed = total.passed + tonumber(p)
      total.failed = total.failed + tonumber(f)
      total.pending = total.pending + tonumber(pe)
      if err_line then
        total.failed = total.failed + 1
        io.write(("  ✗ unhandled error on stderr: %s\n"):format(err_line))
      end
    end
    if not p or tonumber(f) > 0 or res.code ~= 0 or err_line then
      failed_files[#failed_files + 1] = rel
      if report then
        -- A file can fail before registering tests, or after they all passed.
        local problem = { path = file, status = "failed", message = err_line or "See test output" }
        io.write("@@CASE " .. vim.json.encode(problem) .. "\n")
      end
    end
  end
  local ms = (uv.hrtime() - start) / 1e6
  io.write(
    ("\n%d passed, %d failed, %d pending — %d files in %.0f ms\n"):format(
      total.passed,
      total.failed,
      total.pending,
      #files,
      ms
    )
  )
  if #failed_files > 0 then
    io.write("failed: " .. table.concat(failed_files, ", ") .. "\n")
    return 1
  end
  return 0
end

local code
if args[1] == "--child" then
  code = run_child(args[2])
else
  code = run_parent(args)
end
io.flush()
os.exit(code)
