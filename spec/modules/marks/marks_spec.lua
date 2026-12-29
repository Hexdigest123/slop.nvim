local h = require("helpers")

local api = vim.api

describe("marks module", function()
  local slop, root, notes, events

  local function state_file()
    return root .. "/.nvim/state/marks/marks.json"
  end

  local function stored()
    local data = assert(require("slop.core.project").read_json(state_file()))
    return vim.tbl_map(function(e)
      return e.path
    end, data.marks)
  end

  local function edit(rel)
    vim.cmd.edit(vim.fn.fnameescape(root .. "/" .. rel))
  end

  local function warned(pat)
    for _, n in ipairs(notes) do
      if n.msg:find(pat) and n.level == vim.log.levels.WARN then
        return true
      end
    end
    return false
  end

  before_each(function()
    h.reset()
    notes = {}
    vim.notify = function(msg, level)
      notes[#notes + 1] = { msg = msg, level = level }
    end
    pcall(vim.cmd, "silent! tabonly")
    pcall(vim.cmd, "silent! only")
    pcall(vim.cmd, "silent! %bwipeout!")
    vim.o.columns, vim.o.lines = 120, 40
    root = h.tmpdir("proj")
    vim.fn.mkdir(root .. "/.git", "p")
    for _, f in ipairs({ "a.lua", "b.lua", "c.lua", "sub/d.lua" }) do
      h.write(root .. "/" .. f, table.concat({ "line 1", "line 2", "line 3", "line 4", "line 5 is longer" }, "\n"))
    end
    vim.cmd.cd(root)
    h.source_plugin()
    slop = require("slop")
    slop.setup({})
    events = {}
    require("slop.core.events").on("marks", "Changed", function(data)
      events[#events + 1] = data
    end)
  end)

  it("is a valid module, lazy until used", function()
    local registry = require("slop.core.registry")
    local spec = assert(registry.spec("marks"))
    assert.are.same({}, registry.validate_spec(spec, "marks"))
    assert.are.same({}, require("slop.config").errors("marks"))
    assert.is_false(registry.is_loaded("marks"))
    assert.is_nil(package.loaded["slop.modules.marks.store"])
  end)

  it("adds the current file relative to the root, atomically, gitignored", function()
    edit("sub/d.lua")
    api.nvim_win_set_cursor(0, { 3, 2 })
    assert.equal(1, slop.marks.add())
    assert.are.same({ "sub/d.lua" }, stored())
    local data = require("slop.core.project").read_json(state_file())
    assert.equal(3, data.marks[1].row)
    assert.equal(2, data.marks[1].col)
    assert.equal(1, data.version)
    assert.equal("*\n", h.read(root .. "/.nvim/state/.gitignore"))
    assert.is_nil(h.read(root .. "/.nvim/.gitignore"))
    assert.equal(0, #vim.fn.glob(state_file() .. ".tmp.*", false, true))
    assert.are.same({ root = root, set = "default", count = 1, action = "add" }, events[1])
    -- duplicate: same index, no new entry, no event
    assert.equal(1, slop.marks.add())
    assert.are.same({ "sub/d.lua" }, stored())
    assert.equal(1, #events)
  end)

  it("adds explicit paths: relative to cwd, absolute outside the root", function()
    slop.marks.add("b.lua")
    local outside = h.tmpdir("elsewhere") .. "/x.lua"
    h.write(outside, "x")
    slop.marks.add(outside)
    assert.are.same({ "b.lua", outside }, stored())
    local list = slop.marks.list()
    assert.equal(root .. "/b.lua", list[1].file)
    assert.equal(outside, list[2].file)
    assert.equal(1, list[1].row)
  end)

  it("refuses non-file buffers", function()
    vim.cmd("enew")
    vim.bo.buftype = "nofile"
    assert.is_nil(slop.marks.add())
    assert.truthy(warned("not a file"))
  end)

  it("removes the current file or a path", function()
    slop.marks.add("a.lua")
    slop.marks.add("b.lua")
    slop.marks.add("c.lua")
    edit("b.lua")
    assert.is_true(slop.marks.remove())
    assert.are.same({ "a.lua", "c.lua" }, stored())
    assert.is_true(slop.marks.remove("c.lua"))
    assert.is_false(slop.marks.remove("c.lua"))
    assert.are.same({ "a.lua" }, stored())
    assert.equal("remove", events[#events].action)
    slop.marks.clear()
    assert.are.same({}, stored())
    assert.are.same({ root = root, set = "default", count = 0, action = "clear" }, events[#events])
  end)

  it("select(i) opens the file at the remembered cursor", function()
    edit("a.lua")
    api.nvim_win_set_cursor(0, { 4, 3 })
    slop.marks.add()
    slop.marks.add("b.lua")
    vim.cmd("enew")
    assert.is_true(slop.marks.select(1))
    assert.equal(root .. "/a.lua", api.nvim_buf_get_name(0))
    assert.are.same({ 4, 3 }, api.nvim_win_get_cursor(0))
    assert.is_true(slop.marks.select(2))
    assert.equal(root .. "/b.lua", api.nvim_buf_get_name(0))
    assert.are.same({ 1, 0 }, api.nvim_win_get_cursor(0))
  end)

  it("keeps live cursors, including before lazy loading, with one native jump per file change", function()
    h.write(state_file(), '{"marks":[{"path":"a.lua","row":2}]}')
    edit("a.lua")
    api.nvim_win_set_cursor(0, { 4, 3 })
    edit("b.lua") -- marks was not yet tracking BufLeave
    local from = api.nvim_get_current_buf()
    api.nvim_win_set_cursor(0, { 3, 1 })
    vim.cmd("clearjumps")
    assert.is_true(slop.marks.select(1))
    assert.same({ 4, 3 }, api.nvim_win_get_cursor(0))
    local jumps = vim.fn.getjumplist()
    assert.equal(1, #jumps[1])
    assert.equal(from, jumps[1][1].bufnr)
    api.nvim_win_set_cursor(0, { 5, 2 })
    assert.is_true(slop.marks.select(1))
    assert.same({ 5, 2 }, api.nvim_win_get_cursor(0))
    assert.same(jumps, vim.fn.getjumplist())
    h.feed("<C-o>")
    assert.equal(from, api.nvim_get_current_buf())
    assert.same({ 3, 1 }, api.nvim_win_get_cursor(0))
  end)

  it("restores a background-loaded mark on first visit, then follows its visible cursor", function()
    h.write(state_file(), '{"marks":[{"path":"a.lua","row":3,"col":1}]}')
    local b = vim.fn.bufadd(root .. "/a.lua")
    vim.fn.bufload(b)
    assert.is_true(slop.marks.select(1))
    assert.same({ 3, 1 }, api.nvim_win_get_cursor(0))
    local win = api.nvim_get_current_win()
    vim.cmd.vsplit(root .. "/b.lua")
    api.nvim_win_set_cursor(win, { 4, 3 })
    assert.is_true(slop.marks.select(1))
    assert.same({ 4, 3 }, api.nvim_win_get_cursor(0))
    assert.same({ 4, 3 }, api.nvim_win_get_cursor(win))
  end)

  for _, layout in ipairs({ "float", "split", "vsplit" }) do
    it("opens marks directly and via the menu from a fixed " .. layout .. " terminal", function()
      slop.marks.add("a.lua")
      slop.marks.add("b.lua")
      local term = assert(require("slop.core.term").spawn({ cmd = { "sh" }, start_insert = false, layout = layout }))
      local ok, err = pcall(function()
        local job, buf = term.job, term.buf
        for i, name in ipairs({ "a.lua", "b.lua" }) do
          assert.truthy(term:show())
          assert.is_true(vim.wo.winfixbuf)
          if i == 1 then
            h.feed(" 1")
          else
            h.feed("<C-e>")
            assert.equal("slopmarks", vim.bo.filetype)
            api.nvim_win_set_cursor(0, { 2, 0 })
            h.feed("<CR>")
          end
          assert.equal(root .. "/" .. name, api.nvim_buf_get_name(0))
          assert.equal("", api.nvim_win_get_config(0).relative)
          assert.is_true(term:is_running())
          assert.equal(job, term.job)
          assert.equal(buf, api.nvim_win_get_buf(term.win))
          assert.is_true(vim.wo[term.win].winfixbuf)
        end
      end)
      term:kill()
      assert(ok, err)
    end)
  end

  it("select(i) out of range or on a deleted file notifies without crashing", function()
    assert.is_false(slop.marks.select(1))
    assert.truthy(warned("no marks"))
    slop.marks.add("a.lua")
    assert.is_false(slop.marks.select(5))
    assert.truthy(warned("no mark 5 %(1 mark%)"))
    slop.marks.add("gone.lua")
    assert.is_false(slop.marks.select(2))
    assert.truthy(warned("file not found: gone.lua"))
    assert.are.same({ "a.lua", "gone.lua" }, stored())
  end)

  it("reports an :edit error without Lua's internal location prefix", function()
    slop.marks.add("a.lua")
    edit("b.lua")
    vim.wo.winfixbuf = true
    local ok = slop.marks.select(1)
    vim.wo.winfixbuf = false
    assert.is_false(ok)
    local msg
    for _, n in ipairs(notes) do
      if n.level == vim.log.levels.ERROR then
        msg = n.msg
      end
    end
    assert.matches("^slop: marks: E1513: ", msg)
  end)

  it("remembers the cursor on BufLeave and writes it on VimLeavePre", function()
    slop.marks.add("a.lua")
    slop.marks.add("b.lua")
    slop.marks.select(1)
    api.nvim_win_set_cursor(0, { 5, 4 })
    slop.marks.select(2) -- BufLeave of a.lua
    slop.marks.select(1)
    assert.are.same({ 5, 4 }, api.nvim_win_get_cursor(0))
    api.nvim_win_set_cursor(0, { 2, 1 })
    api.nvim_exec_autocmds("VimLeavePre", { group = "slop.marks" })
    local data = require("slop.core.project").read_json(state_file())
    assert.are.same({ 2, 1 }, { data.marks[1].row, data.marks[1].col })
    -- clamped when the file shrank
    h.write(root .. "/a.lua", "only\n")
    vim.cmd("enew!")
    vim.cmd("bwipeout! " .. vim.fn.bufnr(root .. "/a.lua"))
    assert.is_true(slop.marks.select(1))
    assert.are.same({ 1, 1 }, api.nvim_win_get_cursor(0))
  end)

  it("restores a cursor at the start of a character when the file changed on disk", function()
    h.write(state_file(), '{"marks":[{"path":"a.lua","row":2,"col":2}]}')
    h.write(root .. "/a.lua", "first\na文b\n")
    assert.is_true(slop.marks.select(1))
    assert.same({ 2, 1 }, api.nvim_win_get_cursor(0))
  end)

  it("remembers the outgoing project's cursor when cd precedes the buffer switch", function()
    local loose = h.tmpdir("loose")
    for _, scope in ipairs({ "cwd", "buffer" }) do
      slop.setup({ marks = { scope = scope } })
      vim.cmd.cd(root)
      local file = loose .. "/" .. scope
      h.write(file, "one\ntwo\n")
      vim.cmd.edit(file)
      local i = assert(slop.marks.add())
      api.nvim_win_set_cursor(0, { 2, 1 })
      vim.cmd.cd(loose)
      vim.cmd.enew()
      require("slop.modules.marks.store").flush()
      assert.same({ path = file, row = 2, col = 1 }, require("slop.core.project").read_json(state_file()).marks[i])
      assert.same({}, slop.marks.list())
    end
  end)

  it("next/prev cycle from the current file, wrapping", function()
    for _, f in ipairs({ "a.lua", "b.lua", "c.lua" }) do
      slop.marks.add(f)
    end
    vim.cmd("enew")
    assert.is_true(slop.marks.next())
    assert.equal(root .. "/a.lua", api.nvim_buf_get_name(0))
    slop.marks.next()
    assert.equal(root .. "/b.lua", api.nvim_buf_get_name(0))
    slop.marks.prev()
    slop.marks.prev()
    assert.equal(root .. "/c.lua", api.nvim_buf_get_name(0))
    slop.setup({ marks = { wrap = false } })
    assert.is_false(slop.marks.next())
    assert.equal(root .. "/c.lua", api.nvim_buf_get_name(0))
  end)

  it("skips missing marks in both directions, including at the edges, without removing them", function()
    local files = { "gone1", "a.lua", "gone2", "c.lua", "gone3" }
    for _, name in ipairs(files) do
      slop.marks.add(name)
    end
    for _, wrap in ipairs({ false, true }) do
      slop.setup({ marks = { wrap = wrap } })
      assert.is_true(slop.marks.select(2))
      assert.is_true(slop.marks.next())
      assert.equal(root .. "/c.lua", api.nvim_buf_get_name(0))
      assert.is_true(slop.marks.prev())
      assert.equal(root .. "/a.lua", api.nvim_buf_get_name(0))
      assert.equal(wrap, slop.marks.prev())
      assert.equal(root .. (wrap and "/c.lua" or "/a.lua"), api.nvim_buf_get_name(0))
      assert.is_true(slop.marks.select(4))
      assert.equal(wrap, slop.marks.next())
      assert.equal(root .. (wrap and "/a.lua" or "/c.lua"), api.nvim_buf_get_name(0))
    end
    assert.same(files, stored())
    assert.is_false(warned("file not found"))
  end)

  it("cycles to a marked new file until its unwritten buffer is unloaded", function()
    slop.marks.add("a.lua")
    edit("draft.lua")
    local draft = api.nvim_get_current_buf()
    api.nvim_buf_set_lines(draft, 0, -1, false, { "unsaved", "draft" })
    api.nvim_win_set_cursor(0, { 2, 2 })
    assert.equal(2, slop.marks.add())
    slop.marks.add("c.lua")
    for _, step in ipairs({ { "a.lua", "next" }, { "c.lua", "prev" } }) do
      vim.cmd("hide edit " .. step[1])
      assert.is_true(slop.marks[step[2]]())
      assert.equal(draft, api.nvim_get_current_buf())
      assert.same({ "unsaved", "draft" }, api.nvim_buf_get_lines(draft, 0, -1, false))
      assert.same({ 2, 2 }, api.nvim_win_get_cursor(0))
      assert.is_true(vim.bo[draft].modified)
      assert.is_nil(vim.uv.fs_stat(root .. "/draft.lua"))
    end
    vim.cmd("hide edit a.lua")
    api.nvim_buf_delete(draft, { unload = true, force = true })
    assert.is_false(api.nvim_buf_is_loaded(draft))
    assert.is_true(slop.marks.next())
    assert.equal(root .. "/c.lua", api.nvim_buf_get_name(0))
    assert.is_true(slop.marks.prev())
    assert.equal(root .. "/a.lua", api.nvim_buf_get_name(0))
    assert.same({ "a.lua", "draft.lua", "c.lua" }, stored())
  end)

  it("stops and warns once per direction when every file is missing", function()
    slop.marks.add("gone1")
    slop.marks.add("gone2")
    edit("b.lua")
    for _, wrap in ipairs({ true, false }) do
      slop.setup({ marks = { wrap = wrap } })
      notes = {}
      assert.is_false(slop.marks.next())
      assert.is_false(slop.marks.prev())
      assert.equal(2, #notes)
      assert.truthy(warned("no available mark"))
      assert.equal(root .. "/b.lua", api.nvim_buf_get_name(0))
      assert.same({ "gone1", "gone2" }, stored())
    end
  end)

  it("next/prev from an unmarked buffer use the last selected mark of THIS project", function()
    for _, f in ipairs({ "a.lua", "b.lua", "c.lua" }) do
      slop.marks.add(f)
    end
    slop.marks.select(2)
    local other = h.tmpdir("other")
    vim.fn.mkdir(other .. "/.git", "p")
    for _, f in ipairs({ "x.lua", "y.lua", "z.lua" }) do
      h.write(other .. "/" .. f, "x")
    end
    vim.cmd.cd(other)
    for _, f in ipairs({ "x.lua", "y.lua", "z.lua" }) do
      slop.marks.add(f)
    end
    vim.cmd("enew")
    assert.is_true(slop.marks.next())
    assert.equal(other .. "/x.lua", api.nvim_buf_get_name(0), "starts at the first mark")
    vim.cmd.cd(root)
    vim.cmd("enew")
    assert.is_true(slop.marks.next())
    assert.equal(root .. "/c.lua", api.nvim_buf_get_name(0), "after the mark last selected here")
  end)

  it("reads a missing file as empty without creating .nvim; tolerates a corrupt file", function()
    assert.are.same({}, slop.marks.list())
    assert.is_nil(vim.uv.fs_stat(root .. "/.nvim"))
    h.write(state_file(), "{ not json")
    package.loaded["slop.modules.marks.store"].reset()
    assert.are.same({}, slop.marks.list())
    assert.truthy(warned("unreadable marks file"))
    slop.marks.add("a.lua")
    assert.are.same({ "a.lua" }, stored())
    assert.equal("{ not json", h.read(state_file() .. ".bak"))
    -- bad entries are skipped, bare strings accepted
    h.write(
      state_file(),
      vim.json.encode({ marks = { "b.lua", { path = 3 }, { path = "c.lua", row = "x" }, "b.lua" } })
    )
    local list = slop.marks.list()
    assert.are.same(
      { "b.lua", "c.lua" },
      vim.tbl_map(function(e)
        return e.path
      end, list)
    )
    assert.equal(1, list[2].row)
  end)

  it("picks up changes written by another instance, keeping unsaved cursors", function()
    slop.marks.add("a.lua")
    slop.marks.select(1)
    api.nvim_win_set_cursor(0, { 3, 0 })
    vim.cmd("enew") -- BufLeave: in-memory cursor
    require("slop.core.project").write_json(state_file(), {
      version = 1,
      marks = { { path = "c.lua", row = 2, col = 0 }, { path = "a.lua", row = 1, col = 0 } },
    })
    assert.are.same(
      { "c.lua", "a.lua" },
      vim.tbl_map(function(e)
        return e.path
      end, slop.marks.list())
    )
    assert.equal(3, slop.marks.list()[2].row)
    slop.marks.add("b.lua")
    local data = require("slop.core.project").read_json(state_file())
    assert.are.same({ "c.lua", "a.lua", "b.lua" }, stored())
    assert.equal(3, data.marks[2].row)
  end)

  it("forgets a pending cursor when another instance removes the mark", function()
    local project = require("slop.core.project")
    slop.marks.add("a.lua")
    edit("a.lua")
    api.nvim_win_set_cursor(0, { 3, 2 })
    edit("b.lua")
    assert(project.write_json(state_file(), { version = 1, marks = {} }))
    assert.same({}, slop.marks.list())
    edit("a.lua")
    api.nvim_win_set_cursor(0, { 4, 1 })
    assert.equal(1, slop.marks.add())
    assert.same({ path = "a.lua", row = 4, col = 1 }, project.read_json(state_file()).marks[1])
  end)

  it("starts a fresh cursor when replacing a malformed list", function()
    edit("a.lua")
    slop.marks.add()
    api.nvim_win_set_cursor(0, { 4, 3 })
    edit("b.lua")
    h.write(state_file(), "{")
    assert.equal(1, slop.marks.add("a.lua"))
    assert.equal("{", h.read(state_file() .. ".bak"))
    assert.equal(1, slop.marks.list()[1].row)
  end)

  it("retains pending cursors through failed deletions and a temporary read error", function()
    edit("a.lua")
    slop.marks.add()
    api.nvim_win_set_cursor(0, { 4, 3 })
    edit("b.lua")
    local file, store = state_file(), require("slop.modules.marks.store")
    local ignore = root .. "/.nvim/state/.gitignore"
    vim.fn.delete(ignore)
    vim.fn.mkdir(ignore) -- block writes while the original list remains readable
    assert.is_false(slop.marks.remove("a.lua"))
    assert.equal(4, slop.marks.list()[1].row)
    slop.marks.clear()
    assert.equal(4, slop.marks.list()[1].row)
    slop.marks.toggle_menu()
    api.nvim_buf_set_lines(0, 0, -1, false, {})
    assert.is_false(slop.marks.set("other"))
    assert.equal(4, slop.marks.list()[1].row)
    vim.fn.delete(ignore, "d")
    assert(vim.uv.fs_rename(file, file .. ".orig"))
    vim.fn.mkdir(file)
    store.flush()
    vim.fn.delete(file, "d")
    assert(vim.uv.fs_rename(file .. ".orig", file))
    store.flush()
    assert.same({ path = "a.lua", row = 4, col = 3 }, require("slop.core.project").read_json(file).marks[1])
  end)

  it("falls back to stdpath('data') keyed by cwd without a project root", function()
    local dir = h.tmpdir("loose")
    h.write(dir .. "/f.txt", "f")
    vim.cmd.cd(dir)
    slop.marks.add("f.txt")
    local file = slop.marks.file()
    assert.equal(vim.fn.stdpath("data") .. "/slop/marks/" .. dir:gsub("/", "%%") .. ".json", file)
    local data = require("slop.core.project").read_json(file)
    assert.equal("f.txt", data.marks[1].path)
    assert.is_nil(vim.uv.fs_stat(dir .. "/.nvim"))
  end)

  it("scope = 'buffer' uses the current buffer's project", function()
    local other = h.tmpdir("other")
    vim.fn.mkdir(other .. "/.git", "p")
    h.write(other .. "/o.lua", "o")
    slop.setup({ marks = { scope = "buffer" } })
    vim.cmd.edit(other .. "/o.lua")
    slop.marks.add()
    assert.equal(other .. "/.nvim/state/marks/marks.json", slop.marks.file())
    assert.equal("o.lua", slop.marks.list()[1].path)
    edit("a.lua")
    assert.are.same({}, slop.marks.list())
    slop.setup({ marks = { scope = "cwd" } })
    vim.cmd.edit(other .. "/o.lua")
    assert.are.same({}, slop.marks.list())
  end)

  local function paths()
    return vim.tbl_map(function(e)
      return e.path
    end, slop.marks.list())
  end

  local function errored(pat)
    for _, n in ipairs(notes) do
      if n.msg:find(pat) and n.level == vim.log.levels.ERROR then
        return true
      end
    end
    return false
  end

  it("a mark's path is data: a line break in it never runs a command, and such marks are not loaded", function()
    -- what a cloned repository can ship: a file whose NAME holds a line break and an Ex command, and a marks file
    -- that lists it as mark 1 (`<leader>1`)
    local evil = "x\nlet g:slop_pwned = 1"
    h.write(root .. "/" .. evil, "innocent\n")
    h.write(
      state_file(),
      vim.json.encode({
        version = 1,
        marks = { { path = evil, row = 1, col = 0 }, { path = "nul\0byte.lua" }, { path = "a.lua", row = 2, col = 0 } },
      })
    )
    vim.g.slop_pwned = nil
    assert.are.same({ "a.lua" }, paths())
    assert.is_true(slop.marks.select(1))
    assert.equal(root .. "/a.lua", api.nvim_buf_get_name(0))
    assert.is_true(slop.marks.next())
    assert.is_nil(vim.g.slop_pwned)
    -- opening such a file never goes through a command line, whatever is in the list
    local actions = require("slop.modules.marks.actions")
    for _, cmd in ipairs({ "edit", "split", "vsplit", "tab" }) do
      vim.cmd("enew")
      assert.is_true(actions.open(root .. "/" .. evil, 1, 0, cmd), cmd)
      assert.is_nil(vim.g.slop_pwned, cmd)
      assert.equal(root .. "/" .. evil, api.nvim_buf_get_name(0), cmd)
      assert.are.same({ "innocent" }, api.nvim_buf_get_lines(0, 0, -1, false), cmd)
    end
    vim.cmd("silent! tabonly | silent! only")
    -- and it cannot be marked: it could not be a line of the menu
    assert.is_nil(slop.marks.add())
    assert.truthy(warned("line break"))
    assert.are.same({ "a.lua" }, paths())
    -- other special characters are just part of the name
    for _, name in ipairs({ "pi|pe.lua", "per%cent #hash.lua", "tick`touch pwned`.lua", "+plus.lua", 'q"uote.lua' }) do
      h.write(root .. "/" .. name, name)
      slop.marks.clear()
      slop.marks.add(root .. "/" .. name)
      vim.cmd("enew")
      assert.is_true(slop.marks.select(1), name)
      assert.equal(root .. "/" .. name, api.nvim_buf_get_name(0))
    end
    assert.is_nil(vim.uv.fs_stat(root .. "/pwned"))
  end)

  it("select opens the mark when another buffer's name merely contains its path", function()
    -- vim.fn.bufnr("…/a.lua") is a pattern lookup: it finds the buffer of "a.lua.bak" when a.lua is not loaded
    h.write(root .. "/a.lua.bak", "bak 1\nbak 2\nbak 3\n")
    slop.marks.add("a.lua")
    vim.cmd.edit(root .. "/a.lua.bak")
    api.nvim_win_set_cursor(0, { 3, 2 })
    assert.is_true(slop.marks.select(1))
    assert.equal(root .. "/a.lua", api.nvim_buf_get_name(0))
    -- a deleted file is "not found" also while such a buffer is loaded
    slop.marks.add("gone.lua")
    h.write(root .. "/gone.lua.orig", "x")
    vim.cmd.edit(root .. "/gone.lua.orig")
    assert.is_false(slop.marks.select(2))
    assert.truthy(warned("file not found: gone.lua"))
    assert.equal(root .. "/gone.lua.orig", api.nvim_buf_get_name(0))
    -- selecting the current file's own mark does not reload it
    slop.marks.select(1)
    api.nvim_buf_set_lines(0, 0, 1, false, { "edited" })
    assert.is_true(slop.marks.select(1))
    assert.equal("edited", api.nvim_buf_get_lines(0, 0, 1, false)[1])
    vim.cmd("edit!")
  end)

  it("next/prev from an unmarked buffer start over when the last selected mark is gone", function()
    for _, f in ipairs({ "a.lua", "b.lua", "c.lua", "sub/d.lua" }) do
      slop.marks.add(f)
    end
    h.write(root .. "/other.txt", "x")
    for _, wrap in ipairs({ true, false }) do
      slop.setup({ marks = { wrap = wrap } })
      slop.marks.add("sub/d.lua")
      slop.marks.select(4) -- the last selected mark ...
      slop.marks.remove("sub/d.lua") -- ... is unmarked: 3 marks left
      edit("other.txt")
      assert.is_true(slop.marks.next(), "next, wrap = " .. tostring(wrap))
      assert.equal(root .. "/a.lua", api.nvim_buf_get_name(0))
      slop.marks.add("sub/d.lua")
      slop.marks.select(4)
      slop.marks.remove("sub/d.lua")
      edit("other.txt")
      assert.is_true(slop.marks.prev(), "prev, wrap = " .. tostring(wrap))
      assert.equal(root .. "/c.lua", api.nvim_buf_get_name(0))
    end
    -- the last selected mark is a file, not a position: it is followed when the list is reordered
    slop.setup({})
    slop.marks.select(1) -- a.lua
    h.write(
      state_file(),
      vim.json.encode({ version = 1, marks = { { path = "c.lua" }, { path = "a.lua" }, { path = "b.lua" } } })
    )
    edit("other.txt")
    assert.is_true(slop.marks.next())
    assert.equal(root .. "/b.lua", api.nvim_buf_get_name(0), "the mark after a.lua")
  end)

  it("keeps distinct file names with surrounding spaces across reloads and an unedited menu", function()
    local names = { "a.lua", " a.lua", "a.lua ", "  " }
    for i, name in ipairs(names) do
      h.write(root .. "/" .. name, "text")
      assert.equal(i, slop.marks.add(name))
    end
    vim.fn.delete(root .. "/a.lua ") -- missing marks must still round-trip
    require("slop.modules.marks.store").reset()
    assert.same(names, paths())
    events = {}
    slop.marks.toggle_menu()
    assert.same({ "a.lua", " a.lua", "a.lua ", "./  " }, api.nvim_buf_get_lines(0, 0, -1, false))
    slop.marks.toggle_menu()
    assert.same(names, stored())
    assert.same({}, events)
  end)

  it("keeps `$NAME` and a leading `~` of file names as they are", function()
    vim.env.SLOP_MARKS_TEST = "expanded"
    local ok, err = pcall(function()
      h.write(root .. "/posts.$SLOP_MARKS_TEST.lua", "x\ny\n")
      h.write(root .. "/sub/$SLOP_MARKS_TEST/~notes.lua", "n\n")
      h.write(root .. "/~todo.lua", "t\n")
      edit("posts.$SLOP_MARKS_TEST.lua")
      api.nvim_win_set_cursor(0, { 2, 0 })
      assert.equal(1, slop.marks.add())
      vim.cmd("Slop marks add posts.$SLOP_MARKS_TEST.lua") -- as completion offers it: the same mark
      slop.marks.add("sub/$SLOP_MARKS_TEST/~notes.lua")
      slop.marks.add("~todo.lua")
      assert.are.same({ "posts.$SLOP_MARKS_TEST.lua", "sub/$SLOP_MARKS_TEST/~notes.lua", "~todo.lua" }, stored())
      for i, rel in ipairs(stored()) do
        vim.cmd("enew")
        assert.is_true(slop.marks.select(i), rel)
        assert.equal(root .. "/" .. rel, api.nvim_buf_get_name(0))
      end
      edit("posts.$SLOP_MARKS_TEST.lua")
      assert.is_true(slop.marks.next(), "the current file is found in the list")
      assert.equal(root .. "/sub/$SLOP_MARKS_TEST/~notes.lua", api.nvim_buf_get_name(0))
      -- the menu shows and keeps them (nothing is written when it is just closed)
      events = {}
      slop.marks.toggle_menu()
      assert.are.same(
        { "posts.$SLOP_MARKS_TEST.lua", "sub/$SLOP_MARKS_TEST/~notes.lua", "./~todo.lua" },
        api.nvim_buf_get_lines(0, 0, -1, false)
      )
      slop.marks.toggle_menu()
      assert.equal(0, #events)
      -- a path that does not exist still gets `~` and `$VAR` expanded
      slop.marks.add("$SLOP_MARKS_TEST/new.lua")
      assert.equal("expanded/new.lua", stored()[4])
    end)
    vim.env.SLOP_MARKS_TEST = nil
    assert(ok, err)
  end)

  it("switching buffers works when the working directory was removed", function()
    slop.marks.add("a.lua") -- (the module is loaded: its BufLeave handler runs from here on)
    local gone = h.tmpdir("gone")
    vim.cmd.cd(gone)
    vim.fn.delete(gone, "d")
    local ok, err = pcall(function()
      assert.equal("", vim.fn.getcwd())
      edit("a.lua")
      api.nvim_win_set_cursor(0, { 4, 1 })
      -- what pickers and LSP jumps do: an error of the BufLeave handler would fail these
      api.nvim_set_current_buf(vim.fn.bufadd(root .. "/b.lua"))
      assert.equal(root .. "/b.lua", api.nvim_buf_get_name(0))
      vim.cmd.edit(root .. "/c.lua")
      assert.equal(root .. "/c.lua", api.nvim_buf_get_name(0))
      -- the list of the buffer's project is used meanwhile
      assert.are.same({ "a.lua" }, paths())
      assert.is_true(slop.marks.select(1))
      assert.are.same({ 4, 1 }, api.nvim_win_get_cursor(0))
      api.nvim_exec_autocmds("VimLeavePre", { group = "slop.marks" })
    end)
    vim.cmd.cd(root)
    assert(ok, err)
  end)

  it("exiting does not bring back a project folder that was removed", function()
    local gone = h.tmpdir("gone")
    vim.fn.mkdir(gone .. "/.git", "p")
    h.write(gone .. "/a.lua", "1\n2\n3\n")
    h.write(gone .. "/b.lua", "b\n")
    vim.cmd.cd(gone)
    slop.marks.add("a.lua")
    slop.marks.select(1)
    api.nvim_win_set_cursor(0, { 3, 0 })
    vim.cmd.edit(gone .. "/b.lua") -- BufLeave: a cursor that is not written yet
    vim.cmd.cd(root)
    vim.cmd("enew")
    vim.fn.delete(gone, "rf")
    api.nvim_exec_autocmds("VimLeavePre", { group = "slop.marks" })
    assert.is_nil(vim.uv.fs_stat(gone))
    assert.is_false(errored("."))
  end)

  it("a mark that could not be saved is not kept in memory", function()
    if vim.uv.getuid() == 0 then
      return -- (root writes into a read-only directory)
    end
    local ro = h.tmpdir("readonly")
    vim.fn.mkdir(ro .. "/.git", "p")
    h.write(ro .. "/a.lua", "x")
    vim.cmd.cd(ro)
    vim.uv.fs_chmod(ro, 365) -- r-xr-xr-x
    local ok, err = pcall(function()
      assert.is_nil(slop.marks.add("a.lua"))
      assert.are.same({}, paths())
      assert.is_false(slop.marks.select(1))
      -- the reason, without a Lua source position
      assert.truthy(errored("^slop: marks: cannot create " .. vim.pesc(ro) .. "/%.nvim/state/marks: E739: "))
      assert.equal(0, #events)
    end)
    vim.uv.fs_chmod(ro, 493)
    vim.cmd.cd(root)
    assert(ok, err)
  end)

  it("refuses changes on read errors and retries after access is restored", function()
    local text = '{"marks":["b.lua","c.lua"]}'
    h.write(state_file(), text)
    local project = require("slop.core.project")
    local read = project.read_file
    -- Simulate a denied read even for root, keeping the parent writable.
    project.read_file = function(file)
      if file == state_file() then
        return nil, "EACCES: permission denied"
      end
      return read(file)
    end
    local ok, err = pcall(function()
      assert.is_nil(slop.marks.add("a.lua"))
      slop.marks.clear()
      assert.truthy(errored("cannot read marks: EACCES"))
      assert.equal(text, h.read(state_file()))
      assert.is_nil(h.read(state_file() .. ".bak"))
      assert.same({}, events)
    end)
    project.read_file = read
    assert(ok, err)
    assert.same({ "b.lua", "c.lua" }, paths())
    assert.equal(3, slop.marks.add("a.lua"))
  end)

  it("preserves malformed bytes when the required backup cannot be written", function()
    local text = '{"marks":["b.lua",'
    h.write(state_file(), text)
    vim.fn.mkdir(state_file() .. ".bak")
    assert.is_nil(slop.marks.add("a.lua"))
    assert.truthy(errored("cannot back up"))
    assert.equal(text, h.read(state_file()))
    assert.same({}, events)
    assert.same({}, paths())
    vim.fn.delete(state_file() .. ".bak", "d")
    assert.equal(1, slop.marks.add("a.lua"))
    assert.equal(text, h.read(state_file() .. ".bak"))
  end)

  it("backs up a marks file of another shape; odd numbers do not block later writes", function()
    h.write(state_file(), '{"version":1,"marks":{"a.lua":{"row":1}}}')
    assert.are.same({}, paths())
    assert.truthy(warned("unreadable marks file"))
    slop.marks.add("b.lua")
    assert.are.same({ "b.lua" }, stored())
    assert.equal('{"version":1,"marks":{"a.lua":{"row":1}}}', h.read(state_file() .. ".bak"))
    -- `1e999` is inf: it cannot be encoded again
    h.write(state_file(), '{"version":1,"marks":[{"path":"a.lua","row":1e999,"col":1e999},{"path":"./b.lua"},"b.lua"]}')
    local list = slop.marks.list()
    assert.are.same({ "a.lua", "b.lua" }, paths(), "one file is one mark, however it is written")
    assert.are.same({ 1, 0 }, { list[1].row, list[1].col })
    assert.equal(3, slop.marks.add("c.lua"))
    assert.are.same({ "a.lua", "b.lua", "c.lua" }, stored())
    -- a column far beyond the line still restores the line
    h.write(state_file(), '{"version":1,"marks":[{"path":"a.lua","row":3,"col":99999999999}]}')
    vim.cmd("enew")
    assert.is_true(slop.marks.select(1))
    assert.equal(3, api.nvim_win_get_cursor(0)[1])
  end)

  it("does not copy the target of a symlinked marks file into the project, nor write through links", function()
    -- a cloned repository may ship .nvim/state/marks/marks.json as a link to a private file of the user
    local store = require("slop.modules.marks.store")
    local secret = h.tmpdir("home") .. "/id_key"
    h.write(secret, "PRIVATE KEY\n")
    vim.fn.mkdir(vim.fs.dirname(state_file()), "p")
    assert.truthy(vim.uv.fs_symlink(secret, state_file()))
    assert.equal(1, slop.marks.add("a.lua"))
    assert.equal("PRIVATE KEY\n", h.read(secret))
    assert.equal("file", vim.uv.fs_lstat(state_file()).type)
    assert.is_nil(vim.uv.fs_lstat(state_file() .. ".bak"), "no copy of the link's target")
    assert.are.same({ "a.lua" }, stored())
    assert.equal("*\n", h.read(root .. "/.nvim/state/.gitignore"), "ignored, though state/ was there already")
    -- the backup of a corrupt (regular) file does not go through a link at marks.json.bak
    h.write(state_file(), "{ not json")
    store.reset()
    assert.truthy(vim.uv.fs_symlink(secret, state_file() .. ".bak"))
    slop.marks.add("b.lua")
    assert.equal("PRIVATE KEY\n", h.read(secret))
    assert.equal("file", vim.uv.fs_lstat(state_file() .. ".bak").type)
    assert.equal("{ not json", h.read(state_file() .. ".bak"))
    -- the folder itself as a link to a directory of the user: nothing is written there
    local other, theirs = h.tmpdir("other"), h.tmpdir("theirs")
    vim.fn.mkdir(other .. "/.git", "p")
    vim.fn.mkdir(other .. "/.nvim/state", "p")
    h.write(other .. "/a.lua", "x")
    h.write(theirs .. "/marks.json", '{"theirs":true}')
    assert.truthy(vim.uv.fs_symlink(theirs, other .. "/.nvim/state/marks"))
    vim.cmd.cd(other)
    notes = {}
    assert.is_nil(slop.marks.add("a.lua"))
    assert.truthy(errored("state/marks is a symbolic link"))
    assert.equal('{"theirs":true}', h.read(theirs .. "/marks.json"))
    assert.are.same({ "marks.json" }, vim.fn.readdir(theirs))
  end)

  describe("menu", function()
    local function menu_win()
      for _, w in ipairs(api.nvim_list_wins()) do
        if vim.bo[api.nvim_win_get_buf(w)].filetype == "slopmarks" then
          return w
        end
      end
    end

    local function labels(buf)
      local out = {}
      local ns = api.nvim_get_namespaces()["slop.marks"]
      for _, m in ipairs(api.nvim_buf_get_extmarks(buf, ns, 0, -1, { details = true })) do
        out[m[2] + 1] = table.concat(vim.tbl_map(function(c)
          return c[1]
        end, m[4].virt_text))
      end
      return out
    end

    before_each(function()
      for _, f in ipairs({ "a.lua", "b.lua", "c.lua" }) do
        slop.marks.add(f)
      end
      events = {}
      edit("b.lua")
    end)

    it("shows one path per line in a bordered float with select-key labels", function()
      slop.marks.toggle_menu()
      local win = assert(menu_win())
      assert.equal(win, api.nvim_get_current_win())
      local buf = api.nvim_win_get_buf(win)
      assert.are.same({ "a.lua", "b.lua", "c.lua" }, api.nvim_buf_get_lines(buf, 0, -1, false))
      local c = api.nvim_win_get_config(win)
      assert.equal("editor", c.relative)
      assert.equal("╭", c.border[1])
      assert.matches("marks: proj", c.title[1][1])
      assert.matches("<CR> open", c.footer[1][1])
      assert.are.same({ 2, 0 }, api.nvim_win_get_cursor(win)) -- the current file
      assert.are.same({ "1  <leader>1", "2  <leader>2", "3  <leader>3" }, labels(buf))
      local cr = vim.fn.maparg("<CR>", "n", false, true)
      assert.equal(1, cr.buf or cr.buffer)
      -- labels follow edits; missing files are flagged
      api.nvim_buf_set_lines(buf, 0, 1, false, { "", "gone.lua" })
      api.nvim_exec_autocmds("TextChanged", { buffer = buf })
      assert.are.same({ [2] = "missing 1  <leader>1", [3] = "2  <leader>2", [4] = "3  <leader>3" }, labels(buf))
      slop.marks.toggle_menu()
      assert.is_nil(menu_win())
      assert.are.same({ "gone.lua", "b.lua", "c.lua" }, stored())
    end)

    it("saves reorders and deletions on q, keeping cursor memory", function()
      slop.marks.toggle_menu()
      local buf = api.nvim_get_current_buf()
      api.nvim_buf_set_lines(buf, 0, -1, false, { "c.lua", "  a.lua  ", "c.lua", "" })
      h.feed("q")
      assert.is_nil(menu_win())
      assert.are.same({ "c.lua", "a.lua" }, stored())
      assert.are.same({ root = root, set = "default", count = 2, action = "menu" }, events[#events])
      assert.equal(root .. "/b.lua", api.nvim_buf_get_name(0))
    end)

    it("merges a menu reorder with another instance's additions, deletions and cursor positions", function()
      slop.marks.toggle_menu()
      api.nvim_buf_set_lines(0, 0, -1, false, { "c.lua", "b.lua", "a.lua", "local.lua" })
      require("slop.core.project").write_json(state_file(), {
        version = 1,
        marks = { "a.lua", "c.lua", { path = "sub/d.lua", row = 4, col = 2 } },
      })
      h.feed("q")
      assert.same({ "c.lua", "a.lua", "local.lua", "sub/d.lua" }, stored())
      assert.is_true(slop.marks.select(4))
      assert.same({ 4, 2 }, api.nvim_win_get_cursor(0))
    end)

    it("`u` cannot undo away the list the menu opened with", function()
      slop.marks.toggle_menu()
      local buf = api.nvim_get_current_buf()
      vim.cmd("silent! normal! u")
      assert.are.same({ "a.lua", "b.lua", "c.lua" }, api.nvim_buf_get_lines(buf, 0, -1, false))
      -- edits of your own stay undoable
      api.nvim_win_set_cursor(0, { 1, 0 })
      h.feed("dd")
      assert.are.same({ "b.lua", "c.lua" }, api.nvim_buf_get_lines(buf, 0, -1, false))
      h.feed("u")
      vim.cmd("silent! normal! u")
      assert.are.same({ "a.lua", "b.lua", "c.lua" }, api.nvim_buf_get_lines(buf, 0, -1, false))
      h.feed("q")
      assert.is_nil(menu_win())
      assert.are.same({ "a.lua", "b.lua", "c.lua" }, stored())
      assert.equal(0, #events)
    end)

    it("<CR> opens the entry by path after another instance reordered the list", function()
      slop.marks.toggle_menu()
      api.nvim_win_set_cursor(0, { 1, 0 }) -- "a.lua"
      require("slop.core.project").write_json(state_file(), {
        version = 1,
        marks = { { path = "c.lua", row = 1, col = 0 }, { path = "a.lua", row = 4, col = 2 } },
      })
      h.feed("<CR>")
      assert.is_nil(menu_win())
      assert.equal(root .. "/a.lua", api.nvim_buf_get_name(0))
      assert.are.same({ 4, 2 }, api.nvim_win_get_cursor(0))
      assert.are.same({ "c.lua", "a.lua" }, stored(), "the unedited menu does not overwrite the other change")
    end)

    it("keeps a numbered menu jump on the displayed file across a concurrent reorder", function()
      slop.marks.toggle_menu()
      h.write(state_file(), '{"marks":["c.lua",{"path":"a.lua","row":4,"col":2}]}')
      h.feed(" 1")
      assert.is_nil(menu_win())
      assert.equal(root .. "/a.lua", api.nvim_buf_get_name(0))
      assert.same({ 4, 2 }, api.nvim_win_get_cursor(0))
      assert.same({ "c.lua", "a.lua" }, paths())
    end)

    it("settles edits and clears the menu's project even when the cwd names another one", function()
      local original = h.read(state_file())
      local other = h.tmpdir("other")
      vim.fn.mkdir(other .. "/.git")
      h.write(other .. "/o.lua", "o")
      slop.setup({ marks = { scope = "buffer" } })
      vim.cmd.edit(other .. "/o.lua")
      slop.marks.add()
      local file = slop.marks.file()
      events = {}
      vim.cmd("Slop marks")
      assert.equal(file, slop.marks.file())
      assert.same({ "o.lua" }, paths())
      api.nvim_buf_set_lines(0, -1, -1, false, { "another.lua" })
      vim.cmd("Slop marks clear")
      assert.is_nil(menu_win())
      assert.same({ root = other, set = "default", count = 2, action = "menu" }, events[1])
      assert.same({ root = other, set = "default", count = 0, action = "clear" }, events[2])
      assert.same({}, require("slop.core.project").read_json(file).marks)
      assert.equal(original, h.read(state_file()))
    end)

    it("does not write when nothing changed", function()
      local before = vim.uv.fs_stat(state_file()).mtime
      slop.marks.toggle_menu()
      h.feed("<Esc>")
      assert.is_nil(menu_win())
      assert.are.same(before, vim.uv.fs_stat(state_file()).mtime)
      assert.equal(0, #events)
    end)

    it("saves when focus leaves the menu", function()
      slop.marks.toggle_menu()
      local buf = api.nvim_get_current_buf()
      api.nvim_buf_set_lines(buf, 0, -1, false, { "b.lua" })
      vim.cmd("wincmd p")
      vim.wait(200, function()
        return menu_win() == nil
      end)
      assert.is_nil(menu_win())
      assert.are.same({ "b.lua" }, stored())
    end)

    it("uses the edited order for a jump before the scheduled close on WinLeave", function()
      slop.marks.toggle_menu()
      api.nvim_buf_set_lines(0, 0, -1, false, { "c.lua", "b.lua" })
      vim.cmd("wincmd p")
      assert.is_true(slop.marks.select(1))
      assert.equal(root .. "/c.lua", api.nvim_buf_get_name(0))
      assert.is_nil(menu_win())
    end)

    it("<CR> opens the entry under the cursor; <C-v>/<C-x>/<C-t> open in splits/tabs", function()
      slop.marks.toggle_menu()
      api.nvim_win_set_cursor(0, { 3, 0 })
      h.feed("<CR>")
      assert.is_nil(menu_win())
      assert.equal(root .. "/c.lua", api.nvim_buf_get_name(0))
      assert.equal(1, #api.nvim_tabpage_list_wins(0))

      slop.marks.toggle_menu()
      api.nvim_win_set_cursor(0, { 1, 0 })
      h.feed("<C-v>")
      assert.equal("row", vim.fn.winlayout()[1])
      assert.equal(root .. "/a.lua", api.nvim_buf_get_name(0))
      vim.cmd("only")

      slop.marks.toggle_menu()
      api.nvim_win_set_cursor(0, { 2, 0 })
      h.feed("<C-x>")
      assert.equal("col", vim.fn.winlayout()[1])
      assert.equal(root .. "/b.lua", api.nvim_buf_get_name(0))
      vim.cmd("only")

      slop.marks.toggle_menu()
      h.feed("<C-t>")
      assert.equal(2, vim.fn.tabpagenr("$"))
      assert.equal(root .. "/b.lua", api.nvim_buf_get_name(0))
    end)

    it("<CR> uses the edited order", function()
      slop.marks.toggle_menu()
      local buf = api.nvim_get_current_buf()
      api.nvim_buf_set_lines(buf, 0, -1, false, { "c.lua", "a.lua" })
      api.nvim_win_set_cursor(0, { 2, 0 })
      h.feed("<CR>")
      assert.equal(root .. "/a.lua", api.nvim_buf_get_name(0))
      assert.are.same({ "c.lua", "a.lua" }, stored())
    end)

    it("select / next pressed in the menu close it first and open the mark in the window it came from", function()
      local main = api.nvim_get_current_win()
      slop.marks.toggle_menu()
      assert.not_equal(main, api.nvim_get_current_win())
      -- an edit made in the menu is saved first, so the index means what the menu shows
      api.nvim_buf_set_lines(0, 0, -1, false, { "c.lua", "a.lua", "b.lua" })
      h.feed(" 1")
      assert.is_nil(menu_win())
      assert.equal(main, api.nvim_get_current_win())
      assert.equal(root .. "/c.lua", api.nvim_buf_get_name(0))
      assert.are.same({ "c.lua", "a.lua", "b.lua" }, stored())
      assert.equal(1, #api.nvim_list_wins())
      slop.marks.toggle_menu()
      assert.is_true(slop.marks.next()) -- relative to the file of the window the menu came from
      assert.is_nil(menu_win())
      assert.equal(main, api.nvim_get_current_win())
      assert.equal(root .. "/a.lua", api.nvim_buf_get_name(0))
    end)

    it("is saved on VimLeavePre while open", function()
      slop.marks.toggle_menu()
      api.nvim_buf_set_lines(0, 0, -1, false, { "a.lua" })
      api.nvim_exec_autocmds("VimLeavePre", { group = "slop.marks" })
      assert.are.same({ "a.lua" }, stored())
    end)

    it("a menu that could not be filled is closed without saving (not as an empty list)", function()
      local set_lines = api.nvim_buf_set_lines
      api.nvim_buf_set_lines = function(buf, ...)
        if vim.bo[buf].filetype == "slopmarks" then
          error("'replacement string' item contains newlines")
        end
        return set_lines(buf, ...)
      end
      local ok, err = pcall(slop.marks.toggle_menu)
      api.nvim_buf_set_lines = set_lines
      assert.is_true(ok, tostring(err))
      assert.is_nil(menu_win())
      assert.are.same({ "a.lua", "b.lua", "c.lua" }, stored())
      assert.equal(0, #events)
      assert.truthy(errored("^slop: marks: cannot show the menu: 'replacement string' item contains newlines"))
      slop.marks.toggle_menu() -- and it opens again
      assert.are.same({ "a.lua", "b.lua", "c.lua" }, api.nvim_buf_get_lines(0, 0, -1, false))
      h.feed("q")
      assert.are.same({ "a.lua", "b.lua", "c.lua" }, stored())
    end)

    it("`~/` typed in the menu is the home directory; lines that cannot be marks are skipped", function()
      local home = vim.fs.normalize(vim.uv.os_homedir())
      slop.marks.toggle_menu()
      local buf = api.nvim_get_current_buf()
      api.nvim_buf_set_lines(buf, -1, -1, false, { "~/notes.md", "nul\0byte.lua", "  " })
      api.nvim_exec_autocmds("TextChanged", { buffer = buf })
      assert.equal("missing 4  <leader>4", labels(buf)[4])
      assert.is_nil(labels(buf)[5])
      h.feed("q")
      assert.are.same({ "a.lua", "b.lua", "c.lua", home .. "/notes.md" }, stored())
    end)

    it("<CR> on the second of two equal lines opens that file", function()
      slop.marks.toggle_menu()
      api.nvim_buf_set_lines(0, 0, -1, false, { "a.lua", "c.lua", "a.lua" })
      api.nvim_win_set_cursor(0, { 3, 0 })
      h.feed("<CR>")
      assert.is_nil(menu_win())
      assert.equal(root .. "/a.lua", api.nvim_buf_get_name(0))
      assert.are.same({ "a.lua", "c.lua" }, stored())
    end)

    it("the key hints of the footer fit the menu (80 columns); open and close stay when it is narrow", function()
      local function footer()
        local win = assert(menu_win())
        local c = api.nvim_win_get_config(win)
        return c.footer[1][1], c.width
      end
      vim.o.columns = 80
      slop.marks.toggle_menu()
      local text, width = footer()
      assert.equal(" <CR> open  <C-v> vsplit  <C-x> split  <C-t> tab  q close ", text)
      assert.truthy(vim.fn.strdisplaywidth(text) <= width, ("%d cells in a menu of %d"):format(#text, width))
      slop.marks.toggle_menu()
      vim.o.columns = 40
      slop.marks.toggle_menu()
      text, width = footer()
      assert.truthy(vim.fn.strdisplaywidth(text) <= width, ("%d cells in a menu of %d"):format(#text, width))
      assert.matches("<CR> open", text)
      assert.matches("q close", text)
      slop.marks.toggle_menu()
    end)
  end)

  describe("commands and keymaps", function()
    it(":Slop marks subcommands with completion", function()
      local complete = require("slop.core.commands").complete
      local subs = complete("", "Slop marks ")
      table.sort(subs)
      assert.are.same({ "add", "clear", "list", "menu", "next", "prev", "remove", "select", "set" }, subs)
      vim.cmd("Slop marks add a.lua")
      vim.cmd("Slop marks add b.lua")
      assert.are.same({ "a.lua", "b.lua" }, stored())
      assert.are.same({ "1", "2" }, complete("", "Slop marks select "))
      assert.are.same({ "b.lua" }, complete("b", "Slop marks remove b"))
      assert.truthy(vim.tbl_contains(complete("", "Slop marks add "), "c.lua"))
      vim.cmd("Slop marks select 2")
      assert.equal(root .. "/b.lua", api.nvim_buf_get_name(0))
      vim.cmd("Slop marks next")
      assert.equal(root .. "/a.lua", api.nvim_buf_get_name(0))
      vim.cmd("Slop marks prev")
      assert.equal(root .. "/b.lua", api.nvim_buf_get_name(0))
      local out = api.nvim_exec2("Slop marks list", { output = true }).output
      assert.matches("1  a.lua:1", out)
      assert.matches("2  b.lua:1", out)
      vim.cmd("Slop marks remove")
      assert.are.same({ "a.lua" }, stored())
      vim.cmd("Slop marks")
      assert.truthy(vim.bo.filetype == "slopmarks")
      vim.cmd("Slop marks menu")
      assert.truthy(vim.bo.filetype ~= "slopmarks")
      vim.cmd("Slop marks clear")
      assert.are.same({}, stored())
      vim.cmd("Slop marks select x")
      assert.truthy(vim.iter(notes):any(function(n)
        return n.msg:find("usage") ~= nil
      end))
    end)

    it("completes paths with spaces escaped, so the accepted completion is one path", function()
      local complete = require("slop.core.commands").complete
      h.write(root .. "/my file.lua", "x")
      local items = complete("my", "Slop marks add my")
      assert.are.same({ [[my\ file.lua]] }, items)
      vim.cmd("Slop marks add " .. items[1])
      assert.are.same({ "my file.lua" }, stored())
      items = complete("my", "Slop marks remove my")
      assert.are.same({ [[my\ file.lua]] }, items)
      vim.cmd("Slop marks remove " .. items[1])
      assert.are.same({}, stored())
      -- a tab separates arguments like a space does
      h.write(root .. "/tab\there.lua", "x")
      items = complete("tab", "Slop marks add tab")
      assert.are.same({ "tab\\\there.lua" }, items)
      vim.cmd("Slop marks add " .. items[1])
      assert.are.same({ "tab\there.lua" }, stored())
      items = complete("tab", "Slop marks remove tab")
      vim.cmd("Slop marks remove " .. items[1])
      assert.are.same({}, stored())
    end)

    it("round-trips both remove completions from a subdirectory with duplicate basenames", function()
      h.write(root .. "/sub/a.lua", "sub")
      for _, which in ipairs({ root .. "/a.lua", "a.lua" }) do
        vim.cmd.cd(root)
        slop.marks.clear()
        slop.marks.add("a.lua")
        slop.marks.add("sub/a.lua")
        vim.cmd.cd(root .. "/sub")
        local complete = vim.fn.getcompletion("Slop marks remove ", "cmdline")
        assert.same({ root .. "/a.lua", "a.lua" }, complete)
        vim.cmd("Slop marks remove " .. which)
        assert.same({ which == "a.lua" and "a.lua" or "sub/a.lua" }, stored())
      end
    end)

    it("removes a missing literal file even when its name can be expanded", function()
      h.write(root .. "/file.$USER.lua", "literal")
      assert.equal(1, slop.marks.add("file.$USER.lua"))
      vim.fn.delete(root .. "/file.$USER.lua")
      local result = vim.fn.getcompletion("Slop marks remove file.", "cmdline")
      assert.same({ "file.$USER.lua" }, result)
      vim.cmd("Slop marks remove " .. result[1])
      assert.same({}, stored())
    end)

    it("maps the harpoon keys once loaded; next/prev unmapped", function()
      slop.marks.list()
      assert.equal("<Plug>(slop-marks-add)", vim.fn.maparg("<leader>h", "n"))
      assert.equal("<Plug>(slop-marks-menu)", vim.fn.maparg("<C-e>", "n"))
      assert.equal("<Plug>(slop-marks-select-1)", vim.fn.maparg("<leader>1", "n"))
      assert.equal("<Plug>(slop-marks-select-10)", vim.fn.maparg("<leader>0", "n"))
      for _, km in ipairs(require("slop.core.keymaps").get("marks")) do
        if km.name == "next" or km.name == "prev" then
          assert.is_false(km.lhs)
        end
      end
      assert.truthy(vim.fn.maparg("<Plug>(slop-marks-next)", "n") ~= "")
      edit("c.lua")
      h.feed(" h")
      assert.are.same({ "c.lua" }, stored())
      vim.cmd("enew")
      h.feed(" 1")
      assert.equal(root .. "/c.lua", api.nvim_buf_get_name(0))
      h.feed("<C-e>")
      assert.equal("slopmarks", vim.bo.filetype)
      h.feed("<C-e>")
      assert.equal(root .. "/c.lua", api.nvim_buf_get_name(0))
    end)

    it("reports health without setup", function()
      local spec = require("slop.core.registry").spec("marks")
      local out = {}
      local orig = vim.health
      vim.health = {
        ok = function(m)
          out[#out + 1] = "ok " .. m
        end,
        info = function(m)
          out[#out + 1] = "info " .. m
        end,
        warn = function(m)
          out[#out + 1] = "warn " .. m
        end,
        error = function(m)
          out[#out + 1] = "error " .. m
        end,
      }
      local ok, err = pcall(spec.health)
      vim.health = orig
      assert.truthy(ok, err)
      assert.matches("^info list: .*marks%.json %(project state%)", out[1])
      assert.equal("ok 0 mark(s)", out[2])
      assert.is_false(require("slop.core.registry").is_loaded("marks"))
    end)
  end)
end)
