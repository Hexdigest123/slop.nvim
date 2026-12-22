local h = require("helpers")

describe("progress cancellation", function()
  local p, ai, spinner, notices

  before_each(function()
    h.reset()
    notices = {}
    vim.notify = function(msg)
      notices[#notices + 1] = msg
    end
    h.source_plugin()
    require("slop").setup({ ui = { picker = "builtin" } })
    p = require("slop").progress
    ai = require("slop.services.ai")
    spinner = require("slop.core.ui.spinner")
  end)

  after_each(function()
    require("slop.core.registry").disable("progress")
  end)

  -- The service emits its real start/finish events. Hold the transport callback so the test controls
  -- when (or whether) the cancellation takes effect.
  local function request(source, progress_id)
    local job = { calls = 0 }
    local req = { source = source, progress_id = progress_id }
    ai.dispatch("chat", req, "provider", "model", function() end, function(done)
      job.done = done
      return {
        cancel = function()
          job.calls = job.calls + 1
          return job.accept
        end,
      }
    end)
    return job
  end

  local function ids()
    return require("slop.core.commands").complete("", "Slop progress cancel ")
  end

  local function local_transport(progress)
    require("slop").setup({
      ui = { picker = "builtin" },
      progress = progress,
      ai = { provider = "api", api = { service = "openai", model = "test", api_key = false } },
      context = false,
      todo = false,
    })
    local transport = { cancelled = 0 }
    require("slop.core.http").request = function(req)
      return {
        cancel = function()
          transport.cancelled = transport.cancelled + 1
          req.on_done(nil, { kind = "cancelled", message = "request cancelled" })
        end,
      }
    end
    return transport
  end

  it("cancels a real Edit through the builtin picker and releases its busy flag", function()
    local transport = local_transport()
    local dir = h.tmpdir("progress-edit")
    vim.fn.mkdir(dir .. "/.git", "p")
    h.write(dir .. "/a.txt", "original\n")
    vim.cmd.edit(vim.fn.fnameescape(dir .. "/a.txt"))
    local buf = vim.api.nvim_get_current_buf()
    local edit = require("slop").edit
    assert.truthy(edit.start({ lines = { 0, 0 }, instruction = "change" }))
    assert.equal(1, #p.items())
    assert.equal(1, vim.bo[buf].busy)
    vim.cmd("Slop progress cancel")
    h.feed("i<CR>")
    assert.truthy(vim.wait(1000, function()
      return transport.cancelled > 0
    end))
    assert.equal(1, transport.cancelled)
    assert.equal(0, vim.bo[buf].busy)
    assert.equal(0, #edit.requests())
    assert.equal(1, #p.history())
    assert.equal("cancel", p.history()[1].status)
    assert.same({ "original" }, vim.api.nvim_buf_get_lines(buf, 0, -1, false))
    vim.cmd.enew()
  end)

  it("shows a real REST transport cancellation once", function()
    local transport = local_transport()
    p.toggle()
    local final
    local listener = vim.api.nvim_create_autocmd("Progress", {
      pattern = "slop",
      callback = function(ev)
        if ev.data.status ~= "running" then
          final = ev.data
        end
      end,
    })
    require("slop.modules.rest.ai").ask("system", "question", h.tmpdir("progress-rest"), function() end)
    assert.equal(1, #p.items())
    local id = assert(p.items()[1].cancel_id)
    assert.is_true(p.cancel(id))
    vim.api.nvim_del_autocmd(listener)
    assert.equal(1, transport.cancelled)
    assert.equal("cancel", final.status)
    assert.same({ "cancelled" }, final.text)
    assert.equal(1, #p.history())
    assert.equal("slop rest", p.history()[1].title)
    assert.equal("cancel", p.history()[1].status)
  end)

  it("can cancel REST through the owning spinner when AI event tracking is disabled", function()
    local transport = local_transport({ sources = { ai = { chat = false } } })
    local message
    require("slop.modules.rest.ai").ask("system", "question", h.tmpdir("rest-spinner"), function(_, err)
      message = err
    end)
    assert.equal(1, #p.items())
    local id = assert(p.items()[1].cancel_id)
    assert.is_true(p.cancel(id))
    assert.truthy(vim.wait(1000, function()
      return message ~= nil
    end))
    assert.equal(1, transport.cancelled)
    assert.equal("cancel", p.history()[1].status)
    assert.is_false(p.cancel(id))
  end)

  it("completes live IDs and dispatches to the requested AI handle without predicting the result", function()
    local a, b = request("ask"), request("commit")
    local first, second = unpack(p.items())
    assert.same({ first.cancel_id, second.cancel_id }, ids())
    vim.cmd("Slop progress cancel " .. second.cancel_id)
    assert.equal(0, a.calls)
    assert.equal(1, b.calls)
    assert.equal(0, #p.history())
    assert.equal("running", p.items()[2].status)
    b.done(nil, nil, { kind = "cancelled" })
    assert.equal("cancel", p.history()[1].status)
    assert.same({ first.cancel_id }, ids())
    assert.is_false(p.cancel(second.cancel_id))
    a.accept = false
    assert.is_false(p.cancel(first.ai_id))
    assert.equal(1, a.calls)
    a.done("finished anyway")
    assert.equal("success", p.history()[2].status)
    assert.same({}, ids())
  end)

  it("prefers the native owner for a paired edit and dispatches even while the window is hidden", function()
    local edit, calls = nil, 0
    edit = spinner.progress({
      title = "slop edit",
      on_cancel = function()
        calls = calls + 1
        edit:finish("cancel", "cancelled")
      end,
    })
    local job = request("edit", edit.id)
    assert.equal(edit.id, p.items()[1].cancel_id)
    assert.same({ edit.id }, ids())
    p.toggle()
    vim.cmd("Slop progress cancel " .. edit.id)
    assert.equal(1, calls)
    assert.equal(0, job.calls)
    job.done(nil, nil, { kind = "cancelled" })
    assert.equal(1, #p.history())
    assert.equal("cancel", p.history()[1].status)
    assert.is_false(p.cancel(edit.id))
    assert.equal(1, calls)
  end)

  it("uses the AI handle while a paired REST spinner has no callback", function()
    local rest = spinner.progress({ title = "slop rest" })
    local job = request("rest", rest.id)
    local item = p.items()[1]
    assert.equal(tostring(item.ai_id), item.cancel_id)
    assert.is_true(p.cancel(item.cancel_id))
    assert.equal(1, job.calls)
    job.done(nil, nil, { kind = "cancelled" })
    assert.is_nil(p.items()[1].cancel_id)
    assert.equal(0, #p.history())
    rest:finish("cancel")
    assert.equal(1, #p.history())
  end)

  it("offers only supported tasks, and neither dismissal nor an ignored callback finishes one", function()
    local calls = 0
    local edit = spinner.progress({
      title = "slop edit",
      on_cancel = function()
        calls = calls + 1
      end,
    })
    local plain = spinner.progress({ title = "plain" })
    vim.api.nvim_echo({ { "external" } }, false, { kind = "progress", status = "running", source = "other" })
    vim.api.nvim_exec_autocmds("LspProgress", {
      pattern = "begin",
      data = { client_id = 11, params = { token = "x", value = { kind = "begin", title = "indexed" } } },
    })
    local list, opts
    package.loaded["slop.core.ui.picker"] = {
      pick = function(items, options)
        list, opts = items, options
      end,
    }
    vim.cmd("Slop progress cancel")
    assert.equal(1, #list)
    assert.matches("slop edit", opts.format(list[1]))
    assert.equal(edit.id, list[1].cancel_id)
    opts.on_select(nil)
    assert.equal(0, calls)
    assert.is_false(p.cancel(plain.id))
    assert.is_true(p.cancel())
    opts.on_select(list[1])
    assert.equal(1, calls)
    assert.equal(0, #p.history())
    assert.equal("running", p.items()[1].status)
    edit:finish("failed", "busy")
    assert.equal("failed", p.history()[1].status)
    assert.is_false(p.cancel())
    assert.matches("no cancellable", notices[#notices])
    plain:finish()
  end)

  it("rejects stale picker choices after completion, a clear with ID reuse, or disabling progress", function()
    local calls = 0
    local task = spinner.progress({
      title = "slop edit",
      on_cancel = function()
        calls = calls + 1
      end,
    })
    local accept
    package.loaded["slop.core.ui.picker"] = {
      pick = function(items, opts)
        accept = function()
          opts.on_select(items[1])
        end
      end,
    }
    assert.is_true(p.cancel())
    p.clear()
    task:update("same spinner, new entry")
    accept()
    assert.equal(0, calls)
    assert.is_true(p.cancel())
    task:finish("success")
    accept()
    assert.equal(0, calls)
    local job = request("ask")
    assert.is_true(p.cancel())
    require("slop.core.registry").disable("progress")
    accept()
    assert.equal(0, job.calls)
    job.done("answer")
  end)
end)
