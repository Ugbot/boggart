-- obsring.lua -- per-thread observation rings (src/obsring.c, BSWARM-94).
--
-- Every thread records observations into its own bounded ring; nothing on the
-- emitting side waits for a consumer. A full ring drops its oldest record and
-- counts the drop. The journal writer thread drains every ring into the `obs`
-- table; obs.drain() pulls them on the calling thread instead.
local passed, failed = 0, 0
local function ok(cond, name)
  if cond then passed = passed + 1 else failed = failed + 1; io.write("FAIL: ", name, "\n") end
end
local function eq(a, b, name)
  if a == b then passed = passed + 1
  else failed = failed + 1; io.write("FAIL: ", name, " (", tostring(a), " ~= ", tostring(b), ")\n") end
end

ok(type(obs) == "table" and type(obs.emit) == "function", "obs is a global")

local function from(thread, recs)
  local out = {}
  for _, r in ipairs(recs) do if r.thread == thread then out[#out + 1] = r end end
  return out
end

-- ---- a worker's records arrive in order, labelled with its thread ----
obs.drain() -- start from empty
local h = worker.spawn([[
  for i = 1, 10 do obs.emit("metric", "step", i, "note " .. i) end
  obs.emit("log", "done", "text only")
  return "ok"
]])
local jok = worker.join(h)
eq(jok, true, "emitting worker completed")
local recs = obs.drain()
local wname
for _, r in ipairs(recs) do if r.thread:match("^worker%-") then wname = r.thread end end
ok(wname ~= nil, "records carry the worker's thread label")
local mine = from(wname, recs)
eq(#mine, 11, "all eleven worker records drained")
eq(mine[1].value, 1, "first record first")
eq(mine[10].value, 10, "tenth record tenth")
eq(mine[10].text, "note 10", "text rides along with a value")
eq(mine[11].kind, "log", "kind kept")
eq(mine[11].value, nil, "a text-only record has no value")
eq(mine[11].text, "text only", "a string third argument is the text")
eq(mine[11].seq, 11, "seq counts per ring")

-- ---- a full ring drops the OLDEST and counts it ----
eq(obs.capacity(8), 8, "capacity applies to rings made from now on")
local s0 = obs.stats()
h = worker.spawn([[
  for i = 1, 20 do obs.emit("metric", "fill", i) end
  return obs.stats().dropped
]])
local _, wdropped = worker.join(h)
local s1 = obs.stats()
eq(s1.dropped - s0.dropped, 12, "twenty into eight drops twelve")
ok(wdropped >= 12, "the drop counter is visible from the emitting thread too")
local kept = {}
for _, r in ipairs(obs.drain()) do if r.name == "fill" then kept[#kept + 1] = r.value end end
eq(#kept, 8, "the ring kept its capacity's worth")
eq(kept[1], 13, "the oldest twelve went, the newest stayed")
eq(kept[8], 20, "the newest record is the last one kept")

-- ---- emitting never waits on a consumer ----
-- Nobody drains while this runs; with drop-oldest the emitter just keeps
-- going. A blocking ring would hang here, so the join timing is the check.
h = worker.spawn([[
  for i = 1, 200000 do obs.emit("metric", "flood", i) end
  return "ok"
]])
eq(select(2, worker.join(h)), "ok", "a flooding emitter with no drainer still finishes")
local flood = 0
for _, r in ipairs(obs.drain()) do if r.name == "flood" then flood = flood + 1; ok(r.value > 200000 - 8, true) end end
eq(flood, 8, "only the newest eight of the flood remain")
obs.capacity(4096)

-- ---- the journal writer drains rings into the obs table ----
bog.userdir = os.tmpname() .. "_boggart_obsring"
sys.mkdir_p(bog.userdir)
if bog.db then bog.db:close() end
bog.db = nil
bog.store.open()
swarm.attach(bog.db) -- starts the journal writer thread against this file
h = worker.spawn([[
  obs.thread("obs-test")
  for i = 1, 5 do obs.emit("span", "phase", i) end
  return "ok"
]])
worker.join(h)
local before = obs.stats().drained
swarm.flush() -- the writer drains rings on every batch and flush
ok(obs.stats().drained >= before + 5, "the writer thread drained the worker's ring")
local rows = bog.db:query("SELECT kind, name, value FROM obs WHERE thread='obs-test' ORDER BY seq")
eq(#rows, 5, "five rows reached the obs table")
eq(rows[1] and rows[1].value, 1, "in order")
eq(rows[5] and rows[5].value, 5, "the last one too")
eq(obs.stats().rings >= 1, true, "the main thread's ring is still registered")

io.write(string.format("obsring: %d passed, %d failed\n", passed, failed))
if failed > 0 then os.exit(1) end
