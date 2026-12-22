local contract = require("module_contract")
local h = require("helpers")

-- Simulate an existing module in a user's config, already required by another test.
local dir = h.tmpdir("external-module")
local source = [[
local config = require("slop.config")
return {
  name = "mine",
  description = "external config reader",
  defaults = { enabled = true, target = "default" },
  setup = function()
    vim.api.nvim_create_autocmd("User", {
      group = require("slop.core.util").augroup("mine"),
      pattern = "SlopMineTest",
      callback = function() end,
    })
  end,
  teardown = function() vim.api.nvim_del_augroup_by_name("slop.mine") end,
  api = { target = function() return config.get("mine").target end },
}
]]
h.write(dir .. "/lua/my/slop_module.lua", source)
vim.opt.runtimepath:append(dir)
local cached = require("my.slop_module")

contract("mine", {
  loader = "my.slop_module",
  config = { target = "fresh" },
  exercise = function(api)
    assert.not_equal(cached.api, api)
    assert.equal("fresh", api.target())
  end,
})

contract("mine", {
  loader = function()
    assert.equal(cached, package.loaded["my.slop_module"])
    return dofile(dir .. "/lua/my/slop_module.lua")
  end,
  config = { target = "factory" },
  exercise = function(api)
    assert.equal("factory", api.target())
  end,
})

it("reports an autocmd left in the module group before the next load", function()
  -- Run the deliberately broken contract in its own runner so a failing assertion is the test result.
  local file = dir .. "/leak_spec.lua"
  local bad = [[
local spec = dofile(%q)
spec.teardown = function() end
require("module_contract")(spec)
]]
  h.write(file, bad:format(dir .. "/lua/my/slop_module.lua"))
  local cmd = { vim.v.progpath, "--headless", "--clean", "-u", "NONE", "-l", h.root .. "/spec/runner.lua" }
  vim.list_extend(cmd, { "--child", file })
  local result = vim.system(cmd, { text = true }):wait(10000)
  assert.equal(1, result.code, result.stderr)
  assert.matches("slop%.mine: User autocmd remains after teardown", result.stdout)
end)
