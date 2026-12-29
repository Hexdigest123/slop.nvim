--- Color spaces use floating-point channels. Round once, after compositing over the editor background.
local M = {}

local function clamp(v)
  return math.max(0, math.min(1, v))
end

local function linear(v)
  return v <= 0.04045 and v / 12.92 or ((v + 0.055) / 1.055) ^ 2.4
end

local function srgb(v)
  return v <= 0.0031308 and 12.92 * v or 1.055 * v ^ (1 / 2.4) - 0.055
end

function M.channels(rgb)
  return math.floor(rgb / 65536), math.floor(rgb / 256) % 256, rgb % 256
end

--- Pick the greater WCAG contrast ratio: (L + .05) / .05 for black, 1.05 / (L + .05) for white.
function M.foreground(rgb)
  local r, g, b = M.channels(rgb)
  local l = 0.2126 * linear(r / 255) + 0.7152 * linear(g / 255) + 0.0722 * linear(b / 255)
  return (l + 0.05) ^ 2 >= 0.0525 and 0 or 0xffffff
end

--- Encode normalized sRGB channels as an opaque 24-bit Neovim color.
function M.over(base, alpha, r, g, b)
  local br, bg, bb = M.channels(base)
  local function byte(v, under)
    -- Allow for floating-point error at half steps, e.g. 255 * (1 - 0.9) just below 25.5.
    -- The sRGB transfer curve amplifies matrix roundoff near black by 12.92.
    return math.floor(clamp(v) * 255 * alpha + under * (1 - alpha) + 0.5 + 1e-11)
  end
  return byte(r, br) * 65536 + byte(g, bg) * 256 + byte(b, bb)
end

--- Hue in turns. Start with the fully saturated hue, then scale and offset it.
function M.hue(space, h, x, y)
  local chroma, offset
  if space == "hwb" then
    if x + y >= 1 then
      local gray = x / (x + y)
      return gray, gray, gray
    end
    chroma, offset = 1 - x - y, x
  elseif space == "hsl" then
    chroma = (1 - math.abs(2 * y - 1)) * x
    offset = y - chroma / 2
  else -- hsv / hsb
    chroma, offset = x * y, y * (1 - x)
  end
  local function channel(shift)
    return offset + chroma * clamp(math.abs((h * 6 + shift) % 6 - 3) - 1)
  end
  return channel(0), channel(4), channel(2)
end

--- CSS Color 4 conversions to sRGB. Out-of-gamut channels are clipped by over().
function M.rgb(space, r, g, b)
  if space == "srgb" then
    return r, g, b
  elseif space == "display-p3" then
    r, g, b = linear(r), linear(g), linear(b)
    r, g, b =
      1.2249401762805598 * r - 0.22494017628055996 * g,
      -0.04205695470968816 * r + 1.042056954709688 * g,
      -0.019637554590334432 * r - 0.07863604555063189 * g + 1.0982736001409663 * b
  end
  return srgb(r), srgb(g), srgb(b)
end

function M.lab(ok, l, a, b)
  if ok then
    -- Inverse OKLab transform through LMS to linear sRGB.
    local ll = (l + 0.3963377774 * a + 0.2158037573 * b) ^ 3
    local mm = (l - 0.1055613458 * a - 0.0638541728 * b) ^ 3
    local ss = (l - 0.0894841775 * a - 1.2914855480 * b) ^ 3
    return M.rgb(
      "srgb-linear",
      4.0767416621 * ll - 3.3077115913 * mm + 0.2309699292 * ss,
      -1.2684380046 * ll + 2.6097574011 * mm - 0.3413193965 * ss,
      -0.0041960863 * ll - 0.7034186147 * mm + 1.7076147010 * ss
    )
  end
  -- CIE Lab -> XYZ (D50), then Bradford adaptation to D65 and conversion to linear sRGB.
  local function inverse(t)
    return t > 6 / 29 and t ^ 3 or (116 * t - 16) * 27 / 24389
  end
  local f = (l * 100 + 16) / 116
  local x, y, z = inverse(f + a / 500), inverse(f), inverse(f - b / 200)
  -- Fold the D50 white point (x = .3457, y = .3585) into the matrix.
  -- Each row sums to one so grays stay neutral when rounding at half steps.
  return M.rgb(
    "srgb-linear",
    3.022233652294479 * x - 1.617385998018042 * y - 0.404847654276437 * z,
    -0.9438482461515547 * x + 1.9162543773959884 * y + 0.027593868755566357 * z,
    0.06938627393942091 * x - 0.22897675981518203 * y + 1.159590485875761 * z
  )
end

return M
