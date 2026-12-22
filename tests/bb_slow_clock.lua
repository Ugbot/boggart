-- bb_slow_clock.lua -- tests/bb.lua again, under a wall clock that moves a
-- second on every read. A loaded machine can cross a second boundary between
-- any two steps of bb.lua; its exact lease and TTL checks must not depend on
-- that not happening (it failed under ctest -j8 that way).
local bb, claims = require("bb"), require("claims")
local real, ticks = os.time, 0
local function slow() ticks = ticks + 1; return real() + ticks end
bb.now, claims.now = slow, slow
dofile("tests/bb.lua")
