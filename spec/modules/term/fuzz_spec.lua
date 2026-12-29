local fuzz = require("fuzz")
local h = require("helpers")
local api, fn = vim.api, vim.fn

describe("term properties", function()
  local start, wait, stop = fn.jobstart, fn.jobwait, fn.jobstop
  local virtualedit, selection, tabstop = vim.o.virtualedit, vim.o.selection, vim.bo.tabstop

  after_each(function()
    fn.jobstart, fn.jobwait, fn.jobstop = start, wait, stop
    vim.o.virtualedit, vim.o.selection, vim.bo.tabstop = virtualedit, selection, tabstop
  end)

  it("reads active and last blockwise $ selections like a native yank", function()
    local actions = require("slop.modules.term.actions")
    local chars = { "a", "b", " ", "\t", "中", "が", "é" }
    fuzz.check(7643, 64, function(rand)
      vim.o.virtualedit = ({ "", "block", "all", "onemore" })[rand(4)]
      vim.o.selection = ({ "inclusive", "exclusive", "old" })[rand(3)]
      vim.bo.tabstop = rand(2, 8)
      local lines = {}
      for i = 1, rand(2, 6) do
        local line = {}
        for j = 1, rand(0, 9) do
          line[j] = chars[rand(#chars)]
        end
        lines[i] = table.concat(line)
      end
      api.nvim_buf_set_lines(0, 0, -1, false, lines)
      local row = rand(2) == 1 and 1 or #lines
      local col = rand(math.max(1, fn.strchars(lines[row], 1))) - 1
      api.nvim_win_set_cursor(0, { row, fn.byteidx(lines[row], col) })
      vim.cmd(row == 1 and "normal! \22G$" or "normal! \22gg$")
      local active = actions.selection()
      vim.cmd("silent normal! y")
      local expected = fn.getreg("0", 1, 1)
      assert.same(expected, active)
      assert.same(expected, actions.selection())
      assert.equal("n", fn.mode())
    end)
  end)

  it("keeps project selections and jobs independent while sharing one window per layout", function()
    -- In-process channels let the test exercise real terminal buffers and windows without spawning jobs.
    local exits = {}
    fn.jobstart = function(_, opts)
      local job = api.nvim_open_term(0, {})
      exits[job] = opts.on_exit
      return job
    end
    fn.jobwait = function(ids)
      return { exits[ids[1]] and -1 or 0 }
    end
    fn.jobstop = function(job)
      exits[job](job, 0)
      exits[job] = nil
      return 1
    end

    local slop = require("slop")
    slop.setup({ term = { shell = { "mock" }, layout = "split", start_insert = false, hide_on_leave = false } })
    local term, source = slop.term, api.nvim_get_current_win()
    local projects = {}
    for i = 1, 2 do
      local root, buf = h.tmpdir("project"), api.nvim_create_buf(true, false)
      fn.mkdir(root .. "/.git", "p")
      api.nvim_buf_set_name(buf, root .. "/file")
      projects[i] = { root = root, buf = buf, name = "default", sessions = {} }
    end
    local names, layouts = { "Build", "build", "default" }, { "float", "split", "vsplit" }
    local ops = { "use", "toggle", "show", "hide", "kill", "send" }
    local slots = {}
    fuzz.check(5297, 96, function(rand)
      local index = rand(2)
      local p, other = projects[index], projects[3 - index]
      api.nvim_set_current_win(source)
      api.nvim_win_set_buf(source, p.buf)
      local op, layout = ops[rand(#ops)], layouts[rand(4)] -- nil for the plain toggle/show
      if op == "use" then
        local name = names[rand(#names)]
        term.use(name)
        p.layout = (p.name == name and p.layout) or "split"
        p.name = name
      elseif op == "toggle" then
        term.toggle(layout)
        if p.layout and (not layout or p.layout == layout) then
          p.layout = nil
        else
          p.layout = layout or "split"
        end
      elseif op == "show" then
        term.show(layout)
        p.layout = layout or "split"
      elseif op == "hide" then
        term.hide()
        p.layout = nil
      elseif op == "kill" then
        local t = p.sessions[p.name]
        local buf = t and t.buf
        term.kill()
        if buf then
          assert.truthy(vim.wait(100, function()
            return not api.nvim_buf_is_valid(buf)
          end))
        end
        p.layout, p.sessions[p.name] = nil, nil
      else
        assert.is_true(term.send("sample", { submit = false }))
        p.layout = p.layout or "split"
      end

      local current = term.term()
      if p.layout then
        assert.equal(p.root, current.cwd)
        assert.equal(p.name == "default" and "mock" or p.name, current.name)
        if slots[p.layout] then
          assert.equal(slots[p.layout], current.win, "reuse the occupied " .. p.layout)
        end
        p.sessions[p.name] = p.sessions[p.name] or current
        if other.layout == p.layout then
          other.layout = nil
        end
      end
      assert.equal(p.sessions[p.name], current)
      assert.equal(p.layout and op ~= "send" and current.buf or p.buf, api.nvim_get_current_buf(), op)
      local expected = {}
      for _, name in ipairs(names) do
        if p.sessions[name] then
          expected[#expected + 1] = { name = name, term = p.sessions[name], selected = name == p.name }
        end
      end
      assert.same(expected, term.list())
      assert.equal(#expected + vim.tbl_count(other.sessions), vim.tbl_count(exits))
      slots = {}
      for _, project in ipairs(projects) do
        local t = project.sessions[project.name]
        assert.equal(project.layout, t and t:layout_of())
        if project.layout then
          slots[project.layout] = t.win
        end
      end
      assert.equal(1 + vim.tbl_count(slots), #api.nvim_tabpage_list_wins(0))
    end)
  end)
end)
