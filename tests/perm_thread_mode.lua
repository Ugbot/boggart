-- tests/perm_thread_mode.lua -- per-thread permission modes (BMUX-194) and
-- plan mode's gate (BMUX-195), at the enforcement point: perm.lua decides,
-- invoke.lua chains, thread.lua gives a sub-agent the thread's mode.
--
--   * the accept-edits tier: write/edit inside the workspace run, outside it
--     ask, bash/commit/push ask
--   * plan mode: read-only (an allow-list), never asks, not a process mode
--   * a thread's own state (perm.thread_state + owns_mode) decides for its
--     turn whatever the process mode is, while the process's explicit rules
--     still bind; two threads in different modes side by side
--   * a sub-agent spawned in a 'smart' thread turn runs at smart even when
--     the process is in auto, and a profile agent asking for auto cannot go
--     above the thread either
--   * the project default read from .boggart/project.json
--
-- Fully offline. Run: boggart --eval tests/perm_thread_mode.lua
local fails, passes = 0, 0
local function ck(cond, msg)
  if cond then passes = passes + 1
  else fails = fails + 1; io.write("  FAIL: ", msg, "\n") end
end
local function eq(a, b, msg) ck(a == b, string.format("%s (got %s, want %s)", msg, tostring(a), tostring(b))) end

bog.userdir = os.tmpname() .. "_boggart_perm_thread_mode"
sys.mkdir_p(bog.userdir)
if bog.db then bog.db:close() end
bog.db = nil
bog.store.open()
swarm.attach(bog.db)
bog.sched = require("sched")
bog.skills = require("skills")
bog.agents = require("agents")
bog.thread = require("thread")
bog.thread.max_agents = 64
if bog.dispatch and bog.dispatch.set_enabled then pcall(bog.dispatch.set_enabled, false) end

local perm = require("perm")
local invoke = require("invoke")
local uv = require("uv")

-- ---- 1. the mode table -----------------------------------------------------
do
  local ids = {}
  for _, m in ipairs(perm.MODES) do ids[#ids + 1] = m.id end
  eq(table.concat(ids, ","), "auto,edits,smart,manual,chat", "edits sits between auto and smart")
  eq((perm.cycle("auto")), "edits", "Shift-Tab from auto goes to edits")
  eq((perm.cycle("edits")), "smart", "...then smart")
  eq((perm.cycle("smart")), "manual", "smart still cycles to manual")
  eq(perm.mode_at("nope").id, "smart", "an unknown mode reads as smart")
  eq(perm.mode_at("plan").id, "plan", "plan has a label")
  ck(perm.valid_mode("plan", true) and not perm.valid_mode("plan", false), "plan is a thread mode only")
  local _, okset = perm.set_mode("plan")
  ck(not okset, "set_mode refuses plan for the process")
  eq(perm.cap_mode("auto", "smart"), "smart", "cap_mode: auto under smart is smart")
  eq(perm.cap_mode("edits", "auto"), "edits", "cap_mode: edits under auto stays edits")
  eq(perm.cap_mode("plan", "manual"), "plan", "cap_mode: plan is below manual")
  eq(perm.cap_mode(nil, "edits"), "edits", "cap_mode with one mode")
end

-- ---- 2. policy: edits and plan ------------------------------------------
local W = uv.fs_realpath(sys.tmpdir()) .. "/bmux194-" .. tostring(sys.pid and sys.pid() or os.time())
sys.mkdir_p(W .. "/sub")
W = uv.fs_realpath(W)
local home_cwd = uv.cwd()
uv.chdir(W)
do
  local ed = { mode = "edits", tool_policy = {} }
  eq(perm.policy_for("write", ed), "allow", "edits: write is allowed")
  eq(perm.policy_for("edit", ed), "allow", "edits: edit is allowed")
  eq(perm.policy_for("bash", ed), "ask", "edits: bash asks")
  eq(perm.policy_for("commit", ed), "ask", "edits: commit asks")
  eq(perm.policy_for("push", ed), "ask", "edits: push asks")
  eq(perm.policy_for("read", ed), "allow", "edits: read runs")
  eq((perm.decide("write", { path = "sub/a.txt" }, ed)), "allow", "edits: a write inside the workspace runs")
  local v, why = perm.decide("write", { path = "/tmp/bmux194-outside.txt" }, ed)
  eq(v, "ask", "edits: a write outside the workspace asks")
  ck(tostring(why):find("outside") ~= nil, "...and says why (" .. tostring(why) .. ")")
  eq((perm.decide("write", { path = W .. "/.env" }, ed)), "deny", "edits: a credentials file is still denied")

  local pl = { mode = "plan", tool_policy = { write = "allow", bash = "allow" } }
  eq(perm.policy_for("write", pl), "deny", "plan: write is denied even with an explicit allow")
  eq(perm.policy_for("bash", pl), "deny", "plan: bash is denied")
  eq(perm.policy_for("read", pl), "allow", "plan: read runs")
  eq(perm.policy_for("choose", pl), "allow", "plan: choose (a question) runs")
  eq(perm.policy_for("some_new_tool", pl), "deny", "plan: an unknown tool is denied (allow-list)")
  local pv, pwhy = perm.decide("edit", { path = "sub/a.txt", old = "a", new = "b" },
    { mode = "plan", tool_policy = {}, rules = { edit = { ["**"] = "allow" } } })
  eq(pv, "deny", "plan: a rule cannot allow an edit")
  ck(tostring(pwhy):find("plan mode") ~= nil, "plan: the refusal names plan mode")
end

-- ---- 3. thread states decide for their turn ----------------------------
local G = perm.state()
local function denied(out)
  return type(out) == "string" and out:find("^Tool error: %[permission_error%]") ~= nil
end
local function exists(p) return sys.stat(p) == "file" end

-- A thread turn's runner, as serveloop builds it: perm.turn_opts with the
-- thread's state and owns_mode. Asks are recorded and answered `answer`.
local function thread_runner(mode, answer)
  local asked = {}
  local st = perm.thread_state(mode, { thread_id = "t_test" })
  local hooks = { state = st, owns_mode = true,
    on_ask = function(rec) asked[#asked + 1] = rec.name; rec.decision = answer or "reject" end }
  local opts = perm.turn_opts({}, hooks)
  return opts.run_tool, asked, st
end

do
  G.mode, G.approve_all = "manual", false
  local runA, askedA = thread_runner("edits")
  local runB, askedB = thread_runner("smart")
  local outA = runA("write", { path = W .. "/a.txt", content = "A\n" })
  ck(not denied(outA) and exists(W .. "/a.txt"), "thread A (edits) writes without asking under a manual process (got "
    .. tostring(outA) .. ")")
  eq(#askedA, 0, "thread A was not asked about the write")
  local outA2 = runA("bash", { command = "echo hi > " .. W .. "/bash.txt" })
  ck(denied(outA2) and not exists(W .. "/bash.txt"), "thread A (edits): bash asked and was refused")
  eq(askedA[1], "bash", "thread A was asked about bash")
  G.mode = "auto"
  local outB = runB("write", { path = W .. "/b.txt", content = "B\n" })
  ck(denied(outB) and not exists(W .. "/b.txt"), "thread B (smart) under an auto process asks for write")
  eq(askedB[1], "write", "thread B was asked about the write")
  -- a serve job runs under the restriction floor captured when it was queued
  -- (trigger_authority: a copy of the process state, here manual) and the
  -- client binding; outside the thread's own state they keep their rules but
  -- not their mode
  local floor = invoke.context({ state = { mode = "manual", tool_policy = {},
    rules = { write = { [W .. "/floor-denied.txt"] = "deny" } } } })
  local runF, askedF = invoke.with_context(floor, function() return thread_runner("edits") end)
  local outF = invoke.with_context(floor, function() return runF("write", { path = W .. "/floor.txt", content = "F\n" }) end)
  ck(not denied(outF) and exists(W .. "/floor.txt"), "an edits thread under a manual floor writes unasked (got "
    .. tostring(outF) .. ")")
  eq(#askedF, 0, "...the floor's mode did not ask")
  local outF2 = invoke.with_context(floor, function() return runF("write", { path = W .. "/floor-denied.txt", content = "x" }) end)
  ck(denied(outF2) and not exists(W .. "/floor-denied.txt"), "...while the floor's deny rule still binds")
  local chatfloor = invoke.context({ state = { mode = "chat", tool_policy = {} } })
  local runCh = invoke.with_context(chatfloor, function() return thread_runner("auto") end)
  ck(denied(invoke.with_context(chatfloor, function() return runCh("read", { path = W .. "/a.txt" }) end)),
    "a chat floor still refuses tools to a thread")
  -- the process's explicit rules still bind a thread
  local saved = perm.rules
  perm.rules = { write = { [W .. "/blocked.txt"] = "deny" } }
  local outR = runA("write", { path = W .. "/blocked.txt", content = "x" })
  ck(denied(outR) and not exists(W .. "/blocked.txt"), "a process deny rule refuses an edits thread's write")
  perm.rules = saved
  -- "always" given in the thread widens the thread, not the process
  local runC, askedC, stC = thread_runner("smart", "approve")
  stC.tool_policy.write = "allow"
  local outC = runC("write", { path = W .. "/c.txt", content = "C\n" })
  ck(not denied(outC) and exists(W .. "/c.txt"), "a thread's own always-allow lets its write run")
  eq(#askedC, 0, "...without asking")
  ck(G.tool_policy == nil or G.tool_policy.write == nil, "...and the process state is untouched")
  -- plan: read runs, write is refused without an ask
  local runP, askedP = thread_runner("plan", "approve")
  ck(not denied(runP("read", { path = W .. "/a.txt" })), "plan thread: read runs")
  local outP = runP("write", { path = W .. "/p.txt", content = "x" })
  ck(denied(outP) and not exists(W .. "/p.txt"), "plan thread: write is refused")
  eq(#askedP, 0, "plan thread: nobody is asked (a refusal, not an ask)")
  local popts = perm.turn_opts({}, { state = perm.thread_state("plan"), owns_mode = true })
  local names = {}
  for _, s in ipairs(popts.tools()) do names[#names + 1] = s.name end
  local offered = table.concat(names, ",")
  ck(offered:find("read") and not offered:find("write") and not offered:find("bash"),
    "plan turn offers read tools only (" .. offered .. ")")
  ck(type(popts.system) == "function", "plan turn carries the plan system text")
end

-- ---- 4. sub-agents never exceed the thread's mode ---------------------
do
  G.mode, G.approve_all = "auto", true   -- the process would allow anything
  local asked = {}
  local st = perm.thread_state("smart", { thread_id = "t_parent" })
  local ctx = invoke.context({ state = st, owns_mode = true, follow = function() return st end,
    approve = function(name) asked[#asked + 1] = name; return false end })
  eq(invoke.owned_mode(ctx), "smart", "owned_mode finds the thread's mode")
  local real_approve = bog.approve
  bog.approve = nil
  local child = invoke.with_context(ctx, function() return bog.thread.new_agent{ model = "mock", title = "child" } end)
  local out = child.opts.run_tool("write", { path = W .. "/child.txt", content = "x" })
  ck(denied(out) and not exists(W .. "/child.txt"), "a child of a smart thread asks for write even with the process in auto (got "
    .. tostring(out) .. ")")
  eq(asked[1], "write", "...through the thread's approver")
  local profiled = invoke.with_context(ctx, function()
    return bog.thread.new_agent{ model = "mock", title = "child-auto",
      perm_base = { mode = "auto", headless = "allow" } }
  end)
  local out2 = profiled.opts.run_tool("write", { path = W .. "/child2.txt", content = "x" })
  ck(denied(out2) and not exists(W .. "/child2.txt"), "a child given perm_base{auto, headless=allow} still cannot write in a smart thread")
  -- an edits thread's child edits, as its parent does
  local st2 = perm.thread_state("edits")
  local ctx2 = invoke.context({ state = st2, owns_mode = true, follow = function() return st2 end,
    approve = function() return false end })
  G.mode, G.approve_all = "manual", false
  local child3 = invoke.with_context(ctx2, function() return bog.thread.new_agent{ model = "mock", title = "child3" } end)
  local out3 = child3.opts.run_tool("write", { path = W .. "/child3.txt", content = "x" })
  ck(not denied(out3) and exists(W .. "/child3.txt"), "a child of an edits thread runs at edits under a manual process (got "
    .. tostring(out3) .. ")")
  local out4 = child3.opts.run_tool("bash", { command = "true" })
  ck(denied(out4), "...and still may not run bash unasked")
  bog.approve = real_approve
end

-- ---- 5. the project default -------------------------------------------
do
  local TM = require("threadmode")
  local repo = W .. "/repo"
  sys.mkdir_p(repo .. "/.boggart")
  eq(TM.project_default(repo), nil, "no manifest: no default")
  local f = assert(io.open(repo .. "/.boggart/project.json", "w"))
  f:write('{"name":"x","perm_mode":"edits"}'); f:close()
  eq(TM.project_default(repo), "edits", "perm_mode from .boggart/project.json")
  f = assert(io.open(repo .. "/.boggart/project.json", "w"))
  f:write('{"perm_mode":"plan"}'); f:close()
  eq(TM.project_default(repo), nil, "a plan default is ignored")
  f = assert(io.open(repo .. "/.boggart/project.json", "w"))
  f:write('{"perm_mode":"yolo"}'); f:close()
  eq(TM.project_default(repo), nil, "an unknown mode is ignored")
end

uv.chdir(home_cwd)
io.write(string.format("perm_thread_mode: %d passed, %d failed\n", passes, fails))
os.exit(fails == 0 and 0 or 1)
