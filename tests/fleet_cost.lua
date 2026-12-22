-- tests/fleet_cost.lua -- what a goal may cost before it runs, and what each
-- Fleet row has spent while it runs (BMUX-338).
--   * goal.estimate prices a goal off the pricing table: the arithmetic, a
--     known and an unpriced model, a resumed goal's remaining turns
--   * goal.run reports the estimate before its first turn and returns it
--   * limits.spent is a session's spend with its sub-agents'
--   * the TUI's control channel carries cost_usd onto its Fleet row; a bad
--     value is refused
--   * the roster's swarm and serve rows carry each session's spend, and a
--     client accepts the snapshot
if package.config:sub(1, 1) == "\\" then return 0 end
local json = require("json")
local goal = require("goal"); local L = require("limits")
local fails = 0
local function ck(ok, msg) if not ok then fails = fails + 1; io.write("  FAIL: ", msg, "\n") end; return ok end
local function near(a, b, msg) return ck(type(a) == "number" and math.abs(a - b) < 1e-9, string.format("%s (got %s, want %s)", msg, tostring(a), tostring(b))) end

-- ---- the estimate -----------------------------------------------------------
local row = bog.api.PRICING[1]
local pin, pout, known = bog.api.price_known(row[1])
ck(known, "the first pricing row is a known price")
local task = string.rep("x", 400)          -- 100 tokens
local e = goal.estimate({ task = task, max_turns = 2, model = row[1], session = { messages = {} } })
local W = require("window")
local base = W.request_tokens({}) + 100
local calls, out = 2 * goal.ESTIMATE_CALLS, goal.ESTIMATE_OUTPUT
local input = calls * base + out * calls * (calls - 1) // 2
ck(e.known == true and e.turns == 2 and e.model == row[1], "estimate names its model and turns: " .. json.encode(e))
ck(e.input_tokens == input and e.output_tokens == calls * out, "token arithmetic: " .. json.encode(e))
near(e.max_usd, (input * pin + calls * out * pout) / 1e6, "max_usd off the pricing table")
ck(e.per_turn_usd > 0 and e.per_turn_usd < e.max_usd, "the first turn costs less than the whole goal")
local bigger = goal.estimate({ task = task, max_turns = 2, model = row[1],
  session = { messages = { { role = "user", content = string.rep("y", 40000) } } } })
ck(bigger.max_usd > e.max_usd, "a longer conversation costs more to continue")
local unpriced = goal.estimate({ task = "t", max_turns = 1, model = "no-such-model-zz", session = {} })
ck(unpriced.known == false and unpriced.max_usd > 0, "an unpriced model is estimated at the default rate and says so")
ck(goal.estimate_line(unpriced):find("unpriced", 1, true) ~= nil, "the line says unpriced")
local resumed = goal.estimate({ task = "t", max_turns = 8, turns_done = 6, model = row[1], session = {} })
ck(resumed.turns == 2, "a resumed goal is estimated over the turns it has left")
ck(goal.estimate({ task = "t", max_turns = 3, turns_done = 3, session = {} }).max_usd == 0, "no turns left costs nothing")
ck(goal.estimate_line(e):find("estimate: ~$", 1, true) == 1, "the line: " .. goal.estimate_line(e))

-- goal.run: the estimate comes before the first turn, and back in the result
local order = {}
local r = goal.run({ task = "do it", max_turns = 2, session = { model = row[1], messages = {} },
  done = function() return #order >= 2, "done" end,
  on_estimate = function(est) order[#order + 1] = { "estimate", est } end,
  runner = function() order[#order + 1] = { "turn" } end })
ck(order[1] and order[1][1] == "estimate", "the estimate is shown before any turn")
ck(order[2] and order[2][1] == "turn", "then the turn runs")
ck(type(r.estimate) == "table" and r.estimate.turns == 2 and r.estimate.model == row[1], "the result carries the estimate")

-- ---- spend per node ---------------------------------------------------------
local parent, child = {}, {}
ck(L.spent(parent) == nil, "nothing spent yet")
L.adopt(child, parent, "c1", "child")
L.charge(child, 0.25); L.charge(parent, 0.5)
near(L.spent(child), 0.25, "a child's own spend")
near(L.spent(parent), 0.75, "a parent's spend includes its child's")

-- the TUI channel: cost_usd onto the row, and validated
local Control = require("agentcontrol")
local function channel()
  local incoming = {}
  local ch = { send = function() return true end, receive = function() return table.remove(incoming, 1) end,
    close = function() end, revision = function() return 0 end, state = function() return { closed = false } end }
  return ch, function(v) incoming[#incoming + 1] = json.encode(v) end
end
local function state(seq, extra)
  local v = { v = 1, type = "state", id = "rt", generation = 1, sequence = seq, state = "idle", session_id = 7,
    model = "m", input_revision = 0, draft_bytes = 0, capabilities = { prompt = true, interrupt = false, approve = false } }
  for k, x in pairs(extra or {}) do v[k] = x end
  return v
end
local ch, push = channel(); local c = Control.new(ch, "rt", 1)
push(state(1, { cost_usd = 0.1234 }))
local fields = c:poll()
near(fields and fields.cost_usd, 0.1234, "the channel's cost reaches the row fields")
local ch2, push2 = channel(); local c2 = Control.new(ch2, "rt", 1)
push2(state(1, { cost_usd = -1 }))
ck(c2:poll().error == "invalid agent cost", "a negative cost is refused")

-- the Fleet registry keeps it, and the wire record shows it
local Fleet = require("fleet")
local reg = Fleet.new({ prefix = "costtest" })
local rec = reg:register({ provider = "boggart", name = "a" })
reg:update(rec.id, rec.generation, { state = "idle", cost_usd = 0.5 })
ck(rec.cost_usd == 0.5, "the registry keeps cost_usd")

-- the roster: a swarm row and the serve row carry their sessions' spend
bog.sched = bog.sched or require("sched")
local T = require("thread")
local actor_id = 900777
local sess = {}; L.charge(sess, 0.03)
T.live_recs[actor_id] = { id = actor_id, session = sess }
local a = bog.sched.add(actor_id, coroutine.create(function() coroutine.yield("recv") end))
local old_session = bog.session
bog.session = { id = 1 }; L.charge(bog.session, 0.2)
local roster = require("roster")
local fake = { layout = { host_id = "hcost" } }
roster.install(fake, reg)
local swarm, serve
for _, x in ipairs(reg:records()) do
  if x.id == "swarm:" .. actor_id then swarm = x end
  if x.source == "serve" then serve = x end
end
near(swarm and swarm.cost_usd, 0.03, "a swarm row shows its session's spend")
near(serve and serve.cost_usd, 0.2, "the serve row shows the serve session's spend")
-- the server's wire record carries a row's spend
local H = require("bmux.agents").new({}, { clients = function() return 0 end, close_streams = function() end },
  "hcost", { registry = reg })
local wire = H:_record(rec)
ck(wire.cost_usd == 0.5, "the wire record carries cost_usd: " .. json.encode(wire))
rec.cost_usd = 0/0
ck(H:_record(rec).cost_usd == nil, "a NaN cost is not published")
rec.cost_usd = 0.5
-- the wire shape a client validates
local Snapshot = require("bmux.fleetsnapshot")
local snap = { v = 1, host_id = "hcost", revision = 0, agents = { { id = "x", generation = 1, provider = "boggart",
  name = "x", state = "idle", activity = "", capabilities = {}, cost_usd = 0.03 } } }
local okv, why = Snapshot.validate(snap)
ck(okv and okv.agents[1].cost_usd == 0.03, "a client accepts cost_usd: " .. tostring(why and why.message))
snap.agents[1].cost_usd = "lots"
ck(not Snapshot.validate(snap), "a client refuses a cost that is not a number")
roster.uninstall(reg)
for i, x in ipairs(bog.sched.actors) do if x == a then table.remove(bog.sched.actors, i); break end end
bog.sched.by_id[actor_id] = nil
T.live_recs[actor_id] = nil
bog.session = old_session
H:close()

if fails > 0 then io.write("fleet_cost: ", fails, " failure(s)\n"); os.exit(1) end
print("fleet_cost ok")
