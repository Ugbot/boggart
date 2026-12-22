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

-- ---- compare: the writing-unit question --------------------------------------------------------------------
put(B .. "/runs/beat-1.md", clean:rep(4))
put(B .. "/runs/para-1.md", clean:rep(2) .. sloppy)
local cmp = A{ noun = "bench", action = "run", suite = "slop", compare = "beat=runs/beat-1.md;para=runs/para-1.md" }
has(cmp, "beat ", "each group is scored")
has(cmp, "fewest tells: beat", "and the cleaner one named")
iserr(A{ noun = "bench", action = "run", suite = "slop", paths = "runs/missing.md" }, "a missing file is an error")
iserr(A{ noun = "bench", action = "run", suite = "nope" }, "an unknown suite is an error")
has(require("story.view").HELP, "/story bench run", "the /story help names the bench")
has(sc.tool.input_schema.properties.noun.description, "bench", "and the tool's nouns include it")

io.write(string.format("story_bench: %d passed, %d failed\n", passed, failed))
if failed > 0 then os.exit(1) end
