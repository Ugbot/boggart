-- tests/fleet_roster.lua -- one Fleet roster (BMUX-161, lua/roster.lua), in
-- process against control.start on a private socket:
--
--   * one Fleet agent (provider boggart) + a sub-agent spawned by the serve's
--     running turn + the serve session -> 3 rows with sources fleet, serve,
--     swarm; the child's parent is the serve row and its parent_id is the
--     turn's thread id (#5846)
--   * a journal-restored relaunch (the same session, registered again as
--     Host:saved does) has a new agent id and the same thread_id (#5847)
--   * a registered roster source appears in GET /fleet and on /fleet/stream;
--     GET /agents and GET /fleet agree on the swarm ids (#5848)
--   * the rows pass the client's snapshot validation with the new fields
if package.config:sub(1, 1) == "\\" then return 0 end
local uv = require("uv"); local json = require("json")
local control = require("control"); local roster = require("roster")
local Native = require("terminal.client"); local Fleet = require("bmux.fleetclient")
local Snapshot = require("bmux.fleetsnapshot")
local dir = assert(uv.fs_mkdtemp("/tmp/t15-roster-XXXXXX")); local socket = dir .. "/sock"
local fails = 0
local function ck(ok, msg) if not ok then fails = fails + 1; io.write("  FAIL: ", msg, "\n") end; return ok end
local function eq(a, b, msg) return ck(a == b, string.format("%s (got %s, want %s)", msg, tostring(a), tostring(b))) end
local function await(check, label)
  local end_at = uv.hrtime() + 8e9
  repeat uv.run("nowait"); if check() then return true end; uv.sleep(1) until uv.hrtime() > end_at
  ck(false, (label or "deadline"))
  return false
end
local clients, actors = {}, {}
local function call(c, method, path)
  local done, why, value = false
  c:request(method, path, nil, function(e, v) done = true; why = e; value = v end)
  await(function() return done end, method .. " " .. path)
  return why, value
end
local function by_source(rows, src)
  local out = {}
  for _, r in ipairs(rows) do if r.source == src then out[#out + 1] = r end end
  return out
end

if not bog.db then bog.store.open() end
bog.sched = bog.sched or require("sched")
local api = require("threadapi")
local real_thread_of_job = api.thread_of_job
-- the suite's HOME outlives a run
for _, r in ipairs(api.interrupted()) do api.set_interrupted(r.id, nil) end

local ok, why = xpcall(function()
  assert(control.start({ socket = socket }))
  local reg = control.fleet.registry
  local admin = Native.new({ socket = socket }); clients[#clients + 1] = admin

  -- the serve is running job J for thread th_parent; a sub-agent it spawned
  -- (actor 900001, whose parent is the turn actor) runs on the scheduler
  control.running_job = "J1"
  api.thread_of_job = function(jid) if tostring(jid) == "J1" then return "th_parent" end return real_thread_of_job(jid) end
  local child = bog.sched.add(900001, coroutine.create(function() coroutine.yield("recv") end))
  child.parent = "serve:turn:J1"
  actors[#actors + 1] = 900001
  -- an internal background actor is not an agent
  bog.sched.add("gitdiff:test:1", coroutine.create(function() end), { background = true })
  actors[#actors + 1] = "gitdiff:test:1"

  -- one Fleet agent: a Boggart pane on session 4242
  local fa = reg:register({ provider = "boggart", name = "fleet-a", session_id = 4242, cwd = dir })
  reg:update(fa.id, fa.generation, { state = "idle" })

  local why1, snap = call(admin, "GET", "/fleet")
  ck(not why1, "GET /fleet [" .. tostring(why1 and why1.message) .. "]")
  local rows = snap and snap.agents or {}
  eq(#rows, 3, "three rows: fleet, serve, swarm [" .. json.encode(rows) .. "]")
  local f, s, w = by_source(rows, "fleet")[1], by_source(rows, "serve")[1], by_source(rows, "swarm")[1]
  ck(f and s and w, "one row from each source")
  if f and s and w then
    eq(f.provider, "boggart", "the Fleet row is the Boggart pane")
    eq(f.thread_id, "session:4242", "a session that is not a thread is session:<id>")
    eq(s.state, "running", "the serve is running a job")
    eq(s.thread_id, "th_parent", "the serve row's thread is the job's thread")
    eq(w.id, "swarm:900001", "the swarm row is the actor")
    eq(w.parent, s.id, "the child's parent is the serve row")
    eq(w.parent_id, "th_parent", "the child's parent_id is the parent's thread id")
    eq(w.thread_id, "session:900001", "the child's own thread")
  end
  local valid, verr = Snapshot.validate(snap)
  ck(valid, "the roster passes the client's validation [" .. tostring(verr and verr.message) .. "]")
  if valid then
    local vw = by_source(valid.agents, "swarm")[1]
    eq(vw and vw.parent_id, "th_parent", "the validated copy keeps parent_id")
  end

  -- #5847: a journal-restored relaunch keeps thread_id with a new agent id
  reg:retire(fa.id, fa.generation, "stopped")
  local saved = control.fleet:saved({ provider = "boggart", name = "fleet-a", resume_id = 4242 }, { cwd = dir },
    "restored from the journal")
  local _, snap2 = call(admin, "GET", "/fleet")
  local again
  for _, r in ipairs(snap2 and snap2.agents or {}) do if r.id == saved.id then again = r end end
  ck(again, "the relaunched row is listed")
  ck(saved.id ~= fa.id, "with a new agent id")
  eq(again and again.thread_id, "session:4242", "and the same thread_id")

  -- #5848: a registered source shows on GET /fleet and on the stream
  local fc = Fleet.new({ socket = socket }); clients[#clients + 1] = fc
  local started = false
  fc:start(function(e) started = not e end)
  await(function() return started end, "Fleet stream started")
  local remote_rows = {}
  roster.register({ name = "testsrc", list = function() return remote_rows end })
  remote_rows[1] = { id = "test:r1", generation = 1, provider = "codex", name = "far away", state = "idle", thread_id = "th_far" }
  reg:_changed()
  await(function() return fc:find("test:r1") ~= nil end, "the registered row arrives on /fleet/stream")
  local r1 = fc:find("test:r1")
  eq(r1 and r1.source, "testsrc", "with its source")
  eq(r1 and r1.thread_id, "th_far", "and its thread")
  local _, snap3 = call(admin, "GET", "/fleet")
  local found = false
  for _, r in ipairs(snap3 and snap3.agents or {}) do if r.id == "test:r1" then found = true end end
  ck(found, "the registered row is in GET /fleet")
  roster.unregister("testsrc")
  reg:_changed()
  await(function() return fc:find("test:r1") == nil end, "an unregistered source leaves the stream")

  -- threads stopped on something (BSWARM-45): over the cap, the newest approval
  -- is still listed and an old interruption is what goes
  local ts, perm = require("threadstore"), require("perm")
  local cap = roster.WAIT_ROWS; roster.WAIT_ROWS = 2
  local function waiting() return by_source(control.fleet:snapshot().agents, "thread") end
  for i = 1, 3 do
    local t = ts.create({ title = "cut " .. i, state = "idle", cwd = dir })
    api.set_interrupted(t.id, "crash", nil)
  end
  local asking = ts.create({ title = "asks", state = "idle", cwd = dir })
  local ask = { name = "bash", input = {}, summary = ("x "):rep(1500), thread_id = asking.id, created = os.time() + 60 }
  perm.track(ask)
  local wrows = waiting()
  eq(#wrows, 2, "the rows are capped")
  eq(wrows[2] and wrows[2].thread_id, asking.id, "the approval is kept")
  local shown = wrows[2] and wrows[2].request and wrows[2].request.input_preview or ""
  ck(shown:find("cut short", 1, true), "a long command says it is cut short")
  roster.WAIT_ROWS = cap
  ask.decision = "reject"; perm.settle(ask)
  eq(#waiting(), 3, "answered: only the interruptions are left")
  for _, r in ipairs(waiting()) do api.set_interrupted(r.thread_id, nil) end

  -- GET /agents and GET /fleet agree on the swarm ids
  local _, ag = call(admin, "GET", "/agents")
  local list = ag and ag.agents or {}
  eq(#list, 1, "GET /agents lists the one sub-agent [" .. json.encode(list) .. "]")
  local _, snap4 = call(admin, "GET", "/fleet")
  local sw = by_source(snap4 and snap4.agents or {}, "swarm")
  eq(list[1] and list[1].fleet_id, sw[1] and sw[1].id, "the same swarm id")
  eq(list[1] and list[1].id, 900001, "the actor id")
  eq(list[1] and list[1].parent_id, "th_parent", "and the parent's thread")

  -- the serve finishes: the row goes idle, the child is gone
  control.running_job = nil
  bog.sched.kill(900001)
  local _, snap5 = call(admin, "GET", "/fleet")
  local s5 = by_source(snap5 and snap5.agents or {}, "serve")[1]
  eq(s5 and s5.state, "idle", "the serve row is idle again")
  eq(#by_source(snap5 and snap5.agents or {}, "swarm"), 0, "no swarm rows once the child ends")
end, debug.traceback)
if not ok then fails = fails + 1; io.write("  FAIL: error: ", tostring(why), "\n") end
api.thread_of_job = real_thread_of_job
for _, id in ipairs(actors) do pcall(bog.sched.kill, id) end
for _, c in ipairs(clients) do pcall(c.close, c) end
pcall(control.stop); uv.run("nowait")
os.execute("rm -rf '" .. dir .. "'")
if fails == 0 then io.write("ok  fleet_roster\n"); os.exit(0) end
io.write("FAIL fleet_roster: ", fails, " check(s) failed\n"); os.exit(1)
