local fuzz = require("fuzz")
local convert = require("slop.modules.color.convert")
local parse = require("slop.modules.color.parse")
local api = vim.api

local function scan(line, base)
  local found = {}
  parse.scan(line, base, function(first, last, rgb)
    found[#found + 1] = { first, last, rgb }
  end)
  return found
end

-- Interpolate in integer units so values exactly halfway between two shades round up.
local function mix(from, to, n, d)
  local rgb = 0
  for _, place in ipairs({ 65536, 256, 1 }) do
    local a, b = math.floor(from / place) % 256, math.floor(to / place) % 256
    rgb = rgb * 256 + math.floor((a * (d - n) + b * n + d / 2) / d)
  end
  return rgb
end

describe("color properties", function()
  it("blends hex and percentage alpha at exact byte ranges among invalid tokens", function()
    fuzz.check(1739, 128, function(rand)
      local base, rgb = rand(0, 0xffffff), rand(0, 0xffffff)
      local r, g, b = convert.channels(rgb)
      local a, p = rand(0, 255), rand(0, 100)
      local hex = ("#%06x%02X"):format(rgb, a)
      local format = rand(2) == 1 and "RgB(%d\t%d %d/%d%%)" or "rgba(%d, %d, %d, %d%%)"
      local css = format:format(r, g, b, p)
      local prefix = ("🎨é"):rep(rand(0, 4)) .. "["
      local before = prefix .. hex .. ", " .. hex .. "Z; 色: "
      local line = before .. css .. "; my_" .. css .. "]"
      assert.same({
        { #prefix, #prefix + #hex, mix(base, rgb, a, 255) },
        { #before, #before + #css, mix(base, rgb, p, 100) },
      }, scan(line, base), line)
    end)
  end)

  it("matches the six linear segments of the hue wheel across units and complete turns", function()
    local wheel = { 0xff0000, 0xffff00, 0x00ff00, 0x00ffff, 0x0000ff, 0xff00ff, 0xff0000 }
    fuzz.check(2579, 90, function(rand)
      local h = rand(0, 359)
      local index = math.floor(h / 60) + 1
      local rgb = mix(wheel[index], wheel[index + 1], h % 60, 60)
      for _, token in ipairs({
        ("hsl(%ddeg 100%% 50%%)"):format(h + 360 * rand(-1000, 1000)),
        ("HSBA(%.17gturn,100%%,100%%,1)"):format(h / 360),
        ("hsv(%.17grad 100%% 100%%)"):format(math.rad(h)),
        ("hwb(%.17ggrad 0%% 0%%)"):format(h * 10 / 9),
      }) do
        assert.same({ { 0, #token, rgb } }, scan(token, 0), token)
      end
    end)
  end)

  it("tracks LSP tokens across row and byte shifts until either edge is extended", function()
    local lsp = require("slop.modules.color.lsp")
    local buf = api.nvim_create_buf(false, true)
    require("vim.lsp.document_color")
    -- Initialize the cache without attaching Neovim's automatic request callbacks.
    local capability = require("vim.lsp._capability")
    local provider = capability.new(capability.all.document_color, buf)
    local state = { namespace = api.nvim_create_namespace("") }
    provider.client_state[1] = state
    local function ranges(row)
      local found = {}
      local line = api.nvim_buf_get_lines(buf, row, row + 1, false)[1]
      lsp.each(lsp.current(buf), buf, row, line, function(first, last, color)
        found[#found + 1] = { first, last, color }
        return true
      end)
      return found
    end

    fuzz.check(3659, 32, function(rand, i)
      local encoding = ({ "utf-8", "utf-16", "utf-32" })[rand(3)]
      local prefix = ("🎨é"):rep(rand(0, 4)) .. " "
      local token = ({ "red", "#aB0", "accent-500", "暖色" })[rand(4)]
      local color = { red = 1, green = 0, blue = 0, alpha = rand(0, 100) / 100 }
      api.nvim_buf_set_lines(buf, 0, -1, false, { prefix .. token .. ";" })
      local function pos(text)
        return { line = 0, character = vim.str_utfindex(text, encoding) }
      end
      local range = vim.range.lsp(buf, { start = pos(prefix), ["end"] = pos(prefix .. token) }, encoding)
      state.hl_info = { { range = range, lsp_info = { color = color } } }
      state.processed_version, vim.lsp.util.buf_versions[buf] = i, i
      assert.same({ { #prefix, #prefix + #token, color } }, ranges(0))

      local indent = ("λ"):rep(rand(1, 5))
      api.nvim_buf_set_text(buf, 0, 0, 0, 0, { "header", indent })
      vim.lsp.util.buf_versions[buf] = i + 1
      local first = #indent + #prefix
      assert.same({}, ranges(0))
      assert.same({ { first, first + #token, color } }, ranges(1))
      local edge = rand(2) == 1 and first or first + #token
      api.nvim_buf_set_text(buf, 1, edge, 1, edge, { "a" })
      assert.same({}, ranges(1))
    end)
    provider:destroy()
    vim.lsp.util.buf_versions[buf] = nil
    api.nvim_buf_delete(buf, { force = true })
    lsp.prune()
  end)
end)
