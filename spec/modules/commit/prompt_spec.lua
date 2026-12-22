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

describe("commit.prompt", function()
  local prompt
  before_each(function()
    h.reset()
    prompt = require("slop.modules.commit.prompt")
  end)

  describe("build", function()
    local ctx = {
      repo = "slop.nvim",
      branch = "feat/JIRA-7-commit",
      user_commits = { "feat(term): float toggle" },
      repo_commits = { "fix(core/http): cancel on timeout", "feat(term): float toggle" },
      diff = section("a.lua", 1, 1),
      style = "conventional",
      textwidth = 72,
      conventions = "Scopes are module names.",
      instructions = "Mention tests.",
    }

    it("ports the VS Code prompt: system rules + tagged user message", function()
      local msgs = prompt.build(ctx)
      assert.equal(2, #msgs)
      assert.equal("system", msgs[1].role)
      assert.matches("best git commit message", msgs[1].content)
      assert.matches("```text codeblock", msgs[1].content)
      local u = msgs[2].content
      assert.equal("user", msgs[2].role)
      assert.matches(
        "<repository%-context>\n# REPOSITORY DETAILS:\nRepository name: slop%.nvim\nBranch name: feat/JIRA%-7%-commit",
        u
      )
      assert.matches(
        "<user%-commits>\n# RECENT USER COMMITS %(For reference only, do not copy!%):\n%- feat%(term%): float toggle",
        u
      )
      assert.matches("# RECENT REPOSITORY COMMITS", u)
      assert.matches("<changes>\n<code%-changes>\n# CODE CHANGES:\n```diff\ndiff %-%-git a/a%.lua b/a%.lua", u)
      assert.matches("<reminder>\nNow generate a commit message", u)
      assert.matches("<custom%-instructions>", u)
      assert.matches("Conventional Commits", u)
      assert.matches("Wrap body lines at 72", u)
      assert.matches("Scopes are module names%.", u)
      assert.matches("Mention tests%.", u)
      assert.falsy(u:find("ORIGINAL CODE", 1, true))
    end)

    it("omits empty blocks and adds amend / changed-files blocks when relevant", function()
      local u = prompt.build({ repo = "r", diff = section("x", 1), files = {}, user_commits = {} })[2].content
      assert.falsy(u:find("<user-commits>", 1, true))
      assert.falsy(u:find("<recent-commits>", 1, true))
      assert.falsy(u:find("Branch name", 1, true))
      assert.falsy(u:find("<amended-commit>", 1, true))
      assert.matches("Follow the conventions of the RECENT REPOSITORY COMMITS", u)
      u = prompt.build({
        repo = "r",
        diff = "d",
        previous = { "feat: old message" },
        cut = true,
        files = { { path = "big.txt", added = 900, removed = 3, note = "truncated" } },
      })[2].content
      assert.matches("<amended%-commit>\n# MESSAGE OF THE COMMIT BEING AMENDED.-feat: old message", u)
      assert.matches("%- big%.txt %(%+900 %-3%) %[truncated%]", u)
    end)

    it("bounds the changed-files list", function()
      local files = {}
      for i = 1, 3000 do
        files[i] = { path = ("src/components/feature_%d/index.ts"):format(i), added = 2, removed = 1, note = "omitted" }
      end
      local u = prompt.build({ repo = "r", diff = "d", cut = true, files = files, max_files_chars = 1000 })[2].content
      local list = u:match("<changed%-files>\n(.-)\n</changed%-files>")
      assert.truthy(#list < 1200, #list)
      assert.matches("%- src/components/feature_1/index%.ts %(%+2 %-1%) %[omitted%]", list)
      local more, added, removed = list:match("%- … and (%d+) more files %(%+(%d+) %-(%d+)%)$")
      local shown = select(2, list:gsub("\n%- src/", ""))
      assert.equal(3000, shown + tonumber(more))
      assert.equal(2 * tonumber(more), tonumber(added))
      assert.equal(tonumber(more), tonumber(removed))
      -- (the default budget applies when the caller gives none)
      assert.truthy(#prompt.build({ repo = "r", diff = "d", cut = true, files = files })[2].content < 6000)
    end)

    it("sends valid UTF-8 whatever bytes the diff holds", function()
      -- a Latin-1 source file: "grüße" is 67 72 FC DF 65
      local diff = section("legacy.c", 0) .. "+// gr\252\223e aus M\252nchen\n+// caf\195\169 \226\156\147\n"
      local u = prompt.build({ repo = "r", branch = "f\252r", diff = diff })[2].content
      assert.equal(u, prompt.utf8(u))
      assert.truthy(u:find("+// gr\239\191\189\239\191\189e aus M\239\191\189nchen", 1, true))
      assert.truthy(u:find("+// caf\195\169 \226\156\147", 1, true), "valid sequences are left alone")
      assert.truthy(u:find("Branch name: f\239\191\189r", 1, true))
      assert.equal("abc", prompt.utf8("abc"))
      -- truncated sequence (one mark per stray byte), overlong form, surrogate, lone continuation byte
      assert.equal("a\239\191\189\239\191\189", prompt.utf8("a\226\156"))
      assert.equal("\239\191\189\239\191\189", prompt.utf8("\192\175"))
      assert.equal("\239\191\189\239\191\189\239\191\189", prompt.utf8("\237\160\128"))
      assert.equal("\239\191\189x", prompt.utf8("\128x"))
      assert.equal("\240\159\152\128", prompt.utf8("\240\159\152\128"))
    end)

    it("uses a longer fence when the diff itself contains ```", function()
      local u = prompt.build({ repo = "r", diff = section("README.md", 0) .. "+```lua\n" })[2].content
      assert.matches("````diff\n", u)
    end)
  end)

  describe("parse_reply", function()
    it("extracts the ```text block and ignores prose around it", function()
      local lines = prompt.parse_reply("Here you go:\n\n```text\nfeat: add x\n\nWhy it matters.\n```\nHope it helps")
      assert.same({ "feat: add x", "", "Why it matters." }, lines)
    end)

    it("falls back to any fenced block, then the raw reply", function()
      assert.same({ "fix: y" }, prompt.parse_reply("```\nfix: y\n```"))
      assert.same({ "fix: raw", "", "body" }, prompt.parse_reply("\nfix: raw\n\n\n\nbody\n"))
    end)

    it("drops comment lines (git would strip them) with the given comment char", function()
      assert.same({ "feat: a", "", "b" }, prompt.parse_reply("```text\nfeat: a\n# note\n\nb\n```"))
      assert.same({ "#123 fixed", "", "b" }, prompt.parse_reply("#123 fixed\n; c\n\nb", { comment_char = ";" }))
    end)

    it("tolerates partial streams", function()
      assert.same({}, prompt.parse_reply("``", { partial = true }))
      assert.same({}, prompt.parse_reply("```tex", { partial = true }))
      assert.same({ "feat: par" }, prompt.parse_reply("```text\nfeat: par", { partial = true }))
      assert.same({ "feat: x", "", "bo" }, prompt.parse_reply("```text\nfeat: x\n\nbo\n``", { partial = true }))
    end)

    it("wraps the body (not the subject) at textwidth with hanging bullets", function()
      local long = ("word "):rep(20)
      local lines = prompt.parse_reply(
        "```text\nfeat: " .. long .. "\n\n" .. long .. "\n- " .. long .. "\nSigned-off-by: " .. long .. "\n```",
        { wrap = true, textwidth = 30 }
      )
      assert.equal("feat: " .. vim.trim(long), lines[1])
      for i = 3, #lines - 1 do
        assert.truthy(#lines[i] <= 30, lines[i])
      end
      local bullet
      for i, l in ipairs(lines) do
        if vim.startswith(l, "- ") then
          bullet = i
        end
      end
      assert.matches("^  word", lines[bullet + 1])
      assert.matches("^Signed%-off%-by: ", lines[#lines])
    end)
  end)

  describe("sanitize_diff / budget_diff", function()
    it("drops sections with unreadable headers and leading noise", function()
      -- no a/ b/ prefixes (diff.noprefix), a quote that never closes
      local d, n = prompt.sanitize_diff(
        "noise\ndiff --git x.txt x.txt\n+secret\n" .. section("ok.txt", 1) .. 'diff --git "a/broken b/y\n+secret\n'
      )
      assert.equal(2, n)
      assert.falsy(d:find("secret", 1, true))
      assert.falsy(d:find("noise", 1, true))
      assert.matches("unreadable path omitted", d)
      assert.matches("diff %-%-git a/ok%.txt", d)
    end)

    it("drops an ambiguous unquoted path even in the forced-prefix diff", function()
      local d, n = prompt.sanitize_diff(section("one b/two.txt", 2) .. section("good file.txt", 1))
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
      local d, n = prompt.sanitize_diff(quoted .. section("ok.txt", 1))
      assert.equal(0, n)
      assert.equal(quoted .. section("ok.txt", 1), d)
      -- the summaries keep git's own header line (a name with a line break in it must not break the diff apart)
      local out, files = prompt.budget_diff(d, { max_chars = 10000, summarize = { "we*.txt", "tab*" } })
      assert.equal('we"ird.txt', files[1].path)
      assert.equal("tab\there.txt", files[2].path)
      local header = 'diff --git "a/we\\"ird.txt" "b/we\\"ird.txt"\n'
      assert.truthy(out:find(header .. "[slop: diff omitted (generated", 1, true), out)
      assert.truthy(out:find('"b/tab\\there.txt"\n[slop: diff omitted (generated or lock file): +0 -0 lines]', 1, true))
      -- the changed-files list shows the names, control characters replaced
      local u = prompt.build({ repo = "r", diff = out, cut = true, files = files })[2].content
      assert.truthy(u:find('- we"ird.txt (+1 -0) [summarized]\n- tab?here.txt (+0 -0) [summarized]', 1, true), u)
    end)

    it("keeps small diffs untouched", function()
      local diff = section("a.txt", 2, 1) .. section("b.txt", 1)
      local out, files, cut = prompt.budget_diff(diff, { max_chars = 10000, summarize = {} })
      assert.equal(diff, out)
      assert.is_false(cut)
      assert.same({ path = "a.txt", added = 2, removed = 1 }, files[1])
    end)

    it("summarises lock files and shares the budget per file", function()
      local diff = section("small.txt", 2) .. section("huge.txt", 400) .. section("package-lock.json", 300)
      local out, files, cut = prompt.budget_diff(diff, { max_chars = 2000, summarize = { "package-lock.json" } })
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
      local out, files, cut = prompt.budget_diff(diff, { max_chars = 8000, summarize = { "yarn.lock" } })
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
      local out, files = prompt.budget_diff(diff, { max_chars = 3000, summarize = {} })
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
      local out, n = prompt.redact_hunks(diff)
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
      local out = prompt.redact_hunks(diff)
      assert.falsy(out:find("sk-proj", 1, true))
      assert.falsy(out:find("MIIEvQ", 1, true))
      assert.falsy(out:find("combined", 1, true))
      assert.truthy(out:find("\n@@ -3,5 +3,5 @@\n TIME_ZONE = 1\n", 1, true))
      assert.truthy(out:find("\n@@ -40 +40 @@\n-a\n", 1, true))
      assert.truthy(out:find("\n@@@ -1,2 -1,2 +1,3 @@@\n", 1, true))
    end)

    it("looks a file's rules up by its unquoted name", function()
      require("slop.core.secrets").register({
        name = "commit_spec_quoted",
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
      local out, n = prompt.redact_hunks(diff, "/repo")
      assert.equal(1, n)
      assert.truthy(out:find('+++ "b/we\\"ird.txt"\n@@ -0,0 +1 @@\n+key = <redacted>\n', 1, true), out)
      assert.truthy(out:find("+++ b/other.txt\n@@ -0,0 +1 @@\n+key = tok_abc123\n", 1, true), "another file's rule")
    end)
  end)

  describe("redaction (core.secrets) on the commit path", function()
    it("blocked files are omitted and provider spans redacted before budgeting", function()
      local secrets = require("slop.core.secrets")
      secrets.register({
        name = "commit_spec",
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
      local red = secrets.redact_diff(prompt.sanitize_diff(diff))
      local out = prompt.budget_diff(red, { max_chars = 10000, summarize = {} })
      assert.falsy(out:find("new line number", 1, true), ".env content never sent")
      assert.matches("%[slop: diff of %.env omitted%]", out)
      assert.falsy(out:find("tok_abc123", 1, true))
      assert.matches("<redacted>", out)
    end)
  end)
end)
