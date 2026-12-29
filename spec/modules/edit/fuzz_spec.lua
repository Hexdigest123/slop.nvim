local api = vim.api
local h = require("helpers")
local fuzz = require("fuzz")
local replacement = require("slop.modules.edit.replacement")

local function word(rand)
  local chars = { "a", "é", "界", "🪴", "é", "\t", " ", "%" }
  local s = ""
  for _ = 1, rand(0, 6) do
    s = s .. chars[rand(#chars)]
  end
  return s
end

local function rows(rand)
  local lines = {}
  for i = 1, rand(1, 5) do
    lines[i] = word(rand)
  end
  return lines
end

describe("edit properties", function()
  it("preserves characterwise text across tags, fences and ACP diffs", function()
    fuzz.check(13847, 60, function(rand)
      local lines = rows(rand)
      local nl = rand(2) == 1 and "\n" or "\r\n"
      local body = table.concat(lines, nl)
      local fence = "```lua" .. nl .. body .. nl .. "```"
      local tag = "<slop:replacement>" .. nl .. fence .. nl .. "</slop:replacement>"
      local ctx = { old_text = "x\ny", linewise = false, file_before = "first\n", file_after = "\nlast" }
      local function check(source, message, diff)
        local text, kind = replacement.extract(message, ctx, { diff, diff })
        assert.equal(source, kind)
        assert.same(lines, replacement.validate(assert(text), ctx))
      end
      check("tag", "<slop:replacement>old</slop:replacement>\n" .. tag)
      check("fence", "```\n```\nThen:\n" .. fence)
      local old = "x" .. nl .. "y"
      check("diff", fence, { oldText = old, newText = body })
      local function file(text)
        return "first" .. nl .. text .. nl .. "last" .. nl
      end
      check("diff", fence, { oldText = file(old), newText = file(body) })
      ctx.old_text = fence .. nl .. "more text"
      check("tag", tag)
    end)
  end)

  it("tracks blank lines and insertion points across edits immediately above and below", function()
    local ui = require("slop.modules.edit.ui")
    local b = api.nvim_get_current_buf()
    fuzz.check(85631, 60, function(rand)
      local lines, above = rows(rand), rows(rand)
      if rand(2) == 1 then
        lines[#lines] = ""
      end
      api.nvim_buf_set_lines(b, 0, -1, false, vim.list_extend({ "before" }, lines))
      local track = ui.track(b, { 1, 0, #lines, #lines[#lines] }, true)
      local point = ui.track(b, { 1, 0, 1, 0 }, false)
      local first = rand(0, 1)
      api.nvim_buf_set_lines(b, first, 1, true, above)
      local start = first + #above
      local last = start + #lines - 1
      api.nvim_buf_set_lines(b, last + 1, last + 1, true, rows(rand))
      assert.same({ start, 0, last, #lines[#lines] }, ui.range(track))
      assert.same({ start, 0, start, 0 }, ui.range(point))
      api.nvim_buf_set_lines(b, start, last + 1, true, { "rewritten" })
      assert.is_nil(ui.range(track))
      assert.is_nil(ui.range(point))
      ui.untrack(track)
      ui.untrack(point)
    end)
  end)

  it("keeps text typed above and below an empty last line outside the region", function()
    local ui = require("slop.modules.edit.ui")
    local b = api.nvim_get_current_buf()
    for _, linewise in ipairs({ true, false }) do
      api.nvim_buf_set_lines(b, 0, -1, true, { "αβ", "", "after" })
      local range = linewise and { 1, 0, 1, 0 } or { 0, #"α", 1, 0 }
      local track = ui.track(b, range, linewise)
      api.nvim_buf_set_lines(b, range[1], range[1], true, { "above" })
      local moved = { range[1] + 1, range[2], 2, 0 }
      api.nvim_buf_set_text(b, 2, 0, 2, 0, { "", "" })
      assert.same(moved, ui.range(track))
      api.nvim_buf_set_text(b, 3, 0, 3, 0, { "typed" })
      assert.same(moved, ui.range(track))
      ui.untrack(track)
    end
  end)

  it("finds a selection within a redone paste and excludes lines opened around it", function()
    local ui = require("slop.modules.edit.ui")
    local b = api.nvim_get_current_buf()
    fuzz.check(80803, 40, function(rand)
      local pasted = rows(rand)
      local first = rand(#pasted)
      local last = rand(first, #pasted)
      if rand(2) == 1 then
        pasted[last] = ""
      end
      api.nvim_buf_set_lines(b, 0, -1, true, { "before", "after" })
      vim.cmd("let &undolevels = &undolevels")
      api.nvim_buf_set_lines(b, 1, 1, true, pasted)
      local range = { first, 0, last, #pasted[last] }
      local at = { first, #pasted[first], first, #pasted[first] }
      local region, point = ui.track(b, range, true), ui.track(b, at, false)
      vim.cmd("silent undo")
      assert.is_nil(ui.range(region))
      assert.is_nil(ui.range(point))
      vim.cmd("silent redo")
      assert.same(range, ui.range(region))
      assert.same(at, ui.range(point))
      ui.untrack(point)

      h.feed((last + 1) .. "GA<CR>below<Esc>")
      vim.cmd("silent undo")
      assert.same(range, ui.range(region))
      vim.cmd("silent redo")
      assert.same(range, ui.range(region))
      if rand(2) == 1 then
        h.feed((first + 1) .. "GOabove<Esc>")
      else
        api.nvim_buf_set_lines(b, first - 1, first, true, { "header", "above" })
      end
      assert.same({ first + 1, 0, last + 1, range[4] }, ui.range(region))
      vim.cmd("silent undo")
      vim.cmd("silent redo")
      api.nvim_buf_set_lines(b, first + 1, last + 2, true, {})
      assert.is_nil(ui.range(region))
      ui.untrack(region)
    end)
  end)

  it("previews, refines and resolves just the selected bytes of a moved Unicode range", function()
    vim.cmd.cd(h.tmpdir("edit-fuzz"))
    require("slop").setup({ ai = h.mock_api(), edit = { rules_files = {}, keymaps = { diff = false } } })
    local edit = require("slop").edit
    local requests = require("slop.modules.edit.request")
    local call
    require("slop.services.ai").chat = function(req)
      call = req
      return { cancel = function() end }
    end
    local b = api.nvim_get_current_buf()
    fuzz.check(7259, 20, function(rand)
      local prefix, suffix, selected = word(rand), word(rand), rows(rand)
      local original = table.concat(selected, "\n")
      local function buffer(text)
        return vim.split(prefix .. text .. suffix, "\n", { plain = true })
      end
      local lines = buffer(original)
      api.nvim_buf_set_lines(b, 0, -1, false, lines)
      local range = { 0, #prefix, #lines - 1, #lines[#lines] - #suffix }
      local id = edit.start({ range = range, linewise = false, instruction = "revise" })
      local req = requests.active[id]
      assert.equal(original, call.messages[1].content:match("<region>\n(.-)\n</region>"))
      api.nvim_buf_set_lines(b, 0, 0, true, { "above" })
      prefix = "above\n" .. prefix
      local function preview(text)
        call.on_done("<slop:replacement>\n" .. text .. "\n</slop:replacement>")
        assert.same(buffer(text), api.nvim_buf_get_lines(b, 0, -1, true))
        assert.is_false(req.diff.opts.conflict)
        assert.equal(req.diff.id, edit.reviews()[1].id)
        assert.is_true(edit.jump_review(req.diff.id))
      end
      local text = "①" .. table.concat(rows(rand), "\n")
      preview(text)
      if rand(2) == 1 then
        assert.is_true(req:refine("again"))
        assert.same(buffer(original), api.nvim_buf_get_lines(b, 0, -1, true))
        text = "②" .. table.concat(rows(rand), "\n")
        preview(text)
      end
      if rand(2) == 1 then
        assert.is_true(req.diff:reject_all())
        text = original
      else
        req.diff:accept_all()
      end
      assert.same(buffer(text), api.nvim_buf_get_lines(b, 0, -1, true))
      assert.same({}, edit.requests())
      assert.same({}, edit.reviews())
      assert.equal(0, vim.bo[b].busy)
    end)
  end)

  it("resolves overlapping requests across takeover, cancellation and reload", function()
    local dir = h.tmpdir("edit-overlap")
    vim.cmd.cd(dir)
    h.write(dir .. "/source.txt", "from disk\n")
    vim.cmd("silent edit! source.txt")
    require("slop").setup({ ai = h.mock_api(), edit = { rules_files = {}, keymaps = { diff = false } } })
    local b, edit = api.nvim_get_current_buf(), require("slop").edit
    local active = require("slop.modules.edit.request").active
    local calls
    require("slop.services.ai").chat = function(req)
      calls[#calls + 1] = req
      return { cancel = function() end }
    end
    fuzz.check(34561, 16, function(rand)
      calls = {}
      local n = rand(2, 6)
      local row = rand(n)
      local original = { "before" }
      for i = 1, n do
        original[i + 1] = "line " .. i
      end
      if rand(2) == 1 then
        original[n + 1] = ""
      end
      original[n + 2] = "after"
      api.nvim_buf_set_lines(b, 0, -1, true, original)
      local outer = edit.start({ lines = { 1, n }, instruction = "rewrite block" })
      local inner = edit.start({ lines = { row, row }, instruction = "expand line" })
      calls[2].on_done("<slop:replacement>one\ntwo</slop:replacement>")
      local preview = vim.deepcopy(original)
      preview[row + 1] = "one"
      table.insert(preview, row + 2, "two")
      assert.same(preview, api.nvim_buf_get_lines(b, 0, -1, true))
      assert.equal(1, vim.bo[b].busy)
      local action = ({ "takeover", "reject", "cancel", "reload" })[rand(4)]
      if action == "reload" then
        vim.cmd("silent edit!")
        assert.is_nil(active[outer]:region())
      elseif action == "reject" then
        assert.is_true(active[inner].diff:reject_all())
        preview = original
      end
      if action == "cancel" or action == "reload" then
        assert.is_true(edit.cancel("all"))
      end
      calls[1].on_done("<slop:replacement>block</slop:replacement>")
      if action == "takeover" or action == "reject" then
        assert.is_nil(active[inner])
        assert.equal(action == "takeover", active[outer].diff.opts.conflict)
        assert.same({ "before", "block", "after" }, api.nvim_buf_get_lines(b, 0, -1, true))
        assert.is_true(active[outer].diff:reject_all())
      elseif action == "cancel" then
        assert.is_true(active[inner].diff:reject_all())
        preview = original
      else
        assert.truthy(vim.wait(1000, function()
          return active[inner] == nil
        end, 1))
        preview = { "from disk" }
      end
      assert.same(preview, api.nvim_buf_get_lines(b, 0, -1, true))
      assert.same({}, edit.requests())
      assert.same({}, edit.reviews())
      assert.equal(0, vim.bo[b].busy)
    end)
  end)
end)
