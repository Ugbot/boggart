-- threads_store.lua -- the thread record (BMUX-137): a row that ties a task to
-- its session, checkout and owner, with an id every surface can agree on.
--
-- Runs against a throwaway store so nothing here touches a real one.
local uv = require("uv")
local passed, failed = 0, 0
local function ok(cond, name)
  if cond then passed = passed + 1 else failed = failed + 1; io.write("FAIL: ", name, "\n") end
end
local function eq(a, b, name)
  if a == b then passed = passed + 1
  else failed = failed + 1; io.write("FAIL: ", name, " (", tostring(a), " ~= ", tostring(b), ")\n") end
end

bog.userdir = os.tmpname() .. "_boggart_threads"
sys.mkdir_p(bog.userdir)
if bog.db then bog.db:close() end
bog.db = nil
bog.store.open()

local ok_req, ts = pcall(require, "threadstore")
ok(ok_req, "lua/threadstore.lua loads: " .. tostring(not ok_req and ts or ""))
if not ok_req then
  io.write(string.format("threads_store: %d passed, %d failed\n", passed, failed))
  os.exit(1)
end

-- ---- create / get / set round-trip ---------------------------------------
local sid = bog.store.sess_create("", "m")
local t = ts.create({ title = "fix the parser", session_id = sid, repo = "/src/demo",
  cwd = "/src/demo/.worktrees/parser", branch = "boggart/parser", base = "main",
  base_sha = "abc123", model = "m1", provider = "p1", state = "running", managed = true,
  meta = { overlay = { k = 1 } } })
ok(type(t) == "table", "create returns the row")
ok(t and t.id:match("^t_[a-z2-7]+$") ~= nil, "id matches ^t_[a-z2-7]+$: " .. tostring(t and t.id))
local g = ts.get(t.id)
ok(g ~= nil, "get finds the row")
eq(g.title, "fix the parser", "title round-trips")
eq(g.session_id, sid, "session_id round-trips")
eq(g.repo, "/src/demo", "repo round-trips")
eq(g.cwd, "/src/demo/.worktrees/parser", "cwd round-trips")
eq(g.branch, "boggart/parser", "branch round-trips")
eq(g.base, "main", "base round-trips")
eq(g.base_sha, "abc123", "base_sha round-trips")
eq(g.model, "m1", "model round-trips")
eq(g.provider, "p1", "provider round-trips")
eq(g.state, "running", "state round-trips")
eq(g.managed, true, "managed round-trips as a boolean")
ok(type(g.meta) == "table" and g.meta.overlay and g.meta.overlay.k == 1, "meta round-trips as JSON")
ok(type(g.created) == "number" and type(g.updated) == "number", "created/updated stamped")
eq(ts.get("t_nosuchthread"), nil, "get of an unknown id is nil")

local s = ts.set(t.id, { state = "idle", title = "fix the parser, properly", meta = { note = "x" } })
ok(s ~= nil, "set returns the updated row")
local g2 = ts.get(t.id)
eq(g2.state, "idle", "set changes state")
eq(g2.title, "fix the parser, properly", "set changes title")
eq(g2.meta.note, "x", "set replaces meta")
eq(g2.branch, "boggart/parser", "set leaves other fields alone")
-- meta.queued has one writer (threadapi's fu_save, opts.queued): a snapshot
-- read before the queue changed can neither bring a sent follow-up back nor
-- drop a new one (BSWARM-64)
do
  local fresh = ts.get(t.id)
  fresh.meta.queued = { { id = "q_1", text = "caf\u{e9} \"one\"" } }
  ts.set(t.id, { meta = fresh.meta }, { queued = true })
  local stale = ts.get(t.id)
  eq(stale.meta.queued and stale.meta.queued[1].text, "caf\u{e9} \"one\"", "the queue's writer stores it")
  local sent = ts.get(t.id); sent.meta.queued = nil
  ts.set(t.id, { meta = sent.meta }, { queued = true })
  stale.meta.pinned = true
  ts.set(t.id, { meta = stale.meta })
  local after = ts.get(t.id)
  eq(after.meta.queued, nil, "a stale meta write does not bring a sent follow-up back")
  eq(after.meta.pinned, true, "its own key is written")
  eq(after.meta.note, "x", "and the rest is kept")
  stale = ts.get(t.id)
  local added = ts.get(t.id); added.meta.queued = { { id = "q_2", text = "two" } }
  ts.set(t.id, { meta = added.meta }, { queued = true })
  stale.meta.pinned = nil
  ts.set(t.id, { meta = stale.meta })
  after = ts.get(t.id)
  eq(after.meta.queued and after.meta.queued[1] and after.meta.queued[1].text, "two",
    "nor does it drop one queued since")
  eq(after.meta.pinned, nil, "while a removed key goes")
end
local bad, why = ts.set(t.id, { state = "bogus" })
eq(bad, nil, "an unknown state is refused")
ok(why ~= nil, "with a reason")
eq(ts.get(t.id).state, "idle", "and nothing changed")
local bad2 = ts.create({ state = "bogus" })
eq(bad2, nil, "create refuses an unknown state")
eq(ts.create({}).state, "draft", "the default state is draft")

eq(ts.by_session(sid).id, t.id, "by_session finds the thread")
eq(ts.by_session(999999), nil, "by_session of an unattached session is nil")
local bc = ts.by_cwd("/src/demo/.worktrees/parser")
eq(#bc, 1, "by_cwd finds one thread")
eq(bc[1] and bc[1].id, t.id, "the right one")

-- ---- ids: unique, well-formed, lexical order = creation order -------------
local ids, seen, dup, badform = {}, {}, false, false
for i = 1, 1000 do
  local r = ts.create({ title = "n" .. i, state = (i % 2 == 0) and "running" or "done",
    repo = (i % 3 == 0) and "/src/r3" or nil })
  ids[i] = r.id
  if seen[r.id] then dup = true end
  seen[r.id] = true
  if not r.id:match("^t_[a-z2-7]+$") then badform = true end
end
ok(not dup, "1000 creates give 1000 unique ids")
ok(not badform, "every id matches ^t_[a-z2-7]+$")
local sorted = {}
for i, v in ipairs(ids) do sorted[i] = v end
table.sort(sorted)
local inorder = true
for i = 1, #ids do if ids[i] ~= sorted[i] then inorder = false; break end end
ok(inorder, "sorting ids lexically gives creation order")
ok(ids[1] > t.id, "a later thread sorts after an earlier one")

-- ---- list filters ---------------------------------------------------------
local running = ts.list({ state = "running" })
local all_running = true
for _, r in ipairs(running) do if r.state ~= "running" then all_running = false end end
ok(all_running, "list{state='running'} returns only running threads")
eq(#running, 500, "and all of them")
eq(#ts.list({ state = "running", repo = "/src/r3" }), 166, "filters combine")
local child = ts.create({ title = "child", parent_thread = t.id })
local kids = ts.list({ parent_thread = t.id })
eq(#kids, 1, "list{parent_thread} finds the child")
eq(kids[1] and kids[1].id, child.id, "the right child")
ok(#ts.list() >= 1003, "list with no filter returns everything")
local l = ts.list()
local lsorted = true
for i = 2, #l do if l[i - 1].id > l[i].id then lsorted = false; break end end
ok(lsorted, "list comes back in creation order")

-- ---- pruning keeps a session a thread points at ---------------------------
-- sid was created empty (no title, no messages): exactly what the prune eats.
local orphan = bog.store.sess_create("", "m")
bog.store.prune_empty_sessions()
local function exists(id)
  return bog.db:query("SELECT id FROM sessions WHERE id=?", { id })[1] ~= nil
end
ok(exists(sid), "prune_empty_sessions keeps an empty session a thread references")
ok(not exists(orphan), "and still removes an empty session nothing references")

-- ---- owner lease ----------------------------------------------------------
local me = uv.os_getpid()
local L = ts.create({ title = "leased" })
ok(ts.lease(L.id, me, 2) ~= nil, "lease takes an unowned thread")
eq(ts.lease_live(L.id), true, "a fresh lease held by a live pid is live")
ok(ts.lease(L.id, me, 2) ~= nil, "the owner can renew its own lease")
local stolen, swhy = ts.lease(L.id, me + 1, 2)
eq(stolen, nil, "another pid cannot take a live lease")
ok(swhy ~= nil, "and is told why")
local g3 = ts.get(L.id)
eq(g3.owner_pid, me, "owner_pid recorded")
ok(type(g3.owner_host) == "string" and #g3.owner_host > 0, "owner_host recorded")

-- expiry: no renewal for 3 s
local t0 = uv.hrtime()
while (uv.hrtime() - t0) < 3.1e9 do uv.sleep(100) end
eq(ts.lease_live(L.id), false, "a 2 s lease is dead after 3 s without renewal")
ok(ts.lease(L.id, me + 1, 2) ~= nil, "an expired lease can be taken by someone else")

-- a pid that is not running: start a child, wait for it to exit, lease to it
local dead_pid
do
  local h, pid = uv.spawn("/bin/sh", { args = { "-c", "exit 0" } }, function(_, _) end)
  dead_pid = pid
  local w0 = uv.hrtime()
  while uv.kill(pid, 0) and (uv.hrtime() - w0) < 5e9 do uv.run("once") end
  if h and not h:is_closing() then h:close() end
  uv.run("nowait")
end
local D = ts.create({ title = "dead owner" })
ok(ts.lease(D.id, dead_pid, 60) ~= nil, "lease records a pid")
eq(ts.lease_live(D.id), false, "a lease held by a non-running pid is not live")
eq(ts.lease_live("t_nosuchthread"), false, "an unknown thread has no live lease")
eq(ts.lease_live(ts.create({}).id), false, "an unleased thread has no live lease")

-- ---- a store without the table gains it -----------------------------------
local count_before = bog.db:query("SELECT COUNT(*) AS c FROM threads")[1].c
ok(count_before > 0, "threads were written")
bog.db:exec("DROP TABLE threads")
bog.db:close()
bog.db = nil
local reopened = pcall(bog.store.open)
ok(reopened, "reopening a store without the threads table succeeds")
local has = bog.db:query("SELECT name FROM sqlite_master WHERE type='table' AND name='threads'")[1]
ok(has ~= nil, "the threads table is back")
eq(bog.store.SCHEMA_VERSION, 2, "SCHEMA_VERSION is still 2")
eq(bog.store.schema_version(bog.db), 2, "the store records schema version 2")
local again = ts.create({ title = "after reopen" })
ok(again and ts.get(again.id) ~= nil, "the reopened table works")

io.write(string.format("threads_store: %d passed, %d failed\n", passed, failed))
if failed > 0 then os.exit(1) end
