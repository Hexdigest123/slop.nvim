local h = require("helpers")

describe("services.ai.context.skills", function()
  local skills, root, dir

  local function names(text)
    return vim.tbl_map(function(skill)
      return skill.name
    end, (skills.find(text, root)))
  end

  local function files(skill)
    return vim.tbl_map(function(file)
      return file.rel
    end, skill.files)
  end

  before_each(function()
    h.reset()
    vim.cmd("silent! %bwipeout!")
    vim.notify = function() end
    root = h.tmpdir("skills")
    vim.fn.mkdir(root .. "/.git", "p")
    vim.cmd.cd(root)
    dir = root .. "/.nvim/skills/"
    skills = require("slop.services.ai.context.skills")
  end)

  it("finds skills by whole words, however they are spelled, in the order they are named", function()
    h.write(dir .. "cloudflare/SKILL.md", "Use wrangler.")
    h.write(dir .. "Cloudflare_Workers/SKILL.md", "Use bindings.")
    h.write(dir .. "testing.md", "Use fakes.")
    h.write(dir .. "c++.md", "Use C++23.")
    h.write(dir .. "grüße.md", "Say hello.")
    h.write(dir .. "notes.txt", "not a skill")
    assert.same({ "Cloudflare_Workers", "c++", "cloudflare", "grüße", "testing" }, skills.names(root))
    for text, expected in pairs({
      ["how can we integrate cloudflare with this"] = { "cloudflare" },
      ["Cloudflare's API, `CLOUDFLARE`?"] = { "cloudflare" },
      ["move it to cloudflare workers"] = { "Cloudflare_Workers" },
      ["cloudflare-workers or plain cloudflare, plus testing"] = { "Cloudflare_Workers", "cloudflare", "testing" },
      ["testing,cloudflare"] = { "testing", "cloudflare" },
      ["port it to C++"] = { "c++" },
      ["GRÜSSE und Grüße"] = { "grüße" },
      ["@cloudflare, please"] = { "cloudflare" },
      ["see @docs/cloudflare.md and @cloudflare/index.ts"] = {},
      ["cloudflared my_testing testing2 übertesting notes"] = {},
      [""] = {},
    }) do
      assert.same(expected, names(text), text)
    end
    assert.is_true(skills.exists("Cloudflare", root))
    assert.is_false(skills.exists("notes", root))
    assert.same({}, (skills.find("cloudflare", root, { cloudflare = true })))
  end)

  it("reads the whole folder, SKILL.md first, without secrets, binary or hidden files", function()
    local token = "ghp_" .. ("x"):rep(36)
    h.write(dir .. "cloudflare/api.md", "token = " .. token .. "\n\n")
    h.write(dir .. "cloudflare/SKILL.md", "# Cloudflare\nUse wrangler.\n")
    h.write(dir .. "cloudflare/examples/worker.ts", "export default {}\n")
    h.write(dir .. "cloudflare/examples/SKILL.md", "nested\n")
    h.write(dir .. "cloudflare/logo.png", "\137PNG\0\0")
    h.write(dir .. "cloudflare/.draft.md", "draft")
    h.write(dir .. "cloudflare/node_modules/x/readme.md", "package")
    h.write(dir .. "cloudflare/server.key", "blocked")
    h.write(dir .. "cloudflare/empty.md", "\n")
    h.write(dir .. "cloudflare.md", "Same name, one file.\n")
    local found, problems = skills.find("cloudflare", root)
    assert.equal(1, #found)
    local base = ".nvim/skills/cloudflare"
    assert.same({
      base .. "/SKILL.md",
      base .. ".md",
      base .. "/api.md",
      base .. "/examples/SKILL.md",
      base .. "/examples/worker.ts",
    }, files(found[1]))
    assert.same({ "skill cloudflare: " .. base .. "/server.key was not read (blocked by secrets rules)" }, problems)
    assert.equal("cloudflare (5 files)", skills.label(found))
    local text = skills.render(found)
    assert.truthy(
      text:find('<skill name="cloudflare">\n<file path="' .. base .. '/SKILL.md">\n# Cloudflare\n', 1, true)
    )
    assert.truthy(text:find("token = <redacted>\n</file>", 1, true))
    assert.falsy(text:find(token, 1, true))
    assert.falsy(text:find("Not included", 1, true))
  end)

  it("sends live buffers, but nothing that is still under review", function()
    h.write(dir .. "testing.md", "saved")
    vim.cmd.edit(dir .. "testing.md")
    vim.api.nvim_buf_set_lines(0, 0, -1, false, { "unsaved" })
    assert.equal("unsaved", skills.find("testing", root)[1].files[1].text)
    require("slop.services.ai.context").in_review = function()
      return true
    end
    local found, problems = skills.find("testing", root)
    assert.same({}, found)
    assert.same({ "skill testing: .nvim/skills/testing.md was not read (pending inline review)" }, problems)
  end)

  it("keeps a skill within ai.skills.max_chars and names the files that were left out", function()
    require("slop").setup({ ai = { skills = { max_chars = 100 } } })
    h.write(dir .. "cloudflare/SKILL.md", "Read d1.md for databases.\n")
    h.write(dir .. "cloudflare/d1.md", ("d1 line\n"):rep(20))
    h.write(dir .. "cloudflare/kv.md", "short\n")
    h.write(dir .. "cloudflare/tls.key", "blocked")
    h.write(dir .. "testing.md", ("test line\n"):rep(20))
    h.write(dir .. "minified/a.js", ("x"):rep(500))
    h.write(dir .. "minified/b.md", "Use a.js.\n")
    h.write(dir .. "blob.md", ("x"):rep(500))
    local base = ".nvim/skills/cloudflare/"
    local found = skills.find("cloudflare", root)
    assert.same({ base .. "SKILL.md" }, files(found[1]))
    assert.same({ base .. "d1.md", base .. "kv.md" }, found[1].more)
    assert.equal("cloudflare (only SKILL.md; with 2 more files it exceeds ai.skills.max_chars)", skills.label(found))
    -- the names help only a model that can open the files
    assert.falsy(skills.render(found):find("d1.md\n", 1, true))
    assert.truthy(skills.render(found, true):find(base .. "d1.md\n" .. base .. "kv.md\n</skill>", 1, true))

    found = skills.find("testing", root)
    assert.equal("testing (cut at ai.skills.max_chars)", skills.label(found))
    assert.truthy(skills.render(found):find("test line\n[truncated]\n</file>", 1, true))
    assert.truthy(#found[1].files[1].text <= 100)

    -- a file that is one long line cannot be cut
    assert.same({ ".nvim/skills/minified/b.md" }, files(skills.find("minified", root)[1]))
    local _, problems = skills.find("blob", root)
    assert.same({ "skill blob: no text files that fit in ai.skills.max_chars" }, problems)
  end)

  it("follows no links, reports an empty skill and can be turned off", function()
    local outside = h.tmpdir("outside")
    h.write(outside .. "/SKILL.md", "private")
    vim.fn.mkdir(dir .. "empty", "p")
    h.write(dir .. "mixed/SKILL.md", "fine")
    assert(vim.uv.fs_symlink(outside, dir .. "linked"))
    assert(vim.uv.fs_symlink(outside .. "/SKILL.md", dir .. "mixed/more.md"))
    local found, problems = skills.find("linked, empty and mixed", root)
    assert.equal("mixed", skills.label(found))
    assert.same({
      "skill linked: .nvim/skills/linked is a symbolic link and was not read",
      "skill empty: no text files",
      "skill mixed: .nvim/skills/mixed/more.md is a symbolic link and was not read",
    }, problems)

    require("slop").setup({ ai = { skills = false } })
    assert.same({}, (skills.find("mixed", root)))
    assert.same({}, skills.names(root))
    assert.is_false(skills.exists("mixed", root))

    require("slop").setup({})
    vim.fn.rename(root .. "/.nvim", outside .. "/.nvim")
    assert(vim.uv.fs_symlink(outside .. "/.nvim", root .. "/.nvim"))
    assert.same({}, skills.names(root))
  end)

  it("validates its options", function()
    local config = require("slop.config")
    local base = config.get("ai")
    local function errors(value)
      return table.concat(config.validate("ai", vim.tbl_extend("force", base, { skills = value })), "\n")
    end
    assert.equal("", errors(false))
    assert.equal("", errors({ max_chars = 1 }))
    assert.matches("ai%.skills%.max_chars", errors({ max_chars = 0 }))
    assert.matches("ai%.skills%.max_chars", errors({ max_chars = 1.5 }))
    assert.matches("ai%.skills", errors(true))
  end)

  it("lists the skills in :Slop health", function()
    h.write(dir .. "cloudflare/SKILL.md", "Use wrangler.")
    h.write(dir .. "testing.md", "Use fakes.")
    local info, original = {}, vim.health.info
    vim.health.info = function(text)
      info[#info + 1] = text
    end
    local ok, err = pcall(require("slop.services.ai").health)
    vim.health.info = original
    assert(ok, err)
    assert.truthy(vim.tbl_contains(info, "Project skills: cloudflare, testing"), vim.inspect(info))
  end)
end)
