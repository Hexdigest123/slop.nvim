-- Register a lifecycle test with scripts/test. See :help slop-module for examples.
local h = require("helpers")

---@class slop.test.ContractOpts
---@field loader? string|fun(): slop.ModuleSpec  fresh require path or factory, evaluated after h.reset()
---@field config? table
---@field keymap? string
---@field exercise? fun(api: table)
---@field event? {name: string, data?: any}

---@param subject string|slop.ModuleSpec  runtimepath name or an opts.modules spec
---@param opts? slop.test.ContractOpts
return function(subject, opts)
  opts = opts or {}
  assert(not opts.loader or type(subject) == "string", "pass the module name when using loader")
  local name = type(subject) == "string" and subject or subject.name
  describe(name .. " module contract", function()
    local notify, errors, spec, setup, teardown, cached

    before_each(function()
      h.reset()
      notify, errors = vim.notify, {}
      vim.notify = function(msg, level)
        if level == vim.log.levels.ERROR then
          errors[#errors + 1] = msg
        end
      end
    end)

    after_each(function()
      local reg = package.loaded["slop.core.registry"]
      if reg and reg.is_loaded(name) then
        pcall(reg.disable, name)
      end
      if spec then
        spec.setup, spec.teardown = setup, teardown
      end
      if type(opts.loader) == "string" then
        package.loaded[opts.loader] = cached
      end
      vim.notify = notify
      h.reset()
    end)

    it("validates, loads once, disables and re-enables", function()
      local slop = require("slop")
      local reg = require("slop.core.registry")
      local config = { [name] = vim.tbl_extend("force", opts.config or {}, { enabled = true }) }
      local custom = subject
      if type(opts.loader) == "string" then
        -- h.reset() clears slop.* only. An external file can still close over the old slop.config.
        cached = package.loaded[opts.loader]
        package.loaded[opts.loader] = nil
        custom = require(opts.loader)
      elseif opts.loader then
        custom = opts.loader()
      end
      if opts.loader or type(subject) == "table" then
        assert.equal("table", type(custom), "expected a module spec for " .. name)
        config.modules = { [name] = custom }
      end
      slop.setup(config)
      local valid, err = reg.spec(name)
      assert.truthy(valid, err)
      assert.same({}, slop.config.errors(name))
      assert.same({}, slop.config.unknown(name))

      -- Count real calls, including a teardown that the registry would catch and report on failure.
      spec, setup, teardown = valid, valid.setup, valid.teardown
      local starts, stops = 0, 0
      spec.setup = function(cfg)
        starts = starts + 1
        setup(cfg)
      end
      if teardown then
        spec.teardown = function()
          teardown()
          stops = stops + 1
        end
      end
      h.source_plugin()
      assert.is_false(reg.is_loaded(name))
      local api, reason = reg.load(name)
      assert.truthy(api, reason)
      assert.equal(api, slop[name])
      assert.equal(1, starts)

      local seen, data = 0, nil
      if opts.event then
        require("slop.core.events").on(name, opts.event.name, function(payload)
          seen, data = seen + 1, payload
        end)
      end
      if opts.keymap then
        local plug = require("slop.core.keymaps").plug(name, opts.keymap)
        assert.not_equal("", vim.fn.maparg(plug, "n"), plug)
        local lhs = require("slop.core.util").tbl_get(slop.config.get(name).keymaps, opts.keymap)
        if type(lhs) == "string" and lhs ~= "" then
          assert.equal(plug, vim.fn.maparg(lhs, "n"), lhs)
        end
        h.feed(plug)
      end
      if opts.exercise then
        opts.exercise(api)
      end
      if opts.event then
        assert.equal(1, seen, opts.event.name)
        if opts.event.data ~= nil then
          assert.same(opts.event.data, data)
        end
      end

      reg.disable(name)
      assert.equal("disabled", reg.status(name))
      local disabled, why = reg.load(name, { silent = true })
      assert.is_nil(disabled)
      assert.equal("disabled", why)
      assert.equal(teardown and 1 or 0, stops, table.concat(errors, "\n"))
      assert.equal(teardown == nil, reg.is_loaded(name))
      if teardown then
        local group = "slop." .. name
        for _, ac in ipairs(vim.api.nvim_get_autocmds({})) do
          if ac.group_name == group then
            error(("%s: %s autocmd remains after teardown"):format(group, ac.event))
          end
        end
      end
      local again, problem = reg.enable(name)
      assert.truthy(again, problem)
      assert.equal(again, slop[name])
      assert.equal(teardown and 2 or 1, starts)
      assert.same({}, errors)
    end)
  end)
end
