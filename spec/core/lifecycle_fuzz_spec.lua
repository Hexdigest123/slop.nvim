local fuzz = require("fuzz")
local h = require("helpers")

it("keeps all built-in module APIs and default keys consistent across enable, disable and setup", function()
  local slop = require("slop")
  local registry = require("slop.core.registry")
  local manifest = require("slop.manifest")
  local keys = require("slop.core.keymaps")
  local names = vim.tbl_keys(manifest)
  table.sort(names)
  local opts = { ai = h.mock_api() }
  local enabled, errors = {}, {}
  local notify = vim.notify
  vim.notify = function(msg, level)
    if level == vim.log.levels.ERROR then
      errors[#errors + 1] = msg
    end
  end
  for _, name in ipairs(names) do
    opts[name], enabled[name] = { enabled = true }, true
  end
  slop.setup(opts)
  h.source_plugin()

  local function verify()
    local expected = {}
    for _, name in ipairs(names) do
      local entry = manifest[name]
      local on = enabled[name] and (not entry.ai or opts.ai ~= false)
      local mod, err = registry.load(name, { silent = true })
      if on then
        assert.truthy(mod, err)
        assert.equal(mod, slop[name], name)
      else
        assert.is_nil(mod, name)
        assert.equal("disabled", err, name)
      end
      for action, key in pairs(entry.keys or {}) do
        if on and key.lhs and (not key.ai or opts.ai ~= false) then
          local modes = key.mode
          for _, mode in ipairs(type(modes) == "table" and modes or { modes }) do
            expected[mode .. vim.keycode(key.lhs)] = keys.plug(name, action)
          end
        end
      end
    end
    local actual = {}
    for _, mode in ipairs({ "n", "x" }) do
      for _, m in ipairs(vim.api.nvim_get_keymap(mode)) do
        if m.rhs and vim.startswith(m.rhs, "<Plug>(slop-") then
          actual[mode .. vim.keycode(m.lhs)] = m.rhs
        end
      end
    end
    assert.same(expected, actual)
    assert.same({}, errors)
  end
  verify()
  fuzz.check(830301, 24, function(rand)
    local name = names[rand(#names)]
    local action = rand(5)
    if action == 1 then
      opts.ai = opts.ai == false and h.mock_api() or false
      slop.setup(opts)
    elseif action == 2 then
      vim.g.mapleader = ({ " ", ",", ";" })[rand(3)]
      slop.setup(opts)
    elseif action == 3 or (manifest[name].ai and not opts.ai) then
      registry.disable(name)
      enabled[name] = false
    else
      assert.truthy(registry.enable(name))
      enabled[name] = true
    end
    verify()
  end)
  for _, name in ipairs(names) do
    registry.disable(name)
  end
  vim.notify = notify
  assert.same({}, errors)
end)

it("offers only applicable module and action completions without starting a module", function()
  h.reset()
  local slop = require("slop")
  local registry = require("slop.core.registry")
  local manifest = require("slop.manifest")
  local names = vim.tbl_keys(manifest)
  table.sort(names)
  h.source_plugin()
  fuzz.check(873173, 24, function(rand)
    local ai = rand(2) == 1
    ---@type slop.Opts
    local opts = { ai = ai and h.mock_api() or false }
    local top, enable, disable = { "health", "log", "modules" }, {}, {}
    for _, name in ipairs(names) do
      local on = rand(2) == 1
      opts[name] = { enabled = on }
      if ai or not manifest[name].ai then
        if on then
          top[#top + 1], disable[#disable + 1] = name, name
        else
          enable[#enable + 1] = name
        end
      end
    end
    slop.setup(opts)
    table.sort(top)
    local cmd = ({ "Sl ", "Slo ", "Slop ", "5Slop! ", "'<,'>Slop " })[rand(5)]
    local function complete(s)
      return vim.fn.getcompletion(cmd .. s, "cmdline")
    end
    assert.same(top, complete(""))
    assert.same(enable, complete("modules enable "))
    assert.same(disable, complete("modules disable "))
    local name = names[rand(#names)]
    assert.same({}, complete("modules disable " .. name .. " "))
    local actions = complete(name .. " ")
    if vim.list_contains(disable, name) then
      local spec = assert(registry.spec(name))
      for action in pairs(spec.commands or {}) do
        local key = (manifest[name].keys or {})[action]
        assert.equal(ai or not (key and key.ai), vim.list_contains(actions, action), name .. " " .. action)
      end
    else
      assert.same({}, actions, name)
    end
    assert.is_false(registry.is_loaded(name), name)
  end)
end)
