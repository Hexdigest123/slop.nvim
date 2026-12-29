-- Bounded property tests, run by ./scripts/test like any other spec.
-- To explore another sequence or replay a failure:
--   SLOP_FUZZ_SEED=123 SLOP_FUZZ_SCALE=10 ./scripts/test spec/modules/color
local M = {}

local function setting(name, default, max)
  local value = tonumber(os.getenv(name) or tostring(default))
  assert(value and value % 1 == 0 and value >= 1 and value <= max, name .. " must be an integer in 1.." .. max)
  return value
end

--- Run cases with a private, reproducible random stream. rand(n) returns 1..n,
--- rand(lo, hi) returns lo..hi, both inclusive. No changes to math.random's state.
---@param seed integer
---@param count integer
---@param case fun(rand: fun(lo: integer, hi?: integer): integer, i: integer)
function M.check(seed, count, case)
  seed = setting("SLOP_FUZZ_SEED", seed, 2147483646)
  local scale = setting("SLOP_FUZZ_SCALE", 1, 1000)
  local state = seed
  local function rand(lo, hi)
    if not hi then
      lo, hi = 1, lo
    end
    assert(lo <= hi, "empty random interval")
    -- Park-Miller: the product stays exactly representable in LuaJIT numbers.
    state = state * 48271 % 2147483647
    return lo + (state - 1) % (hi - lo + 1)
  end
  for i = 1, count * scale do
    local ok, err = xpcall(case, debug.traceback, rand, i)
    if not ok then
      error(("SLOP_FUZZ_SEED=%d SLOP_FUZZ_SCALE=%d case %d\n%s"):format(seed, scale, i, err), 0)
    end
  end
end

return M
