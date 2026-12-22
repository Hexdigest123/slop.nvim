local h = require("helpers")
local api = vim.api

require("module_contract")("color", {
  keymap = "toggle",
  exercise = function(color)
    assert.is_false(color.is_enabled())
  end,
})

local function cell(row, col)
  return api.nvim__inspect_cell(1, row, col)[2]
end

local function check(row, col, bg, fg)
  local attrs = cell(row, col)
  assert.equal(bg, attrs.background, ("background at %d:%d"):format(row, col))
  if fg then
    assert.equal(fg, attrs.foreground, ("foreground at %d:%d"):format(row, col))
  end
end

local function configure(color, cloak)
  require("slop").setup({ color = color, ai = false, cloak = cloak or false, context = false, todo = false })
end

describe("color display", function()
  local normal
  before_each(function()
    h.reset()
    vim.cmd("silent! %bwipe!")
    vim.cmd("set nolist nonumber norelativenumber nocursorline signcolumn=no foldcolumn=0")
    vim.o.columns, vim.o.lines = 90, 24
    normal = api.nvim_get_hl(0, { name = "Normal" })
    -- The first inspection enables highlight metadata and rebuilds Neovim's attribute table.
    vim.cmd("redraw!")
    api.nvim__inspect_cell(1, 0, 0)
    h.source_plugin()
    configure()
  end)

  after_each(function()
    configure(false)
    api.nvim_set_hl(0, "Normal", normal)
    vim.cmd("silent! %bwipe!")
  end)

  it("draws every character of each literal on first open, leaving quotes, punctuation and text intact", function()
    local path = h.tmpdir("colors") .. "/tokens.lua"
    local text = [[return { "#FFFFFF", "#123AFE", "rgb(0, 0, 0)", "rgba(255,255,255,1)" }]]
    h.write(path, text .. "\n")
    assert.is_false(require("slop.core.registry").is_loaded("color"))
    vim.cmd.edit(path)
    vim.cmd("redraw!")
    assert.is_true(require("slop.core.registry").is_loaded("color"))
    for token, bg in pairs({
      ["#FFFFFF"] = 0xffffff,
      ["#123AFE"] = 0x123afe,
      ["rgb(0, 0, 0)"] = 0,
      ["rgba(255,255,255,1)"] = 0xffffff,
    }) do
      local first, last = text:find(token, 1, true)
      check(0, first - 2, nil)
      for col = first - 1, last - 1 do
        check(0, col, bg, bg == 0xffffff and 0 or 0xffffff)
      end
      check(0, last, nil)
    end
    assert.equal(text, api.nvim_get_current_line())
    assert.is_false(vim.bo.modified)
    assert.same({}, api.nvim_buf_get_extmarks(0, require("slop.core.util").ns("color"), 0, -1, {}))
    local white = api.nvim_get_hl(0, { name = "SlopColorFFFFFF" })
    assert.equal(16, white.ctermfg)
    assert.equal(231, white.ctermbg)
  end)

  it("updates in an unnamed buffer while typing and drops incomplete values on the same redraw", function()
    h.feed("i#123AFE<Esc>")
    vim.cmd("redraw")
    check(0, 0, 0x123afe, 0xffffff)
    h.feed("x")
    vim.cmd("redraw")
    check(0, 0, nil)
    h.feed("u")
    vim.cmd("redraw")
    check(0, 6, 0x123afe, 0xffffff)
    api.nvim_set_current_line("rgb(255 255 255 / 100%)")
    vim.cmd("redraw")
    check(0, 12, 0xffffff, 0)
  end)

  it("highlights standard input without waiting for an edit", function()
    local proc = vim.system({
      vim.v.progpath,
      "--headless",
      "--clean",
      "--cmd",
      "set rtp^=" .. h.root,
      "-c",
      [[lua vim.cmd("redraw!"); print(vim.api.nvim__inspect_cell(1, 0, 0)[2].background)]],
      "-c",
      "qa!",
      "-",
    }, { stdin = "#123AFE\n", text = true })
    local res = proc:wait(5000)
    assert.equal(0, res.code)
    assert.matches(tostring(0x123afe), res.stdout .. res.stderr)
  end)

  it("restores previously used groups after a highlight reset without a ColorScheme event", function()
    require("slop").color.enable()
    api.nvim_set_current_line("#FFFFFF #123AFE")
    vim.cmd("redraw!")
    for _, cmd in ipairs({ "highlight clear", "noautocmd colorscheme habamax" }) do
      vim.cmd(cmd)
      vim.cmd("redraw!")
      check(0, 0, 0xffffff, 0)
      check(0, 8, 0x123afe, 0xffffff)
    end
    vim.cmd("colorscheme default")
  end)

  it("chooses text after blending alpha, and refreshes both colors and contrast on theme changes", function()
    require("slop").color.enable()
    api.nvim_set_hl(0, "Normal", { bg = 0 })
    api.nvim_set_current_line("#FFFFFF rgba(255,255,255,0.2) #0000")
    vim.cmd("redraw!")
    check(0, 0, 0xffffff, 0)
    check(0, 8, 0x333333, 0xffffff)
    check(0, 30, 0, 0xffffff)
    api.nvim_set_hl(0, "SlopColorFFFFFF", {})
    api.nvim_set_hl(0, "Normal", { bg = 0xffffff })
    api.nvim_exec_autocmds("ColorScheme", {})
    vim.cmd("redraw")
    check(0, 0, 0xffffff, 0)
    check(0, 8, 0xffffff, 0)
    check(0, 30, 0xffffff, 0)
  end)

  it("honors filetypes, line limits and live configuration without rescanning hidden rows", function()
    local color = require("slop").color
    assert.is_true(color.is_enabled())
    vim.bo.filetype = "css"
    local lines = { "color: red; /* #abc */", "#123456" .. (" "):rep(5000) }
    for _ = 1, 2000 do
      lines[#lines + 1] = "#ABA121"
    end
    api.nvim_buf_set_lines(0, 0, -1, false, lines)
    vim.cmd("3,$fold")
    vim.cmd("redraw!")
    check(0, 7, nil) -- no language server
    check(0, 15, 0xaabbcc, 0)
    check(1, 0, nil)
    assert.same({}, api.nvim_get_hl(0, { name = "SlopColorABA121", create = false }))
    configure({ max_line_len = false })
    vim.cmd("redraw")
    check(0, 7, nil)
    check(0, 15, 0xaabbcc)
    check(1, 0, 0x123456)
    configure({ exclude = { "css" } })
    vim.cmd("redraw")
    check(0, 15, nil)
    vim.bo.filetype = "lua"
    vim.cmd("redraw!")
    check(0, 15, 0xaabbcc)
    vim.bo.buftype = "nofile"
    vim.cmd("redraw!")
    check(0, 15, nil)
  end)

  it("supports commands, opt-out, teardown and re-enabling with no default key", function()
    configure(false)
    api.nvim_set_current_line("#FFF")
    api.nvim_exec_autocmds("InsertEnter", {})
    vim.cmd("redraw!")
    check(0, 0, nil)
    assert.is_false(require("slop.core.registry").is_loaded("color"))
    vim.cmd("Slop modules enable color")
    vim.cmd("redraw")
    local color = require("slop").color
    assert.equal(0, vim.fn.hasmapto("<Plug>(slop-color-toggle)", "n"))
    check(0, 0, 0xffffff, 0)
    for _, action in ipairs({ "disable", "enable", "toggle", "toggle" }) do
      vim.cmd("Slop color " .. action)
      vim.cmd("redraw")
      check(0, 0, color.is_enabled() and 0xffffff or nil)
    end
    vim.cmd("Slop modules disable color")
    color.enable()
    vim.cmd("redraw")
    assert.is_false(color.is_enabled())
    check(0, 0, nil)
  end)

  for _, mode in ipairs({ "overlay", "conceal" }) do
    it("never reveals hidden colors through a Cloak " .. mode .. " mask, even when Color loads first", function()
      configure({}, { render = mode })
      require("slop").color.enable()
      local path = h.tmpdir("palette") .. "/.zshrc"
      h.write(path, 'export SOME_KEY_KEY="#5A28F3"\nexport THEME="#FFFFFF"\n')
      vim.cmd.edit(path)
      -- Neovim's own document color provider can independently set a background under the mask.
      api.nvim_set_hl(0, "TestDocumentColor", { bg = 0x5a28f3 })
      api.nvim_buf_set_extmark(0, api.nvim_create_namespace("test.color"), 0, 21, {
        end_col = 28,
        hl_group = "TestDocumentColor",
      })
      vim.cmd("redraw!")
      assert.equal("*", vim.fn.screenstring(1, 22))
      check(0, 21, nil)
      assert.same({}, api.nvim_get_hl(0, { name = "SlopColor5A28F3", create = false }))
      check(1, 14, 0xffffff, 0)
    end)
  end

  it("keeps cursor and selection backgrounds on a Cloak mask without a color underneath", function()
    configure({}, {})
    local path = h.tmpdir("mask") .. "/.env"
    h.write(path, "TOKEN=fictional\n")
    vim.cmd.edit(path)
    vim.wo.cursorline = true
    api.nvim_set_hl(0, "CursorLine", { bg = 0x112233 })
    api.nvim_set_hl(0, "Visual", { bg = 0x334455 })
    vim.cmd("redraw!")
    assert.equal("*", vim.fn.screenstring(1, 7))
    check(0, 6, 0x112233)
    vim.cmd("normal! V")
    vim.cmd("redraw!")
    check(0, 6, 0x334455)
    h.feed("<Esc>")
    vim.cmd("colorscheme default")
  end)

  it("reports invalid color options by path", function()
    local cfg = require("slop.config")
    local opts = vim.tbl_extend("force", cfg.defaults("color"), { exclude = { false }, max_line_len = 0 })
    local errs = table.concat(cfg.validate("color", opts), "\n")
    for _, field in ipairs({ "exclude", "max_line_len" }) do
      assert.matches("color%." .. field .. ":", errs)
    end
  end)
end)
