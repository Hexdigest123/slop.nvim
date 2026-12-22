local h = require("helpers")
local api = vim.api

describe("mark sets", function()
  local root, dir, slop, marks, events, notes, select_ui

  local function project()
    local path = h.tmpdir("sets")
    vim.fn.mkdir(path .. "/.git")
    for _, name in ipairs({ "a.lua", "b.lua", "c.lua" }) do
      h.write(path .. "/" .. name, "one\ntwo\nthree\nfour")
    end
    return path
  end

  local function paths()
    return vim.tbl_map(function(e)
      return e.path
    end, marks.list())
  end

  before_each(function()
    h.reset()
    vim.cmd("silent! only")
    vim.cmd("silent! %bwipeout!")
    root = project()
    dir = root .. "/.nvim/state/marks/"
    vim.cmd.cd(root)
    events, notes = {}, {}
    vim.notify = function(msg, level)
      notes[#notes + 1] = { msg = msg, level = level }
    end
    select_ui = vim.ui.select
    h.source_plugin()
    slop = require("slop")
    slop.setup({})
    marks = slop.marks
    require("slop.core.events").on("marks", "Changed", function(data)
      events[#events + 1] = data
    end)
  end)

  after_each(function()
    vim.ui.select = select_ui
  end)

  it("preserves the original file and persists named and empty sets across reloads", function()
    local original = '{"marks":[{"path":"a.lua","row":3,"col":1}]}'
    h.write(dir .. "marks.json", original)
    h.write(root .. "/.nvim/.gitignore", "manual\n")
    assert.equal("default", marks.current_set())
    assert.same({ "default" }, marks.sets())
    assert.equal(dir .. "marks.json", marks.file())
    assert.is_nil(h.read(dir .. "marks-sets.json"))
    vim.cmd("Slop marks set review-2")
    assert.equal("review-2", marks.current_set())
    assert.same({ root = root, set = "review-2", action = "set", count = 0 }, events[1])
    assert.same({}, paths())
    assert.equal(dir .. "marks-set-review-2.json", marks.file())
    assert.equal(1, marks.add("b.lua"))
    local saved = h.read(marks.file())
    assert.is_true(marks.set("next_task"))
    assert.is_nil(h.read(marks.file()))
    require("slop.modules.marks.store").reset()
    assert.equal("next_task", marks.current_set())
    assert.same({ "default", "review-2", "next_task" }, marks.sets())
    assert.same({ "review-2" }, vim.fn.getcompletion("Slop marks set r", "cmdline"))
    assert.is_true(marks.set("review-2"))
    assert.equal(saved, h.read(marks.file()))
    assert.same({ "b.lua" }, paths())
    marks.clear()
    assert.same({}, paths())
    assert.equal(original, h.read(dir .. "marks.json"))
    assert.equal("manual\n", h.read(root .. "/.nvim/.gitignore"))
    assert.equal("*\n", h.read(root .. "/.nvim/state/.gitignore"))
    vim.cmd("Slop marks set default")
    assert.equal(dir .. "marks.json", marks.file())
    assert.is_true(marks.select(1))
    assert.same({ 3, 1 }, api.nvim_win_get_cursor(0))
  end)

  it("saves the outgoing menu before switching, and uses the selected set for shortcuts and cycling", function()
    marks.add("a.lua")
    marks.add("c.lua")
    assert.is_true(marks.select(1))
    vim.cmd.enew()
    h.feed("<C-e>")
    api.nvim_buf_set_lines(0, -1, -1, false, { "b.lua" })
    vim.cmd("Slop marks set build")
    assert.not_equal("slopmarks", vim.bo.filetype)
    assert.equal("menu", events[#events - 1].action)
    assert.equal("default", events[#events - 1].set)
    vim.cmd.edit("b.lua")
    h.feed(" h")
    h.feed("<C-e>")
    assert.matches("%[build%]", api.nvim_win_get_config(0).title[1][1])
    assert.same({ "b.lua" }, api.nvim_buf_get_lines(0, 0, -1, false))
    api.nvim_buf_set_lines(0, -1, -1, false, { "a.lua" })
    h.feed(" 1")
    assert.equal(root .. "/b.lua", api.nvim_buf_get_name(0))
    assert.same({ "b.lua", "a.lua" }, paths())
    vim.cmd.enew()
    assert.is_true(marks.set("default"))
    assert.same({ "a.lua", "c.lua", "b.lua" }, paths())
    assert.is_true(marks.next())
    assert.equal(root .. "/c.lua", api.nvim_buf_get_name(0))
    vim.cmd.enew()
    assert.is_true(marks.set("build"))
    assert.is_true(marks.next())
    assert.equal(root .. "/a.lua", api.nvim_buf_get_name(0))
  end)

  it("tracks the selected set per buffer project, even in a menu over a different cwd", function()
    local other = project()
    slop.setup({ marks = { scope = "buffer" } })
    vim.cmd.edit(root .. "/a.lua")
    assert.is_true(marks.set("first"))
    marks.add()
    vim.cmd.edit(other .. "/b.lua")
    assert.equal("default", marks.current_set())
    marks.add()
    marks.toggle_menu()
    assert.same({ "default" }, marks.sets())
    assert.is_true(marks.set("second"))
    assert.equal("second", marks.current_set())
    marks.add()
    marks.toggle_menu()
    assert.equal("second", marks.current_set())
    vim.cmd("Slop marks clear")
    assert.same({}, paths())
    assert.is_true(marks.set("default"))
    assert.same({ "b.lua" }, paths())
    vim.cmd.edit(root .. "/a.lua")
    assert.equal("first", marks.current_set())
    assert.same({ "default", "first" }, marks.sets())
    assert.same({ "a.lua" }, paths())
  end)

  it("uses the same default and named files for ./.nvim and .nvim", function()
    slop.setup({ project = { dir = "./.nvim" } })
    assert.equal(dir .. "marks.json", marks.file())
    assert.equal(1, marks.add("a.lua"))
    assert.is_true(marks.set("review"))
    assert.equal(1, marks.add("b.lua"))
    assert.equal(dir .. "marks-set-review.json", marks.file())
    slop.setup({ project = { dir = ".nvim" } })
    require("slop.modules.marks.store").reset()
    assert.equal("review", marks.current_set())
    assert.same({ "b.lua" }, paths())
    assert.is_true(marks.set("default"))
    assert.same({ "a.lua" }, paths())
  end)

  it("keeps the original fallback file and isolates named sets by markerless cwd", function()
    local loose, other = h.tmpdir("loose"), h.tmpdir("other")
    vim.cmd.cd(loose)
    assert.same({ "default" }, marks.sets())
    local original = marks.file()
    marks.add("plain")
    assert.is_true(marks.set("work"))
    marks.add("one")
    local named = marks.file()
    assert.not_equal(named, original)
    vim.cmd.cd(other)
    assert.same({ "default" }, marks.sets())
    assert.is_true(marks.set("work"))
    assert.not_equal(named, marks.file())
    marks.add("two")
    vim.cmd.cd(loose)
    require("slop.modules.marks.store").reset()
    assert.equal(named, marks.file())
    assert.same({ "one" }, paths())
    assert.is_true(marks.set("default"))
    assert.equal(original, marks.file())
    assert.same({ "plain" }, paths())
    assert.is_nil(vim.uv.fs_stat(loose .. "/.nvim"))
  end)

  it("allows linked user data outside projects while refusing linked marks/ and checkout state/", function()
    local data_home = vim.env.XDG_DATA_HOME
    vim.env.XDG_DATA_HOME = h.tmpdir("data")
    local ok, err = pcall(function()
      local data, target = vim.fn.stdpath("data"), h.tmpdir("linked")
      vim.fn.mkdir(data, "p")
      assert.truthy(vim.uv.fs_symlink(target, data .. "/slop"))
      vim.cmd.cd(h.tmpdir("loose"))
      local outside = h.tmpdir("outside")
      assert.truthy(vim.uv.fs_symlink(outside, target .. "/marks"))
      assert.is_nil(marks.add("blocked"))
      assert.is_false(marks.set("blocked"))
      assert.same({}, vim.fn.readdir(outside))
      assert.truthy(vim.uv.fs_unlink(target .. "/marks"))

      assert.equal(1, marks.add("first"))
      assert.is_true(marks.set("review"))
      assert.equal(1, marks.add("second"))
      assert.truthy(h.read(target .. "/marks/" .. vim.fs.basename(marks.file())))
      require("slop.modules.marks.store").reset()
      assert.equal("review", marks.current_set())
      assert.same({ "second" }, paths())
      assert.is_true(marks.set("default"))
      assert.same({ "first" }, paths())

      vim.cmd.cd(root)
      vim.fn.mkdir(root .. "/.nvim")
      assert.truthy(vim.uv.fs_symlink(target, root .. "/.nvim/state"))
      local original = '{"marks":["a.lua"]}'
      h.write(target .. "/marks/marks.json", original)
      assert.same({}, paths())
      assert.is_nil(marks.add("b.lua"))
      assert.is_false(marks.set("review"))
      assert.equal(original, h.read(target .. "/marks/marks.json"))
      assert.is_nil(h.read(target .. "/marks/marks-sets.json"))
    end)
    vim.env.XDG_DATA_HOME = data_home
    assert(ok, err)
  end)

  it("lists sets without creating state; supports picker selection, cancellation and a late answer", function()
    local items, opts, answer
    vim.ui.select = function(i, o, cb)
      items, opts, answer = i, o, cb
    end
    vim.cmd("Slop marks set")
    assert.same({ "default" }, items)
    assert.is_nil(vim.uv.fs_stat(root .. "/.nvim"))
    answer(nil)
    assert.same({}, events)
    assert.is_true(marks.set("review"))
    marks.set()
    assert.same({ "default", "review" }, items)
    assert.equal("review (current)", opts.format_item("review"))
    answer("default")
    assert.equal("default", marks.current_set())
    vim.cmd("Slop marks set")
    local other = project()
    vim.cmd.cd(other)
    answer("review")
    assert.equal("default", marks.current_set())
    assert.is_nil(vim.uv.fs_stat(other .. "/.nvim"))
    vim.cmd.cd(root)
    assert.equal("default", marks.current_set())
    marks.set()
    vim.cmd("Slop modules disable marks")
    answer("review")
    assert.equal("default", require("slop.core.project").read_json(dir .. "marks-sets.json").active)
  end)

  it("rejects unsafe and ambiguous names before touching the menu or disk", function()
    marks.toggle_menu()
    api.nvim_buf_set_lines(0, 0, -1, false, { "a.lua" })
    for _, name in ipairs({
      "",
      ".",
      "..",
      "../x",
      "/tmp/file",
      "a/b",
      "a\\b",
      "two words",
      "a\0b",
      "a\nb",
      "Default",
      "marks.json",
      "-a",
      string.rep("a", 65),
      1,
      false,
      {},
    }) do
      assert.is_false(marks.set(name), vim.inspect(name))
    end
    vim.cmd("Slop marks set two words")
    assert.equal("default", marks.current_set())
    assert.equal("slopmarks", vim.bo.filetype)
    assert.equal("a.lua", api.nvim_get_current_line())
    assert.same({}, events)
    assert.is_nil(vim.uv.fs_stat(root .. "/.nvim"))
    h.feed("q")
    assert.same({ "a.lua" }, paths())
  end)

  it("refuses a corrupt or linked index and linked named files, preserving all original bytes", function()
    local index = dir .. "marks-sets.json"
    local invalid = '{"version":1,"names":["default","../escape"],"active":"../escape"}'
    local original = '{"marks":["a.lua"]}'
    h.write(dir .. "marks.json", original)
    h.write(index, invalid)
    assert.same({}, paths())
    assert.is_false(marks.set("default"))
    assert.is_false(marks.set("work"))
    assert.is_nil(marks.add("b.lua"))
    assert.equal(invalid, h.read(index))
    assert.equal(original, h.read(dir .. "marks.json"))
    vim.fn.delete(index)
    assert.same({ "a.lua" }, paths())
    local other = h.tmpdir("other") .. "/outside.json"
    h.write(other, '{"version":1,"active":"default","names":["default"]}')
    assert.truthy(vim.uv.fs_symlink(other, index))
    assert.is_false(marks.set("work"))
    assert.equal("link", vim.uv.fs_lstat(index).type)
    vim.fn.delete(index)
    h.write(other, original)
    assert.truthy(vim.uv.fs_symlink(other, dir .. "marks-set-work.json"))
    assert.is_false(marks.set("work"))
    assert.equal(original, h.read(other))
    assert.equal("default", marks.current_set())
    assert.same({}, events)
    assert.equal(vim.log.levels.ERROR, notes[#notes].level)
  end)

  it("merges a second instance's sets without stealing focus or overwriting its list", function()
    assert.is_true(marks.set("local"))
    local other = '{"marks":["c.lua"]}'
    h.write(dir .. "marks-set-team.json", other)
    h.write(dir .. "marks-sets.json", '{"version":1,"active":"team","names":["default","local","team"]}')
    assert.equal("local", marks.current_set())
    marks.add("b.lua")
    assert.is_true(marks.set("new"))
    assert.same({ "default", "local", "team", "new" }, marks.sets())
    assert.is_true(marks.set("team"))
    assert.same({ "c.lua" }, paths())
    assert.equal(other, h.read(marks.file()))
  end)

  it("refuses a concurrent index update, keeping the previous choice and all names", function()
    assert.is_true(marks.set("local"))
    local file = dir .. "marks-sets.json"
    local original = h.read(file)
    vim.fn.mkdir(file .. ".lock")
    assert.is_false(marks.set("other"))
    assert.matches("cannot lock mark sets", notes[#notes].msg)
    assert.equal("local", marks.current_set())
    assert.equal(original, h.read(file))
    assert.equal(1, #events)
    vim.fn.delete(file .. ".lock", "d")
    assert.is_true(marks.set("other"))
    assert.same({ "default", "local", "other" }, marks.sets())
  end)

  it("aborts switches when a pending edit or the index cannot be saved", function()
    marks.add("a.lua")
    marks.toggle_menu()
    api.nvim_buf_set_lines(0, 0, -1, false, { "b.lua" })
    local project_api = require("slop.core.project")
    local write = project_api.write_json
    project_api.write_json = function()
      return false, "ENOSPC"
    end
    local ok, err = pcall(function()
      assert.is_false(marks.set("new")) -- the menu write fails
      assert.is_false(marks.set("new")) -- the index write fails
    end)
    project_api.write_json = write
    assert(ok, err)
    assert.equal("default", marks.current_set())
    assert.same({ "default" }, marks.sets())
    assert.same({ "a.lua" }, paths())
    assert.equal(1, #events)
    assert.matches("ENOSPC", notes[#notes].msg)
    assert.is_nil(vim.uv.fs_lstat(dir .. "marks-sets.json.lock"))
  end)

  it("opens the documented help tags and jumps from help without selecting the plugin checkout", function()
    local plugin = project()
    local path = plugin .. "/doc/slop-marks.txt"
    h.write(path, assert(h.read(h.root .. "/doc/slop-marks.txt")))
    -- 0.13's Lua :helptags needs the native single-result assert(value).
    -- The spec runner's assertion wrapper also returns a trailing nil.
    local out, code = h.nvim(("vim.cmd.helptags(vim.fn.fnameescape(%q))"):format(plugin .. "/doc"))
    assert.equal(0, code, out)
    assert.truthy(h.read(plugin .. "/doc/tags"), out)
    local rtp = vim.o.runtimepath
    vim.opt.runtimepath:prepend(plugin)
    local ok, err = pcall(function()
      slop.setup({ marks = { scope = "buffer" } })
      vim.cmd.edit("a.lua")
      assert.is_true(marks.set("review"))
      marks.add("b.lua")
      for _, tag in ipairs({
        ":Slop-marks-set",
        "slop-marks-sets",
        "slop-marks.set()",
        "slop-marks.current_set()",
        "slop-marks.sets()",
      }) do
        vim.cmd.help(tag)
        assert.equal(path, api.nvim_buf_get_name(0))
        assert.truthy(api.nvim_get_current_line():find("*" .. tag .. "*", 1, true), tag)
      end
      local help = api.nvim_get_current_win()
      assert.equal("review", marks.current_set())
      assert.is_true(marks.select(1))
      assert.equal(root .. "/b.lua", api.nvim_buf_get_name(0))
      assert.equal("help", vim.bo[api.nvim_win_get_buf(help)].buftype)
      assert.is_nil(vim.uv.fs_stat(plugin .. "/.nvim"))
    end)
    vim.o.runtimepath = rtp
    assert(ok, err)
  end)
end)
