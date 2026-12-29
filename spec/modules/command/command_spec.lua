local h = require("helpers")
local original_select, original_input, original_notify = vim.ui.select, vim.ui.input, vim.notify
local api = vim.api

describe("command module", function()
  local root, file, choices, note, cwd, hidden

  before_each(function()
    h.reset()
    vim.env.HOME = h.tmpdir("home")
    cwd, hidden = vim.fn.getcwd(), vim.o.hidden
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
    vim.ui.select, vim.ui.input, vim.notify = original_select, original_input, original_notify
    vim.wo.winfixbuf = false
    vim.cmd("silent! only!")
    vim.cmd("enew!")
    vim.o.hidden = hidden
    api.nvim_set_current_dir(cwd)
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

  it("appends shared commands once and keeps :Slop command edit local", function()
    local global = vim.env.HOME .. "/.nvim/commands.txt"
    h.write(global, "# shared\ngit status\n@Show :: cat {{file}}\n")
    vim.cmd("Slop command")
    assert.same({ "git status", "@Show :: cat {{file}}" }, choices)
    assert.is_nil(vim.uv.fs_stat(root .. "/.nvim"))
    vim.cmd("Slop command edit")
    assert.equal(file, api.nvim_buf_get_name(0))
    h.write(file, "make test\ngit status\n")
    vim.cmd("Slop command")
    assert.same({ "make test", "git status", "@Show :: cat {{file}}" }, choices)
    h.write(global, "invalid\0line\n")
    choices = nil
    vim.cmd("Slop command")
    assert.is_nil(choices)
    assert.truthy(note:find(global .. ":1", 1, true))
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

  it("refuses a linked ancestor before reading or creating a nested list even with log.level off", function()
    require("slop").setup({
      ai = false,
      project = { dir = ".config/nvim" },
      log = { level = "off" },
      ui = { picker = "select" },
    })
    local other = h.tmpdir("outside")
    local target = other .. "/nvim/commands.txt"
    h.write(target, "echo private\n")
    assert(vim.uv.fs_symlink(other, root .. "/.config"))
    local src = api.nvim_get_current_buf()
    for _, action in ipairs({ "pick", "edit" }) do
      note = nil
      vim.cmd("Slop command " .. action)
      assert.matches("symbolic link", note)
      assert.falsy(note:find("private"))
      assert.is_nil(choices)
      assert.equal(src, api.nvim_get_current_buf())
    end
    vim.fn.delete(other .. "/nvim", "rf")
    vim.cmd("Slop command edit")
    assert.is_nil(vim.uv.fs_stat(other .. "/nvim"))
    assert.equal(src, api.nvim_get_current_buf())
  end)

  it("uses the working project from help and keeps help open", function()
    local plugin = h.tmpdir("plugin")
    vim.fn.mkdir(plugin .. "/.git", "p")
    h.write(plugin .. "/doc/slop-command.txt", "help")
    h.write(file, "echo right\n")
    api.nvim_set_current_dir(root)
    vim.cmd.split(plugin .. "/doc/slop-command.txt")
    vim.bo.buftype = "help"
    local help = api.nvim_get_current_win()
    vim.cmd("Slop command")
    assert.same({ "echo right" }, choices)
    vim.cmd("Slop command edit")
    assert.equal(file, api.nvim_buf_get_name(0))
    assert.equal("help", vim.bo[api.nvim_win_get_buf(help)].buftype)
    assert.is_nil(vim.uv.fs_stat(plugin .. "/.nvim"))
  end)

  it("preserves drafts in the source and list and reuses an existing list window", function()
    vim.o.hidden = false
    local source = api.nvim_get_current_win()
    api.nvim_set_current_line("unsaved source")
    vim.cmd("Slop command edit")
    local list = api.nvim_get_current_win()
    assert.not_equal(source, list)
    assert.equal(file, api.nvim_buf_get_name(0))
    api.nvim_set_current_line("unsaved list")
    for _, win in ipairs({ list, source }) do
      api.nvim_set_current_win(win)
      vim.cmd("Slop command edit")
      assert.equal(list, api.nvim_get_current_win())
      assert.equal("unsaved list", api.nvim_get_current_line())
      assert.is_true(vim.bo.modified)
      assert.is_nil(note)
    end
    assert.equal("unsaved source", api.nvim_buf_get_lines(api.nvim_win_get_buf(source), 0, 1, false)[1])
    assert.is_nil(vim.uv.fs_stat(file))
  end)

  for _, kind in ipairs({ "result", "float", "fixed" }) do
    it("edits in a normal window from a " .. kind .. " window", function()
      api.nvim_set_current_dir(root)
      if kind == "float" then
        require("slop.core.ui.float").open({ title = "marks" })
      elseif kind == "result" then
        vim.cmd.new()
        vim.bo.buftype, vim.bo.bufhidden = "nofile", "wipe"
        api.nvim_buf_set_name(0, "slop://ask")
        api.nvim_set_current_line("Answer still in progress")
        vim.bo.modified = false
      else
        local term = api.nvim_create_buf(false, true)
        api.nvim_win_set_buf(0, term)
        api.nvim_open_term(term, {})
        vim.wo.winfixbuf = true
      end
      local old_win, old_buf = api.nvim_get_current_win(), api.nvim_get_current_buf()
      vim.cmd("Slop command edit")
      assert.equal(file, api.nvim_buf_get_name(0))
      assert.equal("", api.nvim_win_get_config(0).relative)
      assert.equal("", vim.bo.buftype)
      assert.is_false(vim.wo.winfixbuf)
      assert.equal(old_buf, api.nvim_win_get_buf(old_win))
      if kind == "result" then
        assert.equal("Answer still in progress", api.nvim_buf_get_lines(old_buf, 0, 1, false)[1])
      end
    end)
  end

  it("preserves writable scratch text even though nofile reports unmodified", function()
    api.nvim_set_current_dir(root)
    vim.cmd.new()
    vim.bo.buftype, vim.bo.bufhidden = "nofile", "wipe"
    api.nvim_set_current_line("only copy of these notes")
    local scratch = api.nvim_get_current_buf()
    assert.is_false(vim.bo.modified)
    vim.cmd("Slop command edit")
    assert.equal(file, api.nvim_buf_get_name(0))
    assert.same({ "only copy of these notes" }, api.nvim_buf_get_lines(scratch, 0, -1, false))
  end)

  it("can reuse a read-only nofile start page for a writable list", function()
    api.nvim_set_current_dir(root)
    vim.cmd.enew()
    vim.bo.buftype, vim.bo.bufhidden = "nofile", "wipe"
    api.nvim_set_current_line("Start page")
    vim.bo.modified = false
    vim.bo.modifiable = false
    local win = api.nvim_get_current_win()
    vim.cmd("Slop command edit")
    assert.equal(win, api.nvim_get_current_win())
    assert.equal(file, api.nvim_buf_get_name(0))
    assert.equal("", vim.bo.buftype)
    api.nvim_set_current_line("echo saved")
    vim.cmd.write()
    assert.equal("echo saved\n", h.read(file))
  end)

  it("reports window refusals and leaves the directory alone", function()
    require("slop").setup({ ai = false, log = { level = "off" } })
    require("slop.core.util").focus_file_window = function()
      return false, "no room for a split"
    end
    vim.cmd("Slop command edit")
    assert.matches("no room for a split", note)
    assert.is_nil(vim.uv.fs_stat(root .. "/.nvim"))
  end)

  describe("named commands", function()
    local reviewed, prompts, answer

    before_each(function()
      reviewed, prompts, answer = nil, {}, nil
      require("slop.modules.command.review").open = function(command)
        reviewed = command
      end
      vim.ui.select = function(items, _, done)
        done(items[1])
      end
      vim.ui.input = function(opts, done)
        prompts[#prompts + 1] = opts.prompt
        answer = done
      end
    end)

    local function choose(line)
      h.write(file, line .. "\n")
      vim.cmd("Slop command")
      assert(vim.wait(1000, function()
        return reviewed ~= nil or answer ~= nil
      end))
    end

    it("keeps ordinary shell text literal and accepts a label without arguments", function()
      local plain = [[echo before :: '{{file}}'  after]]
      choose(plain)
      assert.equal(plain, reviewed)
      reviewed = nil
      choose("@Build project :: npm run build")
      assert.equal("npm run build", reviewed)
      assert.same({}, prompts)
    end)

    it("asks once per name, escapes for :! and never interprets the answers as templates", function()
      choose("@Test one :: npm test -- {{file}} {{tag_2}} {{file}}")
      assert.same({ "Test one / file: " }, prompts)
      local input = [[it's % # ! {{tag_2}}; echo foo]]
      answer(input)
      assert.same({ "Test one / file: ", "Test one / tag_2: " }, prompts)
      assert.is_nil(reviewed)
      answer("")
      local escaped = vim.fn.shellescape(input, true)
      assert.equal("npm test -- " .. escaped .. " " .. vim.fn.shellescape("", true) .. " " .. escaped, reviewed)
    end)

    it("refuses a quoted or escaped placeholder before asking for any arguments", function()
      for _, bad in ipairs({ [["prefix {{file}}"]], [['{{file}}']], [[\{{file}}]] }) do
        h.write(file, "@Test :: echo {{tag}} " .. bad .. "\n")
        note = nil
        vim.cmd("Slop command")
        assert(vim.wait(1000, function()
          return note ~= nil or answer ~= nil
        end))
        assert.matches("unquoted argument", note)
        assert.same({}, prompts)
        assert.is_nil(reviewed)
      end
    end)

    it("cancels the whole command at the second prompt", function()
      choose("@Test :: echo {{one}} {{two}} {{three}}")
      answer("first")
      answer(nil)
      assert.equal(2, #prompts)
      assert.is_nil(reviewed)
    end)

    it("refuses multiline input without echoing its contents", function()
      choose("@Test :: echo {{value}}")
      answer("private\nmore")
      assert.matches("single line", note)
      assert.falsy(note:find("private"))
      assert.is_nil(reviewed)
    end)

    it("ignores an argument delivered after disabling the module", function()
      choose("@Test :: echo {{value}}")
      vim.cmd("Slop modules disable command")
      answer("late")
      assert.is_nil(reviewed)
    end)
  end)
end)
