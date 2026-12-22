local contract = require("module_contract")

-- A runtimepath module with a startup key.
contract("hello", {
  config = { silent = true },
  keymap = "greet",
  event = { name = "Greet", data = { text = "Hello, world!", count = 1 } },
})

-- An opts.modules spec with a Lua action. No manifest or installation required.
local active = false
local wave = {
  name = "wave",
  description = "Wave to a friend",
  defaults = { enabled = false, target = "friend" },
  schema = function(cfg, check)
    check("target", cfg.target, "string")
  end,
  setup = function()
    active = true
  end,
  teardown = function()
    active = false
  end,
  api = {
    wave = function()
      local config = require("slop.config")
      if active and #config.errors("wave") == 0 then
        require("slop.core.events").emit("wave", "Done", { target = config.get("wave").target })
      end
    end,
  },
}

contract(wave, {
  config = { target = "Neovim" },
  exercise = function(api)
    api.wave()
  end,
  event = { name = "Done", data = { target = "Neovim" } },
})
