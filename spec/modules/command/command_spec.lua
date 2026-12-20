local h = require("helpers")
local original_select, original_notify = vim.ui.select, vim.notify

describe("command module", function()
  local root, file, choices, note

  before_each(function()
    h.reset()
    root = h.tmpdir("commands # %")
    file = root .. "/.nvim/commands.txt"
    vim.fn.mkdir(root .. "/.git", "p")
    h.write(root .. "/src/main.lua", "")
    vim.cmd.edit(vim.fn.fnameescape(root .. "/src/main.lua"))
    choices, note = nil, nil
    vim.notify = function(msg)
      note = msg
    end
    vim.ui.select = function(items, _, done)
      choices = items
      done(nil)
    end
    require("slop").setup({ ai = false, ui = { picker = "select" } })
    h.source_plugin()
  end)

  after_each(function()
    vim.ui.select, vim.notify = original_select, original_notify
  end)

  it("loads on the shortcut and reads the current buffer's project in file order", function()
    local registry = require("slop.core.registry")
    assert.same({ "edit", "pick" }, vim.fn.getcompletion("Slop command ", "cmdline"))
    assert.is_false(registry.is_loaded("command"))
    local cmd = [[echo 'two  words' | grep -F "\#"]]
    h.write(file, "  # comment\r\nnpm test\r\n  \t\r\n" .. cmd .. "\r\ngit status")
    h.feed("<leader>!")
    assert.is_true(registry.is_loaded("command"))
    assert.same({ "npm test", cmd, "git status" }, choices)

    h.write(file, "make check\n")
    vim.cmd("Slop command")
    assert.same({ "make check" }, choices)
  end)

  it("explains how to populate a missing or empty list and only creates the folder on edit", function()
    vim.cmd("Slop command")
    assert.is_nil(choices)
    assert.matches(":Slop command edit", note)
    assert.is_nil(vim.uv.fs_stat(root .. "/.nvim"))

    vim.cmd("Slop command edit")
    assert.equal(file, vim.api.nvim_buf_get_name(0))
    vim.api.nvim_buf_set_lines(0, 0, -1, false, { "# commands", "", "  " })
    vim.cmd.write()
    note = nil
    vim.cmd("Slop command pick")
    assert.is_nil(choices)
    assert.matches(":Slop command edit", note)

    vim.api.nvim_buf_set_lines(0, -1, -1, false, { "git diff" })
    vim.cmd.write()
    vim.cmd("Slop command")
    assert.same({ "git diff" }, choices)
  end)

  it("honours project.dir and the current project's root markers", function()
    require("slop").setup({
      project = { dir = ".tools", root_markers = { "Makefile" } },
      ui = { picker = "select" },
    })
    h.write(root .. "/src/Makefile", "")
    h.write(root .. "/src/.tools/commands.txt", "make test\n")
    require("slop").command.pick()
    assert.same({ "make test" }, choices)
  end)

  it("refuses control characters and links without showing their contents", function()
    h.write(file, "git status\necho private\0text\n")
    vim.cmd("Slop command")
    assert.is_nil(choices)
    assert.matches("commands%.txt:2", note)
    assert.falsy(note:find("private"))

    local target = root .. "/other"
    assert(vim.uv.fs_rename(file, target))
    assert(vim.uv.fs_symlink(target, file))
    vim.cmd("Slop command")
    assert.matches("regular file", note)
    local buf = vim.api.nvim_get_current_buf()
    vim.cmd("Slop command edit")
    assert.equal(buf, vim.api.nvim_get_current_buf())
    assert.is_nil(choices)
  end)
end)
