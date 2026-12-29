local fuzz = require("fuzz")
local api = vim.api

describe("shared UI", function()
  it("keeps suggestion widths and UTF-8 boundaries through partial accepts", function()
    local ghost = require("slop.core.ui.ghost")
    local ns = require("slop.core.util").ns("ghost")
    local hidden = api.nvim_create_buf(false, true)
    local chars = { "a", " ", "é", "文", "🦊", "\t", "\t" }
    fuzz.check(4687, 48, function(rand)
      local buf = rand(2) == 1 and hidden or api.nvim_get_current_buf()
      vim.bo[buf].tabstop = rand(2, 8)
      vim.bo[buf].vartabstop = ({ "", "2,3,5", "4", "0" })[rand(4)]
      local prefix = chars[rand(#chars)] .. chars[rand(#chars)]
      local text, boundaries = "", { 0 }
      for _ = 1, rand(1, 16) do
        text = text .. chars[rand(#chars)]
        boundaries[#boundaries + 1] = #text
      end
      api.nvim_buf_set_lines(buf, 0, -1, false, { prefix .. ")" })
      ghost.show(buf, 0, #prefix, text)
      local shown = api.nvim_buf_get_extmarks(buf, ns, 0, -1, { details = true })[1][4].virt_text[1][1]
      api.nvim_buf_call(buf, function()
        assert.equal(vim.fn.strdisplaywidth(prefix .. text), vim.fn.strdisplaywidth(prefix .. shown))
      end)
      local limit, kept = rand(0, #text + 1), 0
      for _, offset in ipairs(boundaries) do
        if offset <= limit then
          kept = offset
        end
      end
      assert.equal(kept > 0, ghost.accept_text(buf, limit))
      assert.equal(prefix .. text:sub(1, kept) .. ")", api.nvim_buf_get_lines(buf, 0, 1, false)[1])
      assert.equal(kept < #text, ghost.accept(buf))
      assert.equal(prefix .. text .. ")", api.nvim_buf_get_lines(buf, 0, 1, false)[1])
    end)
    api.nvim_buf_delete(hidden, { force = true })
  end)

  it("filters and navigates like a fresh query even with pending keystrokes", function()
    local picker = require("slop.core.ui.picker")
    local items = { "café", "a 文", "👋 abc", "文d", "a b", "a  ba", "ab", "ab", "cab", "b", "b a" }
    local keys = { "a", "b", "c", "文", " ", "é", "👋" }
    local hd = assert(picker.pick(items, { backend = "builtin", on_select = function() end }))
    local prompt, move, state = assert(hd["_bufs"]).prompt, assert(hd["_move"]), assert(hd["_state"])
    local query, selected = "", 1
    fuzz.check(9917, 56, function(rand)
      local previous = query
      query = #query > 8 and "" or query .. keys[rand(#keys)]
      if rand(4) == 1 then
        query = vim.fn.strcharpart(previous, 0, math.max(0, vim.fn.strchars(previous) - 1))
      end
      api.nvim_buf_set_lines(prompt, 0, -1, false, { query })
      local delta = rand(-2, 2)
      move(delta)
      local expected = picker.filter(items, query)
      assert.equal(#expected, #state.matches, vim.inspect(query))
      for i, match in ipairs(expected) do
        assert.equal(match.index, state.matches[i].index)
      end
      if previous ~= query then
        selected = 1
      end
      if #expected > 0 then
        selected = (selected - 1 + delta) % #expected + 1
      end
      assert.equal(selected, state.sel)
    end)
    hd.close()
  end)
end)
