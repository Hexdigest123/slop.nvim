local fuzz = require("fuzz")

describe("AI response and context boundaries", function()
  it("only previews prefixes of the first completion as fences and separators arrive", function()
    local fim = require("slop.services.ai.chat_fim")
    local bodies = { "foo()", "\n  return true", "café", "one\n\ttwo", "Vec<T", "print(`word`)" }
    local fences = { "```lua", "```c#", "``` c++  ", "```js title=example.js", "```" }
    fuzz.check(3721, 80, function(rand)
      local body = bodies[rand(#bodies)]
      local wanted = body
      local answer = rand(2) == 1 and (fences[rand(#fences)] .. "\n" .. body .. ("\n"):rep(rand(0, 3)) .. "```") or body
      if rand(3) == 1 then
        answer = "<END>\n```\n```\n<END>\n" .. answer
      end
      if rand(2) == 1 then
        -- Newlines immediately after </think> separate the reasoning from the answer.
        if answer == body then
          wanted = body:gsub("^\n+", "")
        end
        answer = "<think>checking</think>\n" .. answer
      end
      answer = answer .. "\n<END>\nsecond"
      if rand(2) == 1 then
        answer = answer:gsub("\n", "\r\n")
      end
      local expected = fim.parse(answer)
      assert.equal(wanted, expected[1])
      local shown, pos = "", 0
      while pos < #answer do
        pos = pos + rand(1, 6)
        local partial = fim.first_partial(answer:sub(1, pos))
        assert.is_true(vim.startswith(expected[1], partial), vim.inspect({ answer, partial }))
        assert.is_true(vim.startswith(partial, shown))
        shown = partial
      end
      assert.equal(expected[1], shown)
    end)
  end)

  it("budgets recent edits including the comment delimiters on every line", function()
    local ctx = require("slop.services.ai.context")
    local edits = require("slop.services.ai.context.edits")
    local api = vim.api
    local buf = api.nvim_create_buf(true, false)
    api.nvim_buf_set_name(buf, require("helpers").tmpdir() .. "/file.lua")
    vim.bo[buf].filetype = "lua"
    local styles = { "-- %s", "/* %s */", "<!-- %s -->", "" }
    fuzz.check(1279, 24, function(rand)
      edits.reset()
      vim.bo[buf].commentstring = styles[rand(#styles)]
      api.nvim_buf_set_lines(buf, 0, -1, false, { "before" })
      edits.snapshot(buf)
      api.nvim_buf_set_lines(buf, 0, -1, false, vim.split(("a\n"):rep(rand(1, 60)), "\n"))
      edits.flush(buf)
      assert.equal(1, #edits.events())
      local budget = rand(1000, 4000)
      local c = ctx.fim(buf, 0, 0, { budget = budget, neighbors = false, ring = false, scope = false })
      local used = c.parts.edits == "" and 0 or #c.parts.edits + 1
      assert.truthy(used <= ctx.split_budget(budget).volatile, ("%d bytes with budget %d"):format(used, budget))
    end)
    edits.reset()
    api.nvim_buf_delete(buf, { force = true })
  end)

  it("distinguishes missing completion counts from zero in partial usage reports", function()
    local usage = require("slop.services.ai.usage")
    fuzz.check(1889, 40, function(rand)
      local input, output = rand(0, 1000), rand(2) == 1 and rand(0, 500) or nil
      local data = vim.json.encode({ usage = { prompt_tokens = input, completion_tokens = output } })
      assert.same({ input = input, output = output }, usage.event({ data = data }))
    end)
  end)
end)
