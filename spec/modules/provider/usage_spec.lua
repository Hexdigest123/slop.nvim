local h = require("helpers")

describe("provider usage", function()
  local slop, usage, view, events, notes, time

  local function dir()
    return vim.fs.joinpath(vim.fn.stdpath("state"), "slop", "usage")
  end

  before_each(function()
    h.reset()
    vim.fn.delete(dir(), "rf")
    notes, time = {}, os.time
    vim.notify = function(msg)
      notes[#notes + 1] = msg
    end
    slop = require("slop")
    slop.setup({})
    h.source_plugin()
    events = require("slop.core.events")
  end)
  after_each(function()
    os.time = time
    require("slop.core.registry").disable("provider")
    slop.config.set_enabled("provider", nil)
  end)

  --- A finished request, as services.ai reports it.
  local function request(data)
    events.emit("ai", "RequestFinished", vim.tbl_extend("force", { source = "ask", provider = "p", model = "m" }, data))
    usage = require("slop.modules.provider.usage")
    view = require("slop.modules.provider.view")
  end
  local function lines()
    local out = {}
    for name in vim.fs.dir(dir()) do
      for _, line in ipairs(vim.split(vim.trim(h.read(vim.fs.joinpath(dir(), name))), "\n")) do
        out[#out + 1] = vim.json.decode(line)
      end
    end
    return out
  end
  local function row(rows, i)
    local r = vim.deepcopy(rows[i or 1])
    for key, v in pairs(r) do
      if v == 0 or (type(v) == "table" and next(v) == nil) then
        r[key] = nil
      end
    end
    return r
  end

  it("loads with the first finished request and counts that one too", function()
    assert.is_false(require("slop.core.registry").is_loaded("provider"))
    request({ usage = { input = 100, output = 10, cached = 40, cost = 0.5, currency = "USD" } })
    assert.is_true(require("slop.core.registry").is_loaded("provider"))
    request({ usage = { input = 1, output = 2, cost = 0.25, currency = "USD" } })
    request({ source = "complete", model = "small", usage = { input = 5000, output = 9 } })
    local rows = slop.provider.usage("session")
    assert.equal(2, #rows)
    assert.same(
      { module = "complete", provider = "p", model = "small", requests = 1, input = 5000, output = 9, unpriced = 1 },
      row(rows, 1)
    )
    assert.same({
      module = "ask",
      provider = "p",
      model = "m",
      requests = 2,
      input = 101,
      output = 12,
      cached = 40,
      cost = { USD = 0.75 },
    }, row(rows, 2))
  end)

  it("says why a request has no counts, and names a provider by its service when it has no name", function()
    request({ error = "cancelled" })
    request({ error = "HTTP 500: broken" })
    request({})
    request({ error = "cancelled", usage = { input = 7 } })
    assert.same({
      module = "ask",
      provider = "p",
      model = "m",
      requests = 4,
      input = 7,
      cancelled = 1,
      failed = 1,
      silent = 1,
      unpriced = 1,
    }, row(slop.provider.usage("session")))
    request({ source = "doc", provider = "vendor/model", model = "vendor/model", service = "router" })
    request({ source = "edit", provider = "robot", model = nil })
    local found = {}
    for _, r in ipairs(slop.provider.usage("session")) do
      found[r.module] = { r.provider, r.model }
    end
    assert.same({ "router", "vendor/model" }, found.doc)
    assert.same({ "p", "m" }, found.ask)
  end)

  it("appends what is new to a private file per month, never text", function()
    request({ usage = { input = 1, output = 1 } })
    request({ usage = { input = 1, output = 1 } })
    assert.same({}, vim.fn.glob(dir() .. "/*", true, true)) -- in memory for now
    usage.flush()
    usage.flush()
    request({ source = "doc", usage = { input = 5, output = 5 } })
    usage.flush()
    local path = vim.fs.joinpath(dir(), os.date("%Y-%m") .. ".jsonl")
    assert.equal(384, vim.uv.fs_stat(path).mode % 512) -- 0600
    local saved = lines()
    assert.equal(2, #saved)
    assert.equal(2, saved[1].requests)
    assert.equal("doc", saved[2].module)
    assert.equal("number", type(saved[1].time))
    -- another instance adds to the same file
    h.write(path, h.read(path) .. h.read(path):gsub('"requests":2', '"requests":40') .. "{broken\n[]\n{}\n")
    local rows = slop.provider.usage("today")
    assert.equal(2, #rows)
    assert.equal(42, rows[2].requests)
    assert.equal(2, #slop.provider.usage("session"))
  end)

  it("sums up a day, the last seven days and a month over two files", function()
    local now = time({ year = 2026, month = 3, day = 2, hour = 12 })
    local clock = now
    os.time = function(t)
      return t and time(t) or clock
    end
    local date = os.date
    os.date = function(format, t)
      return date(format, t or clock)
    end
    request({}) -- loads the module
    usage.close()
    vim.fn.delete(dir(), "rf")
    for _, day in ipairs({
      { month = 2, day = 23, hour = 23 },
      { month = 2, day = 24, hour = 0 },
      { month = 3, day = 1, hour = 9 },
      { month = 3, day = 2, hour = 9 },
    }) do
      clock = time({ year = 2026, month = day.month, day = day.day, hour = day.hour })
      request({ usage = { input = 1, output = 0 } })
    end
    clock = now
    local function input(period)
      return usage.total(slop.provider.usage(period)).input
    end
    local got = { input("today"), input("week"), input("month"), input("session") }
    os.date = date
    assert.same({ 1, 3, 2, 4 }, got)
    assert.equal(2, #vim.fn.glob(dir() .. "/*", true, true))
    assert.equal(4, #lines()) -- a line never spans two days
  end)

  it("saves the counts on exit", function()
    local state = h.tmpdir("state")
    h.nvim(([[
      vim.env.XDG_STATE_HOME = %q
      require("slop").setup({})
      require("slop.core.events").emit("ai", "RequestFinished", {
        source = "ask", provider = "p", model = "m", usage = { input = 3, output = 4 },
      })
    ]]):format(state))
    local files = vim.fn.glob(state .. "/**/slop/usage/*.jsonl", true, true)
    assert.equal(1, #files)
    assert.equal(3, vim.json.decode(vim.trim(h.read(files[1]))).input)
  end)

  it("counts nothing with usage = false, also when it is set later", function()
    request({ usage = { input = 1, output = 1 } })
    slop.setup({ provider = { usage = false } })
    request({ usage = { input = 1, output = 1 } })
    assert.equal(1, slop.provider.usage("session")[1].requests)
    vim.cmd("Slop provider usage")
    assert.matches("not counting", notes[#notes])
  end)

  it("formats counts and prices; a sum that misses prices is a lower bound", function()
    request({})
    assert.equal("999", view.tokens(999))
    assert.equal("1.2k", view.tokens(1234))
    assert.equal("2.5M", view.tokens(2540000))
    local function cost(amounts, unpriced)
      return view.cost({ cost = amounts, unpriced = unpriced or 0 })
    end
    assert.equal("", cost({}))
    assert.equal("$1.50", cost({ USD = 1.5 }))
    assert.equal("$0.021", cost({ USD = 0.0213 }))
    assert.equal("$0.0042", cost({ USD = 0.0042 }))
    assert.equal("<$0.0001", cost({ USD = 0.00001 }))
    assert.equal("$0.00", cost({ USD = 0 }))
    assert.equal("≥3.00 CHF + €2.00", cost({ CHF = 3, EUR = 2 }, 1))
  end)

  it("fits the table into the window and keeps the end of a long model name", function()
    request({
      provider = "opencode",
      model = "router/vendor/a-long-name-flash",
      usage = { input = 48200, output = 5100, cached = 31000, cost = 0.021, currency = "USD" },
    })
    request({ source = "complete", model = "codestral", usage = { input = 512400, output = 18200 } })
    request({ source = "complete", model = "codestral", error = "cancelled" })
    local wide, total = view.lines(slop.provider.usage("session"), 200)
    assert.same({
      "module    model                                       requests   input  cached  output     cost",
      "complete  p · codestral                                      2  512.4k           18.2k",
      "ask       opencode · router/vendor/a-long-name-flash         1   48.2k   31.0k    5.1k   $0.021",
      "",
      "total                                                        3  560.6k   31.0k   23.3k  ≥$0.021",
      "",
      "Without token counts: 1 cancelled.",
    }, wide)
    assert.equal(4, total)
    local narrow = view.lines(slop.provider.usage("session"), 72)
    for _, line in ipairs(narrow) do
      assert.truthy(vim.api.nvim_strwidth(line) <= 72, line)
    end
    assert.matches("…[%w-/]*name%-flash  ", narrow[3])
  end)

  it("opens a window that switches the period, once", function()
    request({ usage = { input = 10, output = 1 } })
    vim.cmd("Slop provider usage")
    local function title()
      local config = vim.api.nvim_win_get_config(0)
      return vim.trim(config.title[1][1])
    end
    local wins = #vim.api.nvim_list_wins()
    assert.equal("AI usage · today", title())
    assert.matches("^ask +p · m +1 +10 +1$", vim.api.nvim_buf_get_lines(0, 1, 2, false)[1])
    h.feed("w")
    assert.equal("AI usage · last 7 days", title())
    h.feed("s")
    assert.equal("AI usage · this session", title())
    h.feed("m")
    assert.equal(wins, #vim.api.nvim_list_wins())
    h.feed("q")
    assert.equal(wins - 1, #vim.api.nvim_list_wins())
    vim.cmd("Slop provider usage year")
    assert.matches("usage: :Slop provider usage", notes[#notes])
    usage.close()
    vim.fn.delete(dir(), "rf")
    vim.cmd("Slop provider usage month")
    assert.same({ "No requests." }, vim.api.nvim_buf_get_lines(0, 0, -1, false))
    require("slop.core.registry").disable("provider")
    assert.equal(wins - 1, #vim.api.nvim_list_wins())
  end)
end)
