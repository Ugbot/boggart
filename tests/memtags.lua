-- memtags.lua -- per-subsystem memory tags (src/lmem.c, lua/memtag.lua,
-- BSWARM-86 / perf plan T3-1). ctest runs this with BOGGART_MEMTAGS=1; it then
-- re-runs itself without it to check that tagging off costs nothing visible.
local passed, failed = 0, 0
local function ok(c, n) if c then passed = passed + 1 else failed = failed + 1; io.write("FAIL: ", n, "\n") end end
local memtag = require("memtag")
require("looplag").start() -- /perf's report needs the loop metrics running

local function sum(tags) local s = 0; for _, t in pairs(tags) do s = s + t.live end; return s end

if os.getenv("MEMTAGS_CHILD") then
  -- tagging off: the calls are no-ops and /perf says how to turn it on
  ok(sys.memtag("x") == nil, "memtag is a no-op without BOGGART_MEMTAGS")
  ok(sys.memtags() == nil, "memtags is nil without BOGGART_MEMTAGS")
  ok(memtag.with("x", function(a) return a + 1 end, 1) == 2, "with() still runs the function")
  ok(require("looplag").report():find("BOGGART_MEMTAGS=1", 1, true) ~= nil, "/perf names the switch")
  io.write(string.format("memtags child: %d passed, %d failed\n", passed, failed))
  os.exit(failed == 0 and 0 or 1)
end

ok(type(sys.memtags) == "function", "sys.memtags exists")
local tags, total = sys.memtags()
ok(tags ~= nil, "tagging is on under BOGGART_MEMTAGS=1")
ok(tags and tags.untagged and tags.untagged.live > 0, "start-up allocations are untagged")
ok(tags and sum(tags) == total, "tag totals equal the allocator total at start-up")
local live = sys.membytes()
ok(total > 0 and math.abs(live - total) < 65536, "memtags total agrees with membytes")

-- allocations made under a tag are charged to it, and freeing them gives it back
collectgarbage(); collectgarbage()
local hold
memtag.with("probe", function()
  hold = {}
  for i = 1, 2000 do hold[i] = string.rep("p", 200) .. i end
end)
tags, total = sys.memtags()
ok(tags.probe and tags.probe.live >= 2000 * 200, "probe owns what it allocated: " .. tostring(tags.probe and tags.probe.live))
ok(sum(tags) == total, "totals still match after tagged work")
local probe_peak = tags.probe.peak
hold = nil
collectgarbage(); collectgarbage()
tags, total = sys.memtags()
ok(tags.probe.live < 2000 * 200 / 10, "freeing returns the bytes to probe's tag: " .. tags.probe.live)
ok(tags.probe.peak == probe_peak, "the peak is kept")
ok(sum(tags) == total, "totals match after the free")

-- the tag is restored when the function raises
local before = sys.memtag("probe-restore"); sys.memtag(before)
local okp = pcall(memtag.with, "boom", function() error("x") end)
ok(not okp, "with() re-raises")
local now = sys.memtag(before)
ok(now == before, "the previous tag is restored after an error: " .. tostring(now))

-- a scheduled agent's allocations are charged to "agents"
local sched = require("sched")
local agent_hold
sched.add("memtag-agent", coroutine.create(function()
  agent_hold = {}
  for i = 1, 1000 do agent_hold[i] = string.rep("a", 300) .. i end
end))
sched.run({ should_stop = function() return not sched.alive("memtag-agent") end })
tags, total = sys.memtags()
ok(tags.agents and tags.agents.live >= 1000 * 300, "agent work is charged to agents")
ok(sum(tags) == total, "totals match after agent work")

-- many names never fail: overflow shares "other"
for i = 1, 40 do memtag.with("t" .. i, function() return {} end) end
tags, total = sys.memtags()
ok(tags.other ~= nil, "names past the table share 'other'")
ok(sum(tags) == total, "totals match with the table full")
ok(not pcall(sys.memtag, string.rep("n", 40)), "an over-long name is refused")

-- /perf shows the per-subsystem lines
local report = require("looplag").report()
ok(report:find("memory by subsystem", 1, true) and report:find("agents", 1, true), "/perf lists tags:\n" .. report)

-- SQLite's native bytes are counted beside the Lua tags: they grow with a
-- database's cache and show in /perf as "sqlite ... native"
do
  local db = require("db")
  local used0 = db.memory()
  local c = assert(db.open(":memory:"))
  assert(c:exec("CREATE TABLE t(v TEXT)"))
  assert(c:exec("BEGIN"))
  for i = 1, 2000 do c:run("INSERT INTO t(v) VALUES (?)", { string.rep("s", 200) .. i }) end
  assert(c:exec("COMMIT"))
  local used, peak = db.memory()
  ok(used > used0 + 2000 * 200, string.format("db.memory() grows with a database (%d -> %d)", used0, used))
  ok(peak >= used, "and reports a peak at or above it")
  local rep = require("looplag").report()
  ok(rep:find("sqlite", 1, true) and rep:find("native", 1, true), "/perf lists SQLite's bytes:\n" .. rep)
  c:close()
  ok(db.memory() < used, "closing the database gives them back")
end

-- and with the switch off, nothing is tagged
local bin = assert(os.getenv("BOGGART_TEST_BIN"), "BOGGART_TEST_BIN")
local script = debug.getinfo(1, "S").source:sub(2)
local cmd = string.format("env -u BOGGART_MEMTAGS MEMTAGS_CHILD=1 %q --eval %q", bin, script)
local child = os.execute(cmd)
ok(child == true or child == 0, "the untagged child run passes")

io.write(string.format("memtags: %d passed, %d failed\n", passed, failed))
if failed > 0 then os.exit(1) end
