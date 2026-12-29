local h = require("helpers")
local api = vim.api
local http = require("services.ai.mock_server")
local mock = require("services.ai.acp.mock")

describe("Slop Ask", function()
  local root, src, srv, answers, notes, get_clients, request_all, executable, hidden
  local token = "ghp_" .. ("x"):rep(36)
  local question = "Where is the implementation of the clock?"
  local answer = "See `lib/my clock.lua:2:10` for the implementation."

  local function delta(text)
    return http.sse({ choices = { { delta = { content = text } } } })
  end

  local function displayed()
    local buf = require("slop.core.ui.scratch").find("ask")
    return buf and table.concat(api.nvim_buf_get_lines(buf, 0, -1, false), "\n") or ""
  end

  local function wait_for(s)
    assert(
      http.wait(function()
        return displayed():find(s, 1, true)
      end),
      displayed() .. "\n" .. vim.inspect(notes)
    )
  end

  local function latest_question()
    local messages = vim.json.decode(srv.requests[#srv.requests].body).messages
    return messages[#messages].content
  end

  local function wait_notice(pattern)
    assert(
      http.wait(function()
        return (notes[#notes] or ""):find(pattern)
      end),
      vim.inspect(notes)
    )
  end

  local function preview()
    assert(
      http.wait(function()
        return api.nvim_buf_get_name(0) == "slop://ask/preview" and vim.wo.winbar:find("<CR> send", 1, true)
      end),
      vim.inspect(notes)
    )
    return table.concat(api.nvim_buf_get_lines(0, 0, -1, false), "\n")
  end

  before_each(function()
    h.reset()
    vim.cmd("silent! %bwipeout!")
    vim.g.mapleader = " "
    answers, notes = { answer }, {}
    vim.notify = function(msg)
      notes[#notes + 1] = msg
    end
    get_clients, request_all = vim.lsp.get_clients, vim.lsp.buf_request_all
    executable = vim.fn.executable
    hidden = vim.o.hidden
    root = h.tmpdir("ask")
    vim.fn.mkdir(root .. "/.git", "p")
    vim.cmd.cd(root)
    h.write(root .. "/main.lua", "local function show_time()\n  return 42\nend\n")
    h.write(root .. "/lib/my clock.lua", "-- time\nfunction clock()\n  return read_time()\nend\n")
    srv = http.start(function(_, res)
      local text = table.remove(answers, 1)
      if type(text) == "function" then
        text(res)
      elseif text then
        res.json(200, { choices = { { message = { content = text } } } })
      else
        res.hang()
      end
    end)
    h.source_plugin()
    require("slop").setup({
      ai = { provider = "api", api = { service = "openai", model = "test", url = srv.url, api_key = false } },
      complete = false,
    })
    vim.cmd.edit(root .. "/main.lua")
    src = api.nvim_get_current_buf()
    vim.bo.filetype = "lua"
    api.nvim_win_set_cursor(0, { 2, 2 })
  end)

  after_each(function()
    vim.lsp.get_clients, vim.lsp.buf_request_all = get_clients, request_all
    vim.fn.executable = executable
    vim.o.hidden = hidden
    require("slop").setup({ ai = false })
    srv.stop()
  end)

  it("keeps local preview usable without a provider and never offers to send it", function()
    require("slop").setup({})
    vim.cmd("Slop ask preview Where is the clock?")
    assert.truthy(http.wait(function()
      return api.nvim_buf_get_name(0) == "slop://ask/preview" and vim.wo.winbar:find("q close", 1, true)
    end))
    local text = table.concat(api.nvim_buf_get_lines(0, 0, -1, false), "\n")
    assert.matches("Local preview only", text)
    assert.matches("show_time", text)
    assert.falsy(vim.wo.winbar:find("<CR> send", 1, true))
    h.feed("<CR>")
    assert.matches(":Slop health", notes[#notes])
    assert.equal(0, #srv.requests)
    h.feed("q")
    assert.equal(src, api.nvim_get_current_buf())
  end)

  it("opens a lazy prompt, gathers live editor, LSP and search context, jumps with Enter from another cwd", function()
    assert.is_nil(package.loaded["slop.modules.ask"])
    api.nvim_buf_set_lines(src, 1, 2, false, { "  return unix_now()" })
    vim.diagnostic.set(api.nvim_create_namespace("ask-test"), src, {
      { lnum = 1, col = 2, message = "Unknown function" },
    })
    vim.lsp.get_clients = function(filter)
      if filter and filter.method == "workspace/symbol" then
        return { {} }
      end
      return get_clients(filter)
    end
    vim.lsp.buf_request_all = function(buf, method, params, cb)
      assert.equal(src, buf)
      assert.equal("workspace/symbol", method)
      assert.equal("clock", params.query)
      vim.schedule(function()
        cb({
          {
            result = {
              {
                name = "ClockSymbol",
                location = {
                  uri = vim.uri_from_fname(root .. "/lib/my clock.lua"),
                  range = { start = { line = 1 } },
                },
              },
            },
          },
        })
      end)
      return function() end
    end
    assert.equal("<Plug>(slop-ask-ask)", vim.fn.maparg(" aq", "n"))
    h.feed("<leader>aq")
    assert.equal("slopprompt", vim.bo.filetype)
    assert.equal(0, #srv.requests)
    h.feed("i" .. question .. "<CR>")
    wait_for(answer)
    assert.equal("slop://ask", api.nvim_buf_get_name(0))
    local body = vim.json.decode(srv.requests[1].body)
    assert.matches("path:line:column", body.messages[1].content)
    local user = body.messages[2].content
    for _, s in ipairs({
      question,
      "Tree-sitter function",
      "unix_now()",
      "Unknown function",
      "ClockSymbol",
      "lib/my clock.lua:2: function clock()",
    }) do
      assert.truthy(user:find(s, 1, true), s .. " missing in " .. user)
    end
    vim.cmd.cd(root .. "/lib")
    h.feed("<CR>")
    assert.equal(root .. "/lib/my clock.lua", api.nvim_buf_get_name(0))
    assert.same({ 2, 9 }, api.nvim_win_get_cursor(0))
    assert.equal("  return unix_now()", api.nvim_buf_get_lines(src, 1, 2, false)[1])
  end)

  it("tracks a Visual selection through the prompt and follow-ups, then drops it on a fresh question", function()
    answers = { answer, "Second answer", "Fresh answer" }
    api.nvim_buf_set_lines(src, 1, 2, false, { "  return café()" })
    api.nvim_win_set_cursor(0, { 2, 9 })
    assert.equal("<Plug>(slop-ask-ask)", vim.fn.maparg(" aq", "x"))
    h.feed("v3l<leader>aq")
    assert.equal("slopprompt", vim.bo.filetype)
    assert.equal(0, #srv.requests)
    api.nvim_buf_set_lines(src, 0, 0, false, { "-- new first line" })
    h.feed("iWhat does this do?<CR>")
    wait_for(answer)
    assert.matches("Selection: main%.lua:3:10\ncafé\n\nCursor: main%.lua:3:13", latest_question())
    assert.matches("main%.lua:3:   return café%(%)", latest_question())

    api.nvim_buf_set_text(src, 2, 10, 2, 11, { "o" })
    vim.cmd("SlopAsk Why?")
    wait_for("Second answer")
    assert.matches("Selection: main%.lua:3:10\ncofé\n\nCursor:", latest_question())
    assert.equal("Question: What does this do?", vim.json.decode(srv.requests[2].body).messages[2].content)
    h.feed("q")
    vim.cmd("SlopAsk Where?")
    wait_for("Fresh answer")
    assert.falsy(latest_question():find("Selection:", 1, true))
    local ns = require("slop.core.util").ns("ask.selection")
    assert.same({}, api.nvim_buf_get_extmarks(src, ns, 0, -1, {}))
  end)

  it("includes lines beyond the cursor window and handles queued prompt keys", function()
    local lines = {}
    for i = 1, 30 do
      lines[i] = "-- line " .. i
    end
    api.nvim_buf_set_lines(src, 0, -1, false, lines)
    h.feed("ggV19j<leader>aqExplain this<CR>")
    wait_for(answer)
    assert.matches("Question: Explain this", latest_question())
    assert.matches("Selection: main%.lua:1:1\n%-%- line 1\n.-%-%- line 20\n\nCursor:", latest_question())
  end)

  it("uses whole lines for a backward block selection, like Edit", function()
    h.feed("<C-v>kl<leader>aqWhy?<CR>")
    wait_for(answer)
    assert.matches("Selection: main%.lua:1:1\nlocal function show_time%(%)\n  return 42\n\nCursor:", latest_question())
  end)

  it("clips large selections on UTF-8 boundaries and keeps surrounding context", function()
    api.nvim_buf_set_lines(src, 0, -1, false, { "-- start", ("é"):rep(5000), "-- tail" })
    h.feed("ggVG<leader>aqExplain this<CR>")
    wait_for(answer)
    local user = latest_question()
    assert.matches("Selection: main%.lua:1:1\n%-%- start\né", user)
    assert.matches("é…\n%[Selection truncated%]\n\nCursor:", user)
    assert.matches("main%.lua:3: %-%- tail", user)
    assert.matches("beginning of the selection", notes[#notes])
  end)

  it("redacts the last included line before truncating a selection by line count", function()
    local lines = vim.fn["repeat"]({ "x" }, 999)
    vim.list_extend(lines, { token, "-- omitted" })
    api.nvim_buf_set_lines(src, 0, -1, false, lines)
    vim.cmd("%SlopAsk Explain")
    wait_for(answer)
    assert.matches("x\n<redacted>\n%[Selection truncated%]\n\nCursor:", latest_question())
    assert.falsy(latest_question():find(token, 1, true))
  end)

  it("accepts a Visual command range and an explicit range with a prompt", function()
    answers = { answer, "Another answer" }
    h.feed("Vj:SlopAsk Why?<CR>")
    wait_for(answer)
    assert.matches("Selection: main%.lua:2:1\n  return 42\nend\n\nCursor:", latest_question())
    h.feed("q")
    vim.cmd("1Slop ask followup Why?")
    assert.matches("original selection", notes[#notes])
    assert.equal(1, #srv.requests)
    vim.cmd("1Slop ask run")
    h.feed("iWhat?<CR>")
    wait_for("Another answer")
    assert.matches("Selection: main%.lua:1:1\nlocal function show_time%(%)\n\nCursor:", latest_question())
  end)

  it("redacts a partial token using the complete source line", function()
    api.nvim_buf_set_lines(src, 1, 2, false, { '  return "' .. token .. '"' })
    api.nvim_win_set_cursor(0, { 2, 15 })
    h.feed("v10l<leader>aqWhy?<CR>")
    wait_for(answer)
    assert.matches("Selection: main%.lua:2:16\n<redacted>\n\nCursor:", latest_question())
    assert.falsy(latest_question():find("xxxxx", 1, true))
  end)

  it("refreshes whole lines when boundary text changes and excludes adjacent insertions", function()
    answers = { answer, "Updated" }
    h.feed("ggVj<leader>aq")
    api.nvim_buf_set_lines(src, 0, 0, false, { "-- above" })
    api.nvim_buf_set_lines(src, 3, 3, false, { "-- below" })
    api.nvim_buf_set_text(src, 2, 11, 2, 11, { " + 1" })
    h.feed("iExplain<CR>")
    wait_for(answer)
    assert.matches(
      "Selection: main%.lua:2:1\nlocal function show_time%(%)\n  return 42 %+ 1\n\nCursor:",
      latest_question()
    )
    api.nvim_buf_set_lines(src, 2, 3, false, { "  return 99" })
    api.nvim_buf_set_text(src, 1, 0, 1, 0, { "-- " })
    vim.cmd("SlopAsk Why?")
    wait_for("Updated")
    assert.matches(
      "Selection: main%.lua:2:1\n%-%- local function show_time%(%)\n  return 99\n\nCursor:",
      latest_question()
    )
  end)

  it("tracks multiline replacements through both kinds of edit and ignores adjacent rows", function()
    answers = { answer, "Updated" }
    api.nvim_buf_set_lines(src, 0, -1, false, { "before", "a", "b", "c", "d", "after" })
    vim.cmd("2,5SlopAsk")
    api.nvim_buf_set_text(src, 1, 0, 4, 1, { "first", "second", "third", "fourth", "fifth" })
    h.feed("iExplain<CR>")
    wait_for(answer)
    assert.matches("Selection: main%.lua:2:1\nfirst\nsecond\nthird\nfourth\nfifth\n\nCursor:", latest_question())
    api.nvim_buf_set_lines(src, 1, 1, false, { "above" })
    api.nvim_buf_set_lines(src, 7, 7, false, { "below" })
    api.nvim_buf_set_lines(src, 2, 7, false, { "new first", "new last" })
    vim.cmd("SlopAsk Why?")
    wait_for("Updated")
    assert.matches("Selection: main%.lua:3:1\nnew first\nnew last\n\nCursor:", latest_question())
  end)

  it("keeps replaced characters at either edge, excludes insertions and stops on deletion in a follow-up", function()
    answers = { answer, "Changed" }
    api.nvim_buf_set_lines(src, 0, -1, false, { "say hello here" })
    h.feed("gg0wviw<leader>aqWhy?<CR>")
    wait_for(answer)
    api.nvim_buf_set_text(src, 0, 4, 0, 5, { "H" })
    api.nvim_buf_set_text(src, 0, 8, 0, 9, { "Ö" })
    api.nvim_buf_set_text(src, 0, 10, 0, 10, { "!" })
    api.nvim_buf_set_text(src, 0, 4, 0, 4, { "¡" })
    vim.cmd("SlopAsk Why?")
    wait_for("Changed")
    assert.matches("Selection: main%.lua:1:7\nHellÖ\n\nCursor:", latest_question())
    h.feed("a")
    api.nvim_buf_set_text(src, 0, 6, 0, 12, {})
    h.feed("iWhy?<CR>")
    wait_notice("selection was deleted")
    assert.equal(2, #srv.requests)
    assert.truthy(displayed():find("Changed", 1, true))
  end)

  it("invalidates selection coordinates after reloading a shifted file", function()
    vim.cmd("2SlopAsk Why?")
    wait_for(answer)
    local origin = require("slop.modules.ask.view").origin()
    h.feed("q")
    h.write(root .. "/main.lua", "-- shifted\n-- unrelated line\n  return 42\n")
    vim.cmd("edit!")
    assert.is_nil(require("slop.modules.ask.tools").selection_range(origin))
    vim.cmd("Slop ask followup Why?")
    assert.matches("selection is no longer available", notes[#notes])
    assert.equal(1, #srv.requests)
  end)

  it("recovers a line selection when deletion is undone during the prompt or before a follow-up", function()
    answers = { answer, "After undo" }
    local function delete_and_undo()
      api.nvim_buf_call(src, function()
        vim.cmd("silent 2,3delete _")
        vim.cmd("silent undo")
      end)
    end
    vim.cmd("2,3SlopAsk")
    delete_and_undo()
    h.feed("iWhy?<CR>")
    wait_for(answer)
    assert.matches("Selection: main%.lua:2:1\n  return 42\nend\n\nCursor:", latest_question())
    delete_and_undo()
    vim.cmd("Slop ask followup Why?")
    wait_for("After undo")
    assert.matches("Selection: main%.lua:2:1\n  return 42\nend\n\nCursor:", latest_question())
  end)

  for _, edit in ipairs({
    { "three separate line deletions", "2G" .. ("dd"):rep(3) .. "uuu" },
    { "a join with the preceding line", "1GJu" },
    { "a join with the following line", "4GJu" },
    { "a whole-buffer deletion", "ggdGu" },
  }) do
    it("restores exactly the selected lines after undoing " .. edit[1], function()
      local lines = { "before", "  two", "three", "four", "after", "end" }
      h.write(root .. "/undo.lua", table.concat(lines, "\n") .. "\n")
      vim.cmd.edit(root .. "/undo.lua")
      local win = api.nvim_get_current_win()
      answers = { answer, "After undo" }
      vim.cmd("2,4SlopAsk Why?")
      wait_for(answer)
      api.nvim_set_current_win(win)
      h.feed(edit[2])
      assert.same(lines, api.nvim_buf_get_lines(0, 0, -1, false))
      vim.cmd("Slop ask followup Why?")
      wait_for("After undo")
      assert.equal("  two\nthree\nfour", latest_question():match("Selection: undo%.lua:2:1\n(.-)\n\nCursor:"))
    end)
  end

  it("distinguishes undo from inserting unrelated text in place of a deleted selection", function()
    answers = { answer, "Restored word" }
    h.feed("viw<leader>aqWhy?<CR>")
    wait_for(answer)
    api.nvim_buf_call(src, function()
      vim.cmd("normal! 2G0wdiw")
      vim.cmd("silent undo")
    end)
    vim.cmd("SlopAsk Why?")
    wait_for("Restored word")
    assert.matches("Selection: main%.lua:2:3\nreturn\n\nCursor:", latest_question())
    api.nvim_buf_set_text(src, 1, 2, 1, 8, {})
    api.nvim_buf_set_text(src, 1, 2, 1, 2, { "delete" })
    vim.cmd("SlopAsk Why?")
    assert.matches("selection is no longer available", notes[#notes])
    assert.equal(2, #srv.requests)
  end)

  it("can retry a failed question after its selection disappeared", function()
    answers = { "  ", answer }
    h.feed("V<leader>aqWhy?<CR>")
    wait_for("empty answer")
    api.nvim_buf_set_lines(src, 1, 2, false, {})
    vim.cmd("SlopAsk Retry")
    wait_for(answer)
    assert.falsy(latest_question():find("Selection:", 1, true))
  end)

  it("keeps a new selection after deleting and reopening its buffer", function()
    answers = { answer, "Second", "Third" }
    vim.cmd("2SlopAsk Why?")
    wait_for(answer)
    h.feed("q")
    vim.cmd("enew")
    vim.cmd.bdelete(src)
    vim.cmd.edit(root .. "/main.lua")
    vim.cmd("1SlopAsk Explain")
    wait_for("Second")
    vim.cmd("SlopAsk Why?")
    wait_for("Third")
    assert.matches("Selection: main%.lua:1:1\nlocal function show_time%(%)\n\nCursor:", latest_question())
  end)

  it("refuses a selection that the project context rules would exclude", function()
    h.write(root .. "/.github/ci.yml", "name: ci\non: push\n")
    vim.cmd.edit(root .. "/.github/ci.yml")
    h.feed("ggVj<leader>aqExplain this<CR>")
    wait_notice("cannot include selections")
    vim.cmd("SlopAsk Explain this")
    assert.matches("cannot include this source", notes[#notes])
    assert.equal(0, #srv.requests)
    assert.equal(root .. "/.github/ci.yml", api.nvim_buf_get_name(0))
  end)

  it("reads a named source before its first save without accepting nonexistent citations", function()
    answers = { "See `lib/new.lua:1`", "Selected" }
    vim.cmd.edit(root .. "/lib/new.lua")
    api.nvim_buf_set_lines(0, 0, -1, false, { "local value = 42", 'return "' .. token .. '"' })
    vim.cmd("SlopAsk Why?")
    wait_for("See `lib/new.lua:1`")
    assert.matches("lib/new%.lua:1: local value = 42", latest_question())
    assert.falsy(latest_question():find(token, 1, true))
    h.feed("gq")
    assert.matches("No valid project references", notes[#notes])
    h.feed("q")
    vim.cmd("1SlopAsk Why?")
    wait_for("Selected")
    assert.matches("Selection: lib/new%.lua:1:1\nlocal value = 42", latest_question())
    assert.is_nil(vim.uv.fs_stat(root .. "/lib/new.lua"))
  end)

  it("rejects new sources with a blocked name, an excluded effective path or an outside parent", function()
    local outside = h.tmpdir("outside")
    assert(vim.uv.fs_symlink(outside, root .. "/external"))
    assert(vim.uv.fs_symlink(outside .. "/missing", root .. "/dangling"))
    for _, path in ipairs({ "credentials.txt", "external/new.lua", "dangling", "missing/new.lua" }) do
      vim.cmd.edit(root .. "/" .. path)
      vim.cmd("1SlopAsk Why?")
      assert.matches("othing was sent", notes[#notes])
    end
    vim.cmd.edit(root .. "/new.lua")
    vim.b.slop_secret_path = outside .. "/new.lua"
    vim.cmd("1SlopAsk Why?")
    assert.matches("cannot include selections", notes[#notes])
    vim.b.slop_secret_path = root .. "/.env"
    vim.cmd("1SlopAsk Why?")
    assert.matches("blocked", notes[#notes])
    vim.cmd.edit(outside .. "/unrelated.lua")
    vim.cmd("SlopAsk Why?")
    assert.matches("No project marker", notes[#notes])
    assert.equal(0, #srv.requests)
  end)

  it("limits a markerless directory to the current source for API requests and refuses implicit ACP access", function()
    local home = h.tmpdir("home")
    h.write(home .. "/.profile", "clock profile\n")
    h.write(home .. "/notes.txt", "clock personal\n")
    h.write(home .. "/source.lua", "return clock()\n")
    vim.cmd.cd(home)
    vim.cmd.edit(home .. "/.profile")
    vim.cmd("SlopAsk clock")
    assert.matches("No project marker", notes[#notes])
    vim.cmd.edit(home .. "/source.lua")
    local looked_up = false
    vim.lsp.get_clients = function(filter)
      if filter and filter.method then
        looked_up = true
      end
      return get_clients(filter)
    end
    answers = { "`source.lua:1` and `notes.txt:1`" }
    vim.cmd("1SlopAsk clock")
    wait_for("`source.lua:1`")
    assert.equal(1, #srv.requests)
    assert.matches("Selection: source%.lua:1:1\nreturn clock", latest_question())
    assert.falsy(latest_question():find("personal"))
    assert.falsy(latest_question():find("Project search"))
    assert.is_false(looked_up)
    h.feed("gq")
    assert.equal(1, #vim.fn.getqflist())
    vim.cmd.cclose()
    h.feed("q")
    local agent, log = mock.agent()
    require("slop").setup({ ai = { provider = "acp", acp = agent } })
    vim.cmd("SlopAsk clock")
    assert.matches("ACP requires a project marker", notes[#notes])
    assert.is_nil(require("slop.services.ai.acp").get("ai.acp"))
    assert.same({}, log.entries())
  end)

  it("searches the marked cwd from launch, help and quickfix buffers without including special buffer text", function()
    answers = { "Launch answer", "Help answer", "Quickfix answer" }
    vim.cmd.cd(root .. "/lib")
    vim.cmd.enew()
    vim.cmd("SlopAsk " .. question)
    wait_for("Launch answer")
    assert.matches("lib/my clock%.lua:2: function clock", latest_question())
    h.feed("q")
    vim.cmd("help help")
    vim.cmd("SlopAsk " .. question)
    wait_for("Help answer")
    assert.matches("lib/my clock%.lua:2: function clock", latest_question())
    assert.falsy(latest_question():find("Cursor:", 1, true))
    h.feed("q")
    vim.cmd.helpclose()
    vim.fn.setqflist({ { bufnr = src, lnum = 2, text = "unrelated quickfix text" } })
    vim.cmd.copen()
    vim.cmd("SlopAsk " .. question)
    wait_for("Quickfix answer")
    assert.matches("lib/my clock%.lua:2: function clock", latest_question())
    assert.falsy(latest_question():find("unrelated quickfix text", 1, true))
    h.feed("q")
    vim.cmd.cclose()
  end)

  it("rechecks the cwd project for non-file sources and never searches a markerless working directory", function()
    local other = h.tmpdir("other")
    h.write(other .. "/notes.txt", "clock personal\n")
    vim.cmd.enew()
    vim.cmd("Slop ask preview clock")
    assert.matches("function clock", preview())
    vim.fn.delete(root .. "/.git", "rf")
    h.feed("<CR>")
    assert.matches("source or project changed", notes[#notes])
    vim.fn.mkdir(root .. "/.git", "p")
    vim.cmd("Slop ask preview clock")
    preview()
    vim.fn.mkdir(other .. "/.git", "p")
    vim.cmd.cd(other)
    h.feed("<CR>")
    assert.matches("source or project changed", notes[#notes])
    vim.fn.delete(other .. "/.git", "rf")
    vim.cmd("Slop ask preview clock")
    local text = preview()
    assert.falsy(text:find("Project search", 1, true))
    assert.falsy(text:find("personal", 1, true))
    h.feed("q")
    vim.cmd("help help")
    vim.cmd("SlopAsk clock")
    assert.matches("No project marker", notes[#notes])
    vim.cmd.helpclose()
    assert.equal(0, #srv.requests)
  end)

  it("uses only the existing loose file even when cwd is in a different project", function()
    local other = h.tmpdir("loose")
    h.write(other .. "/script.lua", "return clock()\n")
    h.write(other .. "/other.lua", "local clock = 3\n")
    vim.cmd.edit(other .. "/script.lua")
    vim.cmd("SlopAsk " .. question)
    wait_for(answer)
    assert.matches("script%.lua:1: return clock", latest_question())
    assert.falsy(latest_question():find("Project search"))
    assert.falsy(latest_question():find("other.lua", 1, true))
  end)

  for _, start in ipairs({ "dashboard", "empty", "winfixbuf" }) do
    it("keeps the original project after jumping from " .. start, function()
      answers = { answer, "Continued" }
      if start == "winfixbuf" then
        vim.wo.winfixbuf = true
      else
        vim.cmd.enew()
        if start == "dashboard" then
          vim.bo.buftype, vim.bo.bufhidden, vim.bo.modifiable = "nofile", "wipe", false
        end
      end
      local win = api.nvim_get_current_win()
      vim.cmd("SlopAsk " .. question)
      wait_for(answer)
      h.feed("<CR>")
      assert.equal(root .. "/lib/my clock.lua", api.nvim_buf_get_name(0))
      if start ~= "empty" then
        assert.not_equal(win, api.nvim_get_current_win())
      end
      if start == "winfixbuf" then
        vim.wo[win].winfixbuf = false
      end
      vim.cmd("Slop ask followup Who calls it?")
      wait_for("Continued")
      assert.equal(answer, vim.json.decode(srv.requests[2].body).messages[3].content)
      assert.falsy(latest_question():find("Cursor: lib/my clock", 1, true))
    end)
  end

  it("follows up from Ask's quickfix list after :cd and includes a selected answer excerpt", function()
    answers = { "One\nSee `lib/my clock.lua`:2:10 and main.lua#L1", "Two `main.lua:2`", "Three" }
    vim.cmd("SlopAsk " .. question)
    wait_for("main.lua#L1")
    vim.cmd("2SlopAsk Explain")
    wait_for("Two `main.lua:2`")
    assert.matches("Selected answer text:\nSee `lib/my clock.lua`", latest_question())
    vim.cmd.cd(h.tmpdir("elsewhere"))
    h.feed("gq")
    assert.equal(3, #vim.fn.getqflist())
    vim.cmd("Slop ask followup What else?")
    wait_for("Three")
    assert.matches("Cursor: main%.lua", latest_question())
    assert.falsy(srv.requests[3].body:find("Selected answer text", 1, true))
    vim.cmd.cclose()
  end)

  it("reports an out-of-range citation without a Neovim error", function()
    answers = { "See `lib/my clock.lua:99-101`." }
    vim.cmd("SlopAsk " .. question)
    wait_for("99-101")
    h.feed("<CR>")
    assert.matches("outside the file", notes[#notes])
  end)

  it("distinguishes literal hashes in filenames from line markers when moving and jumping", function()
    local names = { "issue#2.lua", "issue#L2 file.lua", "issue#L2", "lib/my clock.lua" }
    local positions = { { 1, 0 }, { 2, 0 }, { 1, 0 }, { 2, 9 } }
    for _, name in ipairs({ "issue", names[1], names[2], names[3], "-3" }) do
      h.write(root .. "/" .. name, "one\ntwo\n")
    end
    answers = { "See `issue#2.lua#L1`, `issue#L2 file.lua`:2, `issue#L2`:1 and `lib/my clock.lua:2:10-3:4`." }
    vim.cmd("SlopAsk Why?")
    wait_for("issue#2.lua")
    local win = api.nvim_get_current_win()
    for i, name in ipairs(names) do
      h.feed("]r<CR>")
      assert.equal(root .. "/" .. name, api.nvim_buf_get_name(0))
      assert.same(positions[i], api.nvim_win_get_cursor(0))
      api.nvim_set_current_win(win)
    end
    h.feed("gq")
    assert.equal(#names, #vim.fn.getqflist())
  end)

  it("keeps pending inline proposals out of the editor and search context", function()
    local diff = require("slop.core.ui.diff")
    local review = diff.show(src, { 1, 2 }, { "  return clock_tentative()" }, {})
    vim.cmd("SlopAsk " .. question)
    assert.matches("pending inline review", notes[#notes])
    vim.cmd.edit(root .. "/lib/my clock.lua")
    vim.cmd("SlopAsk " .. question)
    wait_for(answer)
    assert.equal(1, #srv.requests)
    assert.falsy(latest_question():find("clock_tentative", 1, true))
    local text, err = require("slop.services.ai.acp").read_text_file({ path = root .. "/main.lua" }, { root = root })
    assert.is_nil(text)
    assert.matches("pending inline review", err.message)
    review:reject_all()
  end)

  it("uses the marked working directory for ACP from an unnamed buffer and refuses cross-project follow-ups", function()
    local agent, log = mock.agent({ turns = { { { chunk = answer } } } })
    require("slop").setup({ ask = { provider = "acp", acp = agent } })
    vim.cmd.enew()
    vim.cmd("SlopAsk " .. question)
    wait_for(answer)
    assert.equal(root, log.received("session/new")[1].params.cwd)
    assert.matches("function clock", log.received("session/prompt")[1].params.prompt[1].text)
    h.feed("q")
    local other = h.tmpdir("other")
    vim.fn.mkdir(other .. "/.git", "p")
    vim.cmd.cd(other)
    vim.cmd("Slop ask followup Why?")
    assert.matches("different project", notes[#notes])
    vim.fn.delete(other .. "/.git", "rf")
    vim.cmd("SlopAsk clock")
    assert.matches("ACP requires a project marker", notes[#notes])
    assert.equal(1, #log.received("session/new"))
  end)

  it("discards cancelled, deleted and blocked selections without sending a question", function()
    local ns = require("slop.core.util").ns("ask.selection")
    h.feed("V<leader>aq")
    h.feed("<C-c>")
    assert.same({}, api.nvim_buf_get_extmarks(src, ns, 0, -1, {}))
    h.feed("V<leader>aq")
    api.nvim_buf_set_lines(src, 1, 2, false, {})
    h.feed("iExplain this<CR>")
    wait_notice("selection was deleted")
    vim.b[src].slop_secret_path = root .. "/.env"
    vim.cmd("1,2SlopAsk What?")
    assert.matches("blocked", notes[#notes])
    assert.same({}, api.nvim_buf_get_extmarks(src, ns, 0, -1, {}))
    assert.equal(0, #srv.requests)
  end)

  it("streams a single API answer and exports unique citations after completion", function()
    answers = {
      function(res)
        res.stream(200, {
          delta("See `lib/my "),
          delta("clock.lua:2:10` for the implementation."),
          delta(" Also main.lua:2 and `main.lua:2`."),
          http.sse("[DONE]"),
        })
      end,
    }
    vim.cmd("SlopAsk how does time work?")
    assert(http.wait(function()
      return #require("slop.modules.ask.view").origin().history == 1
    end))
    assert.equal(answer .. " Also main.lua:2 and `main.lua:2`.", displayed())
    assert.equal(1, #srv.requests)
    local body = vim.json.decode(srv.requests[1].body)
    assert.is_true(body.stream)
    assert.falsy(body.messages[1].content:find('"tool"', 1, true))
    assert.matches("how does time work", body.messages[2].content)
    h.feed("]r")
    assert.equal(5, api.nvim_win_get_cursor(0)[2])
    h.feed("gq")
    local qf = vim.fn.getqflist()
    assert.equal(2, #qf)
    assert.equal(root .. "/lib/my clock.lua", api.nvim_buf_get_name(qf[1].bufnr))
    assert.equal(2, qf[1].lnum)
    assert.equal(10, qf[1].col)
    assert.equal(src, qf[2].bufnr)
  end)

  it("treats JSON and invoke tags as answer text without issuing more requests", function()
    local json = '{"tool":"search","query":"slop.modules."}'
    local examples = { json, "<invoke\n" .. json, "```json\n" .. json .. "\n```" }
    answers = vim.list_slice(examples)
    for i, example in ipairs(examples) do
      vim.cmd("SlopAsk Show me an example")
      wait_for(example)
      assert.equal(i, #srv.requests)
      assert.equal(example, displayed())
      h.feed("q")
    end
  end)

  it("continues from the split with redacted exchanges and fresh project context", function()
    local second = "It returns the value at `main.lua:2`."
    answers = { answer .. " " .. token, second, "Third answer" }
    vim.cmd("SlopAsk " .. question .. " " .. token)
    wait_for(answer)
    local buf = api.nvim_get_current_buf()
    assert.matches("a follow%-up", vim.wo.winbar)
    api.nvim_buf_set_lines(src, 1, 2, false, { "  return 43" })
    h.write(root .. "/lib/my clock.lua", "-- time\nfunction clock()\n  return new_time()\nend\n")
    vim.cmd.cd(root .. "/lib")
    h.feed("a")
    assert.equal("slopprompt", vim.bo.filetype)
    h.feed("iWhy new_time?<CR>")
    wait_for(second)
    assert.equal(buf, api.nvim_get_current_buf())
    assert.equal(second, api.nvim_get_current_line())
    assert.falsy(displayed():find(token, 1, true))
    local messages = vim.json.decode(srv.requests[2].body).messages
    assert.equal(4, #messages)
    assert.same({ role = "user", content = "Question: " .. question .. " <redacted>" }, messages[2])
    assert.same({ role = "assistant", content = answer .. " <redacted>" }, messages[3])
    assert.matches("Question: Why new_time%?", messages[4].content)
    assert.matches("Cursor: main.lua:2:3", messages[4].content)
    assert.matches("return 43", messages[4].content)
    assert.matches("return new_time", messages[4].content)
    assert.falsy(srv.requests[2].body:find("read_time", 1, true))

    h.feed("[r")
    assert.matches("my clock.lua", api.nvim_get_current_line())
    h.feed("]r")
    assert.equal(second, api.nvim_get_current_line())
    vim.cmd("SlopAsk What about main.lua:1?")
    wait_for("Third answer")
    messages = vim.json.decode(srv.requests[3].body).messages
    assert.equal("Question: Why new_time?", messages[4].content)
    assert.equal(second, messages[5].content)
    h.feed("gq")
    assert.equal(2, #vim.fn.getqflist()) -- only answers contribute references
  end)

  it("gives the model the project skills that a conversation names", function()
    local held
    answers = {
      function(res)
        held = res
      end,
      "Second answer",
      "Third answer",
      "Fresh answer",
    }
    local dir = root .. "/.nvim/skills/"
    h.write(dir .. "cloudflare/SKILL.md", "Deploy with wrangler. " .. token .. "\n")
    h.write(dir .. "cloudflare/d1.md", "The binding is DB.\n")
    h.write(dir .. "testing.md", "Use fakes.\n")
    local function system(i)
      local messages = vim.json.decode(srv.requests[i].body).messages
      assert.falsy(messages[#messages].content:find("wrangler", 1, true), "a skill is no project data")
      return messages[1].content
    end
    vim.cmd("SlopAsk how can we integrate Cloudflare with this")
    wait_for("Asking about the project with skill cloudflare (2 files)…")
    assert(http.wait(function()
      return held
    end))
    held.json(200, { choices = { { message = { content = answer } } } })
    wait_for(answer)
    local first = system(1)
    assert.truthy(first:find("Deploy with wrangler. <redacted>\n</file>", 1, true), first)
    assert.truthy(first:find("The binding is DB.", 1, true))
    assert.falsy(first:find("Use fakes.", 1, true))

    -- a follow-up need not repeat the name, and starts with the same text (which providers can reuse)
    vim.cmd("SlopAsk And the database?")
    wait_for("Second answer")
    assert.equal(first, system(2))
    vim.cmd("SlopAsk How does testing work there?")
    wait_for("Third answer")
    assert.equal(first:gsub("</skill>$", ""), system(3):sub(1, #first - #"</skill>"))
    assert.truthy(system(3):find("Use fakes.", 1, true))
    h.feed("q")
    vim.cmd("SlopAsk Where is the clock?")
    wait_for("Fresh answer")
    assert.falsy(system(4):find("<skill", 1, true))
  end)

  it("shows named skills in a preview, sends exactly those and says what it cannot read", function()
    local path = root .. "/.nvim/skills/cloudflare/SKILL.md"
    h.write(path, "Deploy with wrangler.\n")
    vim.fn.mkdir(root .. "/.nvim/skills/empty", "p")
    vim.cmd("Slop ask preview cloudflare or empty?")
    assert.matches("Deploy with wrangler%.", preview())
    local function count()
      return #vim.tbl_filter(function(note)
        return note:find("skill empty: no text files", 1, true) ~= nil
      end, notes)
    end
    assert.equal(1, count())
    h.write(path, "Deploy by hand.\n")
    h.feed("<CR>")
    wait_notice("Project context changed")
    assert.equal(0, #srv.requests)
    vim.cmd("Slop ask preview cloudflare or empty?")
    local text = preview()
    h.feed("<CR>")
    wait_for(answer)
    for _, message in ipairs(vim.json.decode(srv.requests[1].body).messages) do
      assert.truthy(text:find(message.content, 1, true))
    end
    assert.equal(2, count())
  end)

  it("reads no skills for a loose file", function()
    local other = h.tmpdir("loose")
    h.write(other .. "/script.lua", "return clock()\n")
    h.write(other .. "/.nvim/skills/clock.md", "Use UTC.")
    vim.cmd.cd(other)
    vim.cmd.edit(other .. "/script.lua")
    vim.cmd("SlopAsk What does the clock do?")
    wait_for(answer)
    assert.falsy(srv.requests[1].body:find("Use UTC.", 1, true))
  end)

  it("allows explicit follow-ups after a jump or close and starts fresh from source", function()
    answers = { answer, "Second answer", "Third answer", "Fresh answer" }
    vim.cmd("Slop ask followup why?")
    assert.matches("No completed answer", notes[#notes])
    vim.cmd("SlopAsk " .. question)
    wait_for(answer)
    h.feed("<CR>")
    assert.equal(root .. "/lib/my clock.lua", api.nvim_buf_get_name(0))
    vim.cmd("Slop ask followup Who calls it?")
    wait_for("Second answer")
    local messages = vim.json.decode(srv.requests[2].body).messages
    assert.equal(answer, messages[3].content)
    assert.matches("Who calls it", messages[4].content)
    assert.matches("Cursor: main.lua:2:3", messages[4].content)
    h.feed("q")
    require("slop").ask.followup("Why?")
    wait_for("Third answer")
    assert.equal("Second answer", vim.json.decode(srv.requests[3].body).messages[5].content)
    h.feed("q")
    vim.cmd("Slop ask Another question")
    wait_for("Fresh answer")
    assert.equal("Fresh answer", displayed())
    assert.equal(2, #vim.json.decode(srv.requests[4].body).messages)
  end)

  it("keeps the selection after a nohidden jump and searches for the subject of a short follow-up", function()
    vim.o.hidden = false
    answers = { answer, "Here is the caller" }
    vim.cmd("2SlopAsk " .. question)
    wait_for(answer)
    h.feed("<CR>")
    assert.equal(root .. "/lib/my clock.lua", api.nvim_buf_get_name(0))
    assert.is_true(api.nvim_buf_is_loaded(src))
    h.write(root .. "/caller.lua", "local current = clock()\n")
    vim.cmd("Slop ask followup Who calls it?")
    wait_for("Here is the caller")
    assert.matches("Selection: main%.lua:2:1\n  return 42", latest_question())
    assert.matches("caller%.lua:1: local current = clock", latest_question())
    vim.cmd.bdelete(src)
    vim.cmd("Slop ask followup Why?")
    assert.matches("original buffer is gone", notes[#notes])
    assert.equal(2, #srv.requests)
  end)

  it("also finds a subject in a prior citation when the first question has no symbol", function()
    answers = { answer, "Called here" }
    vim.cmd("SlopAsk Where is this defined?")
    wait_for(answer)
    h.write(root .. "/caller.lua", "local current = clock()\n")
    vim.cmd("SlopAsk Who calls it?")
    wait_for("Called here")
    assert.matches("caller%.lua:1: local current = clock", latest_question())
  end)

  it("keeps the previous symbol in pronoun questions while retaining new search terms", function()
    answers = { answer, "Here are the files", "In the scheduler" }
    vim.cmd("SlopAsk " .. question)
    wait_for(answer)
    h.write(root .. "/caller.lua", "local current = clock()\n")
    vim.cmd("SlopAsk Which files use it?")
    wait_for("Here are the files")
    assert.matches("caller%.lua:1: local current = clock", latest_question())
    h.write(root .. "/other.lua", "local scheduler = build()\n")
    vim.cmd("SlopAsk Does it use the scheduler?")
    wait_for("In the scheduler")
    assert.matches("caller%.lua:1: local current = clock", latest_question())
    assert.matches("other%.lua:1: local scheduler", latest_question())
    local tools = require("slop.modules.ask.tools")
    local history = { { question = question, answer = answer } }
    assert.same({ "clock" }, tools.terms("Which other files use it?", history))
    assert.same({ "clock", "scheduler" }, tools.terms("Does it use the scheduler?", history))
    assert.same({ "scheduler" }, tools.terms("Where is scheduler?", history))
  end)

  it("keeps a failed fresh question and restores the last successful thread, selection and references", function()
    answers = {
      answer,
      function(res)
        res.json(500, { error = { message = "unavailable" } })
      end,
      "Recovered",
    }
    vim.cmd("2SlopAsk " .. question)
    wait_for(answer)
    h.feed("q")
    vim.cmd("1SlopAsk New question " .. token)
    wait_for("HTTP 500")
    assert.matches("> New question <redacted>", displayed())
    assert.falsy(displayed():find(token, 1, true))
    h.feed("a")
    assert.matches("No completed answer", notes[#notes])
    assert.equal("slop://ask", api.nvim_buf_get_name(0))
    vim.cmd("Slop ask open")
    assert.equal(answer, displayed())
    h.feed("<CR>")
    assert.equal(root .. "/lib/my clock.lua", api.nvim_buf_get_name(0))
    vim.cmd("Slop ask followup Why?")
    wait_for("Recovered")
    local messages = vim.json.decode(srv.requests[3].body).messages
    assert.equal(4, #messages)
    assert.equal(answer, messages[3].content)
    assert.matches("Selection: main%.lua:2:1\n  return 42", messages[4].content)
    assert.falsy(srv.requests[3].body:find("New question", 1, true))
  end)

  it("does not continue a hidden answer while a fresh question streams; Progress cancels cleanly", function()
    answers = {
      answer,
      function(res)
        res.stream(200, { delta("Unfinished") }, { hang = true })
      end,
    }
    local progress = require("slop").progress
    vim.cmd("SlopAsk " .. question)
    wait_for(answer)
    h.feed("q")
    vim.cmd("SlopAsk New question")
    wait_for("Unfinished")
    h.feed("a")
    assert.matches("No completed answer", notes[#notes])
    for _, task in ipairs(progress.items()) do
      if task.title == "ask" and task.cancel_id then
        vim.cmd("Slop progress cancel " .. task.cancel_id)
      end
    end
    wait_for("Question cancelled.")
    assert.falsy(displayed():find("Unfinished"))
    assert.falsy(displayed():find("Ask failed"))
    assert.equal(2, #srv.requests)
  end)

  it("keeps an active stream alive and excludes early EOF from history", function()
    require("slop").setup({
      ask = { api = { service = "openai", model = "test", url = srv.url, api_key = false }, timeout = 400 },
    })
    answers = {
      function(res)
        res.stream(200, { delta("A"), delta("B"), delta("C"), delta("D"), http.sse("[DONE]") }, { delay = 150 })
      end,
      function(res)
        res.stream(200, { delta("Incomplete answer") })
      end,
    }
    vim.cmd("SlopAsk Why?")
    wait_for("ABCD")
    local view = require("slop.modules.ask.view")
    assert(http.wait(view.completed))
    vim.cmd("SlopAsk Why else?")
    wait_for("without a completion signal")
    assert.matches("Incomplete answer", displayed())
    assert.equal(1, #view.origin().history)
  end)

  it("labels a timed-out API answer, redacts the partial text and keeps it out of history and references", function()
    answers = {
      function(res)
        res.stream(200, { delta("Unfinished `main.lua:2` " .. token) }, { hang = true })
      end,
      "Retried",
    }
    require("slop").setup({
      ask = { timeout = 400, api = { service = "openrouter", model = "test", url = srv.url, api_key = false } },
    })
    vim.cmd("SlopAsk Why?")
    wait_for("timed out")
    assert.matches("> Why%?", displayed())
    assert.matches("Partial answer %(incomplete%)", displayed())
    assert.matches("Unfinished `main%.lua:2` <redacted>", displayed())
    assert.falsy(displayed():find(token, 1, true))
    h.feed("gq")
    assert.matches("No valid project references", notes[#notes])
    vim.cmd("SlopAsk Retry")
    wait_for("Retried")
    assert.equal(2, #vim.json.decode(srv.requests[2].body).messages)
  end)

  it("counts idle time between ACP updates, including tool calls", function()
    local agent = mock.agent({
      default_turn = {
        { chunk = "Checking" },
        { sleep = 300 },
        { tool = { toolCallId = "1", kind = "search", title = "Search" } },
        { sleep = 300 },
        { chunk = "Found the clock" },
      },
    })
    require("slop").setup({ ask = { acp = agent, timeout = 500 } })
    vim.cmd("SlopAsk clock")
    wait_for("Checking\n\nFound the clock")
    assert(http.wait(require("slop.modules.ask.view").completed))
  end)

  it("preserves the agent's last streamed text on ACP timeout", function()
    local agent = mock.agent({ turns = { { { chunk = "Agent fragment " .. token }, { wait_cancel = true } } } })
    require("slop").setup({ ask = { provider = "acp", acp = agent, timeout = 700 } })
    vim.cmd("SlopAsk Why?")
    wait_for("agent timed out")
    assert.matches("Partial answer %(incomplete%)", displayed())
    assert.matches("Agent fragment <redacted>", displayed())
    assert.falsy(displayed():find(token, 1, true))
  end)

  it("shows a truncated nonstreaming answer above its error and replays only the successful history", function()
    require("slop").setup({
      ask = { api = { service = "openrouter", model = "test", url = srv.url, api_key = false, stream = false } },
    })
    answers = {
      answer,
      function(res)
        res.json(200, {
          choices = { { message = { content = "Fragment `main.lua:2` " .. token }, finish_reason = "length" } },
        })
      end,
      "Completed",
    }
    vim.cmd("SlopAsk " .. question)
    wait_for(answer)
    vim.cmd("SlopAsk Who calls it?")
    wait_for("Ask failed:")
    assert.is_false(vim.json.decode(srv.requests[2].body).stream)
    assert.matches(
      "Partial answer %(incomplete%).-Fragment `main%.lua:2` <redacted>.-Ask failed:.-max_tokens",
      displayed()
    )
    assert.falsy(displayed():find(token, 1, true))
    h.feed("gq")
    assert.equal(1, #vim.fn.getqflist())
    vim.cmd.cclose()
    vim.cmd("SlopAsk Retry")
    wait_for("Completed")
    local messages = vim.json.decode(srv.requests[3].body).messages
    assert.equal(4, #messages)
    assert.equal("Question: " .. question, messages[2].content)
    assert.equal(answer, messages[3].content)
    assert.falsy(srv.requests[3].body:find("Fragment", 1, true))
  end)

  it("shows redacted API chunks while streaming and skips cancelled and failed follow-ups in history", function()
    answers = {
      answer,
      function(res)
        res.stream(200, { delta("Partial " .. token:sub(1, 16)), delta(token:sub(17)) }, { hang = true })
      end,
      "  ",
      "Finally answered",
    }
    vim.cmd("SlopAsk " .. question)
    wait_for(answer)
    h.feed("a")
    h.feed("<C-c>")
    assert.equal(answer, displayed())
    vim.cmd("Slop ask followup pending")
    wait_for("Partial <redacted>")
    assert.falsy(displayed():find(token, 1, true))
    assert.truthy(displayed():find(answer, 1, true))
    vim.cmd("Slop ask cancel")
    wait_for("cancelled")
    assert.falsy(displayed():find("Partial", 1, true))
    assert.truthy(displayed():find(answer, 1, true))
    vim.cmd("Slop ask followup failed")
    wait_for("empty answer")
    h.feed("<leader>aq")
    h.feed("iTry again<CR>")
    wait_for("Finally answered")
    local messages = vim.json.decode(srv.requests[4].body).messages
    assert.equal(4, #messages)
    assert.equal(answer, messages[3].content)
    assert.matches("Try again", messages[4].content)
    assert.falsy(displayed():find("cancelled", 1, true))
  end)

  it("refuses follow-ups across projects, blocked buffers and configuration changes", function()
    vim.cmd("SlopAsk " .. question)
    wait_for(answer)
    h.feed("q")
    h.write(root .. "/.env", "private\n")
    vim.cmd.edit(root .. "/.env")
    vim.cmd("Slop ask followup why?")
    assert.matches("blocked", notes[#notes])
    local other = h.tmpdir("other")
    vim.fn.mkdir(other .. "/.git", "p")
    vim.cmd.edit(other .. "/app.lua")
    vim.cmd("Slop ask followup why?")
    assert.matches("different project", notes[#notes])
    vim.cmd("Slop ask open")
    require("slop").setup({ ask = { api = { url = srv.url, model = "different", api_key = false } } })
    vim.cmd("Slop ask followup why?")
    assert.matches("Configuration changed", notes[#notes])
    assert.equal(1, #srv.requests)
    assert.equal(answer, displayed())
  end)

  it("bounds replay to four recent exchanges and clips large answers", function()
    answers = { "First", "Second " .. ("x"):rep(9000), "Third", "Fourth", "Fifth", "Sixth\nMore detail" }
    for i = 1, 6 do
      local expected = answers[1]:sub(1, 5)
      vim.cmd("SlopAsk Question " .. i)
      wait_for(expected)
    end
    local messages = vim.json.decode(srv.requests[6].body).messages
    assert.equal(10, #messages)
    assert.equal("Question: Question 2", messages[2].content)
    assert.matches("…$", messages[3].content)
    assert.equal("Fifth", messages[9].content)
    assert.falsy(displayed():find("First", 1, true))
    vim.cmd.redraw()
    assert.equal("Sixth", api.nvim_get_current_line())
    assert.equal("More detail", vim.fn.getline(vim.fn.line("w$")))
  end)

  it("uses the original cursor for LSP definitions and filters locations outside this project", function()
    local params
    local outside = h.tmpdir("elsewhere") .. "/outside.lua"
    h.write(outside, "return false\n")
    vim.lsp.get_clients = function(filter)
      if filter and filter.method == "textDocument/definition" then
        return { {} }
      end
      return get_clients(filter)
    end
    vim.lsp.buf_request_all = function(_, _, make_params, cb)
      params = make_params({ offset_encoding = "utf-16" })
      cb({
        {
          result = {
            {
              targetUri = vim.uri_from_fname(root .. "/lib/my clock.lua"),
              targetSelectionRange = { start = { line = 1 } },
            },
            { uri = vim.uri_from_fname(outside), range = { start = { line = 0 } } },
          },
        },
      })
      return function() end
    end
    vim.cmd("SlopAsk Where is this defined?")
    wait_for(answer)
    assert.same({ line = 1, character = 2 }, params.position)
    assert.equal(vim.uri_from_bufnr(src), params.textDocument.uri)
    assert.matches("lib/my clock.lua:2: definition", srv.requests[1].body)
    assert.falsy(srv.requests[1].body:find("outside.lua", 1, true))
  end)

  it("prioritises identifiers and definitions before either search cutoff, including partial rg output", function()
    local tools = require("slop.modules.ask.tools")
    assert.same({ "http_client", "retry" }, tools.terms("How should I change the retry logic in http_client?"))
    local paths = {}
    for i = 1, 7 do
      local rel = "file" .. i .. ".lua"
      paths[i] = rel
      h.write(
        root .. "/" .. rel,
        ("clock()\n"):rep(5) .. (i == 7 and "function M.clock() end\n" or "function clockwork() end\n")
      )
    end
    local system = vim.system
    vim.fn.executable = function(name)
      return name == "rg" and 1 or executable(name)
    end
    vim.system = function(_, _, cb)
      cb({ code = 2, stdout = table.concat(paths, "\0") .. "\0" })
      return {}
    end
    local text
    tools.search({ root = root }, { "clock" }, function(result)
      text = result
    end)
    vim.system = system
    assert(http.wait(function()
      return text
    end))
    assert.matches("^file7%.lua:6: function M%.clock", text)
    assert.falsy(text:find("clockwork"))
    assert.equal(24, #vim.split(text, "\n"))
  end)

  it("searches live text without rg and respects a non-streaming API configuration", function()
    vim.fn.executable = function(name)
      if name == "rg" then
        return 0
      end
      return executable(name)
    end
    local buf = vim.fn.bufadd(root .. "/lib/my clock.lua")
    vim.fn.bufload(buf)
    api.nvim_buf_set_lines(buf, 1, 2, false, { "function clock_live()" })
    require("slop").setup({
      ask = { provider = "api", api = { url = srv.url, model = "test", api_key = false, stream = false } },
    })
    vim.cmd("SlopAsk " .. question)
    wait_for(answer)
    assert.is_false(vim.json.decode(srv.requests[1].body).stream)
    assert.matches("function clock_live", srv.requests[1].body)
  end)

  it("does not revive a cancelled lookup when a language server answers late", function()
    local reply, cancelled
    vim.lsp.get_clients = function(filter)
      if filter and filter.method == "workspace/symbol" then
        return { {} }
      end
      return get_clients(filter)
    end
    vim.lsp.buf_request_all = function(_, _, _, cb)
      reply = cb
      return function()
        cancelled = true
      end
    end
    vim.cmd("SlopAsk " .. question)
    vim.cmd.close()
    assert.is_true(cancelled)
    reply({})
    assert.equal(0, #srv.requests)
    assert.equal(src, api.nvim_get_current_buf())
  end)

  it("redacts questions and results and refuses blocked, missing and out-of-root references", function()
    h.write(root .. "/.env", "clock=do-not-send\n")
    h.write(root .. "/code.lua", "clock = '" .. token .. "'\n")
    h.write(root .. "/preview.lua", "clock = 'private'\n")
    local preview_buf = vim.fn.bufadd(root .. "/preview.lua")
    vim.fn.bufload(preview_buf)
    vim.b[preview_buf].slop_secret_path = root .. "/.env"
    local outside = h.tmpdir("outside") .. "/outside.lua"
    h.write(outside, "clock = 'private'\n")
    assert(vim.uv.fs_symlink(outside, root .. "/link.lua"))
    answers = { "Result: `.env:1`, `link.lua:1`, `../outside.lua:1`, `missing.lua:1` and `code.lua:1`" }
    vim.cmd("Slop ask clock " .. token)
    wait_for("Result:")
    local body = srv.requests[1].body
    assert.matches("<redacted>", body)
    for _, bad in ipairs({ token, "private", "do-not-send" }) do
      assert.falsy(body:find(bad, 1, true), body)
    end
    vim.cmd("Slop ask quickfix")
    local qf = vim.fn.getqflist()
    assert.equal(1, #qf)
    assert.equal(root .. "/code.lua", api.nvim_buf_get_name(qf[1].bufnr))
    vim.cmd.cclose()
    vim.cmd.edit(root .. "/.env")
    vim.cmd("SlopAsk clock")
    assert.matches("blocked", notes[#notes])
    assert.equal(1, #srv.requests)
  end)

  it("previews the exact redacted, bounded messages and waits for confirmation before resolving a key", function()
    local keys = 0
    require("slop").setup({
      ask = {
        api = {
          service = "openrouter",
          model = "test",
          url = srv.url,
          api_key = function()
            keys = keys + 1
            return "mock-key"
          end,
        },
      },
    })
    answers = { answer .. "\n" .. ("x"):rep(9000) .. "old tail", "Followed up" }
    api.nvim_buf_set_lines(src, 2, 3, false, { "-- " .. token, ("z"):rep(9000) .. "selection tail" })
    h.write(root .. "/caller.lua", "return clock() -- " .. token .. "\n")
    vim.cmd("2,4Slop ask preview clock " .. token)
    local text = preview()
    assert.is_false(vim.bo.modifiable)
    assert.matches("Question: clock <redacted>", text)
    assert.matches("Selection: main%.lua:2:1\n  return 42\n%-%- <redacted>", text)
    assert.matches("%[Selection truncated%]", text)
    assert.matches("caller%.lua:1: return clock%(%) %-%- <redacted>", text)
    assert.falsy(text:find(token, 1, true))
    assert.falsy(text:find("selection tail", 1, true))
    assert.equal(0, keys)
    assert.equal(0, #srv.requests)
    h.feed("<CR>")
    wait_for(answer)
    assert.equal(1, keys)
    assert.equal(1, #srv.requests)
    for _, message in ipairs(vim.json.decode(srv.requests[1].body).messages) do
      assert.truthy(text:find(message.content, 1, true))
    end
    vim.cmd("Slop ask preview Who calls it?")
    text = preview()
    assert.truthy(text:find(answer, 1, true))
    assert.falsy(text:find("old tail", 1, true))
    assert.equal(1, #srv.requests)
    h.feed("<CR>")
    wait_for("Followed up")
    assert.equal(2, #srv.requests)
    for _, message in ipairs(vim.json.decode(srv.requests[2].body).messages) do
      assert.truthy(text:find(message.content, 1, true))
    end
  end)

  it("cancels prompted and Lua previews without disturbing the conversation or leaking selections", function()
    vim.cmd("2SlopAsk Why?")
    wait_for(answer)
    vim.cmd("Slop ask preview")
    assert.equal("slopprompt", vim.bo.filetype)
    h.feed("iWhy?<CR>")
    assert.matches("Selection: main%.lua:2:1", preview())
    h.feed("q")
    assert.equal(answer, displayed())
    h.feed("q")
    for _, close in ipairs({ "<C-c>", ":close<CR>", ":Slop ask cancel<CR>" }) do
      require("slop").ask.preview("What?", { 1, 2 })
      assert.matches("Selection: main%.lua:1:1", preview())
      h.feed(close)
      assert.is_nil(require("slop.core.ui.scratch").find("ask/preview"))
      assert.equal(src, api.nvim_get_current_buf())
    end
    assert.equal(1, #srv.requests)
    assert.equal(2, #api.nvim_buf_get_extmarks(src, require("slop.core.util").ns("ask.selection"), 0, -1, {}))
    vim.cmd("Slop ask open")
    assert.equal(answer, displayed())
  end)

  it("cancels a ready preview on q or teardown without contacting the provider", function()
    local ns = require("slop.core.util").ns("ask.selection")
    for _, action in ipairs({ "q", ":Slop modules disable ask<CR>" }) do
      vim.cmd("1Slop ask preview clock")
      preview()
      h.feed(action)
      assert.equal(src, api.nvim_get_current_buf())
      assert.is_nil(require("slop.core.ui.scratch").find("ask/preview"))
      assert.same({}, api.nvim_buf_get_extmarks(src, ns, 0, -1, {}))
      assert.equal(0, #srv.requests)
    end
  end)

  it("rejects edits to a reviewed source, project match, preview text or policy before sending", function()
    vim.cmd("Slop ask preview clock")
    preview()
    api.nvim_buf_set_lines(src, 1, 2, false, { "  return 43" })
    h.feed("<CR>")
    assert.matches("source changed", notes[#notes])
    vim.cmd("Slop ask preview")
    assert.equal("clock", api.nvim_get_current_line())
    h.feed("<C-c>")
    vim.cmd("Slop ask preview clock")
    preview()
    h.write(root .. "/lib/my clock.lua", "function clock() return 123 end\n")
    h.feed("<CR>")
    assert(http.wait(function()
      return (notes[#notes] or ""):find("Project context changed")
    end))
    vim.cmd("Slop ask preview Why?")
    preview()
    vim.bo.modifiable = true
    api.nvim_buf_set_lines(0, 0, -1, false, { "reviewed" })
    h.feed("<CR>")
    assert.matches("preview was edited", notes[#notes])
    vim.cmd("Slop ask preview Why?")
    preview()
    require("slop").setup({ ask = { api = { model = "other", url = srv.url, api_key = false } } })
    h.feed("<CR>")
    assert.matches("Configuration changed", notes[#notes])
    assert.equal(0, #srv.requests)
  end)

  it("allows saving an unchanged preview source and rechecks the redacted content", function()
    api.nvim_buf_set_lines(src, 1, 2, false, { "  return 43" })
    vim.cmd("Slop ask preview clock")
    preview()
    api.nvim_buf_call(src, function()
      vim.cmd("silent write")
    end)
    h.feed("<CR>")
    wait_for(answer)
    assert.matches("return 43", latest_question())
  end)

  it("accepts reordered LSP symbols across preview limits but rejects a changed location", function()
    local calls = 0
    vim.lsp.get_clients = function(filter)
      if filter and filter.method == "workspace/symbol" then
        return { {} }
      end
      return get_clients(filter)
    end
    vim.lsp.buf_request_all = function(_, _, _, cb)
      calls = calls + 1
      local symbols = {}
      for i = 1, 60 do
        local line = calls == 4 and i == 1 and 1 or 0
        symbols[calls % 2 == 0 and 61 - i or i] = {
          name = ("Clock%02d"):format(i),
          location = { uri = vim.uri_from_fname(root .. "/main.lua"), range = { start = { line = line } } },
        }
      end
      cb({ { result = symbols } })
      return function() end
    end
    vim.cmd("Slop ask preview clock")
    local text = preview()
    assert.matches("Clock01.-Clock12", text)
    assert.falsy(text:find("Clock13", 1, true))
    h.feed("<CR>")
    wait_for(answer)
    assert.truthy(text:find(latest_question(), 1, true))
    h.feed("q")
    vim.cmd("Slop ask preview clock")
    preview()
    h.feed("<CR>")
    assert(http.wait(function()
      return (notes[#notes] or ""):find("Project context changed")
    end))
    assert.equal(4, calls)
    assert.equal(1, #srv.requests)
  end)

  it("omits a timed-out LSP lookup on confirmation and retries it only on a fresh preview", function()
    local calls, late, cancelled = 0, nil, false
    local symbol = {
      name = "LateClockSymbol",
      location = { uri = vim.uri_from_fname(root .. "/main.lua"), range = { start = { line = 1 } } },
    }
    local responses = { { result = { symbol } } }
    vim.lsp.get_clients = function(filter)
      if filter and filter.method == "workspace/symbol" then
        return { {} }
      end
      return get_clients(filter)
    end
    vim.lsp.buf_request_all = function(_, _, _, cb)
      calls = calls + 1
      if calls == 1 then
        late = cb
        return function()
          cancelled = true
        end
      end
      cb(responses)
      return function() end
    end
    vim.cmd("Slop ask preview clock")
    local text = preview()
    assert.is_true(cancelled)
    assert.equal(0, #srv.requests)
    assert.falsy(text:find("LateClockSymbol", 1, true))
    assert.matches("function clock", text)
    late(responses)
    h.feed("<CR>")
    wait_for(answer)
    assert.equal(1, calls)
    assert.equal(1, #srv.requests)
    assert.truthy(text:find(latest_question(), 1, true))
    assert.falsy(latest_question():find("LateClockSymbol", 1, true))
    h.feed("q")
    vim.cmd("Slop ask preview clock")
    assert.matches("LateClockSymbol", preview())
    assert.equal(2, calls)
    h.feed("q")
  end)

  it("still rechecks project matches when the preview's LSP lookup timed out", function()
    vim.lsp.get_clients = function(filter)
      if filter and filter.method == "workspace/symbol" then
        return { {} }
      end
      return get_clients(filter)
    end
    vim.lsp.buf_request_all = function()
      return function() end
    end
    vim.cmd("Slop ask preview clock")
    assert.matches("function clock", preview())
    h.write(root .. "/lib/my clock.lua", "function clock() return changed() end\n")
    h.feed("<CR>")
    assert(http.wait(function()
      return (notes[#notes] or ""):find("Project context changed")
    end))
    assert.equal(0, #srv.requests)
  end)

  it("cancels a preview during confirmation and ignores a late LSP response", function()
    local reply
    vim.lsp.get_clients = function(filter)
      if filter and filter.method == "textDocument/definition" then
        return { {} }
      end
      return get_clients(filter)
    end
    vim.lsp.buf_request_all = function(_, _, _, cb)
      reply = cb
      return function() end
    end
    vim.cmd("1Slop ask preview Why?")
    h.feed("<CR>")
    reply({})
    preview()
    local first = reply
    h.feed("<CR>")
    assert.not_equal(first, reply)
    vim.cmd.close()
    reply({})
    assert.equal(src, api.nvim_get_current_buf())
    assert.equal(0, #srv.requests)
    assert.same({}, api.nvim_buf_get_extmarks(src, require("slop.core.util").ns("ask.selection"), 0, -1, {}))
  end)

  it("discards a wiped conversation and refuses to send its outstanding follow-up preview", function()
    vim.cmd("1SlopAsk Why?")
    wait_for(answer)
    local buf = api.nvim_get_current_buf()
    vim.cmd("Slop ask preview Why?")
    preview()
    vim.cmd.bwipeout(buf)
    h.feed("<CR>")
    assert.matches("original conversation is gone", notes[#notes])
    assert.equal(1, #srv.requests)
    assert.same({}, api.nvim_buf_get_extmarks(src, require("slop.core.util").ns("ask.selection"), 0, -1, {}))
    vim.cmd("Slop ask quickfix")
    assert.matches("No valid project references", notes[#notes])
  end)

  it("warns about agent access and opens no ACP client until confirmation", function()
    local agent, log = mock.agent({ turns = { { { chunk = answer } } } })
    require("slop").setup({ ask = { provider = "acp", acp = agent } })
    require("slop").ask.preview(question)
    local text = preview()
    assert.matches("agent may inspect additional files", text)
    assert.matches("function clock", text)
    assert.is_nil(require("slop.services.ai.acp").get("ask.acp"))
    assert.same({}, log.entries())
    h.feed("<CR>")
    wait_for(answer)
    assert.equal(1, #log.received("session/prompt"))
    assert.equal(0, #srv.requests)
  end)

  it("shows ACP answer chunks before the turn ends and leaves tools and thoughts to the agent", function()
    local agent, log = mock.agent({
      turns = {
        {
          { thought = "hidden" },
          { tool = { toolCallId = "1", kind = "search", title = "Looking up modules" } },
          { chunk = "Modules live in " },
          { chunk = "`lua/slop/modules/`." },
          { wait_cancel = true },
        },
      },
    })
    require("slop").setup({ ask = { provider = "acp", acp = agent } })
    vim.cmd("SlopAsk where can i add a new module and where does the code go?")
    wait_for("Modules live in `lua/slop/modules/`.")
    assert.equal("Modules live in `lua/slop/modules/`.", displayed())
    local prompt = log.received("session/prompt")[1].params.prompt[1].text
    assert.falsy(prompt:find('"tool"', 1, true))
    vim.cmd("Slop ask cancel")
    wait_for("cancelled")
    assert(mock.wait(function()
      return #log.received("session/cancel") == 1
    end))
  end)

  it("uses the same project context with ACP and closes the session", function()
    local agent, log = mock.agent({
      turns = { { { thought = "hidden" }, { chunk = answer } }, { { chunk = "More detail" } } },
    })
    require("slop").setup({ ask = { provider = "acp", acp = agent } })
    vim.cmd("1,2Slop ask " .. question)
    wait_for(answer)
    assert.equal(answer, displayed())
    assert.equal(0, #srv.requests)
    assert.equal(root, log.received("session/new")[1].params.cwd)
    local first = log.received("session/prompt")[1].params.prompt[1].text
    assert.matches("function clock", first)
    assert.matches("Selection: main%.lua:1:1\nlocal function show_time%(%)\n  return 42\n\nCursor:", first)
    assert(mock.wait(function()
      return #log.received("session/close") == 1
    end))
    h.feed("q")
    assert.equal(src, api.nvim_get_current_buf())
    vim.cmd("Slop ask open")
    assert.equal(answer, api.nvim_get_current_line())
    vim.cmd("Slop ask Why?")
    wait_for("More detail")
    local prompt = log.received("session/prompt")[2].params.prompt[1].text
    assert.truthy(prompt:find("Question: " .. question, 1, true))
    assert.truthy(prompt:find("assistant:\n" .. answer, 1, true))
    assert.truthy(prompt:find("Question: Why?", 1, true))
    assert.falsy(prompt:find("hidden", 1, true))
  end)

  it("can cancel before submit or while waiting and reports empty answers", function()
    vim.cmd("SlopAsk")
    h.feed("<C-c>")
    assert.equal(0, #srv.requests)
    answers = { false, "  " }
    vim.cmd("SlopAsk why?")
    assert(http.wait(function()
      return #srv.requests == 1
    end))
    vim.cmd("Slop ask cancel")
    wait_for("cancelled")
    require("slop").ask.ask("why?")
    wait_for("empty answer")
  end)
end)
