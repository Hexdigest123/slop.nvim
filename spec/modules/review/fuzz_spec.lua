local h = require("helpers")
local api = vim.api

it("keeps overlapping review ranges on their surviving lines through edits, undo and cancelled fixes", function()
  local slop = require("slop")
  slop.setup({ ai = h.mock_api() })
  local review = slop.review
  vim.notify = function() end
  require("slop.core.http").request = function()
    return { cancel = function() end }
  end
  vim.cmd.edit(h.tmpdir("review") .. "/ranges.txt")

  require("fuzz").check(48935, 32, function(rand)
    local lines, ranges = {}, {}
    for i = 1, rand(3, 12) do
      lines[i] = ({ "", "a", "b" })[rand(3)]
    end
    api.nvim_buf_set_lines(0, 0, -1, false, lines)
    for i = 1, rand(2, 8) do
      local first = rand(#lines)
      local last = rand(first, #lines)
      local id = review.comment("note " .. i, { lines = { first, last } })
      ranges[i] = { first = first, last = last, id = id }
    end

    local from = rand(#lines)
    local to = rand(from, #lines)
    -- Track original line numbers independently of the text (which can repeat).
    local function check(rows, fixing)
      local expected = {}
      for _, c in ipairs(ranges) do
        local first, last
        for i, row in ipairs(rows) do
          if c.first <= row and row <= c.last then
            first, last = first or i, i
          end
        end
        if first then
          expected[#expected + 1] = { first, last, c.id, fixing == true and c.first <= to and c.last >= from }
        end
      end
      table.sort(expected, function(a, b)
        return a[1] < b[1] or (a[1] == b[1] and a[3] < b[3])
      end)
      assert.same(
        expected,
        vim.tbl_map(function(c)
          return { c.first, c.last, c.id, c.fixing ~= nil }
        end, review.list())
      )
    end

    local original = vim.fn.range(1, #lines)
    check(original)
    review.fix(false, { range = 2, line1 = from, line2 = to })
    check(original, true)

    local lo = rand(#lines)
    local hi = rand(lo, #lines)
    local rows = vim.tbl_filter(function(row)
      return row < lo or row > hi
    end, original)
    vim.cmd("let &undolevels = &undolevels")
    api.nvim_buf_set_lines(0, lo - 1, hi, false, {})
    check(rows, true)
    vim.cmd("let &undolevels = &undolevels")
    local at = rand(2) == 1 and lo or rand(#rows + 1)
    api.nvim_buf_set_lines(0, at - 1, at - 1, false, { "new" })
    table.insert(rows, at, 0)
    check(rows, true)
    slop.edit.cancel("all")
    check(rows)
    vim.cmd("silent undo")
    vim.cmd("silent undo")
    check(original)

    review.delete(true)
  end)
end)
