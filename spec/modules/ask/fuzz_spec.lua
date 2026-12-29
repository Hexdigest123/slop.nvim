local api = vim.api
local fuzz = require("fuzz")
local h = require("helpers")

describe("Ask properties", function()
  it("maps a selection back through several insertions, deletions and replacements", function()
    local changes = require("slop.modules.ask.changes")
    fuzz.check(7249, 100, function(rand)
      -- Unique unchanged lines separate edits. Each replacement inherits the whole old run.
      local old, new, spans = {}, {}, {}
      local count = rand(2, 8)
      for i = 1, count do
        local from = #old + 1
        for _ = 1, rand(0, 4) do
          old[#old + 1] = "old" .. #old
        end
        for _ = 1, rand(0, 4) do
          new[#new + 1] = "new" .. #new
          if from <= #old then
            spans[#new] = { from, #old }
          end
        end
        if i < count then
          old[#old + 1], new[#new + 1] = "same" .. i, "same" .. i
          spans[#new] = { #old, #old }
        end
      end
      local first = rand(#new)
      local last, from, to = rand(first, #new)
      for i = first, last do
        if spans[i] then
          from, to = from or spans[i][1], spans[i][2]
        end
      end
      local hunks = vim.text.diff(table.concat(old, "\n") .. "\n", table.concat(new, "\n") .. "\n", {
        result_type = "indices",
        algorithm = "histogram",
      })
      ---@cast hunks integer[][]
      assert.same({ from, to }, { changes.old_range(hunks, first, last) })
    end)
  end)

  it("tracks replaced lines, notices deletion and recovers the original selection on undo", function()
    local tools = require("slop.modules.ask.tools")
    local buf = api.nvim_get_current_buf()
    local origin = { buf = buf, cursor = { 1, 0 }, linewise = true }
    fuzz.check(412379, 40, function(rand)
      local size = rand(10)
      local first = rand(size)
      local last = rand(first, size)
      local range = { first - 1, 0, last - 1, #"é" }
      api.nvim_buf_set_lines(buf, 0, -1, false, vim.fn["repeat"]({ "é" }, size))
      tools.track_selection(origin, range)
      local start = rand(first, last)
      local stop, added = rand(start, last), rand(4)
      vim.cmd("let &undolevels = &undolevels")
      api.nvim_buf_set_lines(buf, start - 1, stop, false, vim.fn["repeat"]({ "xyz" }, added))
      local finish = last + added - (stop - start + 1)
      local replaced = { first - 1, 0, finish - 1, stop == last and 3 or 2 }
      assert.same(replaced, tools.selection_range(origin))
      if start > first then
        vim.cmd("let &undolevels = &undolevels")
        vim.cmd(("silent %d,%ddelete _"):format(first, start - 1))
        vim.cmd("silent undo")
        assert.same(replaced, tools.selection_range(origin))
      end
      vim.cmd("let &undolevels = &undolevels")
      vim.cmd(("silent %d,%ddelete _"):format(first, finish))
      assert.is_nil(tools.selection_range(origin))
      vim.cmd("silent undo")
      if start > first or stop < last then -- part of the original mark survived the replacement
        assert.same(replaced, tools.selection_range(origin))
      end
      vim.cmd("silent undo")
      assert.same(range, tools.selection_range(origin))
      tools.untrack_selection(origin)
    end)
  end)

  it("replays completed turns and exports distinct locations across interrupted streams", function()
    local root = h.tmpdir("ask")
    vim.cmd.cd(root)
    h.write(root .. "/a file.txt", ("line\n"):rep(6))
    vim.cmd.edit({ args = { root .. "/a file.txt" }, bang = true })
    vim.notify = function() end
    require("slop").setup({ ai = h.mock_api(), complete = false })
    local ask, history = require("slop").ask, {}
    local captured
    require("slop.services.ai.backend").request = function(_, _, opts)
      captured = opts
      return { cancel = function() end }
    end
    fuzz.check(51293, 20, function(rand, i)
      local question = "Question " .. i
      captured = nil
      ask.ask(question)
      local req = assert(captured, "expected Ask to start a new request")
      assert.equal(2 * #history + 1, #req.messages)
      for j, turn in ipairs(history) do
        assert.same({ role = "user", content = "Question: " .. turn.question }, req.messages[2 * j - 1])
        assert.same({ role = "assistant", content = turn.answer }, req.messages[2 * j])
      end
      local row = rand(6)
      local answer = ("Answer %d: `a file.txt#L%d` and `./a file.txt:%d:1`."):format(i, row, row)
      local chunk = answer:sub(1, rand(#answer))
      req.on_chunk(chunk, chunk)
      local outcome = rand(4)
      if outcome == 1 then
        assert.is_true(ask.cancel())
        req.on_done(answer) -- a late reply
      elseif outcome == 2 then
        req.on_done(nil, "interrupted")
      else
        req.on_done(answer)
        history[#history + 1] = { question = question, answer = answer }
      end
      assert(vim.wait(1000, req.is_cancelled, 1))
      if #history > 0 then
        local rows = {}
        for _, turn in ipairs(history) do
          local line = tonumber(turn.answer:match("#L(%d+)"))
          if not vim.tbl_contains(rows, line) then
            rows[#rows + 1] = line
          end
        end
        ask.quickfix()
        assert.same(
          rows,
          vim.tbl_map(function(item)
            return item.lnum
          end, vim.fn.getqflist())
        )
        vim.cmd.cclose()
      end
      if #history > 4 then
        table.remove(history, 1)
      end
      assert.same(history, require("slop.modules.ask.view").origin().history)
    end)
  end)
end)
