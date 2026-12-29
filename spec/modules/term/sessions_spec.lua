local fuzz = require("fuzz")
local h = require("helpers")
local api, fn = vim.api, vim.fn

describe("term session transitions", function()
  local start, wait, stop, send = fn.jobstart, fn.jobwait, fn.jobstop, api.nvim_chan_send
  local term, core, jobs, sent

  local function finish(job, code)
    local run = jobs[job]
    jobs[job] = nil
    run.exit(job, code)
  end

  before_each(function()
    h.reset()
    -- Real terminal buffers, but no child processes. Only the test controls job exits.
    jobs, sent = {}, nil
    fn.jobstart = function(_, opts)
      local job = api.nvim_open_term(0, {})
      jobs[job] = { buf = api.nvim_get_current_buf(), exit = opts.on_exit }
      return job
    end
    fn.jobwait = function(ids)
      return { jobs[ids[1]] and -1 or 0 }
    end
    fn.jobstop = function(job)
      finish(job, 0)
      return 1
    end
    api.nvim_chan_send = function(job)
      sent = core.from_buf(jobs[job].buf)
    end
    local slop = require("slop")
    slop.setup({ term = { shell = { "mock" }, layout = "split", start_insert = false, close_on_exit = "success" } })
    term, core = slop.term, require("slop.core.term")
  end)

  after_each(function()
    for _, t in ipairs(core.list({ hidden = true })) do
      t:kill()
    end
    fn.jobstart, fn.jobwait, fn.jobstop, api.nvim_chan_send = start, wait, stop, send
    vim.cmd("silent! tabonly!")
  end)

  it("rejects a picker result if the core object has restarted since the list opened", function()
    local first = term.use("a")
    local second = term.use("b")
    term.hide()
    local choose
    local picker = require("slop.core.ui.picker")
    local pick = picker.pick
    picker.pick = function(items, opts)
      choose = function()
        opts.on_select(items[1])
      end
    end
    term.use()
    picker.pick = pick
    local job = first.job
    first:kill()
    first:show({ enter = false })
    assert.not_equal(job, first.job)
    assert.equal(second, term.term())
    choose()
    assert.equal(second, term.term())
  end)

  it("keeps a replacement session when an old handle restarts after its name was reclaimed", function()
    local old = term.use("build")
    term.kill()
    local replacement = term.use("build")
    term.hide()
    old:show({ enter = false })
    assert.is_true(old:is_running())
    assert.same({ { name = "build", term = replacement, selected = true } }, term.list())
    assert.equal(replacement, term.term())
    old:focus()
    assert.is_true(term.send("sample", { submit = false }))
    assert.equal(old.job, sent.job)
    local job = old.job
    finish(job, 1)
    assert.truthy(vim.wait(100, function()
      return old.exit_code == 1
    end))
    sent = nil
    assert.is_true(term.send("sample", { submit = false }))
    assert.not_equal(job, old.job)
    assert.equal(old, sent)
    old:focus()
    term.kill()
    assert.is_false(old:is_running())
    assert.is_true(replacement:is_running())
    assert.equal(replacement, term.term())
  end)

  it("routes actions across tabs through exits, kills, replacements and in-place restarts", function()
    local sources = { api.nvim_get_current_win() }
    vim.cmd("tab split")
    sources[2] = api.nvim_get_current_win()
    local names = { "Build", "build", "default" }
    local ops = { "use", "exit", "kill", "restart", "hide", "send" }
    local selected, sessions, exited, visible = "default", {}, {}, {}
    local function remove(name)
      sessions[name], exited[name] = nil, nil
      for i = 1, 2 do
        if visible[i] == name then
          visible[i] = nil
        end
      end
    end

    fuzz.check(63173, 96, function(rand)
      local tab = rand(2)
      api.nvim_set_current_win(sources[tab])
      local target = selected
      if visible[tab] and rand(2) == 1 then
        target = visible[tab] -- a terminal addresses itself even after a selection in the other tab
        api.nvim_set_current_win(sessions[target]:windows()[1])
      end
      local t = sessions[target]
      assert.equal(t, term.term())
      local op = ops[rand(#ops)]
      if op == "exit" and t and not exited[target] then
        local code = rand(0, 1)
        finish(t.job, code)
        assert.truthy(vim.wait(100, function()
          return t.exit_code == code
        end))
        if code == 0 then
          remove(target)
        else
          exited[target] = true
        end
      elseif op == "kill" and t then
        term.kill()
        remove(target)
      elseif op == "restart" and t then
        local job = t.job
        t:kill()
        remove(target)
        assert.equal(t, t:show())
        assert.not_equal(job, t.job)
        sessions[target], visible[tab] = t, target
      elseif op == "hide" and t then
        term.hide()
        if visible[tab] == target then
          visible[tab] = nil
        end
      else
        local name = op == "send" and target or names[rand(#names)]
        local old = sessions[name]
        if exited[name] and (op == "send" or visible[tab] ~= name) then
          remove(name)
        end
        if op == "send" then
          sent = nil
          assert.is_true(term.send("sample", { submit = false }))
          t = assert(sent)
        else
          t = assert(term.use(name))
          selected = name
        end
        if sessions[name] then
          assert.equal(old, t)
        else
          assert.not_equal(old, t)
        end
        assert.equal(name == "default" and "mock" or name, t.name)
        sessions[name], visible[tab] = t, name
      end

      local expected = {}
      for _, name in ipairs(names) do
        if sessions[name] and not exited[name] then
          expected[#expected + 1] = { name = name, term = sessions[name], selected = name == selected }
        end
      end
      assert.equal(#expected, vim.tbl_count(jobs))
      for i, win in ipairs(sources) do
        api.nvim_set_current_win(win)
        assert.equal(sessions[selected], term.term())
        assert.same(expected, term.list())
        assert.equal(visible[i] and 2 or 1, #api.nvim_tabpage_list_wins(0))
        if visible[i] then
          assert.is_true(sessions[visible[i]]:is_visible())
        end
      end
    end)
  end)
end)
