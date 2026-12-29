local fuzz = require("fuzz")
local parse = require("slop.modules.color.parse")

local function color(literal, base)
  local rgb
  parse.scan(literal, base, function(first, last, value)
    assert.equal(0, first, literal)
    assert.equal(#literal, last, literal)
    rgb = value
  end)
  assert.not_nil(rgb, literal)
  return rgb
end

-- Reference transforms in the opposite direction from the preview.
local function linear(byte)
  local v = byte / 255
  return v <= 0.04045 and v / 12.92 or ((v + 0.055) / 1.055) ^ 2.4
end

local function display_p3(r, g, b)
  local function encode(t)
    return t <= 0.0031308 and 12.92 * t or 1.055 * t ^ (1 / 2.4) - 0.055
  end
  local x = 0.8224619687143623 * r + 0.17753803128563775 * g
  local y = 0.03319419885096162 * r + 0.9668058011490384 * g
  local z = 0.017082630721120033 * r + 0.07239744066396347 * g + 0.9105199286149165 * b
  return encode(x), encode(y), encode(z)
end

-- Convert to XYZ relative to D50 using Bradford adaptation, then apply the CIE curve.
local function lab(r, g, b)
  local function f(t)
    return t > (6 / 29) ^ 3 and t ^ (1 / 3) or (t * 24389 / 27 + 16) / 116
  end
  local x = f(0.45221165824248066 * r + 0.3994122539429338 * g + 0.14837608781458553 * b)
  local y = f(0.22249317711056518 * r + 0.7168870130944824 * g + 0.06061980979495236 * b)
  local z = f(0.016875340921386844 * r + 0.11765941425612084 * g + 0.8654652448224923 * b)
  return 116 * y - 16, 500 * (x - y), 200 * (y - z)
end

describe("color space equivalences", function()
  it("wraps large, exactly representable angles like their small equivalents", function()
    fuzz.check(4721, 48, function(rand)
      local n = rand(-4096, 4096)
      local unit = rand(2) == 1 and "deg" or "grad"
      local turn = unit == "deg" and 360 or 400
      -- Multiplication by a power of two is exact. Reduce the factor first
      -- so the reference never divides a huge angle by the turn length.
      local reduced = n * (2 ^ 50 % turn) % turn
      local format = ({ "hsl(%s 80%% 60%%)", "hwb(%s 10%% 20%%)", "lch(60 40 %s)" })[rand(3)]
      local large = format:format(("%.17g"):format(n * 2 ^ 50) .. unit)
      local small = format:format(reduced .. unit)
      assert.equal(color(small, 0), color(large, 0), large .. " vs " .. small)
    end)
  end)

  it("round-trips sRGB through D50 Lab, LCH and Display P3 with half-opacity blending", function()
    fuzz.check(5827, 64, function(rand)
      local red, green, blue, under = rand(0, 255), rand(0, 255), rand(0, 255), rand(0, 255)
      if rand(4) == 1 then
        green, blue = red, red
      end
      local function mix(byte)
        return math.floor((byte + under + 1) / 2)
      end
      local expected = mix(red) * 65536 + mix(green) * 256 + mix(blue)
      red, green, blue = linear(red), linear(green), linear(blue)
      local l, a, b = lab(red, green, blue)
      local c, h = math.sqrt(a * a + b * b), math.deg(math.atan2(b, a))
      for _, literal in ipairs({
        ("lab(%.17g%% %.17g %.17g / 50%%)"):format(l, a, b),
        ("lch(%.17g %.17g %.17g / .5)"):format(l, c, h),
        ("color(display-p3 %.17g %.17g %.17g / 50%%)"):format(display_p3(red, green, blue)),
      }) do
        assert.equal(expected, color(literal, under * 0x010101), literal .. " over gray " .. under)
      end
    end)
  end)
end)
