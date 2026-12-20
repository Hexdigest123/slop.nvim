local h = require("helpers")
local api = vim.api
local http = require("services.ai.mock_server")
local mock = require("services.ai.acp.mock")

describe("Slop Ask", function()
  local root, src, srv, answers, notes, get_clients, request_all, executable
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
      ai = { provider = "api", api = { service = "openrouter", model = "test", url = srv.url, api_key = false } },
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
    require("slop").setup({ ai = false })
    srv.stop()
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
    local preview = vim.fn.bufadd(root .. "/preview.lua")
    vim.fn.bufload(preview)
    vim.b[preview].slop_secret_path = root .. "/.env"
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

  it("shows ACP answer chunks before the turn ends and leaves tools and thoughts to the agent", function()
    local agent, log = mock.agent({
      turns = { {
        { thought = "hidden" },
        { tool = { toolCallId = "1", kind = "search", title = "Looking up modules" } },
        { chunk = "Modules live in " },
        { chunk = "`lua/slop/modules/`." },
        { wait_cancel = true },
      } },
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
    vim.cmd("Slop ask " .. question)
    wait_for(answer)
    assert.equal(answer, displayed())
    assert.equal(0, #srv.requests)
    assert.equal(root, log.received("session/new")[1].params.cwd)
    assert.matches("function clock", log.received("session/prompt")[1].params.prompt[1].text)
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
