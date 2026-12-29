local h = require("helpers")
local fuzz = require("fuzz")
local api = vim.api
local feedkeys, get_mode, setcmdline = api.nvim_feedkeys, api.nvim_get_mode, vim.fn.setcmdline
local input, notify = vim.ui.input, vim.notify
local cwd, home, columns, cmdheight = vim.fn.getcwd(), vim.env.HOME, vim.o.columns, vim.o.cmdheight

local function cmdline(event)
  api.nvim_exec_autocmds(event, { pattern = ":" })
end

describe("command picker properties", function()
  local command, review, floats, root, file, prefill

  before_each(function()
    h.reset()
    root, vim.env.HOME = h.tmpdir("project"), h.tmpdir("home")
    file = root .. "/.nvim/commands.txt"
    vim.fn.mkdir(root .. "/.git", "p")
    api.nvim_set_current_dir(root)
    vim.notify = function() end
    require("slop").setup({ ai = false, ui = { picker = "builtin" } })
    command = require("slop.modules.command")
    review = require("slop.modules.command.review")
    floats = require("slop.core.ui.float")
    -- Drive command-line events explicitly. No generated text reaches Ex.
    api.nvim_feedkeys = function() end
    vim.fn.setcmdline = function(line)
      prefill = line
    end
  end)

  after_each(function()
    api.nvim_feedkeys, api.nvim_get_mode, vim.fn.setcmdline = feedkeys, get_mode, setcmdline
    vim.ui.input, vim.notify = input, notify
    command.teardown()
    floats.close_all()
    api.nvim_set_current_dir(cwd)
    vim.env.HOME, vim.o.columns, vim.o.cmdheight = home, columns, cmdheight
  end)

  it("preserves project-first order, filtering and the selected text", function()
    local named = "@Build docs :: task local"
    local samples = { "", " \t", "  # notes", named, "task", "task  ", "\tshow café", "show '{{tag}}'", "task 界" }
    local queries = { "", " ", "bd", "task", "sh", "界", "é", "zzz" }
    fuzz.check(7049, 32, function(rand)
      local expected = {}
      for _, path in ipairs({ file, vim.env.HOME .. "/.nvim/commands.txt" }) do
        local lines = {}
        for i = 1, rand(0, 12) do
          lines[i] = samples[rand(#samples)]
          local first = vim.trim(lines[i]):sub(1, 1)
          if first ~= "" and first ~= "#" and not vim.list_contains(expected, lines[i]) then
            expected[#expected + 1] = lines[i]
          end
        end
        h.write(path, table.concat(lines, rand(2) == 1 and "\r\n" or "\n"))
      end
      local picker = command.api.pick()
      if #expected == 0 then
        return assert.is_nil(picker)
      end
      local function shown()
        return api.nvim_buf_get_lines(picker._bufs.list, 0, -1, false)
      end
      assert.same(expected, shown())
      local query, move = queries[rand(#queries)], rand(-2, 2)
      local matches = vim.trim(query) == "" and expected or vim.fn.matchfuzzy(expected, query)
      api.nvim_buf_set_lines(picker._bufs.prompt, 0, -1, false, { query })
      picker._move(move)
      assert.same(#matches == 0 and { "  (no matches)" } or matches, shown())
      local selected
      prefill = nil
      if rand(4) == 1 then
        picker.close()
      else
        picker._accept()
        selected = #matches > 0 and matches[move % #matches + 1] or nil
      end
      cmdline("CmdlineEnter")
      assert.equal(selected and "!" .. (selected == named and "task local" or selected), prefill)
      cmdline("CmdlineLeave")
      picker.close()
      assert.equal(0, #floats.list())
    end)
  end)

  it("retires the previous picker, prompt or pending review even when the new list is empty", function()
    -- Reopening from a picker must use the source buffer's project even with a different cwd.
    api.nvim_buf_set_name(0, root .. "/source")
    api.nvim_set_current_dir(h.tmpdir("cwd"))
    fuzz.check(3572, 16, function(rand)
      local answer
      vim.ui.input = function(_, done)
        answer = done
      end
      prefill = nil
      h.write(file, "@Preview :: sample {{size}}")
      local first = command.api.pick()
      local stage = ({ "picker", "prompt", "insert", "review" })[rand(4)]
      if stage ~= "picker" then
        first._accept()
      end
      if stage == "insert" then
        api.nvim_get_mode = function()
          return { mode = "i" }
        end
        answer("deferred")
        api.nvim_get_mode = get_mode
      elseif stage == "review" then
        answer("ready")
      end
      local available = rand(2) == 1
      h.write(file, available and "task new" or "# empty")
      assert.equal(available, command.api.pick() ~= nil)
      assert.is_false(api.nvim_buf_is_valid(first._bufs.prompt))
      if stage == "prompt" then
        answer("late")
      end
      review.resume()
      cmdline("CmdlineEnter")
      assert.is_nil(prefill)
      command.teardown()
      assert.equal(0, #floats.list())
    end)
    api.nvim_buf_set_name(0, "")
  end)

  it("edits the source project's list when leaving a filtered picker with a different cwd", function()
    local other = h.tmpdir("other")
    vim.fn.mkdir(other .. "/.git", "p")
    api.nvim_set_current_dir(other)
    local source = api.nvim_create_buf(true, false)
    api.nvim_buf_set_name(source, root .. "/source.txt")
    h.write(file, "first item\nsecond item\n")
    fuzz.check(91021, 12, function(rand)
      api.nvim_set_current_buf(source)
      local active = command.api.pick()
      local query = ({ "first", "item", "missing", "" })[rand(4)]
      api.nvim_buf_set_lines(active._bufs.prompt, 0, -1, false, { query })
      active._move(rand(-2, 2))
      command.api.edit()
      assert.equal(file, api.nvim_buf_get_name(0))
      assert.equal(0, #floats.list())
      assert.is_nil(vim.uv.fs_stat(other .. "/.nvim"))
    end)
    api.nvim_buf_delete(source, { force = true })
    vim.cmd.enew()
  end)

  it("fits wrapped review details across resizes and restores the command-line height", function()
    local flags = {
      { "!", "previous shell command" },
      { "%", "current file" },
      { "#", "alternate file, buffer or arguments" },
    }
    fuzz.check(8831, 24, function(rand)
      local height = rand(0, 2)
      vim.o.cmdheight, vim.o.columns = height, rand(28, 120)
      local project = rand(2) == 1 and root or root .. "/other"
      local lines, text = { "cwd: " .. root }, "sample"
      if project ~= root then
        lines[#lines + 1] = "Different project root: " .. project
      end
      for _, flag in ipairs(flags) do
        local literal = rand(2) == 1
        text = text .. " '" .. (literal and "\\" or "") .. flag[1] .. "'"
        if not literal then
          lines[#lines + 1] = "Ex expands " .. flag[1] .. " to " .. flag[2]
        end
      end
      prefill = nil
      review.open(text, project)
      cmdline("CmdlineEnter")
      assert.equal("!" .. text, prefill)
      assert.equal(math.max(1, height), vim.o.cmdheight)
      local hint = floats.list()[1]
      assert.same(lines, api.nvim_buf_get_lines(hint.buf, 0, -1, false))
      local function check_height()
        local rows = api.nvim_win_text_height(hint.win, {}).all
        assert.equal(math.min(rows, vim.o.lines - vim.o.cmdheight - 2), api.nvim_win_get_height(hint.win))
      end
      check_height()
      vim.o.columns = rand(28, 120)
      api.nvim_exec_autocmds("VimResized", {})
      check_height()
      if rand(2) == 1 then
        cmdline("CmdlineLeave")
      else
        command.teardown()
      end
      assert.equal(height, vim.o.cmdheight)
      assert.equal(0, #floats.list())
      assert.equal(0, vim.fn.exists("#slop.command#VimResized"))
    end)
  end)
end)
