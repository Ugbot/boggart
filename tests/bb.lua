-- bb.lua -- the shared blackboard (lua/bb.lua over src/lbb.c): versioned facts
-- with compare-and-set, claims that are TTL leases, and work items handed out
-- once with dependencies. Cross-process behaviour is tests/bb_xproc.lua.
local bb = require("bb")
local claims = require("claims")

-- the test home's store persists between runs; start from an empty board
if bog.db then
  bb.get("init")
  for _, t in ipairs({ "bb_facts", "bb_work", "bb_work_deps", "file_claims" }) do
    bog.db:exec("DELETE FROM " .. t)
  end
end

local passed, failed = 0, 0
local function ok(cond, name)
  if cond then passed = passed + 1
  else failed = failed + 1; io.write("FAIL: ", name, "\n") end
end

local real_now, real_cnow = bb.now, claims.now
local function at(dt)
  bb.now = function() return real_now() + dt end
  claims.now = function() return real_cnow() + dt end
end
local function back() bb.now, claims.now = real_now, real_cnow end

-- ---- facts: versions and compare-and-set ------------------------------------
local v = bb.put("build.green", true)
ok(v == 1, "first put is version 1: " .. tostring(v))
local val, ver = bb.get("build.green")
ok(val == true and ver == 1, "get returns the value and its version")
ok(bb.put("build.green", false) == 2, "an unconditional put bumps the version")

local got, cur = bb.put("build.green", true, { expect = 1 })
ok(got == nil and cur == 2, "a stale-version write is refused and told the current version")
ok(bb.get("build.green") == false, "...and the refused write changed nothing")
ok(bb.put("build.green", true, { expect = 2 }) == 3, "a write at the current version succeeds")

ok(bb.put("fresh", { lines = 439 }, { expect = 0 }) == 1, "expect 0 creates a missing key")
got, cur = bb.put("fresh", "again", { expect = 0 })
ok(got == nil and cur == 1, "expect 0 refuses when the key exists")
ok(bb.get("fresh").lines == 439, "table values round-trip")

-- a delete keeps moving the version, so a CAS against the old value fails
ok(bb.del("fresh") == 2, "delete is a new version")
val, ver = bb.get("fresh")
ok(val == nil and ver == 2, "a deleted key reads nil at its tombstone version")
ok(bb.put("fresh", "x", { expect = 1 }) == nil, "a CAS from before the delete is refused")
ok(bb.put("fresh", "x", { expect = 2 }) == 3, "a CAS at the tombstone version recreates it")

local n = 0
for _ = 1, 10 do bb.update("counter", function(old) return (old or 0) + 1 end) end
n = bb.get("counter")
ok(n == 10, "update is read-modify-write under CAS: " .. tostring(n))

-- listing and watching
bb.put("inv/4021", "seen"); bb.put("inv/4022", "seen"); bb.put("inv%x", "odd")
local keys = {}
for _, r in ipairs(bb.facts("inv/")) do keys[#keys + 1] = r.key end
ok(table.concat(keys, ",") == "inv/4021,inv/4022", "facts(prefix) lists only that prefix: " .. table.concat(keys, ","))
local _, cursor = bb.changes(0)
bb.put("inv/4021", "paid")
bb.del("inv/4022")
local ch, cursor2 = bb.changes(cursor, "inv/")
ok(#ch == 2 and ch[1].key == "inv/4021" and ch[1].value == "paid" and ch[2].deleted,
  "changes(since) reports writes and deletes in order")
ok(cursor2 > cursor and #bb.changes(cursor2) == 0, "the returned cursor moves past them")

-- ---- claims: leases with a TTL ----------------------------------------------
local c1 = bb.claim("src/api.lua", "write", 60, "add retry", "w3")
ok(c1 and c1.holder == "w3", "w3 claims src/api.lua with a 60 s lease")
local c2, held = bb.claim("src/api.lua", "write", 60, nil, "w4")
ok(c2 == nil and held:find("w3", 1, true) and held:find("add retry", 1, true),
  "w4 is refused and told who holds it and why: " .. tostring(held))
local view = bb.claims()
local seen
for _, r in ipairs(view) do
  if r.path == "src/api.lua" then seen = r.holders[1] end
end
ok(seen and seen.holder == "w3" and seen.intent == "add retry", "bb.claims shows holder and intent")
ok(bb.claim("src/readme.md", "read", 30, nil, "w4") and bb.claim("src/readme.md", "read", 30, nil, "w5"),
  "read claims coexist")
at(30)
ok(bb.claim("src/api.lua", "write", 60, nil, "w4") == nil, "half way through the lease w3 still holds it")
at(61)
c2 = bb.claim("src/api.lua", "write", 60, nil, "w4")
ok(c2 ~= nil, "past its TTL the claim has expired and w4 takes it")
back()
bb.release(c2)
ok(bb.claim("src/api.lua", "write", 60, nil, "w5") ~= nil, "after release it is free")
bb.release("src/api.lua", "w5")
bb.release("src/readme.md", "w4"); bb.release("src/readme.md", "w5")

-- ---- work items: dependencies, exactly-once, leases -------------------------
ok(bb.add_work("design", { step = 1 }, { queue = "plan" }) == "design", "add work item")
ok(bb.add_work("build", { step = 2 }, { queue = "plan", deps = { "design" } }), "add dependent item")
ok(bb.add_work("test", { step = 3 }, { queue = "plan", deps = { "build" } }), "add second-level item")
local dup, why = bb.add_work("design", {}, { queue = "plan" })
ok(dup == nil and why == "exists", "an id is added once")

local a = bb.take_work({ queue = "plan", agent = "A", ttl = 60 })
ok(a and a.id == "design" and a.payload.step == 1, "the only ready item is design")
ok(bb.take_work({ queue = "plan", agent = "B" }) == nil, "nothing else is ready while design is open")
ok(bb.done(a, "spec written"), "A finishes design")
ok(bb.done(a, "again") == nil, "finishing twice is refused")
local b = bb.take_work({ queue = "plan", agent = "B", ttl = 60 })
ok(b and b.id == "build", "build became ready once design was done")

-- B dies holding build: its lease runs out, C takes over, B's late result is refused
at(61)
local c = bb.take_work({ queue = "plan", agent = "C", ttl = 60 })
ok(c and c.id == "build" and c.attempts == 2, "an expired lease lets C take build over")
ok(bb.done(b, "late") == nil, "the dead taker's late result is refused")
ok(bb.renew(c, 120) ~= nil, "the live owner renews its lease")
ok(bb.fail(c, "flaky", { retry = true }), "C gives it back for a retry")
c = bb.take_work({ queue = "plan", agent = "C", ttl = 60 })
ok(c and c.id == "build" and c.attempts == 3, "the retried item is taken again")
ok(bb.done(c, { ok = true }), "C finishes build")
back()
local t = bb.take_work({ queue = "plan", agent = "D" })
ok(t and t.id == "test", "test is ready after build")
ok(bb.fail(t, "broken"), "D fails test")
local w = bb.work_get("test")
ok(w.status == "failed" and w.result == "broken" and w.deps[1] == "build", "work_get shows status, result, deps")
ok(bb.work_get("build").result.ok == true, "results round-trip")

-- priority and queues
bb.add_work("lo", nil, { queue = "q2", priority = 1 })
bb.add_work("hi", nil, { queue = "q2", priority = 9 })
ok(bb.take_work({ queue = "q2" }).id == "hi", "higher priority first")
ok(bb.take_work({ queue = "plan" }) == nil, "queues are separate")
local statuses = {}
for _, r in ipairs(bb.work("q2")) do statuses[r.id] = r.status end
ok(statuses.hi == "claimed" and statuses.lo == "open", "work(queue) is the coordination view")

io.write(string.format("bb: %d passed, %d failed\n", passed, failed))
if failed > 0 then os.exit(1) end
