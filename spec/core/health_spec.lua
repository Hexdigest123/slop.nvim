local h = require("helpers")

describe(":checkhealth slop", function()
  it("runs without errors and covers core, modules and services", function()
    local out = h.checkhealth()
    assert.matches("slop: core", out)
    assert.matches("slop: modules", out)
    assert.matches("slop: term", out)
    assert.matches("slop: service ai", out)
    assert.matches("Shared AI provider: undefined", out)
    for _, tag in ipairs({ "slop-ai-lazyvim", "slop-ai-api", "slop-ai-acp", "slop-ai-overrides", "slop-ai-off" }) do
      assert.truthy(out:find("|" .. tag .. "|", 1, true), tag)
    end
    local _, missing = out:gsub("AI provider: undefined%. Configure ", "")
    assert.equal(6, missing)
    assert.falsy(out:find("MISTRAL_API_KEY", 1, true))
    assert.falsy(out:find("vibe-acp", 1, true))
    assert.falsy(out:find("ERROR", 1, true), out)
  end)

  it("opens each AI setup link with CTRL-] from :Slop health", function()
    local rt = h.tmpdir("slop-help")
    h.write(rt .. "/doc/slop-ai.txt", assert(h.read(h.root .. "/doc/slop-ai.txt")))
    local out = h.nvim(([[
local rt = %q
vim.opt.rtp:prepend(rt)
vim.cmd.helptags(rt .. "/doc")
vim.cmd("Slop health")
assert(vim.wait(5000, function() return vim.bo.filetype == "checkhealth" end))
for _, tag in ipairs({ "slop-ai-lazyvim", "slop-ai-api", "slop-ai-acp", "slop-ai-overrides", "slop-ai-off" }) do
  assert(vim.fn.search("\\V" .. tag, "w") > 0, tag)
  vim.cmd("normal! " .. vim.keycode("<C-]>"))
  assert(vim.api.nvim_get_current_line():find("*" .. tag .. "*", 1, true), tag)
  vim.cmd("normal! " .. vim.keycode("<C-t>"))
end
io.stdout:write("opened every setup link")
]]):format(rt))
    assert.matches("opened every setup link", out)
  end)

  it("describes a missing API model or agent command with the matching help link", function()
    local api = h.checkhealth([[require("slop").setup({ ai = { provider = "api", api = { service = "openai" } } })]])
    assert.matches("ai%.api%.model is undefined.-|slop%-ai%-api|", api)
    local acp = h.checkhealth([[require("slop").setup({ ai = { provider = "acp" } })]])
    assert.matches("Set ai%.acp to the agent command.-|slop%-ai%-acp|", acp)
  end)

  it("finds the health check when LuaRocks puts the Lua files outside runtimepath", function()
    local rt = h.tmpdir("health-runtime")
    local bridge = "/autoload/health/slop.vim"
    h.write(rt .. bridge, assert(h.read(h.root .. bridge)))
    local out = h.checkhealth(([[
local root = %q
vim.opt.runtimepath:remove(root)
vim.opt.runtimepath:prepend(%q)
package.path = root .. "/lua/?.lua;" .. root .. "/lua/?/init.lua;" .. package.path
assert(#vim.api.nvim_get_runtime_file("lua/slop/health.lua", true) == 0)
]]):format(h.root, rt))
    assert.matches("slop: core", out)
    assert.matches("slop: service ai", out)
    assert.falsy(out:find("ERROR", 1, true), out)
  end)

  it("reports config errors and unknown options", function()
    local out = h.checkhealth([[
vim.notify = function() end
require("slop").setup({ ui = { picker = 1 }, term = { nope = true } })
]])
    assert.matches("ui%.picker", out)
    assert.matches("term%.nope", out)
  end)

  it("prints neither option values (a pasted key) nor logged messages", function()
    local out = h.checkhealth([[
vim.notify = function() end
require("slop").setup({ ai = { providers = { fim = { api_key = "sk-FAKE-pasted-0000" } } } })
require("slop.core.log").error("request failed, token sk-FAKE-logged-0000")
]])
    assert.matches("api_key: expected env var name|function|false, got string", out)
    assert.matches("error%(s%) logged this session", out)
    assert.falsy(out:find("sk-FAKE-logged-0000", 1, true), "logged message")
    for line in out:gmatch("[^\n]+") do
      if line:find("config", 1, true) then
        assert.falsy(line:find("sk-FAKE-pasted-0000", 1, true), line)
      end
    end
    assert.falsy(out:match("slop: core(.-)slop: modules"):find("sk-FAKE", 1, true))
  end)

  it("checks the options of a module that a mistake leaves disabled", function()
    local out = h.checkhealth([[
vim.notify = function() end
require("slop").setup({ term = { enabled = "yes" } })
]])
    assert.matches("slop: term %(disabled%)", out)
    assert.matches("term%.enabled: expected boolean, got string", out)
  end)

  it("never prints API key values", function()
    local out = h.checkhealth([[
vim.uv.os_setenv("MISTRAL_API_KEY", "sk-very-secret-value")
require("slop").setup({ ai = { provider = "api", api = { service = "mistral", model = "test" } } })
]])
    assert.matches("MISTRAL_API_KEY is set", out)
    assert.falsy(out:find("sk-very-secret-value", 1, true))
  end)

  it("warns about an explicitly configured retiring Codestral model", function()
    local out = h.checkhealth([[
require("slop").setup({ ai = { provider = "api", api = { service = "mistral", model = "codestral-latest" } } })
]])
    assert.matches("Codestral retirement date: 2026%-12%-31", out)
  end)
end)
