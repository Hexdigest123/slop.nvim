--- A course adds sections and exercises. Only stable topic names go into the save file.
local M = {}

function M.build()
  local book = { pages = {}, index = {} }
  local t, section = {}, nil

  local function line(s)
    return type(s) == "string" and s ~= "" and not s:find("\n", 1, true)
  end

  function t.section(name)
    assert(line(name), "Expected a section name")
    section = name
  end

  local function add(id, title, page)
    assert(section and id:match("^[a-z][a-z0-9-]*$") and not book.index[id], "Invalid lesson: " .. id)
    assert(id ~= "open" and id ~= "list" and id ~= "reset", "Reserved lesson: " .. id)
    assert(line(title) and line(page.note), "Invalid title or note: " .. id)
    if page.steps then
      assert(vim.islist(page.steps) and #page.steps > 0, "Missing steps: " .. id)
      for _, step in ipairs(page.steps) do
        assert(line(step[1]) and line(step[2]) and type(step[3]) == "string", "Invalid step: " .. id)
        if step[1]:sub(1, 1) == "@" then
          assert(line(require("slop.modules.learn.keys").resolve(step[1])), "Unknown key: " .. step[1])
        end
      end
    else
      assert(line(page.goal) and line(page.hint) and type(page.sample) == "string", "Invalid exercise: " .. id)
      if page.row then
        assert(page.row >= 1 and page.row <= #vim.split(page.sample, "\n"), "Invalid line: " .. id)
      else
        assert(type(page.answer) == "string", "Missing answer: " .. id)
      end
    end
    page.id, page.title, page.section = id, title, section
    table.insert(book.pages, page)
    book.index[id] = #book.pages
  end

  -- The | in a sample marks the starting cursor. It is not part of the exercise.
  function t.edit(id, title, note, goal, sample, answer, hint, preview)
    add(id, title, { note = note, goal = goal, sample = sample, answer = answer, hint = hint, preview = preview })
  end

  function t.find(id, title, note, goal, sample, row, hint)
    add(id, title, { note = note, goal = goal, sample = sample, row = row, hint = hint })
  end

  -- Each step is { keys, task, sample result, hide_keys_until_hint? }.
  function t.keys(id, title, note, steps)
    add(id, title, { note = note, steps = steps })
  end

  require("slop.modules.learn.lessons")(t)
  local extra = require("slop.config").get("learn").course
  if extra ~= "" then
    local count = #book.pages
    section = nil
    local ok, err = pcall(function()
      require(extra)(t)
    end)
    if not ok then
      -- A broken local course must not hide the built-in lessons.
      while #book.pages > count do
        book.index[table.remove(book.pages).id] = nil
      end
      vim.notify_once("Slop learn: " .. tostring(err), vim.log.levels.WARN)
    end
    book.extra = book.pages[count + 1]
  end
  return book
end

return M
