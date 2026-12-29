local fuzz = require("fuzz")
local progress = require("slop.modules.progress")
local sources = require("slop.modules.progress.sources")
local store = require("slop.modules.progress.store")

-- Advance a synthetic clock between events; no waits or timer-driven assertions.
local now
local function reset(linger)
  local cfg = vim.deepcopy(progress.defaults)
  cfg.linger, cfg.history_size, now = linger, 4, 0
  store.reset()
  store.now = function()
    return now
  end
  store.configure(cfg)
  sources.configure(cfg)
  return cfg
end

after_each(progress.teardown)

it("groups native updates by first-seen source and records each outcome in finish order", function()
  reset(0)
  local ids = { 1, "1", 2, "2", "build" }
  local outcomes = { "running", "running", "cancel", "success", "failed" }
  local live, groups, history = {}, {}, {}
  local function rows(items)
    return vim.tbl_map(function(it)
      return { group = it.group, message = it.message, status = it.status, started = it.started, ms = it.ms }
    end, items)
  end

  fuzz.check(7193, 240, function(rand, i)
    now = i
    local id, group = ids[rand(#ids)], "source" .. rand(4)
    local old = live[id]
    local status = old and outcomes[rand(#outcomes)] or "running"
    sources.native({ data = { id = id, source = group, status = status, text = { "step\n", tostring(i) } } })

    if not next(live) then
      groups = {}
    end
    groups[group] = groups[group] or i
    local item = { group = group, message = "step " .. i, status = status, started = old and old.started or i }
    if status == "running" then
      live[id] = item
    else
      live[id] = nil
      item.ms = i - item.started
      history[#history + 1] = item
      if #history > 4 then
        table.remove(history, 1)
      end
    end
    local expected = vim.tbl_values(live)
    table.sort(expected, function(a, b)
      if a.group ~= b.group then
        return groups[a.group] < groups[b.group]
      end
      return a.started < b.started
    end)
    assert.same(expected, rows(progress.api.items()))
    assert.same(history, rows(progress.api.history()))
  end)
end)

it("isolates LSP runs across missing ends, null fields, late reports and client stops", function()
  reset(5)
  local kinds = { "begin", "begin", "report", "report", "end", "full", "stop" }
  local run
  fuzz.check(3751, 180, function(rand, i)
    now = i
    local kind = kinds[rand(#kinds)]
    local percent = rand(2) == 1 and rand(0, 100) or nil
    local value = { kind = kind, percentage = percent or vim.NIL }
    if kind == "begin" then
      local title = rand(2) == 1 and "build " .. i or nil
      value.title = title or vim.NIL
      run = { status = "running", started = i, title = title or "", percent = percent }
    elseif run and run.status == "running" then
      if kind == "report" then
        run.percent = percent or run.percent
      elseif kind == "end" or kind == "stop" then
        run.status, run.finished = kind == "end" and "success" or "cancel", i
        if kind == "end" and run.percent then
          run.percent = 100
        end
      end
    end
    if run and run.finished and i - run.finished >= 5 then
      run = nil
    end

    if kind == "stop" then
      sources.sweep() -- synthetic client is absent
    else
      sources.lsp({ data = { client_id = 7, params = { token = "build", value = value } } })
    end
    local item = progress.api.items()[1]
    assert.same(run, item and {
      status = item.status,
      started = item.started,
      finished = item.finished,
      title = item.title,
      percent = item.percent,
    }, kind)
  end)
end)

it("deduplicates only lingering native results through history resizing, clears and clock jumps", function()
  local cfg = reset(5)
  local live, history = {}, {}
  local function expire()
    for id, item in pairs(live) do
      if now - item.at >= cfg.linger then
        live[id] = nil
      end
    end
  end

  fuzz.check(8617, 180, function(rand)
    now = now + rand(0, 3)
    expire()
    local op = rand(12)
    if op <= 3 then
      cfg = vim.tbl_extend("force", cfg, { linger = rand(0, 9), history_size = rand(0, 6) })
      store.configure(cfg)
      sources.configure(cfg)
    elseif op == 4 then
      local what = ({ "items", "history", "all" })[rand(3)]
      progress.api.clear(what)
      live = what == "history" and live or {}
      history = what == "items" and history or {}
    else
      local id = "build." .. rand(3)
      local old = live[id]
      local data = old and op <= 8 and old.data
        or {
          id = id,
          source = ({ "make", " test\tcli ", "test cli" })[rand(3)],
          text = { "result " .. rand(2) },
          status = ({ "success", "failed", "cancel" })[rand(3)],
        }
      sources.native({ data = data })
      if data.status ~= "cancel" and not (old and vim.deep_equal(old.data, data)) then
        live[id] = { at = now, data = data }
        history[#history + 1] = { id, data.status, data.text[1], now }
      end
    end
    expire()
    while #history > cfg.history_size do
      table.remove(history, 1)
    end
    local items = progress.api.items()
    assert.equal(vim.tbl_count(live), #items)
    for _, item in ipairs(items) do
      assert.equal(live[item.progress_id].at, item.finished)
    end
    assert.same(
      history,
      vim.tbl_map(function(item)
        return { item.progress_id, item.status, item.message, item.finished }
      end, progress.api.history())
    )
  end)
end)

it("keeps the original start, cancellation route and one history entry per overlapping spinner and AI pair", function()
  local ai = require("slop.services.ai")
  sources.start(function() end, function() end)
  fuzz.check(9059, 48, function(rand)
    reset(100)
    local pending = {}
    for i = 1, rand(2, 4) do
      local task = { id = "job." .. i, calls = 0, start = i, order = rand(3) }
      pending[i], now = task, i
      -- Native first, AI first, or only the spinner's final made it to the main loop.
      function task.echo(status)
        sources.native({ data = { source = "slop", id = task.id, status = status, text = { "step " .. i } } })
      end
      if task.order == 1 then
        task.echo("running")
        now = now + 1
      end
      ai.dispatch("chat", { progress_id = task.id }, task.id, nil, function() end, function(done)
        task.done = done
        return {
          id = i,
          is_active = function()
            return task.calls == 0
          end,
          cancel = function()
            task.calls = task.calls + 1
          end,
        }
      end)
    end
    for i = #pending, 1, -1 do
      if pending[i].order == 2 then
        now = now + 1
        pending[i].echo("running")
      end
    end
    local items = progress.api.items()
    assert.equal(#pending, #items)
    for i, item in ipairs(items) do
      assert.equal(pending[i].id, item.progress_id)
      pending[i].cancel_id = assert(item.cancel_id)
    end
    local expected = {}
    while #pending > 0 do
      local task = table.remove(pending, rand(#pending))
      assert.is_true(progress.api.cancel(task.cancel_id))
      assert.equal(1, task.calls)
      assert.equal(#expected, #progress.api.history())
      now = now + rand(1, 5)
      local status = ({ "success", "failed", "cancel" })[rand(3)]
      local err = status ~= "success" and { kind = status == "cancel" and "cancelled" or "http" } or nil
      if task.order ~= 3 and rand(2) == 1 then
        task.done(nil, nil, err)
        task.echo(status)
      else
        task.echo(status)
        task.done(nil, nil, err)
      end
      expected[#expected + 1] = { task.id, "native", status, now - task.start }
    end
    assert.same(
      expected,
      vim.tbl_map(function(item)
        return { item.detail, item.origin, item.status, item.ms }
      end, progress.api.history())
    )
  end)
end)

it("redraws only enabled groups after filtering, hiding and resizing a mixed-source window", function()
  local api, view = vim.api, require("slop.modules.progress.view")
  local editor = api.nvim_get_current_win()
  vim.o.laststatus, vim.o.showtabline = 2, 0
  local messages = { "文件", "one\r\ntwo", "a\0b", ("é"):rep(60), ("界"):rep(80) }
  fuzz.check(6833, 64, function(rand, i)
    local cfg = reset(20)
    local message = messages[rand(#messages)]
    for client = 1, 2 do
      for token = 1, client do
        local value = { kind = "begin", title = "index", message = message, percentage = rand(0, 100) }
        sources.lsp({ data = { client_id = client, params = { token = token, value = value } } })
      end
    end
    sources.ai_started({ id = i, kind = "chat", provider = message })
    for id, source in ipairs({ " build\tcli ", "mirror" }) do
      sources.native({ data = { id = id, source = source, text = { message }, status = "success" } })
    end
    local lsp, native, chat, ignore = rand(2) == 1, rand(2) == 1, rand(2) == 1, rand(2) == 1
    cfg.sources = { lsp = lsp, native = native, ai = { chat = chat } }
    cfg.ignore, cfg.lsp_mirror_sources = ignore and { " build\tcli " } or {}, { "mirror" }
    cfg.max_items, cfg.window.max_width = rand(2), rand(1, 30)
    cfg.window.border, cfg.window.zindex = rand(2) == 1 and "none" or "single", 40 + i
    cfg.window.x_padding = rand(0, 5) / 2
    local rows = rand(1, 10)
    cfg.window.y_padding = vim.o.lines - vim.o.cmdheight - 1 - (cfg.window.border == "none" and 0 or 2) - rows - 0.5
    sources.configure(cfg)
    view.configure(cfg)
    if rand(4) == 1 then
      progress.api.toggle()
    end
    view.render()
    local groups = {}
    for _, item in ipairs(progress.api.items()) do
      groups[item.group] = (groups[item.group] or 0) + 1
    end
    assert.same({
      ["lsp 1"] = lsp and 1 or nil,
      ["lsp 2"] = lsp and 2 or nil,
      slop = chat and 1 or nil,
      ["build cli"] = native and not ignore and 1 or nil,
      mirror = native and not lsp and 1 or nil,
    }, groups)
    if rand(4) == 1 then
      local h = view.show_history()
      local history = api.nvim_buf_get_lines(h.buf, 0, -1, false)
      h:close()
      assert.equal(2, #history)
      assert.matches("  mirror  ", history[1])
      assert.matches("  build cli  ", history[2])
    end
    assert.equal(editor, api.nvim_get_current_win())
    if not view.visible() or not next(groups) then
      assert.is_nil(view.win())
      return
    end
    local win = api.nvim_win_get_config((assert(view.win())))
    assert.equal(cfg.window.zindex, win.zindex)
    local lines = api.nvim_buf_get_lines(assert(view.buf()), 0, -1, false)
    local count = 2 * vim.tbl_count(groups) + (lsp and cfg.max_items - 1 or 0)
    assert.equal(math.min(rows, count), #lines)
    assert.equal(#lines, win.height)
    for _, line in ipairs(lines) do
      assert.equal(win.width, vim.fn.strdisplaywidth(line))
    end
  end)
end)
