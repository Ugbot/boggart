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

-- queue housekeeping: prefix takes, give back, cancel, forget
bb.add_work("p1", nil, { queue = "work/a" })
bb.add_work("p2", nil, { queue = "work/b" })
bb.add_work("p3", nil, { queue = "other" })
local p = bb.take_work({ prefix = "work/", agent = "E" })
ok(p and p.id == "p1", "a prefix take draws from any queue under the prefix")
ok(bb.give_back(p) and bb.work_get("p1").status == "open", "give_back reopens the item at once")
ok(bb.take_work({ prefix = "work/", agent = "E" }).id == "p1", "and it can be taken again")
ok(bb.take_work({ prefix = "work/", agent = "E" }).id == "p2", "the prefix spans queues")
ok(bb.take_work({ prefix = "work/", agent = "E" }) == nil, "but not queues outside it")
ok(#bb.work(nil, "work/") == 2, "work(nil, prefix) lists under the prefix")
bb.add_work("c1", nil, { queue = "cq" }); bb.add_work("c2", nil, { queue = "cq" })
local held_c = bb.take_work({ queue = "cq", agent = "F" })
ok(bb.cancel("cq") == 1 and bb.work_get("c2").status == "cancelled", "cancel stops the open items")
ok(bb.take_work({ queue = "cq" }) == nil, "a cancelled item is not handed out")
ok(bb.forget("cq") == 1 and bb.work_get("c2") == nil, "forget drops what nobody holds")
ok(bb.work_get(held_c.id) ~= nil, "...and keeps the held item for its holder")
ok(bb.forget("cq", true) == 1 and #bb.work("cq") == 0, "forget(all) drops held items too")

-- ---- watch: pushed changes --------------------------------------------------
local got_rows = {}
local wt = bb.watch("cfg/", function(rows)
  for _, r in ipairs(rows) do got_rows[#got_rows + 1] = r end
end)
bb.put("cfg/model", "opus")
ok(#got_rows == 1 and got_rows[1].key == "cfg/model" and got_rows[1].value == "opus",
  "an in-process put reaches the watcher before put returns")
bb.put("other/key", 1)
ok(#got_rows == 1, "writes outside the prefix are not delivered")
bb.del("cfg/model")
ok(#got_rows == 2 and got_rows[2].deleted, "a delete is delivered as deleted")
-- a write that bypasses bb.put (another process does exactly this) is picked
-- up by the next poll, not lost
bog.repo:bb_put("cfg/remote", '"x"', nil, "elsewhere", bb.now())
ok(#got_rows == 2, "a write from elsewhere is not pushed in-process")
bb.poll_watches()
ok(#got_rows == 3 and got_rows[3].key == "cfg/remote" and got_rows[3].writer == "elsewhere",
  "the watch poll delivers another writer's change")
-- a watcher that writes under its own prefix does not recurse forever
local echoes = 0
local we = bb.watch("echo/", function(rows)
  for _, r in ipairs(rows) do
    echoes = echoes + 1
    if r.value == "ping" then bb.put("echo/b", "pong") end
  end
end)
bb.put("echo/a", "ping")
ok(echoes == 2, "a watcher's own write is delivered once, after its callback: " .. echoes)
local boom = bb.watch("cfg/", function() error("bad watcher") end)
bb.put("cfg/x", 1)
ok(boom.errors == 1 and #got_rows == 4, "a failing watcher does not stop the others")
wt:stop(); we:stop(); boom:stop()
bb.put("cfg/y", 2)
ok(#got_rows == 4, "a stopped watch hears nothing")
local replay = {}
local wr = bb.watch("cfg/", function(rows) for _, r in ipairs(rows) do replay[#replay + 1] = r.key end end,
  { since = 0 })
bb.poll_watches()
ok(#replay >= 3, "since=0 replays the change log: " .. #replay)
wr:stop()

-- ---- the model's tools over facts, through the real registry ---------------
local tools = require("tools")
for _, n in ipairs({ "bb_get", "bb_put", "bb_facts", "bb_changes" }) do
  ok(tools.registry[n] ~= nil, n .. " is registered")
end
local cur0 = tonumber(tools.run("bb_changes", {}):match("cursor (%d+)"))
ok(cur0 ~= nil, "bb_changes without since reports the cursor")
ok(tools.run("bb_put", { key = "team/lead", value = { name = "w3" } }):find("version 1"),
  "bb_put writes a JSON value")
local shown = tools.run("bb_get", { key = "team/lead" })
ok(shown:find('"name":"w3"', 1, true) and shown:find("version 1"), "bb_get shows value and version: " .. shown)
ok(tools.run("bb_put", { key = "team/lead", value = "w4", expect = 1 }):find("version 2"),
  "bb_put with the read version succeeds")
local clash = tools.run("bb_put", { key = "team/lead", value = "w5", expect = 1 })
ok(clash:find("Tool error: [conflict]", 1, true) and clash:find("version 2"),
  "a stale bb_put is a conflict naming the current version")
ok(tools.run("bb_facts", { prefix = "team/" }):find("team/lead = w4", 1, true), "bb_facts lists the prefix")
local ch = tools.run("bb_changes", { since = cur0, prefix = "team/" })
ok(ch:find("team/lead = w4", 1, true) and ch:match("cursor (%d+)"), "bb_changes reports changes and a new cursor")
ok(tools.run("bb_put", { key = "team/lead" }):find("deleted"), "bb_put without a value deletes")
ok(tools.run("bb_get", { key = "team/lead" }) ~= shown, "...and bb_get sees the delete")
ok(tools.run("bb_get", {}):find("Tool error"), "bb_get needs a key")

io.write(string.format("bb: %d passed, %d failed\n", passed, failed))
if failed > 0 then os.exit(1) end
