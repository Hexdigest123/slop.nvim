local api = vim.api
local h = require("helpers")
local check = require("fuzz").check
local comments = { "#", ";", "//", "// " }
local sign = "Signed-off-by: Author <a@example.com>"
local scissors = " ------------------------ >8 ------------------------"

local function lines(buf)
  return api.nvim_buf_get_lines(buf, 0, -1, false)
end

describe("commit editing", function()
  local dir, commit, git, request, lookup

  local function open(original)
    request, lookup = nil, nil
    local buf = api.nvim_create_buf(false, false)
    api.nvim_buf_set_name(buf, dir .. "/COMMIT_EDITMSG")
    api.nvim_buf_set_lines(buf, 0, -1, false, original)
    vim.bo[buf].filetype = "gitcommit"
    return buf
  end

  before_each(function()
    h.reset()
    dir = h.tmpdir("commit")
    require("slop").setup({
      ai = h.mock_api(),
      commit = { branch = false, recent = 0, conventions = false },
    })
    commit = require("slop").commit
    git = require("slop.core.git")
    git.root = function()
      return dir
    end
    git.run = function(_, _, cb)
      lookup = cb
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
    require("slop.services.ai").chat = function(req)
      request = req
      return { cancel = function() end }
    end
  end)

  it("writes streamed replies using the buffer's line endings across arbitrary chunk boundaries", function()
    local endings = { "\n", "\r\n", "\r" }
    check(193811, 24, function(rand, i)
      local cc, nl = comments[rand(#comments)], endings[rand(#endings)]
      local buf = open({ "", "", sign, cc .. scissors, "+context" })
      local dos = rand(2) == 1
      vim.bo[buf].fileformat = dos and "dos" or "unix"
      assert(commit.generate(buf))
      local subject, body = "Change " .. i, "Explain café edits."
      local fence = ("`"):rep(rand(3, 5))
      local lead = rand(2) == 1 and (fence .. "text" .. endings[rand(#endings)]) or ""
      local reply = lead .. table.concat({ subject, "", cc .. " skip", body, fence, "" }, nl)
      local pos = 1
      while pos <= #reply do
        local last = pos + rand(0, 9)
        request.on_chunk(reply:sub(pos, last))
        pos = last + 1
      end
      request.on_done()
      assert(commit.accept(buf), vim.inspect(reply))
      api.nvim_buf_call(buf, function()
        vim.cmd("silent write!")
      end)
      local expected = { subject, "", body, "", sign, cc .. scissors, "+context", "" }
      assert.equal(table.concat(expected, dos and "\r\n" or "\n"), h.read(api.nvim_buf_get_name(buf)))
      api.nvim_buf_delete(buf, { force = true })
    end)
  end)

  it("keeps a mixed trailer paragraph last when the user removes the empty lines above it", function()
    check(79337, 24, function(rand, i)
      local cc = comments[rand(#comments)]
      local trailers = { "Refs: #" .. i, "  folded", sign }
      local original = vim.list_extend({ "Draft", "" }, trailers)
      local buf = open(vim.list_extend(original, { cc .. scissors, "+context" }))
      assert(commit.generate(buf, { force = true }))
      request.on_done("Replacement\n\nBody.")
      local prefix = rand(2) == 1 and { cc .. " new note" } or {}
      api.nvim_buf_set_lines(buf, 0, 2, false, prefix)
      if rand(2) == 1 then
        api.nvim_buf_set_lines(buf, -3, -3, false, { "" })
      end
      if rand(2) == 1 then
        api.nvim_exec_autocmds("TextChanged", { buffer = buf })
      end
      assert(commit.accept(buf))
      local parsed = git.parse_commit_buffer(lines(buf))
      assert.same(vim.list_extend({ "Replacement", "", "Body.", "" }, trailers), parsed.message)
      assert.equal("+context", lines(buf)[parsed.scissors + 1])
      api.nvim_buf_delete(buf, { force = true })
    end)
  end)

  it("keeps one copy of trailers echoed from the amended message", function()
    check(61823, 16, function(rand, i)
      local cc = comments[rand(#comments)]
      local trailers = { "Fixes: #" .. i, sign, "Change-Id: I" .. i }
      local draft = vim.list_extend({ "Old", "" }, trailers)
      local buf = open(vim.list_extend(draft, { cc .. scissors }))
      assert(commit.generate(buf, { force = true, amend = true }))
      local echo = rand(2) == 1 and trailers or { sign }
      request.on_done("New\n\nDetails\n\n" .. table.concat(echo, "\n"))
      assert(commit.accept(buf))
      local expected = vim.list_extend({ "New", "", "Details", "" }, trailers)
      assert.same(expected, git.parse_commit_buffer(lines(buf)).message)
      api.nvim_buf_delete(buf, { force = true })
    end)
  end)

  it("keeps new and retained trailers together, removing only matching entries", function()
    check(329833, 24, function(rand, i)
      local cc = comments[rand(#comments)]
      local kept = { "Fixes: #42", sign, "Refs: #11", "  continued" }
      local draft = vim.list_extend({ "Original", "" }, kept)
      local buf = open(vim.list_extend(draft, { cc .. scissors }))
      assert(commit.generate(buf, { force = true, amend = true }))
      local added = "Fixes: #new-" .. i
      local replies = {
        { added, sign },
        { added, "Refs: #11", "  continued" },
        { added, "Fixes: #42", sign, sign },
        { added },
      }
      request.on_done("New\n\nBody.\n\n" .. table.concat(replies[rand(#replies)], "\n"))
      assert(commit.accept(buf))
      local expected = vim.list_extend({ "New", "", "Body.", "", added }, kept)
      assert.same(expected, git.parse_commit_buffer(lines(buf)).message)
      api.nvim_buf_delete(buf, { force = true })
    end)
  end)

  it("restores the draft if the entire reply just repeats retained trailers", function()
    local trailers = { "Fixes: #42", sign, "Change-Id: I0123" }
    for _, reply in ipairs({ sign, table.concat(trailers, "\n") }) do
      local draft = vim.list_extend({ "Keep me", "" }, trailers)
      local buf = open(vim.list_extend(draft, { "#" .. scissors }))
      assert(commit.generate(buf, { force = true }))
      request.on_done(reply)
      assert.is_false(commit.accept(buf))
      assert.same(draft, lines(buf))
      api.nvim_buf_delete(buf, { force = true })
    end
  end)

  it("restores the draft alongside an edited sign-off on cancellation", function()
    check(82375, 20, function(rand, i)
      local cc = comments[rand(#comments)]
      local draft = { "Draft " .. i, "", "Details", "" }
      local folded = rand(2) == 1
      if folded then
        vim.list_extend(draft, { "Refs: #" .. i, "  folded value" })
      end
      vim.list_extend(draft, { sign, cc .. scissors, "+context" })
      local buf = open(draft)
      assert(commit.generate(buf, { force = true }))
      request.on_chunk("Partial answer")
      draft[#draft - 2] = "Signed-off-by: Editor " .. i .. " <editor@example.com>"
      api.nvim_buf_set_lines(buf, -4, -3, false, { draft[#draft - 2] })
      if folded then
        draft[#draft - 3] = "  corrected value"
        api.nvim_buf_set_lines(buf, -5, -4, false, { draft[#draft - 3] })
      end
      if rand(2) == 1 then
        api.nvim_exec_autocmds("TextChanged", { buffer = buf })
      end
      if rand(2) == 1 then
        commit.dismiss(buf)
      else
        api.nvim_exec_autocmds("BufWritePre", { buffer = buf })
      end
      request.on_done("Late result")
      assert.same(draft, lines(buf))
      assert.is_false(commit.is_visible(buf))
      api.nvim_buf_delete(buf, { force = true })
    end)
  end)

  it("distinguishes trailer edits from a newly typed subject when cancelling", function()
    check(813139, 36, function(rand, i)
      local cc = comments[rand(#comments)]
      local subject = "Draft " .. i
      local action = rand(5)
      local draft = { subject }
      if action ~= 1 then
        vim.list_extend(draft, { "", "Refs: #42", sign })
      end
      local buf = open(vim.list_extend(draft, { cc .. scissors, "+old" }))
      assert(commit.generate(buf, { force = true }))
      local edited = {
        { sign },
        {},
        { "Refs: #42", sign, "Co-authored-by: Editor" },
        { "Refs: #43", sign },
        { "fix: user subject", "Refs: #42", sign },
      }
      local change = edited[action]
      local prefix = rand(2) == 1 and { "", "" } or { cc .. " revised" }
      api.nvim_buf_set_lines(buf, 0, -3, false, vim.list_extend(prefix, change))
      if rand(2) == 1 then
        request.on_done("Suggestion")
      end
      commit.dismiss(buf)
      local expected = action == 5 and {} or { subject }
      if #expected > 0 and #change > 0 then
        expected[2] = ""
      end
      assert.same(vim.list_extend(expected, change), git.parse_commit_buffer(lines(buf)).message)
      api.nvim_buf_delete(buf, { force = true })
    end)
  end)

  it("ignores queued chunks after completion, cancellation or a failed stream", function()
    check(38279, 24, function(rand)
      local original = { "", "# note", "#" .. scissors }
      local buf = open(original)
      assert(commit.generate(buf))
      local action = rand(4)
      request.on_chunk("Partial answer")
      if action == 1 then
        request.on_done("Complete message")
      elseif action == 2 then
        assert(commit.dismiss(buf))
      else
        request.on_done(nil, { kind = action == 3 and "cancelled" or "timeout", message = "stopped" })
      end
      request.on_chunk(" plus a delayed chunk")
      assert.equal(action == 1, commit.accept(buf))
      if action == 1 then
        original[1] = "Complete message"
      end
      assert.same(original, lines(buf))
      api.nvim_buf_delete(buf, { force = true })
    end)
  end)

  it("cannot insert after the buffer becomes a tag, a different filetype or unmodifiable", function()
    check(563229, 16, function(rand)
      local original = { "", "#" .. scissors }
      local buf = open(original)
      assert(commit.generate(buf))
      request.on_chunk("Partial answer")
      local action = rand(3)
      if action == 1 then
        api.nvim_buf_set_name(buf, dir .. "/TAG_EDITMSG")
      elseif action == 2 then
        vim.bo[buf].filetype = "text"
      else
        vim.bo[buf].modifiable = false
      end
      request.on_done("Complete message")
      assert.is_false(commit.accept(buf))
      assert.same(original, lines(buf))
      if action == 3 then
        vim.bo[buf].modifiable = true
        assert(commit.accept(buf))
      else
        assert.is_false(commit.is_visible(buf))
      end
      api.nvim_buf_delete(buf, { force = true })
    end)
  end)

  it("honours dismissal and writes while automatic generation waits for Git's comment character", function()
    check(68921, 12, function(rand)
      local cc = comments[rand(#comments)]
      local buf = open({ "", cc .. " note" })
      require("slop.modules.commit.session").attach(buf)
      if rand(2) == 1 then
        commit.dismiss(buf)
      else
        api.nvim_exec_autocmds("BufWritePre", { buffer = buf })
      end
      lookup({ stdout = "core.commentstring " .. cc .. "\n" })
      assert.is_nil(request)
      assert.is_false(commit.next(buf))
      api.nvim_buf_delete(buf, { force = true })
    end)
  end)

  it("continues after comment-only edits during Git lookup, leaving new text and erased buffers alone", function()
    check(72073, 24, function(rand)
      local cc = comments[rand(#comments)]
      local buf = open({ "", cc .. " note" })
      assert(commit.generate(buf, { force = rand(2) == 1 }))
      local action = rand(4)
      local edits = { { "", cc .. " edited" }, { cc .. " note" }, { "Manual subject", cc .. " note" }, { "" } }
      api.nvim_buf_set_lines(buf, 0, -1, false, edits[action])
      lookup({ stdout = "core.commentstring " .. cc .. "\n" })
      assert.equal(action <= 2, request ~= nil)
      if request then
        request.on_done("Complete")
        assert(commit.accept(buf))
        assert.same({ "Complete" }, git.parse_commit_buffer(lines(buf), { comment_char = cc }).message)
      else
        assert.same(edits[action], lines(buf))
      end
      api.nvim_buf_delete(buf, { force = true })
    end)
  end)
end)
