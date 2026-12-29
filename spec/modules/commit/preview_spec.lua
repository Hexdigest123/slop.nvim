local h = require("helpers")
local api = vim.api

vim.env.GIT_CONFIG_GLOBAL = "/dev/null"
vim.env.GIT_CONFIG_NOSYSTEM = "1"
vim.env.GIT_INDEX_FILE = nil

describe("commit prompt preview", function()
  local dir, calls, commit

  local function git(...)
    local res = vim.system({ "git", ... }, { cwd = dir, text = true }):wait(10000)
    assert.equal(0, res.code, res.stderr)
  end

  local function open(message)
    h.write(dir .. "/.git/COMMIT_EDITMSG", message .. "\n\n# notes\n")
    vim.cmd.edit(dir .. "/.git/COMMIT_EDITMSG")
    vim.bo.filetype = "gitcommit"
    return api.nvim_get_current_buf()
  end

  local function wait(fn)
    assert(vim.wait(5000, fn, 5), "timed out")
  end

  local function preview(buf, opts)
    local value, err, done
    opts = opts or {}
    opts.on_done = function(result, why)
      value, err, done = result, why, true
    end
    assert.is_true(commit.preview(buf, opts))
    wait(function()
      return done
    end)
    return value, err
  end

  before_each(function()
    h.reset()
    vim.env.HOME = h.tmpdir("home")
    vim.cmd("silent! %bwipeout!")
    dir = h.tmpdir("preview")
    git("init", "-q", "-b", "main")
    git("config", "user.email", "me@example.com")
    git("config", "user.name", "Me")
    h.write(dir .. "/source.txt", "initial\n")
    git("add", "source.txt")
    git("commit", "-qm", "Initial subject")
    h.write(dir .. "/source.txt", "new line\n")
    h.write(dir .. "/.env", "DO-NOT-INCLUDE\n")
    git("add", "-f", "source.txt", ".env")
    vim.cmd.cd(dir)
    calls = {}
    vim.g.slop = { ai = h.mock_api() }
    require("slop").setup({ commit = { auto = false } })
    h.source_plugin()
    require("slop.services.ai").chat = function(req)
      calls[#calls + 1] = req
      return { cancel = function() end }
    end
    commit = require("slop").commit
  end)

  it("shows exactly the generated messages, with redaction, budget and no draft edits or model calls", function()
    local token = "ghp_" .. ("Q"):rep(36)
    h.write(vim.env.HOME .. "/.nvim/commit.md", "Personal voice " .. token)
    h.write(dir .. "/.nvim/commit.md", "Project voice " .. token)
    h.write(dir .. "/large.txt", ("extra staged line\n"):rep(500))
    git("add", "large.txt")
    require("slop").setup({ commit = { auto = false, max_diff_chars = 2000, instructions = "Use plain English." } })
    local buf = open("Draft subject")
    api.nvim_buf_set_lines(buf, 1, 1, false, { "", "Unsaved details" })
    local tick = api.nvim_buf_get_changedtick(buf)
    vim.cmd("Slop commit preview")
    wait(function()
      return api.nvim_buf_get_name(0) == "slop://commit/preview"
    end)
    local view = api.nvim_get_current_buf()
    assert.equal(0, #calls)
    assert.equal("nofile", vim.bo.buftype)
    assert.is_false(vim.bo.modifiable)
    assert.is_false(vim.bo.swapfile)
    local text = table.concat(api.nvim_buf_get_lines(view, 0, -1, false), "\n")
    assert.matches("Source: index.-Files: 3", text)
    assert.matches("Diff: %d+/2000 bytes.-Shortened: yes", text)
    assert.matches("diff truncated", text)
    assert.matches("diff of %.env omitted", text)
    assert.matches("Branch name: main", text)
    assert.matches("Initial subject", text)
    assert.matches("Personal voice <redacted>\n\nProject voice <redacted>", text)
    assert.matches("Use plain English", text)
    assert.falsy(text:find(token, 1, true))
    assert.falsy(text:find("DO-NOT-INCLUDE", 1, true))
    assert.falsy(text:find("Unsaved details", 1, true))
    h.feed("q")
    assert.is_false(api.nvim_buf_is_valid(view))
    assert.equal(buf, api.nvim_get_current_buf())
    local result = assert(preview(buf))
    assert.is_true(result.cut)
    assert.equal(3, result.file_count)
    assert.truthy(result.diff_bytes <= result.max_diff_chars)
    assert.equal(0, #calls)
    assert.equal(tick, api.nvim_buf_get_changedtick(buf))
    assert.is_true(vim.bo.modified)
    assert.equal(0, commit.state(buf).attempt)
    assert.is_true(commit.regenerate(buf))
    wait(function()
      return #calls == 1
    end)
    local messages = calls[1].messages
    assert.equal("commit", calls[1].source)
    assert.same(messages, result.messages)
    local rendered = "## system\n\n" .. messages[1].content .. "\n\n## user\n\n" .. messages[2].content
    assert.equal(rendered, text:match("## system.*"))
    calls[1].on_done("A complete suggestion")
    assert.is_true(commit.dismiss(buf))
    assert.equal("Unsaved details", api.nvim_buf_get_lines(buf, 2, 3, false)[1])
  end)

  it("uses the source file's repository and staged text only, with no API or ACP requests", function()
    require("slop").setup({ commit = { provider = "acp", acp = { "unused-test-command" } } })
    local dispatched = 0
    require("slop.services.ai.backend").request = function()
      dispatched = dispatched + 1
      error("unexpected provider call")
    end
    vim.cmd.cd(h.tmpdir("other-cwd"))
    h.write(dir .. "/source.txt", "UNSTAGED\n")
    vim.cmd.edit(dir .. "/source.txt")
    api.nvim_buf_set_lines(0, 0, -1, false, { "UNSAVED" })
    local result = assert(preview(0))
    local text = result.messages[2].content
    assert.equal("index", result.source)
    assert.matches("%+new line", text)
    assert.falsy(text:find("UNSTAGED", 1, true))
    assert.falsy(text:find("UNSAVED", 1, true))
    assert.falsy(text:find("DO-NOT-INCLUDE", 1, true))
    assert.is_nil(commit.state(0))
    git("restore", "--staged", ".")
    local none, err = preview(0)
    assert.is_nil(none)
    assert.matches("no staged changes", err)
    assert.equal("UNSAVED", api.nvim_get_current_line())
    assert.equal(0, dispatched)
  end)

  it("previews a cached variant or a fresh snapshot without disturbing the current suggestion", function()
    local buf = open("")
    assert.is_true(commit.generate(buf))
    wait(function()
      return #calls == 1
    end)
    calls[1].on_done("Keep this suggestion")
    h.write(dir .. "/source.txt", "restaged\n")
    git("add", "source.txt")
    assert.same(calls[1].messages, preview(buf).messages)
    assert.matches("%+restaged", preview(buf, { fresh = true }).messages[2].content)
    assert.same(calls[1].messages, preview(buf).messages)
    assert.equal(1, #calls)
    assert.is_true(commit.accept(buf))
    assert.equal("Keep this suggestion", api.nvim_get_current_line())
  end)

  it("can preview the index without a provider and refuses to replace a draft", function()
    vim.g.slop = nil
    require("slop").setup({})
    local buf = open("unsaved subject")
    local result = assert(preview(buf))
    assert.matches("%+new line", result.messages[2].content)
    assert.is_false(commit.regenerate(buf))
    assert.equal("unsaved subject", api.nvim_buf_get_lines(buf, 0, 1, false)[1])
    assert.equal(0, #calls)
  end)

  it("a preview started while attaching an empty buffer never triggers auto generation", function()
    require("slop").setup({})
    local buf = open("")
    local result = assert(preview(buf))
    assert.matches("%+new line", result.messages[2].content)
    assert.equal("idle", commit.state(buf).status)
    assert.equal(0, #calls)
  end)
end)
