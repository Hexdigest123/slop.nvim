-- End to end: a real `git commit` launches a headless nvim as $GIT_EDITOR; slop lazy-loads on FileType gitcommit,
-- gathers the diff (here only visible through git's GIT_INDEX_FILE, because of `-a`), "streams" a stubbed
-- ai.chat reply as ghost text, and the buffer-local <C-y> accepts it before :wq.
local h = require("helpers")

vim.env.GIT_CONFIG_GLOBAL = "/dev/null"
vim.env.GIT_CONFIG_NOSYSTEM = "1"

local function sh(dir, args)
  local cmd = { "git" }
  vim.list_extend(cmd, args)
  local res = vim.system(cmd, { cwd = dir, text = true }):wait(10000)
  assert(res.code == 0, table.concat(args, " ") .. ": " .. tostring(res.stderr))
  return res.stdout
end

local INIT = [[
vim.opt.rtp:prepend(%q)
vim.g.mapleader = " "
local out = %q
local reply = %q
local draft = %q
local ai = require("slop.services.ai")
ai.chat = function(req)
  vim.fn.writefile(vim.api.nvim_buf_get_lines(req.buf, 0, -1, false), out .. "/editor.txt")
  local f = assert(io.open(out .. "/prompt.txt", "w"))
  f:write(req.messages[2].content)
  f:close()
  vim.defer_fn(function()
    req.on_chunk("```text\nfeat: e2e", "```text\nfeat: e2e")
    req.on_done(reply)
  end, 20)
  return { cancel = function() end, is_active = function() return false end }
end
require("slop").setup({
  ai = { provider = "api", api = { url = "http://127.0.0.1:9", model = "mock", api_key = false } },
  commit = { style = "conventional", unstaged_fallback = false, auto = draft == "" },
})
if %s or draft ~= "" then
  vim.api.nvim_create_autocmd("VimEnter", {
    callback = function()
      vim.schedule(function()
        if draft ~= "" then
          vim.api.nvim_buf_set_lines(0, 0, 1, false, { draft })
        end
        vim.cmd("Slop commit!")
      end)
    end,
  })
end
vim.api.nvim_create_autocmd("User", {
  pattern = "SlopCommitGenerated",
  callback = function()
    vim.schedule(function()
      if draft == "" then
        vim.api.nvim_feedkeys(vim.keycode("<C-y>"), "mx", false)
      end
      vim.cmd("wq")
    end)
  end,
})
vim.defer_fn(function() vim.cmd("cquit") end, 8000)
]]

--- A repository with one commit and an unstaged change of a.txt.
local function repo()
  local dir = h.tmpdir("e2e")
  sh(dir, { "init", "-q", "-b", "main" })
  sh(dir, { "config", "user.email", "me@example.com" })
  sh(dir, { "config", "user.name", "Me" })
  h.write(dir .. "/a.txt", "one\n")
  sh(dir, { "add", "a.txt" })
  sh(dir, { "commit", "-q", "-m", "feat(core): first" })
  h.write(dir .. "/a.txt", "one\nonly via commit -a\n") -- NOT staged: only GIT_INDEX_FILE shows it
  return dir
end

--- Run `git <args>` in `dir` with the headless editor of INIT; returns the prompt it sent.
local function git_with_editor(dir, args, force, draft)
  local out = h.tmpdir("out")
  local init = out .. "/init.lua"
  local reply = "```text\nfeat: e2e message\n\nBody line.\n```"
  h.write(init, INIT:format(h.root, out, reply, draft or "", tostring(force == true)))
  local editor = ("%s --headless --clean -u %s"):format(vim.v.progpath, init)
  local cmd = { "git" }
  vim.list_extend(cmd, args)
  local res = vim.system(cmd, { cwd = dir, env = { GIT_EDITOR = editor }, text = true, timeout = 20000 }):wait(25000)
  assert.equal(0, res.code, (res.stderr or "") .. (res.stdout or ""))
  return assert(h.read(out .. "/prompt.txt")), assert(h.read(out .. "/editor.txt"))
end

describe("commit e2e", function()
  it("git commit -a -> ghost text -> <C-y> -> committed message", function()
    local dir = repo()
    local prompt = git_with_editor(dir, { "commit", "-a" })
    assert.equal("feat: e2e message\n\nBody line.", vim.trim(sh(dir, { "log", "-1", "--format=%B" })))
    assert.matches("%+only via commit %-a", prompt)
    assert.matches("Branch name: main", prompt)
    assert.matches("%- feat%(core%): first", prompt)
    assert.matches("Conventional Commits", prompt)
  end)

  it("git commit -s: the sign-off git wrote does not count as a message, and it stays", function()
    local dir = repo()
    git_with_editor(dir, { "commit", "-a", "-s" })
    assert.equal(
      "feat: e2e message\n\nBody line.\n\nSigned-off-by: Me <me@example.com>",
      vim.trim(sh(dir, { "log", "-1", "--format=%B" }))
    )
  end)

  it("a comment-only commit.template: the message goes on the empty line git leaves after it", function()
    local dir = repo()
    h.write(dir .. "/.git/template.txt", "# <type>(<scope>): <subject>\n#\n# Explain why\n")
    sh(dir, { "config", "commit.template", dir .. "/.git/template.txt" })
    git_with_editor(dir, { "commit", "-a" })
    assert.equal("feat: e2e message\n\nBody line.", vim.trim(sh(dir, { "log", "-1", "--format=%B" })))
  end)

  it("uses the pathspec commit's temporary index even when a verbose diff is present", function()
    local dir = repo()
    h.write(dir .. "/other.txt", "staged for the next commit\n")
    h.write(dir .. "/--amend", "literal path\n")
    sh(dir, { "add", "--", "other.txt", "--amend" })
    local prompt = git_with_editor(dir, { "commit", "-v", "--", "a.txt", "--amend" })
    assert.matches("%+only via commit %-a", prompt)
    assert.matches("%+literal path", prompt)
    assert.falsy(prompt:find("+one\n", 1, true), "the filename --amend is not an option")
    assert.falsy(prompt:find("other.txt", 1, true))
    assert.equal("other.txt\n", sh(dir, { "diff", "--cached", "--name-only" }))
  end)

  it("includes the pre-commit hook's staged file even when the verbose snapshot omits it", function()
    local dir = repo()
    local hook = dir .. "/.git/hooks/pre-commit"
    h.write(hook, "#!/bin/sh\necho hook-added > hook.txt\ngit add hook.txt\n")
    assert(vim.uv.fs_chmod(hook, 493))
    local prompt, before = git_with_editor(dir, { "commit", "-v", "-a" })
    assert.matches("diff %-%-git", before)
    assert.falsy(before:find("hook-added", 1, true))
    assert.matches("%+hook%-added", prompt)
    assert.equal("hook-added\n", sh(dir, { "show", "HEAD:hook.txt" }))
  end)

  it("resolves verbose amend and commits the whole mixed trailer paragraph once", function()
    local dir = repo()
    local trailers = "Fixes: #42\nSigned-off-by: Me <me@example.com>\nRefs: #27"
    sh(dir, { "commit", "-qam", "Original subject\n\nBefore amendment\n\n" .. trailers })
    local prompt = git_with_editor(dir, { "commit", "--amend", "-v" }, true)
    assert.matches("<amended%-commit>.-Before amendment", prompt)
    assert.matches("%+only via commit %-a", prompt)
    assert.equal("feat: e2e message\n\nBody line.\n\n" .. trailers, vim.trim(sh(dir, { "log", "-1", "--format=%B" })))
  end)

  it("writes the typed draft when EditorConfig trims the verbose diff before :wq", function()
    local dir = repo()
    h.write(dir .. "/.editorconfig", "root = true\n\n[*]\ntrim_trailing_whitespace = true\n")
    h.write(dir .. "/a.txt", "one\ntrim this line  \n")
    sh(dir, { "add", "a.txt" })
    local _, before = git_with_editor(dir, { "commit", "-v" }, false, "My own draft")
    assert.matches("%+trim this line  \n", before)
    assert.matches("%+trim this line\n", h.read(dir .. "/.git/COMMIT_EDITMSG"), "EditorConfig must have run")
    assert.equal("My own draft", vim.trim(sh(dir, { "log", "-1", "--format=%B" })))
  end)

  it("keeps the cherry-pick -x provenance line and -s sign-off when amending", function()
    local dir = repo()
    sh(dir, { "checkout", "-qb", "topic" })
    sh(dir, { "commit", "-qam", "Original subject\n\nOriginal body" })
    local hash = vim.trim(sh(dir, { "rev-parse", "HEAD" }))
    sh(dir, { "checkout", "-q", "main" })
    sh(dir, { "cherry-pick", "-x", "-s", hash })
    local trailers = "(cherry picked from commit " .. hash .. ")\nSigned-off-by: Me <me@example.com>"
    assert.equal("Original subject\n\nOriginal body\n\n" .. trailers, vim.trim(sh(dir, { "log", "-1", "--format=%B" })))
    git_with_editor(dir, { "commit", "--amend", "-v" }, true)
    assert.equal("feat: e2e message\n\nBody line.\n\n" .. trailers, vim.trim(sh(dir, { "log", "-1", "--format=%B" })))
  end)

  it("a verbose shallow amend describes only the change on top of HEAD", function()
    local dir = repo()
    h.write(dir .. "/b.txt", "second\n")
    sh(dir, { "add", "b.txt" })
    sh(dir, { "commit", "-qm", "Second commit" })
    local clone = h.tmpdir("e2e-shallow") .. "/clone"
    sh(dir, { "clone", "-q", "--depth=1", "file://" .. dir, clone })
    sh(clone, { "config", "user.email", "me@example.com" })
    sh(clone, { "config", "user.name", "Me" })
    h.write(clone .. "/b.txt", "new on top\n")
    sh(clone, { "add", "b.txt" })
    local prompt = git_with_editor(clone, { "commit", "--amend", "-v" }, true)
    assert.matches("<amended%-commit>.-Second commit", prompt)
    assert.matches("%-second\n%+new on top", prompt)
    assert.falsy(prompt:find("a.txt", 1, true))
  end)
end)
