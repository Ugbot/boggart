-- jwriter.lua -- the journal writer thread (src/jwriter.c) and the bus's use
-- of it (src/lswarm.c).
--
-- Journal rows no longer go to SQLite inline. The Lua thread publishes them
-- into a bounded SPSC ring and a dedicated writer thread, holding its own
-- connection to the same WAL database, batches them into transactions. That
-- buys an fsync off the actor's critical path and costs eventual consistency
-- for readers -- which is the interesting thing to pin down here.
--
-- No mutexes and no atomics are involved: two counting semaphores carry the
-- memory ordering, the head index is touched only by the producer and the tail
-- only by the consumer. These tests are the check that the handoff is right.
local passed, failed = 0, 0
local function ok(cond, name)
  if cond then passed = passed + 1 else failed = failed + 1; io.write("FAIL: ", name, "\n") end
end
local function eq(a, b, name)
  if a == b then passed = passed + 1
  else failed = failed + 1; io.write("FAIL: ", name, " (", tostring(a), " ~= ", tostring(b), ")\n") end
end

bog.userdir = os.tmpname() .. "_boggart_jwriter"
sys.mkdir_p(bog.userdir)
if bog.db then bog.db:close() end
bog.db = nil
bog.store.open()
swarm.attach(bog.db) -- also starts the writer thread against the same file
swarm.clear()

local function jcount(where, args)
  swarm.flush()
  local r = bog.db:query("SELECT COUNT(*) AS n FROM journal " .. (where or ""), args)
  return r[1].n or r[1][1]
end

-- ---- the writer is actually running ----
local p0 = select(1, swarm.jstats())
swarm.send(1, 2, "first")
local p1, w1, s1 = swarm.jstats()
ok(p1 > p0, "send published a record to the ring")
ok(swarm.flush() == nil, "flush returns cleanly")
local p2, w2 = swarm.jstats()
eq(p2, w2, "after flush, everything published has been written")
ok(w2 > 0, "the writer thread committed rows")

-- ---- eventual consistency is real, and flush closes it ----
-- Not asserting the row is *absent* before flushing -- the writer may well have
-- got there first, and a timing-dependent assertion would be a flaky test. The
-- guarantee under test is the one that matters: after flush, it is there.
swarm.send(1, 99, "durable-after-flush")
eq(jcount("WHERE to_id=99"), 1, "row is present after flush")

-- ---- ordering is preserved through the ring ----
swarm.clear()
for i = 1, 200 do swarm.send(1, 500, "seq " .. i) end
swarm.flush()
local rows = bog.db:query(
  "SELECT payload FROM journal WHERE to_id=500 AND kind='send' ORDER BY id")
eq(#rows, 200, "all 200 rows landed")
local ordered = true
for i = 1, 200 do
  if rows[i].payload ~= "seq " .. i then ordered = false; break end
end
ok(ordered, "FIFO order survives the ring and the batching")

-- ---- ids are unique and monotonic, and allocated without waiting ----
local ids, dup = {}, false
for i = 1, 100 do
  local id = swarm.send(1, 600, "x")
  if ids[id] then dup = true end
  ids[id] = true
  ok(id and id > 0, i == 1 and "send returns a journal id immediately" or true)
end
ok(not dup, "journal ids are unique")
swarm.flush()
eq(jcount("WHERE to_id=600"), 100, "every allocated id produced a row")

-- ---- a processed stamp can never overtake its own insert ----
-- Both ride the same single-producer queue, so FIFO is what guarantees this.
swarm.clear()
local jid = swarm.send(1, 700, "stamp me")
swarm.mark_processed(jid)
swarm.flush()
local r = bog.db:query("SELECT processed_at FROM journal WHERE id=?", { jid })
eq(#r, 1, "the row exists")
ok(r[1].processed_at ~= nil, "processed_at was applied to the right row")

-- ---- redeliver drains the ring itself ----
swarm.clear()
swarm.send(1, 800, "r1")
swarm.send(1, 800, "r2")
swarm.clear()                    -- drop in-memory state, keep the journal
ok(swarm.redeliver() >= 2, "redeliver flushed and found the unprocessed rows")
eq(swarm.recv(800), "r1", "redelivered in order (first)")
eq(swarm.recv(800), "r2", "redelivered in order (second)")

-- ---- store.journal_list flushes on the caller's behalf ----
swarm.clear()
swarm.send(1, 900, "visible-to-journal_list")
local listed = bog.store.journal_list(10)
local found = false
for _, row in ipairs(listed) do
  if row.payload == "visible-to-journal_list" then found = true end
end
ok(found, "store.journal_list() drains the ring before reading")

-- ---- batching, and no back-pressure at realistic rates ----
swarm.clear()
local before = select(2, swarm.jstats())
for i = 1, 2000 do swarm.send(1, 1000, "burst " .. i) end
swarm.flush()
local pushed, written, stalls = swarm.jstats()
eq(written - before, 2000 + 0, "all 2000 burst rows were written")
eq(pushed, written, "nothing left unwritten")
eq(stalls, 0, "no producer stalled on a full ring at 2000 messages")
eq(jcount("WHERE to_id=1000"), 2000, "2000 rows on disk")

-- ---- publish fan-out also journals per subscriber ----
swarm.clear()
swarm.subscribe(11, "t"); swarm.subscribe(12, "t")
eq(swarm.publish(1, "t", "fan"), 2, "published to both subscribers")
swarm.flush()
eq(jcount("WHERE topic='t' AND kind='publish'"), 2, "one journal row per subscriber")

-- ---- redeliver(id): one swarm's mail, not every swarm's in the store ----
do
  local function agent(parent) return bog.store.thread_create{ title = "t", status = "running", parent_id = parent } end
  local a = agent(); local a1 = agent(a); local a2 = agent(a1)
  local b = agent(); local b1 = agent(b)
  swarm.flush() -- the ids above were used as mailboxes further up
  bog.db:run("UPDATE journal SET processed_at=1 WHERE processed_at IS NULL")
  for _, id in ipairs({ a, a1, a2, b, b1 }) do swarm.send(1, id, "to " .. id) end
  swarm.clear()
  eq(swarm.redeliver(a), 3, "redeliver(a) puts back the mail of a, its child and its grandchild")
  eq(swarm.pending(b) + swarm.pending(b1), 0, "and none of another swarm's")
  eq(swarm.recv(a2), "to " .. a2, "each to its own mailbox")
  swarm.clear()
end

-- ---- two processes on one store (BSWARM-117) ----
-- Both number their messages from the same store and write at the same time;
-- each delivers half of its own. Nothing of one may touch the other's.
if sys.caps().shell_kind ~= "cmd" then
  local uv = require("uv")
  local N = 1500
  local base = bog.userdir .. "/two"
  local script = base .. ".lua"
  bog.util.write_file(script, string.format([[
local me, base, N = tonumber(os.getenv("JW_ME")), %q, %d
bog.store.open(); swarm.attach(bog.db)
bog.util.write_file(base .. ".ready" .. me, "x")
while sys.stat(base .. ".go") ~= "file" do require("uv").sleep(5) end
for i = 1, N do
  swarm.send(me, me, me .. ":" .. i)
  if i %% 2 == 0 then
    local first, id = swarm.recv(me)
    swarm.mark_processed(id)
  end
  if i %% 100 == 0 then swarm.flush() end
end
swarm.flush()
]], base, N))
  local cmd = {}
  for _, me in ipairs({ 7001, 7002, 7003 }) do
    cmd[#cmd + 1] = string.format("JW_ME=%d BOGGART_HOME=%q %q --eval %q > %q 2>&1 &", me, bog.userdir, uv.exepath(), script,
      base .. ".out" .. me)
  end
  -- release them together once all three have the store open
  cmd[#cmd + 1] = string.format("n=0; while [ $n -lt 1200 ] && ! { [ -f %q ] && [ -f %q ] && [ -f %q ]; }; do sleep 0.05; "
    .. "n=$((n+1)); done; touch %q; wait", base .. ".ready7001", base .. ".ready7002", base .. ".ready7003", base .. ".go")
  os.execute(table.concat(cmd, " "))
  for _, me in ipairs({ 7001, 7002, 7003 }) do
    local f = io.open(base .. ".out" .. me, "r")
    local said = f and f:read("a") or ""
    if f then f:close() end
    eq(jcount("WHERE from_id=? AND to_id=? AND payload LIKE ?", { me, me, me .. ":%" }), N,
      "all of process " .. me .. "'s messages are in the journal [" .. said:sub(1, 200) .. "]")
    eq(jcount("WHERE to_id=? AND processed_at IS NOT NULL", { me }), N // 2,
      "and exactly the ones it delivered are marked so")
    eq(jcount("WHERE to_id=? AND processed_at IS NOT NULL AND CAST(substr(payload,6) AS INTEGER)>?", { me, N // 2 }), 0,
      "the first half of them")
  end
end

-- ---- WAL is still the mode the writer is using ----
eq(bog.store.journal_mode, "wal", "database is in WAL mode")

if bog.db then bog.db:close() end
sys.rmtree(bog.userdir)

io.write(string.format("\n%d passed, %d failed\n", passed, failed))
return failed == 0 and 0 or 1
