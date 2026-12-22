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

io.write(string.format("story_bench: %d passed, %d failed\n", passed, failed))
if failed > 0 then os.exit(1) end
