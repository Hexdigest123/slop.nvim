local h = require("helpers")

local SRC = {
  "local M = {}", -- 0
  "", -- 1
  "---Old doc.", -- 2
  "function M.add(a, b)", -- 3
  "  return a + b", -- 4
  "end", -- 5
  "", -- 6
  "function M.sub(a, b)", -- 7
  "  local token = 'sk-live-123'", -- 8
  "  return a - b", -- 9
  "end", -- 10
  "return M", -- 11
}

describe("doc module", function()
  local root, chat_reqs, answer, diff_calls, notes, cancelled, hold

  before_each(function()
    h.reset()
    notes = {}
    vim.notify = function(msg, level)
      notes[#notes + 1] = { msg = msg, level = level }
    end
    vim.cmd("silent! tabonly | silent! only | enew!")
    root = h.tmpdir("docroot")
    vim.fn.mkdir(root .. "/.git", "p")
    vim.cmd.cd(root)
    vim.g.slop = { ai = h.mock_api() }
    h.source_plugin()
    require("slop").setup({})
    chat_reqs, diff_calls, cancelled, hold = {}, {}, 0, false
    answer = { "```lua", "---Adds numbers.", "---@param a number", "```" }
    local registry = require("slop.core.registry")
    registry.service = function(name)
      assert.equal("ai", name)
      return {
        chat = function(req)
          chat_reqs[#chat_reqs + 1] = req
          if not hold then
            vim.schedule(function()
              if type(answer) == "table" and answer.kind then
                req.on_done(nil, answer)
              else
                req.on_done(table.concat(answer, "\n"), nil)
              end
            end)
          end
          return {
            cancel = function()
              cancelled = cancelled + 1
            end,
          }
        end,
      }
    end
    package.loaded["slop.core.ui.diff"] = {
      list = function()
        return {}
      end,
      show = function(buf, range, lines, opts)
        diff_calls[#diff_calls + 1] = { buf = buf, range = range, lines = lines, opts = opts }
        return {}
      end,
    }
  end)

  local function open(name, lines)
    h.write(root .. "/" .. name, table.concat(lines or SRC, "\n") .. "\n")
    vim.cmd.edit(root .. "/" .. name)
    vim.bo.filetype = "lua"
    return vim.api.nvim_get_current_buf()
  end

  local function wait_diff(n)
    assert.is_true(vim.wait(2000, function()
      return #diff_calls >= (n or 1)
    end, 10))
  end

  local function noted(pat)
    return vim.iter(notes):any(function(n)
      return n.msg:find(pat) ~= nil
    end)
  end

  it("updates an existing doc comment: the diff range covers it", function()
    local buf = open("m.lua")
    vim.api.nvim_win_set_cursor(0, { 5, 2 })
    assert.is_true(require("slop").doc.generate())
    wait_diff()
    local req = chat_reqs[1]
    assert.equal("mock", req.provider.model)
    assert.equal("doc", req.source)
    assert.truthy(req.progress_id)
    assert.is_false(req.stream)
    assert.equal(1024, req.max_tokens)
    assert.equal(30000, req.timeout)
    assert.matches("LuaLS", req.system)
    local msg = req.messages[1].content
    assert.matches("Document the function `M%.add`", msg)
    assert.matches("Existing doc comment", msg)
    assert.matches("%-%-%-Old doc%.", msg)
    local d = diff_calls[1]
    assert.equal(buf, d.buf)
    assert.are.same({ 2, 3 }, d.range)
    assert.are.same({ "---Adds numbers.", "---@param a number" }, d.lines)
    assert.matches("M%.add", d.opts.title)
    assert.is_false(require("slop").doc.is_running(buf))
  end)

  it("inserts above an undocumented function, redacting secrets", function()
    open("m.lua")
    require("slop.core.secrets").register({
      name = "test",
      spans = function(_, ls, first)
        local out = {}
        for i, l in ipairs(ls) do
          local s, e = l:find("sk%-live%-%d+")
          if s then
            out[#out + 1] = { row = first + i - 1, col = s - 1, end_col = e }
          end
        end
        return out
      end,
    })
    vim.api.nvim_win_set_cursor(0, { 9, 4 })
    require("slop").doc.generate("func")
    wait_diff()
    local msg = chat_reqs[1].messages[1].content
    assert.matches("M%.sub", msg)
    assert.falsy(msg:find("sk-live-123", 1, true))
    assert.matches("<redacted>", msg)
    assert.falsy(msg:find("Existing doc comment", 1, true))
    assert.are.same({ 7, 7 }, diff_calls[1].range)
  end)

  it("re-indents to the item", function()
    open("n.lua", { "local function outer()", "  local inner = function()", "  end", "end" })
    answer = { "--- Inner.", "--- More." }
    vim.api.nvim_win_set_cursor(0, { 2, 2 })
    require("slop").doc.generate()
    wait_diff()
    assert.are.same({ "  --- Inner.", "  --- More." }, diff_calls[1].lines)
    assert.are.same({ 1, 1 }, diff_calls[1].range)
  end)

  it("refuses blocked files", function()
    open(".env.lua")
    vim.api.nvim_win_set_cursor(0, { 5, 2 })
    assert.is_false(require("slop").doc.generate())
    vim.wait(50)
    assert.equal(0, #chat_reqs)
    assert.is_true(noted("blocked"))
  end)

  it("a buffer that is not modifiable is refused before anything is sent", function()
    open("m.lua")
    vim.bo.modifiable = false
    vim.api.nvim_win_set_cursor(0, { 5, 2 })
    assert.is_false(require("slop").doc.generate())
    vim.wait(50)
    assert.equal(0, #chat_reqs)
    assert.is_true(noted("not modifiable"))
  end)

  it("non-comment answers are an error, nothing is inserted", function()
    open("m.lua")
    answer = { "function M.add(a, b)", "  return a + b", "end" }
    vim.api.nvim_win_set_cursor(0, { 5, 2 })
    require("slop").doc.generate()
    assert.is_true(vim.wait(2000, function()
      return noted("not a comment")
    end, 10))
    assert.equal(0, #diff_calls)
  end)

  it("AI errors are reported", function()
    open("m.lua")
    answer = { kind = "http", message = "HTTP 401" }
    vim.api.nvim_win_set_cursor(0, { 5, 2 })
    require("slop").doc.generate()
    assert.is_true(vim.wait(2000, function()
      return noted("HTTP 401")
    end, 10))
    assert.equal(0, #diff_calls)
  end)

  it("discards partial text on timeout without putting the answer in the default log", function()
    local buf = open("m.lua")
    hold = true
    assert.is_true(require("slop").doc.generate("func", { pos = { 3, 0 } }))
    local partial = "--- Private partial reply."
    chat_reqs[1].on_done(partial, { kind = "timeout", message = "timed out", partial = partial })
    assert.is_true(noted("timed out"))
    assert.falsy(vim.inspect(require("slop.core.log").entries()):find(partial, 1, true))
    assert.same(SRC, vim.api.nvim_buf_get_lines(buf, 0, -1, false))
    assert.equal(0, #diff_calls)
  end)

  it("nothing at the cursor: a notification, no request", function()
    open("m.lua")
    vim.api.nvim_win_set_cursor(0, { 12, 0 })
    assert.is_false(require("slop").doc.generate("func"))
    assert.equal(0, #chat_reqs)
    assert.is_true(noted("no function at the cursor"))
  end)

  it("cancel: the handle is cancelled, a late answer is ignored", function()
    local buf = open("m.lua")
    hold = true
    vim.api.nvim_win_set_cursor(0, { 5, 2 })
    require("slop").doc.generate()
    local doc = require("slop").doc
    assert.is_true(doc.is_running(buf))
    -- the spinner line is drawn above the doc range
    assert.is_true(vim.wait(1000, function()
      local marks = vim.api.nvim_buf_get_extmarks(buf, -1, 0, -1, { details = true })
      return vim.iter(marks):any(function(m)
        return m[4].virt_lines ~= nil and m[2] == 2
      end)
    end, 10))
    vim.cmd("Slop doc cancel")
    assert.equal(1, cancelled)
    assert.is_false(doc.is_running(buf))
    chat_reqs[1].on_done("---late", nil)
    vim.wait(50)
    assert.equal(0, #diff_calls)
    local marks = vim.api.nvim_buf_get_extmarks(buf, require("slop.core.util").ns("doc"), 0, -1, {})
    assert.equal(0, #marks)
  end)

  it("a new request in the same buffer replaces the running one", function()
    open("m.lua")
    hold = true
    vim.api.nvim_win_set_cursor(0, { 5, 2 })
    require("slop").doc.generate()
    vim.api.nvim_win_set_cursor(0, { 9, 2 })
    require("slop").doc.generate()
    assert.equal(1, cancelled)
    assert.equal(2, #chat_reqs)
  end)

  it("an edited doc range discards the answer", function()
    local spinner = require("slop.core.ui.spinner")
    local progress, finished = spinner.progress, {}
    spinner.progress = function(o)
      local p = progress(o)
      local finish = p.finish
      p.finish = function(self, status, msg)
        finished[#finished + 1] = status
        return finish(self, status, msg)
      end
      return p
    end
    local buf = open("m.lua")
    hold = true
    vim.api.nvim_win_set_cursor(0, { 5, 2 })
    require("slop").doc.generate()
    vim.api.nvim_buf_set_lines(buf, 2, 3, false, { "---Edited meanwhile." })
    chat_reqs[1].on_done("---New.", nil)
    vim.wait(50)
    spinner.progress = progress
    assert.equal(0, #diff_calls)
    assert.is_true(noted("changed while waiting"))
    -- nothing was inserted: the progress message does not report success
    assert.are.same({ "failed" }, finished)
  end)

  it("lines added above while waiting move the target", function()
    local buf = open("m.lua")
    hold = true
    vim.api.nvim_win_set_cursor(0, { 9, 2 })
    require("slop").doc.generate()
    vim.api.nvim_buf_set_lines(buf, 0, 0, false, { "-- new", "-- lines" })
    chat_reqs[1].on_done("---New.", nil)
    wait_diff()
    assert.are.same({ 9, 9 }, diff_calls[1].range)
  end)

  it("a line added right above the item or its doc while waiting is fine", function()
    local buf = open("m.lua")
    hold = true
    -- M.sub (row 7) has no doc: the comment is inserted right above it
    vim.api.nvim_win_set_cursor(0, { 9, 2 })
    require("slop").doc.generate()
    vim.api.nvim_buf_set_lines(buf, 7, 7, false, { "-- added" })
    chat_reqs[1].on_done("---New.", nil)
    wait_diff()
    assert.are.same({ 8, 8 }, diff_calls[1].range)
    -- M.add (row 3) has a doc at row 2: it is replaced
    vim.api.nvim_win_set_cursor(0, { 5, 2 })
    require("slop").doc.generate()
    vim.api.nvim_buf_set_lines(buf, 2, 2, false, { "-- added" })
    chat_reqs[2].on_done("---New.", nil)
    wait_diff(2)
    assert.are.same({ 3, 4 }, diff_calls[2].range)
  end)

  it("never writes the secret placeholder over a redacted value of the existing doc", function()
    require("slop.core.secrets").register({
      name = "test",
      spans = function(_, ls, first)
        local out = {}
        for i, l in ipairs(ls) do
          local s, e = l:find("sk%-live%-%w+")
          if s then
            out[#out + 1] = { row = first + i - 1, col = s - 1, end_col = e }
          end
        end
        return out
      end,
    })
    open("p.lua", { "---Calls the API (test key: sk-live-abc123).", "local function call() end" })
    answer = { "---Calls the API (test key: <redacted>).", "---@return nil" }
    vim.api.nvim_win_set_cursor(0, { 2, 0 })
    require("slop").doc.generate()
    assert.is_true(vim.wait(2000, function()
      return noted("secret placeholder")
    end, 10))
    assert.falsy(chat_reqs[1].messages[1].content:find("sk-live-abc123", 1, true))
    assert.equal(0, #diff_calls)
    assert.is_false(require("slop").doc.is_running())
  end)

  it("documents code embedded in another language with that language's style and comment syntax", function()
    h.write(root .. "/r.md", "# Readme\n\n```lua\nlocal function f(a)\n  return a\nend\n```\n")
    vim.cmd.edit(root .. "/r.md")
    vim.bo.filetype = "markdown"
    vim.api.nvim_win_set_cursor(0, { 5, 2 })
    assert.is_true(require("slop").doc.generate())
    wait_diff()
    assert.matches("LuaLS", chat_reqs[1].system)
    local msg = chat_reqs[1].messages[1].content
    assert.matches("filetype markdown, the item is embedded lua code", msg)
    assert.matches("```lua\nlocal function f%(a%)", msg)
    assert.are.same({ 3, 3 }, diff_calls[1].range)
    assert.are.same({ "---Adds numbers.", "---@param a number" }, diff_calls[1].lines)
  end)

  it("styles and instructions come from the config", function()
    require("slop").setup({ doc = { styles = { lua = "doxygen" }, instructions = "Use British spelling." } })
    open("m.lua")
    vim.api.nvim_win_set_cursor(0, { 5, 2 })
    require("slop").doc.generate()
    wait_diff()
    assert.matches("Doxygen", chat_reqs[1].system)
    assert.matches("British spelling", chat_reqs[1].system)
  end)

  it("commands and keymaps", function()
    open("m.lua")
    vim.api.nvim_win_set_cursor(0, { 5, 2 })
    vim.cmd("Slop doc class")
    assert.equal(0, #chat_reqs) -- no class around M.add
    assert.is_true(noted("no class at the cursor"))
    vim.cmd("Slop doc func")
    wait_diff()
    assert.equal(1, #chat_reqs)
    for name, lhs in pairs({ generate = "<leader>nd", func = "<leader>nf", class = "<leader>nc", type = "<leader>nt" }) do
      assert.matches("slop", vim.fn.maparg(lhs, "n", false, true).desc or "", name)
    end
    local names = require("slop.core.commands").complete("", "Slop doc ", 0)
    for _, sub in ipairs({ "generate", "func", "class", "type", "cancel", "check" }) do
      assert.truthy(vim.tbl_contains(names, sub), sub)
    end
  end)

  it("works end to end with the real inline diff", function()
    package.loaded["slop.core.ui.diff"] = nil
    local buf = open("m.lua")
    vim.api.nvim_win_set_cursor(0, { 9, 2 })
    require("slop").doc.generate()
    assert.is_true(vim.wait(2000, function()
      return vim.api.nvim_buf_get_lines(buf, 7, 8, false)[1] == "---Adds numbers."
    end, 10))
    assert.are.same(
      { "---Adds numbers.", "---@param a number", "function M.sub(a, b)" },
      vim.api.nvim_buf_get_lines(buf, 7, 10, false)
    )
    require("slop.core.ui.diff").list(buf)[1]:reject_all()
    assert.equal("function M.sub(a, b)", vim.api.nvim_buf_get_lines(buf, 7, 8, false)[1])
  end)

  it("the cursor goes to the review, where its keys act (from the body `gR` was Virtual Replace mode)", function()
    package.loaded["slop.core.ui.diff"] = nil
    local buf = open("m.lua")
    for _, key in ipairs({ "gR", "gr" }) do
      vim.api.nvim_win_set_cursor(0, { 10, 2 }) -- `  return a - b`, in the body of M.sub
      require("slop").doc.generate()
      assert.is_true(vim.wait(2000, function()
        return vim.api.nvim_buf_get_lines(buf, 7, 8, false)[1] == "---Adds numbers."
      end, 10))
      assert.are.same({ 8, 0 }, vim.api.nvim_win_get_cursor(0), "on the first line of the comment")
      h.feed(key)
      assert.equal("n", vim.api.nvim_get_mode().mode, key)
      assert.are.same(SRC, vim.api.nvim_buf_get_lines(buf, 0, -1, false), key .. " rejects the comment")
      assert.are.same({}, require("slop.core.ui.diff").list(buf))
      -- the place the cursor came from is one `` away
      vim.cmd("normal! ``")
      assert.equal(10, vim.api.nvim_win_get_cursor(0)[1])
    end
    vim.api.nvim_win_set_cursor(0, { 10, 2 })
    require("slop").doc.generate()
    assert.is_true(vim.wait(2000, function()
      return vim.api.nvim_buf_get_lines(buf, 7, 8, false)[1] == "---Adds numbers."
    end, 10))
    h.feed("ga")
    assert.are.same({}, require("slop.core.ui.diff").list(buf))
    assert.equal("---Adds numbers.", vim.api.nvim_buf_get_lines(buf, 7, 8, false)[1])
  end)

  it("the cursor is only moved when it still is in the item, in Normal mode; else a message says where", function()
    local buf = open("m.lua")
    hold = true
    -- still in the item (a few lines moved within it)
    vim.api.nvim_win_set_cursor(0, { 9, 2 })
    require("slop").doc.generate()
    vim.api.nvim_win_set_cursor(0, { 10, 2 })
    chat_reqs[1].on_done("---New.", nil)
    wait_diff()
    assert.is_true(diff_calls[1].opts.jump)
    assert.is_false(noted("ready for review"))
    -- the cursor left for another function meanwhile
    vim.api.nvim_win_set_cursor(0, { 9, 2 })
    require("slop").doc.generate()
    vim.api.nvim_win_set_cursor(0, { 5, 2 })
    chat_reqs[2].on_done("---New.", nil)
    wait_diff(2)
    assert.falsy(diff_calls[2].opts.jump)
    assert.is_true(noted("doc comment of function `M%.sub` ready for review at line 8"))
    -- Insert mode: typing must not suddenly land in the comment
    notes = {}
    vim.api.nvim_win_set_cursor(0, { 9, 2 })
    require("slop").doc.generate()
    local mode = vim.api.nvim_get_mode
    vim.api.nvim_get_mode = function()
      return { mode = "i", blocking = false }
    end
    local ok, err = pcall(function()
      chat_reqs[3].on_done("---New.", nil)
      wait_diff(3)
      assert.falsy(diff_calls[3].opts.jump)
      assert.is_true(noted("ready for review at line 8"))
    end)
    vim.api.nvim_get_mode = mode
    assert.is_true(ok, err)
    -- another buffer is current: no move, the message names the buffer
    notes = {}
    vim.api.nvim_win_set_cursor(0, { 9, 2 })
    require("slop").doc.generate()
    vim.cmd("enew")
    chat_reqs[4].on_done("---New.", nil)
    wait_diff(4)
    assert.falsy(diff_calls[4].opts.jump)
    assert.is_true(noted("ready for review in .*m%.lua"))
    assert.equal(buf, diff_calls[4].buf)
  end)

  it("an answer equal to the existing doc comment says so", function()
    package.loaded["slop.core.ui.diff"] = nil
    local buf = open("m.lua")
    answer = { "---Old doc." }
    vim.api.nvim_win_set_cursor(0, { 5, 2 })
    require("slop").doc.generate()
    assert.is_true(vim.wait(2000, function()
      return noted("up to date")
    end, 10))
    assert.are.same(SRC, vim.api.nvim_buf_get_lines(buf, 0, -1, false))
    assert.is_false(require("slop").doc.is_running(buf))
  end)

  it("disabling the module while a request runs cancels it (the teardown threw on the job's timer)", function()
    local buf = open("m.lua")
    hold = true
    vim.api.nvim_win_set_cursor(0, { 5, 2 })
    assert.is_true(require("slop").doc.generate())
    local request = require("slop.modules.doc.request")
    assert.is_true(request.is_running(buf))
    require("slop.core.registry").disable("doc")
    assert.is_false(noted("teardown failed"), vim.inspect(notes))
    assert.equal(1, cancelled)
    assert.is_false(request.is_running(buf))
    assert.equal(0, #vim.api.nvim_buf_get_extmarks(buf, require("slop.core.util").ns("doc"), 0, -1, {}))
    chat_reqs[1].on_done("---late", nil)
    vim.wait(50)
    assert.equal(0, #diff_calls)
  end)

  it("the spinner of an item on the first line is shown behind it (a line above line 1 is not drawn)", function()
    local buf = open("first.lua", { "local function first(a)", "  return a", "end", "", "local function second() end" })
    hold = true
    local function spinner()
      local found
      local doc_ns = require("slop.core.util").ns("doc")
      vim.wait(1000, function()
        for _, m in ipairs(vim.api.nvim_buf_get_extmarks(buf, doc_ns, 0, -1, { details = true })) do
          if m[4].virt_lines or m[4].virt_text then
            found = m
            return true
          end
        end
        return false
      end, 10)
      return assert(found, "no spinner")
    end
    vim.api.nvim_win_set_cursor(0, { 2, 2 })
    require("slop").doc.generate()
    local m = spinner()
    assert.equal(0, m[2])
    assert.is_nil(m[4].virt_lines)
    assert.equal("eol", m[4].virt_text_pos)
    assert.matches("writing the doc comment", m[4].virt_text[1][1])
    vim.api.nvim_win_set_cursor(0, { 5, 2 })
    require("slop").doc.generate()
    m = spinner()
    assert.equal(4, m[2])
    assert.truthy(m[4].virt_lines)
  end)
end)

describe("doc health", function()
  local saved
  before_each(function()
    h.reset()
    require("slop").setup({})
    saved = vim.health
  end)
  after_each(function()
    vim.health = saved
    vim.env.MISTRAL_API_KEY = nil
  end)

  local function run()
    local out = {}
    local function rec(kind)
      return function(msg)
        out[#out + 1] = kind .. ": " .. msg
      end
    end
    vim.health = { ok = rec("ok"), warn = rec("warn"), error = rec("error"), info = rec("info"), start = rec("start") }
    require("slop.core.registry").spec("doc").health()
    return table.concat(out, "\n")
  end

  it("reports the same fallback parser as Doc for a React buffer", function()
    vim.opt.rtp:append(vim.fn.expand("~/.local/share/nvim/site"))
    local ok, added = pcall(vim.treesitter.language.add, "tsx")
    if not (ok and added) then
      return pending("no tsx parser installed")
    end
    local buf = vim.api.nvim_create_buf(false, true)
    vim.bo[buf].filetype = "typescriptreact"
    vim.api.nvim_buf_set_lines(buf, 0, -1, false, { "const view = () => <div/>;" })
    vim.api.nvim_set_current_buf(buf)
    assert.equal("tsx", assert(require("slop").doc.find()).lang)
    assert.matches("typescriptreact%): treesitter parser `tsx`", run())
    vim.api.nvim_buf_delete(buf, { force = true })
  end)

  it("reports the key variable name, never its value", function()
    require("slop").setup({
      ai = { providers = { chat = { kind = "chat", service = "mistral", url = "http://127.0.0.1:9", model = "m" } } },
      doc = { provider = "chat" },
    })
    vim.env.MISTRAL_API_KEY = nil
    local text = run()
    assert.matches("warn: provider `chat`: %$MISTRAL_API_KEY is NOT set", text)
    vim.env.MISTRAL_API_KEY = "super-secret-value"
    text = run()
    assert.matches("ok: provider `chat`", text)
    assert.matches("MISTRAL_API_KEY is set", text)
    assert.falsy(text:find("super-secret-value", 1, true))
    assert.matches("generate <leader>nd", text)
  end)

  it("never prints an api_key value that is not an env var name (a key pasted into the config)", function()
    for _, pasted in ipairs({ "sk-live-PASTED0123456789abcdef", "aB3dE5fG7hJ9kL1mN3pQ5rS7tU9vW1xY" }) do
      require("slop").setup({
        ai = {
          providers = {
            p = { kind = "chat", service = "mistral", url = "http://127.0.0.1:9", model = "m", api_key = pasted },
          },
        },
        doc = { provider = "p" },
      })
      local text = run()
      assert.is_nil(text:find(pasted, 1, true), text)
      assert.matches(pasted:find("-", 1, true) and "environment variable NAME" or "named by api_key", text)
    end
  end)

  it("unknown provider is an error", function()
    require("slop").setup({ doc = { provider = "nope" } })
    assert.matches("error: provider `nope` is not configured", run())
  end)
end)
