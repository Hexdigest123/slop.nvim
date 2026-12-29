local fuzz = require("fuzz")
local actions = require("slop.modules.term.actions")
local api, fn = vim.api, vim.fn

describe("term selection", function()
  local send = actions.send
  local selection, virtualedit, tabstop = vim.o.selection, vim.o.virtualedit, vim.bo.tabstop
  local sent

  before_each(function()
    sent = nil
    actions.send = function(lines)
      assert.equal("n", fn.mode())
      sent = lines
      return true
    end
  end)

  after_each(function()
    vim.cmd("silent! normal! \27")
    actions.send = send
    vim.o.selection, vim.o.virtualedit, vim.bo.tabstop = selection, virtualedit, tabstop
  end)

  it("uses the left corner's offset for a reversed one-line $ block", function()
    vim.o.virtualedit = "block"
    api.nvim_buf_set_lines(0, 0, -1, false, { "x" })
    vim.cmd("normal! gg0\0225lo$")
    assert.is_true(actions.send_selection())
    assert.same({ " " }, sent)
    assert.same(sent, actions.selection())
  end)

  it("preserves linewise promotion at an empty line with selection=old", function()
    vim.o.selection, vim.o.virtualedit = "old", ""
    api.nvim_buf_set_lines(0, 0, -1, false, { "  hello", "", "after" })
    vim.cmd("normal! gg^vj0")
    local active = actions.selection()
    vim.cmd("silent normal! y")
    assert.same(fn.getreg("0", 1, 1), active)
    assert.same(active, actions.selection())
  end)

  it("does not send a partial selection after marks disappear or become invalid", function()
    for _, mode in ipairs({ "v", "V", "\22" }) do
      for _, marks in ipairs({ "< >", "<", ">" }) do
        api.nvim_buf_set_lines(0, 0, -1, false, { "one", "two" })
        vim.cmd("normal! gg0" .. mode .. "j\27")
        vim.cmd("delmarks " .. marks)
        assert.is_false(actions.send_selection())
      end
      vim.cmd("normal! gg0" .. mode .. "j\27")
      fn.setpos("'>", { 0, 3, 1, 0 })
      assert.is_false(actions.send_selection())
    end
    for _, text in ipairs({ "a", "ééé" }) do
      api.nvim_buf_set_lines(0, 0, -1, false, { "abcdef" })
      vim.cmd("normal! gg0lv2l\27")
      -- The marks are now beyond EOL or inside a UTF-8 character.
      api.nvim_buf_set_lines(0, 0, 1, false, { text })
      assert.is_false(actions.send_selection())
    end
    assert.is_nil(sent)
    vim.cmd("normal! gg$V\27")
    api.nvim_buf_set_lines(0, 0, 1, false, { "x" })
    assert.same({ "x" }, actions.selection(), "a linewise selection only needs valid rows")
  end)

  it("matches native yanks in either direction and preserves the cursor when resending", function()
    local chars = { "a", " ", "\t", "中", "が", "é" }
    fuzz.check(97231, 120, function(rand)
      local mode = ({ "v", "V", "\22" })[rand(3)]
      vim.o.selection = ({ "inclusive", "exclusive", "old" })[rand(3)]
      vim.o.virtualedit = mode == "\22" and ({ "", "block", "all", "onemore" })[rand(4)] or ""
      vim.bo.tabstop = rand(2, 8)
      local lines = {}
      for row = 1, rand(2, 7) do
        local line = {}
        for i = 1, rand(mode == "v" and 1 or 0, 10) do
          line[i] = chars[rand(#chars)]
        end
        lines[row] = table.concat(line)
      end
      api.nvim_buf_set_lines(0, 0, -1, false, lines)
      local function move()
        local row = rand(#lines)
        local col = rand(math.max(1, fn.strchars(lines[row], 1))) - 1
        api.nvim_win_set_cursor(0, { row, fn.byteidx(lines[row], col) })
      end
      move()
      vim.cmd("normal! " .. mode)
      move()
      if mode == "\22" then
        -- Move inside tabs or beyond EOL, sometimes exchanging corners before `$`.
        vim.cmd("silent normal! " .. rand(1, 8) .. (rand(2) == 1 and "|" or "|o$"))
      end
      local anchor, cursor = fn.getpos("v"), fn.getpos(".")
      local active = actions.selection()
      assert.equal(mode, fn.mode())
      assert.same(anchor, fn.getpos("v"))
      assert.same(cursor, fn.getpos("."))
      vim.cmd("silent normal! y")
      local yank = fn.getreg("0", 1, 1)
      -- A characterwise yank ending at an exclusive column 1 includes a final
      -- line break. getregion() omits it and core strips trailing empty lines.
      local expected = mode == "v" and yank[#yank] == "" and vim.list_slice(yank, 1, #yank - 1) or yank
      assert.same(expected, active)
      move()
      vim.cmd("silent normal! " .. (rand(2) == 1 and "$" or "13|"))
      local view = fn.winsaveview()
      sent = nil
      assert.is_true(actions.send_selection())
      assert.same(expected, sent)
      assert.same(view, fn.winsaveview())
      assert.same(yank, fn.getreg("0", 1, 1))
    end)
  end)
end)
