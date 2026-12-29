local h = require("helpers")
local api = vim.api

describe("doc check", function()
  local doc, notes, requests
  before_each(function()
    h.reset()
    vim.opt.rtp:append(vim.fn.expand("~/.local/share/nvim/site"))
    notes, requests = {}, 0
    vim.notify = function(msg)
      notes[#notes + 1] = msg
    end
    h.source_plugin()
    require("slop").setup({})
    require("slop.services.ai.backend").request = function()
      requests = requests + 1
      error("doc check must stay local")
    end
    doc = require("slop").doc
  end)

  after_each(function()
    assert.equal(0, requests)
    assert.falsy(package.loaded["slop.modules.doc.request"])
  end)

  local function open(ft, lines)
    local buf = api.nvim_create_buf(true, false)
    api.nvim_buf_set_lines(buf, 0, -1, false, lines)
    vim.bo[buf].filetype = ft
    api.nvim_set_current_buf(buf)
    return buf
  end

  it("checks a changed LuaLS signature from its doc, without editing or contacting AI", function()
    local buf = open("lua", {
      "--- Show.",
      "---@param old string",
      "---@param count? number",
      "---@param ... any",
      "local function show(old, count, ...) end",
    })
    vim.cmd("Slop doc check")
    assert.matches("parameter names match %(3%)", notes[#notes])
    api.nvim_buf_set_lines(buf, 4, 5, false, { "local function show(new, count, extra, ...) end" })
    local tick = api.nvim_buf_get_changedtick(buf)
    vim.bo[buf].modifiable = false
    local result = assert(doc.check())
    assert.same({
      ok = false,
      params = { "new", "count", "extra", "..." },
      documented = { "old", "count", "..." },
      missing = { "new", "extra" },
      stale = { "old" },
    }, result)
    vim.cmd("Slop doc check")
    assert.matches("missing: new, extra; stale: old", notes[#notes])
    assert.equal(tick, api.nvim_buf_get_changedtick(buf))
    assert.same({ 1, 0 }, api.nvim_win_get_cursor(0))
  end)

  it("reads LDoc option tags, typed names and implicit method receivers in another buffer", function()
    local buf = open("lua", {
      "--- Example mentioning @param ignored.",
      "-- @param self the instance",
      "-- @tparam[opt] number n count",
      "-- @param[opt=default] value text",
      "-- @string sep joiner",
      "function M:join(n, -- count",
      "  value, sep)",
      "  return value",
      "end",
    })
    local other = open("lua", { "local function other(x) end" })
    local result = assert(doc.check({ buf = buf, pos = { 7, 2 } }))
    assert.is_true(result.ok)
    assert.same({ "n", "value", "sep" }, result.documented)
    assert.equal(other, api.nvim_get_current_buf())
    assert.same({ "x" }, assert(doc.check()).missing)
    assert.same({}, notes)
  end)

  it("uses the innermost declaration and reports deleted parameters when none remain", function()
    open("lua", { "function outer(a)", "  -- @param old", "  local inner = function() end", "end" })
    local result = assert(doc.check({ pos = { 2, 0 } }))
    assert.same({}, result.params)
    assert.same({ "old" }, result.stale)
  end)

  it("only ignores self when it is implicit in a method declaration", function()
    open("lua", {
      "---@param self T",
      "function T:call(self) end",
      "---@param self T",
      'M["event:ready"] = function() end',
    })
    assert.same({ "self" }, assert(doc.check()).documented)
    assert.same({ "self" }, assert(doc.check({ pos = { 3, 0 } })).stale)
  end)

  it("recognizes LDoc @tab and @thread, including optional and stale parameters", function()
    local buf = open("lua", { "--- Start.", "-- @tab t", "-- @thread[opt] worker", "function start(t, worker) end" })
    local result = assert(doc.check())
    assert.is_true(result.ok)
    assert.same({ "t", "worker" }, result.documented)
    api.nvim_buf_set_lines(buf, 3, 4, false, { "function start(t, task) end" })
    result = assert(doc.check())
    assert.same({ "worker" }, result.stale)
    assert.same({ "task" }, result.missing)
  end)

  it("reads LDoc long comments and rejects partial names without treating custom tags as parameters", function()
    local buf = open("lua", {
      "--[=[ @tparam[opt] string path]=]",
      "--- @param_example ignored",
      "--- @string2 ignored",
      "function f(path) end",
    })
    assert.same({ "path" }, assert(doc.check()).documented)
    for _, tag in ipairs({ "@param path??", "@int path]", "@tparam number path?typo", "@param[opt path" }) do
      api.nvim_buf_set_lines(buf, 0, 1, false, { "---" .. tag })
      local result, err = doc.check()
      assert.is_nil(result, tag)
      assert.matches("unsupported parameter tag", err)
    end
  end)

  it("compares JSDoc tags with default, rest and single arrow parameters", function()
    local ok, added = pcall(vim.treesitter.language.add, "javascript")
    if not (ok and added) then
      return pending("no javascript parser installed")
    end
    open("javascript", {
      "/**",
      " * @param {{x: number}} options",
      " * @param {number} options.x",
      " * @param {number} [size=3]",
      " * @param {...string} old",
      " */",
      "const render = (options, size = fallback(), ... /* extra */ values) => options.x;",
      "/** @param x */",
      "const square = x => x * x;",
      "function unpack({ value }) {}",
    })
    local result = assert(doc.check())
    assert.same({ "options", "size", "values" }, result.params)
    assert.same({ "values" }, result.missing)
    assert.same({ "old" }, result.stale)
    assert.is_true(assert(doc.check({ pos = { 8, 0 } })).ok)
    local bad, err = doc.check({ pos = { 9, 0 } })
    assert.is_nil(bad)
    assert.matches("destructuring", err)
  end)

  it("excludes standalone JSDoc declarations and literal tags inside fenced examples", function()
    local ok, added = pcall(vim.treesitter.language.add, "javascript")
    if not (ok and added) then
      return pending("no javascript parser installed")
    end
    local buf = open("javascript", {
      "/**",
      " * @callback Compare",
      " * @param left",
      " * @param right",
      " */",
      "/** Example:",
      " * ```js",
      " * @param [incomplete",
      " * ```",
      " * @param {Compare} fn",
      " */",
      "function sort(fn) {}",
    })
    local pos = { 11, 0 }
    assert.same({ 5, 11 }, assert(doc.find(buf, pos)).range)
    assert.same({ "fn" }, assert(doc.check({ pos = pos })).documented)
    api.nvim_buf_set_lines(buf, 5, 11, false, {})
    assert.same({ 5, 5 }, assert(doc.find(buf, { 5, 0 })).range)
  end)

  it("uses TypeScript binding names and ignores this and type annotations", function()
    local ok, added = pcall(vim.treesitter.language.add, "typescript")
    if not (ok and added) then
      return pending("no typescript parser installed")
    end
    open("typescript", {
      "/**",
      " * @param name",
      " * @param [active]",
      " */",
      "export function set(this: Store, name: string, active?: boolean, ...ids: number[]) {}",
    })
    local result = assert(doc.check())
    assert.same({ "name", "active", "ids" }, result.params)
    assert.same({ "ids" }, result.missing)
    assert.same({}, result.stale)
  end)

  it("explains unsupported languages, unreadable tags and missing targets", function()
    open("c", { "int f(int x);" })
    local result, err = doc.check()
    assert.is_nil(result)
    assert.matches("unsupported language c", err)
    vim.cmd("Slop doc check")
    assert.matches("unsupported language c", notes[#notes])
    open("lua", { "---@param", "function f(x) end" })
    result, err = doc.check()
    assert.is_nil(result)
    assert.matches("unsupported parameter tag", err)
    open("lua", { "local n = 1" })
    result, err = doc.check()
    assert.is_nil(result)
    assert.matches("no function", err)
  end)
end)
