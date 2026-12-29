local parse = require("slop.modules.color.parse")
local convert = require("slop.modules.color.convert")

local function colors(line, base)
  local found = {}
  parse.scan(line, base or 0, function(col, end_col, rgb)
    found[#found + 1] = { line:sub(col + 1, end_col), ("%06X"):format(rgb) }
  end)
  return found
end

local function check(map, base)
  for literal, rgb in pairs(map) do
    assert.same({ { literal, rgb } }, colors(literal, base), literal)
  end
end

describe("color literals", function()
  it("finds the complete literal at byte offsets, including several values after UTF-8", function()
    local src = [[日🎨 = "#123aFE", gradient(#AbC,#f0Ff,rgba(0, 4, 8, .25)), 0x11a2F3]]
    assert.same({
      { "#123aFE", "123AFE" },
      { "#AbC", "AABBCC" },
      { "#f0Ff", "FF00FF" },
      { "rgba(0, 4, 8, .25)", "000102" },
      { "0x11a2F3", "11A2F3" },
    }, colors(src))
  end)

  it("supports legacy and modern RGB, decimal channels, percentages, and either alpha spelling", function()
    check({
      ["rgb(18, 58, 254)"] = "123AFE",
      ["RgBa( 100% , 50%, 0% , 100% )"] = "FF8000",
      ["RGB(10% 12.5 0 / 1)"] = "1A0D00",
      ["rgb(1e2\t.5\t+0)"] = "640100",
      ["rgba(255 0 0/.5)"] = "800000",
    })
  end)

  it("composites short and long hex and functional alpha over the supplied background", function()
    check({
      ["#fff0"] = "204060",
      ["#fff8"] = "97A6B5",
      ["#ffffff88"] = "97A6B5",
      ["#ff000080"] = "902030",
      ["rgba(255,255,255,0)"] = "204060",
      ["rgb(0 128 32/50%)"] = "106040",
      ["hsl(0 0% 100% / 25%)"] = "587088",
    }, 0x204060)
    check({ ["rgb(0 0 0 / 90%)"] = "1A1A1A" }, 0xffffff)
  end)

  it("wraps hue angles and converts HSL, HSV, HSB and HWB", function()
    check({
      ["HSL(210deg, 100%, 50%)"] = "0080FF",
      ["hsla(-120, 100%, 50%, 0.5)"] = "000080",
      ["hsl(1.5turn 100% 50%)"] = "00FFFF",
      ["hsl(3.14159265rad 100% 50%)"] = "00FFFF",
      ["hsv(400grad 100% 80%)"] = "CC0000",
      ["hsba(120,50%,100%,1)"] = "80FF80",
      ["hwb(0 20% 20%)"] = "CC3333",
      ["hwb(180 80% 80%)"] = "808080",
    })
  end)

  it("converts CSS Color 4 channels with the appropriate white point and gamma", function()
    check({
      ["oklab(62.7955% 0.22486 0.12585)"] = "FF0000",
      ["oklch(0.627955 0.25768 29.2339deg)"] = "FF0000",
      ["lab(54.2905% 80.805 69.891)"] = "FF0000",
      ["lch(54.2905% 106.84 40.856)"] = "FF0000",
      ["lab(50% 0 0)"] = "777777",
      ["color(srgb .5 0 40%)"] = "800066",
      ["color(srgb-linear .5 .5 .5)"] = "BCBCBC",
      ["color(display-p3 0.5 0.4 0.3)"] = "846549",
    })
  end)

  it("leaves names and identifiers to language servers", function()
    assert.same({}, colors([[local green = { "rebeccapurple", 'red', "transparent" }]]))
    assert.same({}, colors(".red { --red-500: red; background: linear-gradient(blue, tan); }"))
  end)

  it("skips HTML character references and hyphenated CSS IDs without losing adjacent colors", function()
    assert.same({}, colors("&#169; &#8217; #add-button {} #fade-in {} #def-2 {} #add--primary {}"))
    assert.same({ { "#fff", "FFFFFF" }, { "#000", "000000" } }, colors("#fff-#000"))
  end)

  it("rejects incomplete literals, non-finite numbers, invalid units and longer tokens", function()
    for _, line in ipairs({
      "# #1 #FF #12345 #1234567 #123456789 #ff00ffgg #fff_123 #abcZ #define x#bad ##fff 0xDEADBEEF",
      "my_rgb(1,2,3) notrgba(1,2,3,.5) rgb(1,2,3)abc --rgb(1,2,3) rgb(1,2,3",
      "rgb(0 1) rgb(1,2 3) rgb(10 20 30 40) rgb(1, 2, 3 / .5) rgb(1,2,3,) rgba(1,2,3,.5,1)",
      "rgb(256 0 0) rgb(-1 0 0) rgb(0 0 0/101%) rgba(1, 2, 3, 5) rgb(20%% 0 1)",
      "rgb(inf 0 0) rgb(nan 0 0) rgb(1. 0 0) hsl(1e999 50% 50%) hsl(120deg 1px 5%)",
      "hsl(120px, 30%, 40%) hwb(10, 20%, 30%) color(bogus 1 1 1) lab(0 1e308 1e308)",
      "var(--red) rgb(var(--value) / 0.5) rgb(1,calc(1+2),3)",
    }) do
      assert.same({}, colors(line), line)
    end
    assert.same({ { "#def", "DDEEFF" } }, colors(("rgb("):rep(500) .. " #def"))
  end)

  it("uses the higher-contrast foreground across the spectrum, including near the crossover", function()
    for _, bg in ipairs({ 0xffffff, 0x00ff00, 0xffff00, 0xff0000, 0x767676 }) do
      assert.equal(0, convert.foreground(bg), ("%06X"):format(bg))
    end
    for _, bg in ipairs({ 0, 0x123afe, 0x0000ff, 0x757575 }) do
      assert.equal(0xffffff, convert.foreground(bg), ("%06X"):format(bg))
    end
  end)
end)
