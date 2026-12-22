-- equivalence.lua -- a compiled step replaces a model step only after it
-- matches the model on the recorded inputs for that task shape (BSWARM-87).
local equivalence = require("equivalence")
local callable = require("callable")

local passed, failed = 0, 0
local function ok(cond, name)
  if cond then passed = passed + 1
  else failed = failed + 1; io.write("FAIL: ", name, "\n") end
end

-- a stand-in model step: counts its calls, answers the length class of a word
local model_calls = 0
local model = callable.new({ name = "model", run = function(args)
  model_calls = model_calls + 1
  local n = #args.word
  return { class = n < 4 and "short" or n < 8 and "medium" or "long" }
end })

-- a persisting store, so samples and failures can be read back after a reload
local kv = {}
local store = { get = function(k) return kv[k] end, set = function(k, v) kv[k] = v end }
local eq = equivalence.new({ store = store })
local step = eq:step("word-class", model)

-- ---- too few samples proves nothing -------------------------------------
ok(step({ word = "cat" }).class == "short", "the model step answers")
local good = function(args)
  local n = #args.word
  return { class = n < 4 and "short" or n < 8 and "medium" or "long" }
end
local promoted, report = eq:promote("word-class", good)
ok(not promoted and report.total == 1 and report.reason:find("needed", 1, true),
   "one recorded input is not enough to promote (" .. tostring(report.reason) .. ")")
ok(eq:promoted_code("word-class") == nil, "nothing promoted yet")

for _, w in ipairs({ "horse", "elephant", "ox", "giraffes" }) do step({ word = w }) end
ok(model_calls == 5 and #eq:samples("word-class") == 5, "every model answer is a recorded sample")

-- ---- a mismatch keeps the model step and records the failing inputs -----
local wrong = function(args) return { class = #args.word < 6 and "short" or "long" } end
promoted, report = eq:promote("word-class", wrong)
ok(not promoted, "a candidate that differs from the model is not promoted")
ok(report.total == 5 and report.matched == 4 and #report.failures == 1,
   "the report counts matches and failures (" .. report.matched .. "/" .. report.total .. ")")
local failing = {}
for _, f in ipairs(eq:failures("word-class")) do failing[f.input.word] = f end
ok(failing.horse and not failing.elephant and failing.horse.expected.class == "medium"
   and failing.horse.got.class == "short", "the failing inputs are recorded with expected and got")
ok(eq:promoted_code("word-class") == nil, "the model step stays after a mismatch")
local before = model_calls
ok(step({ word = "mouse" }).class == "medium" and model_calls == before + 1,
   "the step still calls the model after a rejected candidate")

-- an erroring candidate is a failure too, not a crash
promoted, report = eq:promote("word-class", function() error("not compiled right", 0) end)
ok(not promoted and #report.failures == report.total and report.failures[1].error == "not compiled right",
   "a candidate that raises is rejected with its error kept")

-- ---- a match on every recorded input replaces the model step ------------
promoted, report = eq:promote("word-class", good)
ok(promoted and report.ok and report.matched == report.total and report.total == 6,
   "a candidate matching every recorded input is promoted (" .. tostring(report.reason) .. ")")
ok(#eq:failures("word-class") == 0, "promotion clears the old failures")
before = model_calls
ok(step({ word = "zebra" }).class == "medium" and model_calls == before,
   "the promoted step answers without the model")

-- ---- promoted code that declines still reaches the model ----------------
local partial = function(args) if #args.word < 10 then return good(args) end end
ok(eq:promote("word-class", partial), "a partial candidate that matches every sample is promoted")
before = model_calls
ok(step({ word = "hippopotamus" }).class == "long" and model_calls == before + 1,
   "an input the code declines falls to the model")

-- ---- samples persist; a JSON-less input is not recorded -----------------
local again = equivalence.new({ store = store })
ok(#again:samples("word-class") == 7, "samples survive a new ledger on the same store (" .. #again:samples("word-class") .. ")")
ok(again:promoted_code("word-class") == nil, "promotion is per process: code is not persisted")
ok(not eq:record("word-class", { f = print }, { class = "x" }), "an input that is not JSON is not a sample")
ok(not eq:record("", { word = "x" }, {}), "an empty shape is refused")

-- ---- a custom comparison --------------------------------------------------
local loose = equivalence.new({ min_samples = 1,
  compare = function(expected, got) return expected.n == got.n or "n differs" end })
loose:record("count", { s = "abc" }, { n = 3, note = "model prose" })
ok(loose:promote("count", function(a) return { n = #a.s } end), "compare decides what counts as the same answer")
local _, r2 = loose:promote("count", function() return { n = 0 } end)
ok(r2.failures[1] and r2.failures[1].error == "n differs", "compare's reason is kept on a failure")

io.write(string.format("equivalence: %d passed, %d failed\n", passed, failed))
if failed > 0 then os.exit(1) end
return 0
