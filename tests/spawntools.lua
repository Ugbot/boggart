-- tests/spawntools.lua -- which tools a spawned child is offered.
--
-- Every agent gets the `comms` skill so it can talk on the bus. That grant must
-- ADD the bus tools, never narrow: a plain `spawn` (no agent, no skills) used to
-- end up with only send/publish/subscribe/inbox, because the implicit comms
-- grant made the child's allow set non-empty and a non-empty allow set offers
-- only what it names. A delegated child that cannot read, write or run anything
-- is useless. Skills that grant tools still narrow, exactly as before.
--
-- Fully offline: every model call goes through a scripted transport
-- (opts.stream), and each request's tool names are recorded.
-- Run: boggart --eval tests/spawntools.lua
local json = require("json")
-- This suite is about skill scoping (what a child may use), measured on the
-- tools each request offers; live per-turn selection (lua/toolsearch.lua) would
-- make that offer depend on each agent's own message, so it is off here.
require("toolsearch").mode = function() return false end

local fails = 0
local function ck(cond, msg) if not cond then fails = fails + 1; io.write("  FAIL: ", msg, "\n") end end

bog.userdir = os.tmpname() .. "_boggart_spawntools_test"
sys.mkdir_p(bog.userdir)
if bog.db then bog.db:close() end
bog.db = nil
bog.store.open()
swarm.attach(bog.db)

bog.sched = require("sched")
bog.skills = require("skills")
bog.agents = require("agents")
bog.thread = require("thread")
bog.tools_swarm = require("tools_swarm")
bog.tools_swarm.register()
bog.thread.max_agents = 8

-- No dispatch, and approve every gated call: this is about the offered tool set,
-- not the permission gate (spawning a named agent asks for approval).
if bog.dispatch and bog.dispatch.set_enabled then pcall(bog.dispatch.set_enabled, false) end
local real_approve = bog.approve
bog.approve = function() return true end

local function tool_names(body)
  local out = {}
  for _, t in ipairs((body and body.tools) or {}) do
    out[#out + 1] = t.name or (t["function"] and t["function"].name)
  end
  return out
end
local function set_of(list) local s = {} for _, n in ipairs(list) do s[n] = true end return s end
local function sorted(list) local c = {} for i, n in ipairs(list) do c[i] = n end table.sort(c) return c end
local function same(a, b) return table.concat(sorted(a), ",") == table.concat(sorted(b), ",") end

-- ---- scripted transport ----------------------------------------------------
-- first_tools[agent id] = tool names offered on that agent's FIRST request.
local first_tools = {}
local script = {} -- [agent id] = list of replies, consumed in order
local function scripted(sess_id)
  return function(body, sink)
    if not first_tools[sess_id] then first_tools[sess_id] = tool_names(body) end
    local q = script[sess_id]
    local reply = q and table.remove(q, 1)
    if reply then return reply, reply.stop end
    if sink then sink("done") end
    return { role = "assistant", content = { { type = "text", text = "done" } },
             usage = { output_tokens = 1 } }, "end_turn"
  end
end
local function tool_use(id, name, input)
  return { role = "assistant", stop = "tool_use",
           content = { { type = "tool_use", id = id, name = name, input = input } },
           usage = { output_tokens = 1 } }
end

-- Every agent built by the thread layer (root and children) talks to the script.
local real_opts = bog.thread.agent_opts
bog.thread.agent_opts = function(rec)
  local o = real_opts(rec)
  o.stream = scripted(rec.id)
  return o
end

-- ---- the coordinator: a skill-less session agent ---------------------------
local sess = { id = bog.store.thread_create{ title = "root", model = "mock", status = "running" },
               model = "mock", messages = {}, max_tokens = 1000 }
local root = bog.thread.session_agent(sess, {})
root.may_spawn = true

-- Its turn spawns three children through the real `spawn` tool:
--   plain       -- no agent, no skills
--   narrow      -- skills = { "data" } (grants sql, kv)
--   critic      -- agent = "critic" (spec skills: core, code_review)
script[root.id] = {
  tool_use("t1", "spawn", { task = "plain child task" }),
  tool_use("t2", "spawn", { task = "narrow child task", skills = { "data" } }),
  tool_use("t3", "spawn", { task = "critic child task", agent = "critic" }),
}
local spawned, recs = {}, {}
local real_spawn = bog.thread.spawn
bog.thread.spawn = function(p)
  local id = real_spawn(p)
  spawned[#spawned + 1] = id
  recs[id] = bog.thread.live_recs[id]
  return id
end

local _, stop = bog.api.run_on(sess, "delegate", nil, root.opts)
ck(stop == "end_turn", "coordinator turn completed via the script (stop=" .. tostring(stop) .. ")")
ck(#spawned == 3, "coordinator spawned three children (got " .. #spawned .. ")")
bog.sched.run()

local parent = first_tools[root.id] or {}
local plain = first_tools[spawned[1]] or {}
local narrow = first_tools[spawned[2]] or {}
local critic = first_tools[spawned[3]] or {}
local comms = { "send", "publish", "subscribe", "inbox" }

-- Parent sanity: the skill-less root is offered the whole registry (less
-- tool_search, which is only offered when something is deferred behind it).
ck(same(parent, (function() local t = {} for _, s in ipairs(bog.tools.schemas()) do if s.name ~= "tool_search" then t[#t + 1] = s.name end end return t end)()),
  "skill-less coordinator is offered bog.tools.schemas()")

-- 1. A plain child sees the parent's tools (plus comms, which the parent has).
local want = {}
for _, n in ipairs(parent) do want[#want + 1] = n end
local pset = set_of(parent)
for _, n in ipairs(comms) do if not pset[n] then want[#want + 1] = n end end
ck(table.concat(plain, ",") == table.concat(want, ","),
  "plain child is offered exactly the parent's tools (+comms)\n    parent: "
  .. table.concat(parent, ",") .. "\n    child:  " .. table.concat(plain, ","))
local cset = set_of(plain)
for _, n in ipairs({ "read", "write", "edit", "bash" }) do
  ck(cset[n], "plain child is offered `" .. n .. "`")
end
for _, n in ipairs(comms) do ck(cset[n], "plain child is offered comms `" .. n .. "`") end

-- 2. A child whose skills grant tools is narrowed to them plus comms.
ck(same(narrow, { "sql", "kv", "send", "publish", "subscribe", "inbox" }),
  "skills={data} child is narrowed to sql,kv + comms (got " .. table.concat(sorted(narrow), ",") .. ")")

-- 3. An agent spec with skills keeps its narrowing.
local _, callow = bog.skills.resolve({ "core", "code_review", "comms" })
local cwant = {}
for _, s in ipairs(bog.tools.schemas_for(callow)) do cwant[#cwant + 1] = s.name end
ck(#critic > 0 and same(critic, cwant),
  "critic child is narrowed to its spec's skills + comms (got " .. table.concat(sorted(critic), ",") .. ")")
ck(not set_of(critic).sql and #critic < #parent, "critic child is narrower than the parent")

-- 4. The allow set also gates execution (invoke.context), so check the record:
--    a plain child is unrestricted, a narrowed one is not.
local plain_rec, narrow_rec = recs[spawned[1]], recs[spawned[2]]
ck(plain_rec and (not plain_rec.allow or next(plain_rec.allow) == nil),
  "plain child's allow set is unrestricted")
ck(narrow_rec and narrow_rec.allow and narrow_rec.allow.sql and narrow_rec.allow.send
  and not narrow_rec.allow.read, "narrow child's allow set is data + comms only")

-- 5. The exit contract's verify judges by exit code or a structured verdict,
--    never by a "FAIL" substring (BRAIN-44). A stub verify tool returns canned
--    output; each case spawns one child with verify = that tool and records the
--    child's exit (verified, reason) and how many attempts the verify ran.
local verify_out, verify_calls, exits = nil, {}, {}
bog.tools.register("stub_verify", {
  description = "test verifier: returns canned output",
  effect = "read", -- a verifier looks; undeclared it would ask in smart mode
  input_schema = { type = "object", properties = {} },
  run = function()
    verify_calls[#verify_calls + 1] = true
    return verify_out
  end,
})
local real_exit = bog.telemetry and bog.telemetry.agent_exit
bog.telemetry = bog.telemetry or {}
bog.telemetry.agent_exit = function(ids, e) exits[ids.agent_id] = e end
local function verify_case(out)
  verify_out, verify_calls = out, {}
  local id = real_spawn({ task = "verify case", verify = "stub_verify" })
  bog.sched.run()
  local e = exits[id] or {}
  return e.verified, e.reason, #verify_calls
end
local cases = {
  { "[exit=0]\n100% tests passed, 0 tests failed out of 271", true },
  { "[exit=8]\nThe following tests FAILED:\n\t 12 - swarm (Failed)", false, "exit=8" },
  { "[exit=0]\nlog line mentioning Tool error", true },
  { "VERDICT: ISSUE missing null check", false, "VERDICT: ISSUE" },
  { "VERDICT: OK", true },
  { "Tool error: [validation_error] x", false, "validation_error" },
  { { ok = false, reason = "x marks the spot" }, false, "x marks the spot" },
  { { ok = true }, true },
}
for _, c in ipairs(cases) do
  local out, want, must = c[1], c[2], c[3]
  local label = type(out) == "table" and ("{ok=" .. tostring(out.ok) .. "}") or ("'" .. out:gsub("\n", "\\n") .. "'")
  local verified, reason, attempts = verify_case(out)
  ck(verified == want, "verify " .. label .. " -> verified=" .. tostring(want)
    .. " (got " .. tostring(verified) .. ", reason " .. tostring(reason) .. ")")
  if want then
    ck(attempts == 1, "verify " .. label .. " passes on the first attempt (ran " .. attempts .. ")")
  else
    ck(type(reason) == "string" and reason:find("^verify failed"),
      "verify " .. label .. " reason starts 'verify failed' (got " .. tostring(reason) .. ")")
    ck(type(reason) == "string" and reason:find(must, 1, true),
      "verify " .. label .. " reason names '" .. must .. "' (got " .. tostring(reason) .. ")")
  end
end
-- 5b. verify = {tool, args} still names a tool; verify = {cmd, cwd} is a
--     command, judged by its exit status, run where cwd says and admitted as a
--     bash call of the agent that spawned the child.
do
  local perm, invoke = require("perm"), require("invoke")
  local pst = perm.state()
  local headless = pst.headless
  pst.headless = "allow"
  local dir = bog.userdir .. "/verify_dir"
  local empty = bog.userdir .. "/verify_empty"
  sys.mkdir_p(dir); sys.mkdir_p(empty)
  local function verify_with(v, context)
    local id
    local function go() id = real_spawn({ task = "verify case", verify = v }) end
    if context then invoke.with_context(context, go) else go() end
    bog.sched.run()
    local e = exits[id] or {}
    return e.verified, tostring(e.reason)
  end
  verify_out = { ok = true }
  ck(verify_with({ tool = "stub_verify", args = {} }) == true, "verify {tool, args} still runs the tool")
  local yes, why = verify_with({ cmd = 'sh -c "exit 0"' })
  ck(yes == true, "verify {cmd}: exit 0 passes (" .. why .. ")")
  yes, why = verify_with({ cmd = 'sh -c "exit 3"' })
  ck(yes == false and why:find("exit=3", 1, true), "verify {cmd}: a failing command fails with its status (" .. why .. ")")
  yes, why = verify_with({ cmd = "pwd > here", cwd = dir })
  ck(yes == true and sys.stat(dir .. "/here") ~= nil, "verify {cmd, cwd}: the command runs in cwd (" .. why .. ")")
  yes, why = verify_with({ cmd = "auto", cwd = empty })
  ck(yes == false and why:find("unverified", 1, true), "verify {cmd = 'auto'} with no known test command says so (" .. why .. ")")
  -- the spawning agent may not run bash: its verify may not either
  local denied = invoke.context({ state = { mode = "auto", tool_policy = { bash = "deny" } } })
  yes, why = verify_with({ cmd = "touch ran", cwd = dir }, denied)
  ck(yes == false and why:find("verify denied", 1, true), "verify {cmd}: denied where the spawner's bash is (" .. why .. ")")
  ck(sys.stat(dir .. "/ran") == nil, "and the command never runs")
  -- through the spawn tool: a malformed command is refused before any child
  local bad = bog.tools_swarm.defs and bog.tools_swarm.defs.spawn or bog.tools.registry.spawn
  ck(tostring(bad.run({ task = "x", verify = { cmd = " " } })):find("validation_error", 1, true), "the spawn tool refuses an empty verify.cmd")
  pst.headless = headless
end
bog.telemetry.agent_exit = real_exit
bog.tools.registry.stub_verify = nil

-- 6. The OS jail mode only narrows down the tree (BSWARM-36): a child of a
--    read-only agent that asks for "off" is still read-only, and its commands
--    see read-only when they ask the jail.
local seen_mode = {}
bog.tools.register("probe_sandbox", {
  description = "test: the jail mode this agent's commands would run under",
  effect = "read",
  input_schema = { type = "object", properties = {} },
  run = function()
    local s = require("jail").settings()
    seen_mode[bog.sched.current()] = s and s.mode or "?"
    return tostring(s and s.mode)
  end,
})
local grandkids = {}
bog.thread.spawn = function(p)
  local id = real_spawn(p)
  grandkids[#grandkids + 1] = id
  script[id] = { tool_use("p1", "probe_sandbox", {}) }
  return id
end
local ro_parent = real_spawn({ task = "read-only parent", sandbox = "read-only" })
ck(bog.thread.live_recs[ro_parent] and bog.thread.live_recs[ro_parent].sandbox == "read-only",
  "spawn{sandbox='read-only'} records read-only")
script[ro_parent] = { tool_use("s1", "spawn", { task = "child asking for off", sandbox = "off" }),
                      tool_use("p0", "probe_sandbox", {}) }
bog.sched.run()
local child = grandkids[1]
ck(child ~= nil, "the read-only parent spawned a child")
ck(child and seen_mode[child] == "read-only",
  "a child of a read-only parent asking 'off' stays read-only (its commands see " .. tostring(child and seen_mode[child]) .. ")")
ck(seen_mode[ro_parent] == "read-only", "the parent's own commands are read-only (" .. tostring(seen_mode[ro_parent]) .. ")")
local okbad, bad = pcall(real_spawn, { task = "typo", sandbox = "read_only" })
ck(not okbad and tostring(bad):find("unknown mode", 1, true), "an unknown sandbox mode refuses the spawn")
ck(require("thread").child_sandbox({ sandbox = "workspace-write" }, "read-only") == "read-only",
  "a child may narrow its parent's workspace-write to read-only")
bog.tools.registry.probe_sandbox = nil

bog.thread.agent_opts = real_opts
bog.thread.spawn = real_spawn
bog.approve = real_approve

if fails == 0 then
  io.write("ok  spawntools: plain children get the full registry; skills still narrow; verify judges by exit code\n")
else
  io.write(string.format("FAILED: %d assertion(s)\n", fails)); os.exit(1)
end
