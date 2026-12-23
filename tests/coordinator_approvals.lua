-- coordinator_approvals.lua -- children whose permission chain holds an
-- interactive approver or policy scopes run their turns on worker actors, and
-- their asks cross to the main thread as messages (actors-and-bus Phase 4;
-- BSWARM-83).
--
-- In the TUI every spawned child's chain carries an approver (bog.approve,
-- the approval bar), and a host can put policy scopes in the permission
-- state. Neither has a plain form, so invoke.portable refused such chains and
-- those children stayed on the main thread, which is what kept the
-- no-turn-on-main guard from defaulting on. Here, with api.agent_free_main on
-- (a turn on main is refused): a child with an approver runs on an actor; a
-- tool its state asks for is sent back to main, where the child's own
-- approver answers it (parking first, as the approval bar does) and the
-- answer decides the call on the actor, a yes and a no with its reason. A
-- child under policy scopes runs on an actor too: the scopes are compiled
-- again there, so a capability they deny is refused and an approval they
-- demand is asked on main.
-- Run: boggart --eval tests/coordinator_approvals.lua
local passed, failed = 0, 0
local function ok(c, n) if c then passed = passed + 1 else failed = failed + 1; io.write("  FAIL: ", n, "\n") end end

if not bog.db then bog.store.open() end
swarm.attach(bog.db)
bog.sched = require("sched")
bog.skills = require("skills")
bog.agents = require("agents")
bog.thread = require("thread")
bog.tools_swarm = require("tools_swarm")
bog.tools_swarm.register()
auth.set("api_key", "test-key")
local perm = require("perm")
local invoke = require("invoke")
perm.state().mode = "auto"

-- Two fixture tools, registered on main (so the child is offered them) and
-- again on the actor by its setup (a worker state has only the built-ins).
local TOOLS = [=[
bog.tools.register("probe", { description = "fixture", effect = "read",
  input_schema = { type = "object", properties = { tag = { type = "string" } } },
  run = function(input)
    if input and input.tag == "who" then
      local a = require("invoke").approval()
      return "APPROVED-BY " .. tostring(a and a.kind) .. "/" .. tostring(a and a.actor)
    end
    return "PROBE-RAN " .. tostring(input and input.tag)
  end })
bog.tools.register("forbidden", { description = "fixture", effect = "read",
  input_schema = { type = "object" },
  run = function() return "FORBIDDEN-RAN" end })
]=]
assert(load(TOOLS))()

-- The child's model, on its actor: calls each tool the task names in turn
-- ("call:<tool>:<json input>"), then reports where it ran and every result.
local CHILD = TOOLS .. [=[
local json = require("json")
local round = 0
return {
  stream = function(body, sink)
    round = round + 1
    local first = body.messages[1] and body.messages[1].content
    if type(first) == "table" then first = first[1] and first[1].text end
    local calls = {}
    for name, input in tostring(first):gmatch("call:([%w_]+):(%b{})") do
      calls[#calls + 1] = { name = name, input = json.decode(input) }
    end
    local c = calls[round]
    if c then
      return { role = "assistant", content = { { type = "tool_use", id = "c" .. round,
        name = c.name, input = c.input } } }, "tool_use"
    end
    local w = rawget(_G, "worker")
    local where = (type(w) == "table" and w.stopped ~= nil) and "on-actor" or "on-main"
    local seen = {}
    for _, m in ipairs(body.messages) do
      for _, b in ipairs(type(m.content) == "table" and m.content or {}) do
        if b.type == "tool_result" then
          seen[#seen + 1] = "[" .. (type(b.content) == "string" and b.content or json.encode(b.content)) .. "]"
        end
      end
    end
    local text = string.format("child %s seen=%s", where, table.concat(seen, ""))
    if sink then sink(text) end
    return { role = "assistant", content = { { type = "text", text = text } },
      usage = { input_tokens = 1, output_tokens = 1 } }, "end_turn"
  end,
}
]=]

-- The interactive approver, as the TUI installs it: each ask is recorded with
-- where it ran, parks for a few sweeps the way the approval bar does, then
-- says yes unless the call's tag is "no".
local asks = {}
bog.approve = function(name, input, agent_id)
  local a = { name = name, tag = input and input.tag, agent = agent_id,
    on_main = bog.api.on_main_thread(), parked = 0 }
  asks[#asks + 1] = a
  if coroutine.isyieldable() then
    for _ = 1, 3 do coroutine.yield("approve"); a.parked = a.parked + 1 end
  end
  if a.tag == "who" then return true, nil, { kind = "person", actor = "alice" } end
  if a.tag == "no" then return false, "the reviewer said no to " .. name end
  return true
end

local function run_child(p)
  local rec = bog.thread.new_agent(p, nil)
  bog.sched.add(rec.id, coroutine.create(function() bog.thread._run(rec, p.task) end))
  bog.sched.run()
  return rec, rec.answer_text or ""
end

bog.api.agent_free_main = true
bog.thread.child_actors = true
bog.thread.child_actor_setup = CHILD
local main0 = bog.api.main_turns

-- ---- a child with an interactive approver -------------------------------------
perm.state().tool_policy = { probe = "ask" }
local probe_rec = bog.thread.new_agent({ task = "x" }, nil)
ok(invoke.approver(probe_rec.opts.invocation_context) ~= nil, "the child's chain holds an approver")
ok(bog.thread.on_actor(probe_rec) == true, "a child with an interactive approver is placed on an actor")
bog.thread.live_recs[probe_rec.id] = nil

local rec, out = run_child({ task = 'call:probe:{"tag":"yes"} call:probe:{"tag":"no"}' })
ok(out:find("child on-actor", 1, true), "its turn ran on a worker actor (" .. out .. ")")
ok(#asks == 2, "both asks reached the approver (" .. #asks .. ")")
ok(asks[1] and asks[1].on_main, "the approver ran on the main thread")
ok(asks[1] and asks[1].agent == rec.id, "as the child (" .. tostring(asks[1] and asks[1].agent) .. ")")
ok(asks[1] and asks[1].parked == 3, "and could park while it waited for an answer")
ok(out:find("[PROBE-RAN yes]", 1, true), "the approved call ran on the actor")
ok(not out:find("PROBE-RAN no", 1, true), "the refused call did not run")
ok(out:find("the reviewer said no to probe", 1, true), "the refusal's reason reached the child")
ok(bog.api.main_turns == main0, "no agent turn started on the main thread")
-- who said yes on main reaches the tool on the actor (BBENCH-19 P4)
local _, wout = run_child({ task = 'call:probe:{"tag":"who"}' })
ok(wout:find("[APPROVED-BY person/alice]", 1, true), "the tool on the actor sees who approved it (" .. wout .. ")")
perm.state().tool_policy = {}

-- ---- a child under policy scopes ----------------------------------------------
asks = {}
perm.state().policy_scopes = {
  { id = "lock", revision = 1, capabilities = { allow = { "*" }, deny = { "forbidden" } } },
  { id = "review", revision = 1, capabilities = { allow = { "*" } }, approval = true },
}
local prec = bog.thread.new_agent({ task = "x" }, nil)
ok(bog.thread.on_actor(prec) == true, "a child under policy scopes is placed on an actor")
local chain = invoke.portable(prec.opts.invocation_context, { approver = true }) or {}
local scoped = false
for _, link in ipairs(chain) do if link.state and link.state.policy_scopes then scoped = true end end
ok(scoped, "its scopes cross as plain data")
bog.thread.live_recs[prec.id] = nil
local _, pout = run_child({ task = 'call:forbidden:{} call:probe:{"tag":"scoped"}' })
ok(pout:find("child on-actor", 1, true), "the scoped child ran on an actor (" .. pout .. ")")
ok(not pout:find("FORBIDDEN-RAN", 1, true), "a capability the scopes deny was refused there")
ok(pout:find("seen=[Tool error: [permission_error]", 1, true), "as a permission error (" .. pout .. ")")
ok(pout:find("[PROBE-RAN scoped]", 1, true), "an allowed capability ran")
ok(#asks == 1 and asks[1].name == "probe", "the approval a scope demands was asked on main ("
  .. #asks .. ")")
perm.state().policy_scopes = nil
ok(bog.api.main_turns == main0, "no agent turn started on the main thread")

-- ---- without the approver option a chain with an approver still says no -------
local nrec = bog.thread.new_agent({ task = "x" }, nil)
ok(invoke.portable(nrec.opts.invocation_context) == nil,
  "portable without an approver to answer asks refuses an approver link")
bog.thread.live_recs[nrec.id] = nil

bog.approve = nil
bog.api.agent_free_main = false
bog.thread.child_actors = false
bog.thread.child_actor_setup = nil
io.write(string.format("coordinator_approvals: %d passed, %d failed\n", passed, failed))
if failed > 0 then os.exit(1) end
