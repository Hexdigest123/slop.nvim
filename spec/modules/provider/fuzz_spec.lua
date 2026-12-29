local check = require("fuzz").check
local h = require("helpers")
local slop = require("slop")
local usage = require("slop.modules.provider.usage")
local view = require("slop.modules.provider.view")
local api = vim.api

describe("provider properties", function()
  local columns, notify, ui_select = vim.o.columns, vim.notify, vim.ui.select
  local eventignore = vim.o.eventignore
  local time, date = os.time, os.date
  local write, state = vim.uv.fs_write, vim.env.XDG_STATE_HOME

  after_each(function()
    vim.o.columns, vim.notify, vim.ui.select = columns, notify, ui_select
    vim.o.eventignore = eventignore
    os.time, os.date, vim.uv.fs_write = time, date, write
    usage.close()
    vim.env.XDG_STATE_HOME = state
  end)

  local function settle()
    local settled = false
    vim.schedule(function()
      settled = true
    end)
    assert(vim.wait(1000, function()
      return settled
    end))
  end

  it("applies the previewed routes once, unless cancelled or unloaded", function()
    local backend = require("slop.services.ai.backend")
    local registry = require("slop.core.registry")
    local tasks = slop.config.ai_modules
    local names = { "default", "2.local", "work_A" }
    local wins, changes = #api.nvim_list_wins(), {}
    vim.o.columns, vim.notify = 120, function() end
    require("slop.core.events").on("provider", "Changed", function(data)
      changes[#changes + 1] = data.name
    end)

    check(23081, 18, function(rand)
      local ai, task = h.mock_api(), tasks[rand(#tasks)]
      ai.profiles = { ["2.local"] = { acp = { "mock-agent" } }, work_A = h.mock_api() }
      ai.profiles.work_A.api.model = "work"
      ai.profiles["2.local"][task] = (task == "rest" or rand(2) == 1) and h.mock_api() or false
      slop.setup({ ui = { picker = "builtin" }, ai = ai })
      local provider = slop.provider
      local picker, index = provider.pick(), rand(#names)
      assert.same(names, picker._state.items)
      picker._move(index - 1)
      local preview = api.nvim_buf_get_lines(picker._bufs.preview, 0, -1, false)

      -- Another command can switch profiles while the picker is open.
      local now = names[rand(#names)]
      assert(provider.switch(now))
      changes = {}
      local accept, reload = rand(3) > 1, rand(3) == 1
      if accept then
        picker._accept()
      elseif not reload then
        picker.close()
      end
      if reload then
        registry.disable("provider")
        assert(registry.enable("provider"))
      end
      settle()
      local expected = accept and not reload and names[index] or now
      assert.equal(expected, provider.current())
      assert.same(expected ~= now and { expected } or {}, changes)
      assert.equal(wins, #api.nvim_list_wins())
      if accept and not reload then
        for i, name in ipairs(tasks) do
          local route = backend.resolve(name, slop.config.get(name))
          local label = slop.config.enabled(name) and backend.describe(route) or "off"
          assert.equal(("%-10s %s"):format(name, label), preview[i])
        end
      end
    end)
  end)

  it("discards queued and late choices when setup replaces the previewed destination", function()
    local wins = #api.nvim_list_wins()
    local choose
    vim.notify = function() end
    vim.ui.select = function(_, _, cb)
      choose = cb
    end
    check(51829, 24, function(rand)
      local ai, target = h.mock_api(), rand(2) == 1 and "default" or "work"
      ai.profiles = { work = h.mock_api() }
      local opts = { ui = { picker = rand(2) == 1 and "builtin" or "select" }, ai = ai, ask = h.mock_api() }
      slop.setup(opts)
      local provider = slop.provider
      local from = target == "default" and "work" or "default"
      assert(provider.switch(from))
      local picker = provider.pick()
      if picker then
        picker._move(target == "work" and 1 or 0)
        choose = picker._accept
      end
      local queued, replace = rand(2) == 1, rand(4) > 1
      if queued then
        choose(target)
      end
      if replace then
        -- Both the profile name and model label stay the same.
        local api_opts = target == "default" and opts.ask.api or ai.profiles.work.api
        api_opts.url = api_opts.url .. "/changed"
      end
      local ignore = rand(3) == 1
      vim.o.eventignore = ignore and "User" or eventignore
      slop.setup(opts)
      vim.o.eventignore = eventignore
      if replace and not ignore then
        assert.equal(wins, #api.nvim_list_wins())
      end
      if not queued then
        choose(target)
      end
      settle()
      assert.equal(replace and from or target, provider.current())
      assert.equal(wins, #api.nvim_list_wins())
    end)
  end)

  it("conserves requests, tokens and currencies over arbitrary flushes and day boundaries", function()
    local clock
    os.time = function(t)
      return t and time(t) or clock
    end
    os.date = function(format, t)
      return date(format, t or clock)
    end
    check(7321, 12, function(rand, i)
      local today, expected = rand(1, 10), {}
      local days = { today = 1, week = 7, month = today, session = 9 }
      local input, output, cached, usd, eur = 0, 0, 0, 0, 0
      for age = 8, 0, -1 do
        -- Disjoint pairs of months include New Year and leap days without sharing history.
        clock = time({ year = 2024, month = 2 * i - 1, day = today - age, hour = 12 })
        for _ = 1, rand(1, 4) do
          local a, b = rand(0, 2000), rand(0, 200)
          local u = { input = a, cached = rand(0, a), output = b }
          input, output, cached = input + a, output + b, cached + u.cached
          if rand(2) == 1 then
            u.cost, usd = 0.125, usd + 0.125
          else
            u.cost, u.currency, eur = 0.25, "EUR", eur + 0.25
          end
          local source, provider, model = "s" .. rand(2), "p" .. rand(2), "m" .. rand(2)
          usage.record({ source = source, provider = provider, model = model, usage = u })
          for period, span in pairs(days) do
            if age < span then
              local key = period .. source .. provider .. model
              expected[key] = (expected[key] or 0) + 1
            end
          end
          if rand(3) == 1 then
            usage.flush()
          end
        end
      end
      local sum = usage.total(usage.rows("session"))
      assert.same({ input, output, cached }, { sum.input, sum.output, sum.cached })
      assert.same({ usd, eur }, { sum.cost.USD or 0, sum.cost.EUR or 0 })
      for period in pairs(days) do
        local previous = math.huge
        for _, row in ipairs(usage.rows(period)) do
          local key = period .. row.module .. row.provider .. row.model
          assert.equal(expected[key], row.requests, key)
          expected[key] = nil
          assert(row.input + row.output <= previous)
          previous = row.input + row.output
        end
      end
      assert.same({}, expected)
      local today_rows = usage.rows("today")
      usage.close()
      assert.same({}, usage.rows("session"))
      assert.same(today_rows, usage.rows("today"))
    end)
  end)

  it("retries short appends across a month boundary without losing or repeating a row", function()
    vim.env.XDG_STATE_HOME = h.tmpdir("short")
    vim.notify = function() end
    local clock
    os.time = function(t)
      return t and time(t) or clock
    end
    check(61403, 16, function(rand, i)
      clock = time({ year = 2024, month = i, day = 0, hour = 23 })
      for n = 1, rand(2, 5) do
        usage.record({ model = "模型" .. n, usage = { input = rand(100), cost = 0.125 } })
      end
      vim.uv.fs_write = function(fd, text)
        local nl = assert(text:find("\n", 1, true))
        local cut = ({ 0, nl - 1, nl, #text - 1, rand(#text - 1) })[rand(5)]
        return write(fd, text:sub(1, cut))
      end
      clock = time({ year = 2024, month = i, day = 1, hour = 2 })
      usage.record({ model = "new", usage = { input = rand(100) } })
      vim.uv.fs_write = write
      local expected = usage.rows("session")
      usage.close()
      assert.same(expected, usage.rows("week"))
      assert.equal(1, usage.total(usage.rows("month")).requests)
    end)
  end)

  it("keeps model suffixes and aligns costs by screen column", function()
    local units = { "字", "é", "λ", "x", "界é" }
    check(3719, 60, function(rand)
      local unit, width = units[rand(#units)], rand(54, 90)
      local row = usage.total({})
      row.requests, row.input, row.cost = 1, 42, { USD = 1 }
      row.model = unit:rep(rand(40, 80)) .. "-v2"
      local wide = view.lines({ row }, 500)
      assert.same(wide, view.lines({ row }, api.nvim_strwidth(wide[1])))
      local lines = view.lines({ row }, width)
      assert.matches("….-%-v2 +1 ", lines[2])
      assert.falsy(lines[2]:find("…́", 1, true), lines[2])
      assert.equal(api.nvim_strwidth(lines[1]), api.nvim_strwidth(lines[2]), lines[2])
      assert(api.nvim_strwidth(lines[2]) <= width)
    end)
  end)
end)
