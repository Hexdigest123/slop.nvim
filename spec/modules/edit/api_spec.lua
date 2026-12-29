local h = require("helpers")
local api = vim.api

describe("edit over API", function()
  local slop, edit, requests, calls, started, done, dir, opts

  local function open(name, text)
    local path = dir .. "/" .. name
    h.write(path, text)
    vim.cmd.edit(path)
    return api.nvim_get_current_buf(), path
  end

  local function lines(buf)
    return api.nvim_buf_get_lines(buf, 0, -1, false)
  end

  -- Keep the actual adapter, provider stop handling and progress events. Only transport is fake.
  local function reply(i, text, reason)
    calls[i].on_done({
      status = 200,
      json = function()
        return { choices = { { message = { content = text }, finish_reason = reason or "stop" } } }
      end,
    })
  end

  local function replace(i, text, reason)
    reply(i, "<slop:replacement>\n" .. text .. "\n</slop:replacement>", reason)
  end

  before_each(function()
    h.reset()
    vim.cmd("silent! %bwipeout!")
    vim.notify = function() end
    dir = h.tmpdir("edit-api")
    vim.fn.mkdir(dir .. "/.git", "p")
    vim.cmd.cd(dir)
    opts = {
      ai = { provider = "api", api = { service = "openai", model = "test", api_key = false } },
      edit = { apply = "auto" },
    }
    slop = require("slop")
    slop.setup(opts)
    edit = slop.edit
    requests = require("slop.modules.edit.request")
    calls, started, done = {}, {}, {}
    require("slop.core.http").request = function(req)
      calls[#calls + 1] = req
      return { cancel = function() end }
    end
    local events = require("slop.core.events")
    events.on("ai", "RequestStarted", function(data)
      started[#started + 1] = data
    end)
    events.on("edit", "Done", function(data)
      done[#done + 1] = data
    end)
  end)

  after_each(function()
    requests.reset()
    require("slop.core.ui.diff").close_all()
  end)

  it("preserves the suffix on a partially accepted characterwise refine and its rejection", function()
    opts.edit.apply = "diff"
    slop.setup(opts)
    local b = open("snippet.txt", "before foo\nmiddle\nbar TAIL\n")
    local id = edit.start({ range = { 0, 7, 2, 3 }, instruction = "revise" })
    replace(1, "FOO\nmiddle\nX")
    api.nvim_win_set_cursor(0, { 3, 0 })
    h.feed("ga")
    assert.is_true(requests.active[id]:refine("try again"))
    replace(2, "Another\nmiddle\nEND")
    assert.same({ "before Another", "middle", "END TAIL" }, lines(b))
    h.feed("gR")
    assert.same({ "before foo", "middle", "X TAIL" }, lines(b))
  end)

  it("attaches named skills and every distinct rules file, which no agent has read", function()
    opts.ai.skills = { max_chars = 60 }
    opts.edit.apply = "diff"
    slop.setup(opts)
    h.write(dir .. "/AGENTS.md", "Use tabs.")
    h.write(dir .. "/CLAUDE.md", "Use tabs.\n")
    h.write(dir .. "/.nvim/skills/cloudflare/SKILL.md", "Deploy with wrangler.\n")
    h.write(dir .. "/.nvim/skills/cloudflare/d1.md", ("The binding is DB.\n"):rep(9))
    h.write(dir .. "/.nvim/skills/testing.md", "Use fakes.\n")
    open("worker.txt", "original\n")
    local id = edit.start({ lines = { 0, 0 }, instruction = "integrate cloudflare" })
    local text = calls[1].body.messages[1].content
    assert.truthy(text:find('<project_rules path="AGENTS.md">\nUse tabs.', 1, true))
    assert.falsy(text:find("CLAUDE.md", 1, true))
    assert.truthy(text:find("Deploy with wrangler.\n</file>\n</skill>", 1, true))
    assert.falsy(text:find("d1.md", 1, true), "an API model cannot open the file")
    replace(1, "changed")
    assert.is_true(requests.active[id]:refine("cloudflare, but testing first"))
    local messages = calls[2].body.messages
    assert.equal(text, messages[1].content)
    assert.truthy(messages[3].content:find("Use fakes.", 1, true))
    assert.falsy(messages[3].content:find("wrangler", 1, true))
  end)

  it("rejects nested replacement tags before auto-accept", function()
    local b = open("example.txt", "original\n")
    edit.start({ lines = { 0, 0 }, instruction = "change" })
    replace(1, "ONE<slop:replacement>TWO</slop:replacement>THREE")
    assert.equal("failed", done[1].result)
    assert.same({ "original" }, lines(b))
  end)

  it("cancels the request under the cursor when two share a line", function()
    open("example.txt", "foo bar baz\n")
    local left = edit.start({ range = { 0, 0, 0, 3 }, instruction = "left" })
    local right = edit.start({ range = { 0, 8, 0, 11 }, instruction = "right" })
    api.nvim_win_set_cursor(0, { 1, 9 })
    assert.is_true(edit.cancel())
    assert.equal(right, done[1].id)
    assert.equal(left, edit.requests()[1].id)
    local point = edit.start({ range = { 0, 4, 0, 4 }, instruction = "insert" })
    api.nvim_win_set_cursor(0, { 1, 4 })
    assert.is_true(edit.cancel())
    assert.equal(point, done[2].id)
    assert.equal(left, edit.requests()[1].id)
  end)

  it("refuses a stale prompt and redacts persisted Edit and refine history", function()
    local token = "AKIA" .. ("X"):rep(16)
    local b = open("example.txt", "original\n")
    edit.start({ lines = { 0, 0 } })
    api.nvim_buf_set_lines(0, 0, -1, false, { "stale " .. token })
    opts.ai.api.model, opts.edit.apply = "changed", "diff"
    slop.setup(opts)
    h.feed("<C-s>")
    assert.equal(0, #calls)
    edit.start({ lines = { 0, 0 } })
    api.nvim_buf_set_lines(0, 0, -1, false, { "remove " .. token })
    h.feed("<C-s>")
    replace(1, "proposal")
    requests.list()[1]:refine_prompt()
    api.nvim_buf_set_lines(0, 0, -1, false, { "replace " .. token })
    h.feed("<C-s>")
    assert.same({ "replace <redacted>", "remove <redacted>" }, require("slop.core.ui.input").history("edit", b))
    assert.falsy(h.read(dir .. "/.nvim/state/ui/input_history.json"):find(token, 1, true))
  end)

  it("pairs Edit events and releases progress on synchronous startup cancellation", function()
    local b = open("example.txt", "original\n")
    local order = {}
    for _, name in ipairs({ "Start", "Done" }) do
      require("slop.core.events").on("edit", name, function()
        order[#order + 1] = name
      end)
    end
    for step = 1, 2 do -- initial progress, then the update just before sending
      order = {}
      local updates, progress = 0, nil
      api.nvim_create_autocmd("Progress", {
        pattern = "slop",
        callback = function(ev)
          updates = updates + 1
          if updates == step then
            progress = ev.data.id
            edit.cancel("all")
            return true
          end
        end,
      })
      assert.is_nil(edit.start({ lines = { 0, 0 }, instruction = "change" }))
      assert.same({ "Start", "Done" }, order)
      assert.equal(0, #calls)
      assert.equal(0, vim.bo[b].busy)
      assert.falsy(require("slop.core.ui.spinner").can_cancel(progress))
    end
  end)

  it("publishes success only after applying the answer, even if a Progress handler reloads the file", function()
    local b, path = open("reload.txt", "original\n")
    local id = edit.start({ lines = { 0, 0 }, instruction = "change" })
    local cancelled
    api.nvim_create_autocmd("Progress", {
      once = true,
      pattern = "slop",
      callback = function()
        cancelled = edit.cancel(id)
        h.write(path, "reloaded\n")
        vim.cmd("silent edit!")
      end,
    })
    replace(1, "proposal")
    assert.is_false(cancelled)
    assert.same({ "reloaded" }, lines(b))
    assert.equal("accepted", done[1].result)
    assert.same({}, edit.requests())
    assert.equal(0, vim.bo[b].busy)
  end)

  it("keeps a refinement started by a Progress handler cancellable", function()
    opts.edit.apply = "diff"
    slop.setup(opts)
    local b = open("refine.txt", "original\n")
    local id = edit.start({ lines = { 0, 0 }, instruction = "change" })
    api.nvim_create_autocmd("Progress", {
      once = true,
      pattern = "slop",
      callback = function()
        requests.active[id]:refine("try again")
      end,
    })
    replace(1, "proposal")
    assert.equal(1, vim.bo[b].busy)
    local spinner = require("slop.core.ui.spinner")
    assert.is_true(spinner.cancel(started[2].progress_id))
    replace(2, "late")
    assert.is_false(spinner.can_cancel(started[2].progress_id))
    assert.equal(0, vim.bo[b].busy)
    assert.same({ "original" }, lines(b))
    assert.equal("cancelled", done[1].result)
  end)

  it("clips Git message context and implicit scope, and refuses ranges crossing the diff", function()
    local b = open(".git/COMMIT_EDITMSG", "subject\nbody\ndiff --git a/.env b/.env\n+TOKEN=PRIVATE\n")
    vim.bo[b].filetype = ""
    assert.is_nil(edit.start({ lines = { 0, 2 }, instruction = "change" }))
    assert.is_nil(edit.start({ range = { 3, 1, 3, 3 }, instruction = "change" }))
    assert.is_nil(edit.start({ range = { 0, 0, -1, 1 }, instruction = "change" }))
    assert.is_nil(edit.start({ lines = { 1, 99 }, instruction = "change" }))
    assert.same({}, calls)
    local id = edit.start({ lines = { 0, 0 }, instruction = "change @.git/COMMIT_EDITMSG" })
    local text = calls[1].body.messages[1].content
    assert.matches("<after>\nbody\n</after>", text)
    assert.falsy(text:find("PRIVATE") or text:find("diff %-%-git"))
    assert.is_true(edit.cancel(id))
    assert.truthy(edit.start({ instruction = "change" }))
    assert.matches("<region>\nsubject\nbody\n</region>", calls[2].body.messages[1].content)
    replace(2, "better\nbody")
    assert.same({ "better", "body", "diff --git a/.env b/.env", "+TOKEN=PRIVATE" }, lines(b))
  end)

  it("rejects a provider cutoff after a complete tag and an unfinished replacement with a fence", function()
    local b, path = open("readme.md", "original\n")
    local token = "AKIA" .. ("X"):rep(16)
    local id = edit.start({ lines = { 0, 0 }, instruction = "build" })
    assert.equal("edit", started[1].source)
    assert.truthy(started[1].progress_id)
    assert.equal(requests.active[id]._progress.id, started[1].progress_id)
    replace(1, "partial " .. token, "length")
    assert.equal("failed", done[1].result)
    local recovered = vim.fn.bufnr("slop://edit/output-" .. id)
    assert.truthy(recovered > 0)
    assert.equal(path, vim.b[recovered].slop_secret_path)
    assert.same({ "<slop:replacement>", "partial <redacted>", "</slop:replacement>" }, lines(recovered))
    assert.falsy(vim.inspect(require("slop.core.log").entries()):find(token, 1, true))
    assert.equal(b, api.nvim_get_current_buf())
    assert.same({ "original" }, lines(b))
    local next_id = edit.start({ lines = { 0, 0 }, instruction = "build" })
    reply(2, "<slop:replacement>\n# Build\n```sh\nmake build\n```\n")
    assert.equal("failed", done[2].result)
    assert.same({ "original" }, lines(b))
    assert.same({}, require("slop.core.ui.diff").list(b))
    assert.truthy(vim.fn.bufnr("slop://edit/output-" .. next_id) > 0)
  end)

  for _, cmd in ipairs({ "cd", "lcd" }) do
    it("keeps the original markerless context directory across :" .. cmd, function()
      opts.edit.apply = "diff"
      slop.setup(opts)
      vim.fn.delete(dir .. "/.git", "d")
      local other = h.tmpdir("other")
      h.write(dir .. "/guide.txt", "original directory")
      h.write(other .. "/guide.txt", "unrelated directory")
      local b, path = open("loose.lua", "original\n")
      assert.is_nil(require("slop.core.project").find_root(path))
      local id = edit.start({ lines = { 0, 0 }, instruction = "change" })
      if cmd == "lcd" then
        vim.cmd.new()
      end
      vim.cmd[cmd](other)
      replace(1, "first")
      assert.same({ "first" }, lines(b))
      local req = requests.active[id]
      assert.is_true(req:refine("follow @guide.txt"))
      local text = calls[2].body.messages[3].content
      assert.matches("original directory", text)
      assert.falsy(text:find("unrelated directory", 1, true))
      replace(2, "second")
      assert.is_true(req.diff:reject_all())
      assert.same({ "original" }, lines(b))
      assert.equal(other, vim.fn.getcwd())
    end)
  end

  it("still detects a new project marker at the former cwd fallback", function()
    vim.fn.delete(dir .. "/.git", "d")
    local b = open("loose.lua", "original\n")
    edit.start({ lines = { 0, 0 }, instruction = "change" })
    vim.fn.mkdir(dir .. "/.git", "p")
    replace(1, "wrong")
    assert.equal("failed", done[1].result)
    assert.same({ "original" }, lines(b))
  end)

  for _, external in ipairs({ false, true }) do
    it("allows only a root marker created by refine history (external=" .. tostring(external) .. ")", function()
      opts.project = { root_markers = { ".git", ".nvim" } }
      opts.edit.apply = "diff"
      slop.setup(opts)
      vim.fn.delete(dir .. "/.git", "d")
      local b, path = open("loose.lua", "original\n")
      assert.is_nil(require("slop.core.project").find_root(path))
      local id = edit.start({ lines = { 0, 0 }, instruction = "change" })
      replace(1, "first")
      local req = requests.active[id]
      req:refine_prompt()
      api.nvim_buf_set_lines(0, 0, -1, false, { "another version" })
      if external then
        vim.fn.mkdir(dir .. "/.git", "p")
      end
      h.feed("<C-s>")
      assert.equal(dir, require("slop.core.project").find_root(path))
      assert.equal(external and 1 or 2, #calls)
      if not external then
        replace(2, "second")
      end
      assert.same({ external and "first" or "second" }, lines(b))
      assert.is_true(req.diff:reject_all())
      assert.same({ "original" }, lines(b))
    end)
  end

  it("can refine a model key after an in-flight edit without accepting over the user's work", function()
    local token = "AKIA" .. ("X"):rep(16)
    local b = open("key.lua", "local key\n")
    local id = edit.start({ lines = { 0, 0 }, instruction = "set key" })
    api.nvim_buf_set_text(b, 0, 9, 0, 9, { " -- mine" })
    replace(1, 'local key = "' .. token .. '"')
    local req = requests.active[id]
    assert.is_true(req.diff.opts.conflict)
    assert.is_true(req:refine("use the environment instead"))
    assert.same({ "local key -- mine" }, lines(b))
    local replay = vim.inspect(calls[2].body.messages)
    assert.falsy(replay:find(token, 1, true))
    assert.falsy(replay:find("mine", 1, true))
    replace(2, 'local key = os.getenv("AWS_ACCESS_KEY_ID")')
    assert.is_true(req.diff.opts.conflict)
    assert.is_true(req.diff:reject_all())
    assert.same({ "local key -- mine" }, lines(b))
  end)

  it("can refine a model-supplied key without replaying it or allowing secret source text", function()
    opts.edit.apply = "diff"
    slop.setup(opts)
    local token = "AKIA" .. ("X"):rep(16)
    local b = open("key.lua", "local key\n")
    local id = edit.start({ lines = { 0, 0 }, instruction = "set key" })
    replace(1, 'local key = "' .. token .. '"')
    local req = requests.active[id]
    assert.is_nil(edit.start({ lines = { 0, 0 }, instruction = "fresh edit" }))
    assert.is_true(req:refine("use the environment instead"))
    assert.same({ "local key" }, lines(b))
    assert.equal(2, #calls)
    local messages = calls[2].body.messages
    assert.matches('local key = "<redacted>"', messages[2].content)
    assert.falsy(vim.inspect(messages):find(token, 1, true))
    replace(2, 'local key = os.getenv("AWS_ACCESS_KEY_ID")')
    assert.is_true(req.diff:reject_all())
    assert.same({ "local key" }, lines(b))
  end)

  it("keeps the secret check for user edits to a proposal", function()
    opts.edit.apply = "diff"
    slop.setup(opts)
    local b = open("key.lua", "local key\n")
    local id = edit.start({ lines = { 0, 0 }, instruction = "set key" })
    replace(1, "local key = nil")
    local req = requests.active[id]
    api.nvim_buf_set_text(b, 0, 12, 0, 15, { "AKIA" .. ("X"):rep(16) })
    assert.is_false(req:refine("again"))
    assert.is_true(req.diff:is_active())
    assert.equal(1, #calls)
  end)

  it("cancels the live range under the cursor when requests are adjacent", function()
    open("adjacent.lua", "first\nsecond\n")
    local first = edit.start({ lines = { 0, 0 }, instruction = "first" })
    local second = edit.start({ lines = { 1, 1 }, instruction = "second" })
    api.nvim_win_set_cursor(0, { 2, 0 })
    assert.is_true(edit.cancel())
    assert.equal(second, done[1].id)
    assert.equal(first, edit.requests()[1].id)
  end)

  it("requires the actual line before the next spinner tick, including after a deletion", function()
    for i, case in ipairs({
      { "ccfooUser<Esc>", "later", { "fooUser", "later" } },
      { "dd", "fooUser", { "fooUser" } },
      { "dd", "foo", { "foo" } },
    }) do
      local b = open(("line%d.lua"):format(i), "foo\n" .. case[2] .. "\n")
      local id = edit.start({ lines = { 0, 0 }, instruction = "upper" })
      h.feed("gg" .. case[1])
      replace(i, "FOO")
      assert.equal("failed", done[i].result)
      assert.same(case[3], lines(b))
      assert.truthy(vim.fn.bufnr("slop://edit/output-" .. id) > 0)
    end
  end)

  it("keeps only the surviving blank line when a concurrent edit removes one at EOF", function()
    for i, cut in ipairs({ 1, 2, 2 }) do
      local b = open("blank" .. i .. ".txt", "before\n\n\n")
      local upper = edit.start({ lines = { 1, 1 }, instruction = "upper" })
      local lower = edit.start({ lines = { 2, 2 }, instruction = "lower" })
      local removed, kept = requests.active[upper], requests.active[lower]
      if cut == 2 then
        removed, kept = kept, removed
      end
      -- Either delete one line directly or trim the last blank from a larger edit.
      edit.start({ lines = { i == 3 and 0 or cut, cut }, instruction = "delete" })
      replace(#calls, i == 3 and "before\n" or "")
      assert.same({ "before", "" }, lines(b))
      assert.is_nil(removed:region())
      assert.same({ 1, 0, 1, 0 }, kept:region())
      vim.cmd("silent undo")
      assert.same({ cut, 0, cut, 0 }, removed:region())
      assert.same({ 3 - cut, 0, 3 - cut, 0 }, kept:region())
      vim.cmd("silent redo")
      assert.is_nil(removed:region())
      assert.same({ 1, 0, 1, 0 }, kept:region())
      assert.is_true(edit.cancel("all"))
    end
  end)

  it("avoids guessing which blank an external preview deleted at EOF", function()
    local b = open("external.txt", "before\n\n\n")
    local id = edit.start({ lines = { 2, 2 }, instruction = "fill" })
    local other = require("slop.core.ui.diff").show(b, { 2, 3 }, {}, { keymaps = false })
    assert.is_nil(requests.active[id]:region())
    assert.is_true(other:reject_all())
    assert.same({ 2, 0, 2, 0 }, requests.active[id]:region())
    replace(1, "filled")
    assert.same({ "before", "", "filled" }, lines(b))
  end)

  it("invalidates old tracks on :bdelete even if Neovim reuses buffer and mark ids", function()
    local b, path = open("again.lua", "foo\nmiddle\nfoo\n")
    local old = edit.start({ lines = { 0, 0 }, instruction = "old" })
    local ui = require("slop.modules.edit.ui")
    ui.render_status(requests.active[old], "*")
    vim.cmd.bdelete()
    assert.is_nil(edit.start({ buf = b, lines = { 0, 0 }, instruction = "closed" }))
    vim.cmd.edit(path)
    assert.equal(b, api.nvim_get_current_buf())
    local new = edit.start({ lines = { 2, 2 }, instruction = "new" })
    ui.render_status(requests.active[new], "*")
    replace(1, "wrong")
    assert.equal("failed", done[1].result)
    assert.same({ "foo", "middle", "foo" }, lines(b))
    assert.same({ 2, 0, 2, 3 }, requests.active[new]:region())
    local status = require("slop.core.util").ns("edit.status")
    assert.equal(1, #api.nvim_buf_get_extmarks(b, status, 0, -1, {}))
    replace(2, "right")
    assert.same({ "foo", "middle", "right" }, lines(b))
    assert.equal("accepted", done[2].result)
    assert.equal(0, vim.bo[b].busy)
  end)

  it("preserves a newer review when the earlier buffer's reply arrives last", function()
    opts.edit.apply = "diff"
    slop.setup(opts)
    local b, path = open("again.lua", "foo\nmiddle\nfoo\n")
    edit.start({ lines = { 0, 0 }, instruction = "old" })
    vim.cmd.bdelete()
    vim.cmd.edit(path)
    local id = edit.start({ lines = { 2, 2 }, instruction = "new" })
    replace(2, "right")
    local hd = requests.active[id].diff
    replace(1, "wrong")
    assert.equal("failed", done[1].result)
    assert.is_true(hd:is_active())
    assert.same({ "foo", "middle", "right" }, lines(b))
    assert.is_true(hd:reject_all())
    assert.same({ "foo", "middle", "foo" }, lines(b))
  end)

  it("never revives pending prompt or running request marks on :edit!", function()
    local b = open("reload.lua", "old\n")
    edit.start({ lines = { 0, 0 }, instruction = "running" })
    edit.start({ lines = { 0, 0 } })
    local prompt = api.nvim_get_current_buf()
    api.nvim_buf_set_lines(prompt, 0, -1, false, { "pending" })
    api.nvim_buf_call(b, function()
      vim.cmd("edit!")
    end)
    h.feed("<C-s>")
    assert.equal(1, #calls)
    replace(1, "wrong")
    assert.equal("failed", done[1].result)
    assert.same({ "old" }, lines(b))
  end)

  it("keeps the sent baseline on refine and resolves new live, redacted @files", function()
    local token = "ghp_" .. ("x"):rep(36)
    h.write(dir .. "/.env", "TOKEN=blocked-value")
    local helper = open("guide.txt", "disk text")
    local b = open("rewrite.lua", "first\nsecond\n")
    api.nvim_buf_set_lines(helper, 0, -1, false, { "live " .. token })
    local id = edit.start({ lines = { 0, 1 }, instruction = "upper" })
    local req = requests.active[id]
    api.nvim_buf_set_text(b, 1, 6, 1, 6, { "-USER" })
    replace(1, "FIRST\nSECOND")
    assert.is_true(req.diff.opts.conflict)
    assert.is_true(req:refine("again @guide.txt @.env"))
    assert.not_equal(started[1].progress_id, started[2].progress_id)
    assert.equal(req._progress.id, started[2].progress_id)
    local messages = calls[2].body.messages
    assert.matches("<region>\nfirst\nsecond\n</region>", messages[1].content)
    assert.matches('<file path="guide.txt">\nlive <redacted>\n</file>', messages[3].content)
    assert.falsy(vim.inspect(messages):find("blocked-value", 1, true))
    assert.falsy(vim.inspect(messages):find(token, 1, true))
    replace(2, "first\nSECOND")
    assert.is_true(req.diff:is_active())
    assert.is_true(req.diff.opts.conflict)
    assert.is_true(req.diff:reject_all())
    assert.same({ "first", "second-USER" }, lines(b))
  end)

  for _, change in ipairs({ "policy", "attachment policy", "source", "route" }) do
    it("leaves the review intact and sends nothing after a change of " .. change, function()
      opts.edit.apply = "diff"
      opts.ai.agents = { other = { cmd = { "unused-test-agent" } } }
      slop.setup(opts)
      h.write(dir .. "/guide.txt", "private after change")
      local b = open("review.lua", "original\n")
      local id = edit.start({ lines = { 0, 0 }, instruction = "update @guide.txt" })
      replace(1, "preview")
      local req = requests.active[id]
      if change == "source" then
        api.nvim_buf_set_name(b, dir .. "/other.lua")
      elseif change == "route" then
        edit.agent("other")
      else
        opts.secrets = { block = { change == "policy" and "review.lua" or "guide.txt" } }
        slop.setup(opts)
      end
      assert.is_false(req:refine("again"))
      assert.is_true(req.diff:is_active())
      assert.same({ "preview" }, lines(b))
      assert.equal(1, #calls)
      assert.is_true(req.diff:reject_all())
      assert.same({ "original" }, lines(b))
    end)
  end
end)
