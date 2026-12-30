-- coordinator_offmain.lua -- more agent turns off the main thread
-- (actors-and-bus Phase 4; BSWARM-83):
--
--   * swarm mode's coordinator (swarmmode.run_turn) runs its turn on a worker
--     actor through workers.coordinator, and its spawn still parents the child
--     under the coordinator, so the fleet verdict counts it;
--   * a child whose permission chain has no plain form (a follow hook, a
--     code-mode floor, a quota ledger: invoke.main_gated) runs its model loop
--     on an actor, and each tool call comes back to main to be admitted and
--     run under its full context: the follow hook is re-read per call (a
--     mid-turn revocation binds the next call), the code-mode floor refuses;
--   * an ask on an actor with no approver reaches main's approval providers
--     (perm.add_provider), a yes and a no with its reason, before the
--     headless policy, as they stand at each ask (one registered mid-turn
--     takes the next ask; one removed is no longer asked).
-- Before this, all three ran their turn on main, which api.agent_free_main
-- (on here) refuses, or (providers) fell to the actor's headless policy.
-- Run: boggart --eval tests/coordinator_offmain.lua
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

-- A fixture tool that says where it ran, registered on main and on the actor.
local TOOLS = [=[
bog.tools.register("probe", { description = "fixture", effect = "read",
  input_schema = { type = "object", properties = { tag = { type = "string" } } },
  run = function(input)
    local w = rawget(_G, "worker")
    local where = (type(w) == "table" and w.stopped ~= nil) and "actor" or "main"
    if input and input.tag == "who" then
      local a = require("invoke").approval()
      return "APPROVED-BY " .. tostring(a and a.kind) .. "/" .. tostring(a and a.name)
    end
    return "PROBE-RAN " .. tostring(input and input.tag) .. " " .. where
  end })
]=]
assert(load(TOOLS))()

-- The model, on its actor: calls each tool the task names in turn
-- ("call:<tool>:<json input>"), then reports where it ran and every result.
local MODEL = TOOLS .. [=[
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
    local text = string.format("model %s seen=%s", where, table.concat(seen, ""))
    if sink then sink(text) end
    return { role = "assistant", content = { { type = "text", text = text } },
      usage = { input_tokens = 1, output_tokens = 1 } }, "end_turn"
  end,
}
]=]

local function run_child(p, ctx)
  local rec
  if ctx then
    rec = invoke.with_context(ctx, function() return bog.thread.new_agent(p, nil) end)
  else
    rec = bog.thread.new_agent(p, nil)
  end
  bog.sched.add(rec.id, coroutine.create(function() bog.thread._run(rec, p.task) end))
  bog.sched.run()
  return rec, rec.answer_text or ""
end

bog.approve = nil
bog.api.agent_free_main = true
bog.thread.child_actors = true
bog.thread.child_actor_setup = MODEL
local main0 = bog.api.main_turns

-- ---- a follow hook: main-gated, re-read at every call ------------------------
local follows = 0
local live = { mode = "auto", approve_all = false, rules = {}, tool_policy = {} }
local follow_ctx = invoke.context({ state = live, follow = function()
  follows = follows + 1
  local cur = {}
  for k, v in pairs(live) do cur[k] = v end
  -- revoked once the first call has been admitted: the next call must see it
  if follows > 1 then cur.tool_policy = { probe = "deny" } end
  return cur
end }, nil)
ok(invoke.portable(follow_ctx, { approver = true }) == nil, "a follow hook has no plain form")
ok(invoke.main_gated(follow_ctx) == true, "so its chain is main-gated")
local frec = invoke.with_context(follow_ctx, function() return bog.thread.new_agent({ task = "x" }, nil) end)
ok(bog.thread.on_actor(frec) == true, "a child under a follow hook is placed on an actor")
bog.thread.live_recs[frec.id] = nil
local _, fout = run_child({ task = 'call:probe:{"tag":"one"} call:probe:{"tag":"two"}' }, follow_ctx)
ok(fout:find("model on-actor", 1, true), "its model loop ran on a worker actor (" .. fout .. ")")
ok(fout:find("[PROBE-RAN one main]", 1, true), "its tool was admitted and run on main")
ok(follows >= 2, "the follow hook was read at each admission (" .. follows .. ")")
ok(not fout:find("PROBE-RAN two", 1, true), "a revocation after the first call bound the second")
ok(fout:find("[Tool error: [permission_error]", 1, true), "as a permission error")
ok(bog.api.main_turns == main0, "no agent turn started on the main thread")

-- ---- a code-mode floor: main-gated, refuses what code mode refuses ----------
local cm = invoke.code_mode_context(nil)
ok(invoke.main_gated(cm) == true, "a code-mode floor is main-gated")
local _, cout = run_child({ task = 'call:bash:{"command":"echo SHOULD-NOT-RUN"} call:probe:{"tag":"cm"}' }, cm)
ok(cout:find("model on-actor", 1, true), "the code-mode child ran on an actor (" .. cout .. ")")
ok(cout:find("code mode: bash", 1, true), "bash was refused by the floor")
ok(not cout:find("SHOULD-NOT-RUN\n", 1, true), "and did not run")
ok(cout:find("[PROBE-RAN cm main]", 1, true), "an allowed tool ran on main")

-- ---- a quota ledger is main-gated too; a failed link is not -----------------
ok(invoke.main_gated(invoke.context({ state = { mode = "auto" }, ledger = {} }, nil)) == true,
  "a ledger link is main-gated")
ok(invoke.main_gated(invoke.context({ state = { mode = "auto" } }, nil)) == false,
  "a plain chain is not (it crosses whole)")

-- ---- approval providers answer an actor's asks -------------------------------
local pasks = {}
perm.add_provider("test-reviewer", { on_ask = function(rec)
  pasks[#pasks + 1] = { tag = rec.input and rec.input.tag, on_main = bog.api.on_main_thread() }
  if rec.input and rec.input.tag == "no" then return { decision = "reject", reason = "reviewer said no" } end
  return "approve"
end })
perm.state().tool_policy = { probe = "ask" }
perm.state().headless = "deny"
local _, aout = run_child({ task = 'call:probe:{"tag":"yes"} call:probe:{"tag":"no"}' })
ok(aout:find("model on-actor", 1, true), "the child ran on an actor (" .. aout .. ")")
ok(#pasks == 2, "both asks reached main's provider (" .. #pasks .. ")")
ok(pasks[1] and pasks[1].on_main, "the provider ran on the main thread")
ok(aout:find("[PROBE-RAN yes actor]", 1, true), "the approved call ran on the actor")
ok(not aout:find("PROBE-RAN no", 1, true), "the refused one did not run")
ok(aout:find("reviewer said no", 1, true), "and its reason reached the child")
local _, wout = run_child({ task = 'call:probe:{"tag":"who"}' })
ok(wout:find("[APPROVED-BY provider/test-reviewer]", 1, true),
  "the tool on the actor sees main's provider, not the relay (" .. wout .. ")")
perm.remove_provider("test-reviewer")

-- with no provider the headless policy decides on the actor, as before
local _, hout = run_child({ task = 'call:probe:{"tag":"headless"}' })
ok(not hout:find("PROBE-RAN headless", 1, true), "no provider: headless deny refused the ask (" .. hout .. ")")
-- Providers are looked up per ask, not when the turn starts: one registered
-- by a tool mid-turn (on main) takes the next ask, and once it is removed the
-- ask after that falls to the headless policy again.
local late = {}
local function reviewer_tool(name, fn)
  bog.tools.register(name, { description = "fixture", effect = "read",
    input_schema = { type = "object", properties = {} }, run = fn })
end
reviewer_tool("mcp__fixture__add_reviewer", function()
  perm.add_provider("late-reviewer", { on_ask = function(rec)
    late[#late + 1] = rec.input and rec.input.tag
    return "approve"
  end })
  return "reviewer added"
end)
reviewer_tool("mcp__fixture__drop_reviewer", function()
  perm.remove_provider("late-reviewer")
  return "reviewer removed"
end)
local _, lout = run_child({ task = 'call:probe:{"tag":"before"} call:mcp__fixture__add_reviewer:{} '
  .. 'call:probe:{"tag":"during"} call:mcp__fixture__drop_reviewer:{} call:probe:{"tag":"after"}' })
ok(lout:find("model on-actor", 1, true), "the late-provider child ran on an actor (" .. lout .. ")")
ok(lout:find("[reviewer added]", 1, true), "the reviewer was registered mid-turn on main")
ok(not lout:find("PROBE-RAN before", 1, true), "before it: headless deny refused")
ok(lout:find("[PROBE-RAN during actor]", 1, true), "a provider added mid-turn approved the next ask")
ok(#late == 1 and late[1] == "during", "only the ask made while it was registered reached it ("
  .. table.concat(late, ",") .. ")")
ok(not lout:find("PROBE-RAN after", 1, true), "once removed, headless deny decided again")
bog.tools.registry["mcp__fixture__add_reviewer"] = nil
bog.tools.registry["mcp__fixture__drop_reviewer"] = nil
perm.state().tool_policy = {}
perm.state().headless = nil

-- ---- main's tool:authorize handlers bind a call on an actor ------------------
-- A policy an extension registers here sees each call an actor makes, once,
-- under the child's session, and its no (or its failure) refuses the call.
local asked = {}
local function policy(_, ev)
  local tag = ev.input and ev.input.tag
  asked[#asked + 1] = { name = ev.name, tag = tag, session = ev.session, on_main = bog.api.on_main_thread() }
  if tag == "veto" then return { deny = true, reason = "house rule 7" } end
  if tag == "raise" then error("broken policy") end
end
local authz = bog.events.on("tool:authorize", policy)
local arec, zout = run_child({ task = 'call:probe:{"tag":"fine"} call:probe:{"tag":"veto"} call:probe:{"tag":"raise"}' })
ok(zout:find("[PROBE-RAN fine actor]", 1, true), "a call the handler lets through runs on the actor (" .. zout .. ")")
ok(not zout:find("PROBE-RAN veto", 1, true), "a call the handler denies does not run")
ok(zout:find("house rule 7", 1, true), "and the child is told why")
ok(not zout:find("PROBE-RAN raise", 1, true), "a handler that fails refuses the call")
ok(#asked == 3 and asked[1].name == "probe" and asked[1].on_main,
  "the handler was asked once per call, on main (" .. #asked .. ")")
ok(asked[1] and tostring(asked[1].session) == tostring(arec.id),
  "under the child's session (" .. tostring(asked[1] and asked[1].session) .. ")")
-- a tool that runs on main is admitted there, and is still asked about once
asked = {}
bog.tools.register("mcp__fixture__there", { description = "fixture", effect = "read",
  input_schema = { type = "object", properties = {} }, run = function() return "ran there" end })
local _, tout = run_child({ task = 'call:mcp__fixture__there:{}' })
ok(tout:find("[ran there]", 1, true) and #asked == 1, "a main-thread tool is asked about once ("
  .. #asked .. ", " .. tout .. ")")
bog.tools.registry["mcp__fixture__there"] = nil
bog.events.off(authz)
local _, uout = run_child({ task = 'call:probe:{"tag":"veto"}' })
ok(uout:find("[PROBE-RAN veto actor]", 1, true), "once the handler is removed the call runs (" .. uout .. ")")

-- ---- and a call on a pool worker (workers.map, workers.agents, workers.jobs) --
do
  local W = require("workers")
  local POOLED = [[
    if not bog.db then bog.store.open() end   -- as workers.agents does: a call's evidence goes there
    bog.tools.register("pooled", { description = "fixture", effect = "read",
      input_schema = { type = "object", properties = {} },
      run = function(i) return "POOL-RAN " .. tostring(i.tag) end })
    return function(tag) return bog.tools.run("pooled", { tag = tag }) end
  ]]
  asked = {}
  authz = bog.events.on("tool:authorize", policy)
  local function judged(how, got)
    ok(got[1] == "POOL-RAN fine", how .. ": a call the handler lets through runs (" .. tostring(got[1]) .. ")")
    ok(tostring(got[2]):find("house rule 7", 1, true), how .. ": one it denies does not (" .. tostring(got[2]) .. ")")
    ok(tostring(got[3]):find("permission_error", 1, true), how .. ": nor one it fails on (" .. tostring(got[3]) .. ")")
    ok(#asked == 3 and asked[1].on_main and asked[1].name == "pooled", how .. ": asked once per call, on main (" .. #asked .. ")")
    asked = {}
  end
  local tags = { "fine", "veto", "raise" }
  local owner = bog.session
  bog.session = { id = 7171, messages = {} }
  judged("map", (W.map(POOLED, tags, { slots = 2 })))
  W.map(POOLED, { "fine" })
  ok(asked[1] and asked[1].session == 7171, "under the id of the session that started the batch")
  bog.session, asked = owner, {}
  local on_sched
  bog.sched.add(-7171, coroutine.create(function() on_sched = W.map(POOLED, tags, { slots = 3 }) end))
  bog.sched.run()
  judged("map on the scheduler", on_sched or {})

  local pool = W.jobs({ slots = 2 })
  local js = {}
  for i, tag in ipairs(tags) do js[i] = pool:submit(POOLED, tag) end
  ok(pool:wait_all(60), "the jobs finished")
  local got = {}
  for i, j in ipairs(js) do local _, v = j:result(); got[i] = v end
  judged("jobs", got)
  pool:close()
  -- one worker, and more wake-ups than its ring holds while it waits for main
  pool = W.jobs({ slots = 1 })
  for _ = 1, 1500 do pool:submit(POOLED, "fine") end
  ok(pool:wait_all(120), "answers reach a worker whose ring is full (" .. pool:stats().completed .. " of 1500)")
  -- a stop while main has not answered refuses the call and joins
  pool:submit(POOLED, "fine")
  require("uv").sleep(50)
  pool:close()
  ok(pool:stats().slots == 1, "closing a pool with a question out does not hang")

  bog.events.off(authz)
  ok((W.map(POOLED, { "veto" }))[1] == "POOL-RAN veto", "with no handler the pool's calls run")
end

-- ---- swarm mode's coordinator turn on an actor -------------------------------
local swarmmode = require("swarmmode")
bog.thread.max_agents = 4
local coord = bog.thread.new_agent({ agent = "coordinator", title = "coordinator" }, nil)
ok(bog.thread.on_actor(coord) == true, "the swarm coordinator is placed on an actor")
local real_write = io.write
local printed = {}
io.write = function(...) for _, s in ipairs({ ... }) do printed[#printed + 1] = tostring(s) end end
local okr, err = pcall(swarmmode.run_turn, coord, 'call:spawn:{"task":"call:probe:{\\"tag\\":\\"kid\\"}"}')
io.write = real_write
local shown = table.concat(printed)
ok(okr, "run_turn completed (" .. tostring(err) .. ")")
ok(shown:find("model on-actor", 1, true), "the coordinator's turn ran on a worker actor (" .. shown:sub(1, 300) .. ")")
ok(shown:find("[Tool error", 1, true) == nil, "its spawn ran on main for it (" .. shown:sub(1, 600) .. ")")
local kids = 0
for _, r in ipairs(bog.store.thread_list(true)) do if r.parent_id == coord.id then kids = kids + 1 end end
ok(kids == 1, "its spawn parented the child under the coordinator (" .. kids .. ")")
ok(coord.session.messages and #coord.session.messages >= 2, "the coordinator's transcript came back")
ok(bog.api.main_turns == main0, "no agent turn started on the main thread")

bog.api.agent_free_main = false
bog.thread.child_actors = false
bog.thread.child_actor_setup = nil
io.write(string.format("coordinator_offmain: %d passed, %d failed\n", passed, failed))
if failed > 0 then os.exit(1) end
