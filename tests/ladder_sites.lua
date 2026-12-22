-- ladder_sites.lua -- the non-tool ladder sites (lua/ladder_sites.lua), headless:
-- swarm.supervise (watchdog), coding.verify (verify_cmd), tracker.classify
-- (tracker_core), story.judge (story.draft), skills.route (skillrouter),
-- memory.recall (memory), perm.bash (perm), choose.capture (choose) and
-- exit.finished (thread's exit contract). Jev is stubbed at
-- bog.typesafe.ask. Every site must leave behaviour untouched while off.
for _, t in ipairs{ "trk_projects", "trk_tasks", "trk_criteria", "trk_deps", "trk_tags", "trk_tag_rules", "trk_commits", "trk_issues" } do
  bog.db:run("DROP TABLE IF EXISTS " .. t)
end
local ladder = bog.ladder or require("ladder")
local sites = require("ladder_sites")
bog.ladder_sites = sites
sites.define()
local tc = require("tracker_core")

local passed, failed = 0, 0
local function ok(c, n) if c then passed = passed + 1 else failed = failed + 1; io.write("FAIL: ", n, "\n") end end
local function eq(a, b, n)
  if a == b then passed = passed + 1
  else failed = failed + 1; io.write("FAIL: ", n, " (", tostring(a), " ~= ", tostring(b), ")\n") end
end

local real_get, real_set = bog.store.kv_get, bog.store.kv_set
local kv = {}
bog.store.kv_get = function(k) return kv[k] end
bog.store.kv_set = function(k, v) kv[k] = v end

local script
bog.typesafe = bog.typesafe or {}
bog.typesafe.available = function() return true end
bog.typesafe.ask = function(spec)
  if script then return script(spec) end
  return nil, { kind = "auth", message = "stub" }
end
local function choice(q, name, p)
  return { [q] = { type = "choice", choice = name, confidence = p, probabilities = { [name] = p } } }, { status = 200 }
end
local function reset()
  ladder.rand = function() return 1 end -- never draw the agreement sample unless a test says so
  kv = {}; script = nil
  for _, id in ipairs({ "swarm.supervise", "coding.verify", "tracker.classify", "story.judge",
                        "skills.route", "memory.recall", "perm.bash", "choose.capture", "exit.finished" }) do
    ladder.set_enabled(id, false)
  end
end

-- ---- swarm.supervise ----------------------------------------------------------
local wd = require("watchdog")
local function stalled_agent()
  return { session = { _turns = 10, _tools = 0, usage = { output = 5000 }, inbox = {},
    messages = { { role = "user", content = "do it" }, { role = "assistant", content = "let me think" } } } }
end
local function tick(rec)
  bog.thread = bog.thread or {}
  bog.thread.live_recs = { [7] = rec }
  wd.tick()
end

reset()
do
  local rec = stalled_agent(); tick(rec)
  eq(#rec.session.inbox, 1, "off: a stalled agent is nudged as before")
  ok(rec.session.inbox[1]:find("ACT"), "off: the original nudge text")
end
reset(); ladder.set_enabled("swarm.supervise", true)
script = function() return choice("s", "progressing", 0.95) end
do
  local rec = stalled_agent(); tick(rec)
  eq(#rec.session.inbox, 0, "progressing agent is not nudged")
  ok(not rec._wd_nudged, "and stays armed")
end
script = function() return choice("s", "needs_human", 0.95) end
do
  local rec = stalled_agent(); tick(rec)
  ok(rec.session.inbox[1] and rec.session.inbox[1]:find("only a person"), "needs_human gets its own message")
end
script = function() return choice("s", "looping", 0.95) end
do
  local rec = stalled_agent(); tick(rec)
  ok(rec.session.inbox[1] and rec.session.inbox[1]:find("repeating"), "looping gets its own message")
end
script = function() return choice("s", "done", 0.5) end
do
  local rec = stalled_agent(); tick(rec)
  ok(rec.session.inbox[1] and rec.session.inbox[1]:find("ACT"), "low confidence falls back to the original nudge")
end
script = nil
do
  local rec = stalled_agent(); rec.done = true; tick(rec)
  eq(#rec.session.inbox, 0, "code stage: a finished agent is not nudged")
end

-- ---- coding.verify ------------------------------------------------------------
local vcmd = require("verify_cmd")
local out_text
-- verify_cmd.run admits like the bash tool, then runs through vcmd.exec:
-- let admission through headless and stub the executor.
require("uv").os_setenv("BOGGART_HEADLESS_POLICY", "allow")
vcmd.exec = function() return out_text, {} end
reset()
out_text = "[exit=1]\nFAILED test_x"
do
  local r = vcmd.green("run-tests")
  ok(type(r) == "string" and r:find("verification failed", 1, true), "off: red message as before")
  ok(not r:find("failure class", 1, true), "off: no class added")
end
reset(); ladder.set_enabled("coding.verify", true)
out_text = "[exit=127]\nsh: ctest: command not found"
do
  local r = vcmd.green("ctest")
  ok(r:find("failure class: environment", 1, true), "code patterns name an environment failure")
end
out_text = "[exit=1]\nninja: build stopped: subcommand failed."
do
  ok(vcmd.green("ninja"):find("failure class: build_error", 1, true), "code patterns name a build error")
end
out_text = "[exit=1]\nassertion failed: expected 3 got 4"
script = function() return choice("f", "code_bug", 0.97) end
do
  ok(vcmd.green("t"):find("failure class: code_bug", 1, true), "jev names a code bug when patterns abstain")
end
script = nil
do
  local r = vcmd.green("t")
  ok(not r:find("failure class", 1, true), "unclassified failure leaves the message alone")
end
out_text = "[exit=0]\nok"
eq(vcmd.green("t"), true, "green stays green")

-- ---- tracker.classify ---------------------------------------------------------
reset()
tc.native{ noun = "project", action = "create", key = "LAD", name = "Ladder" }
do
  local r = tc.native{ noun = "task", action = "create", project = "LAD", title = "Spike: try jev" }
  ok(r:find("[task/open] P3", 1, true), "off: defaults apply")
end
reset(); ladder.set_enabled("tracker.classify", true)
do
  local r = tc.native{ noun = "task", action = "create", project = "LAD", title = "Spike: try jev" }
  ok(r:find("[spike/open]", 1, true), "title rule picks kind")
end
script = function(spec)
  local out = {}
  if spec.questions.kind then out.kind = { type = "choice", choice = "story", confidence = 0.95, probabilities = { story = 0.95 } } end
  if spec.questions.priority then out.priority = { type = "score", score = 1, confidence = 0.95, probabilities = { [1] = 0.95 } } end
  return out, { status = 200 }
end
do
  local r = tc.native{ noun = "task", action = "create", project = "LAD", title = "Users can export boards" }
  ok(r:find("[story/open] P2", 1, true) or r:find("[story/open] P1", 1, true), "jev fills kind and priority: " .. tostring(r))
  local r2 = tc.native{ noun = "task", action = "create", project = "LAD", title = "Explicit", kind = "task", priority = 4 }
  ok(r2:find("[task/open] P4", 1, true), "an explicit kind and priority always win")
end

-- ---- story.judge --------------------------------------------------------------
reset()
local draft = require("story.draft")
do
  eq(draft.judge("some prose", nil), nil, "off, no call: nil as before")
  eq(draft.judge("some prose", function() return "7" end), 7, "off: the model's rating")
end
ladder.set_enabled("story.judge", true)
script = function() return { r = { type = "score", score = 5, confidence = 0.9, probabilities = { [5] = 0.9 } } }, { status = 200 } end
do
  local called = false
  local v = draft.judge("some prose", function() called = true; return "3" end)
  eq(v, 6, "jev rubric: score 5 on a 1-based scale is 6")
  ok(not called, "the model is not asked")
end
script = nil
do
  eq(draft.judge("some prose", function() return "4" end), 4, "jev unavailable falls back to the model")
end

-- ---- skills.route (BRAIN-49) ------------------------------------------------------
local sr = require("skillrouter")
local real_route = sr.route
sr.route = function()
  return { { name = "story_kb", score = 5, description = "story knowledge base" },
           { name = "git_flow", score = 4.5, description = "branches and merges" } }
end
sr._auto = true
local function route_turn()
  local sess = { id = "s1" }
  return sr.select("please merge the release branch into main today", sess), sess
end
reset()
do
  local skills = route_turn()
  eq(skills and #skills, 2, "off: BM25 picks both close hits as before")
  eq(skills and skills[1], "story_kb", "off: in BM25 order")
end
reset(); ladder.set_enabled("skills.route", true)
script = function(spec)
  ok(spec.questions.s and spec.questions.s.criteria["(none)"] ~= nil, "skills.route offers a (none) option")
  return choice("s", "git_flow", 0.95)
end
do
  local skills, sess = route_turn()
  eq(skills and #skills, 1, "a confident judge names one skill")
  eq(skills and skills[1], "git_flow", "...the one it chose")
  ok(sess.routed and sess.routed.why:find("judge", 1, true), "the why says the judge routed it")
end
script = function() return choice("s", "git_flow", 0.5) end
do
  local skills = route_turn()
  eq(skills and #skills, 2, "an unsure judge falls through to BM25")
end
script = function() return choice("s", "(none)", 0.95) end
do
  local skills = route_turn()
  eq(skills and #skills, 2, "(none) falls through to BM25")
end
script = nil
do
  local skills = route_turn()
  eq(skills and #skills, 2, "no judge: BM25 as before")
end
sr.route, sr._auto = real_route, nil

-- ---- memory.recall (BRAIN-49) --------------------------------------------------------
local mem = require("memory")
local real_search = bog.store.mem_search
bog.store.mem_search = function()
  return { { title = "alpha", body = "first by fts", project = "p" },
           { title = "beta", body = "second by fts", project = "p" },
           { title = "gamma", body = "third by fts", project = "p" } }
end
local function recall_order()
  local text = mem.recall("deploy keys")
  return text:find("# alpha", 1, true), text:find("# beta", 1, true), text:find("# gamma", 1, true)
end
local function scores(conf, a, b, c)
  return function()
    local function s(v) return { type = "score", score = v, confidence = conf, probabilities = { [v] = conf } } end
    return { m1 = s(a), m2 = s(b), m3 = s(c) }, { status = 200 }
  end
end
reset()
do
  local a, b, c = recall_order()
  ok(a < b and b < c, "off: full-text order as before")
end
reset(); ladder.set_enabled("memory.recall", true)
script = scores(0.9, 0, 3, 1)
do
  local a, b, c = recall_order()
  ok(b < c and c < a, "a confident judge reranks: beta, gamma, alpha")
end
script = scores(0.3, 0, 3, 1)
do
  local a, b, c = recall_order()
  ok(a < b and b < c, "an unsure judge keeps the full-text order")
end
script = nil
do
  local a, b, c = recall_order()
  ok(a < b and b < c, "no judge: full-text order")
end
bog.store.mem_search = real_search

-- ---- perm.bash (BRAIN-49) --------------------------------------------------------------
local perm = require("perm")
local ws = require("uv").cwd()
local auto = perm.thread_state("auto", { thread_id = "lad", workspace = ws })
local smart = perm.thread_state("smart", { thread_id = "lad", workspace = ws })
local function noul(p) return function() return { d = { type = "noul", noul = p } }, { status = 200 } end end
reset()
do
  eq((perm.decide("bash", { command = "rm -rf build" }, auto)), "allow", "off: auto mode runs bash as before")
end
reset(); ladder.set_enabled("perm.bash", true)
do
  local v, why = perm.decide("bash", { command = "rm -rf build" }, auto)
  eq(v, "ask", "code patterns: a recursive delete asks first in auto mode")
  ok(why and why:find("perm.bash", 1, true), "...and says why")
  eq((perm.decide("bash", { command = "rm my-ref.txt" }, auto)), "allow", "a dash inside a file name is not a flag")
end
script = noul(0.97)
do
  eq((perm.decide("bash", { command = "./scripts/wipe-cache" }, auto)), "ask", "a confident 'destructive' asks")
end
script = noul(0.02)
do
  eq((perm.decide("bash", { command = "ls -la" }, auto)), "allow", "a confident 'safe' changes nothing")
end
script = noul(0.6)
do
  eq((perm.decide("bash", { command = "./scripts/wipe-cache" }, auto)), "allow", "an unsure judge leaves the allow")
end
script = nil
do
  eq((perm.decide("bash", { command = "./scripts/wipe-cache" }, auto)), "allow", "no judge: the allow stands")
  eq((perm.decide("bash", { command = "ls" }, smart)), "ask", "smart mode still asks as before")
end
script = noul(0.02)
do
  eq((perm.decide("bash", { command = "rm -rf build" }, smart)), "ask", "the site never turns an ask into an allow")
end

-- ---- choose.capture (BRAIN-49) --------------------------------------------------------
local CH = require("choose")
local function session(text)
  return { messages = { { role = "user", content = "go" }, { role = "assistant", content = text } } }
end
local summary = "Done. Changed:\n\n- lua/a.lua\n- lua/b.lua\n"
local question = "Which should I do next?\n\n1. Ship it\n2. Write more tests\n"
local function noul_a(p) return function() return { a = { type = "noul", noul = p } }, { status = 200 } end end
reset()
do
  ok(CH.capture_from_session(session(summary)) ~= nil, "off: the heuristic offers a summary list as a menu, as before")
end
reset(); ladder.set_enabled("choose.capture", true)
script = noul_a(0.03)
do
  eq(CH.capture_from_session(session(summary)), nil, "a confident 'not a question' drops the menu")
end
script = noul_a(0.97)
do
  local rec = CH.capture_from_session(session(question))
  ok(rec and #rec.options == 2, "a confident 'asks to pick' keeps the menu")
end
script = noul_a(0.4)
do
  ok(CH.capture_from_session(session(summary)) ~= nil, "an unsure judge keeps the heuristic's menu")
end
script = nil
do
  ok(CH.capture_from_session(session(summary)) ~= nil, "no judge: the heuristic's menu stands")
end
local asked = 0
script = function() asked = asked + 1; return noul_a(0.03)() end
do
  eq(CH.capture_from_session(session("All done, nothing to choose.")), nil, "no list: nothing to capture")
  eq(asked, 0, "...and the judge is not asked when the heuristic found no menu")
end

-- ---- exit.finished (BRAIN-49) ---------------------------------------------------------
-- A child with no checker that answers "I'll get to it" used to pass its exit
-- contract. Run through the real thread._run on a scripted model: the first
-- answer only promises, the second does the work.
pcall(bog.store.open)
local th = bog.thread or require("thread")
local function scripted(replies)
  local n = 0
  return function(_body, sink)
    n = n + 1
    local t = replies[math.min(n, #replies)]
    sink(t)
    return { role = "assistant", content = { { type = "text", text = t } },
             usage = { output_tokens = 6, input_tokens = 20 } }, "end_turn"
  end, function() return n end
end
local AGENT = 880000 + (os.time() % 10000)
local function child(replies)
  AGENT = AGENT + 1
  local stream, turns = scripted(replies)
  local rec = { id = AGENT, run_id = AGENT, spec_name = "worker", max_attempts = 2,
    session = { id = AGENT, model = "mock", messages = {}, max_tokens = 100 } }
  rec.opts = { run_id = AGENT, stream = stream, system = function() return "" end, tools = function() return {} end }
  local okr, ok, _text, why = pcall(th._run, rec, "Summarise the three open bugs")
  assert(okr, tostring(ok))
  return ok, why, turns(), rec
end
local PROMISE, WORK = "I'll look into the bugs and report back later.", "The three open bugs are A, B and C."
local function noul_f(p) return function() return { f = { type = "noul", noul = p } }, { status = 200 } end end
reset()
do
  local ok_, _, turns = child({ PROMISE })
  ok(ok_ and turns == 1, "off: a promise with no checker passes the contract, as before")
end
reset(); ladder.set_enabled("exit.finished", true)
local verdicts = { 0.03, 0.97 }
local asked_f = 0
script = function() asked_f = asked_f + 1; return noul_f(verdicts[asked_f] or 0.97)() end
do
  local ok_, _, turns, rec = child({ PROMISE, WORK })
  ok(ok_, "the retried answer that does the work passes")
  eq(turns, 2, "a confident 'unfinished' fails the first answer and the child retries")
  eq(asked_f, 2, "both answers were judged")
  local nudged = false
  for _, m in ipairs(rec.session.messages) do
    local c = type(m.content) == "string" and m.content or bog.json.encode(m.content)
    if c:find("does not finish the task (exit.finished", 1, true) then nudged = true end
  end
  ok(nudged, "the retry tells the child why")
end
reset(); ladder.set_enabled("exit.finished", true)
script = noul_f(0.03)
do
  local ok_, why = child({ PROMISE })
  ok(not ok_ and tostring(why):find("exit.finished", 1, true), "still unfinished after the retry: the child fails, saying why")
end
script = noul_f(0.4)
do
  local ok_, _, turns = child({ PROMISE })
  ok(ok_ and turns == 1, "an unsure judge leaves the answer accepted")
end
script = nil
do
  local ok_, _, turns = child({ PROMISE })
  ok(ok_ and turns == 1, "no judge: the contract's verdict stands")
end
do
  -- a contract that already fails is never turned into a pass
  local d, v, why = th.check_exit_contract({ exit_task = "x", answer_text = "y" }, "max_rounds")
  ok(d == false and v == false and why, "a budget stop still fails without asking")
end
asked_f = 0
script = function() asked_f = asked_f + 1; return noul_f(0.97)() end
do
  th.check_exit_contract({ exit_task = "x", answer_text = "y" }, "before")
  eq(asked_f, 0, "a code answer (no model turn) is not judged")
end

bog.store.kv_get, bog.store.kv_set = real_get, real_set
io.write(string.format("ladder_sites: %d passed, %d failed\n", passed, failed))
if failed > 0 then os.exit(1) end
