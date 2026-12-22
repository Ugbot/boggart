-- bb.lua -- the shared blackboard (lua/bb.lua over src/lbb.c): versioned facts
-- with compare-and-set, claims that are TTL leases, and work items handed out
-- once with dependencies. Cross-process behaviour is tests/bb_xproc.lua.
local bb = require("bb")
local claims = require("claims")

-- the test home's store persists between runs; start from an empty board
if bog.db then
  bb.get("init")
  for _, t in ipairs({ "bb_facts", "bb_work", "bb_work_deps", "bb_work_gone", "file_claims" }) do
    bog.db:exec("DELETE FROM " .. t)
  end
end

local passed, failed = 0, 0
local function ok(cond, name)
  if cond then passed = passed + 1
  else failed = failed + 1; io.write("FAIL: ", name, "\n") end
end

-- Time is frozen at the start and moved only by at(): the lease and TTL
-- checks compare exact seconds left, and a real second boundary crossed
-- between a take and the read that reports it (a slow run under load) would
-- take one off them.
local T0 = os.time()
local function at(dt)
  bb.now = function() return T0 + dt end
  claims.now = bb.now
end
local function back() at(0) end
back()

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

-- a group cancelled and forgotten while a worker (here or in another process)
-- still holds an item: the late result is accepted and the item leaves the
-- board, instead of staying on it until someone resets it
bb.add_work("g1", nil, { queue = "gq" }); bb.add_work("g2", nil, { queue = "gq" })
bb.add_work("g3", nil, { queue = "gq" })
local late = bb.take_work({ queue = "gq", agent = "remote", ttl = 60 })
local dead = bb.take_work({ queue = "gq", agent = "crashed", ttl = 60 })
bb.cancel("gq")
ok(bb.forget("gq") == 1, "forget drops the cancelled item")
ok(#bb.work("gq") == 2, "...the two held items stay for their holders")
ok(bb.done(late, "finished anyway") == true, "a late done on a forgotten queue is accepted")
ok(bb.work_get(late.id) == nil, "...and the item leaves the board with it")
at(61)
ok(bb.take_work({ queue = "gq", agent = "next" }) == nil,
  "a forgotten queue's expired item is not handed on to a new taker")
ok(bb.work_get(dead.id) == nil and #bb.work("gq") == 0, "...it is dropped once its lease runs out")
back()
ok(bog.db:query("SELECT count(*) AS n FROM bb_work_gone")[1].n == 0, "an emptied forgotten queue leaves no marker")
-- a failed (retry) report from a forgotten queue's holder goes the same way
bb.add_work("r1", nil, { queue = "rq" })
local rh = bb.take_work({ queue = "rq", agent = "R", ttl = 60 })
bb.cancel("rq"); bb.forget("rq")
ok(bb.fail(rh, "gave up", { retry = true }) == true and bb.work_get(rh.id) == nil,
  "a retry report on a forgotten queue does not reopen the item")
-- re-posting under a forgotten queue's name starts a clean group
bb.add_work("s1", nil, { queue = "sq" })
local sh = bb.take_work({ queue = "sq", agent = "S", ttl = 60 })
bb.forget("sq")
ok(bb.add_work("s2", nil, { queue = "sq" }) == "s2" and #bb.work("sq") == 1,
  "a new post to a forgotten queue drops the old group's leftovers")
ok(bb.done(sh, "x") == nil, "...whose holder's report is then refused")
at(61)
ok(bb.take_work({ queue = "sq", agent = "S2" }).id == "s2", "the new group's items are handed out")
back()
bb.forget("sq", true)
-- a queue that was never forgotten still hands on an expired item
bb.add_work("e1", nil, { queue = "eq" })
bb.take_work({ queue = "eq", agent = "E1", ttl = 5 })
at(10)
ok(bb.take_work({ queue = "eq", agent = "E2" }).id == "e1", "an expired lease on a live queue is handed on")
back()
bb.forget("eq", true)

-- ---- board(): the coordination view Studio's Fleet workspace draws ----------
bb.add_work("bd1", { title = "write the parser" }, { queue = "work/plan-a" })
bb.add_work("bd2", { title = "write the tests" }, { queue = "work/plan-a" })
bb.add_work("bd3", nil, { queue = "work/plan-a" })
bb.add_work("old1", nil, { queue = "work/done-plan" })
local o1 = bb.take_work({ queue = "work/done-plan", agent = "W0" }); bb.done(o1, "ok")
local bt = bb.take_work({ queue = "work/plan-a", agent = "W1", ttl = 120 })
local bt2 = bb.take_work({ queue = "work/plan-a", agent = "W2", ttl = 10 })
bb.claim("src/parser.c", "write", 90, "rewriting the lexer", "W1")
at(20)
local board = bb.board()
back()
local qa, qd
for i, q in ipairs(board.queues) do
  if q.queue == "work/plan-a" then qa = i end
  if q.queue == "work/done-plan" then qd = i end
end
ok(qa and qd and qa < qd, "a queue with live work is listed before one that is only history")
local q = board.queues[qa]
ok(q.open == 1 and q.claimed == 1 and q.expired == 1 and q.live == 3 and q.total == 3,
  "a queue's counts split held from expired")
ok(#q.held == 2 and q.held[1].title == "write the parser" and q.held[1].owner == bt.owner
  and q.held[1].lease_left == 100, "a held item shows its title, owner and lease left")
ok(q.held[2].id == bt2.id and q.held[2].status == "expired" and q.held[2].lease_left == 0,
  "an item whose lease ran out says so")
ok(board.queues[qd].done == 1 and board.queues[qd].live == 0, "a finished queue keeps its counts")
local bc
for _, c in ipairs(board.claims) do if c.resource == "src/parser.c" then bc = c end end
ok(bc and bc.holder == "W1" and bc.mode == "write" and bc.intent == "rewriting the lexer"
  and bc.ttl_left == 70, "a claim shows holder, mode, intent and time left")
bb.release("src/parser.c", "W1")
bb.forget("work/plan-a", true); bb.forget("work/done-plan", true)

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
