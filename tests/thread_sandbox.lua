-- thread_sandbox: what a thread's own sandbox reaches (BSWARM-34), in process.
-- tests/serve_thread_sandbox.lua runs real commands on a real serve; this asks,
-- for each way work can leave a turn, which sandbox a command would get there.
--   * a limit only narrows, part by part, and one that cannot be read is the
--     strictest there is
--   * under a thread: its commands, coroutines it starts, an MCP server or a
--     foreign agent it asks for, an event handler it leaves behind, a workflow
--     it schedules, a job or a worker thread it starts
--   * a thread row made there is held to it; a stale write of the row's meta
--     does not take it away
--   * the same for an agent's own, and for a parallel loop's workers
--   * a thread's conversation resumed outside the serve keeps it
-- Run: boggart --eval tests/thread_sandbox.lua
local json, jail, invoke = require("json"), require("jail"), require("invoke")
local passed, failed = 0, 0
local function ck(c, msg)
  if c then passed = passed + 1 else failed = failed + 1; io.write("  FAIL: ", msg, "\n") end
  return c
end
local function eq(a, b, msg) return ck(a == b, string.format("%s (got %s, want %s)", msg, tostring(a), tostring(b))) end

bog.userdir = os.tmpname() .. "_tsb"
sys.mkdir_p(bog.userdir)
if not bog.db then bog.store.open() end
swarm.attach(bog.db)
bog.sched = require("sched")
bog.skills, bog.agents, bog.thread = require("skills"), require("agents"), require("thread")
bog.tools_swarm = require("tools_swarm")
bog.tools_swarm.register()
local TM, TS = require("threadmode"), require("threadstore")
require("perm").state().mode = "auto"
bog.thread.max_agents = 8

-- the process: a looser sandbox than the thread's, or none
local loose = { mode = "workspace-write", network = "allow" }
jail.set(loose)
local real_backend = jail.backend
jail.backend = function() return "seatbelt" end   -- what is asked for, not what this OS can do
local function mode() local s, why = jail.settings(); return s and (s.mode .. "/" .. s.network) or tostring(why) end

-- ---- limits ---------------------------------------------------------------------
eq(jail.narrow(nil, nil), nil, "no limit and no limit is none")
local n = jail.narrow({ mode = "workspace-write", network = "deny" }, { mode = "read-only", network = "allow" })
eq(n.mode .. "/" .. n.network, "read-only/deny", "each part takes the stricter")
n = jail.narrow({ mode = "read-only" }, "off")
eq(n.mode, "read-only", "off loosens nothing")
for _, bad in ipairs({ { mode = "raed-only", network = "dny" }, 7, true }) do
  n = jail.limit(bad)
  eq(n.mode .. "/" .. tostring(n.network), "read-only/deny", "what cannot be read is the strictest: " .. json.encode({ bad }))
end
eq(TM.sandbox({ meta = { sandbox = {} } }).mode, "read-only", "nor is a stored one with no mode nothing")
eq(TM.sandbox({ meta = {} }), nil, "a thread with none has none")
ck(jail.at_least({ mode = "read-only", network = "deny" }, { mode = "workspace-write", network = "loopback" }), "at least: stricter will do")
ck(not jail.at_least({ mode = "read-only", network = "allow" }, { mode = "workspace-write", network = "loopback" }), "a looser network will not")
ck(not jail.at_least(nil, { mode = "workspace-write" }) and not jail.at_least({ mode = "new-mode" }, { mode = "read-only" }),
  "nor will no answer, or one that means nothing here")
jail.backend = function() return "landlock" end
local e = jail.effective({ mode = "read-only", network = "loopback" })
eq(e.mode .. "/" .. e.network, "read-only/deny", "a loopback Landlock cannot state is a deny")
jail.backend = function() return nil end
ck(jail.effective({ mode = "read-only" }).refused, "where there is no sandbox a view says commands are refused")
eq(TM.valid_sandbox("read-only"), nil, "and a thread cannot be given one")
local spec, why
do
  local row = assert(TS.create({ title = "imported", meta = { sandbox = { mode = "read-only" } } }))
  TM.hold({ thread_id = row.id }, function() spec, why = jail.wrap("true", "/x") end)
  ck(spec == nil and tostring(why):find("--sandbox process", 1, true), "one that came with a thread refuses, and says how to drop it: " .. tostring(why))
end
jail.backend = function() return "seatbelt" end

-- ---- under a thread -------------------------------------------------------------
local row = assert(TS.create({ title = "held" }))
row = assert(TM.set_sandbox(row.id, { mode = "read-only", network = "deny" }))
local job = { thread_id = row.id }
local function held(fn) return TM.hold(job, fn) end
eq(mode(), "workspace-write/allow", "outside the thread the process's sandbox holds")
eq(held(mode), "read-only/deny", "inside it the thread's does")
eq(mode(), "workspace-write/allow", "and it ends with the turn")
eq(TM.hold({ replay = { thread_id = row.id } }, mode), "read-only/deny", "a replayed call runs in it too")
eq(TM.hold({ thread_id = "t_none" }, mode), "read-only/deny", "a thread that is not there is the strictest")
eq(TM.hold({}, mode), "workspace-write/allow", "a job for no thread keeps the process's")
local sid = bog.store.sess_create("s", "m", nil)
TS.set(row.id, { session_id = sid })
eq(TM.hold({ sid = sid }, mode), "read-only/deny", "a job for the thread's session is held as well")
held(function()
  local info = select(2, jail.wrap("true", "/x"))
  eq(info and info.mode, "read-only", "a command is wrapped in it")
  ck(jail.explain(info):find("boggart thread mode", 1, true), "a refusal says it is the thread's")
end)
held(function()
  assert(TM.set_sandbox(row.id, { mode = "workspace-write", network = "loopback" }))
  eq(mode(), "workspace-write/loopback", "a change counts from the next command")
  assert(TM.set_sandbox(row.id, { mode = "read-only", network = "deny" }))
end)
jail.set({ mode = "read-only", network = "deny" })
assert(TM.set_sandbox(row.id, { mode = "workspace-write", network = "allow" }))
eq(held(mode), "read-only/deny", "a thread's own never loosens the process's")
eq(TM.effective_sandbox(TS.get(row.id)).mode, "read-only", "and the view says what it gets")
jail.set(loose)
assert(TM.set_sandbox(row.id, { mode = "read-only", network = "deny" }))
-- where the process has no sandbox at all
jail.set({ mode = "off" })
eq(held(mode), "read-only/deny", "under a process with none it still holds")
jail.set(loose)

-- a coroutine the program starts, and an event handler it leaves behind
local seen
bog.tools.registry.probe_sb = { name = "probe_sb", description = "x", input_schema = { type = "object" },
  run = function() seen = mode(); return "ok" end }
held(function()
  local co = coroutine.create(function() bog.tools.run("probe_sb", {}) end)
  invoke.inherit(co)
  invoke.resume(co)
end)
eq(seen, "read-only/deny", "a coroutine of its own is held to it")
local authority
held(function() authority = invoke.current() end)
eq(invoke.with_context(authority, mode), "read-only/deny", "what keeps its authority for later (on_event) keeps the sandbox")

-- a parallel loop calls a tool, or runs a turn for each item, from workers of its own
for _, what in ipairs({ "tool", "task" }) do
  local got = {}
  local was, turn = bog.tools.registry.probe_sb.run, bog.api.run_on
  bog.tools.registry.probe_sb.run = function() got[#got + 1] = mode(); return "ok" end
  bog.api.run_on = function() got[#got + 1] = mode() end
  local spec = { over = { 1, 2 }, parallel = true, slots = 2, [what] = "probe_sb", args = what == "tool" and {} or nil }
  bog.sched.add("test:loop", coroutine.create(function() held(function() require("loop").run(spec) end) end))
  local uv = require("uv")
  local till = uv.hrtime() + 20e9
  while bog.sched.count() > 0 and uv.hrtime() < till do
    bog.sched.resume_ready()
    if bog.sched.count() > 0 then uv.run("nowait") end
  end
  eq(table.concat(got, " "), "read-only/deny read-only/deny", "a parallel loop is held to it, by " .. what)
  bog.tools.registry.probe_sb.run, bog.api.run_on = was, turn
end

-- a workflow: its authority is written down and read back in another process
local saved
held(function() saved = json.encode(invoke.durable_restrictions(invoke.context({ state = { mode = "auto" } }))) end)
local back = invoke.restrict_durable(invoke.context({ state = { mode = "auto" } }), json.decode(saved))
eq(invoke.with_context(back, mode), "read-only/deny", "a scheduled workflow is held to it")

-- an MCP server the model names
local real_host, added = bog.mcphost, nil
bog.mcphost = { add = function(s) added = s; return { "t" } end }
held(function() bog.tools.registry.mcp_add.run({ name = "m", command = "/bin/cat", sandbox = "off" }) end)
eq(added and type(added.sandbox) == "table" and added.sandbox.mode, "read-only", "mcp_add sandbox=off is not a way out")
bog.tools.registry.mcp_add.run({ name = "m", command = "/bin/cat", sandbox = "off" })
eq(added and added.sandbox, "off", "outside a thread it is the person's answer that counts")
bog.mcphost = real_host
-- but one the person set up is every thread's, and keeps the process's
held(function()
  local _, info = jail.policy(nil, "/x")
  eq(info and info.mode, "workspace-write", "a server the person set up is not narrowed by who first calls it")
end)

-- children: one that asks for "off", and a foreign agent
local kid
local real_spawn = bog.thread.spawn
held(function() kid = bog.thread.new_agent({ sandbox = "off" }) end)
eq(kid.sandbox, "read-only", "a child asking for off is read-only")
bog.thread.live_recs[kid.id] = kid
local real_current = bog.sched.current
bog.sched.current = function() return kid.id end
eq(mode(), "read-only/deny", "its commands have no network either")
local grand = assert(TS.create({ title = "by the child" }))
eq(grand.meta.sandbox and grand.meta.sandbox.mode .. "/" .. tostring(grand.meta.sandbox.network), "read-only/deny",
  "a thread it makes is held to both")
bog.sched.current = real_current
bog.thread.live_recs[kid.id] = nil
local asked
bog.thread.spawn = function(p) asked = p; return 999001 end
local function foreign(a)
  asked = nil
  a.task, a.backend = "t", "codex"
  local r = bog.tools.registry.spawn.run(a)
  if not asked then io.write("  spawn said: ", tostring(r), "\n") end
end
held(function() foreign({}) end)
eq(asked and asked.foreign and asked.foreign.policy.sandbox, "read-only", "a foreign agent gets its CLI's read-only")
foreign({ sandbox = "read-only" })
eq(asked and asked.foreign and asked.foreign.policy.sandbox, "read-only", "also when the spawn asks for it")
foreign({})
eq(asked and asked.foreign and asked.foreign.policy.sandbox, "workspace-write", "and otherwise edits as before")
bog.thread.spawn = real_spawn
-- and when it is started, or started again by the exit contract, not only when spawned
do
  local FA = require("foreignagent")
  local argv, was = FA.argv, nil
  FA.argv = function(_, o) was = o.policy.sandbox; return nil, "not started" end
  local function start() pcall(FA.run, { foreign = { backend = "codex", cwd = sys.cwd(), policy = FA.policy("smart", true) }, session = {} }, "t") end
  start()
  eq(was, "workspace-write", "one that may edit starts so")
  held(start)
  eq(was, "read-only", "but not once its thread is read-only")
  FA.argv = argv
end

-- what an agent held on its own account leaves behind, or has main run for it
kid = bog.thread.new_agent({ sandbox = "read-only" })
eq(mode(), "workspace-write/allow", "its parent is not held")
eq(invoke.with_context(bog.thread.agent_opts(kid).invocation_context, mode), "read-only/allow", "an agent's own sandbox is in its authority")
held(function() kid = bog.thread.new_agent({}) end)
eq(invoke.with_context(bog.thread.agent_opts(kid).invocation_context, mode), "read-only/deny", "with the network of the thread it was spawned in")

-- a job's process or a worker thread: sent there, and held for what it makes
local sent
held(function() sent = json.decode(json.encode(jail.carry())) end)
jail.inherit(sent)
eq(mode(), "read-only/deny", "what is sent to a worker or a job is the thread's")
local there = assert(TS.create({ title = "made there" }))
eq(there.meta.sandbox and there.meta.sandbox.mode, "read-only", "a thread made there is held to it")
jail.inherited = nil
sent = json.decode(json.encode(jail.carry({ mode = "read-only" })))
eq(sent.mode, "read-only", "a job continuing a held thread gets that thread's")
eq(assert(TS.create({ title = "free" })).meta.sandbox, nil, "outside all of it a thread has none")

-- ---- the row ------------------------------------------------------------------
local stale = TS.get(row.id).meta
stale.sandbox = nil
stale.pinned = true
row = assert(TS.set(row.id, { meta = stale }))
eq(row.meta.sandbox and row.meta.sandbox.mode, "read-only", "a write of meta read earlier does not take it away")
eq(row.meta.pinned, true, "and is written")
stale = TS.get(row.id).meta
row = assert(TM.set_sandbox(row.id, "process"))
eq(row.meta.sandbox, nil, "process takes it away")
row = assert(TS.set(row.id, { meta = stale }))
eq(row.meta.sandbox, nil, "nor does such a write bring one back")
TS.set(row.id, { meta = { queued = { { id = "q1" } } } }, { queued = true })
row = assert(TM.set_sandbox(row.id, "read-only"))
eq(row.meta.queued and row.meta.queued[1].id, "q1", "setting it keeps the queued follow-ups")
local r2, code = TM.set_sandbox(row.id, "off")
ck(r2 == nil and code == "bad_request", "off is refused")
eq(TS.get(row.id).meta.sandbox.mode, "read-only", "and changes nothing")

-- the agent does not lift it from its own shell
for _, cmd in ipairs({ "boggart thread mode " .. row.id .. " --sandbox process",
                       "env -i ./boggart thread mode x '--sandbox'=process", "sh -c 'cd /; boggart thread mode x --sandbox workspace-write'" }) do
  local v, vwhy = require("perm").guard("bash", { command = cmd }, { mode = "auto", approve_all = true })
  ck(v == "deny" and tostring(vwhy):find("changes a thread's sandbox", 1, true), "refused: " .. cmd .. ": " .. tostring(v) .. " " .. tostring(vwhy))
end
ck(require("perm").guard("bash", { command = "boggart thread mode x; boggart thread new --sandbox read-only" }, { mode = "auto", approve_all = true })
  ~= "deny", "it may read the mode, and open a thread that is held")

-- ---- resumed outside the serve ------------------------------------------------
TM.hold_session(sid)
eq(mode(), "read-only/" .. loose.network, "a thread's conversation resumed by --resume keeps its sandbox")
local other = bog.store.sess_create("other", "m", nil)
local SE = require("sessionend")
ck(SE.switch(other, function() return true end), "another session is opened")
eq(mode(), "workspace-write/allow", "which has the process's")
SE.switch(sid, function() return false end)
eq(mode(), "workspace-write/allow", "one that did not open changes nothing")
SE.switch(sid, function() return true end)
eq(mode(), "read-only/allow", "/resume of the thread's holds it too")
SE.leave("new")
eq(mode(), "workspace-write/allow", "a new session does not")
-- a swarm that was cut off, gone on with by `boggart swarm --resume`
bog.session = bog.session or bog.new_session()
bog.store.thread_save(sid, { spec = { agent = "coordinator" }, messages = { { role = "user", content = "go" } } })
bog.store.thread_set_status(sid, "interrupted")
local coord, cwhy = require("swarmresume").open(sid, {})
ck(coord, "the thread's swarm is resumed: " .. tostring(cwhy))
eq(mode(), "read-only/allow", "in the thread's sandbox")
eq(coord and coord.sandbox_floor and coord.sandbox_floor.mode, "read-only", "as its coordinator is, and so the agents it starts")
TM.hold_session(nil)

jail.backend = real_backend
jail.set(nil)
bog.tools.registry.probe_sb = nil
sys.rmtree(bog.userdir)
io.write(string.format("thread_sandbox: %d passed, %d failed\n", passed, failed))
os.exit(failed == 0 and 0 or 1)
