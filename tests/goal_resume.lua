-- tests/goal_resume.lua -- a goal outlives its process (BSWARM-13) and can be
-- navigated from goal to workers, attention and review evidence (BSWARM-15).
--
-- goal.run used to keep everything in locals: a crash lost the task, the turns
-- spent, which worker did what and which side effects had run. Here a goal is
-- run with persist = true, spawns three workers (one finishes, one fails, one
-- is still running), starts a side effect and then dies mid-turn. Reopening
-- it must show the interrupted goal, each worker's terminal state by id, the
-- uncertain effect, and let a human replan and resume it -- without the
-- uncertain effect being repeated unless chosen.
-- Run: boggart --eval tests/goal_resume.lua
bog.userdir = os.tmpname() .. "_boggart_goal_resume"
sys.mkdir_p(bog.userdir)
if bog.db then bog.db:close() end
bog.db = nil
bog.store.open()

local G = require("goal")
local GS = require("goalstore")
local K = require("threadkids")
local TS = require("threadstore")
local events = bog.events

local fails = 0
local function ck(ok, msg) if not ok then fails = fails + 1; io.write("  FAIL: ", msg, "\n") end end
local function eq(a, b, msg) ck(a == b, string.format("%s (got %s, want %s)", msg, tostring(a), tostring(b))) end
local function has(s, sub, msg) ck(type(s) == "string" and s:find(sub, 1, true) ~= nil,
  msg .. " (wanted " .. sub .. " in:\n" .. tostring(s) .. ")") end

-- A tool call as the invoker reports it: tool:before, then (unless the
-- process dies first) tool:result.
local inv = 0
local function tool_call(name, input, finish, session)
  inv = inv + 1
  session = session or 7   -- the goal's own conversation (spec.session below)
  events.emit("tool:before", { session = session, name = name, input = input, invocation_id = inv })
  if finish then events.emit("tool:result", { session = session, name = name, invocation_id = inv, ok = true }) end
end

-- A worker as thread.spawn makes one: prepare, started, and maybe finished.
local agent = 1000
local function spawn(name, outcome)
  local kid = K.prepare{ task = name .. " task", name = name }
  agent = agent + 1
  K.started(kid, { id = agent })
  if outcome then K.finished(agent, outcome, outcome == "failed" and "boom" or nil) end
  return kid.thread_id
end

-- ---- run, spawn workers, die mid-effect --------------------------------------
local ids = {}
local n = 0
local okr, err = pcall(G.run, {
  task = "ship the release", persist = true, max_turns = 5, session = { id = 7 },
  runner = function()
    n = n + 1
    if n == 1 then
      ids.ok = spawn("builder", "ok")
      ids.failed = spawn("tester", "failed")
      ids.running = spawn("docs", nil)
      tool_call("read", { path = "README.md" }, true)          -- read-only: not an effect
      tool_call("bash", { command = "make dist" }, true)        -- done
      tool_call("bash", { command = "npm test" }, true, 1001)   -- the builder's, attributed
      tool_call("bash", { command = "unrelated" }, true, 424242) -- another thread's: not ours
    else
      tool_call("bash", { command = "deploy --prod" }, false)   -- started, never settled
      error("process killed")
    end
  end,
})
ck(not okr and tostring(err):find("process killed", 1, true), "the goal's process died mid-turn")
-- the "docs" worker's agent died with the process
K.by_thread[ids.running] = nil
K.by_agent[1003] = nil

local list = GS.list()
eq(#list, 1, "one stored goal")
local gid = list[1] and list[1].id
eq(list[1] and list[1].status, "interrupted", "a goal nobody drives reads as interrupted")
eq(GS.active(), nil, "no goal is active after the run unwound")

-- ---- #2946: reopening restores the plan, artifacts and worker terminal states
local s = GS.status(gid)
eq(s.status, "interrupted", "status: interrupted")
eq(s.turns, 1, "status: the completed turns were kept")
eq(s.task, "ship the release", "status: the task was kept")
eq(#s.workers, 3, "status: all three workers are attributed to the goal")
local by = {}
for _, w in ipairs(s.workers) do by[w.id] = w end
eq(by[ids.ok] and by[ids.ok].outcome, "ok", "worker builder finished ok")
eq(by[ids.failed] and by[ids.failed].outcome, "failed", "worker tester failed")
eq(by[ids.failed] and by[ids.failed].error, "boom", "the failure's reason is kept")
eq(by[ids.running] and by[ids.running].state, "interrupted", "worker docs was interrupted")
local text = GS.render(s)
has(text, ids.ok .. "  done", "render lists the done worker by id")
has(text, ids.running .. "  interrupted", "render lists the interrupted worker by id")
has(text, "outcome=failed", "render shows the failed outcome")

-- ---- whose machine the owner is on: threadstore.same_machine, as for threads ----
do
  local uv = require("uv")
  local h, live = uv.spawn("sleep", { args = { "60" } }, function() end)
  local gone
  local h2, dead = uv.spawn("true", { args = {} }, function() gone = true end)
  while not gone do uv.run("once") end
  local real_mid, real_space, saved = TS.machine_id, TS.pid_space, TS.get(gid).meta
  TS.machine_id = function() return "mid:shared" end
  TS.pid_space = function() return nil end
  local function owned(owner)
    local m = TS.get(gid).meta
    m.goal.owner = owner
    TS.set(gid, { meta = m })
    return GS.status_of(gid)
  end
  local host = TS.hostname()
  eq(owned({ pid = dead, host = "old-name", mid = "mid:shared" }), "interrupted",
    "a goal whose process died before this machine was renamed is interrupted")
  eq(owned({ pid = live, host = "old-name", mid = "mid:shared" }), "running", "one whose process lives runs")
  eq(owned({ pid = dead, host = host, mid = "mid:twin" }), "running",
    "a goal on another machine of the same name is not judged by our pids")
  eq(owned({ pid = dead, host = host }), "interrupted", "an older record is judged by its host name")
  eq(owned({ pid = dead, host = "elsewhere" }), "running", "on either side")
  TS.machine_id, TS.pid_space = real_mid, real_space
  TS.set(gid, { meta = saved })
  eq(saved.goal.owner.mid, TS.machine_id(), "a goal's owner names its machine")
  uv.process_kill(h, "sigkill"); uv.close(h); uv.close(h2)
end

-- ---- #2947: the uncertain effect is surfaced -----------------------------------
eq(#s.effects, 3, "three effects recorded (not the read, not another thread's call)")
eq(s.effects[2] and s.effects[2].worker, ids.ok, "a worker's effect names the worker")
eq(#s.uncertain, 1, "one uncertain effect")
eq(s.uncertain[1] and s.uncertain[1].summary, "deploy --prod", "the uncertain effect is the deploy")
has(text, "uncertain: bash deploy --prod", "render says 'uncertain: <tool> <summary>'")

-- ---- BSWARM-15: from attention back to the review evidence ---------------------
local Q = require("questions")
Q.pending["q_test"] = { id = "q_test", thread_id = ids.ok, prompt = "which channel?" }
s = GS.status(gid)
eq(#s.attention, 1, "the worker's question is goal attention")
local a = s.attention[1]
eq(a and a.goal_id, gid, "attention names its goal")
eq(a and a.worker, ids.ok, "attention names its worker")
local at = GS.locate(a.thread_id)
eq(at and at.goal_id, gid, "locate goes from the attention's thread back to the goal")
eq(at and at.worker, ids.ok, "locate names the worker")
local rv = GS.review(at.goal_id, at.worker)
eq(rv and rv.evidence and rv.evidence.outcome, "ok", "review returns the worker's evidence")
eq(GS.locate("t_nosuchthread"), nil, "locate of an unknown thread is nil")
Q.pending["q_test"] = nil

-- ---- #2948: replan is an explicit, visible transition -----------------------------
local seen
local h = events.on("goal:transition", function(_, d) seen = d end)
local out = GS.command("replan " .. gid .. " check the deploy; finish docs", function() error("no run") end)
events.off(h)
has(out, "interrupted -> replanning", "/goal replan shows the transition")
eq(seen and seen.from, "interrupted", "goal:transition from interrupted")
eq(seen and seen.to, "replanning", "goal:transition to replanning")
has(GS.command("status " .. gid), "interrupted -> replanning", "/goal status shows the transition")
s = GS.status(gid)
eq(s.plan and s.plan[2], "finish docs", "the new plan is stored")

-- ---- resume: the uncertain effect is not repeated, the rest runs -----------------
local prompt, verdict_same, verdict_other, verdict_elsewhere, verdict_worker
out = GS.command("resume " .. gid, function(spec)
  spec.session = { id = 7 }
  spec.runner = function(text, sink)
    prompt = text
    verdict_same = events.ask("tool:authorize", { name = "bash", input = { command = "deploy --prod" } },
      { fail_closed = true })
    verdict_other = events.ask("tool:authorize", { name = "bash", input = { command = "deploy --status" } },
      { fail_closed = true })
    -- the same call from a conversation that has nothing to do with this goal,
    -- and from one of its workers
    verdict_elsewhere = events.ask("tool:authorize", { session = 424242, name = "bash",
      input = { command = "deploy --prod" } }, { fail_closed = true })
    verdict_worker = events.ask("tool:authorize", { session = 1001, name = "bash",
      input = { command = "deploy --prod" } }, { fail_closed = true })
    sink("checked; all good " .. G.SENTINEL)
  end
  return G.run(spec)
end)
has(prompt, "uncertain: bash deploy --prod", "the resumed turn is told what is uncertain")
has(prompt, "1. check the deploy", "the resumed turn gets the plan")
ck(type(verdict_same) == "table" and verdict_same.deny, "the uncertain call is refused on resume")
eq(verdict_other, nil, "a different call is not refused")
eq(verdict_elsewhere, nil, "another conversation in the same process may make that call")
ck(type(verdict_worker) == "table" and verdict_worker.deny, "the goal's worker may not")
has(out, "replanning -> running", "resume is a visible transition")
s = GS.status(gid)
eq(s.status, "met", "the resumed goal finished")
eq(s.turns, 2, "the resumed goal kept its earlier turn")
eq(GS.resume(gid), nil, "a met goal does not resume")

-- ---- resume with the effect chosen to re-run -------------------------------------
local gid2
n = 0
pcall(G.run, { task = "rotate keys", persist = true, max_turns = 3, session = { id = 7 }, runner = function()
  n = n + 1
  gid2 = GS.active()
  tool_call("bash", { command = "rotate" }, false)
  error("killed")
end })
eq(GS.status_of(gid2), "interrupted", "second goal interrupted")
local v
GS.command("resume " .. gid2 .. " rerun 1", function(spec)
  spec.runner = function(_, sink)
    v = events.ask("tool:authorize", { name = "bash", input = { command = "rotate" } }, { fail_closed = true })
    sink(G.SENTINEL)
  end
  return G.run(spec)
end)
eq(v, nil, "an effect the human chose to re-run is allowed")

-- ---- a thread's children include its goal's workers -------------------------------
local parent = TS.create{ title = "host", state = "idle" }
TS.set(gid, { parent_thread = parent.id })
local kids = K.children(parent.id)
eq(#kids, 3, "the enclosing thread lists the goal's workers")
eq(kids[1] and kids[1].goal_id, gid, "each names its goal")

if fails == 0 then
  io.write("ok  goal_resume: goals persist, resume, replan and navigate to workers\n")
else
  io.write(string.format("FAIL goal_resume: %d check(s) failed\n", fails))
  os.exit(1)
end
