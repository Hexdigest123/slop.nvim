local api = vim.api
local fuzz = require("fuzz")

describe("inline diff", function()
  it("applies exactly the chosen hunks in any decision order", function()
    local diff = require("slop.core.ui.diff")
    local words = { "a", "b", "c", "", "    ", "α", "🌳", "\tend" }
    fuzz.check(26033, 50, function(rand)
      local function lines(n)
        local out = {}
        for i = 1, n do
          out[i] = words[rand(#words)]
        end
        return out
      end
      local old, new = lines(rand(2, 15)), lines(rand(0, 12))
      local start = rand(0, #old)
      local stop = rand(start, #old)
      local buf = api.nvim_create_buf(false, true)
      api.nvim_buf_set_lines(buf, 0, -1, false, old)
      local handle = diff.show(buf, { start, stop }, new, { keymaps = false })
      local function check(expected)
        assert.same(#expected == 0 and { "" } or expected, api.nvim_buf_get_lines(buf, 0, -1, false))
      end
      local preview = vim.list_slice(old, 1, start)
      vim.list_extend(preview, new)
      vim.list_extend(preview, old, stop + 1)
      check(preview)

      -- Construct the expected document in original row order, independently of extmark tracking.
      local expected, pending, row = {}, {}, 1
      for i, h in ipairs(handle:hunks()) do
        vim.list_extend(expected, old, row, start + h.old_start)
        local accept = rand(2) == 1
        vim.list_extend(expected, accept and h.new_lines or h.old_lines)
        row = start + h.old_start + h.old_count + 1
        pending[i] = { index = i, accept = accept }
      end
      vim.list_extend(expected, old, row)
      while #pending > 0 do
        local choice = table.remove(pending, rand(#pending))
        if choice.accept then
          assert.is_true(handle:accept(choice.index))
        else
          assert.is_true(handle:reject(choice.index))
        end
      end
      check(expected)
      assert.is_false(handle:is_active())
      assert.same({}, diff.list(buf))
      api.nvim_buf_delete(buf, { force = true })
    end)
  end)
end)
