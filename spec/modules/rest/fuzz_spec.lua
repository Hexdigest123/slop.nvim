local h = require("helpers")
local fuzz = require("fuzz")

describe("rest request chains", function()
  it("preserves millisecond timeouts at any decimal precision", function()
    local parse = require("slop.modules.rest.parser").parse_duration
    fuzz.check(42013, 36, function(rand)
      local unit = ({ "ms", "s", "min" })[rand(3)]
      local factor = ({ ms = 1, s = 1000, min = 60000 })[unit]
      local whole, digits = rand(0, 100), rand(0, 999999)
      local expected = whole * factor + math.floor(digits * factor / 1000000)
      local decimal = ("%d.%06d"):format(whole, digits) .. ("0"):rep(rand(0, 350))
      assert.equal(expected, parse(decimal .. unit))
    end)
  end)

  it("keeps dotted variable names distinct from response references across the body separator", function()
    local parser = require("slop.modules.rest.parser")
    local chain = require("slop.modules.rest.chain")
    local runner = require("slop.modules.rest.runner")
    fuzz.check(51637, 32, function(rand)
      local kind = rand(2) == 1 and "body" or "headers"
      local key = "order.response." .. kind .. ({ "_id", "-count", "2" })[rand(3)]
      local ref, early = "{{" .. key .. "}}", rand(2) == 1
      local literal = "@" .. key .. " = body"
      local lines = {
        early and ("@" .. key .. " = early") or "# no declaration yet",
        "### item",
        "POST /" .. ref,
        "X-Id: " .. ref,
        "@" .. key .. " = late",
        "@" .. key .. " = later",
        rand(2) == 1 and "" or " \t",
        literal,
        ref,
        "",
        "### draft",
      }
      local text = table.concat(lines, rand(2) == 1 and "\r\n" or "\n")
      local parsed = parser.parse(vim.split(text, "\n"))
      local req = assert(parser.at(parsed, 8))
      local values = parser.file_vars(parsed, req)
      local expected = early and "early" or "late"
      assert.equal(early and 3 or 2, #parsed.vars)
      assert.same({}, (chain.deps(req, values)))
      local opts = { ctx = { file = values, process = false }, timeout = 1000, follow_redirects = false }
      local resolved = assert(runner.resolve(req, opts))
      assert.equal("/" .. expected, resolved.url)
      assert.same({ { "X-Id", expected } }, resolved.headers)
      assert.equal(literal .. "\n" .. expected, resolved.body)
    end)
  end)

  it("keeps POSTs with the same URL distinct after a query edit or deletion", function()
    local parser = require("slop.modules.rest.parser")
    local history = require("slop.modules.rest.history")
    fuzz.check(41281, 24, function(rand)
      local blocks = {}
      local function requests()
        return parser.parse(vim.split(table.concat(blocks, "\n"), "\n")).requests
      end
      local title = rand(2) == 1 and "###" or "### push"
      for i = 1, rand(2, 6) do
        blocks[i] = title .. "\nPOST /items\n\nitem=" .. i
      end
      local before, i = requests(), rand(#blocks)
      local fp = history.fingerprint(before[i], before)
      blocks[i] = blocks[i]:gsub("/items", "/items?q=" .. rand(99))
      local edited = requests()
      assert.equal(edited[i], history.locate(edited, fp))
      table.remove(blocks, i)
      assert.is_nil(history.locate(requests(), fp))
    end)
  end)

  it("reuses just the successful prefix after a dependency fails", function()
    vim.cmd.cd(h.tmpdir("rest-fuzz"))
    vim.notify = function() end
    require("slop").setup({ ai = false, rest = { cookies = false, env_file = false, process_env = false } })
    vim.bo.filetype = "http"
    local api = require("slop.modules.rest.api")
    local runner = require("slop.modules.rest.runner")

    fuzz.check(8464, 16, function(rand)
      api.reset()
      local n = rand(2, 7)
      local ids, timeouts, lines = { [0] = "start" }, {}, { "@base = https://one.test" }
      for i = 1, n do
        ids[i] = "123456789012345" .. rand(100, 999)
        timeouts[i] = rand(1, 60000)
        local value = i == 1 and ids[0] or "{{s" .. (i - 1) .. ".response.body.$.id}}"
        local ref = "{{arg" .. i .. "}}"
        -- Extra edges to earlier ancestors must neither reorder nor repeat the steps.
        vim.list_extend(lines, {
          "### s" .. i,
          i > 2 and "# @depends s" .. rand(i - 2) or "# first steps",
          ("# @timeout %.3fs"):format(timeouts[i] / 1000),
          "GET {{base}}/" .. i,
          "  ?from=" .. ref,
          "X-From: " .. ref,
          "@arg" .. i .. " = " .. value,
          "",
          ref,
        })
      end
      vim.api.nvim_buf_set_lines(0, 0, -1, false, lines)
      local target = assert(api.find("s" .. n))
      local next_step, fail = 1, rand(n - 1)
      runner.execute = function(r, cb)
        local i = next_step
        next_step = i + 1
        assert.equal("https://one.test/" .. i .. "?from=" .. ids[i - 1], r.url)
        assert.same({ { "X-From", ids[i - 1] } }, r.headers)
        assert.equal(ids[i - 1], r.body)
        assert.equal(timeouts[i], r.timeout)
        if i == fail then
          cb({ status = rand(2) == 1 and 500 or 200, body = "{}", headers = {} })
        else
          cb({ status = 200, body = '{"id":' .. ids[i] .. "}", headers = {} })
        end
      end
      api.run(target, { show = false })
      assert.matches("failed", api.results().err)
      assert.equal(fail + 1, next_step)
      local preview = assert(api.plan(target.name))
      assert.equal(n, #preview)
      for i, line in ipairs(preview) do
        assert.equal(i < fail, line:find("%[cached%]") ~= nil, line)
      end
      next_step, fail = fail, nil
      api.run(target, { show = false })
      local entry, failed = api.results()
      assert.is_nil(failed)
      assert.is_nil(assert(entry).err)
      assert.equal(n + 1, next_step)
    end)
  end)
end)
