-- learning_runtime.lua -- the runtime switch for the learning pipeline
-- (lua/learning/runtime.lua): off by default; when on, real workflow runs in
-- the session are observed and, once a workflow has enough of them, reach
-- harden.propose and harden.admit and leave an INACTIVE candidate in the
-- learning registry. No model or network is used: the "model" capability is a
-- local function tagged llm by its model.* name.
local passed, failed = 0, 0
local function ok(c, n) if c then passed = passed + 1 else failed = failed + 1; io.write("FAIL: ", n, "\n") end end
local function eq(a, b, n)
  if a == b then passed = passed + 1
  else failed = failed + 1; io.write("FAIL: ", n, " (", tostring(a), " ~= ", tostring(b), ")\n") end
end

-- The suite's home (and so bog.db) survives between runs; start clean.
for _, t in ipairs{ "learning_observed", "learning_proposals", "learning_versions", "learning_heads",
  "learning_controls", "learning_pins", "learning_audit" } do
  bog.db:run("DROP TABLE IF EXISTS " .. t)
end

local kv = {}
bog.store.kv_get = function(k) return kv[k] end
bog.store.kv_set = function(k, v) kv[k] = v end

local L = require("learning.runtime")
local harden = require("harden")
local cap, workflow, invoke = require("capability"), require("workflow"), require("invoke")

-- Watch harden's two entry points without changing what they do.
local proposed, admitted = 0, 0
local real_propose, real_admit = harden.propose, harden.admit
harden.propose = function(...) proposed = proposed + 1; return real_propose(...) end
harden.admit = function(...) admitted = admitted + 1; return real_admit(...) end

assert(cap.register({ id = "lr.fetch", version = "1", effect = "read" }, function(a)
  return { items = { a.who, "inbox" } }
end))
assert(cap.register({ id = "model.lr_summarise", version = "1", effect = "pure" }, function(a)
  return { summary = a.who .. ":" .. #a.items }
end))
assert(workflow.register{ id = "lr-digest", version = "1",
  capabilities = { ["lr.fetch"] = "1", ["model.lr_summarise"] = "1" },
  run = function(ctx)
    local who = ctx:resolve("who")
    local f = ctx:call("lr.fetch", { who = who })
    local s = ctx:call("model.lr_summarise", { who = who, items = f.result.items })
    return s.result
  end })
local authority = invoke.context{ state = { mode = "auto", guards = false } }
local function run(who)
  return assert(workflow.start("lr-digest", { authority = authority, context = { who = who } })):snapshot()
end

-- off by default: nothing is observed and nothing is proposed
eq(L.configured(), false, "the switch is off by default")
eq(L.boot(), false, "boot leaves learning off when the switch is off")
for _, who in ipairs({ "ada", "ben", "cy", "dee" }) do run(who) end
L.drain()
eq(proposed, 0, "with learning off harden.propose is never reached")
eq(L.status().enabled, false, "status says off")

-- the switch: /learn on stores it and enables learning for this session
ok(L.command("on"):find("learning: on", 1, true), "/learn on turns learning on")
eq(kv["config.learning.enabled"], "on", "the switch is stored")
eq(L.enabled(), true, "enabled")

-- fewer than min_runs: observed, not yet proposed
local first = run("ada")
eq(first.status, "succeeded", "a real run succeeds: " .. tostring(first.error and first.error.code))
for _, who in ipairs({ "ben", "cy" }) do run(who) end
local drained = L.drain()
eq(proposed, 0, "three runs are not enough")
local waiting
for _, v in pairs(drained) do waiting = v end
eq(waiting and waiting.status, "waiting", "the pipeline reports it is waiting for runs")

-- the fourth run reaches propose and admit, and leaves an inactive candidate
run("dee")
local out = L.drain()
local res
for _, v in pairs(out) do res = v end
eq(proposed, 1, "harden.propose reached from real runs")
eq(admitted, 1, "harden.admit reached from real runs")
ok(res and res.status == "registered", "candidate registered: " .. require("json").encode(res or {}))
if res and res.status == "registered" then
  eq(res.tiers and res.tiers.residual[1], "model.lr_summarise", "the residual model decision is named")
  local reg = L.registry()
  local v = assert(reg:get("lr-digest", res.candidate_version))
  eq(v.state, "evaluated", "the registry holds its own evaluation of the candidate")
  eq(v.candidate.manifest.activation_eligible, false, "the candidate is inactive")
  eq(reg:head("lr-digest").version, nil, "nothing is activated")
  ok(not reg:resolve("lr-digest", { run_id = "after-learning" }), "nothing resolves to the candidate")
  -- activation needs a host qualification: with no registry:qualify record
  -- the production gate refuses before the host's runtime check is asked
  local act, why = reg:activate("lr-digest", res.candidate_version, v.report, { expected_generation = 0 })
  ok(act == nil and why and why.code == "production_qualification_missing", "activation refused without host qualification: "
    .. tostring(why and why.code))
end

-- the same window is not proposed twice
-- a fifth run shifts the window: a new proposal attempt, same compiled source
run("dee")
local again
for _, v in pairs(L.drain()) do again = v end
ok(again and again.status == "registered" and again.duplicate, "an identical candidate is not registered twice")
eq(admitted, 1, "admit is not called for an identical candidate")
ok(L.describe():find("lr-digest", 1, true), "/learn lists the observed workflow")

-- a workflow whose result the compiled code cannot reproduce is refused at evaluation
assert(cap.register({ id = "lr.count", version = "1", effect = "read" }, function(a) return { n = #a.who } end))
assert(workflow.register{ id = "lr-shape", version = "1", capabilities = { ["lr.count"] = "1" },
  run = function(ctx)
    local who = ctx:resolve("who")
    local c = ctx:call("lr.count", { who = who })
    return { doubled = c.result.n * 2 } -- computed in Lua, not a call's result
  end })
for _, who in ipairs({ "a", "bb", "ccc", "dddd" }) do
  assert(workflow.start("lr-shape", { authority = authority, context = { who = who } }))
end
local refused
for _, v in pairs(L.drain()) do refused = v end
ok(refused and refused.status == "refused" and refused.stage == "evaluate",
  "an unfaithful candidate is refused by evaluation: " .. require("json").encode(refused or {}))
eq(admitted, 1, "and never reaches admit")

-- off again: runs are no longer observed
L.command("off")
eq(kv["config.learning.enabled"], "off", "/learn off stores the switch")
run("eve")
eq(L.enabled(), false, "disabled")

harden.propose, harden.admit = real_propose, real_admit
io.write(string.format("learning_runtime: %d passed, %d failed\n", passed, failed))
if failed > 0 then os.exit(1) end
