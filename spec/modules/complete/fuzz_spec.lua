local check = require("fuzz").check
local pp = require("slop.modules.complete.postprocess")
local Cache = require("slop.modules.complete.cache")

describe("completion properties", function()
  it("keeps the insertion intact as a reply echoes any prefix of the cursor suffix", function()
    local brackets = { { "f(", ")" }, { "a[", "]" }, { "{", "}" }, { "List<", ">" } }
    local values = { "x", "größe", "变量", '"🙂"', '"\\")]"' }
    local cache = Cache.new(4)
    check(1765359, 80, function(rand, i)
      local before, after = "v" .. i .. "=", ({ "", ";", ",", " {" })[rand(4)]
      for _ = 1, rand(1, 4) do
        local pair = brackets[rand(#brackets)]
        before, after = before .. pair[1], pair[2] .. after
      end
      local value = values[rand(#values)]
      for _ = 1, rand(0, 3) do
        local pair = brackets[rand(#brackets)]
        value = pair[1] .. value .. pair[2]
      end
      if rand(4) == 1 then
        before, after = before .. "'", "'" .. after
        value = "it\\'s " .. value
      end
      local ctx = { before = before, after = after, multiline = false, chat = rand(2) == 1 }
      local reply = (ctx.chat and "\r\n" .. before or "") .. value
      for n = 0, #after do
        local raw = pp.partial(reply .. after:sub(1, n), ctx)
        assert.equal(value, pp.preview(raw, ctx), before .. "|" .. after)
      end
      local items = pp.process_all({ reply, reply .. after .. "\r\nmore" }, ctx)
      assert.same({ value }, items)
      cache:put(before, after, items)
      local cut = vim.fn.byteidx(value, rand(0, vim.fn.strchars(value) - 1))
      local prefix = before .. value:sub(1, cut)
      assert.same({ value:sub(cut + 1) }, cache:get(prefix, after))
      assert.is_nil(cache:get(prefix, after .. "x"))
      assert.same(items, cache:get(before, after))
    end)
  end)

  it("removes just the outer closing lines supplied by the document, comparing indentation by width", function()
    check(314159, 60, function(rand)
      local depth, ts = rand(1, 6), rand(1, 8)
      local lines, doc = { "" }, { "" }
      for i = 1, depth do
        lines[#lines + 1] = ("\t"):rep(i) .. "if x then"
      end
      lines[#lines + 1] = ("\t"):rep(depth + 1) .. "run()"
      for i = depth, 0, -1 do
        lines[#lines + 1] = ("\t"):rep(i) .. "end"
      end
      local shared = rand(0, depth + 1)
      for i = shared - 1, 0, -1 do
        doc[#doc + 1] = (" "):rep(i * ts) .. "end"
      end
      local ctx = { before = "function f()", after = "", next_lines = doc, expandtab = rand(2) == 1, tabstop = ts }
      local want = table.concat(lines, "\n", 1, #lines - shared)
      if ctx.expandtab then
        want = want:gsub("\t", (" "):rep(ts))
      end
      local reply = table.concat(lines, "\r\n") .. "\r\nunrelated()"
      assert.equal(want, pp.process(reply, ctx))
      local raw, stopped = pp.partial(reply, ctx)
      assert.is_true(stopped)
      assert.equal(want, pp.preview(raw, ctx))
    end)
  end)

  it("stops a streamed chat continuation at the same line as the complete reply", function()
    local leads = { "})", "))", "])", "});", "result", "end" }
    check(892361, 60, function(rand)
      local indent, lead = (" "):rep(rand(1, 6)), leads[rand(#leads)]
      local ctx = { before = indent .. lead, after = "", chat = true, max_lines = rand(0, 7) }
      local lines = { "" }
      for i = 1, rand(1, 5) do
        lines[#lines + 1] = indent .. ".step" .. i .. "()"
      end
      local want = table.concat(lines, "\n", 1, math.min(ctx.max_lines, #lines))
      lines[1] = rand(2) == 1 and lead or ""
      lines[#lines + 1] = "unrelated()"
      local reply = table.concat(lines, rand(2) == 1 and "\r\n" or "\n") .. "\n"
      assert.equal(want, pp.process(reply, ctx))
      local pos = 0
      repeat
        pos = math.min(#reply, pos + rand(1, 9))
        local chunk = reply:sub(1, pos)
        local raw, stopped = pp.partial(chunk, ctx)
        if stopped then
          assert.equal(want, pp.process(raw, ctx), vim.inspect({ ctx, chunk }))
          return
        end
        if #chunk >= #lead then
          assert.equal(pp.process(chunk, ctx), pp.preview(raw, ctx))
        end
      until pos == #reply
      error("stream missed both the dedent and the line limit")
    end)
  end)

  it("trims an overlapping run of closing tags even when the line budget ends inside it", function()
    check(306947, 60, function(rand)
      local depth = rand(1, 13)
      local lines, doc = { "" }, { "" }
      for i = 1, depth do
        lines[#lines + 1] = ("\t"):rep(i) .. "<box" .. i .. ">"
      end
      lines[#lines + 1] = ("\t"):rep(depth + 1) .. "内容"
      local shared = rand(0, depth + 1)
      for i = depth, 0, -1 do
        local close = "</box" .. i .. ">"
        lines[#lines + 1] = ("\t"):rep(i) .. close
        if i < shared then
          doc[#doc + 1] = ("  "):rep(i) .. close
        end
      end
      local max = rand(#lines - shared, #lines + 1)
      local ctx = { before = "<box0>", after = "", next_lines = doc, tabstop = 2, max_lines = max }
      local want = table.concat(lines, "\n", 1, #lines - shared)
      local reply = table.concat(lines, "\n") .. "\nother\n"
      assert.equal(want, pp.process(reply, ctx))
      local raw, done = pp.partial(reply, ctx)
      assert.is_true(done)
      assert.equal(want, pp.preview(raw, ctx))
    end)
  end)

  it("recognizes echoed punctuation with different spacing around calls and generic types", function()
    local spaces = { "", " ", "  ", "\t" }
    check(478201, 60, function(rand)
      local n, m = rand(1, 4), rand(0, 3)
      local generic = rand(2) == 1
      local open, last = generic and "List<" or "f(", generic and ">" or ")"
      local before, close = open:rep(n) .. spaces[rand(#spaces)], last:rep(n)
      local value = generic and "T" or '"🙂)"'
      for _ = 1, m do
        value = open .. spaces[rand(#spaces)] .. value .. spaces[rand(#spaces)] .. last
      end
      local punct = ({ ";", ",", ":", "{" })[rand(4)]
      local after = spaces[rand(#spaces)] .. close .. spaces[rand(#spaces)] .. punct
      local echo = close .. spaces[rand(#spaces)] .. punct
      local ctx = { before = before, after = after, multiline = rand(2) == 1 }
      assert.is_true(pp.valid_mid_line(after))
      for i = 0, #echo do
        local raw = pp.partial(value .. echo:sub(1, i), ctx)
        assert.equal(value, pp.preview(raw, ctx), vim.inspect({ before, after, raw }))
      end
      if ctx.multiline then
        local reply = value .. echo .. spaces[rand(#spaces)] .. "\r\n  + x"
        assert.equal(value .. "\n  + x", pp.process(reply, ctx))
      end
    end)
  end)
end)
