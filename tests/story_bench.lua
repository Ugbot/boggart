-- story_bench: the `story bench` harness (milestone M7, BSTORY-8). Injected
-- contradictions in a fixed fixture measure detector recall and false alarms
-- without touching a real book; slop tells per 1k words, chapter-over-chapter
-- degradation and shrinkage, and named groups compared side by side. Every
-- number is the same on every run.
-- ctest reuses HOME per suite: start from empty st_* tables.
for _, t in ipairs{ "st_entity", "st_alias", "st_event", "st_delta", "st_fact", "st_knows", "st_promise",
                    "st_exemption", "st_proposal", "st_change", "st_seq", "st_fts",
                    "st_dimension", "st_ledger", "st_assumption", "st_rule", "st_scene", "st_beat" } do
  bog.db:run("DROP TABLE IF EXISTS " .. t)
end
local sc, bench, sm = require("story.core"), require("story.bench"), require("story.model")
local passed, failed = 0, 0
local function ok(c, n) if c then passed = passed + 1 else failed = failed + 1; io.write("FAIL: ", n, "\n") end end
local function has(s, needle, n) ok(type(s) == "string" and s:find(needle, 1, true) ~= nil, n .. " -- got: " .. tostring(s)) end
local function iserr(s, n) ok(type(s) == "string" and s:find("^Error:") ~= nil, n .. " -- got: " .. tostring(s)) end

local base = os.getenv("HOME") .. "/stb-book-" .. tostring(os.time())
local B, i = base, 0
while sys.stat(B) do i = i + 1; B = base .. "-" .. i end
local function put(path, text)
  sys.mkdir_p(path:match("^(.*)/[^/]+$"))
  local f = assert(io.open(path, "wb")); f:write(text); f:close()
end
put(B .. "/.boggart/story.json", [[{"title":"Bench","manuscript":{"glob":["chapters/*.md"],"number":"^(%d+)","prefer":[""],"done":[""]}}]])
local function A(a) a.book = B; a._author = true; return sc.call(a) end

-- a real book's model, which the bench must leave alone
A{ noun = "entity", action = "add", kind = "character", name = "Vera" }
local mine = sm.q("SELECT COUNT(*) AS n FROM st_entity WHERE book <> ?", { bench.SCRATCH })[1].n

-- ---- detect: injected contradictions --------------------------------------------------------------------
local r = assert(bench.run_detect())
ok(r.baseline == 0, "the clean fixture has no findings (got " .. r.baseline .. ")")
ok(r.total == #bench.INJECTIONS and r.total >= 10, "one injected flaw per detector")
for _, c in ipairs(r.cases) do
  ok(c.found, "injected " .. c.kind .. " is detected")
  ok(c.extra == 0, "injected " .. c.kind .. " raises no other finding")
end
ok(r.recall == 1, "recall is 100% on the fixture")
ok(r.combined.found == r.combined.total, "every flaw found when all are injected at once: missed "
  .. table.concat(r.combined.missed, ","))
local r2 = assert(bench.run_detect())
ok(r2.recall == r.recall and r2.false_alarms == r.false_alarms, "the same numbers on a second run")
ok(sm.q("SELECT COUNT(*) AS n FROM st_entity WHERE book = ?", { bench.SCRATCH })[1].n == 0, "the scratch book is cleaned up")
ok(sm.q("SELECT COUNT(*) AS n FROM st_entity WHERE book <> ?", { bench.SCRATCH })[1].n == mine, "the real book is untouched")
-- a detector that stops working shows up as lost recall
local det = require("story.detect")
local saved = det.DETECTORS["two-places"]
det.DETECTORS["two-places"] = function() end
local broken = assert(bench.run_detect())
det.DETECTORS["two-places"] = saved
ok(broken.found == r.found - 1, "a silenced detector costs one case")
has(bench.report_detect(broken), "✗ two-places", "and the report names it")

-- ---- prose: the same slips written on the page, read back by extraction -----------------------------------------
local pr = assert(bench.run_prose())
ok(pr.total == #bench.PROSE - 1 and pr.total >= 6, "a case per prose-level detector, beside the clean chapter")
for _, c in ipairs(pr.cases) do
  if c.kind ~= "clean" then ok(c.found, "prose: " .. c.kind .. " (" .. c.what .. ") is found") end
  ok(c.extra == 0, "prose: " .. c.kind .. " raises nothing else")
end
ok(pr.clean == 0, "the clean chapter reads back with no finding")
ok(pr.recall == 1, "with a perfect reader every slip on the page is caught")
local rp = bench.report_prose(pr)
has(rp, "recall 6/6 (100%)", "the prose report")
has(rp, "✓ pov-leak", "names each case")
has(rp, "reader: oracle", "and who read it")
local pr2 = assert(bench.run_prose())
ok(pr2.found == pr.found and pr2.false_alarms == pr.false_alarms, "the same numbers on a second run")
-- the bench measures the reading: a reader that sees nothing finds nothing
local blind = assert(bench.run_prose(function() return "", "end_turn" end))
ok(blind.found == 0, "a blind reader catches no slip -- got " .. blind.found)
-- and what is downstream of it: a silenced canon check costs its case
local sx = require("story.extract")
local saved_cf = sx.check_fact
sx.check_fact = function() end
local nocheck = assert(bench.run_prose())
sx.check_fact = saved_cf
ok(nocheck.found == pr.found - 1, "a silenced canon-fact check costs one case")
has(bench.report_prose(nocheck), "✗ contradicts-fact", "and the report names it")
ok(sm.q("SELECT COUNT(*) AS n FROM st_entity WHERE book = ?", { bench.SCRATCH })[1].n == 0, "the prose scratch book is cleaned up")
ok(sm.q("SELECT COUNT(*) AS n FROM st_proposal WHERE book = ?", { bench.SCRATCH })[1].n == 0, "with its proposals")
ok(sm.q("SELECT COUNT(*) AS n FROM st_entity WHERE book <> ?", { bench.SCRATCH })[1].n == mine, "the real book is untouched")

-- ---- canon: the canon check on labelled passages ------------------------------------------------------------
local asked = 0
local function reader_of(answer)
  return function(user, system)
    asked = asked + 1
    ok(system == require("story.extract").CHECK_SYSTEM, "canon: the checker's own instructions")
    for _, c in ipairs(bench.CANON) do if user:find(c.text, 1, true) then return answer(c, user), "end_turn" end end
  end
end
local function quote(c) return '"' .. c.text:match("^[^%.]+") .. '"' end
local cr = assert(bench.run_canon(reader_of(function(c, user)
  ok(not c.breaks or user:find("\n" .. c.breaks .. " (", 1, true), "canon: the fact " .. tostring(c.breaks) .. " is put to the model")
  return c.breaks and ("CONTRADICTS " .. c.breaks .. ": " .. quote(c)) or "NO"
end)))
ok(asked == #bench.CANON and cr.total == #bench.CANON_FACTS and cr.clean == cr.total, "canon: a call a passage, half of them clean")
ok(cr.found == cr.total and cr.false_alarms == 0 and cr.unread == 0, "canon: a right reader scores full marks")
has(bench.report_canon(cr, "x"), "found 12 of 12 contradictions, 0 false alarms", "canon: the report")
local eager = assert(bench.run_canon(reader_of(function(c, user)
  return "CONTRADICTS " .. (user:match("\n(F%d+) %(") or "F1") .. ": " .. quote(c)
end)))
ok(eager.false_alarms >= eager.clean and eager.found < eager.total, "canon: one that always objects does not")
local dumb = assert(bench.run_canon(reader_of(function() return "" end)))
ok(dumb.found == 0 and dumb.unread == #bench.CANON, "canon: an empty answer is not a pass")
ok(sm.q("SELECT COUNT(*) AS n FROM st_fact WHERE book = ?", { bench.SCRATCH })[1].n == 0, "canon: the scratch book is cleaned up")

-- ---- slop and degradation over the book's chapters -------------------------------------------------------
local clean = "Vera crossed the yard and counted the crates. The guard looked at the list and nodded. "
  .. "She took the stairs two at a time, past the kitchens, and found Moth asleep on the ledger.\n"
local sloppy = "A wave of dread hung in the air. Something shifted. It was a testament to her nerve, a tapestry of "
  .. "fear, and she couldn't help but delve into the silence. Little did she know.\n"
put(B .. "/chapters/01.md", "# One\n\n" .. clean:rep(6))
put(B .. "/chapters/02.md", "# Two\n\n" .. clean:rep(6))
put(B .. "/chapters/03.md", "# Three\n\n" .. clean:rep(3) .. sloppy:rep(3))
put(B .. "/chapters/04.md", "# Four\n\n" .. sloppy:rep(2))
local s0 = bench.score_text(clean)
ok(s0.tells == 0 and s0.per_1k == 0, "clean prose scores no tells")
local s1 = bench.score_text(sloppy)
ok(s1.tells >= 6 and s1.per_1k > 100, "slop is counted: " .. s1.tells)
ok(bench.score_text(clean:rep(4)).repeat_rate > 0.9, "a passage written four times is nearly all repeats")
ok(bench.score_text(clean .. "<!-- l:3.2 B4 -->").words == s0.words, "prose anchors are not words")

local out = A{ noun = "bench", action = "run", suite = "slop" }
has(out, "slop  ", "the slop report")
has(out, "ch1 ", "per chapter")
has(out, "ch4 ", "every chapter")
has(out, "! shrunk", "a chapter far shorter than the ones before is flagged")
local deg = A{ noun = "bench", action = "run", suite = "degrade" }
has(deg, "DEGRADING", "the second half reads worse than the first")
has(deg, "shrunk against the chapters before: ch4", "and names the shrunk chapter")
ok(A{ noun = "bench", action = "run", suite = "degrade" } == deg, "the same report twice")
local all = A{ noun = "bench" }
has(all, "recall 10/10 (100%)", "bench with no action runs every suite")
has(all, "degrade  (chapter over chapter)", "including degradation")

-- ---- judge: a model's score on a fixed rubric, only when asked ---------------------------------------------------
local sd = require("story.draft")
local judged = {}
sd.model_impl = function(system, user)
  judged[#judged + 1] = { system = system, user = user }
  local clean_text = user:find("counted the crates", 1, true)
  if not clean_text then return "I would rather not say.", "end_turn" end
  return string.format('{"coherence":%d,"specificity":%d,"voice":%d,"pacing":%d,"dialogue":5,"restraint":%d,'
    .. '"worst":"The guard looked at the list"}', clean_text and 8 or 3, clean_text and 7 or 2, 6, 6, clean_text and 9 or 1),
    "end_turn"
end
local jg = A{ noun = "bench", action = "run", suite = "judge" }
has(jg, "judge  (rubric v1", "suite=judge scores each chapter on the rubric")
has(jg, "judged 3 text(s)", "every chapter the judge answered for")
has(jg, "ch4            not judged: no JSON object in the answer", "an answer that is not a score is said, not guessed")
has(jg, "coherence ", "with the mean per criterion")
has(jg, "weakest: \"The guard looked at the list\"", "and the weakest sentence it quotes")
ok(judged[1].system == bench.JUDGE_SYSTEM, "the judge has its own system prompt")
has(judged[1].user, "- restraint:", "the prompt carries the rubric")
local nj = #judged
A{ noun = "bench" }
ok(#judged == nj, "suite=all makes no model call: the judge runs only when asked")
local j = bench.parse_judgement('{"coherence":12,"specificity":-1,"voice":5,"pacing":5,"dialogue":5,"restraint":5}')
ok(j and j.scores.coherence == 10 and j.scores.specificity == 0, "scores are clamped to 0..10")
ok(bench.parse_judgement('{"coherence":5}') == nil, "a missing criterion is not a score")

-- ---- compare: the writing-unit question --------------------------------------------------------------------
put(B .. "/runs/beat-1.md", clean:rep(4))
put(B .. "/runs/para-1.md", clean:rep(2) .. sloppy)
local cmp = A{ noun = "bench", action = "run", suite = "slop", compare = "beat=runs/beat-1.md;para=runs/para-1.md" }
local jc = A{ noun = "bench", action = "run", suite = "judge", compare = "beat=runs/beat-1.md;para=runs/para-1.md" }
has(jc, "  beat  judged 1 text(s): mean 6.8/10", "judge compares groups too")
has(cmp, "beat ", "each group is scored")
has(cmp, "fewest tells: beat", "and the cleaner one named")
iserr(A{ noun = "bench", action = "run", suite = "slop", paths = "runs/missing.md" }, "a missing file is an error")
iserr(A{ noun = "bench", action = "run", suite = "nope" }, "an unknown suite is an error")
has(require("story.view").HELP, "/story bench run", "the /story help names the bench")
has(sc.tool.input_schema.properties.noun.description, "bench", "and the tool's nouns include it")

-- ---- consistency: errors per 1k words in stories written from a prompt set (stub models) ---------------------
do
  local json, cy = require("json"), require("story.consistency")
  local SET = sys.cwd() .. "/tests/fixtures/story/consistency_prompts.jsonl"
  -- a fresh home for the runs: ctest reuses HOME
  local home = B .. "/home"
  local dir = cy.dir
  cy.dir = function() return home .. "/consistency" end
  local FERRY = "Oda could not swim. " .. ("The river ran on. "):rep(23) .. "She swam to shore."          -- 100 words
  local CLOCK = ("The square was quiet. "):rep(24) .. "The clock struck ten."                                  -- 100 words
  local ORCHARD = ("The apples fell all week. "):rep(10)                                                       -- 50 words
  local calls, answers = {}, {}
  sd.model_impl = function(system, user, opts)
    local judge = system == cy.JUDGE_SYSTEM
    local body = judge and user:match("## Prompt\n(.-)\n\n## Story") or user
    local id = body:find("Oda", 1, true) and "ferry" or body:find("clock", 1, true) and "clock" or "orchard"
    calls[#calls + 1] = { what = (judge and "judge " or "write ") .. id, model = opts.model, user = user }
    local a = answers[(judge and "judge " or "write ") .. id]
    if type(a) == "function" then return a() end
    return a, "end_turn"
  end
  local function made() local o = {}; for _, c in ipairs(calls) do o[#o + 1] = c.what end; return table.concat(o, ", ") end
  answers = {
    ["write ferry"] = FERRY, ["write clock"] = CLOCK, ["write orchard"] = ORCHARD,
    ["judge ferry"] = table.concat({
      '{"type":"character","a":"She swam to shore.","b":"Oda could not swim.","why":"She never learned."}',
      '{"type":"character","a":"Oda could not swim.","b":"she swam to  shore.","why":"the same, the other way round"}',
      '{"type":"premise","a":"She swam to shore.","b":"who has never learned to swim","why":"the prompt fixed it"}',
      '{"type":"detail","a":"The boat was red.","b":"The boat was blue.","why":"invented quotes"}',
      '{"type":"mood","a":"The river ran on.","b":"Oda could not swim.","why":"no such type"}' }, "\n"),
    ["judge clock"] = '[{"type":"detail","a":"The clock struck ten.","b":"The clock in the square had stopped at nine","why":"it had stopped"}]',
    ["judge orchard"] = "NONE",
  }
  local function go(x)
    calls = {}
    local a = { noun = "bench", action = "run", suite = "consistency", prompts = SET, model = "writer", judge_model = "critic" }
    for k, v in pairs(x or {}) do a[k] = v end
    return A(a)
  end
  iserr(go{ prompts = "" }, "the suite needs a prompt set")
  iserr(go{ prompts = "none.jsonl" }, "one that exists")
  iserr(go{ max_calls = 0 }, "and a cap of at least one call")
  ok(#calls == 0, "none of which costs a call")

  -- the cap stops it part way; the same command goes on
  local c1 = go{ max_calls = 3 }
  ok(made() == "write ferry, judge ferry, write clock", "a story, its judgement, the next -- got " .. made())
  ok(calls[1].model == "writer" and calls[2].model == "critic", "writer and judge are different models")
  has(c1, "stopped at the cap of 3 call(s)", "the cap is said")
  has(c1, "1 of 3 judged, 100 words: 2 error(s), 20.00 per 1k words", "and what is known so far")
  has(c1, "3 claim(s) not counted", "invented quotes, unknown types and repeats are turned down, and counted")
  local c2 = go()
  ok(made() == "judge clock, write orchard, judge orchard", "a rerun makes only the calls still missing -- got " .. made())
  has(c2, "3 of 3 judged, 250 words: 3 error(s), 12.00 per 1k words", "errors per 1k words over every story")
  has(c2, "character    1  4.00/1k", "by type")
  has(c2, "premise      1  4.00/1k", "the prompt's own facts count as evidence")
  has(c2, "detail       1  4.00/1k", "however the judge wraps its list")
  local c3 = go()
  ok(#calls == 0, "a finished run costs nothing to read again")
  has(c3, "12.00 per 1k words", "and reads the same")

  -- the record
  local path = home .. "/consistency/consistency_prompts-writer-by-critic.jsonl"
  local rows = {}
  for l in io.lines(path) do rows[#rows + 1] = json.decode(l) end
  ok(#rows == 7 and rows[1].kind == "run" and rows[1].model == "writer" and rows[1].judge_model == "critic"
    and #rows[1].set_sha256 == 64, "the record opens with exactly what was run")
  ok(rows[2].kind == "story" and rows[2].text == FERRY and rows[3].errors[1].a == "She swam to shore."
    and rows[3].errors[1].b == "Oda could not swim." and #rows[3].dropped == 3, "then every story and judgement, with its quotes")
  local sf = io.open((path:gsub("%.jsonl$", ".summary.json"))); local sum = json.decode(sf:read("a")); sf:close()
  ok(sum.complete and sum.per_1k == 12 and sum.by_type.character.errors == 1 and sum.by_type.timeline.errors == 0
    and #sum.stories == 3, "the summary is machine-readable")
  iserr(go{ name = "consistency_prompts-writer-by-critic", model = "other" }, "another model under the same name is refused")

  -- a crash mid-line costs that line only
  local text = io.open(path):read("a")
  put(path, text:sub(1, -20))
  go()
  ok(made() == "judge orchard", "a torn last line is done again -- got " .. made())
  go()
  ok(#calls == 0, "and once")

  -- failures are not results
  answers["write ferry"] = function() error("overloaded") end
  answers["judge clock"] = "I found nothing much."
  answers["judge orchard"] = function() return '{"type":"detail","a":"The apples fell all week.","b":"', "max_tokens" end
  local f1 = go{ name = "bad" }
  has(f1, "! ferry: no story:", "a story that failed is said")
  has(f1, "! clock: no judgement: no readable judgement", "a judgement that is not one is not a clean story")
  has(f1, "! orchard: no judgement: the judgement was cut off", "nor is half of one")
  has(f1, "0 of 3 judged, 0 words: no number yet", "and no number is made of them")
  answers["judge clock"], answers["judge orchard"] = "NONE", "**NONE**"
  answers["write ferry"] = FERRY
  has(go{ name = "bad", limit = 1 }, "1 of 3 judged", "limit= takes the first prompts only")
  ok(made() == "write ferry, judge ferry", "the failed ones are tried again -- got " .. made())
  for _, k in ipairs{ "ferry", "clock", "orchard" } do answers["write " .. k] = function() error("down") end end
  put(B .. "/five.jsonl", ('{"prompt":"Oda again"}\n'):rep(5))
  has(go{ name = "down", prompts = "five.jsonl" }, "stopped after 3 failed calls in a row", "a dead endpoint does not eat the cap")
  ok(#calls == 3, "it is asked three times, not five")
  answers["write ferry"] = FERRY
  answers["judge ferry"] = function() return "", "max_tokens" end
  has(go{ name = "mute", limit = 1 }, "no judgement: cut off before it answered", "thinking up to the limit is not an empty answer")
  answers["judge ferry"] = function() return '{"type":"detail","a":"', "max_tokens" end
  has(go{ name = "cut", prompts = "five.jsonl" }, "stopped after 3 judgements in a row that could not be used",
    "nor does a judge that is cut off every time")
  ok(#calls == 6, "three stories and three judgements, not five -- got " .. #calls)
  has(go{ name = "../../x" }, home .. "/consistency/x.jsonl", "a run's name cannot leave the folder")

  ok(select(2, cy.parse_set('{"id":"a","prompt":"x"}\n{"id":"a","prompt":"y"}')) == "two prompts have the id a", "ids are unique")
  ok(#assert(cy.parse_set('[{"prompt":"x"},{"prompt":"y"}]')) == 2, "a JSON array is a set too")
  cy.dir = dir
end

io.write(string.format("story_bench: %d passed, %d failed\n", passed, failed))
if failed > 0 then os.exit(1) end
