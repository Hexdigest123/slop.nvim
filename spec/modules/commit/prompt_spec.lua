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
      assert.equal(u, require("slop.core.util").utf8(u))
      assert.truthy(u:find("+// gr\239\191\189\239\191\189e aus M\239\191\189nchen", 1, true))
      assert.truthy(u:find("+// caf\195\169 \226\156\147", 1, true), "valid sequences are left alone")
      assert.truthy(u:find("Branch name: f\239\191\189r", 1, true))
    end)

    it("lists changed files by name, control characters replaced", function()
      local files = {
        { path = 'we"ird.txt', added = 1, removed = 0, note = "summarized" },
        { path = "tab\there.txt", added = 0, removed = 0, note = "summarized" },
      }
      local u = prompt.build({ repo = "r", diff = "d", cut = true, files = files })[2].content
      assert.truthy(u:find('- we"ird.txt (+1 -0) [summarized]\n- tab?here.txt (+0 -0) [summarized]', 1, true), u)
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

    it("does not end a fenced reply at backticks inside the message", function()
      local lines = prompt.parse_reply("````text\nFix ```lua blocks\n\nKeep the code intact.\n````")
      assert.same({ "Fix ```lua blocks", "", "Keep the code intact." }, lines)
    end)

    it("keeps literal fences inside a longer block and inline backticks at the end of a body line", function()
      local body = { "Document fences", "", "```lua", "example()", "```" }
      assert.same(body, prompt.parse_reply("````text\n" .. table.concat(body, "\n") .. "\n````"))
      local raw = "Document fences\n\nKeep ```text\nvisible.\n````\n"
      assert.same({ "Document fences", "", "Keep ```text", "visible." }, prompt.parse_reply(raw))
    end)

    it("falls back to any fenced block, then the raw reply", function()
      assert.same({ "fix: y" }, prompt.parse_reply("```\nfix: y\n```"))
      assert.same({ "fix: y" }, prompt.parse_reply("Here: ```text\nfix: y\n```"))
      assert.same({ "fix: y" }, prompt.parse_reply("Here you go ```text\nfix: y\n```\nThanks!"))
      assert.same({ "fix: raw" }, prompt.parse_reply("fix: raw\n```"))
      assert.same({ "fix: raw" }, prompt.parse_reply("fix: raw\r\n```\r\n"))
      assert.same({ "fix: raw", "", "body" }, prompt.parse_reply("\nfix: raw\n\n\n\nbody\n"))
    end)

    it("keeps line boundaries when a reply mixes CR, LF and CRLF", function()
      local reply = "```text\rfix: subject\r\n\r\n# ignored\rBody.\n```\r"
      assert.same({ "fix: subject", "", "Body." }, prompt.parse_reply(reply))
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

    it("wraps a single body line when the model omitted the blank separator", function()
      local lines = prompt.parse_reply("A long subject\nOne two three four", { wrap = true, textwidth = 10 })
      assert.same({ "A long subject", "One two", "three four" }, lines)
    end)

    it("does not turn a hanging bullet continuation into a Git comment", function()
      local lines = prompt.parse_reply("Subject\n\n- Update #123 in this change", {
        wrap = true,
        textwidth = 10,
        comment_char = "  #",
      })
      assert.same({ "Subject", "", "- Update", "   #123 in", "  this", "  change" }, lines)
    end)
  end)
end)
