local h = require("helpers")

local function section(path, added, removed)
  local l = { ("diff --git a/%s b/%s"):format(path, path), "--- a/" .. path, "+++ b/" .. path, "@@ -1 +1 @@" }
  for i = 1, removed or 0 do
    l[#l + 1] = "-old line " .. i
  end
  for i = 1, added or 0 do
    l[#l + 1] = "+new line number " .. i
  end
  return table.concat(l, "\n") .. "\n"
end

describe("core.patch", function()
  local patch
  before_each(function()
    h.reset()
    patch = require("slop.core.patch")
  end)

  describe("sanitize / budget", function()
    it("drops sections with unreadable headers and leading noise", function()
      -- no a/ b/ prefixes (diff.noprefix), a quote that never closes
      local d, n = patch.sanitize(
        "noise\ndiff --git x.txt x.txt\n+secret\n" .. section("ok.txt", 1) .. 'diff --git "a/broken b/y\n+secret\n'
      )
      assert.equal(2, n)
      assert.falsy(d:find("secret", 1, true))
      assert.falsy(d:find("noise", 1, true))
      assert.matches("unreadable path omitted", d)
      assert.matches("diff %-%-git a/ok%.txt", d)
    end)

    it("drops an ambiguous unquoted path even in the forced-prefix diff", function()
      local d, n = patch.sanitize(section("one b/two.txt", 2) .. section("good file.txt", 1))
      assert.equal(1, n)
      assert.falsy(d:find("+new line number 2", 1, true))
      assert.matches("diff %-%-git a/good file%.txt b/good file%.txt", d)
    end)

    it("keeps sections whose names git C-quoted (a quote, a tab, non-ASCII bytes with core.quotePath)", function()
      local quoted = table.concat({
        'diff --git "a/we\\"ird.txt" "b/we\\"ird.txt"',
        "new file mode 100644",
        "--- /dev/null",
        '+++ "b/we\\"ird.txt"',
        "@@ -0,0 +1 @@",
        "+quoted content",
        'diff --git "a/caf\\303\\251.txt" "b/tab\\there.txt"',
        "similarity index 90%",
        'rename from "caf\\303\\251.txt"',
        'rename to "tab\\there.txt"',
        "",
      }, "\n")
      local d, n = patch.sanitize(quoted .. section("ok.txt", 1))
      assert.equal(0, n)
      assert.equal(quoted .. section("ok.txt", 1), d)
      -- the summaries keep git's own header line (a name with a line break in it must not break the diff apart)
      local out, files = patch.budget(d, { max_chars = 10000, summarize = { "we*.txt", "tab*" } })
      assert.equal('we"ird.txt', files[1].path)
      assert.equal("tab\there.txt", files[2].path)
      local header = 'diff --git "a/we\\"ird.txt" "b/we\\"ird.txt"\n'
      assert.truthy(out:find(header .. "[slop: diff omitted (generated", 1, true), out)
      assert.truthy(out:find('"b/tab\\there.txt"\n[slop: diff omitted (generated or lock file): +0 -0 lines]', 1, true))
    end)

    it("keeps small diffs untouched", function()
      local diff = section("a.txt", 2, 1) .. section("b.txt", 1)
      local out, files, cut = patch.budget(diff, { max_chars = 10000, summarize = {} })
      assert.equal(diff, out)
      assert.is_false(cut)
      assert.same({ path = "a.txt", added = 2, removed = 1 }, files[1])
    end)

    it("folds a header too wide to truncate, and leaves even the fold note out if necessary", function()
      local diff = section(("部"):rep(80) .. "/file.txt", 100)
      local out, files, cut = patch.budget(diff, { max_chars = 900 })
      assert.is_true(cut)
      assert.is_true(files[1].folded)
      assert.matches("1 more files not shown", out)
      assert.truthy(out:find(("部"):rep(13) .. "…/", 1, true))
      assert.equal("", (patch.budget(diff, { max_chars = 1 })))
    end)

    it("summarises lock files and shares the budget per file", function()
      local diff = section("small.txt", 2) .. section("huge.txt", 400) .. section("package-lock.json", 300)
      local out, files, cut = patch.budget(diff, { max_chars = 2000, summarize = { "package-lock.json" } })
      assert.is_true(cut)
      assert.truthy(#out <= 2000, #out)
      assert.truthy(out:find(section("small.txt", 2), 1, true), "small file kept whole")
      assert.matches("diff truncated: %+400 %-0 lines", out)
      assert.matches("package%-lock%.json\n%[slop: diff omitted %(generated or lock file%): %+300 %-0 lines%]", out)
      assert.equal("truncated", files[2].note)
      assert.equal("summarized", files[3].note)
    end)

    it("max_chars is a hard limit: with thousands of files the summaries are folded into one note", function()
      local diff = ""
      for i = 1, 3000 do
        diff = diff .. section(("src/components/feature_%d/component_%d/index.ts"):format(i % 40, i), 1)
      end
      diff = diff .. section("docs/big.md", 500) .. section("yarn.lock", 900)
      local out, files, cut = patch.budget(diff, { max_chars = 8000, summarize = { "yarn.lock" } })
      assert.is_true(cut)
      assert.truthy(#out <= 8000, #out)
      assert.equal(3002, #files, "every file is still reported")
      local note = "%[slop: (%d+) more files not shown: %+(%d+) %-0 lines; in src/components/ %(%d+%)%]\n$"
      local n, added = out:match(note)
      assert.not_nil(n, out:sub(-300))
      local folded = 0
      for _, f in ipairs(files) do
        folded = folded + (f.folded and 1 or 0)
      end
      assert.equal(tonumber(n), folded)
      assert.equal(tonumber(n), tonumber(added), "one added line per folded file")
      -- the files with the most changed lines keep their own summary, small ones stay whole while there is room
      assert.matches("yarn%.lock\n%[slop: diff omitted %(generated or lock file%): %+900 %-0 lines%]", out)
      assert.is_nil(files[3001].folded)
      assert.is_nil(files[3002].folded)
      assert.truthy(out:find("+new line number 1\n", 1, true), "some real diffs are still there")
      assert.truthy(#files - folded > 10)
    end)

    it("summarises files whose share is too small to be useful", function()
      local diff = ""
      for i = 1, 30 do
        diff = diff .. section("f" .. i .. ".txt", 50)
      end
      local out, files = patch.budget(diff, { max_chars = 3000, summarize = {} })
      assert.truthy(#out <= 3000 + 200, #out)
      assert.equal("omitted", files[1].note)
      assert.matches("too large", out)
    end)
  end)

  describe("redact_hunks", function()
    it("applies multi-line rules (PEM blocks) across a hunk's lines", function()
      local diff = table.concat({
        "diff --git a/k.txt b/k.txt",
        "--- /dev/null",
        "+++ b/k.txt",
        "@@ -0,0 +1,4 @@",
        "+-----BEGIN RSA PRIVATE KEY-----",
        "+MIIEsecretbody",
        "+-----END RSA PRIVATE KEY-----",
        "+after",
        "\\ No newline at end of file",
      }, "\n")
      local out, n = patch.redact_hunks(diff)
      assert.equal(1, n)
      assert.falsy(out:find("MIIEsecretbody", 1, true))
      assert.matches("\n%+<redacted>\n", out)
      assert.matches("\n%+after\n", out)
      assert.matches("No newline at end of file$", out)
      assert.matches("^diff %-%-git a/k%.txt b/k%.txt\n%-%-%- /dev/null\n%+%+%+ b/k%.txt\n@@", out)
    end)
  end)

  describe("redact_hunks", function()
    it("drops the function context git appends to hunk headers (a line of the file that no rule saw)", function()
      local diff = table.concat({
        "diff --git a/settings.py b/settings.py",
        "index 00741f7..ffcc132 100644",
        "--- a/settings.py",
        "+++ b/settings.py",
        '@@ -3,5 +3,5 @@ OPENAI_API_KEY = "sk-proj-AbCdEfGhIjKlMnOpQrStUvWxYz0123456789abcd"',
        " TIME_ZONE = 1",
        "-USE_TZ = True",
        "+USE_TZ = False",
        "@@ -40 +40 @@ MIIEvQIBADANBgkqhkiG9w0BAQEFAASCBKcwggSjAgEAAoIBAQC7",
        "-a",
        "+b",
        "@@@ -1,2 -1,2 +1,3 @@@ combined()",
        "  x",
      }, "\n")
      local out = patch.redact_hunks(diff)
      assert.falsy(out:find("sk-proj", 1, true))
      assert.falsy(out:find("MIIEvQ", 1, true))
      assert.falsy(out:find("combined", 1, true))
      assert.truthy(out:find("\n@@ -3,5 +3,5 @@\n TIME_ZONE = 1\n", 1, true))
      assert.truthy(out:find("\n@@ -40 +40 @@\n-a\n", 1, true))
      assert.truthy(out:find("\n@@@ -1,2 -1,2 +1,3 @@@\n", 1, true))
    end)

    it("looks a file's rules up by its unquoted name", function()
      require("slop.core.secrets").register({
        name = "patch_spec_quoted",
        match_path = function(path)
          return path:find('/repo/we"ird.txt', 1, true) ~= nil
        end,
        spans = function(_, lines, first)
          local out = {}
          for i, l in ipairs(lines) do
            local s, e = l:find("tok_%w+")
            if s then
              out[#out + 1] = { row = first + i - 1, col = s - 1, end_col = e }
            end
          end
          return out
        end,
      })
      local function hunk(header, plus)
        return table.concat({ header, "--- /dev/null", plus, "@@ -0,0 +1 @@", "+key = tok_abc123", "" }, "\n")
      end
      local diff = hunk('diff --git "a/we\\"ird.txt" "b/we\\"ird.txt"', '+++ "b/we\\"ird.txt"')
        .. hunk("diff --git a/other.txt b/other.txt", "+++ b/other.txt")
      local out, n = patch.redact_hunks(diff, "/repo")
      assert.equal(1, n)
      assert.truthy(out:find('+++ "b/we\\"ird.txt"\n@@ -0,0 +1 @@\n+key = <redacted>\n', 1, true), out)
      assert.truthy(out:find("+++ b/other.txt\n@@ -0,0 +1 @@\n+key = tok_abc123\n", 1, true), "another file's rule")
    end)
  end)

  describe("redact", function()
    it("blocked files are omitted and provider spans redacted before budgeting", function()
      local secrets = require("slop.core.secrets")
      secrets.register({
        name = "patch_spec",
        spans = function(_, lines, first)
          local out = {}
          for i, l in ipairs(lines) do
            local s, e = l:find("tok_%w+")
            if s then
              out[#out + 1] = { row = first + i - 1, col = s - 1, end_col = e }
            end
          end
          return out
        end,
      })
      local diff = section(".env", 1)
        .. "diff --git a/cfg.lua b/cfg.lua\n--- a/cfg.lua\n+++ b/cfg.lua\n@@ -0,0 +1 @@\n+local key = 'tok_abc123'\n"
      local out = patch.budget((patch.redact(diff)), { max_chars = 10000, summarize = {} })
      assert.falsy(out:find("new line number", 1, true), ".env content never sent")
      assert.matches("%[slop: diff of %.env omitted%]", out)
      assert.falsy(out:find("tok_abc123", 1, true))
      assert.matches("<redacted>", out)
    end)
  end)
end)
