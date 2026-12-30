-- triggers_target.lua -- where a trigger's prompt runs (BMUX-214 #6251, #6252),
-- in process against a throwaway store:
--
--   * target = {thread = id} and {new_thread = {repo}} go through the thread
--     API (triggers.deliver); a bad target is refused when added;
--   * no target: every firing carries the trigger's own thread-less session
--     (made once, kept, persisted), and starting that job's turn leaves the
--     thread bound last: the turn runs in the home directory, not its worktree;
--   * a session that became a thread's is replaced.
-- The HTTP path (POST /triggers {target}, a turn in the thread, a new thread
-- per firing) is in tests/threads_breadth.lua.
local uv = require("uv")
local passed, failed = 0, 0
local function ok(cond, name)
  if cond then passed = passed + 1 else failed = failed + 1; io.write("FAIL: ", name, "\n") end
end
local function eq(a, b, name)
  if a == b then passed = passed + 1
  else failed = failed + 1; io.write("FAIL: ", name, " (", tostring(a), " ~= ", tostring(b), ")\n") end
end

local base = os.tmpname() .. "_boggart_trg"
sys.mkdir_p(base)
local real = assert(uv.fs_realpath(base))
bog.userdir = real .. "/bh"
sys.mkdir_p(bog.userdir)
if bog.db then bog.db:close() end
bog.db = nil
bog.store.open()

local T = require("triggers")
local TS = require("threadstore")
local OPS = require("threadops")

-- ---- validation ----
ok(not pcall(T.add, "bad1", { every = 60 }, "x", { target = { thread = "../etc" } }), "a bad thread id is refused")
ok(not pcall(T.add, "bad2", { every = 60 }, "x", { target = { new_thread = { repo = "rel/path" } } }),
  "a relative repo is refused")
ok(not pcall(T.add, "bad3", { every = 60 }, "x", { target = { thread = "t_abc", new_thread = { repo = "/r" } } }),
  "thread and new_thread together are refused")
ok(not pcall(T.add, "bad4", { every = 60 }, "x", { target = "t_abc" }), "a target that is not a table is refused")

-- ---- a targeted trigger goes through the thread API ----
local delivered = {}
local real_deliver = T.deliver
T.deliver = function(t, ctx, decorate)
  delivered[#delivered + 1] = { target = t.target, text = t.run, name = t.name, decorate = decorate }
  return { thread_id = t.target.thread or "t_new", created = t.target.new_thread ~= nil }
end
local queued = {}
local h = bog.events.on("serve:prompt", function(_, ev) queued[#queued + 1] = ev end)

T.add("into", { every = 3600 }, "summarise the night's CI", { target = { thread = "t_aaaa" } })
eq(T.fire("into"), true, "a thread-targeted trigger fires")
eq(#delivered, 1, "it was delivered through the thread API")
eq(delivered[1].target.thread, "t_aaaa", "to its thread")
eq(#queued, 0, "and nothing went to the plain serve queue")
eq(delivered[1].decorate, nil, "a trigger with no authority binding passes no envelope")
eq(T.list["into"].last_thread, "t_aaaa", "the thread is remembered on the trigger")

T.add("fresh", { every = 3600 }, "triage new issues", { target = { new_thread = { repo = "/src/r", title = "triage" } } })
eq(T.fire("fresh"), true, "a new-thread trigger fires")
eq(delivered[2].target.new_thread.repo, "/src/r", "with its repo")
T.fire("fresh")
eq(#delivered, 3, "each firing is a delivery (one new thread per firing)")

-- a refused delivery is an error on the trigger, not a silent success
T.deliver = function() return nil, "not_found", "no thread t_gone" end
T.add("gone", { every = 3600 }, "x", { target = { thread = "t_gone" } })
eq(T.fire("gone"), false, "a refused delivery does not count as fired work")
ok(tostring(T.list["gone"].last_error):find("not_found") ~= nil, "the error is kept: " .. tostring(T.list["gone"].last_error))
T.deliver = real_deliver

-- targets survive a restart
T.save()
T.list = {}
T.load()
eq(T.list["fresh"] and T.list["fresh"].target.new_thread.repo, "/src/r", "a target is persisted")

-- ---- in a serve: one delivery of a trigger at a time, the rest wait (BMUX-314) ----
do
  local sched = (bog and bog.sched) or require("sched")
  local TA = require("threadapi")
  local opened0, deliver0 = TA._opened, T.deliver
  TA._opened = function() end
  local now, most, order = 0, 0, {}
  T.deliver = function(t, ctx)
    now = now + 1; most = math.max(most, now)
    require("proc").sleep(0.02)
    now = now - 1; order[#order + 1] = ctx.n
    return { thread_id = "t_aaaa" }
  end
  local taken = 0
  for i = 1, 40 do if T.fire("into", { n = i }) then taken = taken + 1 end end
  sched.run({ should_stop = function() return #order >= taken end })
  eq(most, 1, "firings in one moment are delivered one at a time")
  ok(taken >= 5 and taken <= 1 + T.DELIVER_WAITING, "a bounded number wait (" .. taken .. ")")
  ok(tostring(T.list["into"].last_error or ""):find("busy", 1, true) ~= nil or order[#order] == taken, "in the order they fired")
  eq(T.fire("into", { n = 99 }), true, "and it fires again afterwards")
  sched.run({ should_stop = function() return order[#order] == 99 end })
  eq(order[#order], 99, "... delivered")
  T.deliver, TA._opened = deliver0, opened0
end

-- ---- no target: a thread-less session of its own ----
local home = real .. "/home"
sys.mkdir_p(home)
OPS.set_home(home)
local wt = real .. "/wt"
sys.mkdir_p(wt)
local tsid = bog.store.thread_create({ title = "a thread" })
local row = TS.create({ title = "a thread", repo = wt, cwd = wt, branch = "b", session_id = tsid, state = "idle" })
local okb = OPS.bind(row.id)
ok(okb ~= nil, "a thread is bound (the last bound)")
eq(OPS.current(), row.id, "it is current")
eq(uv.cwd(), wt, "the process is in its worktree")

T.add("nightly", { every = 3600 }, "write the report")
queued = {}
eq(T.fire("nightly"), true, "an untargeted trigger fires")
local ev = queued[1]
ok(ev ~= nil and ev.sid ~= nil, "its job names a session")
ok(ev and ev.thread_id == nil, "and no thread")
ok(ev and TS.by_session(ev.sid) == nil, "a session that is no thread's")
T.fire("nightly")
eq(queued[2] and queued[2].sid, ev and ev.sid, "the same session on every firing")

-- the serve loop starts the job's turn: the thread bound last is left
local okt = OPS.begin_turn(ev and ev.sid, {})
ok(okt, "the turn starts")
eq(OPS.current(), nil, "no thread is bound for it")
eq(uv.cwd(), assert(uv.fs_realpath(home)), "it runs in the home directory, not the last thread's worktree")
eq(tostring(bog.active_session().id), tostring(ev and ev.sid), "in the trigger's session")
OPS.end_turn()

-- persisted, and replaced once it became a thread's
T.save(); local keep = T.list["nightly"].sid
T.list = {}; T.load()
eq(T.list["nightly"].sid, keep, "the session is persisted with the trigger")
TS.create({ title = "stolen", repo = wt, cwd = wt, branch = "c", session_id = keep, state = "idle" })
queued = {}
T.fire("nightly")
ok(queued[1] and queued[1].sid ~= keep, "a session that became a thread's is replaced")
bog.events.off(h)

uv.chdir("/")
os.execute("rm -rf '" .. real:gsub("'", "'\\''") .. "'")
io.write(string.format("triggers_target: %d passed, %d failed\n", passed, failed))
os.exit(failed == 0 and 0 or 1)
