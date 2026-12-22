local h = require("helpers")

local api = vim.api

local function break_undo(buf)
  api.nvim_buf_call(buf or 0, function()
    vim.cmd("let &g:undolevels = &g:undolevels")
  end)
end

local function new_buf(lines)
  local buf = api.nvim_create_buf(true, false)
  api.nvim_buf_set_lines(buf, 0, -1, false, lines)
  vim.bo[buf].modified = false
  break_undo(buf)
  return buf
end

local function lines(buf)
  return api.nvim_buf_get_lines(buf, 0, -1, false)
end

local function decor(buf)
  return api.nvim_buf_get_extmarks(buf, require("slop.core.util").ns("diff"), 0, -1, { details = true })
end

local function virt_texts(buf)
  local out = {}
  for _, m in ipairs(decor(buf)) do
    for _, vl in ipairs(m[4].virt_lines or {}) do
      out[#out + 1] = vim.trim(vl[1][1])
    end
  end
  return out
end

describe("core.ui.diff", function()
  local diff
  before_each(function()
    h.reset()
    diff = require("slop.core.ui.diff")
  end)

  describe("compute", function()
    it("finds changed, deleted and inserted hunks", function()
      local hunks = diff.compute({ "a", "b", "c", "d" }, { "a", "B", "c", "d", "e" })
      assert.equal(2, #hunks)
      assert.same({ "b" }, hunks[1].old_lines)
      assert.same({ "B" }, hunks[1].new_lines)
      assert.equal(1, hunks[1].old_start)
      assert.equal(1, hunks[1].old_count)
      assert.equal(4, hunks[2].old_start)
      assert.equal(0, hunks[2].old_count)
      assert.same({ "e" }, hunks[2].new_lines)
      assert.equal("pending", hunks[1].state)
    end)

    it("handles empty sides and identical input", function()
      assert.same({}, diff.compute({ "x" }, { "x" }))
      local ins = diff.compute({}, { "x", "y" })
      assert.equal(1, #ins)
      assert.equal(0, ins[1].old_start)
      local del = diff.compute({ "x", "y" }, {})
      assert.equal(1, #del)
      assert.same({ "x", "y" }, del[1].old_lines)
      assert.same({}, del[1].new_lines)
    end)
  end)

  describe("show", function()
    it("keeps a pending review rejectable when applying an overlapping preview fails", function()
      local buf = new_buf({ "original" })
      local done
      local first = diff.show(buf, { 0, 1 }, { "first" }, {
        on_done = function(result)
          done = result
        end,
      })
      vim.bo[buf].modifiable = false
      assert.has_error(function()
        diff.show(buf, { 0, 1 }, { "second" })
      end, "modifiable")
      assert.is_nil(done)
      assert.is_true(first:is_active())
      assert.same({ "original" }, virt_texts(buf))
      vim.bo[buf].modifiable = true
      assert.is_true(first:reject_all())
      assert.same({ "original" }, lines(buf))
      assert.equal("rejected", done)
    end)

    it("applies the new text, draws removed lines as virt_lines and accepts in one undo block", function()
      local buf = new_buf({ "one", "two", "three", "four", "five" })
      api.nvim_set_current_buf(buf)
      local done
      local hd = diff.show(buf, { 1, 4 }, { "TWO", "three", "FOUR", "extra" }, {
        on_done = function(r)
          done = r
        end,
      })
      assert.same({ "one", "TWO", "three", "FOUR", "extra", "five" }, lines(buf))
      assert.equal(2, #hd:hunks())
      assert.same({ "two", "four" }, virt_texts(buf))
      local hl = 0
      for _, m in ipairs(decor(buf)) do
        if m[4].line_hl_group == "SlopDiffAdd" then
          hl = hl + 1
        end
      end
      assert.equal(2, hl)
      assert.same({ 1, 5 }, hd:range())
      break_undo()
      hd:accept_all()
      assert.equal("accepted", done)
      assert.is_false(hd:is_active())
      assert.same({}, decor(buf))
      assert.same({}, diff.list(buf))
      vim.cmd("silent undo")
      assert.same({ "one", "two", "three", "four", "five" }, lines(buf))
    end)

    it("rejecting a hunk restores it; the review stays one undo block", function()
      local buf = new_buf({ "a", "b", "c", "d", "e" })
      api.nvim_set_current_buf(buf)
      local done
      local hd = diff.show(buf, { 0, 5 }, { "a", "B", "c", "D", "e" }, {
        on_done = function(r)
          done = r
        end,
      })
      assert.same({ "a", "B", "c", "D", "e" }, lines(buf))
      break_undo()
      assert.is_true(hd:reject(1))
      assert.same({ "a", "b", "c", "D", "e" }, lines(buf))
      assert.is_nil(done)
      break_undo()
      assert.is_true(hd:accept(2))
      assert.equal("partial", done)
      vim.cmd("silent undo")
      assert.same({ "a", "b", "c", "d", "e" }, lines(buf))
    end)

    it("reject_all undoes cleanly and leaves the buffer unmodified", function()
      local buf = new_buf({ "x", "y", "z" })
      api.nvim_set_current_buf(buf)
      local done
      local hd = diff.show(buf, { 0, 3 }, { "x", "Y", "z", "w" }, {
        on_done = function(r)
          done = r
        end,
      })
      assert.is_true(vim.bo[buf].modified)
      hd:reject_all()
      assert.equal("rejected", done)
      assert.same({ "x", "y", "z" }, lines(buf))
      assert.is_false(vim.bo[buf].modified)
    end)

    it("reject_all after a user edit elsewhere reverts only the hunks", function()
      local buf = new_buf({ "x", "y", "z", "tail" })
      api.nvim_set_current_buf(buf)
      local hd = diff.show(buf, { 0, 3 }, { "x", "Y", "z" })
      break_undo()
      api.nvim_buf_set_lines(buf, 3, 4, false, { "TAIL" })
      break_undo()
      hd:reject_all()
      assert.same({ "x", "y", "z", "TAIL" }, lines(buf))
    end)

    it("hunks track edits above the preview", function()
      local buf = new_buf({ "a", "b", "c" })
      api.nvim_set_current_buf(buf)
      local hd = diff.show(buf, { 1, 2 }, { "B1", "B2" })
      api.nvim_buf_set_lines(buf, 0, 0, false, { "new top" })
      assert.same({ 2, 4 }, hd:range())
      assert.truthy(hd:hunk_at(2))
      hd:reject()
      assert.same({ "new top", "a", "b", "c" }, lines(buf))
    end)

    it("supports pure insertions, deletions at EOF and an empty buffer", function()
      local buf = new_buf({ "a", "b" })
      local hd = diff.show(buf, { 1, 1 }, { "inserted" })
      assert.same({ "a", "inserted", "b" }, lines(buf))
      hd:reject_all()
      assert.same({ "a", "b" }, lines(buf))

      local hd2 = diff.show(buf, { 1, 2 }, {}, { hints = false })
      assert.same({ "a" }, lines(buf))
      assert.same({ "b" }, virt_texts(buf))
      hd2:reject(1)
      assert.same({ "a", "b" }, lines(buf))

      local empty = new_buf({ "" })
      local hd3 = diff.show(empty, { 0, 0 }, { "GET https://x", "" })
      assert.same({ "GET https://x", "" }, lines(empty))
      hd3:reject_all()
      assert.same({ "" }, lines(empty))
    end)

    it("works on a buffer that is not current (rest)", function()
      local cur = api.nvim_get_current_buf()
      local other = new_buf({ "### req", "GET http://a" })
      local hd = diff.show(other, { 1, 2 }, { "GET http://b" })
      assert.equal(cur, api.nvim_get_current_buf())
      assert.same({ "### req", "GET http://b" }, lines(other))
      assert.is_true(hd:accept(1))
      assert.same({ "### req", "GET http://b" }, lines(other))
    end)

    it("reports unchanged without touching the buffer", function()
      local buf = new_buf({ "same" })
      local done
      local hd = diff.show(buf, { 0, 1 }, { "same" }, {
        on_done = function(r)
          done = r
        end,
      })
      assert.is_false(hd:is_active())
      vim.wait(200, function()
        return done ~= nil
      end)
      assert.equal("unchanged", done)
      assert.is_false(vim.bo[buf].modified)
    end)

    it("closes as rejected when the user undoes the preview", function()
      local buf = new_buf({ "a", "b" })
      api.nvim_set_current_buf(buf)
      local done
      diff.show(buf, { 0, 2 }, { "A", "b" }, {
        on_done = function(r)
          done = r
        end,
      })
      break_undo()
      vim.cmd("silent undo")
      vim.api.nvim_exec_autocmds("TextChanged", { buffer = buf })
      assert.equal("rejected", done)
      assert.same({ "a", "b" }, lines(buf))
      assert.same({}, diff.list(buf))
    end)

    it("several handles in one buffer are independent", function()
      local buf = new_buf({ "1", "2", "3", "4", "5", "6" })
      local h1 = diff.show(buf, { 0, 2 }, { "one", "two" })
      local h2 = diff.show(buf, { 4, 6 }, { "five" })
      assert.same({ "one", "two", "3", "4", "five" }, lines(buf))
      assert.equal(2, #diff.list(buf))
      h1:reject_all()
      assert.same({ "1", "2", "3", "4", "five" }, lines(buf))
      assert.is_true(h2:is_active())
      h2:accept_all()
      assert.same({}, diff.list(buf))
    end)

    it("restores adjacent reviews in either application and rejection order, including EOF", function()
      for _, tail in ipairs({ true, false }) do
        for _, change in ipairs({ {}, { "X" }, { "X", "Y" } }) do
          for _, reverse in ipairs({ true, false }) do
            for _, reject_last in ipairs({ true, false }) do
              local input = { "top", "A", "B", tail and "tail" or nil }
              local buf = new_buf(input)
              local a, b
              if reverse then
                b = diff.show(buf, { 2, 3 }, {})
                a = diff.show(buf, { 1, 2 }, change)
              else
                a = diff.show(buf, { 1, 2 }, change)
                b = diff.show(buf, { 1 + #change, 2 + #change }, {})
              end
              if reject_last then
                a, b = b, a
              end
              assert.is_true(a:reject_all())
              assert.is_true(b:reject_all())
              assert.same(input, lines(buf), vim.inspect({ tail, change, reverse, reject_last }))
              api.nvim_buf_delete(buf, { force = true })
            end
          end
        end
      end
    end)

    it("returns an adjacent deletion to its original position after undoing an EOF review", function()
      local buf = new_buf({ "a", "b", "c" })
      api.nvim_set_current_buf(buf)
      local first = diff.show(buf, { 1, 2 }, {})
      local second = diff.show(buf, { 1, 2 }, {})
      assert.same({ "a" }, lines(buf))
      vim.cmd("silent undo")
      api.nvim_exec_autocmds("TextChanged", { buffer = buf })
      assert.is_false(second:is_active())
      assert.same({ "a", "c" }, lines(buf))
      assert.same({ 1, 1 }, first:range())
      assert.is_true(first:reject_all())
      assert.same({ "a", "b", "c" }, lines(buf))
    end)

    it("lists pending reviews without text and warns on write only while pending", function()
      local buf = new_buf({ "original" })
      local path = h.tmpdir("pending") .. "/saved.txt"
      api.nvim_buf_set_name(buf, path)
      local hd = diff.show(buf, { 0, 1 }, { "proposed" })
      local item
      for _, entry in ipairs(diff.pending()) do
        if entry.buf == buf then
          item = entry
        end
      end
      assert.equal(hd, item.handle)
      assert.same({ 0, 1 }, item.range)
      assert.equal(1, item.count)
      local function save()
        api.nvim_buf_call(buf, function()
          vim.cmd("silent write")
        end)
      end
      save()
      local function warnings()
        return vim.tbl_filter(function(entry)
          return entry.msg:find("unreviewed changes", 1, true) ~= nil
        end, require("slop.core.log").entries())
      end
      assert.equal(1, #warnings())
      assert.is_true(hd:reject_all())
      assert.same({ "original" }, lines(buf))
      assert.same({ "proposed" }, vim.fn.readfile(path))
      save()
      assert.equal(1, #warnings())
      assert.same({ "original" }, vim.fn.readfile(path))
      assert.same({}, diff.list(buf))
    end)

    it("reject_all after a user edit and a separate reject restores every hunk", function()
      local buf = new_buf({ "a", "b", "c", "d", "e", "tail" })
      api.nvim_set_current_buf(buf)
      local done
      local hd = diff.show(buf, { 0, 5 }, { "A", "b", "c", "D", "e" }, {
        on_done = function(r)
          done = r
        end,
      })
      break_undo()
      api.nvim_buf_set_lines(buf, 5, 6, false, { "TAIL" }) -- the user edits while reviewing
      break_undo()
      assert.is_true(hd:reject(1)) -- cannot be undojoined any more: its own undo block
      hd:reject_all()
      assert.same({ "a", "b", "c", "d", "e", "TAIL" }, lines(buf))
      assert.equal("rejected", done)
    end)

    it("undoing a reject that had its own undo block brings the hunk back; redo rejects it again", function()
      local buf = new_buf({ "a", "b", "c", "d", "e", "tail" })
      api.nvim_set_current_buf(buf)
      local done
      local hd = diff.show(buf, { 0, 5 }, { "A1", "A2", "A3", "c", "D", "e" }, {
        on_done = function(r)
          done = r
        end,
      })
      local function changed()
        api.nvim_exec_autocmds("TextChanged", { buffer = buf })
      end
      break_undo()
      api.nvim_buf_set_lines(buf, 6, 7, false, { "TAIL" }) -- the user edits while reviewing
      break_undo()
      assert.is_true(hd:reject(1)) -- cannot be undojoined any more: its own undo block
      assert.same({ "a", "b", "c", "D", "e", "TAIL" }, lines(buf))
      break_undo()
      vim.cmd("silent undo") -- the user takes the reject back
      changed()
      assert.same({ "A1", "A2", "A3", "c", "D", "e", "TAIL" }, lines(buf))
      assert.equal("pending", hd:hunks()[1].state)
      assert.equal(hd:hunks()[1], hd:hunk_at(2))
      assert.same({ "a", "b", "d" }, virt_texts(buf))
      vim.cmd("silent redo")
      changed()
      assert.equal("rejected", hd:hunks()[1].state)
      assert.same({ "d" }, virt_texts(buf))
      vim.cmd("silent undo")
      changed()
      assert.equal("pending", hd:hunks()[1].state)
      -- a new change after the undo starts another undo branch: the reject stays undone
      break_undo()
      api.nvim_buf_set_lines(buf, 6, 7, false, { "TAIL2" })
      break_undo()
      changed()
      assert.equal("pending", hd:hunks()[1].state)
      hd:reject_all()
      assert.same({ "a", "b", "c", "d", "e", "TAIL2" }, lines(buf))
      assert.equal("rejected", done)
    end)

    it("reject_all restores the old text when 'undolevels' is -1", function()
      local buf = new_buf({ "x", "y" })
      vim.bo[buf].undolevels = -1
      local hd = diff.show(buf, { 0, 2 }, { "X", "y" })
      hd:reject_all()
      assert.same({ "x", "y" }, lines(buf))
    end)

    it("a line opened right above a hunk is not part of it", function()
      local buf = new_buf({ "one", "two", "three" })
      api.nvim_set_current_buf(buf)
      local hd = diff.show(buf, { 1, 2 }, { "TWO" })
      break_undo()
      api.nvim_win_set_cursor(0, { 2, 0 })
      h.feed("Omine<Esc>", "nx")
      api.nvim_win_set_cursor(0, { 3, 0 })
      assert.is_true(hd:reject())
      assert.same({ "one", "mine", "two", "three" }, lines(buf))
    end)

    it("range(): a line opened right above the review is not part of it; rejected first hunks are", function()
      local buf = new_buf({ "x", "a", "b", "y" })
      api.nvim_set_current_buf(buf)
      local hd = diff.show(buf, { 1, 3 }, { "A", "B" })
      break_undo()
      api.nvim_win_set_cursor(0, { 2, 0 })
      h.feed("Omine<Esc>", "nx")
      assert.same({ 2, 4 }, hd:range()) -- edit's refine re-reads the original region from here
      hd:close()
      assert.same({ "x", "mine", "a", "b", "y" }, lines(buf))

      -- rejecting the hunk at the region's first row: the restored lines stay in the range
      local del = new_buf({ "x", "a", "b", "c", "y" })
      local hd2 = diff.show(del, { 1, 5 }, { "c", "Y" }) -- deletes "a", "b" at the region start
      assert.same({ 1, 3 }, hd2:range())
      assert.is_true(hd2:reject(1))
      assert.same({ "x", "a", "b", "c", "Y" }, lines(del))
      assert.same({ 1, 5 }, hd2:range())
      hd2:close()

      local chg = new_buf({ "a", "b", "c", "d", "e" })
      local hd3 = diff.show(chg, { 0, 4 }, { "A1", "A2", "A3", "c", "D" }) -- 2 lines -> 3 at the region start
      assert.equal(2, #hd3:hunks())
      assert.same({ 0, 5 }, hd3:range())
      assert.is_true(hd3:reject(1))
      assert.same({ "a", "b", "c", "D", "e" }, lines(chg))
      assert.same({ 0, 4 }, hd3:range())
      hd3:close()
    end)

    it("range() of an empty preview at the end of the buffer is empty there", function()
      local buf = new_buf({ "a", "b", "c", "d" })
      api.nvim_set_current_buf(buf)
      local refined = 0
      local hd = diff.show(buf, { 2, 4 }, {}, { -- the last lines deleted
        on_refine = function()
          refined = refined + 1
        end,
      })
      assert.same({ "a", "b" }, lines(buf))
      assert.same({ 2, 2 }, hd:range())
      api.nvim_win_set_cursor(0, { 1, 0 }) -- "a" is neither the review nor next to it: the keys fall through
      h.feed("<C-r>")
      assert.equal(0, refined)
      api.nvim_win_set_cursor(0, { 2, 0 }) -- the deleted lines are shown below "b"
      h.feed("<C-r>")
      assert.equal(1, refined)
      assert.is_true(hd:reject(1))
      assert.same({ "a", "b", "c", "d" }, lines(buf))
      -- an empty preview elsewhere keeps its empty range at the deletion point
      local mid = new_buf({ "a", "b", "c", "d" })
      local hd2 = diff.show(mid, { 1, 3 }, {})
      assert.same({ "a", "d" }, lines(mid))
      assert.same({ 1, 1 }, hd2:range())
      hd2:close()
    end)

    it("a new review over rows another review has pending takes them over", function()
      local buf = new_buf({ "fn()", "body", "end", "x", "tail" })
      local done1
      local h1 = diff.show(buf, { 0, 4 }, { "-- doc v1", "fn()", "body", "end", "X" }, {
        on_done = function(r)
          done1 = r
        end,
      })
      assert.equal(2, #h1:hunks())
      -- the doc key again on the same item: the shown (v1) doc is rewritten by a second review
      local h2 = diff.show(buf, { 0, 1 }, { "-- doc v2" })
      assert.equal("accepted", h1:hunks()[1].state) -- kept: it is the text the new review starts from
      assert.equal("pending", h1:hunks()[2].state) -- elsewhere: still under review
      assert.is_true(h1:is_active())
      h2:accept_all()
      h1:reject_all() -- must not revert the newer, accepted text
      assert.same({ "-- doc v2", "fn()", "body", "end", "x", "tail" }, lines(buf))
      assert.equal("partial", done1)

      -- a deletion at the edge of the new rows stays under review: rejecting it puts its lines back next to them
      local b2 = new_buf({ "a", "gone", "b", "c" })
      local h3 = diff.show(b2, { 1, 2 }, {})
      local h4 = diff.show(b2, { 1, 2 }, { "B" })
      assert.equal("pending", h3:hunks()[1].state)
      h4:accept_all()
      h3:reject_all()
      assert.same({ "a", "gone", "B", "c" }, lines(b2))
      -- an insertion inside another review's pending hunk takes that hunk over
      local b3 = new_buf({ "a", "b", "c" })
      local h5 = diff.show(b3, { 0, 3 }, { "A1", "A2", "A3" })
      diff.show(b3, { 1, 1 }, { "between" })
      assert.is_false(h5:is_active())
      assert.same({ "A1", "between", "A2", "A3" }, lines(b3))
    end)

    it("restores EOF deletions after an empty last line and a whole-buffer deletion exactly", function()
      -- two pure deletions whose tracking marks share the (empty) last line
      local buf = new_buf({ "a", "a", "c", "", "c", "", "c" })
      local hd = diff.show(buf, { 2, 7 }, { "a", "", "" })
      assert.equal(3, #hd:hunks())
      for _, i in ipairs({ 2, 3, 1 }) do
        assert.is_true(hd:reject(i))
      end
      assert.same({ "a", "a", "c", "", "c", "", "c" }, lines(buf))

      local all = new_buf({ "a", "b" })
      local hd2 = diff.show(all, { 0, 2 }, {})
      assert.same({ "" }, lines(all))
      assert.is_true(hd2:reject(1))
      assert.same({ "a", "b" }, lines(all))

      local empty = new_buf({ "" })
      local done
      diff.show(empty, { 0, 1 }, {}, {
        on_done = function(r)
          done = r
        end,
      })
      vim.wait(200, function()
        return done ~= nil
      end)
      assert.equal("unchanged", done)
      assert.same({ "" }, lines(empty))
    end)

    it("close() wipes decorations and rejects pending hunks", function()
      local buf = new_buf({ "a" })
      local hd = diff.show(buf, { 0, 1 }, { "b" }, { title = "slop edit", conflict = true })
      local texts = virt_texts(buf)
      assert.equal("slop edit", texts[1])
      assert.matches("changed while", texts[2])
      hd:close()
      assert.same({ "a" }, lines(buf))
      assert.same({}, decor(buf))
    end)
  end)

  describe("keymaps", function()
    it("act on the hunk under the cursor, navigate, and are removed afterwards", function()
      local buf = new_buf({ "a", "b", "c", "d", "e", "f" })
      api.nvim_set_current_buf(buf)
      vim.keymap.set("n", "gA", "<Nop>", { buf = buf, desc = "user map" })
      local refined
      local hd = diff.show(buf, { 0, 6 }, { "A", "b", "c", "D", "e", "F" }, {
        on_refine = function()
          refined = true
        end,
      })
      assert.equal(3, #hd:hunks())
      api.nvim_win_set_cursor(0, { 1, 0 })
      h.feed("]h")
      assert.equal(4, api.nvim_win_get_cursor(0)[1])
      h.feed("[h")
      assert.equal(1, api.nvim_win_get_cursor(0)[1])
      h.feed("gr")
      assert.same({ "a", "b", "c", "D", "e", "F" }, lines(buf))
      api.nvim_win_set_cursor(0, { 4, 0 })
      h.feed("ga")
      assert.equal("accepted", hd:hunks()[2].state)
      h.feed("<C-r>")
      assert.is_true(refined)
      h.feed("gR")
      assert.same({ "a", "b", "c", "D", "e", "f" }, lines(buf))
      assert.is_false(hd:is_active())
      assert.equal("", vim.fn.maparg("ga", "n"))
      assert.equal("", vim.fn.maparg("]h", "n"))
      local restored = vim.fn.maparg("gA", "n", false, true)
      assert.equal("user map", restored.desc)
    end)

    it("act only inside a hunk or the review region and fall through elsewhere", function()
      local l = {}
      for i = 1, 30 do
        l[i] = "line " .. i
      end
      local buf = new_buf(l)
      api.nvim_set_current_buf(buf)
      local refined = 0
      local hd = diff.show(buf, { 20, 22 }, { "AI 21", "AI 22" }, {
        on_refine = function()
          refined = refined + 1
        end,
      })
      api.nvim_win_set_cursor(0, { 1, 0 }) -- far away from the review
      h.feed("<C-r>")
      assert.equal(0, refined)
      h.feed("gRxy<Esc>") -- native Virtual Replace mode
      assert.equal("xyne 1", lines(buf)[1])
      api.nvim_win_set_cursor(0, { 2, 0 })
      h.feed("grZ") -- native gr{char}
      assert.equal("Zine 2", lines(buf)[2])
      api.nvim_win_set_cursor(0, { 3, 0 })
      h.feed("gA")
      assert.is_true(hd:is_active())
      assert.same({ "AI 21", "AI 22" }, api.nvim_buf_get_lines(buf, 20, 22, false))
      -- inside the review they act
      api.nvim_win_set_cursor(0, { 21, 0 })
      h.feed("<C-r>")
      assert.equal(1, refined)
      h.feed("gR")
      assert.is_false(hd:is_active())
      assert.same({ "line 21", "line 22" }, api.nvim_buf_get_lines(buf, 20, 22, false))
    end)

    it("are mapped with nowait (0.11+ defines global gr* maps)", function()
      local keymaps = require("slop.core.keymaps")
      local orig = keymaps.fallthrough
      local seen = {}
      keymaps.fallthrough = function(mode, lhs, handler, opts)
        seen[lhs] = opts.nowait
        return orig(mode, lhs, handler, opts)
      end
      local buf = new_buf({ "a" })
      local ok, hd = pcall(diff.show, buf, { 0, 1 }, { "b" }, { on_refine = function() end })
      keymaps.fallthrough = orig
      assert.is_true(ok, hd)
      for _, lhs in ipairs({ "ga", "gr", "gA", "gR", "]h", "[h", "<C-r>" }) do
        assert.is_true(seen[lhs], lhs)
      end
      hd:close()
    end)

    it("a real review: `gr` is nowait, `grn` outside a hunk still runs the global grn (keymaps + diff)", function()
      for _, lhs in ipairs({ "grn", "grr", "gra", "gri", "grt", "grx" }) do
        pcall(vim.keymap.del, "n", lhs) -- the 0.11+ LSP defaults: replaced by test maps below
      end
      local renamed = 0
      vim.keymap.set("n", "grn", function()
        renamed = renamed + 1
      end)
      vim.keymap.set("n", "grr", "<Nop>")
      local text = {}
      for i = 1, 30 do
        text[i] = "line " .. i
      end
      local buf = new_buf(text)
      api.nvim_set_current_buf(buf)
      local hd = diff.show(buf, { 0, 1 }, { "AI 1" })
      assert.equal(1, vim.fn.maparg("gr", "n", false, true).nowait, "gr would wait for 'timeoutlen'")
      -- outside the hunk: as if slop had not mapped gr at all
      api.nvim_win_set_cursor(0, { 25, 0 })
      h.feed("grn")
      assert.equal(1, renamed)
      assert.equal("line 25", api.nvim_buf_get_lines(buf, 24, 25, false)[1])
      assert.is_true(hd:is_active())
      -- inside the hunk: rejects it
      api.nvim_win_set_cursor(0, { 1, 0 })
      h.feed("gr")
      assert.equal("line 1", api.nvim_buf_get_lines(buf, 0, 1, false)[1])
      assert.equal(1, renamed)
    end)

    it("save and restore the reviewed buffer's own maps when it is not the current buffer", function()
      local cur = api.nvim_get_current_buf()
      vim.keymap.set("n", "]h", "<Nop>", { buf = cur, desc = "current buffer map" })
      local other = new_buf({ "x" })
      vim.keymap.set("n", "]h", "<Nop>", { buf = other, desc = "reviewed buffer map" })
      local hd = diff.show(other, { 0, 1 }, { "y" })
      assert.equal(cur, api.nvim_get_current_buf())
      hd:accept_all()
      api.nvim_buf_call(other, function()
        assert.equal("reviewed buffer map", vim.fn.maparg("]h", "n", false, true).desc)
      end)
      assert.equal("current buffer map", vim.fn.maparg("]h", "n", false, true).desc)
    end)

    it("does not map <C-r> without on_refine", function()
      local buf = new_buf({ "a" })
      api.nvim_set_current_buf(buf)
      local hd = diff.show(buf, { 0, 1 }, { "b" }, { keymaps = { accept = "<leader>y" } })
      assert.equal("", vim.fn.maparg("<C-r>", "n"))
      assert.not_equal("", vim.fn.maparg("<leader>y", "n"))
      hd:close()
    end)

    it("act on the rows of the review only: the lines next to it keep their keys", function()
      local l = {}
      for i = 1, 30 do
        l[i] = "line " .. i
      end
      local buf = new_buf(l)
      api.nvim_set_current_buf(buf)
      local refined = 0
      local hd = diff.show(buf, { 20, 22 }, { "AI 21", "AI 22" }, {
        on_refine = function()
          refined = refined + 1
        end,
      })
      assert.same({ 20, 22 }, hd:range()) -- lines 21-22
      for _, lnum in ipairs({ 20, 23 }) do
        api.nvim_win_set_cursor(0, { lnum, 0 })
        h.feed("<C-r>") -- redo (nothing to redo), not refine
        assert.equal(0, refined, "line " .. lnum)
        h.feed("grZ") -- native gr{char}, not reject
        assert.equal("Zine " .. lnum, lines(buf)[lnum])
        h.feed("gA")
        assert.is_true(hd:is_active(), "line " .. lnum)
        assert.equal("pending", hd:hunks()[1].state)
      end
      api.nvim_win_set_cursor(0, { 22, 0 })
      h.feed("<C-r>")
      assert.equal(1, refined)
      hd:close()
    end)

    it("keymaps = false maps no review key at all", function()
      local buf = new_buf({ "a" })
      api.nvim_set_current_buf(buf)
      local hd = diff.show(buf, { 0, 1 }, { "b" }, { keymaps = false, on_refine = function() end })
      for _, lhs in ipairs({ "ga", "gr", "gA", "gR", "]h", "[h", "<C-r>" }) do
        assert.equal("", vim.fn.maparg(lhs, "n"), lhs)
      end
      local hint
      for _, m in ipairs(decor(buf)) do
        hint = m[4].virt_text and m[4].virt_text[1][1] or hint
      end
      assert.equal("hunk 1/1", vim.trim(hint)) -- no keys to advertise
      assert.is_true(hd:accept(1)) -- the handle still works
    end)

    it("a reject that cannot change the buffer says so instead of running the native key", function()
      local notes, notify = {}, vim.notify
      vim.notify = function(msg)
        notes[#notes + 1] = msg
      end
      local buf = new_buf({ "one", "two", "three" })
      api.nvim_set_current_buf(buf)
      local hd = diff.show(buf, { 1, 2 }, { "TWO" })
      vim.bo[buf].modifiable = false
      api.nvim_win_set_cursor(0, { 2, 0 })
      h.feed("gR")
      h.feed("gr")
      vim.notify = notify
      assert.equal(2, #notes)
      assert.matches("could not be restored", notes[1])
      assert.matches("modifiable", notes[1])
      assert.equal("n", api.nvim_get_mode().mode) -- (the native gR would be Virtual Replace mode)
      assert.is_true(hd:is_active())
      vim.bo[buf].modifiable = true
      h.feed("gR")
      assert.same({ "one", "two", "three" }, lines(buf))
      assert.is_false(hd:is_active())
    end)
  end)

  describe("undo", function()
    local function changed(buf)
      api.nvim_exec_autocmds("TextChanged", { buffer = buf })
    end

    it("u after rejecting hunks brings them back, the last one first; then it withdraws the preview", function()
      local buf = new_buf({ "a", "b", "c", "d", "e" })
      api.nvim_set_current_buf(buf)
      local done
      local hd = diff.show(buf, { 0, 5 }, { "A", "b", "C", "d", "E" }, {
        on_done = function(r)
          done = r
        end,
      })
      break_undo()
      assert.is_true(hd:reject(1))
      assert.is_true(hd:reject(3))
      assert.same({ "a", "b", "C", "d", "e" }, lines(buf))
      break_undo()
      vim.cmd("silent undo") -- undoes the whole block: the rejects were joined to the preview
      changed(buf)
      assert.same({ "a", "b", "C", "d", "E" }, lines(buf))
      assert.equal("rejected", hd:hunks()[1].state)
      assert.equal("pending", hd:hunks()[3].state)
      assert.equal(hd:hunks()[3], hd:hunk_at(4))
      assert.same({ "c", "e" }, virt_texts(buf))
      assert.same({ 5, 0 }, api.nvim_win_get_cursor(0)) -- on the hunk that came back
      vim.cmd("silent undo")
      changed(buf)
      assert.same({ "A", "b", "C", "d", "E" }, lines(buf))
      assert.equal("pending", hd:hunks()[1].state)
      assert.same({ "a", "c", "e" }, virt_texts(buf))
      assert.same({ 0, 5 }, hd:range())
      assert.is_true(hd:is_active())
      assert.is_nil(done)
      -- a hunk that came back can be rejected again, and that is still one undo block with the preview
      assert.is_true(hd:reject(2))
      assert.same({ "A", "b", "c", "d", "E" }, lines(buf))
      vim.cmd("silent undo")
      changed(buf)
      assert.same({ "A", "b", "C", "d", "E" }, lines(buf))
      -- no rejected hunk left: u withdraws the preview
      vim.cmd("silent undo")
      changed(buf)
      assert.equal("rejected", done)
      assert.same({ "a", "b", "c", "d", "e" }, lines(buf))
      assert.same({}, decor(buf))
      assert.same({}, diff.list(buf))
      assert.is_false(vim.bo[buf].modified)
    end)

    it("u brings back pure insertions and deletions at the end of the buffer too", function()
      local buf = new_buf({ "a", "b", "c", "d" })
      api.nvim_set_current_buf(buf)
      local hd = diff.show(buf, { 0, 4 }, { "new", "a", "b" }) -- inserts "new", deletes "c", "d" at the end
      assert.equal(2, #hd:hunks())
      assert.is_true(hd:reject(2))
      assert.is_true(hd:reject(1))
      assert.same({ "a", "b", "c", "d" }, lines(buf))
      assert.is_false(hd:is_active()) -- every hunk rejected: closed, the review is one undo block
      vim.cmd("silent undo")
      changed(buf)
      assert.same({ "a", "b", "c", "d" }, lines(buf))

      local hd2 = diff.show(buf, { 0, 4 }, { "new", "a", "b" })
      break_undo()
      assert.is_true(hd2:reject(2))
      assert.same({ "new", "a", "b", "c", "d" }, lines(buf))
      vim.cmd("silent undo")
      changed(buf)
      assert.same({ "new", "a", "b" }, lines(buf))
      assert.equal("pending", hd2:hunks()[2].state)
      assert.same({ "c", "d" }, vim.list_slice(virt_texts(buf), 1, 2))
      assert.is_true(hd2:reject(2))
      assert.is_true(hd2:reject(1))
      assert.same({ "a", "b", "c", "d" }, lines(buf))
    end)

    it("u closes the review when the buffer was changed after the preview, as before", function()
      local buf = new_buf({ "a", "b", "c", "tail" })
      api.nvim_set_current_buf(buf)
      local done
      local hd = diff.show(buf, { 0, 3 }, { "A", "b", "C" }, {
        on_done = function(r)
          done = r
        end,
      })
      assert.is_true(hd:reject(1)) -- joined to the preview
      break_undo()
      api.nvim_buf_set_lines(buf, 3, 4, false, { "TAIL" })
      break_undo()
      vim.cmd("silent undo")
      changed(buf)
      assert.is_true(hd:is_active())
      vim.cmd("silent undo") -- not only our block has been undone since the preview: nothing is written again
      changed(buf)
      assert.equal("rejected", done)
      assert.same({ "a", "b", "c", "tail" }, lines(buf))
    end)
  end)

  describe("tracking", function()
    local notes
    local notify = vim.notify
    before_each(function()
      notes = {}
      vim.notify = function(msg)
        notes[#notes + 1] = msg
      end
    end)
    after_each(function()
      vim.wait(10) -- (what a test's last changes scheduled is reported to that test)
      vim.notify = notify
    end)

    local ORIG = { "def f(a):", "    return a", "", "def g(b):", "    return b" }
    local AI = { "def f( a ):", "    x = a+1", "    return x" } -- for lines 1-2
    local FORMATTED = { "def f(a):", "    x = a + 1", "    return x", "", "def g(b):", "    return b" }

    ---@return integer buf, table hd, {done: string?}
    local function review()
      local buf = new_buf(ORIG)
      api.nvim_set_current_buf(buf)
      vim.bo[buf].commentstring = "# %s"
      local res = {}
      local hd = diff.show(buf, { 0, 2 }, AI, {
        hints = false,
        on_done = function(r)
          res.done = r
        end,
      })
      break_undo(buf)
      return buf, hd, res
    end

    --- The hunk covers exactly rows [0, 3), and rejecting it gives the original text.
    local function assert_whole(buf, hd, res)
      for row = 0, 2 do
        assert.equal(hd:hunks()[1], hd:hunk_at(row), "row " .. row)
      end
      assert.is_nil(hd:hunk_at(3))
      assert.same({ 0, 3 }, hd:range())
      assert.is_true(hd:reject_all())
      assert.same(ORIG, lines(buf))
      assert.equal("rejected", res.done)
      assert.same({}, notes)
    end

    it("whole-line edits of a formatter at the start of a hunk keep it whole", function()
      local buf, hd, res = review()
      -- what vim.lsp.buf.format() does with a server's answer (gopls sends whole lines)
      vim.lsp.util.apply_text_edits({
        {
          range = { start = { line = 0, character = 0 }, ["end"] = { line = 2, character = 0 } },
          newText = "def f(a):\n    x = a + 1\n",
        },
      }, buf, "utf-8")
      assert.same(FORMATTED, lines(buf))
      assert_whole(buf, hd, res)
    end)

    it("a formatter's edit that changes the number of lines in a hunk moves its end", function()
      local buf, hd, res = review()
      api.nvim_buf_set_lines(buf, 0, 3, false, { "def f(a):", "    return a + 1" }) -- exactly the hunk: 3 -> 2
      assert.equal(hd:hunks()[1], hd:hunk_at(1))
      assert.is_nil(hd:hunk_at(2))
      assert.is_true(hd:reject_all())
      assert.same(ORIG, lines(buf))
      assert.equal("rejected", res.done)
    end)

    it("gcc on the first or the last line of a hunk keeps it whole (also after undo and redo)", function()
      for _, lnum in ipairs({ 1, 3 }) do
        local buf, hd, res = review()
        api.nvim_win_set_cursor(0, { lnum, 0 })
        h.feed("gcc")
        assert.matches("^%s*# ", lines(buf)[lnum])
        break_undo(buf)
        vim.cmd("silent undo")
        vim.cmd("silent redo")
        assert.matches("^%s*# ", lines(buf)[lnum])
        assert_whole(buf, hd, res)
      end
    end)

    it(":move of a hunk's line within the hunk keeps it whole; moved out, the line is not part of it", function()
      local buf, hd, res = review()
      api.nvim_win_set_cursor(0, { 1, 0 })
      vim.cmd("silent move +1")
      assert.same({ "    x = a+1", "def f( a ):", "    return x" }, vim.list_slice(lines(buf), 1, 3))
      assert_whole(buf, hd, res)

      local buf2, hd2 = review()
      api.nvim_win_set_cursor(0, { 3, 0 })
      vim.cmd("silent move $") -- the hunk's last line to the end of the buffer
      assert.equal("    return x", lines(buf2)[6])
      assert.equal(hd2:hunks()[1], hd2:hunk_at(1))
      assert.is_nil(hd2:hunk_at(2))
      assert.is_true(hd2:reject_all())
      assert.same({ "def f(a):", "    return a", "", "def g(b):", "    return b", "    return x" }, lines(buf2))
    end)

    it("a line pasted over a line of a hunk (Vp) replaces it in the hunk", function()
      local buf, hd, res = review()
      api.nvim_win_set_cursor(0, { 5, 0 })
      h.feed("yy3GVp") -- "def g(b):" over the hunk's last line
      assert.equal("def g(b):", lines(buf)[3])
      assert_whole(buf, hd, res)
    end)

    it("a rewrite of the whole buffer with as many lines keeps the hunks where they are", function()
      local buf, hd, res = review()
      api.nvim_buf_set_lines(buf, 0, -1, false, FORMATTED) -- formatter.nvim, one full-document TextEdit
      assert_whole(buf, hd, res)
    end)

    it("a full-document TextEdit (what most servers answer a format request with) keeps the hunks", function()
      local buf, hd, res = review()
      -- vim.lsp.util.apply_text_edits() writes one row more than there was and deletes the last line again
      vim.lsp.util.apply_text_edits({
        {
          range = { start = { line = 0, character = 0 }, ["end"] = { line = 6, character = 0 } },
          newText = table.concat(FORMATTED, "\n") .. "\n",
        },
      }, buf, "utf-8")
      assert.same(FORMATTED, lines(buf))
      assert_whole(buf, hd, res)
    end)

    it("a hunk is found again in a rewrite that added and removed lines around it", function()
      local orig = { "import a", "", "", "def f(a):", "    return a", "x = [1,", "     2]", "def g(b):" }
      local buf = new_buf(orig)
      api.nvim_set_current_buf(buf)
      local done
      local hd = diff.show(buf, { 3, 5 }, { "def f( a ):", "    x = a+1", "    return x" }, {
        on_done = function(r)
          done = r
        end,
      })
      break_undo(buf)
      -- a formatter: one blank line less above the hunk, a list joined below it, the hunk's own lines re-spaced
      api.nvim_buf_set_lines(buf, 0, -1, false, {
        "import a",
        "",
        "def f(a):",
        "    x = a + 1",
        "    return x",
        "x = [1, 2]",
        "def g(b):",
      })
      break_undo(buf)
      for row = 0, 6 do
        assert.equal(row >= 2 and row <= 4, hd:hunk_at(row) ~= nil, "row " .. row)
      end
      assert.same({ 2, 5 }, hd:range())
      assert.same({}, notes)
      assert.is_true(hd:reject_all())
      assert.same({ "import a", "", "def f(a):", "    return a", "x = [1, 2]", "def g(b):" }, lines(buf))
      assert.equal("rejected", done)

      -- the like of the hunk twice in the rewritten rows: nobody can tell which one it is
      local twice = new_buf({ "a", "x", "b", "c" })
      local hd2 = diff.show(twice, { 1, 2 }, { "same()" })
      break_undo(twice)
      api.nvim_buf_set_lines(twice, 0, -1, false, { "a", "same()", "same()", "b", "c" })
      assert.is_nil(hd2:hunk_at(1))
      assert.equal("accepted", hd2:hunks()[1].state)
    end)

    it("a formatter's rewrite of the whole document keeps hunks, deleted lines and the region", function()
      local file = {
        "local M = {}",
        "",
        "local function helper(a, b)",
        "  if a then",
        "    return b",
        "  end",
        "  return a",
        "end",
        "",
        "function M.first(x)",
        "  local y = helper(x, 1)",
        "  print(y)",
        "  if y then",
        "    print(y)",
        "  end",
        "  return y",
        "end",
        "",
        "function M.second(x)",
        "  return helper(x, 2)",
        "end",
        "",
        "return M",
      }
      -- M.first(): a line goes, a block comes in (it ends with an `end`, and so does the line after it), one changes
      local proposed = {
        "function M.first(x)",
        "  local y = helper(x, 1)",
        "  if y then",
        "    print(y)",
        "    if x then",
        "      print(x)",
        "    end",
        "  end",
        "  return y or x",
        "end",
      }
      --- 4 spaces, a blank line more at the top, one less before M.second(), a call split in two
      local function format(text)
        local out = {}
        for i, l in ipairs(text) do
          local ind = l:match("^ *")
          l = ind:rep(2) .. l:sub(#ind + 1)
          if l:find("local y = helper(x, 1)", 1, true) then
            out[#out + 1] = l:gsub("x, 1%)$", "")
            out[#out + 1] = ind:rep(4) .. "x, 1)"
          elseif not (l == "" and (text[i + 1] or ""):find("M.second", 1, true)) then
            out[#out + 1] = l
          end
          if i == 1 then
            out[#out + 1] = ""
          end
        end
        return out
      end
      local function bare(text)
        return (table.concat(text):gsub("%s+", ""))
      end
      for _, how in ipairs({ "nvim_buf_set_lines", "TextEdit" }) do
        notes = {}
        local buf = new_buf(file)
        api.nvim_set_current_buf(buf)
        local hd = diff.show(buf, { 9, 17 }, proposed, { hints = false })
        assert.equal(3, #hd:hunks())
        break_undo(buf)
        local formatted = format(lines(buf))
        if how == "TextEdit" then
          vim.lsp.util.apply_text_edits({
            {
              range = { start = { line = 0, character = 0 }, ["end"] = { line = #lines(buf), character = 0 } },
              newText = table.concat(formatted, "\n") .. "\n",
            },
          }, buf, "utf-8")
        else
          api.nvim_buf_set_lines(buf, 0, -1, false, formatted)
        end
        break_undo(buf)
        assert.same(formatted, lines(buf))
        assert.equal("        x, 1)", formatted[13])
        local rows = {}
        for i, hunk in ipairs(hd:hunks()) do
          assert.equal("pending", hunk.state, how)
          rows[i] = { hd:_rows(hunk) }
        end
        -- the deleted line above `if y then`, the block, the changed return
        assert.same({ { 13, 13 }, { 15, 18 }, { 19, 20 } }, rows, how)
        assert.same({ 10, 21 }, hd:range(), how)
        assert.same({}, notes)
        assert.is_true(hd:reject(1))
        assert.equal("  print(y)", lines(buf)[14], how)
        assert.is_true(hd:reject_all())
        -- (the old lines come back as they were: with 2 spaces)
        assert.equal(bare(format(file)), bare(lines(buf)), how)
        assert.equal(#format(file), #lines(buf), how)
      end
    end)

    it("a review that only deletes lines is found again by the lines around them", function()
      local file = { "local M = {}", "", "function M.a()", "  return 1", "end", "" }
      vim.list_extend(file, { "function M.b()", "  return 2", "end" })
      for _, how in ipairs({ "nvim_buf_set_lines", "TextEdit" }) do
        notes = {}
        local buf = new_buf(file)
        api.nvim_set_current_buf(buf)
        local hd = diff.show(buf, { 2, 6 }, {}, { hints = false }) -- M.a() and the blank line after it go
        break_undo(buf)
        assert.same({ "local M = {}", "", "function M.b()", "  return 2", "end" }, lines(buf))
        assert.equal(hd:hunks()[1], hd:hunk_at(2))
        -- the formatter: a comment line and a blank line more at the top, 4 spaces
        local formatted = { "-- module", "local M = {}", "", "", "function M.b()", "    return 2", "end" }
        if how == "TextEdit" then
          vim.lsp.util.apply_text_edits({
            {
              range = { start = { line = 0, character = 0 }, ["end"] = { line = 5, character = 0 } },
              newText = table.concat(formatted, "\n") .. "\n",
            },
          }, buf, "utf-8")
        else
          api.nvim_buf_set_lines(buf, 0, -1, false, formatted)
        end
        break_undo(buf)
        assert.same(formatted, lines(buf))
        assert.equal("pending", hd:hunks()[1].state, how)
        assert.is_nil(hd:hunk_at(2), how)
        assert.equal(hd:hunks()[1], hd:hunk_at(3), how) -- (one blank line above it, as before)
        assert.same({ 3, 3 }, hd:range(), how)
        assert.same({}, notes)
        assert.is_true(hd:reject_all())
        assert.same({
          "-- module",
          "local M = {}",
          "",
          "function M.a()",
          "  return 1",
          "end",
          "",
          "",
          "function M.b()",
          "    return 2",
          "end",
        }, lines(buf), how)
      end
    end)

    it("commenting lines around the end of a hunk (gc) keeps it", function()
      local buf, hd, res = review()
      api.nvim_win_set_cursor(0, { 2, 0 })
      h.feed("gc3j") -- lines 2-5: two of the hunk, two after it
      assert.matches("^#", lines(buf)[2])
      assert.matches("^# def g", lines(buf)[5])
      for row = 0, 2 do
        assert.equal(hd:hunks()[1], hd:hunk_at(row), "row " .. row)
      end
      assert.is_nil(hd:hunk_at(3))
      assert.same({ 0, 3 }, hd:range())
      assert.same({}, notes)
      assert.is_true(hd:reject_all())
      -- (the lines after the hunk stay commented)
      local now = lines(buf)
      assert.same({ "def f(a):", "    return a" }, vim.list_slice(now, 1, 2))
      assert.same({ "# def g(b):", "    return b" }, vim.list_slice(now, 4, 5))
      assert.equal(5, #now)
      assert.equal("rejected", res.done)
    end)

    it("range() is nil while nobody can tell where the region is; its hunks are still reviewed", function()
      local orig = { "alpha()", "beta()", "gamma()", "delta()", "epsilon()", "zeta()", "eta()" }
      local buf = new_buf(orig)
      api.nvim_set_current_buf(buf)
      local proposed = { "beta()", "gamma()", "a_new_line_that_is_long_enough(1, 2)", "epsilon()", "zeta()" }
      local hd = diff.show(buf, { 1, 6 }, proposed, { hints = false })
      break_undo(buf)
      assert.same({ 1, 6 }, hd:range())
      -- every line of the region but the hunk's becomes another line, and there are more of them
      api.nvim_buf_set_lines(buf, 0, -1, false, {
        "alpha()",
        "BETA",
        "x1",
        "GAMMA",
        "a_new_line_that_is_long_enough(1, 2)",
        "EPSILON",
        "x2",
        "x3",
        "ZETA",
        "eta()",
      })
      break_undo(buf)
      assert.is_true(hd:is_active())
      assert.equal(hd:hunks()[1], hd:hunk_at(4))
      assert.is_nil(hd:range())
      assert.same({}, notes)
      -- the rewrite undone: the region is the one it was
      vim.cmd("silent undo")
      api.nvim_exec_autocmds("TextChanged", { buffer = buf })
      assert.same({ 1, 6 }, hd:range())
      vim.cmd("silent redo")
      api.nvim_exec_autocmds("TextChanged", { buffer = buf })
      assert.is_nil(hd:range())
      api.nvim_win_set_cursor(0, { 5, 0 })
      h.feed("gr")
      assert.equal("delta()", lines(buf)[5])
      assert.is_false(hd:is_active())
    end)

    it("several changes at once (nothing asks for the rows in between) are followed like one by one", function()
      -- deleted lines, a line-wise rewrite of the row they are drawn at, then a line put exactly there
      local function run(read)
        local buf = new_buf({ "a", "b", "c", "d" })
        api.nvim_set_current_buf(buf)
        local hd = diff.show(buf, { 0, 4 }, { "a", "c", "d" }, { hints = false })
        break_undo(buf)
        api.nvim_buf_set_lines(buf, 1, 2, false, { "C" })
        if read then
          assert.equal(hd:hunks()[1], hd:hunk_at(1))
        end
        api.nvim_buf_set_lines(buf, 1, 1, false, { "new" })
        assert.equal(hd:hunks()[1], hd:hunk_at(1))
        assert.is_true(hd:reject_all())
        return lines(buf)
      end
      assert.same({ "a", "b", "new", "C", "d" }, run(true))
      assert.same({ "a", "b", "new", "C", "d" }, run(false))

      -- the line after a hunk joined to its last line (the hunk ends inside that line now), then that line split
      -- again further right: the new line is not the hunk's
      local function joined(read)
        local buf = new_buf({ "o1", "o2", "o3", "o4", "o5", "o6" })
        api.nvim_set_current_buf(buf)
        local hd = diff.show(buf, { 0, 4 }, { "n1", "n2", "n3", "n4" }, { hints = false })
        break_undo(buf)
        api.nvim_buf_set_text(buf, 2, 2, 4, 0, { "zz" }) -- "n3", "n4", "o5" -> "n3zzo5"
        if read then
          assert.is_nil(hd:hunk_at(3))
        end
        api.nvim_buf_set_text(buf, 2, 5, 2, 6, { "", "X" })
        assert.same({ "n1", "n2", "n3zzo", "X", "o6" }, lines(buf))
        assert.equal(hd:hunks()[1], hd:hunk_at(2))
        assert.is_nil(hd:hunk_at(3))
        assert.is_true(hd:reject_all())
        return lines(buf)
      end
      assert.same({ "o1", "o2", "o3", "o4", "X", "o6" }, joined(true))
      assert.same({ "o1", "o2", "o3", "o4", "X", "o6" }, joined(false))
    end)

    it("undo and redo typed ahead (no TextChanged in between) leave the hunks where they belong", function()
      for _, between in ipairs({ "nothing", "TextChanged" }) do
        local buf, hd, res = review()
        -- one undo block: two lines put in above the review, its first line rewritten as a whole
        api.nvim_buf_set_lines(buf, 0, 0, false, { "import a", "import b" })
        api.nvim_buf_set_lines(buf, 2, 3, false, { "def f(a):" })
        break_undo(buf)
        assert.same({ 2, 5 }, hd:range())
        vim.cmd("silent undo")
        if between == "TextChanged" then
          api.nvim_exec_autocmds("TextChanged", { buffer = buf })
          assert.same({ 0, 3 }, hd:range())
        end
        vim.cmd("silent redo")
        api.nvim_exec_autocmds("TextChanged", { buffer = buf })
        assert.same({ 2, 5 }, hd:range(), between)
        for row = 0, 6 do
          assert.equal(row >= 2 and row <= 4, hd:hunk_at(row) ~= nil, between .. ", row " .. row)
        end
        assert.same({}, notes)
        assert.is_true(hd:reject_all())
        assert.same(vim.list_extend({ "import a", "import b" }, ORIG), lines(buf), between)
        assert.equal("rejected", res.done)
      end
    end)

    it("the output of a filter (:%!fmt) is followed like a rewrite", function()
      local buf, hd, res = review()
      vim.cmd([[silent %!sed -e 's/( a )/(a)/' -e 's/a+1/a + 1/']])
      assert.same(FORMATTED, lines(buf))
      assert_whole(buf, hd, res)

      -- also when it is undone and redone before anything else happens (typed ahead: no TextChanged in between)
      buf, hd, res = review()
      vim.cmd([[silent %!sed -e 's/( a )/(a)/' -e 's/a+1/a + 1/']])
      break_undo(buf)
      vim.cmd("silent undo")
      vim.cmd("silent redo")
      assert.same(FORMATTED, lines(buf))
      assert_whole(buf, hd, res)
    end)

    it("undo far back, to a state whose rows are not remembered any more, leaves the hunks to Nvim's marks", function()
      local orig = { "o1", "o2", "o3", "o4", "o5", "o6", "tail" }
      local buf = new_buf(orig)
      api.nvim_set_current_buf(buf)
      local hd = diff.show(buf, { 0, 4 }, { "o1", "n1", "n2", "o4" }, { hints = false })
      break_undo(buf)
      local before = vim.fn.undotree(buf).seq_cur
      assert.equal(hd:hunks()[1], hd:hunk_at(1))
      assert.equal(hd:hunks()[1], hd:hunk_at(2))
      -- one change: the first line of the hunk goes with the line above it, the line below it is rewritten
      api.nvim_buf_set_lines(buf, 0, 2, false, {})
      api.nvim_buf_set_lines(buf, 1, 2, false, { "O4" })
      break_undo(buf)
      assert.equal(hd:hunks()[1], hd:hunk_at(0))
      assert.is_nil(hd:hunk_at(1))
      -- more changes than undo states are remembered (each one is looked at, as when they are typed)
      local states = diff._states
      diff._states = 20
      for i = 1, 30 do
        api.nvim_buf_set_lines(buf, -2, -1, false, { "tail " .. i })
        break_undo(buf)
        assert.equal(hd:hunks()[1], hd:hunk_at(0))
      end
      diff._states = states
      vim.cmd("silent undo " .. before)
      api.nvim_exec_autocmds("TextChanged", { buffer = buf })
      assert.same({ "o1", "n1", "n2", "o4", "o5", "o6", "tail" }, lines(buf))
      assert.is_nil(hd:hunk_at(0))
      assert.equal(hd:hunks()[1], hd:hunk_at(1))
      assert.equal(hd:hunks()[1], hd:hunk_at(2))
      assert.is_nil(hd:hunk_at(3))
      assert.is_true(hd:reject_all())
      assert.same(orig, lines(buf))
    end)

    it("a hunk rewritten beyond tracking is given up (kept, reported); undoing the rewrite brings it back", function()
      local orig = { "one", "two", "three", "four", "five", "six", "seven", "eight" }
      local buf = new_buf(orig)
      api.nvim_set_current_buf(buf)
      local done
      local hd = diff.show(buf, { 0, 8 }, { "one", "TWO", "three", "four", "five", "six", "SEVEN", "eight" }, {
        on_done = function(r)
          done = r
        end,
      })
      assert.equal(2, #hd:hunks())
      break_undo(buf)
      -- four lines become five: where "TWO" went cannot be known from the change
      api.nvim_buf_set_lines(buf, 0, 4, false, { "ONE", "two and", "a half", "THREE", "FOUR" })
      break_undo(buf)
      assert.is_nil(hd:hunk_at(1))
      assert.equal("accepted", hd:hunks()[1].state)
      assert.equal(hd:hunks()[2], hd:hunk_at(7)) -- the other hunk moved along
      vim.wait(200, function()
        return #notes > 0
      end)
      assert.equal(1, #notes)
      assert.matches("1 review hunk", notes[1])
      assert.matches("undo that change to review again", notes[1])
      assert.is_true(hd:is_active())
      assert.is_true(hd:reject(2))
      assert.same({ "ONE", "two and", "a half", "THREE", "FOUR", "five", "six", "seven", "eight" }, lines(buf))
      assert.equal("partial", done)

      -- undo of the rewrite while the review is open: the hunk is back under review
      local buf2 = new_buf(orig)
      api.nvim_set_current_buf(buf2)
      local hd2 = diff.show(buf2, { 0, 8 }, { "one", "TWO", "three", "four", "five", "six", "SEVEN", "eight" })
      break_undo(buf2)
      api.nvim_buf_set_lines(buf2, 0, 4, false, { "ONE", "two and", "a half", "THREE", "FOUR" })
      break_undo(buf2)
      assert.equal("accepted", hd2:hunks()[1].state)
      vim.cmd("silent undo")
      api.nvim_exec_autocmds("TextChanged", { buffer = buf2 })
      assert.equal("pending", hd2:hunks()[1].state)
      assert.equal(hd2:hunks()[1], hd2:hunk_at(1))
      -- redo of the rewrite: given up again (it would cover all the rewritten rows otherwise), and back with `u`
      vim.cmd("silent redo")
      api.nvim_exec_autocmds("TextChanged", { buffer = buf2 })
      assert.equal("accepted", hd2:hunks()[1].state)
      for row = 0, 4 do
        assert.is_nil(hd2:hunk_at(row), "row " .. row)
      end
      vim.cmd("silent undo")
      api.nvim_exec_autocmds("TextChanged", { buffer = buf2 })
      assert.equal(hd2:hunks()[1], hd2:hunk_at(1))
      assert.is_true(hd2:reject_all())
      assert.same(orig, lines(buf2))

      -- every hunk given up: the review closes, and the message does not promise that undo reopens it
      local buf3 = new_buf(orig)
      api.nvim_set_current_buf(buf3)
      local hd3 = diff.show(buf3, { 0, 8 }, { "one", "TWO", "three", "four", "five", "six", "seven", "eight" })
      break_undo(buf3)
      local before = #notes
      api.nvim_buf_set_lines(buf3, 0, 4, false, { "ONE", "two and", "a half", "THREE", "FOUR" })
      vim.wait(200, function()
        return #notes > before
      end)
      assert.is_false(hd3:is_active())
      assert.matches("the review is closed", notes[#notes])
      assert.is_nil(notes[#notes]:find("undo that change", 1, true))
    end)

    it("rows that no longer hold a hunk's text after a rewrite (:sort) are not taken for it", function()
      local orig = { "delta", "alpha", "charlie", "bravo", "echo", "foxtrot" }
      local buf = new_buf(orig)
      api.nvim_set_current_buf(buf)
      local hd = diff.show(buf, { 0, 1 }, { "DELTA 1", "DELTA 2" })
      break_undo(buf)
      vim.cmd("silent sort")
      local sorted = lines(buf)
      assert.equal("DELTA 1", sorted[1])
      assert.equal("alpha", sorted[3])
      break_undo(buf)
      -- as many rows as before, but rows 0-1 are "DELTA 1", "DELTA 2" only by the luck of this order: move them
      vim.cmd("silent sort!")
      assert.is_nil(hd:hunk_at(0))
      assert.equal("accepted", hd:hunks()[1].state)
      assert.is_true(hd:reject_all())
      assert.same(vim.fn.reverse(sorted), lines(buf)) -- nothing was replaced
    end)

    it("hunks emptied by one deletion come back in their order", function()
      for _, order in ipairs({ { 1, 2 }, { 2, 1 }, {} }) do
        local buf = new_buf({ "keep1", "a", "keep2", "b", "keep3" })
        api.nvim_set_current_buf(buf)
        local hd = diff.show(buf, { 0, 5 }, { "keep1", "A", "keep2", "B", "keep3" }, { hints = false })
        break_undo(buf)
        api.nvim_win_set_cursor(0, { 2, 0 })
        h.feed("3dd") -- "A", "keep2", "B"
        break_undo(buf)
        assert.same({ "keep1", "keep3" }, lines(buf))
        for _, i in ipairs(order) do
          assert.is_true(hd:reject(i))
        end
        hd:reject_all()
        assert.same({ "keep1", "a", "b", "keep3" }, lines(buf), vim.inspect(order))
      end
    end)

    it("a reload of the buffer from its file closes the review and leaves the new text alone", function()
      local dir = h.tmpdir("diff-reload")
      local path = dir .. "/f.txt"
      local orig = { "one", "two", "three", "four", "five", "six" }
      vim.fn.writefile(orig, path)
      vim.cmd("edit " .. vim.fn.fnameescape(path))
      local buf = api.nvim_get_current_buf()
      vim.o.autoread = true
      local done
      local hd = diff.show(buf, { 1, 2 }, { "TWO a", "TWO b", "TWO c", "TWO d" }, {
        on_done = function(r)
          done = r
        end,
      })
      vim.cmd("silent write") -- the preview is on disk
      -- the file is put back outside (git checkout, git stash): 'autoread' reloads the unmodified buffer
      vim.fn.writefile(orig, path)
      local st = assert(vim.uv.fs_stat(path))
      vim.uv.fs_utime(path, st.atime.sec + 10, st.mtime.sec + 10)
      vim.cmd("silent! checktime")
      assert.same(orig, lines(buf))
      assert.is_false(hd:is_active())
      api.nvim_win_set_cursor(0, { 2, 0 })
      h.feed("gR") -- (rows 1-4 would have been replaced by "two")
      assert.is_true(hd:reject_all())
      assert.same(orig, lines(buf))
      vim.wait(500, function()
        return done ~= nil
      end)
      assert.equal("rejected", done)
      assert.same({}, diff.list(buf))
      assert.same({}, decor(buf))
      assert.equal("", vim.fn.maparg("gR", "n"))
      assert.matches("unreviewed changes", notes[1] or "")
      assert.matches("reloaded", notes[2] or "")
      vim.cmd("bwipeout!")
    end)
  end)

  describe("display", function()
    local function numbered(n)
      local l = {}
      for i = 1, n do
        l[i] = "line " .. i
      end
      return l
    end

    it("the removed lines above buffer line 1 are shown when a window comes to the top", function()
      local buf = new_buf(numbered(100))
      api.nvim_set_current_buf(buf)
      vim.cmd("normal! G") -- e.g. ggVG<leader>aa: the answer arrives with the window at the end
      diff.show(buf, { 0, 2 }, { "NEW" }, { title = "slop test" })
      vim.cmd("normal! gg")
      assert.equal(0, vim.fn.winsaveview().topfill)
      diff._show_top(buf, api.nvim_get_current_win()) -- what WinScrolled runs for a window that got there
      assert.equal(3, vim.fn.winsaveview().topfill) -- the title and two removed lines
      -- ]h to that hunk shows them as well
      vim.cmd("normal! G")
      h.feed("]h")
      assert.equal(1, api.nvim_win_get_cursor(0)[1])
      assert.equal(3, vim.fn.winsaveview().topfill)
      diff.close_all(buf)
    end)

    it("opens the folds over a review; ]h opens the fold of the hunk it goes to", function()
      local buf = new_buf(numbered(40))
      api.nvim_set_current_buf(buf)
      vim.cmd("10,20fold")
      assert.equal(10, vim.fn.foldclosed(12))
      local hd = diff.show(buf, { 11, 14 }, { "NEW 12", "NEW 13", "NEW 14", "NEW 14b" })
      assert.equal(-1, vim.fn.foldclosed(12))
      vim.cmd("normal! zM")
      assert.equal(10, vim.fn.foldclosed(12))
      api.nvim_win_set_cursor(0, { 1, 0 })
      h.feed("]h")
      assert.equal(12, api.nvim_win_get_cursor(0)[1])
      assert.equal(-1, vim.fn.foldclosed(12))
      hd:close()
    end)

    it("jump = true puts the cursor of someone looking at the buffer on the first hunk", function()
      local buf = new_buf(numbered(40))
      api.nvim_set_current_buf(buf)
      vim.cmd("20,30fold")
      api.nvim_win_set_cursor(0, { 3, 0 })
      local hd = diff.show(buf, { 24, 25 }, { "NEW 25" }, { jump = true })
      assert.same({ 25, 0 }, api.nvim_win_get_cursor(0))
      assert.equal(-1, vim.fn.foldclosed(25))
      vim.cmd("normal! ''") -- a jump: back where the cursor was
      assert.equal(3, api.nvim_win_get_cursor(0)[1])
      hd:close()
      -- a deletion at the end of the buffer: the last line, below which the removed lines are drawn
      local hd2 = diff.show(buf, { 38, 40 }, {}, { jump = true })
      assert.same({ 38, 0 }, api.nvim_win_get_cursor(0))
      hd2:close()
      -- at the top of the buffer the removed lines are in view
      vim.cmd("normal! G")
      local hd3 = diff.show(buf, { 0, 1 }, { "NEW 1" }, { jump = true })
      assert.same({ 1, 0 }, api.nvim_win_get_cursor(0))
      assert.equal(1, vim.fn.winsaveview().topfill)
      hd3:close()
      -- not the cursor of another buffer, and not under someone who is typing
      local other = new_buf(numbered(10))
      api.nvim_win_set_cursor(0, { 7, 0 })
      local hd4 = diff.show(other, { 3, 4 }, { "NEW 4" }, { jump = true })
      assert.equal(buf, api.nvim_get_current_buf())
      assert.same({ 7, 0 }, api.nvim_win_get_cursor(0))
      hd4:close()
      local review
      api.nvim_buf_create_user_command(buf, "SlopTestJump", function()
        review = diff.show(buf, { 19, 20 }, { "NEW 20" }, { jump = true })
      end, {})
      api.nvim_win_set_cursor(0, { 2, 0 })
      h.feed("i<Cmd>SlopTestJump<CR>typed<Esc>")
      api.nvim_buf_del_user_command(buf, "SlopTestJump")
      assert.equal("typedline 2", lines(buf)[2])
      review:close()
    end)
  end)
end)
