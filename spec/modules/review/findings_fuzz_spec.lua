local h = require("helpers")
local fuzz = require("fuzz")
local api = vim.api
local run = require("slop.modules.review.run")

it("numbers exactly the new rows in each hunk, including blank context and lines resembling headers", function()
  local samples = { "", "\t", "α", "+++ b/other", "--- a/other", "@@ -8 +9 @@", "diff --git a/x b/x" }
  fuzz.check(71117, 64, function(rand)
    local old, new, context = {}, {}, rand(0, 4)
    for i = 1, rand(6, 32) do
      old[i] = samples[rand(#samples)]
      if rand(4) ~= 1 then
        new[#new + 1] = old[i]
      end
      if rand(4) == 1 then
        new[#new + 1] = "insert " .. i
      end
    end
    new[#new + 1] = "end"
    local a, b = table.concat(old, "\n") .. "\n", table.concat(new, "\n") .. (rand(2) == 1 and "\n" or "")
    local diff = "diff --git a/src b/src\n" .. vim.text.diff(a, b, { ctxlen = context })
    local expected, numbered = {}, {}
    local edits = vim.text.diff(a, b, { result_type = "indices" })
    ---@cast edits integer[][]
    for _, edit in ipairs(edits) do
      local first = edit[3] + (edit[4] == 0 and 1 or 0)
      for i = math.max(1, first - context), math.min(#new, first + edit[4] - 1 + context) do
        expected[i] = new[i]
      end
    end
    for n, line in run.number(diff):gmatch("\n *(%d+) [+ ] ([^\n]*)") do
      numbered[tonumber(n)] = line
    end
    assert.same(expected, numbered, diff)
    assert.same(expected, run.shown(diff).src, diff)
  end)
end)

it("parses formatted paths, ranges and columns without changing the message", function()
  local paths = { "src/α.lua", "my file.md", "lib:2/a.txt", "Build Notes", "Makefile" }
  local formats = { "%s:%s", "`%s`:%s", "**%s**:%s", "`%s:%s`", "**%s:%s**" }
  fuzz.check(71119, 48, function(rand)
    local path, first = paths[rand(#paths)], rand(100)
    local last = first + rand(0, 6)
    local prefix = rand(2) == 1 and "L" or ""
    local location = prefix .. first
    if last > first then
      if rand(2) == 1 then
        location = location .. ":" .. rand(80)
      end
      location = location .. (rand(2) == 1 and "-" or "–") .. prefix .. last
    end
    if rand(2) == 1 then
      location = location .. ":" .. rand(80)
    end
    local label = ({ "warning:", "[warn] – ", "**Warning:** " })[rand(3)]
    local text = "`–flag` fails for 1–2"
    local separator = rand(2) == 1 and ": " or " – "
    local reply = "- " .. formats[rand(#formats)]:format(path, location) .. separator .. label .. text
    local expected = { path = path, first = first, last = last, severity = "warning", text = text }
    assert.same({ expected }, run.parse(reply), reply)
  end)
end)

it("uses the same surrounding lines to locate duplicate findings in open and closed files", function()
  local comments = require("slop.modules.review.comments")
  local root = h.tmpdir("findings")
  local open, closed = root .. "/open", root .. "/closed"
  vim.cmd.edit(open)
  fuzz.check(71123, 24, function(rand)
    local lines = {}
    for i = 1, rand(1, 5) do
      lines[i] = ({ "", "return", "  α" })[rand(3)]
    end
    local now = vim.list_extend({ "a" }, lines)
    vim.list_extend(now, { "b", "c" })
    vim.list_extend(now, lines)
    now[#now + 1] = "d"
    local first, target, around = 2, #lines + 4, { "c", "d" }
    if rand(2) == 1 then
      first, target, around = target, first, { "a", "b" }
    end
    api.nvim_buf_set_lines(0, 0, -1, false, now)
    for _, path in ipairs({ open, closed }) do
      local c = { path = path, first = first, last = first + #lines - 1, lines = lines, around = around, text = "here" }
      comments.add(c, now)
    end
    local items = run.items()
    assert.equal(2, #items)
    for _, item in ipairs(items) do
      assert.same({ target, target + #lines - 1 }, { item.lnum, item.end_lnum }, item.filename)
    end
    comments.remove(function()
      return true
    end)
  end)
end)
