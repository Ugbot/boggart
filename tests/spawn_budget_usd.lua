-- spawn_budget_usd.lua -- an estimated-USD budget on a native spawn and on a
-- goal, priced from the pricing table (BSWARM-47, lua/limits.lua).
--
-- A child on a $3/M model that reads 1M input tokens a round, under
-- budget_usd = 5, has spent $3 after round 1 and $6 after round 2: it must stop
-- before round 3 with stop 'budget_usd', and its coordinator's await must
-- report it failed. A budget on a model the table cannot price is refused,
-- naming the model, unless budget_usd_unpriced = 'allow'. /cost breaks the
-- spend down per child, and the lines add up to the total.
--
-- Deterministic model: a scripted transport (opts.stream) injected by
-- wrapping thread.agent_opts; the swarm (scheduler, bus, await, exit contract)
-- is the real one.
-- Run: boggart --eval tests/spawn_budget_usd.lua
local json = require("json")
local limits = require("limits")

local passed, failed = 0, 0
local function ok(cond, name)
  if cond then passed = passed + 1 else failed = failed + 1; io.write("FAIL: ", name, "\n") end
end
local function eq(a, b, name)
  if a == b then passed = passed + 1
  else failed = failed + 1; io.write("FAIL: ", name, "\n  got:  ", tostring(a), "\n  want: ", tostring(b), "\n") end
end

bog.userdir = os.tmpname() .. "_boggart_budget_usd_test"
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
auth.set("api_key", "test-key")
bog.thread.max_agents = 8

-- A model at $3 per 1M tokens, in and out, ahead of every other row.
table.insert(bog.api.PRICING, 1, { "budgettest-3", 3.0, 3.0 })

bog.tools.register("probe", {
  description = "test probe", input_schema = { type = "object", properties = {} },
  run = function() return "probe ok" end,
})

-- ---- scripted transport -----------------------------------------------------
local calls, scripts = {}, {}
local function text_of(msg)
  if type(msg.content) == "string" then return msg.content end
  local t = {}
  for _, b in ipairs(msg.content or {}) do
    if b.type == "text" then t[#t + 1] = b.text end
    if b.type == "tool_result" then t[#t + 1] = tostring(b.content) end
  end
  return table.concat(t, "\n")
end
local function script_for(rec, body)
  if scripts[rec.id] then return scripts[rec.id] end
  local mark = text_of(body.messages[#body.messages]):match("T:(%w+)")
  scripts[rec.id] = mark and scripts[mark]
  return scripts[rec.id]
end
local real_agent_opts = bog.thread.agent_opts
bog.thread.agent_opts = function(rec)
  local o = real_agent_opts(rec)
  o.stream = function(body, sink)
    calls[rec.id] = (calls[rec.id] or 0) + 1
    local fn = script_for(rec, body)
    local msg, stop, usage
    if fn then msg, stop, usage = fn(body, calls[rec.id]) end
    msg = msg or { role = "assistant", content = { { type = "text", text = "(no script)" } } }
    for _, b in ipairs(msg.content) do if b.type == "text" and sink then sink(b.text) end end
    msg.usage = usage or { input_tokens = 0, output_tokens = 0 }
    return msg, stop or "end_turn"
  end
  return o
end

local function say(text) return { role = "assistant", content = { { type = "text", text = text } } }, "end_turn" end
local function call(text, id, name, input)
  return { role = "assistant", content = {
    { type = "text", text = text },
    { type = "tool_use", id = id, name = name, input = input } } }, "tool_use"
end
local function last_result(body)
  local m = body.messages[#body.messages]
  for _, b in ipairs(m.content) do if b.type == "tool_result" then return b.content end end
end
local function run_agent(rec, text)
  bog.sched.add(rec.id, coroutine.create(function()
    bog.api.run_on(rec.session, text, nil, rec.opts)
  end))
  bog.sched.run()
end
local function root_like(title)
  local rec = bog.thread.new_agent{ title = title }
  rec.skills, rec.allow, rec.instructions = {}, nil, nil
  rec.opts = bog.thread.agent_opts(rec)
  return rec
end

-- ===== 0. the test model is priced, the mystery one is not ==================
do
  local pin, pout, known = bog.api.price_known("budgettest-3")
  ok(known and pin == 3.0 and pout == 3.0, "budgettest-3 is priced at $3/M")
  local _, _, k2 = bog.api.price_known("mystery-model-xyz")
  eq(k2, false, "an unlisted model is not priced (it would fall to the default guess)")
  local _, v4 = bog.api.price_known("deepseek-v4-pro")
  local _, flash = bog.api.price_known("deepseek-flash")
  ok(v4 == 3.96 and flash == 1.20, "deepseek-v4-pro is not priced as deepseek-flash")
  -- an alias has the price stored with it, in a budget and in every report
  local n = require("catalog").import({ providers = { far = { url = "https://far.example", wire = "anthropic" } },
    models = { budgetalias = { provider = "far", input_price = 2.0, output_price = 8.0 },
      budgetvaries = { provider = "far", input_price = -1e6, output_price = -1e6 } } }, "user")
  ok(n, "the catalog takes the alias")
  eq(select(2, bog.api.price_known("budgetalias")), 8.0, "a budget counts an alias at its own price")
  local call = { model = "budgetalias", provider = "far", in_tokens = 1e6, out_tokens = 1e6 }
  eq(require("usage").call_cost(call), 10.0, "so does /usage")
  eq(require("usage").call_cost(call, { budgetalias = { 1, 1 } }), 2.0, "which looks a price up once per report")
  eq(bog.api.cost({ model = "budgetalias", usage = { input = 1e6, output = 1e6 } }), 10.0, "and /cost")
  eq(select(3, bog.api.price_known("budgetvaries")), false, "a catalog price below nothing is no price")
end

-- ===== 1. a child over budget_usd stops after round 2 =======================
local child_id, await_out
scripts.spender = function(_, n)
  -- 1M input tokens a round: $3 each
  local m, st = call("round " .. n, "tu_" .. n, "probe", {})
  return m, st, { input_tokens = 1000000, output_tokens = 0 }
end
local coord = root_like("coordinator")
scripts[coord.id] = function(body, n)
  if n == 1 then return call("Spawning.", "tu_spawn", "spawn",
    { task = "T:spender read everything", model = "budgettest-3", budget_usd = 5, name = "spender" }) end
  if n == 2 then
    child_id = (json.decode(last_result(body)) or {}).spawned
    return call("Waiting.", "tu_await", "await", { ids = { child_id } })
  end
  await_out = last_result(body)
  return say("done")
end
run_agent(coord, "go")
ok(type(child_id) == "number", "spawn with budget_usd returned a child id")
eq(calls[child_id], 2, "the child stopped after round 2 ($6 >= $5), before a third call")
ok(await_out and await_out:find("0 of 1 agents succeeded", 1, true), "await reports the child failed")
ok(await_out and await_out:find("stopped by budget: budget_usd", 1, true), "and says it stopped on budget_usd")

-- ===== 2. the parent's ledger counts the child; /cost adds up ===============
do
  local b = limits.breakdown(coord.session)
  ok(b and #b.kids == 1, "the coordinator's ledger has the child")
  ok(b and math.abs(b.kids[1].usd - 6.0) < 1e-9, "the child's spend is $6 (" .. tostring(b and b.kids[1].usd) .. ")")
  local sum = b.own
  for _, k in ipairs(b.kids) do sum = sum + k.usd end
  ok(math.abs(sum - b.total) < 1e-9, "per-child lines sum to the total")
  ok(math.abs(coord.session.spend.tree - b.total) < 1e-9, "the total is the coordinator's subtree spend")
  local text = limits.render_breakdown(coord.session)
  ok(text:find("agent " .. tostring(child_id), 1, true) and text:find("$6.0000 (estimated)", 1, true),
    "/cost names the child with its estimated spend")
  ok(text:find("total", 1, true) and text:find("estimated", 1, true), "/cost prints an estimated total")
  eq(limits.render_breakdown({ messages = {} }), "", "a session with no children prints no breakdown")
end

-- ===== 3. an ancestor's budget stops a descendant ===========================
do
  local parent = root_like("budgeted parent")
  limits.limit_usd(parent.session, 4)
  local c = bog.thread.new_agent{ parent_id = parent.id, task = "x", model = "budgettest-3" }
  ok(limits.over_budget(c.session) == nil, "under the parent's budget: the child may run")
  limits.charge(c.session, 4.5)
  ok(limits.over_budget(c.session) ~= nil, "the child's spend exhausts the parent's budget, which stops the child")
  ok(limits.over_budget(parent.session) ~= nil, "and the parent")
  bog.thread.live_recs[c.id] = nil
end

-- ===== 4. an unpriced model with budget_usd is refused, naming it ===========
do
  local before = bog.thread.live
  local out = bog.tools.run("spawn", { task = "x", model = "mystery-model-xyz", budget_usd = 1 })
  ok(tostring(out):find("Tool error", 1, true) and tostring(out):find("mystery-model-xyz", 1, true),
    "spawn refuses budget_usd on an unpriced model and names it: " .. tostring(out):sub(1, 160))
  eq(bog.thread.live, before, "nothing was spawned")
  local out2 = bog.tools.run("spawn", { task = "x", model = "mystery-model-xyz", budget_usd = 1,
    budget_usd_unpriced = "allow" })
  local id2 = (pcall(json.decode, out2) and json.decode(out2) or {}).spawned
  ok(type(id2) == "number", "budget_usd_unpriced = 'allow' lets it run: " .. tostring(out2):sub(1, 160))
  local out3 = bog.tools.run("spawn", { task = "x", model = "mystery-model-xyz" })
  ok(not tostring(out3):find("Tool error", 1, true), "no budget_usd: an unpriced model spawns as before")
  bog.sched.run()
  local props = bog.tools.registry.spawn.input_schema.properties
  ok(props.budget_usd and props.budget_usd_unpriced, "spawn schema shows budget_usd and budget_usd_unpriced")
end

-- ===== 5. a goal stops on its USD budget, which does not outlive it =========
do
  local goal = require("goal")
  local s = { id = -2, messages = {} }
  limits.charge(s, 10) -- spent before the goal: not counted against it
  local r = goal.run{ task = "spend", session = s, budget_usd = 5, max_turns = 10,
    done = function() return false, "not yet" end,
    runner = function() limits.charge(s, 3) end }
  eq(r.stop, "budget_usd", "the goal reports stop 'budget_usd'")
  eq(r.turns, 2, "it stopped after the turn that took it past $5")
  eq(s.budget_usd, nil, "the goal's budget is removed from the session afterwards")
  eq(limits.over_budget(s), nil, "and no longer limits it")
end

if bog.db then bog.db:close() end
sys.rmtree(bog.userdir)
io.write(string.format("\n%d passed, %d failed\n", passed, failed))
return failed == 0 and 0 or 1
