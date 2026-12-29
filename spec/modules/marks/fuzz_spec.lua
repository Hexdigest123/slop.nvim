local h = require("helpers")
local api = vim.api

local function index(list, path)
  for i, item in ipairs(list) do
    if item.path == path then
      return i
    end
  end
end

it("keeps each set's order and cursors through edits, jumps, external deletions and reloads", function()
  local root = h.tmpdir("marks")
  vim.fn.mkdir(root .. "/.git")
  local files = { "a.lua", " a.lua", "a.lua ", "two words.lua", "sub/a.lua" }
  for _, path in ipairs(files) do
    h.write(root .. "/" .. path, "abcd\nefgh\nijkl\n")
  end
  vim.cmd.cd(root)
  require("slop").setup({ marks = { notify = false } })
  local marks = require("slop").marks
  local store = require("slop.modules.marks.store")
  local project = require("slop.core.project")

  local sets, active = { default = {}, review = {} }, "default"
  local function entry(path)
    return { path = path, file = root .. "/" .. path, row = 1, col = 0 }
  end

  require("fuzz").check(8051, 100, function(rand, i)
    local list, op = sets[active], rand(12)
    if op <= 4 then
      local path = files[rand(#files)]
      local n = index(list, path) or #list + 1
      list[n] = list[n] or entry(path)
      assert.equal(n, marks.add(rand(2) == 1 and "./" .. path or list[n].file))
    elseif op == 5 then
      local path = files[rand(#files)]
      local n = index(list, path)
      assert.equal(n ~= nil, marks.remove(path))
      if n then
        table.remove(list, n)
      end
    elseif op == 6 then
      marks.clear()
      sets[active] = {}
    elseif op == 7 then
      active = active == "default" and "review" or "default"
      assert.is_true(marks.set(active))
    elseif op <= 9 then
      local lines, edited = { "" }, {}
      for _ = 1, rand(2 * #files) do
        local path = files[rand(#files)]
        lines[#lines + 1] = path
        if not index(edited, path) then
          edited[#edited + 1] = list[index(list, path)] or entry(path)
        end
      end
      marks.toggle_menu()
      assert.equal("slopmarks", vim.bo.filetype)
      api.nvim_buf_set_lines(0, 0, -1, false, lines)
      marks.toggle_menu()
      sets[active] = edited
    elseif op == 10 and #list > 0 then
      local n = rand(#list)
      table.remove(list, n)
      if #list == 0 then
        assert.equal(0, vim.fn.delete(marks.file()))
      else
        local disk = assert(project.read_json(marks.file()))
        table.remove(disk.marks, n)
        assert(project.write_json(marks.file(), disk))
      end
    elseif #list > 0 then
      local n = rand(#list)
      local item = list[n]
      assert.is_true(marks.select(n))
      assert.equal(item.file, api.nvim_buf_get_name(0))
      assert.same({ item.row, item.col }, api.nvim_win_get_cursor(0))
      item.row, item.col = rand(3), rand(0, 3)
      api.nvim_win_set_cursor(0, { item.row, item.col })
      vim.cmd.bwipeout() -- the next jump must restore the saved cursor
    end
    if i % 10 == 0 then
      store.flush()
      store.reset()
    end
    assert.equal(active, marks.current_set())
    assert.same(sets[active], marks.list())
  end)
end)

it("merges menu and disk edits in the outgoing set across buffer projects", function()
  local roots, active = { h.tmpdir("one"), h.tmpdir("two") }, { "default", "default" }
  local names = { "a.lua", "two words.lua", "src/a.lua", "文.lua", "other.lua" }
  for _, root in ipairs(roots) do
    vim.fn.mkdir(root .. "/.git")
    for _, name in ipairs(names) do
      h.write(root .. "/" .. name, "abcd\nefgh\nijkl\n")
    end
  end
  vim.cmd.cd(roots[1])
  require("slop").setup({ marks = { scope = "buffer", notify = false } })
  local marks = require("slop").marks
  local project = require("slop.core.project")
  local store = require("slop.modules.marks.store")

  require("fuzz").check(19531, 32, function(rand)
    local i, pool = rand(2), vim.list_slice(names)
    local function take()
      return table.remove(pool, rand(#pool))
    end
    local kept, local_drop, remote_drop, added, extra = take(), take(), take(), take(), take()
    vim.cmd.edit(vim.fn.fnameescape(roots[i] .. "/" .. kept))
    assert.equal(active[i], marks.current_set())
    local file = marks.file()
    assert(vim.startswith(file, roots[i] .. "/"))
    assert(project.write_json(file, { marks = { local_drop, kept, remote_drop } }))
    local cursor = { path = kept, row = rand(2, 3), col = rand(0, 3) }
    api.nvim_win_set_cursor(0, { cursor.row, cursor.col })
    marks.toggle_menu()
    assert.equal(file, marks.file())
    assert.same({ 2, 0 }, api.nvim_win_get_cursor(0))

    -- Each editor removes a different mark and adds one. The local cursor wins on the surviving mark.
    local remote = { path = extra, row = rand(3), col = rand(0, 3) }
    local new = { path = added, row = 1, col = 0 }
    local first, second = cursor, new
    if rand(2) == 1 then
      first, second = second, first
    end
    api.nvim_buf_set_lines(0, 0, -1, false, { first.path, remote_drop, "", second.path, "./" .. first.path })
    assert(project.write_json(file, { marks = { remote, kept, local_drop } }))
    if rand(2) == 1 then
      vim.cmd("wincmd p")
    end
    active[i] = active[i] == "default" and "review" or "default"
    assert.is_true(marks.set(active[i]))
    assert.equal(active[i], marks.current_set())
    assert.same({ first, second, remote }, project.read_json(file).marks)
    vim.cmd.bwipeout()
    store.flush()
    store.reset()
  end)
end)
