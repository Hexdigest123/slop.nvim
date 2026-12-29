local h = require("helpers")

local api = vim.api

local function lsp(kind, token, value, client_id)
  value.kind = kind
  api.nvim_exec_autocmds("LspProgress", {
    pattern = kind,
    modeline = false,
    data = { client_id = client_id or 7, params = { token = token, value = value } },
  })
end

local function echo(text, opts)
  return api.nvim_echo({ { text } }, false, vim.tbl_extend("force", { kind = "progress", source = "myplug" }, opts))
end

-- 0.13 reserves source="nvim" for its own messages; small writes may emit no progress at all.
local function write_event(text, status)
  api.nvim_exec_autocmds("Progress", {
    pattern = "nvim",
    modeline = false,
    data = { source = "nvim", id = "bufwrite", text = { text }, status = status },
  })
end

local function ai(event, data)
  api.nvim_exec_autocmds("User", { pattern = "SlopAi" .. event, modeline = false, data = data })
end

local function wait(fn, ms)
  return vim.wait(ms or 2000, fn, 10)
end

-- headless specs have no UI attached; tests that need one (echo suppression) stub this
local list_uis = api.nvim_list_uis
local function with_ui()
  api.nvim_list_uis = function()
    return { { chan = 1, width = 100, height = 30 } }
  end
end

describe("progress module", function()
  local slop, p, view, clients

  local function setup(opts)
    require("slop.config").setup({ progress = opts or {} })
    p = slop.progress
    view = require("slop.modules.progress.view")
  end

  local function text()
    local buf = assert(view.buf())
    return table.concat(api.nvim_buf_get_lines(buf, 0, -1, false), "\n")
  end

  -- the window redraws on the next tick once it is open
  local function shows(pat)
    wait(function()
      return text():match(pat) ~= nil
    end)
    return text()
  end

  before_each(function()
    h.reset()
    vim.notify = function() end
    pcall(vim.cmd, "silent! only")
    pcall(vim.cmd, "silent! tabonly")
    vim.o.columns, vim.o.lines = 100, 30
    vim.o.laststatus, vim.o.cmdheight = 2, 1
    vim.o.messagesopt = "hit-enter,history:500,progress:c"
    clients = { [7] = { name = "lua_ls", stopped = false } }
    vim.lsp.get_client_by_id = function(id)
      local c = clients[id]
      return c
          and {
            name = c.name,
            is_stopped = function()
              return c.stopped
            end,
          }
        or nil
    end
    h.source_plugin()
    slop = require("slop")
  end)

  after_each(function()
    api.nvim_list_uis = list_uis
    local reg = package.loaded["slop.core.registry"]
    if reg and reg.is_loaded("progress") then
      reg.disable("progress")
    end
  end)

  it("spec is valid and not loaded at startup", function()
    local reg = require("slop.core.registry")
    local spec = assert(reg.spec("progress"))
    assert.are.same({}, reg.validate_spec(spec, "progress"))
    assert.is_false(reg.is_loaded("progress"))
  end)

  it("lazy-loads on the manifest events and handles the triggering event (replay)", function()
    -- what the lead adds to lua/slop/manifest.lua
    h.reset()
    require("slop.manifest").progress =
      { events = { "LspProgress", "Progress", "User SlopAiRequestStarted" }, cmd = true }
    h.source_plugin()
    local reg = require("slop.core.registry")
    lsp("begin", "t1", { title = "Indexing", message = "1/3" })
    assert.is_true(reg.is_loaded("progress"))
    local items = require("slop").progress.items()
    assert.equal(1, #items)
    assert.equal("lua_ls", items[1].group)
    assert.equal("Indexing", items[1].title)

    for _, trigger in ipairs({ "native", "ai" }) do
      reg.disable("progress")
      require("slop.config").set_enabled("progress", true)
      reg._reset()
      h.source_plugin()
      if trigger == "native" then
        echo("hello", { status = "running", title = "t" })
      else
        ai("RequestStarted", { id = 1, kind = "chat", provider = "mistral" })
      end
      assert.is_true(reg.is_loaded("progress"), trigger)
      assert.equal(1, #require("slop").progress.items(), trigger)
    end
    require("slop.manifest").progress = nil
  end)

  it("LSP progress: begin/report/end with title, message, percent; linger then the window closes", function()
    setup({ linger = 80 })
    lsp("begin", "t1", { title = "Indexing", message = "1/3", percentage = 10 })
    local win = assert(view.win())
    assert.matches("lua_ls", shows("lua_ls"))
    assert.matches("1/3 %(10%%%)  Indexing", shows("1/3 %(10%%%)  Indexing"))
    lsp("report", "t1", { title = "Indexing", message = "2/3", percentage = 66 })
    assert.matches("2/3 %(66%%%)", shows("2/3 %(66%%%)"))
    lsp("end", "t1", { title = "Indexing", message = "done" })
    assert.matches("done  Indexing ✓", shows("done  Indexing ✓"))
    assert.equal("success", p.items()[1].status)
    assert.equal(1, #p.history())
    assert.truthy(wait(function()
      return view.win() == nil
    end))
    assert.is_false(api.nvim_win_is_valid(win))
    assert.equal(0, #p.items())
  end)

  it("LSP fields sent as JSON null (vim.NIL) are ignored: begin/report/end draw the window, no errors", function()
    local notes = {}
    vim.notify = function(msg, level)
      notes[#notes + 1] = { msg = tostring(msg), level = level }
    end
    vim.v.errmsg = ""
    setup({ linger = 80 })
    lsp("begin", "n1", { title = vim.NIL, message = vim.NIL, percentage = vim.NIL, cancellable = vim.NIL })
    local win = assert(view.win(), "the window opens for a begin with null fields")
    assert.matches("lua_ls", shows("lua_ls"))
    lsp("report", "n1", { title = "Indexing", message = vim.NIL, percentage = vim.NIL })
    assert.matches("Indexing", shows("Indexing"))
    lsp("report", "n1", { title = vim.NIL, message = "2/3", percentage = 66 })
    assert.matches("2/3 %(66%%%)  Indexing", shows("2/3 %(66%%%)  Indexing"), "null title keeps the last one")
    lsp("report", "n1", { message = vim.NIL, percentage = vim.NIL })
    vim.wait(250) -- a few ticker frames redraw the item
    assert.matches("2/3 %(66%%%)  Indexing", text())
    lsp("end", "n1", { title = vim.NIL, message = vim.NIL })
    assert.matches("2/3  Indexing ✓", shows("2/3  Indexing ✓"))
    assert.is_true(api.nvim_win_is_valid(win))
    local done = p.history()[1]
    assert.equal("Indexing", done.title)
    assert.equal("2/3", done.message)
    assert.equal(100, done.percent)
    assert.equal("", vim.v.errmsg)
    for _, n in ipairs(notes) do
      assert.falsy(n.msg:find("on_tick", 1, true) or (n.level or 0) >= vim.log.levels.ERROR, n.msg)
    end
  end)

  it("an error while building the lines stays inside render() (retried), the window keeps working", function()
    local notes = {}
    vim.notify = function(msg, level)
      notes[#notes + 1] = { msg = tostring(msg), level = level }
    end
    setup()
    echo("first", { status = "running", title = "t" })
    assert.matches("first", shows("first"))
    local orig = view.lines
    view.lines = function()
      error("boom")
    end
    local ok, err = pcall(view.render)
    vim.wait(150) -- ticks and the retry run into the same error
    view.lines = orig
    assert.is_true(ok, err)
    echo("second", { status = "running", title = "u" })
    assert.matches("second", shows("second"))
    for _, n in ipairs(notes) do
      assert.falsy(n.msg:find("on_tick", 1, true) or (n.level or 0) >= vim.log.levels.ERROR, n.msg)
    end
  end)

  it("LSP: unknown `end` is ignored, ignored clients are dropped, stopped clients are swept", function()
    setup({ ignore = { "copilot" } })
    lsp("end", "x", { title = "late" })
    assert.equal(0, #p.items())
    clients[8] = { name = "copilot", stopped = false }
    lsp("begin", "c", { title = "suggest" }, 8)
    assert.equal(0, #p.items())
    lsp("begin", "t", { title = "Indexing" })
    clients[7].stopped = true
    assert.truthy(wait(function()
      local it = p.items()[1]
      return it and it.status == "cancel"
    end))
    assert.matches("⊘", shows("⊘"))
  end)

  it("LSP: only a begin starts a task; a report after the end or for an unknown token is dropped", function()
    setup({ linger = 5000 })
    lsp("begin", "t", { title = "Indexing" })
    lsp("end", "t", {})
    lsp("report", "t", { message = "late 9/9" }) -- out of order: nobody would end the task it starts
    assert.equal(1, #p.items())
    assert.equal("success", p.items()[1].status)
    lsp("report", "u", { message = "orphan" }) -- no begin pending (Neovim carried no title over)
    lsp("report", "u", { title = vim.NIL, message = "still orphaned" })
    lsp("full", "w", { items = {} }) -- no work-done progress at all
    assert.equal(1, #p.items())
    -- a report of a task whose begin was only missed here (module loaded / window cleared mid-task): Neovim
    -- copies the pending begin's title into it
    lsp("report", "v", { title = "Checking", message = "3/9" })
    assert.equal(2, #p.items())
    assert.equal("running", p.items()[2].status)
    assert.equal("Checking", p.items()[2].title)
    lsp("report", "v", { title = "Checking", message = "4/9" })
    assert.equal("4/9", p.items()[2].message)
    -- the same token begun again while its finished item lingers: a new run, without the old 100 %
    lsp("begin", "t", { title = "Indexing" })
    assert.equal("running", p.items()[1].status)
    assert.is_nil(p.items()[1].percent)
    lsp("report", "t", { title = "Indexing", percentage = 30 })
    lsp("end", "t", {})
    lsp("begin", "t", { title = "Indexing" })
    assert.is_nil(p.items()[1].percent, "the 100 % of the finished run")
    assert.falsy(shows("Indexing"):find("%(%d+%%%)"), text())
  end)

  it("LSP: percentages are shown as 0-100 integers; tokens 1 and '1' are two tasks", function()
    setup()
    lsp("begin", "p", { title = "Build", percentage = 150 })
    assert.equal(100, p.items()[1].percent)
    lsp("report", "p", { title = "Build", percentage = -5 })
    assert.equal(0, p.items()[1].percent)
    lsp("report", "p", { title = "Build", percentage = 33.7 })
    assert.equal(33, p.items()[1].percent)
    p.clear()
    lsp("begin", 1, { title = "integer token" })
    lsp("begin", "1", { title = "string token" })
    assert.are.same(
      { "integer token", "string token" },
      vim.tbl_map(function(i)
        return i.title
      end, p.items())
    )
    lsp("end", 1, {})
    assert.are.same(
      { "success", "running" },
      vim.tbl_map(function(i)
        return i.status
      end, p.items())
    )
  end)

  it("a later setup() that ignores a group or turns a source off drops its tasks: nothing would end them", function()
    setup({ linger = 5000 })
    lsp("begin", "w", { title = "Indexing" })
    local id = echo("building", { status = "running", title = "make" })
    ai("RequestStarted", { id = 1, kind = "chat", provider = "mistral", source = "commit" })
    assert.equal(3, #p.items())
    slop.setup({ progress = { linger = 5000, ignore = { "lua_ls" }, sources = { native = false } } })
    assert.are.same(
      { "slop" },
      vim.tbl_map(function(i)
        return i.group
      end, p.items())
    )
    lsp("end", "w", {})
    echo("done", { id = id, status = "success", title = "make" })
    assert.equal(1, #p.items())
    assert.matches("commit", text())
    assert.falsy(text():find("lua_ls", 1, true), text())
  end)

  it("Neovim's own messages (a file write): a running one is no task, every final one is", function()
    setup({ linger = 5000 })
    write_event('"f" ', "running")
    assert.equal(0, #p.items(), "a write that fails sends nothing after this: it would spin for good")
    write_event('"f" 1L, 2B written', "success")
    assert.equal(1, #p.items())
    -- the next write while the last one lingers
    write_event('"f" ', "running")
    assert.equal("success", p.items()[1].status)
    write_event('"f" 2L, 4B written', "success")
    assert.equal(1, #p.items())
    assert.equal('"f" 2L, 4B written', p.items()[1].message)
    assert.equal(2, #p.history())
    assert.truthy(wait(function() -- (drawn after the autocmd, see the next spec)
      return view.win() ~= nil
    end))
    assert.matches("2L, 4B written", shows("2L, 4B written"))
    write_event('"f" 2L, 4B written', "success")
    assert.equal(3, #p.history())
    -- a real write that cannot open its file (E212)
    p.clear("all")
    local dir = h.tmpdir("progress-write")
    vim.cmd.edit(vim.fn.fnameescape(dir .. "/missing/notes.txt"))
    api.nvim_buf_set_lines(0, 0, -1, false, { "hello" })
    local ok, err = pcall(vim.cmd, "silent write")
    assert.is_false(ok)
    assert.matches("E212", tostring(err))
    vim.wait(50)
    assert.equal(0, #p.items())
    vim.bo.modified = false
    vim.cmd("enew")
  end)

  it("preserves a real :write and records the native final when this Neovim emits one", function()
    setup()
    local path = h.tmpdir("progress-save") .. "/notes.txt"
    vim.cmd.edit(vim.fn.fnameescape(path))
    api.nvim_buf_set_lines(0, 0, -1, false, { "hello" })
    local finals = 0
    local id = api.nvim_create_autocmd("Progress", {
      pattern = "nvim",
      callback = function(ev)
        if ev.data.status == "success" then
          finals = finals + 1
        end
      end,
    })
    vim.cmd.write()
    api.nvim_del_autocmd(id)
    assert.equal("hello\n", h.read(path))
    assert.equal(finals, #p.history())
    assert.equal(finals, #p.items())
    if finals > 0 then
      assert.matches("notes%.txt.*written", p.history()[1].message)
      assert.truthy(wait(function()
        return view.win() ~= nil
      end))
      assert.matches("nvim.*✓", text())
    end
    vim.cmd.enew()
  end)

  it("a :bdelete'd window buffer (:%bd) is replaced: no modified [No Name] buffer, no blank window", function()
    setup({ linger = 30 })
    echo("compiling", { status = "success", title = "build" })
    assert.matches("compiling  build ✓", shows("compiling"))
    local old = assert(view.buf())
    assert.truthy(wait(function()
      return view.win() == nil
    end))
    vim.cmd("silent %bdelete") -- ":%bd|e#": valid still, but unloaded and a normal buffer when loaded again
    assert.is_true(api.nvim_buf_is_valid(old))
    assert.is_false(api.nvim_buf_is_loaded(old))
    echo("compiling", { status = "success", title = "build" }) -- the very text drawn last
    assert.matches("compiling  build ✓", shows("compiling"), "the window is not blank")
    local buf = assert(view.buf())
    assert.not_equal(old, buf)
    assert.is_false(api.nvim_buf_is_valid(old))
    assert.equal("nofile", vim.bo[buf].buftype)
    assert.equal("slopprogress", vim.bo[buf].filetype)
    lsp("begin", "t", { title = "Indexing" })
    assert.matches("Indexing", shows("Indexing"))
    for _, b in ipairs(api.nvim_list_bufs()) do
      assert.falsy(vim.bo[b].modified and vim.bo[b].buftype == "", "a modified normal buffer blocks :q")
    end
  end)

  for _, action in ipairs({ "redraw", "teardown" }) do
    it("preserves a deleted scratch buffer reopened and edited before " .. action, function()
      setup()
      echo("done", { status = "success" })
      local old = assert(view.buf())
      p.clear()
      vim.cmd("silent %bdelete")
      vim.cmd("buffer " .. old)
      api.nvim_buf_set_lines(old, 0, -1, false, { "unsaved draft" })
      if action == "redraw" then
        echo("new", { status = "running" })
        assert.not_equal(old, view.buf())
        assert.matches("new", text())
      else
        vim.cmd("Slop modules disable progress")
      end
      assert.equal(old, api.nvim_get_current_buf())
      assert.equal("", vim.bo[old].buftype)
      assert.is_true(vim.bo[old].modified)
      assert.same({ "unsaved draft" }, api.nvim_buf_get_lines(old, 0, -1, false))
      vim.cmd("bwipeout!")
    end)
  end

  it("the window does not take over the user's fold, bind and rightleft options", function()
    -- (a float starts with the values `:set` gave the window it is opened from)
    vim.cmd("set foldmethod=indent scrollbind cursorbind rightleft")
    local ok, err = pcall(function()
      setup()
      clients[8] = { name = "rust_analyzer", stopped = false }
      lsp("begin", "a", { title = "Diagnostics", message = "a much longer message than the other lines have" })
      lsp("begin", "b", { title = "Checking", message = "cargo check" }, 8)
      local win = assert(view.win())
      assert.is_false(vim.wo[win].foldenable)
      assert.is_false(vim.wo[win].scrollbind)
      assert.is_false(vim.wo[win].cursorbind)
      assert.is_false(vim.wo[win].rightleft)
      assert.is_false(vim.wo[win].wrap)
      -- every line is a screen line: with 'foldmethod' indent the padded lines 3-4 were one closed fold
      assert.equal(4, api.nvim_win_text_height(win, {}).all)
      api.nvim_win_call(win, function()
        for l = 1, 4 do
          assert.equal(-1, vim.fn.foldclosed(l))
        end
      end)
    end)
    vim.cmd("set foldmethod=manual noscrollbind nocursorbind norightleft")
    assert.is_true(ok, err)
  end)

  it("a later setup() restyles the open window: border, zindex, winblend", function()
    setup()
    lsp("begin", "x", { title = "Indexing" }) -- a long task keeps the window open
    local win = assert(view.win())
    assert.equal("none", api.nvim_win_get_config(win).border)
    slop.setup({ progress = { window = { border = "rounded", winblend = 0, zindex = 200 } } })
    assert.equal(win, view.win())
    local c = api.nvim_win_get_config(win)
    assert.equal("╭", c.border[1])
    assert.equal(200, c.zindex)
    assert.equal(0, vim.wo[win].winblend)
    slop.setup({ progress = {} })
    c = api.nvim_win_get_config(win)
    assert.equal("none", c.border)
    assert.equal(45, c.zindex)
    assert.equal(100, vim.wo[win].winblend)
  end)

  it("native progress messages (nvim_echo kind=progress), failed status and error mark", function()
    setup()
    local id = echo("compiling", { status = "running", percent = 40, title = "build" })
    assert.matches("myplug", shows("myplug"))
    assert.matches("compiling %(40%%%)  build", shows("compiling %(40%%%)  build"))
    echo("boom", { id = id, status = "failed", title = "build" })
    assert.matches("boom  build ✗", shows("boom  build ✗"))
    local hl = vim.tbl_map(function(m)
      return m[4].hl_group
    end, api.nvim_buf_get_extmarks(view.buf(), -1, 0, -1, { details = true }))
    assert.truthy(vim.tbl_contains(hl, "SlopProgressError"))
    assert.truthy(vim.tbl_contains(hl, "SlopProgressGroup"))
  end)

  it("clears native percentages when progress becomes unspecified", function()
    setup()
    local id = echo("compiling", { status = "running", percent = 40, title = "build" })
    echo("linking", { id = id, status = "running" })
    assert.is_nil(p.items()[1].percent)
    assert.matches("linking  build", shows("linking"))
    echo("done", { id = id, status = "success" })
  end)

  it("draws Neovim's own Progress (bufwrite) after the autocmd: drawing inside it clobbers the echo", function()
    setup()
    write_event('"f" 1L, 2B written', "success")
    assert.equal(1, #p.history())
    assert.is_nil(view.win())
    assert.truthy(wait(function()
      return view.win() ~= nil
    end))
    assert.matches("written", text())
  end)

  it("records distinct results under a reused ID and ignores duplicate finals and late cancels", function()
    setup({ linger = 10 })
    local clock, now = require("slop.modules.progress.store"), 100
    clock.now = function()
      return now
    end
    local opts = { status = "success", id = "myplug.build", title = "build", source = " my\tplug " }
    echo("done", opts)
    echo("done", opts)
    assert.equal(1, #p.history())
    opts.status = "failed"
    echo("compilation failed", opts)
    echo("compilation failed", opts)
    opts.status = "cancel"
    echo("", opts)
    assert.equal(2, #p.history())
    assert.equal("success", p.history()[1].status)
    assert.equal("failed", p.history()[2].status)
    assert.matches("compilation failed  build ✗", text())
    opts.status = "running"
    echo("retry", opts)
    assert.equal("running", p.items()[1].status)
    opts.status = "success"
    echo("done", opts)
    assert.equal(3, #p.history())
    now = now + 10 -- expired, but no ticker frame has pruned it yet
    slop.setup({ progress = { linger = 100 } })
    echo("done", opts)
    assert.equal(4, #p.history())
  end)

  it("an ignored cancellation request leaves the spinner running until its owner finishes", function()
    setup()
    local prog = require("slop.core.ui.spinner").progress({ title = "slop rest" })
    echo("", { id = prog.id, status = "cancel", source = "slop" })
    assert.equal("running", p.items()[1].status)
    assert.equal(0, #p.history())
    prog:finish("success", "done")
    assert.equal(1, #p.history())
    assert.equal("success", p.history()[1].status)
  end)

  it("counts a UI cancellation and synchronous owner confirmation once, even with no linger", function()
    slop.setup({ progress = { linger = 0 } })
    -- Let the spinner install its own listener before progress lazy-loads.
    local prog
    prog = require("slop.core.ui.spinner").progress({
      title = "slop edit",
      on_cancel = function()
        prog:finish("cancel", "confirmed")
      end,
    })
    echo("request", { source = "slop", status = "cancel", id = prog.id })
    assert.equal(0, #slop.progress.items())
    local hist = slop.progress.history()
    assert.equal(1, #hist)
    assert.equal("cancel", hist[1].status)
    assert.equal("confirmed", hist[1].message)
  end)

  it("drops Progress messages that only mirror LSP progress", function()
    setup()
    echo("x", { status = "running", source = "vim.lsp", id = "lsp.1" })
    assert.equal(0, #p.items())
    slop.setup({ progress = { sources = { lsp = false } } })
    echo("x", { status = "running", source = "vim.lsp", id = "lsp.2" })
    assert.equal(1, #p.items())
  end)

  it("AI requests: chat shown, fim hidden by default; error -> failed, cancelled -> cancel", function()
    setup()
    ai("RequestStarted", { id = 1, kind = "chat", provider = "mistral", model = "codestral", source = "commit" })
    ai("RequestStarted", { id = 2, kind = "fim", provider = "mistral" })
    local items = p.items()
    assert.equal(1, #items)
    assert.equal("slop", items[1].group)
    assert.equal("commit", items[1].title)
    assert.equal("mistral · codestral", items[1].message)
    ai("RequestFinished", { id = 2, kind = "fim" })
    ai("RequestFinished", { id = 1, kind = "chat", error = "HTTP 500" })
    assert.equal("failed", p.items()[1].status)
    assert.matches("HTTP 500  commit ✗", shows("HTTP 500  commit ✗"))
    ai("RequestStarted", { id = 3, kind = "chat", provider = "x" })
    ai("RequestFinished", { id = 3, error = "cancelled" })
    assert.equal("cancel", p.items()[2].status)
  end)

  it("AI fim can be enabled", function()
    setup({ sources = { ai = { fim = true } } })
    ai("RequestStarted", { id = 1, kind = "fim", provider = "codestral" })
    assert.equal(1, #p.items())
    assert.equal("ai", p.items()[1].title)
  end)

  it("pairs a delayed AI request with its spinner by ID, preserving concurrent failures", function()
    setup()
    local spinner = require("slop.core.ui.spinner")
    local clock = require("slop.modules.progress.store")
    local now = 100
    clock.now = function()
      return now
    end
    ai("RequestStarted", { id = 1, kind = "chat", source = "commit", provider = "a" })
    local doc = spinner.progress({ title = "slop doc", message = "documenting" })
    ai("RequestStarted", { id = 2, kind = "chat", source = "ask", provider = "b" })
    assert.equal(3, #p.items())
    now = now + 5000 -- a slow key lookup is irrelevant to pairing
    ai("RequestStarted", {
      id = 3,
      kind = "chat",
      source = "doc",
      provider = "c",
      model = "m",
      progress_id = doc.id,
    })
    assert.equal(3, #p.items())
    ai("RequestFinished", { id = 1, error = "HTTP 500" })
    ai("RequestFinished", { id = 3, progress_id = doc.id })
    doc:finish("success", "done")
    ai("RequestFinished", { id = 2, error = "cancelled" })
    local hist = p.history()
    assert.equal(3, #hist)
    assert.equal("commit", hist[1].title)
    assert.equal("failed", hist[1].status)
    assert.equal("HTTP 500", hist[1].message)
    assert.equal("slop doc", hist[2].title)
    assert.equal("success", hist[2].status)
    assert.equal("c · m", hist[2].detail)
    assert.equal("ask", hist[3].title)
    assert.equal("cancel", hist[3].status)
  end)

  it("pairs AI-first events by exact spinner ID, including out-of-order concurrent requests", function()
    setup()
    for i = 1, 2 do
      ai("RequestStarted", { id = i, kind = "chat", provider = "model" .. i, progress_id = "task." .. i })
    end
    for i = 2, 1, -1 do
      local opts = { source = "slop", title = "edit " .. i, id = "task." .. i, status = "running" }
      echo("working", opts)
      assert.equal(2, #p.items())
      assert.equal(1, p.items()[1].ai_id, "a delayed spinner keeps the original display position")
      ai("RequestFinished", { id = i, progress_id = opts.id })
      opts.status = "success"
      echo("done", opts)
    end
    local hist = p.history()
    assert.equal(2, #hist)
    assert.equal("edit 2", hist[1].title)
    assert.equal("model2", hist[1].detail)
    assert.equal("edit 1", hist[2].title)
    assert.equal("model1", hist[2].detail)
  end)

  it("drops standalone AI tasks when the corresponding source is turned off", function()
    setup({ sources = { ai = { fim = true } } })
    ai("RequestStarted", { id = 1, kind = "chat", source = "ask" })
    ai("RequestStarted", { id = 2, kind = "fim", source = "complete" })
    slop.setup({ progress = { sources = { ai = { chat = false, fim = true } } } })
    assert.equal(1, #p.items())
    assert.equal("complete", p.items()[1].title)
    ai("RequestFinished", { id = 1 })
    assert.equal(0, #p.history())
  end)

  it("window: bottom-right above statusline + cmdline, unfocusable, borderless, winblend; relayout", function()
    setup()
    local cur = api.nvim_get_current_win()
    echo("working", { status = "running", title = "t" })
    local win = assert(view.win())
    assert.equal(cur, api.nvim_get_current_win())
    local c = api.nvim_win_get_config(win)
    assert.equal("editor", c.relative)
    assert.equal("SE", c.anchor)
    assert.equal(30 - 1 - 1, c.row)
    assert.equal(99, c.col)
    assert.is_false(c.focusable)
    assert.equal("none", c.border)
    assert.equal(100, vim.wo[win].winblend)
    assert.equal(2, c.height)
    -- right-aligned
    for _, l in ipairs(api.nvim_buf_get_lines(view.buf(), 0, -1, false)) do
      assert.equal(c.width, vim.fn.strdisplaywidth(l))
    end
    vim.o.columns, vim.o.lines = 80, 20
    api.nvim_exec_autocmds("VimResized", {})
    c = api.nvim_win_get_config(win)
    assert.equal(18, c.row)
    assert.equal(79, c.col)
    vim.o.laststatus = 0
    c = api.nvim_win_get_config(win)
    assert.equal(19, c.row)
    -- long messages are truncated to max_width
    echo(string.rep("x", 200), { status = "running", title = "t", source = "long" })
    wait(function()
      return api.nvim_win_get_config(win).width == 40
    end)
    c = api.nvim_win_get_config(win)
    assert.equal(40, c.width)
    assert.matches("…", shows("…"))
  end)

  it("a title too long for the window is cut: lines fit the window and keep their spinner / mark", function()
    setup()
    local frames = require("slop.core.ui.spinner").frames()
    local long = "Indexing the workspace symbols of a project with a really very long name"
    echo("12/40 files", { status = "running", title = long, source = "long" })
    echo("", { status = "running", percent = 40, title = "", source = "pct" })
    local win = assert(view.win())
    local width = api.nvim_win_get_config(win).width
    assert.equal(50, width, "max_width 0.5 of 100 columns")
    local lines = vim.split(shows("…"), "\n")
    local item = assert(lines[2])
    for _, l in ipairs(lines) do
      assert.equal(width, vim.fn.strdisplaywidth(l), l)
    end
    local last = vim.fn.strcharpart(item, vim.fn.strchars(item) - 1)
    assert.truthy(vim.tbl_contains(frames, last), "spinner at the end of: " .. item)
    assert.matches("12/40 files  Indexing the workspace", item, "the message keeps its room")
    assert.matches("%(40%%%) ", lines[4], "a percentage alone is spaced from the spinner")
  end)

  it("bounds and caches clipping work for long errors and wide titles; resizing invalidates the cuts", function()
    setup()
    local message = ("x"):rep(16000)
    ai("RequestStarted", { id = 1, kind = "chat", provider = "provider", source = ("界"):rep(8000) })
    local part, width = vim.fn.strcharpart, vim.fn.strdisplaywidth
    local calls, longest = 0, 0
    vim.fn.strcharpart = function(...)
      calls = calls + 1
      return part(...)
    end
    vim.fn.strdisplaywidth = function(s, ...)
      longest = math.max(longest, #s)
      return width(s, ...)
    end
    local ok, err = pcall(function()
      ai("RequestFinished", { id = 1, error = message })
      assert.equal(message, p.history()[1].message)
      assert.matches("x+…  界.*界… ✗", text())
      assert.is_true(calls > 0 and calls < 40, tostring(calls))
      assert.is_true(longest <= 150, tostring(longest))
      calls = 0
      view.render()
      assert.equal(0, calls, "the spinner tick reuses the previous cuts")
      vim.o.columns = 60
      view.render()
      assert.is_true(calls > 0 and calls < 40)
      assert.is_true(width(api.nvim_buf_get_lines(view.buf(), 1, 2, false)[1]) <= 30)
    end)
    vim.fn.strcharpart, vim.fn.strdisplaywidth = part, width
    assert.is_true(ok, err)
  end)

  it("keeps the mark inside even a very narrow window", function()
    setup({ window = { max_width = 5 }, spinner = "line" })
    local id = echo("message", { status = "running", title = "title", percent = 100 })
    local function row()
      local line = api.nvim_buf_get_lines(view.buf(), 1, 2, false)[1]
      assert.is_true(vim.fn.strdisplaywidth(line) <= 5, line)
      return line
    end
    assert.matches("%-$", row())
    echo("error", { id = id, status = "failed", title = "title" })
    assert.matches("✗$", row())
  end)

  it("window follows the current tabpage and honours a configured border", function()
    setup({ window = { border = "rounded" } })
    echo("working", { status = "running", title = "t" })
    local c = api.nvim_win_get_config((assert(view.win())))
    assert.equal("╭", c.border[1])
    vim.cmd.tabnew()
    local tab = api.nvim_get_current_tabpage()
    api.nvim_exec_autocmds("TabEnter", {})
    assert.equal(tab, api.nvim_win_get_tabpage((assert(view.win()))))
  end)

  it("toggle hides the window but keeps tracking; clear empties it; commands", function()
    setup()
    echo("working", { status = "running", title = "t" })
    assert.is_false(p.toggle())
    assert.is_nil(view.win())
    echo("more", { status = "running", title = "u" })
    assert.equal(2, #p.items())
    vim.cmd("Slop progress toggle")
    assert.not_nil(view.win())
    vim.cmd("Slop progress clear")
    assert.equal(0, #p.items())
    assert.is_nil(view.win())
    echo("x", { status = "success", title = "v" })
    assert.equal(1, #p.history())
    vim.cmd("Slop progress clear history")
    assert.equal(0, #p.history())
    assert.are.same(
      { "all", "history", "items" },
      require("slop.core.commands").complete("", "Slop progress clear ", 20)
    )
  end)

  it(":Slop progress history opens a float with the finished tasks, newest first", function()
    setup()
    echo("first", { status = "success", title = "a" })
    echo("second", { status = "failed", title = "b" })
    vim.cmd("Slop progress history")
    local buf = api.nvim_get_current_buf()
    assert.equal("slopprogresshistory", vim.bo[buf].filetype)
    local lines = api.nvim_buf_get_lines(buf, 0, -1, false)
    assert.equal(2, #lines)
    assert.matches("✗  myplug  b  second", lines[1])
    assert.matches("✓  myplug  a  first", lines[2])
    h.feed("q")
    assert.not_equal(buf, api.nvim_get_current_buf())
  end)

  it("the history float is as high as its lines (one line is one row, not the whole screen)", function()
    setup()
    vim.cmd("Slop progress history") -- nothing finished yet: one line
    local win = api.nvim_get_current_win()
    assert.equal("slopprogresshistory", vim.bo[api.nvim_win_get_buf(win)].filetype)
    assert.equal(1, api.nvim_win_get_height(win))
    h.feed("q")
    echo("first", { status = "success", title = "a" })
    echo("second", { status = "failed", title = "b" })
    vim.cmd("Slop progress history")
    assert.equal(2, api.nvim_win_get_height(api.nvim_get_current_win()))
    h.feed("q")
  end)

  it("suppress_echo empties the progress: item of 'messagesopt'; teardown restores it", function()
    with_ui() -- without a UI the echo is kept (next spec)
    setup()
    assert.equal("hit-enter,history:500,progress:", vim.o.messagesopt)
    -- Teardown must keep the spinner's own cancel listener.
    local cancelled = false
    local prog = require("slop.core.ui.spinner").progress({
      title = "x",
      on_cancel = function()
        cancelled = true
      end,
    })
    require("slop.core.registry").disable("progress")
    assert.equal("hit-enter,history:500,progress:c", vim.o.messagesopt)
    echo("", { id = prog.id, status = "cancel", source = "slop" })
    assert.is_true(cancelled)
    prog:finish("cancel")
    assert.equal(0, #vim.tbl_filter(function(a)
      return a.desc and a.desc:match("^slop: progress ") and a.desc ~= "slop: progress cancel"
    end, api.nvim_get_autocmds({ group = "slop.progress" })))
  end)

  it("restores native echo while hidden, filtered, or without lingering finals; respects user edits", function()
    with_ui()
    setup()
    local saved = "hit-enter,history:500,progress:c"
    local suppressed = "hit-enter,history:500,progress:"
    assert.equal(suppressed, vim.o.messagesopt)
    vim.cmd("Slop progress toggle")
    assert.equal(saved, vim.o.messagesopt)
    slop.setup({})
    assert.equal(saved, vim.o.messagesopt)
    assert.is_true(p.toggle())
    assert.equal(suppressed, vim.o.messagesopt)
    for _, opt in ipairs({ { sources = { native = false } }, { ignore = { "build" } }, { linger = 0 } }) do
      slop.setup({ progress = opt })
      assert.equal(saved, vim.o.messagesopt)
      slop.setup({})
      assert.equal(suppressed, vim.o.messagesopt)
    end
    local user = "hit-enter,history:300,progress:c"
    vim.o.messagesopt = user
    p.toggle()
    assert.equal(user, vim.o.messagesopt)
  end)

  it("without a UI (--headless, nvim -l) the echo is kept; UIEnter suppresses it, the last UILeave restores", function()
    setup() -- headless: no UI attached
    local s = require("slop.modules.progress.sources")
    assert.equal("hit-enter,history:500,progress:c", vim.o.messagesopt, "stdout keeps the progress messages")
    assert.is_false(s.suppressing())
    with_ui()
    api.nvim_exec_autocmds("UIEnter", { group = "slop.progress", modeline = false })
    assert.truthy(wait(function()
      return vim.o.messagesopt == "hit-enter,history:500,progress:"
    end))
    api.nvim_list_uis = list_uis
    api.nvim_exec_autocmds("UILeave", { group = "slop.progress", modeline = false })
    assert.truthy(wait(function()
      return vim.o.messagesopt == "hit-enter,history:500,progress:c"
    end))
    assert.is_false(s.suppressing())
    -- teardown before the scheduled re-check runs: it must not suppress again
    with_ui()
    api.nvim_exec_autocmds("UIEnter", { group = "slop.progress", modeline = false })
    require("slop.core.registry").disable("progress")
    vim.wait(50)
    assert.equal("hit-enter,history:500,progress:c", vim.o.messagesopt)
  end)

  it("suppress_echo = false leaves 'messagesopt' alone; with_progress appends a missing item", function()
    setup({ suppress_echo = false })
    echo("x", { status = "running" })
    assert.equal("hit-enter,history:500,progress:c", vim.o.messagesopt)
    local s = require("slop.modules.progress.sources")
    assert.equal("hit-enter,progress:", s.with_progress("hit-enter", ""))
  end)

  it("a later setup() with invalid options keeps the last valid config (no error from the autocmd)", function()
    setup({ history_size = 5 })
    echo("working", { status = "running", title = "t" })
    assert.matches("working", shows("working"))
    vim.v.errmsg = ""
    local ok, err = pcall(slop.setup, { progress = { history_size = "lots", window = { max_width = "wide" } } })
    assert.is_true(ok, err)
    assert.equal("", vim.v.errmsg)
    assert.matches("progress.history_size", table.concat(require("slop.config").errors("progress"), "\n"))
    echo("second", { status = "running", title = "u", source = "other" })
    assert.matches("second", shows("second"))
    for i = 1, 7 do
      echo("done " .. i, { status = "success", title = "v", source = "other" })
    end
    assert.equal(5, #p.history(), "the valid history_size still applies")
    -- a valid config applies again
    slop.setup({ progress = { history_size = 2 } })
    assert.equal(2, #p.history())
  end)

  it("schema rejects bad values; health runs without setup", function()
    require("slop.config").setup({ progress = { linger = "x", max_items = 1.5, window = { winblend = 200 } } })
    local errs = table.concat(require("slop.config").errors("progress"), "\n")
    assert.matches("progress.linger", errs)
    assert.matches("progress.max_items", errs)
    assert.matches("progress.window.winblend", errs)
    -- Bad float options can otherwise break every redraw; a multiline icon also breaks the history buffer.
    require("slop.config").setup({
      progress = { window = { zindex = 0, winblend = 1.5 }, icons = { success = "ok\n" } },
    })
    errs = table.concat(require("slop.config").errors("progress"), "\n")
    assert.matches("progress.window.zindex", errs)
    assert.matches("progress.window.winblend", errs)
    assert.matches("progress.icons.success", errs)
    for _, b in ipairs({ "fancy", {}, { "+", "-", "+" }, { "", "-" }, { "界" }, { { "x", false } } }) do
      require("slop.config").setup({ progress = { window = { border = b } } })
      assert.matches("progress.window.border", table.concat(require("slop.config").errors("progress"), "\n"))
    end
    local custom = { "+", "-", "+", "|", "+", "-", "+", "|" }
    for _, b in ipairs({ "", "bold", "shadow", "solid", { { "x", "FloatBorder" } }, custom }) do
      require("slop.config").setup({ progress = { window = { border = b } } })
      assert.are.same({}, require("slop.config").errors("progress"), vim.inspect(b))
    end
    require("slop.config").setup({})
    local spec = require("slop.core.registry").spec("progress")
    local out = {}
    local orig = vim.health
    vim.health = {
      ok = function(m)
        out[#out + 1] = m
      end,
      info = function(m)
        out[#out + 1] = m
      end,
      warn = function(m)
        out[#out + 1] = m
      end,
      error = function(m)
        out[#out + 1] = m
      end,
    }
    local ok, err = pcall(spec.health)
    vim.health = orig
    assert.is_true(ok, err)
    assert.matches("sources: lsp, native, ai.chat", table.concat(out, "\n"))
    assert.is_false(require("slop.core.registry").is_loaded("progress"))
  end)
end)
