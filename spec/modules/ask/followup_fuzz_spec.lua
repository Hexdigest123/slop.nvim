local api = vim.api
local fuzz = require("fuzz")
local h = require("helpers")

describe("Ask follow-up properties", function()
  it("restores replaced selections on undo, including after a redo", function()
    local tools = require("slop.modules.ask.tools")
    local buf = api.nvim_get_current_buf()
    local origin = { buf = buf, cursor = { 1, 0 }, linewise = true }
    fuzz.check(832759, 40, function(rand)
      local first, size, added = rand(0, 3), rand(1, 5), rand(1, 5)
      api.nvim_buf_set_lines(buf, 0, -1, false, vim.fn["repeat"]({ "old" }, first + size + rand(0, 3)))
      local original = { first, 0, first + size - 1, 3 }
      tools.track_selection(origin, original)
      vim.cmd("let &undolevels = &undolevels")
      api.nvim_buf_set_lines(buf, first, first + size, false, vim.fn["repeat"]({ "é" }, added))
      if rand(2) == 1 then
        vim.cmd("silent undo")
        vim.cmd("silent redo")
      end
      vim.cmd("let &undolevels = &undolevels")
      api.nvim_buf_set_lines(buf, first, first + rand(added), false, {})
      vim.cmd("silent undo")
      assert.same({ first, 0, first + added - 1, #"é" }, tools.selection_range(origin))
      vim.cmd("silent undo")
      assert.same(original, tools.selection_range(origin))
      tools.untrack_selection(origin)
    end)
  end)

  it("refreshes the last selected line and cursor after trimming and reloading the source", function()
    local root = h.tmpdir("ask")
    vim.cmd.cd(root)
    h.write(root .. "/main.txt", "start\n")
    vim.cmd("edit! main.txt")
    local buf, win = api.nvim_get_current_buf(), api.nvim_get_current_win()
    vim.notify = function() end
    require("slop").setup({ ai = h.mock_api(), complete = false })
    local ask = require("slop").ask
    local req
    require("slop.services.ai.backend").request = function(_, _, opts)
      req = opts
      return { cancel = function() end }
    end
    local function finish()
      assert(req, "expected Ask to start a request")
      req.on_done("Answered")
      assert(vim.wait(1000, req.is_cancelled, 1))
      return req.messages[#req.messages].content
    end
    fuzz.check(96137, 12, function(rand)
      local size, col = rand(17, 32), rand(1, 4)
      local first = rand(1, size - 1)
      local keep = rand(first, size - 1)
      local lines = {}
      for i = 1, size do
        lines[i] = "line " .. i
      end
      api.nvim_set_current_win(win)
      api.nvim_buf_set_lines(buf, 0, -1, false, lines)
      api.nvim_win_set_cursor(win, { first, col })
      h.feed("v" .. (size - first) .. "j")
      ask.ask("Explain")
      finish()
      api.nvim_buf_set_lines(buf, keep, -1, false, {})
      ask.followup("And now?")
      local text = table.concat(lines, "\n", first, keep):sub(col + 1)
      local expected = ("Selection: main.txt:%d:%d\n%s\n\nCursor: main.txt:%d:%d "):format(
        first,
        col + 1,
        text,
        keep,
        col + 1
      )
      local edited = finish()
      assert.truthy(edited:find(expected, 1, true), edited)

      api.nvim_set_current_win(win)
      h.write(root .. "/main.txt", "界\n")
      vim.cmd("silent edit!")
      local previous = req
      ask.followup("After reload?")
      assert.equal(previous, req) -- warn once about the lost selection
      ask.followup("Without selection")
      local prompt = finish()
      assert.falsy(prompt:find("Selection:", 1, true))
      assert.matches("Cursor: main%.txt:1:1 .-\nmain%.txt:1: 界", prompt)
    end)
  end)
end)
