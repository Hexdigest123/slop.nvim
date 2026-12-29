--- Single-line color literals. All offsets are zero-based bytes with an exclusive end, like extmarks.
local convert = require("slop.modules.color.convert")
local M = {}

local function hex(s, base)
  if (#s ~= 3 and #s ~= 4 and #s ~= 6 and #s ~= 8) or s:find("%X") then
    return
  end
  if #s <= 4 then
    s = s:gsub(".", "%0%0")
  end
  local rgb = tonumber(s:sub(1, 6), 16)
  if #s == 6 then
    return rgb
  end
  local r, g, b = convert.channels(rgb)
  return convert.over(base, tonumber(s:sub(7), 16) / 255, r / 255, g / 255, b / 255)
end

-- Validate the whole token before tonumber (which accepts hex, infinity and NaN in LuaJIT).
local function number(s)
  if s:find("[^%d.eE+%-]") or s:sub(-1) == "." or s:find("%.[eE]") then
    return
  end
  local v = tonumber(s)
  if v and math.abs(v) < math.huge then
    return v
  end
end

local function unit(s, scale)
  if s:sub(-1) == "%" then
    s, scale = s:sub(1, -2), 100
  end
  local v = number(s)
  if v and v >= 0 and v <= scale then
    return v / scale
  end
end

local turns = { [""] = 360, deg = 360, grad = 400, rad = 2 * math.pi, turn = 1 }
local function hue(s)
  local value, suffix = s:match("^([%d.eE+%-]+)(%a*)$")
  local v = value and number(value)
  local turn = turns[suffix]
  if v and turn then
    -- LuaJIT's % loses the remainder when the quotient is very large.
    return math.fmod(v, turn) / turn
  end
end

local function axis(s, scale)
  if s:sub(-1) == "%" then
    local v = number(s:sub(1, -2))
    return v and v / 100 * scale
  end
  return number(s)
end

local function lab(space, x, y, z)
  local ok = space:sub(1, 2) == "ok"
  local l = unit(x, ok and 1 or 100)
  local a, b
  if space:sub(-2) == "ch" then
    local c, h = axis(y, ok and 0.4 or 150), hue(z)
    if not c or c < 0 or not h then
      return
    end
    a, b = c * math.cos(2 * math.pi * h), c * math.sin(2 * math.pi * h)
  else
    a, b = axis(y, ok and 0.4 or 125), axis(z, ok and 0.4 or 125)
  end
  if l and a and b and math.abs(a) < 1e6 and math.abs(b) < 1e6 then
    return convert.lab(ok, l, a, b)
  end
end

local spaces = {
  rgb = "rgb",
  rgba = "rgb",
  hsl = "hsl",
  hsla = "hsl",
  hwb = "hwb",
  hsv = "hsv",
  hsva = "hsv",
  hsb = "hsv",
  hsba = "hsv",
  lab = "lab",
  lch = "lch",
  oklab = "oklab",
  oklch = "oklch",
  color = "color",
}

local function functional(space, body, base)
  local comma = body:find(",", 1, true)
  if space == "color" then
    space, body = body:match("^%s*([%a%d%-]+)%s+(.+)$")
    if space ~= "srgb" and space ~= "srgb-linear" and space ~= "display-p3" then
      return
    end
  end
  local x, y, z, tail
  if comma then
    if space ~= "rgb" and space ~= "hsl" and space ~= "hsv" then
      return
    end
    x, y, z, tail = body:match("^%s*([^%s,]+)%s*,%s*([^%s,]+)%s*,%s*([^%s,]+)%s*(.*)$")
  else
    x, y, z, tail = body:match("^%s*(%S+)%s+(%S+)%s+([^%s/]+)%s*(.*)$")
  end
  if not x then
    return
  end
  local alpha = 1
  if tail ~= "" then
    local token = tail:match(comma and "^,%s*(%S+)%s*$" or "^/%s*(%S+)%s*$")
    alpha = token and unit(token, 1)
    if not alpha then
      return
    end
  end
  local r, g, b
  if space == "hsl" or space == "hsv" or space == "hwb" then
    local h, s, v = hue(x), unit(y, 100), unit(z, 100)
    if h and s and v then
      r, g, b = convert.hue(space, h, s, v)
    end
  elseif space:sub(1, 1) == "l" or space:sub(1, 2) == "ok" then
    r, g, b = lab(space, x, y, z)
  else
    local scale = space == "rgb" and 255 or 1
    r, g, b = unit(x, scale), unit(y, scale), unit(z, scale)
    if r and g and b and space ~= "rgb" then
      r, g, b = convert.rgb(space, r, g, b)
    end
  end
  if r and g and b then
    return convert.over(base, alpha, r, g, b)
  end
end

---@param line string
---@param base integer Background for alpha composition.
---@param emit fun(col: integer, end_col: integer, rgb: integer)
function M.scan(line, base, emit)
  if not line:find("[#(]") and not line:find("0[xX]") then
    return
  end
  -- Consume whole words so a longer identifier or an unfinished hex value never gets a partial highlight.
  for start, token, after in line:gmatch("()([#%w_]+)()") do
    local rgb
    if token:sub(1, 1) == "#" then
      -- Exclude numeric character references (&#169;) and CSS IDs such as #add-button.
      if line:sub(start - 1, start - 1) ~= "&" and not line:find("^%-+[%w_]", after) then
        rgb = hex(token:sub(2), base)
      end
    elseif token:match("^0[xX]%x%x%x%x%x%x$") then
      rgb = tonumber(token:sub(3), 16)
    elseif line:sub(after, after) == "(" then
      local space = spaces[token:lower()]
      if space and line:sub(start - 1, start - 1) ~= "-" then
        local body, stop = line:match("^([^()]*)%)()", after + 1)
        if body and not line:sub(stop, stop):find("[%w_]") then
          rgb, after = functional(space, body:lower(), base), stop
        end
      end
    end
    if rgb then
      emit(start - 1, after - 1, rgb)
    end
  end
end

return M
