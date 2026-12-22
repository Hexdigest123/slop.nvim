local h = require("helpers")

describe("services.ai.context", function()
  local ctx, secrets
  local api = vim.api

  local function file_buf(path, lines, ft)
    h.write(path, table.concat(lines, "\n") .. "\n")
    vim.cmd.edit(vim.fn.fnameescape(path))
    local b = api.nvim_get_current_buf()
    if ft then
      vim.bo[b].filetype = ft
    end
    return b
  end

  --- A PEM body line: 64 base64 characters at column 0, with a marker that makes a leak easy to find.
  local function pem_body(i)
    return ("MIIEkeyBODY%02d"):format(i) .. string.rep("Q", 51)
  end

  --- `lines` wrapped in a private key block (markers at column 0).
  local function pem(n)
    local out = { "-----BEGIN RSA PRIVATE KEY-----" }
    for i = 1, n do
      out[#out + 1] = pem_body(i)
    end
    out[#out + 1] = "-----END RSA PRIVATE KEY-----"
    return out
  end

  local function valid_utf8(s)
    local i = 1
    while i <= #s do
      local c = s:byte(i)
      local len = c < 0x80 and 1 or c >= 0xF0 and 4 or c >= 0xE0 and 3 or c >= 0xC0 and 2 or 0
      if len == 0 then
        return false
      end
      for j = i + 1, i + len - 1 do
        local b = s:byte(j)
        if not b or b < 0x80 or b >= 0xC0 then
          return false
        end
      end
      i = i + len
    end
    return true
  end

  before_each(function()
    h.reset()
    vim.notify = function() end
    vim.cmd("silent! %bwipeout!")
    ctx = require("slop.services.ai.context")
    secrets = require("slop.core.secrets")
    require("slop.services.ai.context.edits").reset()
    secrets.register({
      name = "test",
      spans = function(_, lines, first_row)
        local out = {}
        for i, l in ipairs(lines) do
          local s, e = l:find("SECRET%w*")
          if s then
            out[#out + 1] = { row = first_row + i - 1, col = s - 1, end_col = e }
          end
        end
        return out
      end,
    })
  end)

  describe("budget helpers (pure, table-driven)", function()
    it("take_tail / take_head keep whole lines", function()
      local L = { "aaaa", "bb", "cccccc", "d" }
      local cases = {
        { "tail", 100, { "aaaa", "bb", "cccccc", "d" }, true },
        { "tail", 8, { "cccccc", "d" }, false },
        { "tail", 1, { "d" }, false },
        { "head", 7, { "aaaa", "bb" }, false },
        { "head", 2, { "aa" }, false },
        { "head", 100, L, true },
      }
      for _, c in ipairs(cases) do
        local fn = c[1] == "tail" and ctx.take_tail or ctx.take_head
        local got, done = fn(L, c[2])
        assert.are.same(c[3], got, c[1] .. " " .. c[2])
        assert.equal(c[4], done, c[1] .. " " .. c[2] .. " complete")
      end
      assert.are.same({ "xyz" }, (ctx.take_tail({ "abcxyz" }, 3)))
      assert.are.same({}, (ctx.take_tail({}, 3)))
      -- a share of 0 chars (any budget below 7 is a valid config): nothing kept, no "index out of range"
      assert.are.same({ { "" }, false }, { ctx.take_tail({ "a", "bc" }, 0) })
      assert.are.same({ { "" }, false }, { ctx.take_head({ "ab", "c" }, 0) })
    end)

    it("fim() works with any positive budget", function()
      local b = file_buf(h.tmpdir("tiny") .. "/t.lua", { "local a = 1", "local b = foo(2)", "return a" }, "lua")
      for _, budget in ipairs({ 1, 5, 6, 7, 20 }) do
        local ok, c = pcall(ctx.fim, b, 1, 14, { budget = budget, neighbors = false, recent_edits = false })
        assert(ok, c)
        assert.truthy(#c.prompt + #c.suffix <= 2 * budget + 40, budget)
      end
    end)

    it("split_budget is 35/15/35/15 and resolve_budget handles auto", function()
      assert.are.same({ prefix = 3500, suffix = 1500, stable = 3500, volatile = 1500 }, ctx.split_budget(10000))
      assert.equal(16000, ctx.resolve_budget("auto"))
      assert.equal(800, ctx.resolve_budget(800))
    end)

    it("pack keeps blocks in priority order within the budget", function()
      local kept, used = ctx.pack({ "aaaa", "bbbbbbbbbb", "cc", "" }, 9)
      assert.are.same({ "aaaa", "cc" }, kept)
      assert.equal(8, used)
    end)

    it("comment uses commentstring with a fallback", function()
      assert.are.same({ "-- a", "--" }, ctx.comment({ "a", "" }, "-- %s"))
      assert.are.same({ "/* x */" }, ctx.comment({ "x" }, "/* %s */"))
      assert.are.same({ "# y" }, ctx.comment({ "y" }, ""))
    end)

    it("apply_spans replaces right-to-left per row", function()
      assert.are.same(
        { "a=<r> b=<r>", "ok" },
        ctx.apply_spans({ "a=xx b=yyy", "ok" }, {
          { row = 5, col = 2, end_col = 4 },
          { row = 5, col = 7, end_col = 10 },
        }, 5, "<r>")
      )
    end)
  end)

  describe("fim()", function()
    it("prefix ends at the cursor, suffix starts with the rest of the line; header path marker", function()
      local dir = h.tmpdir("proj")
      vim.fn.mkdir(dir .. "/.git", "p")
      vim.cmd.cd(dir)
      local b = file_buf(dir .. "/src/app.lua", { "local a = 1", "local b = foo(2)", "return a" }, "lua")
      local c = ctx.fim(b, 1, 14, { neighbors = false, recent_edits = false, ring = false })
      assert.is_nil(c.blocked)
      assert.matches("^%-%- Path: src/app%.lua\n", c.prompt)
      assert.matches("local a = 1\nlocal b = foo%($", c.prompt)
      assert.equal("2)\nreturn a", c.suffix)
      assert.equal("local a = 1\nlocal b = foo(", c.parts.prefix)
      assert.matches("^Indentation: ", c.meta.indent)
      assert.equal("lua", c.meta.filetype)
    end)

    it("redacts secrets in prefix, suffix and across the cursor", function()
      local b = file_buf(h.tmpdir("r") .. "/x.lua", { "k = SECRET1", "v = SECRETABC + 1", "w = SECRET2" }, "lua")
      local c = ctx.fim(b, 1, 9, { neighbors = false, recent_edits = false, ring = false, scope = false })
      assert.falsy(c.prompt:find("SECRET", 1, true))
      assert.falsy(c.suffix:find("SECRET", 1, true))
      assert.matches("k = <redacted>\nv = <redacted>$", c.prompt)
      assert.equal("<redacted> + 1\nw = <redacted>", c.suffix)
    end)

    it("blocked buffers return blocked = true and no text", function()
      local b = file_buf(h.tmpdir("b") .. "/.env", { "TOKEN=abc" })
      local c = ctx.fim(b, 0, 3)
      assert.is_true(c.blocked)
      assert.equal("", c.prompt)
      assert.equal("", c.suffix)
    end)

    it("respects the budget: suffix ~15%, prefix gets the rest, cut on line boundaries", function()
      local lines = {}
      for i = 1, 400 do
        lines[i] = ("line %03d xxxxxxxxxxxxxxxxxxxxxxxxxx"):format(i)
      end
      local b = file_buf(h.tmpdir("big") .. "/big.txt", lines, "text")
      local c = ctx.fim(b, 200, 0, { budget = 2000, neighbors = false, recent_edits = false, ring = false })
      assert.truthy(#c.suffix <= 300 + 40)
      assert.truthy(#c.prompt <= 2000)
      assert.truthy(#c.prompt + #c.suffix <= 2000)
      assert.truthy(#c.prompt > 1500)
      -- whole lines only (besides the cursor line)
      local first_prefix_line = c.parts.prefix:match("^[^\n]*")
      assert.matches("^line %d%d%d x+$", first_prefix_line)
      assert.matches("^line 201", c.suffix)
      assert.is_false(c.meta.prefix_complete)
    end)

    it("unused prefix share flows to the suffix near the top of the file", function()
      local lines = { "top" }
      for i = 1, 300 do
        lines[#lines + 1] = ("after %03d yyyyyyyyyyyyyyyyyyyyyyyyy"):format(i)
      end
      local b = file_buf(h.tmpdir("top") .. "/t.txt", lines, "text")
      local c = ctx.fim(b, 0, 3, { budget = 2000, neighbors = false, recent_edits = false, ring = false })
      assert.truthy(#c.suffix > 1000, "suffix got " .. #c.suffix)
      assert.truthy(#c.prompt + #c.suffix <= 2000, ("%d + %d: %s"):format(#c.prompt, #c.suffix, c.prompt))
    end)

    it("adds scope signatures that fall above the prefix cut", function()
      local lines = { "function M.handler(req, res)" }
      for i = 1, 200 do
        lines[#lines + 1] = ("  local v%d = %d"):format(i, i)
      end
      lines[#lines + 1] = "  "
      lines[#lines + 1] = "end"
      local b = file_buf(h.tmpdir("sc") .. "/s.lua", lines, "lua")
      local c = ctx.fim(b, 201, 2, { budget = 1500, neighbors = false, recent_edits = false, ring = false })
      assert.matches("%-%- Enclosing scope of the code below:\n%-%- function M%.handler%(req, res%)", c.prompt)
      -- small function fully in the prefix: no scope block
      local b2 = file_buf(h.tmpdir("sc2") .. "/s2.lua", { "function f()", "  ", "end" }, "lua")
      local c2 = ctx.fim(b2, 1, 2, { neighbors = false, recent_edits = false, ring = false })
      assert.equal("", c2.parts.scope)
    end)

    it("redacts each enclosing signature at its own row below a private key", function()
      local lines = {
        "local key = [[-----BEGIN PRIVATE KEY-----",
        pem_body(1),
        pem_body(2),
        "-----END PRIVATE KEY-----]]",
        "local function outer(x)",
        "  local function inner(SECRET9, y)",
      }
      for i = 1, 150 do
        lines[#lines + 1] = ("    local v%d = %d"):format(i, i)
      end
      vim.list_extend(lines, { "    ", "  end", "end" })
      local b = file_buf(h.tmpdir("sc-key") .. "/test.lua", lines, "lua")
      local c = ctx.fim(b, #lines - 3, 4, { budget = 1500, neighbors = false, recent_edits = false, ring = false })
      assert.matches("outer%(x%)", c.parts.scope)
      assert.matches("inner%(<redacted>, y%)", c.parts.scope)
      assert.falsy(c.prompt:find("keyBODY", 1, true))
      assert.falsy(c.prompt:find("SECRET9", 1, true))
    end)

    it("includes diagnostics near the cursor", function()
      local b = file_buf(h.tmpdir("dg") .. "/d.lua", { "local x = y", "" }, "lua")
      local ns = api.nvim_create_namespace("test.diag")
      vim.diagnostic.set(
        ns,
        b,
        { { lnum = 0, col = 10, message = "undefined global 'y'", severity = vim.diagnostic.severity.WARN } }
      )
      local c = ctx.fim(b, 1, 0, { neighbors = false, recent_edits = false, ring = false })
      assert.matches(
        "%-%- Consider the following lua diagnostics from [^\n]*d%.lua:\n%-%- 1:11 %- undefined global 'y'",
        c.prompt
      )
    end)

    it("neighbour snippets: Jaccard picks the similar buffer, skips blocked ones, best last", function()
      local dir = h.tmpdir("nb")
      file_buf(
        dir .. "/other.lua",
        { "local function compute_total(items, tax_rate)", "  return items * tax_rate", "end" },
        "lua"
      )
      file_buf(dir .. "/unrelated.lua", { "print('hello world banana')" }, "lua")
      file_buf(dir .. "/.env.lua", { "compute_total tax_rate items" }, "lua")
      local b = file_buf(dir .. "/main.lua", { "local total = compute_total(items, tax_rate)", "" }, "lua")
      local c = ctx.fim(b, 1, 0, { recent_edits = false, ring = false })
      assert.matches("%-%- Compare this snippet from [^\n]*other%.lua:\n%-%- local function compute_total", c.prompt)
      assert.falsy(c.prompt:find(".env.lua", 1, true))
      assert.falsy(c.prompt:find("hello world banana", 1, true) and not c.prompt:find("unrelated", 1, true))
    end)

    it("keeps shell export values out of the cursor context, edit history and neighboring requests", function()
      local edits = require("slop.services.ai.context.edits")
      local dir = h.tmpdir("shell-context")
      vim.fn.mkdir(dir .. "/.git", "p")
      local code = {
        "export PATH=/bin",
        "export SOME_KEY_KEY=some-value-value",
        "export API_TOKEN='first-fragment",
        "second-fragment'",
        "echo ready",
      }
      local b = file_buf(dir .. "/.zshrc", code, "zsh")
      local function safe(text)
        for _, token in ipairs({ "some-value", "value-value", "first-fragment", "second-fragment", "new-value" }) do
          assert.falsy(text:find(token, 1, true), token)
        end
      end
      local local_ctx = ctx.fim(b, 1, #"export SOME_KEY_KEY=some-value", {})
      assert.matches("export PATH=/bin", local_ctx.prompt)
      assert.matches("SOME_KEY_KEY=<redacted>", local_ctx.prompt)
      safe(local_ctx.prompt .. local_ctx.suffix)
      edits.snapshot(b, true)
      api.nvim_buf_set_lines(b, 1, 2, false, { "export SOME_KEY_KEY=new-value" })
      edits.flush(b)
      edits.ring_add(b, 0, api.nvim_buf_get_lines(b, 0, -1, false))
      for _, change in ipairs(edits.events()) do
        safe(change.diff)
      end
      for _, entry in ipairs(edits.ring()) do
        safe(table.concat(entry.lines, "\n"))
      end
      local other = file_buf(dir .. "/startup.zsh", { "export PATH=/bin", "echo ready", "" }, "zsh")
      local remote_ctx = ctx.fim(other, 2, 0, {})
      safe(remote_ctx.prompt .. remote_ctx.suffix)
    end)

    it("recent edits are recorded as diffs and rendered with copilot's wording", function()
      local edits = require("slop.services.ai.context.edits")
      local dir = h.tmpdir("ed")
      local o = file_buf(dir .. "/lib.lua", { "local A = 1", "return A" }, "lua")
      edits.snapshot(o)
      api.nvim_buf_set_lines(o, 0, 1, false, { "local A = 2 -- SECRETX" })
      edits.flush(o)
      local b = file_buf(dir .. "/main.lua", { "x", "" }, "lua")
      local c = ctx.fim(b, 1, 0, { neighbors = false, ring = false })
      assert.matches("These are recently edited files%. Do not suggest code that has been deleted%.", c.prompt)
      assert.matches("%-%- File: [^\n]*lib%.lua", c.prompt)
      assert.matches("%-%- %-local A = 1\n%-%- %+local A = 2 %-%- <redacted>", c.prompt)
      assert.matches("%-%- End of recent edits", c.prompt)
      assert.falsy(c.prompt:find("SECRETX", 1, true))
    end)

    it("recent edits and ring chunks stop for a buffer renamed to a blocked file or grown too big", function()
      local edits = require("slop.services.ai.context.edits")
      local dir = h.tmpdir("renamed")
      local o = file_buf(dir .. "/notes.txt", { "first line", "second line", "third line" }, "text")
      edits.snapshot(o, true)
      api.nvim_buf_set_lines(o, 0, 1, false, { "password = hunter2 for the staging database" })
      edits.flush(o)
      edits.ring_add(o, 0, api.nvim_buf_get_lines(o, 0, 3, false))
      assert.equal(1, #edits.events())
      assert.equal(1, #edits.ring())
      -- :saveas / :file .env: what was recorded under the old name must not be sent any more
      vim.cmd("silent file " .. vim.fn.fnameescape(dir .. "/.env"))
      api.nvim_buf_set_lines(o, 1, 2, false, { "token = hunter3 for production" })
      edits.flush(o)
      local b = file_buf(dir .. "/main.lua", { "x", "" }, "lua")
      local c = ctx.fim(b, 1, 0, { neighbors = false })
      assert.falsy(c.prompt:find("hunter", 1, true))
      -- grown past max_buffer_bytes (e.g. :r of a big log): no longer diffed, a multi-MB diff freezes the editor
      edits.opts.max_buffer_bytes = 300
      local g = file_buf(dir .. "/grow.lua", { "local x = 1" }, "lua")
      edits.snapshot(g, true)
      local n = #edits.events()
      local big = {}
      for i = 1, 20 do
        big[i] = ("local v%d = %s"):format(i, string.rep("y", 40))
      end
      api.nvim_buf_set_lines(g, 0, -1, false, big)
      edits.flush(g)
      assert.equal(n, #edits.events())
    end)

    it("ring chunks (e.g. yanked text) from other buffers are added as snippets", function()
      local edits = require("slop.services.ai.context.edits")
      local dir = h.tmpdir("rg")
      local o = file_buf(
        dir .. "/yank.lua",
        { "local function alpha(delta)", "  return beta_gamma + delta", "end", "local z = 1" },
        "lua"
      )
      edits.ring_add(o, 0, api.nvim_buf_get_lines(o, 0, 3, false))
      local b = file_buf(dir .. "/main.lua", { "x", "" }, "lua")
      local c = ctx.fim(b, 1, 0, { neighbors = false, recent_edits = false })
      assert.matches(
        "%-%- Compare this snippet from [^\n]*yank%.lua:\n%-%- local function alpha%(delta%)",
        c.parts.ring
      )
    end)

    it("recent edits: a private key pasted into an ordinary file is redacted in the diff", function()
      require("slop").setup({ cloak = { disable_completion = false } })
      local edits = require("slop.services.ai.context.edits")
      local dir = h.tmpdir("pemed")
      local o = file_buf(dir .. "/fixtures.lua", { "local M = {}", "", "return M" }, "lua")
      edits.snapshot(o, true)
      local key = vim.list_extend({ "M.key = [[" }, pem(4))
      key[#key + 1] = "]]"
      api.nvim_buf_set_lines(o, 1, 1, false, key)
      edits.flush(o)
      local b = file_buf(dir .. "/main.lua", { "x", "" }, "lua")
      local c = ctx.fim(b, 1, 0, { neighbors = false, ring = false })
      assert.matches("%-%- File: [^\n]*fixtures%.lua", c.parts.edits)
      assert.matches("<redacted>", c.parts.edits)
      assert.falsy(c.prompt:find("keyBODY", 1, true))
    end)

    it("a change inside a key is redacted in both snapshots, before the diff loses its markers", function()
      require("slop").setup({ cloak = { disable_completion = false } })
      local edits = require("slop.services.ai.context.edits")
      local dir = h.tmpdir()
      local o = file_buf(dir .. "/fixtures.lua", pem(32), "lua")
      edits.snapshot(o, true)
      api.nvim_buf_set_lines(o, 12, 13, false, { pem_body(77) })
      edits.flush(o)
      local diff = edits.events()[1].diff
      assert.matches("%-<redacted>\n%+<redacted>", diff)
      assert.falsy(diff:find("keyBODY", 1, true))
      local b = file_buf(dir .. "/use.lua", { "local fixtures = " }, "lua")
      assert.falsy(ctx.fim(b, 0, 17).prompt:find("keyBODY", 1, true))
    end)

    it("REST state and private env values stay out of completion across BufLeave and reconfiguration", function()
      local dir = h.tmpdir()
      local slop = require("slop")
      ctx.track("complete")
      slop.setup({ project = { dir = ".workspace" } })
      local jar = require("slop.modules.rest.history").cookie_jar(dir)
      assert.is_true(secrets.is_blocked(jar))
      local cookie = file_buf(jar, { "# Netscape HTTP Cookie File", "# Example", "example.test\tid\tcookie-value" })
      assert.is_true(slop.cloak.status(cookie).cloaked)
      local env = { "{", '  "dev": {', '    "token" : "private-value"', "  }", "}" }
      local private = file_buf(dir .. "/http-client.private.env.json", env)
      local b = file_buf(dir .. "/main.lua", { "local data = " }, "lua")
      local prompt = ctx.fim(b, 0, 13).prompt
      assert.is_false(vim.b[private].completion)
      assert.falsy(prompt:find("http-client.private.env.json", 1, true))
      assert.matches("<redacted>", table.concat(secrets.redact_lines(private, env), "\n"))
      assert.falsy(prompt:find("private-value", 1, true))
      assert.falsy(prompt:find("cookie-value", 1, true))
      slop.setup({ project = { dir = ".local[1]" } })
      assert.is_true(secrets.is_blocked(dir .. "/.local[1]/state/rest/cookies.txt"))
      assert.is_false(secrets.is_blocked(dir .. "/.local1/state/rest/cookies.txt"))
      ctx.untrack("complete")
    end)

    it("applies the same live source exclusions to neighbours, recent edits and the ring", function()
      local edits = require("slop.services.ai.context.edits")
      local dir = h.tmpdir("projects")
      vim.fn.mkdir(dir .. "/one/.git", "p")
      vim.fn.mkdir(dir .. "/two/.git", "p")
      vim.fn.mkdir(dir .. "/one/nested/.git", "p")
      local function donor(name, marker)
        local b = file_buf(dir .. "/" .. name, { "shared_symbol()", "old_" .. marker, "common_code()" }, "typescript")
        edits.snapshot(b)
        api.nvim_buf_set_lines(b, 1, 2, false, { "new_" .. marker })
        edits.flush(b)
        edits.ring_add(b, 0, api.nvim_buf_get_lines(b, 0, -1, false))
        return b
      end
      donor("one/lib/same.ts", "SAME")
      donor("two/other.ts", "OTHER")
      donor("one/nested/sub.ts", "NESTED")
      local off = donor("one/off.ts", "TOGGLE")
      local cloak = donor("one/masked.ts", "MASKED")
      local ignored = donor("one/ignored.ts", "EXCLUDED")
      local denied = donor("one/denied.ts", "CONDITION")
      local big = donor("one/big.ts", "LARGE")
      -- All sources were captured before the exclusions took effect.
      assert.equal(8, #edits.events())
      assert.equal(8, #edits.ring())
      vim.b[off].slop_complete = false
      vim.b[cloak].completion = false
      vim.bo[ignored].filetype = "typescriptreact" -- same family for neighbour matching
      api.nvim_buf_set_lines(big, -1, -1, false, { "now too large" })
      require("slop").setup({
        complete = {
          exclude = { filetypes = { "typescriptreact" }, max_lines = 3 },
          condition = function(b)
            return b ~= denied
          end,
        },
      })
      local b = file_buf(dir .. "/one/main.ts", { "shared_symbol()", "" }, "typescript")
      for _, kind in ipairs({ "neighbors", "recent_edits", "ring" }) do
        local opts = { neighbors = false, recent_edits = false, ring = false, budget = 64000 }
        opts[kind] = true
        local prompt = ctx.fim(b, 1, 0, opts).prompt
        assert.matches("new_SAME", prompt, kind .. ": " .. prompt)
        for _, tag in ipairs({ "OTHER", "NESTED", "TOGGLE", "MASKED", "EXCLUDED", "CONDITION", "LARGE" }) do
          assert.falsy(prompt:find(tag, 1, true), kind .. ": " .. prompt)
        end
      end
    end)

    it("without markers only siblings contribute, including when a link points outside", function()
      local dir = h.tmpdir("siblings")
      file_buf(dir .. "/one/same.lua", { "shared_symbol('sibling')" }, "lua")
      file_buf(dir .. "/two/outside.lua", { "shared_symbol('other_directory')" }, "lua")
      h.write(dir .. "/two/target.lua", "shared_symbol('linked_file')\n")
      assert(vim.uv.fs_symlink(dir .. "/two/target.lua", dir .. "/one/alias.lua"))
      vim.cmd.edit(vim.fn.fnameescape(dir .. "/one/alias.lua"))
      vim.bo.filetype = "lua"
      local b = file_buf(dir .. "/one/main.lua", { "shared_symbol()" }, "lua")
      local prompt = ctx.fim(b, 0, 15).prompt
      assert.matches("sibling", prompt)
      assert.falsy(prompt:find("other_directory", 1, true))
      assert.falsy(prompt:find("linked_file", 1, true))
      vim.cmd.enew()
      vim.bo.filetype = "lua"
      api.nvim_set_current_line("shared_symbol()")
      assert.equal("", ctx.fim(0, 0, 15).parts.neighbors)
    end)

    it("rebaselines on effective path changes and redacts both sides under the attached path", function()
      local dir = h.tmpdir("effective")
      local slop = require("slop")
      slop.setup({ cloak = { disable_completion = false } })
      local b = file_buf(dir .. "/preview.txt", { "Authorization: Bearer old_token" })
      local edits = require("slop.services.ai.context.edits")
      edits.snapshot(b)
      slop.cloak.attach(b, dir .. "/preview.http")
      api.nvim_set_current_line("Authorization: Bearer next_token")
      edits.flush(b)
      assert.equal(0, #edits.events())
      api.nvim_set_current_line("Authorization: Bearer latest_token")
      edits.flush(b)
      local target = file_buf(dir .. "/main.lua", { "return " }, "lua")
      local prompt = ctx.fim(target, 0, 7).prompt
      assert.matches("preview%.http", prompt)
      assert.matches("%-Authorization: Bearer <redacted>", prompt)
      assert.matches("%+Authorization: Bearer <redacted>", prompt)
      assert.falsy(prompt:find("_token", 1, true))
      slop.cloak.attach(b, dir .. "/changed.txt")
      assert.equal("", ctx.fim(target, 0, 7).parts.edits)
    end)

    it("neighbour snippets that start inside a PEM block of another buffer stay redacted", function()
      require("slop").setup({ cloak = { disable_completion = false } })
      local dir = h.tmpdir("pemnb")
      local lines = vim.list_extend({ "local t = require('testing')", "", "local KEY = [[" }, pem(25))
      lines[#lines + 1] = "]]"
      for i = 1, 30 do
        lines[#lines + 1] = ("t.filler_call(filler_value_%d)"):format(i)
      end
      for i = 1, 10 do
        lines[#lines + 1] = ("t.check_signature(KEY, payload_%d, verify_token, decode_jwt)"):format(i)
      end
      file_buf(dir .. "/keys_test.lua", lines, "lua")
      local b = file_buf(
        dir .. "/main.lua",
        { "local payload_1 = {}", "t.check_signature(KEY, payload_1, verify_token, decode_jwt)", "" },
        "lua"
      )
      local ref = table.concat(api.nvim_buf_get_lines(b, 0, -1, false), "\n")
      local snips = require("slop.services.ai.context.neighbors").snippets(b, ref)
      assert.equal(1, #snips)
      assert.truthy(snips[1].srow > 3, "precondition: the best window starts below the BEGIN line")
      local c = ctx.fim(b, 2, 0, { recent_edits = false, ring = false })
      assert.matches("Compare this snippet from [^\n]*keys_test%.lua", c.parts.neighbors)
      assert.falsy(c.prompt:find("keyBODY", 1, true))
    end)

    it("ring chunks captured inside a PEM block (a yank, the chunk around the cursor) are redacted", function()
      require("slop").setup({ cloak = { disable_completion = false } })
      local edits = require("slop.services.ai.context.edits")
      ctx.track()
      local dir = h.tmpdir("pemrg")
      local lines = vim.list_extend({ "local KEY = [[" }, pem(25))
      lines[#lines + 1] = "]]"
      for i = 1, 40 do
        lines[#lines + 1] = ("check(KEY, case_%d)"):format(i)
      end
      file_buf(dir .. "/keys_test.lua", lines, "lua")
      vim.cmd("silent normal! 10GV15Gy") -- six body lines, without the BEGIN line
      api.nvim_win_set_cursor(0, { 50, 0 }) -- BufLeave records the 64 lines around it (starts inside the key)
      local b = file_buf(dir .. "/main.lua", { "local x = 1", "" }, "lua")
      assert.truthy(#edits.ring() >= 1)
      for _, chunk in ipairs(edits.ring()) do -- (a yank of nothing but key lines is not worth a ring entry at all)
        assert.falsy(table.concat(chunk.lines, "\n"):find("keyBODY", 1, true))
      end
      local c = ctx.fim(b, 1, 0, { neighbors = false, recent_edits = false, budget = 40000 })
      assert.matches("Compare this snippet from [^\n]*keys_test%.lua", c.parts.ring)
      assert.falsy(c.prompt:find("keyBODY", 1, true))
    end)

    it("the FIM window starting inside a PEM block stays redacted (look-back above the window)", function()
      local lines = vim.list_extend({ "local K = [[" }, pem(30))
      lines[#lines + 1] = "]]"
      for _ = 1, 500 do
        lines[#lines + 1] = "x"
      end
      lines[#lines + 1] = ""
      local b = file_buf(h.tmpdir("pemwin") .. "/w.lua", lines, "lua")
      -- budget 4000 reads 520 rows above the cursor: the window starts in the key body
      local c = ctx.fim(b, #lines - 1, 0, {
        budget = 4000,
        neighbors = false,
        recent_edits = false,
        ring = false,
        scope = false,
        diagnostics = false,
      })
      assert.truthy(c.meta.prefix_row > 1 and c.meta.prefix_row < 32, "precondition: prefix starts in the key")
      assert.falsy(c.prompt:find("keyBODY", 1, true))
    end)

    it("prefix / suffix / recent-edit cuts never split a UTF-8 character", function()
      local cjk = string.rep("中文", 1500) -- 3 bytes per character
      for max = 5598, 5602 do
        assert.is_true(valid_utf8(ctx.take_tail({ cjk }, max)[1]), "tail " .. max)
        assert.is_true(valid_utf8(ctx.take_head({ cjk }, max)[1]), "head " .. max)
      end
      local edits = require("slop.services.ai.context.edits")
      for _, head in ipairs({ "#", "# a", "# ab" }) do -- one of them cuts mid-character without the fix
        edits.reset()
        local o = file_buf(h.tmpdir("u8") .. "/notes.md", { head }, "markdown")
        edits.snapshot(o, true)
        api.nvim_buf_set_lines(o, 1, 1, false, { string.rep("这是一个很长的中文段落。", 100) })
        edits.flush(o)
        local diff = edits.events()[1].diff
        assert.truthy(#diff <= edits.opts.max_event_chars)
        assert.is_true(valid_utf8(diff), head)
      end
    end)
  end)

  describe("files / file / rules (edit)", function()
    it("lists project files without blocked ones, reads live buffers first, redacts", function()
      local dir = h.tmpdir("files")
      h.write(dir .. "/a.lua", "return 'SECRET42'\n")
      h.write(dir .. "/sub/b.txt", "bee\n")
      h.write(dir .. "/.env", "X=1\n")
      local files = ctx.files(dir)
      assert.truthy(vim.tbl_contains(files, "a.lua"))
      assert.truthy(vim.tbl_contains(files, "sub/b.txt"))
      assert.falsy(vim.tbl_contains(files, ".env"))
      local f = assert(ctx.file("a.lua", { root = dir }))
      assert.equal(dir .. "/a.lua", f.path)
      assert.equal("a.lua", f.rel)
      assert.equal("return '<redacted>'\n", f.text)
      assert.equal("lua", f.filetype)
      vim.cmd.edit(vim.fn.fnameescape(dir .. "/sub/b.txt"))
      api.nvim_buf_set_lines(0, 0, -1, false, { "live" })
      assert.equal("live", ctx.file(dir .. "/sub/b.txt").text)
      local none, err = ctx.file(".env", { root = dir })
      assert.is_nil(none)
      assert.matches("blocked", err)
      assert.is_nil((ctx.file("missing", { root = dir })))
      h.write(dir .. "/big.txt", string.rep("x\n", 100))
      local big = ctx.file("big.txt", { root = dir, max_bytes = 11 })
      assert.is_true(big.truncated)
      assert.equal("x\nx\nx\nx\nx\n", big.text)
    end)

    it("file() reads a live buffer only on an EXACT name match, never another (blocked) buffer", function()
      local dir = h.tmpdir("exact")
      h.write(dir .. "/tls/server", "#!/bin/sh\n")
      h.write(dir .. "/tls/server.key", "api_token = sk_live_0123456789abcdef\n")
      h.write(dir .. "/foo.lua", "disk foo\n")
      h.write(dir .. "/foo.lua.bak", "BAK\n")
      -- loaded buffers whose names START with the requested paths (bufnr() pattern matching picked them)
      vim.cmd.edit(vim.fn.fnameescape(dir .. "/tls/server.key"))
      vim.cmd.edit(vim.fn.fnameescape(dir .. "/foo.lua.bak"))
      vim.cmd.enew()
      assert.equal("#!/bin/sh\n", ctx.file("tls/server", { root = dir }).text)
      assert.equal("disk foo\n", ctx.file("foo.lua", { root = dir }).text)
    end)

    it("file() / rules() refuse a symlink to a blocked file and redact with the target's rules", function()
      local dir = h.tmpdir("symlink")
      h.write(dir .. "/.env", "DB_PASSWORD=hunter2\n")
      h.write(dir .. "/notes.txt", "token SECRET77 here\n")
      assert(vim.uv.fs_symlink(dir .. "/.env", dir .. "/settings.txt"))
      assert(vim.uv.fs_symlink(dir .. "/.env", dir .. "/AGENTS.md"))
      assert(vim.uv.fs_symlink(dir .. "/notes.txt", dir .. "/alias.txt"))
      local fc, err = ctx.file("settings.txt", { root = dir })
      assert.is_nil(fc and fc.text)
      assert.matches("blocked", err)
      assert.are.same({}, ctx.rules(dir, { "AGENTS.md" }))
      -- a link to an ordinary file is read (redacted), from the target's live buffer too
      assert.equal("token <redacted> here\n", ctx.file("alias.txt", { root = dir }).text)
      vim.cmd.edit(vim.fn.fnameescape(dir .. "/notes.txt"))
      api.nvim_buf_set_lines(0, 0, -1, false, { "unsaved" })
      assert.equal("unsaved", ctx.file("alias.txt", { root = dir }).text)
    end)

    it("files() never blocks on a slow git: bounded first call, git's list replaces the walk later", function()
      local dir = h.tmpdir("slowgit")
      h.write(dir .. "/a.lua", "x\n")
      local bin = h.tmpdir("bin")
      h.write(bin .. "/git", "#!/bin/sh\nsleep 1\nprintf 'from_git.lua\\000a.lua\\000'\n")
      vim.uv.fs_chmod(bin .. "/git", tonumber("755", 8))
      local path = vim.env.PATH
      vim.env.PATH = bin .. ":" .. path
      ctx.files_wait = 50
      local t0 = vim.uv.hrtime()
      local ok, first = pcall(ctx.files, dir)
      local ms = (vim.uv.hrtime() - t0) / 1e6
      local got = ok
        and vim.wait(5000, function()
          return vim.tbl_contains(ctx.files(dir), "from_git.lua")
        end, 20)
      vim.env.PATH = path
      assert(ok, first)
      assert.truthy(ms < 500, ("first call took %d ms"):format(ms))
      assert.are.same({ "a.lua" }, first) -- the bounded walk, meanwhile
      assert.is_true(got)
    end)

    it("rules: existing files in order, walk-up from a subdir (root first)", function()
      local dir = h.tmpdir("rules")
      h.write(dir .. "/AGENTS.md", "root agents")
      h.write(dir .. "/.nvim/rules.md", "nvim rules SECRET9")
      h.write(dir .. "/pkg/sub/AGENTS.md", "sub agents")
      local r = ctx.rules(dir, { ".nvim/rules.md", "AGENTS.md", "CLAUDE.md" })
      assert.are.same(
        { ".nvim/rules.md", "AGENTS.md" },
        vim.tbl_map(function(x)
          return x.rel
        end, r)
      )
      assert.equal("nvim rules <redacted>", r[1].text)
      local w = ctx.rules(dir, { "AGENTS.md" }, { from = dir .. "/pkg/sub" })
      assert.are.same(
        { "AGENTS.md", "pkg/sub/AGENTS.md" },
        vim.tbl_map(function(x)
          return x.rel
        end, w)
      )
    end)

    it("files() filters and sorts a large list in steps: a bounded first call, no long stall later", function()
      local dir = h.tmpdir("biglist")
      -- git's answer: 120000 paths, far from sorted, two blocked ones among them
      local names, n = {}, 120000
      for i = 1, n do
        names[i] = ("pkg%03d/file_%06d.lua"):format((i * 7919) % 211, (i * 104729) % n)
      end
      local listed = vim.list_extend({ "pkg000/.env", "keys/id_rsa" }, names)
      h.write(dir .. "/list", table.concat(listed, "\0") .. "\0")
      local bin = h.tmpdir("bin")
      h.write(bin .. "/git", "#!/bin/sh\ncat '" .. dir .. "/list'\n")
      vim.uv.fs_chmod(bin .. "/git", tonumber("755", 8))
      local path = vim.env.PATH
      vim.env.PATH = bin .. ":" .. path
      ctx.files_wait = 60
      local t0 = vim.uv.hrtime()
      local ok, first = pcall(ctx.files, dir)
      local first_ms = (vim.uv.hrtime() - t0) / 1e6
      local all = {}
      local complete = ok
        and vim.wait(20000, function()
          all = ctx.files(dir)
          return #all == n
        end, 10)
      -- a refresh of the complete list: the stale one is returned at once, the new one must not arrive in one go
      local worst, last = 0, vim.uv.hrtime()
      local timer = assert(vim.uv.new_timer())
      timer:start(0, 5, function()
        local now = vim.uv.hrtime()
        worst, last = math.max(worst, (now - last) / 1e6), now
      end)
      ctx.files_ttl = 0
      local stale = complete and ctx.files(dir) or {}
      ctx.files_ttl = 30000
      vim.wait(1500, function()
        return false
      end, 5)
      timer:stop()
      timer:close()
      vim.env.PATH = path
      assert(ok, first)
      assert.is_true(complete, "the whole list never arrived")
      assert.truthy(first_ms < 60 + 300, ("the first call took %d ms"):format(first_ms))
      table.sort(names)
      -- (is_true, not same: a failure would print megabytes)
      assert.is_true(vim.deep_equal(names, all), "the list is not the sorted, filtered list of git")
      assert.is_true(#stale == n)
      local sorted = vim.list_slice(first)
      table.sort(sorted)
      assert.is_true(vim.deep_equal(sorted, first), "the part returned first is sorted")
      assert.falsy(vim.tbl_contains(first, "pkg000/.env"))
      assert.truthy(worst < 200, ("the main loop stood still for %d ms during the refresh"):format(worst))
    end)

    it("file() / rules(): `$NAME` and a leading `~` belong to a file name; another encoding is read as text", function()
      local dir = h.tmpdir("names")
      vim.uv.os_setenv("SLOP_TEST_ID", "expanded")
      h.write(dir .. "/routes/$SLOP_TEST_ID.tsx", "export const id = 1\n")
      h.write(dir .. "/~notes.md", "tilde\n")
      h.write(dir .. "/$SLOP_TEST_ID/AGENTS.md", "rules")
      assert.equal("export const id = 1\n", assert(ctx.file("routes/$SLOP_TEST_ID.tsx", { root = dir })).text)
      assert.equal("tilde\n", assert(ctx.file("~notes.md", { root = dir })).text)
      assert.equal("~notes.md", ctx.file("~notes.md", { root = dir }).rel)
      local rules = ctx.rules(dir .. "/$SLOP_TEST_ID", { "AGENTS.md" })
      assert.equal("rules", rules[1] and rules[1].text)
      -- a live buffer of such a file is found too
      vim.cmd.edit(vim.fn.fnameescape(dir .. "/routes/$SLOP_TEST_ID.tsx"))
      api.nvim_buf_set_lines(0, 0, -1, false, { "unsaved" })
      assert.equal("unsaved", ctx.file("routes/$SLOP_TEST_ID.tsx", { root = dir }).text)
      -- latin1 bytes from disk would make the request invalid UTF-8
      h.write(dir .. "/latin1.txt", "caf\233 cr\232me\n")
      assert.equal("café crème\n", ctx.file("latin1.txt", { root = dir }).text)
      h.write(dir .. "/utf8.txt", "café ✓ 中文 🙂\n")
      assert.equal("café ✓ 中文 🙂\n", ctx.file("utf8.txt", { root = dir }).text)
    end)
  end)

  describe("what is never sent", function()
    local GIT = {
      "# Please enter the commit message for your changes. Lines starting",
      "# with '#' will be ignored, and an empty message aborts the commit.",
      "#",
      "# Changes to be committed:",
      "#\tmodified:   .env",
      "#\tmodified:   config.lua",
      "#",
    }
    local DIFF = {
      "diff --git a/.env b/.env",
      "index 1111111..2222222 100644",
      "--- a/.env",
      "+++ b/.env",
      "@@ -1 +1 @@",
      "-DB_PASSWORD=hunter2",
      "+DB_PASSWORD=hunter3-new",
      "diff --git a/config.lua b/config.lua",
      "--- a/config.lua",
      "+++ b/config.lua",
      "@@ -1 +1 @@",
      "-return { port = 80 }",
      "+return { port = tonumber(os.getenv('PORT')) }",
    }

    --- A `git commit -v` buffer: message, git's comments, scissors line, diff.
    local function commit_buf(message, cc, name, ft)
      local lines = vim.list_slice(message)
      for _, l in ipairs(GIT) do
        lines[#lines + 1] = cc .. l:sub(2)
      end
      lines[#lines + 1] = cc .. " ------------------------ >8 ------------------------"
      lines[#lines + 1] = cc .. " Do not modify or remove the line above."
      lines[#lines + 1] = cc .. " Everything below it will be ignored."
      vim.list_extend(lines, DIFF)
      local dir = h.tmpdir("commit")
      return file_buf(dir .. "/.git/" .. (name or "COMMIT_EDITMSG"), lines, ft), lines
    end

    local function sent(c)
      return c.prompt .. "\n" .. c.suffix
    end

    it("git commit -v: only the message is context, nothing from the scissors line on, no comment line", function()
      local message = { "fix: read the port from the ", "", "The old default was wrong." }
      -- by filetype, and by name alone (filetype detection off)
      for _, ft in ipairs({ "gitcommit", false }) do
        local b = commit_buf(message, "#", nil, ft or nil)
        local c = ctx.fim(b, 0, #message[1], {})
        assert.is_nil(c.blocked)
        local all = sent(c)
        local never = { "hunter", "DB_PASSWORD", ">8", "Changes to be committed", "modified:", "diff --git", "PORT" }
        for _, leak in ipairs(never) do
          assert.falsy(all:find(leak, 1, true), ("%q is sent:\n%s"):format(leak, all))
        end
        assert.matches("fix: read the port from the $", c.prompt)
        assert.equal("\n\nThe old default was wrong.", c.suffix)
        assert.equal(2, c.meta.suffix_row)
        assert.is_true(c.meta.suffix_complete)
        -- in a comment line, on the scissors line, in the diff: nothing to complete, nothing sent
        for _, row in ipairs({ 3, 10, 13, 19 }) do
          local d = ctx.fim(b, row, 2, {})
          assert.is_true(d.blocked, "row " .. row)
          assert.equal("", d.prompt .. d.suffix)
        end
      end
    end)

    it("git messages: another comment character, no scissors line, a scissors line that was edited away", function()
      -- core.commentChar = ";": the scissors line says so, and a "#" line is text of the message
      local b = commit_buf({ "# 1.2.0", "", "release notes: " }, ";")
      local c = ctx.fim(b, 2, 15, {})
      assert.matches("# 1%.2%.0\n\nrelease notes: $", c.prompt)
      assert.equal("", c.suffix)
      assert.falsy(sent(c):find("hunter", 1, true) or sent(c):find("modified:", 1, true))
      -- plain `git commit`: no scissors line, the comment block ends the buffer
      local plain = vim.list_extend({ "feat: add ", "", "body" }, GIT)
      b = file_buf(h.tmpdir("plain") .. "/.git/COMMIT_EDITMSG", plain, "gitcommit")
      c = ctx.fim(b, 0, 10, {})
      assert.equal("\n\nbody", c.suffix)
      assert.falsy(sent(c):find("modified:", 1, true))
      -- the scissors line deleted by hand: git would take the diff as message text; it is still not sent
      local cut = vim.list_extend({ "wip ", "" }, DIFF)
      b = file_buf(h.tmpdir("noscissors") .. "/.git/COMMIT_EDITMSG", cut, "gitcommit")
      c = ctx.fim(b, 0, 4, {})
      assert.equal("\n", c.suffix)
      assert.falsy(sent(c):find("hunter", 1, true))
      -- other messages of git (a merge, a tag) follow the same rules
      b = commit_buf({ "Merge branch 'x'", "" }, "#", "MERGE_MSG", "gitcommit")
      assert.falsy(sent(ctx.fim(b, 1, 0, {})):find("hunter", 1, true))
    end)

    it("a git message buffer is not tracked (edits, ring) and is no neighbour: no rule knows its diff", function()
      local edits = require("slop.services.ai.context.edits")
      ctx.track()
      local b, lines = commit_buf({ "fix: x", "" }, "#", nil, "gitcommit")
      edits.snapshot(b, true)
      api.nvim_buf_set_lines(b, 0, 1, false, { "fix: the port" })
      edits.flush(b)
      edits.ring_add(b, 8, vim.list_slice(lines, 9, 24))
      api.nvim_win_set_cursor(0, { 16, 0 })
      vim.cmd("silent normal! V6jy")
      vim.cmd("silent write")
      -- leaving it (BufLeave takes the lines around the cursor of a tracked buffer)
      local other = commit_buf({ "fix: y", "" }, "#", "MERGE_MSG", "gitcommit")
      assert.equal(0, #edits.events())
      assert.equal(0, #edits.ring())
      local ref = table.concat(api.nvim_buf_get_lines(other, 0, -1, false), "\n")
      assert.are.same({}, require("slop.services.ai.context.neighbors").snippets(other, ref))
      local code = file_buf(h.tmpdir("code") .. "/main.lua", { "local x = 1", "" }, "lua")
      assert.falsy(sent(ctx.fim(code, 1, 0, {})):find("hunter", 1, true))
    end)

    it("a yank that starts inside a line is recorded as the whole lines it covers; a delete is not recorded", function()
      local edits = require("slop.services.ai.context.edits")
      ctx.track()
      local lines = {
        "local cfg = {}",
        'cfg.token = "SECRETabc123xyz"',
        'cfg.host = "example.test"',
        "cfg.port = 8080",
        "return cfg",
      }
      local dir = h.tmpdir("yank")
      local b = file_buf(dir .. "/cfg.lua", lines, "lua")
      local col = lines[2]:find("abc123", 1, true) - 1
      local whole = { 'cfg.token = "<redacted>"', lines[3], lines[4] }
      -- character-wise and block-wise, both from the middle of the secret: the rule needs its first characters
      for _, keys in ipairs({ "v2j$y", "\22" .. "2j$y" }) do
        edits.reset()
        ctx.track()
        api.nvim_win_set_cursor(0, { 2, col })
        vim.cmd("silent normal! " .. keys)
        assert.equal(1, #edits.ring(), keys)
        assert.are.same(whole, edits.ring()[1].lines, keys)
      end
      local other = file_buf(dir .. "/main.lua", { "local x = 1", "" }, "lua")
      assert.falsy(ctx.fim(other, 1, 0, { neighbors = false, recent_edits = false }).prompt:find("abc123", 1, true))
      -- deleted (or changed) text is not offered back
      vim.cmd("silent buffer " .. b)
      edits.reset()
      ctx.track()
      vim.cmd("silent normal! 2G3dd")
      vim.cmd("silent normal! u")
      api.nvim_win_set_cursor(0, { 2, col })
      vim.cmd("silent normal! v2j$d")
      vim.cmd("silent normal! u")
      assert.equal(0, #edits.ring())
      -- marks that are not those of the yank (:lockmarks): other rows are not taken for it
      vim.cmd("silent normal! 3G3yy")
      edits.reset()
      ctx.track()
      vim.cmd("silent lockmarks normal! 1G3yy")
      assert.equal(0, #edits.ring())
    end)

    it("a recent-edit diff is redacted before it is cut to size: no head of a token is left", function()
      local edits = require("slop.services.ai.context.edits")
      local token = "sk-" .. string.rep("Ab1", 14)
      for pad = 1900, 1990, 6 do -- (the cut at 2000 characters falls inside the token for most of these)
        edits.reset()
        local dir = h.tmpdir("cut")
        local o = file_buf(dir .. "/notes.md", { "# notes" }, "markdown")
        edits.snapshot(o, true)
        api.nvim_buf_set_lines(o, 1, 1, false, { string.rep("x", pad) .. " " .. token .. " tail" })
        edits.flush(o)
        local diff = edits.events()[1].diff
        assert.truthy(#diff <= edits.opts.max_event_chars)
        assert.falsy(diff:find("sk-Ab", 1, true), "pad " .. pad)
        local b = file_buf(dir .. "/main.lua", { "x", "" }, "lua")
        assert.falsy(ctx.fim(b, 1, 0, { neighbors = false, ring = false }).prompt:find("sk-Ab", 1, true), "pad " .. pad)
      end
    end)

    it("a recent edit of a file with ' b/' in its path is redacted with that file's rules, on both sides", function()
      -- a rule by file name: a header made up from the path ("diff --git a/<path> b/<path>") is split at the first
      -- " b/", and the removed lines were then judged by the rules of ".../my"
      local asked = {}
      secrets.register({
        name = "conf",
        match_path = function(path)
          asked[path] = true
          return path:match("%.conf$") ~= nil
        end,
        spans = function(_, lines, first_row)
          local out = {}
          for i, l in ipairs(lines) do
            local s, e = l:match("^token = ()%S+()")
            if s then
              out[#out + 1] = { row = first_row + i - 1, col = s - 1, end_col = e - 1 }
            end
          end
          return out
        end,
      })
      local edits = require("slop.services.ai.context.edits")
      local dir = h.tmpdir("split")
      vim.fn.mkdir(dir .. "/.git", "p")
      local path = dir .. "/my b/app.conf"
      local o = file_buf(path, { "name = app", "token = old-value-1", "port = 80" }, "conf")
      edits.snapshot(o, true)
      asked = {}
      api.nvim_buf_set_lines(o, 1, 2, false, { "token = new-value-2" })
      edits.flush(o)
      local diff = edits.events()[1].diff
      assert.falsy(diff:find("old-value-1", 1, true) or diff:find("new-value-2", 1, true), diff)
      local b = file_buf(dir .. "/main.lua", { "x", "" }, "lua")
      local c = ctx.fim(b, 1, 0, { neighbors = false, ring = false })
      assert.truthy(c.parts.edits:find("my b/app.conf", 1, true), c.parts.edits)
      assert.truthy(c.parts.edits:find("-token = <redacted>", 1, true), c.parts.edits)
      assert.truthy(c.parts.edits:find("+token = <redacted>", 1, true), c.parts.edits)
      assert.falsy(c.prompt:find("-value-", 1, true), c.prompt)
      -- the rules were asked about the file itself, never about a piece of its path
      assert.is_true(asked[path])
      for p in pairs(asked) do
        assert.truthy(p == path or not p:find("my", 1, true), "a rule was asked about " .. p)
      end
    end)

    it("diagnostics of rows that hold a secret are left out; a secret another message quotes is replaced", function()
      -- a rule by position (`password = "..."`): the value itself has no shape a rule could find in a message
      secrets.register({
        name = "kv",
        spans = function(_, lines, first_row)
          local out = {}
          for i, l in ipairs(lines) do
            local s, e = l:match('password = "()[^"]*()"')
            if s then
              out[#out + 1] = { row = first_row + i - 1, col = s - 1, end_col = e - 1 }
            end
          end
          return out
        end,
      })
      local b = file_buf(
        h.tmpdir("dgs") .. "/settings.lua",
        { "local debug = true", 'local password = "correct-horse"', "local again = password", "local hosts = {}", "" },
        "lua"
      )
      local W = vim.diagnostic.severity.WARN
      vim.diagnostic.set(api.nvim_create_namespace("test.diag.secret"), b, {
        { lnum = 1, col = 17, message = "Possible hardcoded password: 'correct-horse'", severity = W },
        { lnum = 0, end_lnum = 1, col = 0, message = "block starts here (ends at 'correct-horse')", severity = W },
        { lnum = 2, col = 6, message = "same value as line 2 ('correct-horse')", severity = W },
        { lnum = 3, col = 6, message = "unused local `hosts`", severity = W },
      })
      local c = ctx.fim(b, 4, 0, { neighbors = false, recent_edits = false, ring = false })
      assert.falsy(c.prompt:find("correct-horse", 1, true), c.prompt)
      assert.falsy(c.prompt:find("hardcoded", 1, true), "the diagnostic of the secret's row is left out")
      assert.falsy(c.prompt:find("block starts", 1, true), "also one that only ends in that row")
      assert.matches("%-%- 3:7 %- same value as line 2 %('<redacted>'%)", c.prompt)
      assert.matches("%-%- 4:7 %- unused local `hosts`", c.prompt)
    end)

    it("a ring chunk that a neighbour snippet shows already is not sent a second time", function()
      local edits = require("slop.services.ai.context.edits")
      local dir = h.tmpdir("dup")
      local o = file_buf(
        dir .. "/other.lua",
        { "local function compute_total(items, tax_rate)", "  return items * tax_rate", "end" },
        "lua"
      )
      edits.ring_add(o, 0, api.nvim_buf_get_lines(o, 0, 3, false))
      local b = file_buf(dir .. "/main.lua", { "local total = compute_total(items, tax_rate)", "" }, "lua")
      local c = ctx.fim(b, 1, 0, { recent_edits = false })
      assert.matches("compute_total", c.parts.neighbors)
      assert.equal("", c.parts.ring)
      c = ctx.fim(b, 1, 0, { recent_edits = false, neighbors = false })
      assert.matches("compute_total", c.parts.ring)
    end)

    it("tracking lasts as long as an owner is left: a module that is disabled is none any more", function()
      local edits = require("slop.services.ai.context.edits")
      local function autocmds()
        local ok, list = pcall(api.nvim_get_autocmds, { group = "slop.ai.context" })
        return ok and #list or 0
      end
      local b = file_buf(
        h.tmpdir("own") .. "/a.lua",
        { "local alpha = 1", "local beta = 2", "local gamma = alpha + beta", "return gamma" },
        "lua"
      )
      ctx.track("complete")
      ctx.track("mine")
      assert.truthy(autocmds() > 0)
      edits.snapshot(b, true)
      api.nvim_buf_set_lines(b, 0, 1, false, { "local alpha = 10" })
      api.nvim_exec_autocmds("TextChanged", { buffer = b }) -- (starts the buffer's flush timer)
      edits.flush(b)
      edits.ring_add(b, 0, api.nvim_buf_get_lines(b, 0, 4, false))
      assert.are.same({ 1, 1 }, { #edits.events(), #edits.ring() })
      ctx.untrack("mine")
      assert.truthy(autocmds() > 0, "another owner is left")
      assert.is_true(edits.is_attached())
      -- what :Slop modules disable complete (or setup({ complete = false })) fires
      require("slop.core.events").emit(nil, "ModuleDisabled", { name = "complete" })
      assert.equal(0, autocmds())
      assert.is_false(edits.is_attached())
      assert.are.same({ 0, 0 }, { #edits.events(), #edits.ring() })
      api.nvim_buf_set_lines(b, 1, 2, false, { "local beta = 20" })
      api.nvim_exec_autocmds("TextChanged", { buffer = b })
      vim.cmd("silent normal! ggV2jy")
      vim.wait(edits.opts.debounce + 150)
      assert.are.same({ 0, 0 }, { #edits.events(), #edits.ring() })
      -- enabled again: tracking again
      ctx.track("complete")
      assert.truthy(autocmds() > 0)
    end)
  end)
end)
