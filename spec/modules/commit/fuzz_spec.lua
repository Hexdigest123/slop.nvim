local check = require("fuzz").check
local git = require("slop.core.git")
local api = vim.api
local comments = { "#", ";", "%", "//", "--", "// " }

describe("commit properties", function()
  it("preserves every body word through wrapping and Git comment removal", function()
    local parse = require("slop.modules.commit.prompt").parse_reply
    check(40813, 100, function(rand, i)
      local cc, width = comments[rand(#comments)], rand(10, 32)
      local words = { "See", "issue" }
      local choices = { "also", "café", "重试", cc .. rand(99), "#123", "today" }
      for _ = 1, rand(4, 20) do
        words[#words + 1] = choices[rand(#choices)]
      end
      local subject, body = "Test subject number " .. i, table.concat(words, " ")
      local fence = ("`"):rep(rand(3, 5))
      local parts = { "Here:", fence .. "text", subject, "", cc, cc .. " note", "", body .. "\t", fence, "End." }
      local reply = table.concat(parts, rand(2) == 1 and "\r\n" or "\n")
      local lines = parse(reply, { comment_char = cc, wrap = true, textwidth = width })
      local msg = git.parse_commit_buffer(lines, { comment_char = cc }).message
      assert.equal(subject, msg[1])
      assert.equal("", msg[2])
      assert.equal(body, (table.concat(msg, " ", 3):gsub("%s+", " ")))
      for n = 3, #lines do
        assert(vim.fn.strdisplaywidth(lines[n]) <= width, lines[n])
      end
    end)
  end)

  it("keeps trailers separate and drafts recoverable across streamed replacements", function()
    local h = require("helpers")
    require("slop").setup({
      ai = h.mock_api(),
      commit = { auto = false, branch = false, recent = 0, conventions = false },
    })
    local commit = require("slop").commit
    local captured
    require("slop.services.ai").chat = function(req)
      captured = req
      return { cancel = function() end }
    end
    git.root = function()
      return "/fixture"
    end
    git.parent_amend = function()
      return false, true
    end
    git.commit_index = function() end
    git.staged_diff = function(_, cb)
      cb("diff --git a/a b/a\n--- a/a\n+++ b/a\n@@ -1 +1 @@\n-old\n+new\n")
    end
    git.key_markers = function(_, _, cb)
      cb({})
    end

    check(70319, 40, function(rand, i)
      local cc, draft = comments[rand(#comments)], rand(2) == 1
      local sign = "Signed-off-by: Author <a@example.com>"
      local original = draft and { "Draft " .. i, "", "Details", "" } or {}
      for _ = 1, rand(0, 2) do
        table.insert(original, "")
      end
      for n = 1, rand(0, 3) do
        table.insert(original, cc .. " note " .. n)
      end
      vim.list_extend(original, { sign, cc .. " ------------------------ >8 ------------------------", "+verbose" })
      local buf = api.nvim_create_buf(false, false)
      api.nvim_buf_set_lines(buf, 0, -1, false, original)
      vim.bo[buf].filetype = "gitcommit"
      local function lines()
        return api.nvim_buf_get_lines(buf, 0, -1, false)
      end

      captured = nil
      local preview
      assert(commit.preview(buf, {
        on_done = function(value, err)
          preview = assert(value, err)
        end,
      }))
      assert.is_nil(captured)
      assert.same(original, lines())
      assert(commit.generate(buf, { force = true }))
      local request = assert(captured, "expected generate to start a request")
      assert.same(preview.messages, request.messages)
      request.on_chunk("```text\nWork in progress")
      assert.is_false(commit.accept(buf))
      local action = rand(5)
      if action <= 2 then
        if action == 1 and draft then
          api.nvim_exec_autocmds("BufWritePre", { buffer = buf })
        else
          assert(commit.dismiss(buf))
        end
        request.on_done("Late result")
        assert.same(original, lines())
      else
        request.on_done("```text\nReplacement\n\nBody\n```")
        if action == 3 then
          api.nvim_buf_set_lines(buf, 0, 0, false, { "Manual edit" })
          assert.is_false(commit.accept(buf))
          assert.equal("Manual edit", lines()[1])
        else
          assert(commit.accept(buf))
          local parsed = git.parse_commit_buffer(lines(), { comment_char = cc })
          assert.same({ "Replacement", "", "Body", "", sign }, parsed.message)
          assert.equal("+verbose", lines()[parsed.scissors + 1])
        end
      end
      assert.is_false(commit.is_visible(buf))
      api.nvim_buf_delete(buf, { force = true })
    end)
  end)
end)
