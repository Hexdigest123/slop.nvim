local fuzz = require("fuzz")

describe("module registration", function()
  it("distinguishes a filetype binding from a request for the same key on a particular buffer", function()
    local keys = require("slop.core.keymaps")
    local api = vim.api
    local buf = api.nvim_create_buf(false, true)
    vim.bo[buf].filetype = "dynamic"
    vim.keymap.set("i", "<F9>", "original", { buf = buf })
    local key = { mode = "i", lhs = "<F9>", fallthrough = true, rhs = function() end }
    local spec = {
      name = "scoped",
      description = "Scoped key",
      defaults = { enabled = true },
      setup = function() end,
      keymaps = function(cfg)
        -- Reusing the table must not change the stored definition.
        key.ft = cfg.ft and { "dynamic" } or nil
        key.buffer = not cfg.ft
        key.desc, key.nowait = cfg.desc, cfg.nowait
        return { accept = key }
      end,
    }
    local requested = false
    fuzz.check(619219, 32, function(rand, i)
      local ft, nowait = rand(2) == 1, rand(2) == 1
      local desc = "accept " .. i
      keys.refresh("scoped", spec, { ft = ft, desc = desc, nowait = nowait })
      if ft then
        requested = false
      elseif rand(3) == 1 then
        keys.apply_buf("scoped", buf)
        requested = true
      end
      local maps = api.nvim_buf_get_keymap(buf, "i")
      assert.equal(1, #maps)
      if requested or ft then
        assert.equal("slop: " .. desc, maps[1].desc)
        assert.equal(nowait and 1 or 0, maps[1].nowait)
      else
        assert.equal("original", maps[1].rhs)
      end
    end)
    keys.remove("scoped", true)
    assert.equal("original", api.nvim_buf_get_keymap(buf, "i")[1].rhs)
    api.nvim_buf_delete(buf, { force = true })
  end)

  it("updates dynamic modes and handlers and releases obsolete Plug mappings", function()
    local keys = require("slop.core.keymaps")
    local calls = 0
    local spec = {
      name = "dynamic",
      description = "Dynamic keys",
      defaults = { enabled = true },
      setup = function() end,
      keymaps = function(cfg)
        calls = calls + 1
        local maps = {
          local_key = { mode = cfg.mode, desc = "local", buffer = true, lhs = "<F11>", rhs = cfg.rhs },
        }
        if cfg.global then
          maps.go = { mode = cfg.mode, desc = "go", lhs = "<F10>", rhs = cfg.rhs }
        end
        return maps
      end,
    }
    local plug = keys.plug("dynamic", "go")
    local modes = { "n", "i" }
    keys.apply("dynamic", spec, { mode = "n", rhs = "aa" })
    keys.apply_buf("dynamic", 0)
    fuzz.check(191027, 32, function(rand, i)
      local mode = modes[rand(2)]
      local rhs = rand(2) == 1 and "aa" or "bb"
      local global = rand(3) ~= 1
      keys.refresh("dynamic", spec, { mode = mode, rhs = rhs, global = global })
      assert.equal(i + 1, calls, "resolve each new configuration only once")
      for _, m in ipairs(modes) do
        assert.equal(global and mode == m and rhs or "", vim.fn.maparg(plug, m))
        assert.equal(global and mode == m and plug or "", vim.fn.maparg("<F10>", m))
        assert.equal(mode == m and rhs or "", vim.fn.maparg("<F11>", m))
      end
    end)
    keys.remove("dynamic", true)
    for _, m in ipairs(modes) do
      assert.equal("", vim.fn.maparg(plug, m))
      assert.equal("", vim.fn.maparg("<F11>", m))
    end
  end)

  it("moves only the keys requested for each buffer through changes and temporary opt-outs", function()
    local registry = require("slop.core.registry")
    local config = require("slop.config")
    local keys = require("slop.core.keymaps")
    local api = vim.api
    local a, b = api.nvim_create_buf(false, true), api.nvim_create_buf(false, true)
    local spec = {
      name = "moving",
      description = "test",
      defaults = { enabled = true },
      keymaps = {
        go = { mode = "n", desc = "go", buffer = true, lhs = "<F4>", rhs = "gg" },
        try = { mode = "n", desc = "try", buffer = true, lhs = "<F5>", fallthrough = true, rhs = function() end },
      },
      setup = function()
        keys.apply_buf("moving", a)
        keys.apply_buf("moving", b, { "go" })
      end,
      teardown = function() end,
    }
    config.setup({ modules = { moving = spec } })
    assert.truthy(registry.load("moving"))
    fuzz.check(58143, 24, function(rand)
      local go = ({ false, "<F4>", "<F6>" })[rand(3)]
      local try = ({ false, "<F5>", "<F7>" })[rand(3)]
      keys.refresh("moving", spec, { keymaps = { go = go, try = try } })
      for _, buf in ipairs({ a, b }) do
        local expected, actual = {}, {}
        if go then
          expected[go] = "gg"
        end
        if buf == a and try then
          expected[try] = "slop: try"
        end
        for _, mapping in ipairs(api.nvim_buf_get_keymap(buf, "n")) do
          actual[mapping.lhs] = mapping.callback and mapping.desc or mapping.rhs
        end
        assert.same(expected, actual)
      end
    end)
    config.setup({})
    for _, buf in ipairs({ a, b }) do
      assert.same({}, api.nvim_buf_get_keymap(buf, "n"))
      api.nvim_buf_delete(buf, { force = true })
    end
  end)

  it("tracks buffer mappings across enable, disable and removal without taking back user keys", function()
    local registry = require("slop.core.registry")
    local config = require("slop.config")
    local keys = require("slop.core.keymaps")
    local buf = vim.api.nvim_get_current_buf()
    local starts = 0
    local spec = {
      name = "buffered",
      description = "test",
      defaults = { enabled = true },
      keymaps = {
        go = { mode = "n", desc = "go", lhs = "<F4>", buffer = true, rhs = "AX<esc>" },
        back = { mode = "n", desc = "back", lhs = "<F5>", buffer = true, rhs = function() end },
        mine = { mode = "n", desc = "mine", lhs = "<F6>", buffer = true, rhs = "gg" },
      },
      setup = function()
        starts = starts + 1
        keys.apply_buf("buffered", buf)
      end,
    }
    vim.notify = function() end
    config.setup({ modules = { buffered = spec } })
    assert.truthy(registry.load("buffered"))
    vim.keymap.set("n", "<F6>", "G", { buf = buf })
    local function check(enabled)
      for _, lhs in ipairs({ "<F4>", "<F5>" }) do
        assert.equal(enabled, vim.fn.maparg(lhs, "n") ~= "")
      end
      assert.equal("G", vim.fn.maparg("<F6>", "n"))
      assert.equal(1, starts)
    end
    fuzz.check(42547, 24, function(rand)
      local enabled = rand(2) == 1
      if enabled then
        assert.truthy(registry.enable("buffered"))
      else
        registry.disable("buffered")
      end
      check(enabled)
    end)
    config.setup({})
    check(false)
    vim.keymap.del("n", "<F6>", { buf = buf })
  end)

  it("uses only the current implementation and its lazy event across repeated setup calls", function()
    local slop = require("slop")
    local registry = require("slop.core.registry")
    local live, versions = nil, {}
    for i = 1, 2 do
      versions[i] = {
        name = "sample",
        description = "test",
        defaults = { enabled = true },
        manifest = { events = { "User Sample" .. i } },
        api = { version = i },
        setup = function()
          assert.is_nil(live)
          live = i
        end,
        teardown = function()
          assert.equal(i, live)
          live = nil
        end,
      }
    end
    require("helpers").source_plugin()
    local active
    fuzz.check(45661, 40, function(rand)
      local version = versions[rand(0, 2)]
      local enabled = rand(4) ~= 1
      slop.setup({ modules = { sample = version }, sample = version and { enabled = enabled } or nil })
      if active ~= version or not enabled then
        active = nil
      end
      local event = rand(2)
      vim.api.nvim_exec_autocmds("User", { pattern = "Sample" .. event })
      if enabled and version == versions[event] then
        active = version
      end
      assert.equal(active ~= nil, registry.is_loaded("sample"))
      assert.equal(active and active.api.version, live)
      if version and enabled and rand(2) == 1 then
        assert.equal(version.api, slop.sample)
        active = version
      end
    end)
  end)

  it("replaces triggers and unused Plug stubs when a manifest is edited in place", function()
    local h = require("helpers")
    h.reset()
    local slop = require("slop")
    local registry = require("slop.core.registry")
    local plug = "<Plug>(slop-mutable-go)"
    local spec = {
      name = "mutable",
      description = "Mutable manifest",
      defaults = { enabled = true, keymaps = { go = "<F8>" } },
      manifest = { events = {}, keys = { go = { lhs = "<F8>", desc = "go" } } },
      keymaps = { go = { desc = "go", rhs = function() end } },
      setup = function() end,
      teardown = function() end,
    }
    h.source_plugin()
    fuzz.check(222523, 24, function(rand)
      local event = rand(2)
      local mode = rand(2) == 1 and "n" or "i"
      spec.manifest.events[1] = "User Mutable" .. event
      spec.manifest.keys.go.mode, spec.keymaps.go.mode = mode, mode
      slop.setup({ modules = { mutable = spec } })
      assert.not_equal("", vim.fn.maparg(plug, mode))
      assert.equal("", vim.fn.maparg(plug, mode == "n" and "i" or "n"))
      vim.api.nvim_exec_autocmds("User", { pattern = "Mutable" .. (3 - event) })
      assert.is_false(registry.is_loaded("mutable"))
      if rand(4) == 1 then
        vim.api.nvim_exec_autocmds("User", { pattern = "Mutable" .. event })
        assert.is_true(registry.is_loaded("mutable"))
        slop.setup({})
      end
    end)
    slop.setup({})
    assert.equal("", vim.fn.maparg(plug, "n"))
    assert.equal("", vim.fn.maparg(plug, "i"))
  end)
end)
