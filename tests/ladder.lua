-- ladder.lua -- the tier ladder (lua/ladder.lua), headless.
--
-- jev is stubbed at bog.typesafe.ask, so judge.jev_only runs for real (routing,
-- key presence, confidence) with no network. Checked: a site is off until
-- switched on; code wins before jev; jev wins when sure; low confidence and jev
-- errors fall through to the llm stage; /judge off|chat drops jev; the sampled
-- agreement is recorded; stages out of cost order are refused.
local ladder = bog.ladder or require("ladder")

local passed, failed = 0, 0
local function ok(c, n) if c then passed = passed + 1 else failed = failed + 1; io.write("FAIL: ", n, "\n") end end
local function eq(a, b, n)
  if a == b then passed = passed + 1
  else failed = failed + 1; io.write("FAIL: ", n, " (", tostring(a), " ~= ", tostring(b), ")\n") end
end

-- hermetic config + jev stub
local kv = {}
bog.store = bog.store or {}
bog.store.kv_get = function(k) return kv[k] end
bog.store.kv_set = function(k, v) kv[k] = v end
local records = {}
bog.store.record_append = function(kind, row) records[#records + 1] = { kind = kind, row = row } end

local jev_keyed, jev_calls, jev_script = true, 0, nil
bog.typesafe = bog.typesafe or {}
bog.typesafe.available = function() return jev_keyed end
bog.typesafe.ask = function(spec)
  jev_calls = jev_calls + 1
  if jev_script then return jev_script(spec) end
  return nil, { kind = "auth", message = "stub: no jev" }
end
local function answer(choice, conf)
  return function() return { q = { type = "choice", choice = choice, confidence = conf,
    probabilities = { [choice] = conf } } }, { status = 200 } end
end

local llm_calls, llm_value = 0, "llm-says"
local function reset()
  kv = {}; jev_calls, llm_calls, jev_script, jev_keyed = 0, 0, nil, true
  records = {}
  ladder.reset()
  ladder.rand = function() return 1 end -- never sample unless a test says so
end

local function define(code_fn)
  ladder.define{ id = "t.site", help = "test", stages = {
    ladder.code(code_fn or function() return nil end),
    ladder.jev{
      state = function(ctx) return ctx.text end,
      questions = { q = { kind = "choice", instructions = "which", options = { a = "A", b = "B" } } },
      map = function(a) return a.q.choice end,
    },
    ladder.llm(function() llm_calls = llm_calls + 1; return llm_value end),
  } }
end

-- off by default: only the llm stage runs
reset(); define(function() return "code" end)
do
  local v, m = ladder.run("t.site", { text = "x" })
  eq(v, llm_value, "a site that is not switched on runs only its llm stage")
  eq(m.tier, "llm", "off site reports llm")
  eq(jev_calls, 0, "off site never touches jev")
  ok(m.enabled == false, "meta says disabled")
end

-- code wins first
reset(); define(function() return "code" end)
ladder.set_enabled("t.site", true)
do
  local v, m = ladder.run("t.site", { text = "x" })
  eq(v, "code", "code stage answers first")
  eq(m.tier, "code", "tier is code")
  eq(jev_calls, 0, "jev not consulted when code answered")
  eq(llm_calls, 0, "llm not consulted when code answered")
end

-- jev wins when sure
reset(); define()
ladder.set_enabled("t.site", true)
jev_script = answer("a", 0.95)
do
  local v, m = ladder.run("t.site", { text = "x" })
  eq(v, "a", "jev answers when confident")
  eq(m.tier, "jev", "tier is jev")
  eq(llm_calls, 0, "llm skipped")
  eq(#m.tried, 2, "code abstained then jev answered")
end

-- low confidence falls through to the llm
reset(); define()
ladder.set_enabled("t.site", true)
jev_script = answer("a", 0.40)
do
  local v, m = ladder.run("t.site", { text = "x" })
  eq(v, llm_value, "low-confidence jev falls through to llm")
  eq(m.tier, "llm", "tier is llm")
  ok(m.escalated, "escalated flagged")
  eq(m.tried[2].outcome, "below threshold", "reason recorded")
end

-- threshold is a setting
reset(); define()
ladder.set_enabled("t.site", true)
jev_script = answer("a", 0.70)
ladder.set_number("t.site", "threshold", 0.6)
do
  local v = ladder.run("t.site", { text = "x" })
  eq(v, "a", "lowering the threshold lets 0.70 through")
end

-- jev error falls through, never raises
reset(); define()
ladder.set_enabled("t.site", true)
do
  local v, m = ladder.run("t.site", { text = "x" })
  eq(v, llm_value, "jev error falls through to llm")
  eq(m.tried[2].outcome, "abstain", "error is an abstain")
  ok(m.tried[2].info ~= nil, "error text kept")
end

-- /judge off|chat drops the jev stage
reset(); define()
ladder.set_enabled("t.site", true)
jev_script = answer("a", 0.99)
kv["config.judge.backend"] = "chat"
do
  local v = ladder.run("t.site", { text = "x" })
  eq(v, llm_value, "backend chat skips jev")
  eq(jev_calls, 0, "no jev request made")
end
kv["config.judge.backend"] = nil

-- a throwing stage is an abstain
reset()
ladder.define{ id = "t.boom", stages = { ladder.code(function() error("kaboom") end),
  ladder.llm(function() return "fine" end) } }
ladder.set_enabled("t.boom", true)
do
  local v, m = ladder.run("t.boom", {})
  eq(v, "fine", "throwing stage does not stop the ladder")
  eq(m.tried[1].outcome, "error", "throw recorded")
end

-- master switch
reset(); define(function() return "code" end)
ladder.set_enabled("t.site", true)
ladder.set_master(false)
do
  local v = ladder.run("t.site", { text = "x" })
  eq(v, llm_value, "master off behaves like every site off")
end

-- sampling records agreement and keeps the routed verdict
reset(); define()
ladder.set_enabled("t.site", true)
ladder.set_number("t.site", "sample", 1)
ladder.rand = function() return 0 end
jev_script = answer("a", 0.95)
llm_value = "a"
do
  local v, m = ladder.run("t.site", { text = "x" })
  eq(v, "a", "routed verdict is returned")
  eq(m.agree, true, "agreement recorded when llm matches")
  eq(llm_calls, 1, "llm consulted once for the sample")
  local saw
  for _, r in ipairs(records) do if r.kind == "ladder" then saw = r.row.payload end end
  ok(saw and saw.site == "t.site" and saw.tier == "jev" and saw.agree == true, "ladder record emitted")
end
llm_value = "b"
do
  local v, m = ladder.run("t.site", { text = "x" })
  eq(v, "a", "disagreeing llm does not change the verdict")
  eq(m.agree, false, "disagreement recorded")
end
llm_value = "llm-says"

-- definition rules
reset()
ok(not pcall(ladder.define, { id = "t.bad", stages = { ladder.llm(function() end), ladder.code(function() end) } }),
   "stages out of cost order are refused")
ok(select(2, ladder.set_enabled("nope", true)) ~= nil, "unknown site rejected")
ok(select(2, ladder.set_number("nope", "threshold", 0.5)) ~= nil, "unknown site rejected for numbers")
define()
ok(select(2, ladder.set_number("t.site", "threshold", 2)) ~= nil, "out-of-range number rejected")

-- command surface
reset(); define()
ok(ladder.command(""):find("t.site", 1, true), "describe lists sites")
ok(ladder.command("on t.site"):find("on"), "on <site> works")
eq(ladder.enabled("t.site"), true, "command enabled the site")
ok(ladder.command("off t.site"):find("t.site", 1, true), "off <site> works")
eq(ladder.enabled("t.site"), false, "command disabled the site")
ok(ladder.command("bogus"):find("usage"), "unknown subcommand prints usage")

-- ---- per-backend thresholds and calibration (BRAIN-51) -------------------------
reset(); define()
do
  eq(ladder.threshold("t.site", "local"), 0.85, "no per-backend setting: the site threshold")
  eq(ladder.threshold("t.site", "hosted"), 0.85, "...for hosted too (defaults unchanged)")
  ladder.set_number("t.site", "threshold", 0.7)
  eq(ladder.threshold("t.site", "local"), 0.7, "falls back to the site-wide setting")
  ladder.set_threshold("t.site", 0.95, "local")
  eq(ladder.threshold("t.site", "local"), 0.95, "a per-backend setting wins for that backend")
  eq(ladder.threshold("t.site", "hosted"), 0.7, "...and leaves the other backend alone")
  eq(ladder.threshold("t.site"), 0.7, "...and the site threshold")
  ok(ladder.set_threshold("t.site", 2, "local") == nil, "out of range refused")
  ok(ladder.set_threshold("t.site", 0.5, "bad name") == nil, "bad backend name refused")
end
reset()
ladder.define{ id = "t.bk", thresholds = { ["local"] = 0.99 }, stages = {
  ladder.jev{ state = "s", questions = { q = { kind = "choice", instructions = "which", options = { a = "A", b = "B" } } },
              map = function(a) return a.q.choice end },
  ladder.llm(function() llm_calls = llm_calls + 1; return llm_value end) } }
do
  eq(ladder.threshold("t.bk", "local"), 0.99, "a site's own per-backend default")
  eq(ladder.threshold("t.bk", "hosted"), 0.85, "...not applied to another backend")
  -- the hosted backend answers at 0.9: above hosted's 0.85, so jev wins
  ladder.set_enabled("t.bk", true)
  jev_script = answer("a", 0.9)
  local v, m = ladder.run("t.bk", {})
  eq(v, "a", "hosted answer held to the hosted threshold")
  eq(m.backend, "hosted", "meta.backend names who answered")
  -- the same 0.9 from a backend held to 0.95 falls through
  ladder.set_threshold("t.bk", 0.95, "hosted")
  v, m = ladder.run("t.bk", {})
  eq(v, llm_value, "a per-backend threshold above the confidence falls through")
end

-- calibrate: the lowest cut whose answers above it are right >= target
do
  local S = {}
  local function add(c, right) S[#S + 1] = { confidence = c, correct = right } end
  for _ = 1, 6 do add(0.95, true) end
  add(0.8, true); add(0.8, true); add(0.75, false); add(0.6, false); add(0.5, false)
  local t, st = ladder.calibrate(S, { target = 0.9, min_n = 5 })
  eq(t, 0.8, "calibrated threshold: 8/8 right at >= 0.8, 8/9 below target at 0.75")
  eq(st.n, 8, "...over 8 samples")
  t = ladder.calibrate(S, { target = 0.85, min_n = 5 })
  eq(t, 0.75, "a looser target takes the lower cut (8/9 = 0.89)")
  local none, why = ladder.calibrate({ { confidence = 0.9, correct = false } }, { min_n = 1 })
  ok(none == nil and why:find("no threshold"), "no cut reaches the target: nil + why")
  none, why = ladder.calibrate({}, {})
  ok(none == nil and why:find("at least"), "too few samples: nil + why")
end

-- calibrate_site: run the jev stage over labelled cases, store per backend
reset(); define()
do
  jev_script = function(spec)
    local s = spec.state
    local pick = s:find("^a") and "a" or "b"
    local conf = tonumber(s:match("(%d%.%d+)"))
    return { q = { type = "choice", choice = pick, confidence = conf, probabilities = { [pick] = conf } } }, {}
  end
  local cases = {}
  for i = 1, 6 do cases[#cases + 1] = { ctx = { text = "a 0.9" .. i }, expect = "a" } end
  cases[#cases + 1] = { ctx = { text = "b 0.50" }, expect = "a" } -- wrong at low confidence
  local r, why = ladder.calibrate_site("t.site", cases, { target = 0.9, min_n = 5 })
  ok(r ~= nil, "calibrate_site ran: " .. tostring(why))
  eq(r and r.backend, "hosted", "the answering backend is recorded")
  eq(kv["config.ladder.t.site.threshold.hosted"], tostring(r and r.threshold), "stored per backend")
  ok(r and r.threshold > 0.5 and r.threshold <= 0.91, "the cut sits above the wrong answer")
  eq(kv["config.ladder.t.site.threshold"], nil, "the site-wide threshold is untouched")
  local r2 = ladder.calibrate_site("t.site", cases, { apply = false, min_n = 5 })
  ok(r2 ~= nil, "apply=false still reports")
  ok(select(2, ladder.calibrate_site("nope", cases)) ~= nil, "unknown site refused")
  -- the command reads a JSONL file of cases
  local path = os.tmpname()
  local f = io.open(path, "w")
  local json = require("json")
  for _, c in ipairs(cases) do f:write(json.encode(c), "\n") end
  f:close()
  kv["config.ladder.t.site.threshold.hosted"] = nil
  local out = ladder.command("calibrate t.site " .. path)
  ok(out:find("threshold for hosted", 1, true), "/ladder calibrate reports: " .. out)
  ok(kv["config.ladder.t.site.threshold.hosted"] ~= nil, "/ladder calibrate stores")
  os.remove(path)
  ok(ladder.command("threshold t.site 0.9 local"):find("local=0.90", 1, true), "/ladder threshold <site> <v> <backend>")
end

io.write(string.format("ladder: %d passed, %d failed\n", passed, failed))
if failed > 0 then os.exit(1) end
