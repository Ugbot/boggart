-- costledger.lua -- model calls per task shape, and the compile trigger that
-- reads them (BCALL-3, docs/compounding.md "The metric that proves it is real").
--
--   1. the fold: tagged span:turn records and shape:run records give calls
--      and tokens per run, the trend from earlier runs to later ones, the
--      per-day curve and whether the flywheel is turning
--   2. an equivalence step's runs land in the ledger (code or model)
--   3. the trigger: collecting -> ready; a shape whose model answered one
--      input two ways is never proposed; drafted source that does not match,
--      does not load or runs forever is refused; a matching draft is promoted
--   4. end to end through the real spawn tool: a unit child's model calls are
--      tagged with its shape, its answers become samples, the shape qualifies,
--      a drafter compiles it, and the next run makes no model call at all
-- Run: boggart --eval tests/costledger.lua
local json = require("json")

local passed, failed = 0, 0
local function ok(cond, name)
  if cond then passed = passed + 1 else failed = failed + 1; io.write("FAIL: ", name, "\n") end
end
local function eq(a, b, name)
  if a == b then passed = passed + 1
  else failed = failed + 1; io.write("FAIL: ", name, "\n  got:  ", tostring(a), "\n  want: ", tostring(b), "\n") end
end

require("toolsearch").mode = function() return false end
bog.userdir = os.tmpname() .. "_boggart_costledger_test"
sys.mkdir_p(bog.userdir)
if bog.db then bog.db:close() end
bog.db = nil
bog.store.open()
swarm.attach(bog.db)
bog.telemetry = bog.telemetry or require("telemetry")

local CL = require("costledger")
local equivalence = require("equivalence")

local function shape_of(l, name)
  for _, s in ipairs(l.shapes) do if s.shape == name then return s end end
end

-- ===== 1. the fold ==========================================================
do
  local now = os.time()
  local function rec(age, agent, kind, p)
    assert(bog.db:run("INSERT INTO records(ts,run_id,agent_id,parent_id,kind,payload) VALUES(?,?,?,?,?,?)",
      { now - age, agent, agent, 0, kind, json.encode(p) }))
  end
  local day = 86400
  -- "fold:review" gets cheaper: 4, 4, then 1, then answered by code
  local function run(age, agent, shape, calls, via)
    for _ = 1, calls do
      rec(age, agent, "span:turn", { model = "m", in_tokens = 100, out_tokens = 10, task_shape = shape })
    end
    rec(age, agent, "shape:run", { shape = shape, via = via or "model", ok = true })
  end
  run(3 * day, 9001, "fold:review", 4)
  run(3 * day, 9002, "fold:review", 4)
  run(1 * day, 9003, "fold:review", 1)
  run(60, 9004, "fold:review", 0, "code")
  -- a second shape appears only recently: reach grows
  run(60, 9005, "fold:triage", 2)
  -- an untagged call is not any shape's; a tagged call with no run end is
  -- counted as spend but not as a run
  rec(30, 9006, "span:turn", { model = "m", in_tokens = 5 })
  rec(30, 9007, "span:turn", { model = "m", in_tokens = 5, task_shape = "fold:triage" })
  -- outside the range
  rec(40 * day, 9008, "shape:run", { shape = "fold:old", via = "model" })

  local l = assert(CL.ledger({ range = "7d", now = now }))
  local r = shape_of(l, "fold:review")
  ok(r ~= nil, "the reviewed shape is in the ledger")
  eq(r.runs, 4, "four runs")
  eq(r.code_runs, 1, "one answered by code")
  eq(r.model_calls, 9, "nine model calls attributed to it")
  eq(r.in_tokens, 900, "its input tokens")
  eq(r.last_run_calls, 0, "the last run made no model call")
  eq(r.prev_run_calls, 1, "the run before it made one")
  eq(r.trend, "down", "calls per run trend down")
  eq(r.early_cpr, 4, "earlier half: 4 calls per run")
  eq(r.late_cpr, 0.5, "later half: 0.5 calls per run")
  local t = shape_of(l, "fold:triage")
  eq(t.runs, 1, "the second shape ran once")
  eq(t.unclosed_calls, 1, "a tagged call with no finished run is unclosed")
  eq(t.model_calls, 3, "and still counted as spend")
  eq(t.calls_per_run, 2, "but not in calls per run")
  ok(shape_of(l, "fold:old") == nil, "a run outside the range is not counted")
  eq(l.totals.shapes, 2, "two shapes handled")
  eq(#l.curve, 3, "three days with runs")
  eq(l.curve[1].calls_per_run, 4, "the first day cost 4 calls per run")
  eq(l.curve[#l.curve].shapes, 2, "the last day handled two shapes")
  eq(l.flywheel.shapes_down, 1, "one shape got cheaper")
  eq(l.flywheel.reach_first, 1, "reach started at one shape")
  eq(l.flywheel.reach_last, 2, "and grew to two")
  ok(l.flywheel.turning, "the flywheel is turning")
  ok(CL.render(l):find("fold:review", 1, true), "render names the shapes")
  local bad, why = CL.ledger({ range = "1y" })
  ok(bad == nil and why:find("range", 1, true), "an unknown range is refused")
end

-- ===== 2. an equivalence step's runs are in the ledger =====================
local kv = {}
local store = { get = function(k) return kv[k] end, set = function(k, v) kv[k] = v end }
local led = equivalence.new({ store = store })
local model_calls = 0
local function classify(w) return #w < 4 and "short" or "long" end
local step = led:step("eq:word", function(a) model_calls = model_calls + 1; return classify(a.word) end)
do
  step({ word = "cat" })
  local l = assert(CL.ledger({ range = "24h" }))
  local s = shape_of(l, "eq:word")
  ok(s and s.runs == 1 and s.model_runs == 1 and s.model_calls == 1,
     "a model step's run is one run and one model call")
end

-- ===== 3. the trigger =====================================================
do
  local function cand(name, min_runs)
    for _, c in ipairs(assert(CL.candidates({ equivalence = led, min_runs = min_runs or 2, range = "24h" }))) do
      if c.shape == name then return c end
    end
  end
  eq(cand("eq:word"), nil, "one run is not called often")
  step({ word = "giraffe" })
  local c = cand("eq:word")
  eq(c and c.status, "collecting", "two runs, two samples: still collecting")
  step({ word = "ox" })
  c = cand("eq:word")
  eq(c and c.status, "ready", "three agreeing samples: ready to compile")
  ok(CL.proposal(c, led):find('"giraffe"', 1, true), "the proposal shows the recorded inputs")

  -- a draft that differs is refused and recorded
  local okc, rep = CL.compile("eq:word", "return function(a) return 'short' end", { equivalence = led })
  ok(not okc and rep.failures[1], "a draft that differs from the model is not promoted")
  ok(CL.proposal(c, led):find("The last draft differed", 1, true), "the next proposal says where it differed")
  local okl, rep2 = CL.compile("eq:word", "return function(a) return os.exit(1) end", { equivalence = led })
  ok(not okl and #rep2.failures == 3, "drafted source has no host access (" .. tostring(rep2.reason) .. ")")
  local okb, rep3 = CL.compile("eq:word", "return function(a) while true do end end", { equivalence = led })
  ok(not okb and tostring(rep3.failures[1] and rep3.failures[1].error):find("budget", 1, true),
     "drafted source that runs forever is stopped")
  local okp, rep4 = CL.compile("eq:word", "this is not lua", { equivalence = led })
  ok(not okp and rep4.reason:find("does not load", 1, true), "source that does not load is refused")

  local good = "return function(a) if type(a.word) ~= 'string' then return nil end "
    .. "return #a.word < 4 and 'short' or 'long' end"
  local promoted = CL.compile("eq:word", good, { equivalence = led })
  ok(promoted, "a draft matching every recorded input is promoted")
  eq(cand("eq:word"), nil, "a promoted shape is no longer a candidate")
  local before = model_calls
  eq(step({ word = "elephant" }), "long", "the promoted code answers")
  eq(model_calls, before, "without a model call")
  local s = shape_of(assert(CL.ledger({ range = "24h" })), "eq:word")
  eq(s.code_runs, 1, "the ledger counts the code run")
  eq(s.compiles, 5, "and every compile attempt")
  ok(s.promoted, "and that one was promoted")

  -- a model that answered one input two ways is never proposed
  local flip = 0
  local noisy = led:step("eq:noisy", function() flip = flip + 1; return flip end)
  for _, w in ipairs({ "a", "b", "c", "a" }) do noisy({ word = w }) end
  local n = cand("eq:noisy")
  eq(n and n.status, "nondeterministic", "a shape whose answers change is not compilable")
end

-- ===== 4. end to end through spawn{skills=} ================================
bog.sched = require("sched")
bog.skills = require("skills")
bog.agents = require("agents")
bog.thread = require("thread")
bog.tools_swarm = require("tools_swarm")
bog.tools_swarm.register()
auth.set("api_key", "test-key")
bog.thread.max_agents = 8
if bog.dispatch and bog.dispatch.set_enabled then pcall(bog.dispatch.set_enabled, false) end
bog.approve = function() return true end
require("uv").os_setenv("BOGGART_HEADLESS_POLICY", "allow")

package.preload["skills.__cl_classify"] = function()
  return { description = "classify a word by length", instructions = "answer short or long",
    verify = function(res) return (res == "short" or res == "long") or "answer must be short or long" end }
end
package.loaded["skills.__cl_classify"] = nil

local calls = {}
local function text_of(msg)
  if type(msg.content) == "string" then return msg.content end
  local t = {}
  for _, b in ipairs(msg.content or {}) do
    if b.type == "text" then t[#t + 1] = b.text end
    if b.type == "tool_result" then t[#t + 1] = tostring(b.content) end
  end
  return table.concat(t, "\n")
end
local coord_script = {}
local real_agent_opts = bog.thread.agent_opts
bog.thread.agent_opts = function(rec)
  local o = real_agent_opts(rec)
  o.stream = function(body, sink)
    calls[rec.id] = (calls[rec.id] or 0) + 1
    local msg, stop
    if coord_script[rec.id] then
      msg, stop = coord_script[rec.id](body, calls[rec.id])
    else
      -- the child: classify the word in its task, as a model would
      local w = text_of(body.messages[1] or {}):match("classify (%S+)")
      msg, stop = { role = "assistant", content = { { type = "text", text = w and classify(w) or "?" } } }, "end_turn"
    end
    for _, b in ipairs(msg.content) do if b.type == "text" and sink then sink(b.text) end end
    msg.usage = { input_tokens = 10, output_tokens = 5 }
    return msg, stop or "end_turn"
  end
  return o
end
local function last_result(body)
  local m = body.messages[#body.messages]
  for _, b in ipairs(m.content) do if b.type == "tool_result" then return b.content end end
end
local function spawn_and_await(word)
  local child, out
  local coord = bog.thread.new_agent{ title = "coordinator " .. word }
  coord.skills, coord.allow, coord.instructions = {}, nil, nil
  coord.opts = bog.thread.agent_opts(coord)
  coord_script[coord.id] = function(body, n)
    if n == 1 then
      return { role = "assistant", content = { { type = "tool_use", id = "tu_s", name = "spawn",
        input = { task = "classify " .. word, skills = { "__cl_classify" } } } } }, "tool_use"
    end
    if n == 2 then
      child = (json.decode(last_result(body)) or {}).spawned
      return { role = "assistant", content = { { type = "tool_use", id = "tu_a", name = "await",
        input = { ids = { child } } } } }, "tool_use"
    end
    out = last_result(body)
    return { role = "assistant", content = { { type = "text", text = "done" } } }, "end_turn"
  end
  bog.sched.add(coord.id, coroutine.create(function() bog.api.run_on(coord.session, "go", nil, coord.opts) end))
  bog.sched.run()
  return child, out
end

do
  local shape = CL.shape_of({ "__cl_classify" })
  eq(shape, "skills:__cl_classify", "a unit's shape is named by its skills")
  local drafted = 0
  CL.drafter = function(c, text)
    drafted = drafted + 1
    ok(c.shape == shape and text:find("classify", 1, true), "the drafter is handed the shape and its samples")
    return "return function(a) local w = type(a.task) == 'string' and a.task:match('classify (%l+)$') "
      .. "if not w then return nil end return #w < 4 and 'short' or 'long' end"
  end
  local children = {}
  for i, w in ipairs({ "cat", "horse", "ox" }) do
    local child, out = spawn_and_await(w)
    children[i] = child
    eq(calls[child], 1, "child " .. i .. " answered with one model call")
    ok(out and out:find("1 of 1 agents succeeded", 1, true), "child " .. i .. " succeeded: " .. tostring(out))
  end
  local rows = bog.db:query("SELECT payload FROM records WHERE kind='span:turn' AND agent_id=?", { children[1] })
  ok(#rows == 1 and json.decode(rows[1].payload).task_shape == shape, "the child's model call is tagged with its shape")
  eq(#equivalence.shared():samples(shape), 3, "each passed model answer is a recorded sample")
  eq(drafted, 1, "the third run qualified the shape and the drafter was asked once")
  ok(equivalence.shared():promoted_code(shape) ~= nil, "the matching draft was promoted")

  local child, out = spawn_and_await("elephant")
  eq(calls[child], nil, "the next run made no model call")
  ok(out and out:find("long", 1, true) and out:find("1 of 1 agents succeeded", 1, true),
     "the compiled code answered and passed the skill's verify (" .. tostring(out) .. ")")
  -- code that declines falls through to the model
  local child2 = spawn_and_await("ELEPHANT")
  eq(calls[child2], 1, "an input the code declines reaches the model")

  local s = shape_of(assert(CL.ledger({ range = "24h" })), shape)
  eq(s.runs, 5, "five runs of the unit shape")
  eq(s.code_runs, 1, "one answered by code")
  eq(s.model_calls, 4, "four model calls")
  eq(s.last_run_calls, 1, "the declined run cost one call")
  eq(s.prev_run_calls, 0, "the compiled run cost none")
  CL.drafter = nil
end

io.write(string.format("costledger: %d passed, %d failed\n", passed, failed))
if failed > 0 then os.exit(1) end
