local fuzz = require("fuzz")

describe("shared data handling", function()
  it("keeps the same discovery order, depth and skipped subtrees under literal directory names", function()
    local h = require("helpers")
    local project = require("slop.core.project")
    local base = h.tmpdir("tree")
    local plain, literal = base .. "/plain", base .. "/$HOME"
    local subdirs = { "app", "app/src", "other", "other/deep", "other/deep/nested" }
    for _, root in ipairs({ plain, literal }) do
      h.write(root .. "/main.lua", "")
      for _, dir in ipairs(subdirs) do
        h.write(root .. "/" .. dir .. "/file.lua", "")
      end
    end
    local function list(iter)
      local items = {}
      for name, kind in iter do
        items[#items + 1] = { name, kind }
      end
      return items
    end
    fuzz.check(83091, 12, function(rand)
      local skip = subdirs[rand(0, #subdirs)]
      local opts = {
        depth = rand(1, 5),
        skip = function(name)
          return name ~= skip
        end,
      }
      assert.same(list(vim.fs.dir(plain, opts)), list(project.entries(literal, opts)))
    end)
  end)

  it("keeps literal project and Git paths through discovery and relative display", function()
    local h = require("helpers")
    local project, git = require("slop.core.project"), require("slop.core.git")
    local base = h.tmpdir("names")
    local names = { "$HOME", "dir.$HOME", "$SLOP_PATH_PART", "café", "two words", "a[b]", "文" }
    local saved = vim.env.SLOP_PATH_PART
    vim.env.SLOP_PATH_PART = "."
    fuzz.check(53933, 24, function(rand)
      local root = base .. "/" .. names[rand(#names)]
      local rel = "src/" .. names[rand(#names)] .. ".lua"
      local path = root .. "/" .. rel
      vim.fn.mkdir(root .. "/.git", "p")
      h.write(path, "example")
      h.write(root .. "/src/level.txt", "")
      assert.equal(root, git.root(path))
      assert.equal(root .. "/.git", git.git_dir(path))
      assert.equal(root, project.find_root(path, { ".git", "level.txt" }))
      assert.equal(root .. "/src", project.find_root(path, { { ".git", "level.txt" } }))
      assert.equal(
        root .. "/src",
        project.find_root(path, {
          function(name)
            return name == "level.txt"
          end,
        })
      )
      assert.equal(rel, project.relpath(path, root))
    end)
    vim.env.SLOP_PATH_PART = saved
  end)

  it("keeps an exclusive Visual selection ending at column zero characterwise", function()
    local util = require("slop.core.util")
    local saved = vim.o.selection
    vim.o.selection = "exclusive"
    local lines = { "", "abc", "é", "文", "αβγ", "    ", "λ\t" }
    fuzz.check(5819, 40, function(rand)
      local text = {}
      for i = 1, rand(2, 8) do
        text[i] = lines[rand(#lines)]
      end
      vim.api.nvim_buf_set_lines(0, 0, -1, false, text)
      local keys = rand(2) == 1 and "gg0vG0" or "G0vgg0"
      vim.cmd("silent normal! " .. keys .. "y")
      local expected = vim.fn.getreg("0", 1, 1)
      vim.cmd("normal! " .. keys)
      local range, linewise = util.take_visual_region(0)
      assert.is_false(linewise)
      assert.same(expected, util.range_text(0, assert(range)))
      assert.equal("n", vim.fn.mode())
    end)
    vim.o.selection = saved
  end)

  it("matches native yanks when a reversed selection starts on a line break", function()
    local util = require("slop.core.util")
    local selection, virtualedit = vim.o.selection, vim.o.virtualedit
    local lines = { "", "\t", "abc", "é", "文", "αβγ", "    ", "🦊" }
    fuzz.check(36913, 48, function(rand)
      vim.o.selection = rand(2) == 1 and "inclusive" or "exclusive"
      vim.o.virtualedit = rand(2) == 1 and "" or "onemore"
      local text = {}
      for i = 1, rand(2, 7) do
        text[i] = lines[rand(#lines)]
      end
      text[#text] = lines[rand(2, #lines)]
      vim.api.nvim_buf_set_lines(0, 0, -1, false, text)
      vim.cmd("normal! G0vgg$")
      local range = util.visual_range(0)
      vim.cmd("silent normal! y")
      assert.same(vim.fn.getreg("0", 1, 1), util.range_text(0, range))
      assert.same(range, util.visual_range(0))
    end)
    vim.o.selection, vim.o.virtualedit = selection, virtualedit
  end)

  it("preserves event boundaries and payloads across arbitrary SSE chunks", function()
    local http = require("slop.core.http")
    local endings = { "\n", "\r\n", "\r" }
    local values = { "", "\tindent", " two", "one:two", "λ", "🦊", "end " }
    fuzz.check(7049, 80, function(rand)
      local nl = endings[rand(#endings)]
      local wire = rand(2) == 1 and "\239\187\191" or ""
      local expected, got = {}, {}
      for i = 1, rand(1, 5) do
        local a, b = values[rand(#values)], values[rand(#values)]
        wire = wire .. "event: e" .. i .. nl .. "data:" .. a .. nl .. ": comment" .. nl .. "data: " .. b .. nl .. nl
        expected[i] = { event = "e" .. i, data = a:gsub("^ ", "") .. "\n" .. b }
      end
      local feed = http.sse_decoder(function(event)
        got[#got + 1] = event
      end)
      local pos = 1
      while pos <= #wire do
        local size = rand(1, 11)
        feed(wire:sub(pos, pos + size - 1))
        pos = pos + size
      end
      assert.same(expected, got)
      feed(nil)
      assert.same(expected, got)
    end)
  end)

  it("keeps every diff within its byte budget without splitting characters", function()
    local patch = require("slop.core.patch")
    local util = require("slop.core.util")
    fuzz.check(30499, 60, function(rand)
      local files = {}
      for i = 1, rand(1, 15) do
        local name = ("文"):rep(rand(1, 25)) .. "/" .. i .. ".txt"
        files[i] = ("diff --git a/%s b/%s\n@@ -1 +1 @@\n-old\n+%s\n"):format(name, name, ("α"):rep(rand(1, 120)))
      end
      local diff = table.concat(files)
      local limit = rand(1, 1500)
      local text, info, cut = patch.budget(diff, { max_chars = limit })
      assert.equal(#files, #info)
      assert.equal(#diff > limit, cut)
      assert.truthy(#text <= limit, ("%d bytes with budget %d"):format(#text, limit))
      assert.equal(util.utf8(text), text)
      if not cut then
        assert.equal(diff, text)
      end
    end)
  end)
end)
