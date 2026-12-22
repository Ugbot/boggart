-- recall_scoring.lua -- recall ranks by relevance, recency and importance,
-- with per-tier decay, promotion by use and consolidation, and a vector arm
-- that adds hits by meaning (BTEAM-28, BTEAM-29; lua/recall.lua). Headless and
-- deterministic: the clock is passed in.
local fails, count = 0, 0
local function ck(c, msg) count = count + 1; if not c then fails = fails + 1; io.write("  FAIL: ", msg, "\n") end; return c end
local function eq(a, b, msg) return ck(a == b, string.format("%s (got %s, want %s)", msg, tostring(a), tostring(b))) end

local base = os.tmpname() .. "_boggart_recall"
bog.userdir = base .. "/home"
sys.mkdir_p(bog.userdir)
if bog.db then bog.db:close() end
bog.db = nil
bog.store.open()

local R = require("recall")
local mem = require("memory")
local DAY = 86400
local NOW = 2000000000

-- Put a memory and set its clock: written `age` days before NOW.
local function put(title, body, tier, age, importance)
  bog.store.mem_put(title, body, nil, { tier = tier, importance = importance })
  bog.db:run("UPDATE memory SET updated=?, created=? WHERE title=?", { NOW - age * DAY, NOW - age * DAY, title })
end
local function row(title) return bog.db:query("SELECT * FROM memory WHERE title=?", { title })[1] end
local function order(query, now)
  local out = {}
  for _, r in ipairs(R.rank(bog.store.mem_search(query), now or NOW)) do out[#out + 1] = r.title end
  return out
end

-- 1. Equal relevance: a fresh working-tier memory ranks above a month-old
-- episodic one. The bodies are the same words, so bm25 cannot tell them apart.
put("old-episode", "deploy pipeline flaked on staging", "episodic", 30)
put("fresh-work", "deploy pipeline flaked on staging", "working", 0)
local o = order("deploy pipeline staging")
eq(o[1], "fresh-work", "the fresh working memory ranks first")
eq(o[2], "old-episode", "the month-old episodic one second")
-- and the reverse write order does not change it: ranking is not insertion order
bog.db:run("DELETE FROM memory")
put("fresh-work", "deploy pipeline flaked on staging", "working", 0)
put("old-episode", "deploy pipeline flaked on staging", "episodic", 30)
eq(order("deploy pipeline staging")[1], "fresh-work", "fresh first whichever was written first")

-- 2. Tiers decay at their own rate: a day-old working memory has lost half its
-- recency, a day-old semantic one almost nothing.
local r1 = R.recency({ tier = "working", updated = NOW - DAY }, NOW)
local r2 = R.recency({ tier = "semantic", updated = NOW - DAY }, NOW)
ck(math.abs(r1 - 0.5) < 1e-9, "working halves in a day (" .. r1 .. ")")
ck(r2 > 0.99, "semantic barely moves in a day (" .. r2 .. ")")
eq(R.tier_of({}), "semantic", "a memory with no tier (written before tiers) is semantic")

-- 3. Importance breaks a tie in age and relevance.
bog.db:run("DELETE FROM memory")
put("minor", "cache eviction policy notes", "episodic", 2, 0.1)
put("major", "cache eviction policy notes", "episodic", 2, 0.9)
eq(order("cache eviction")[1], "major", "the more important memory ranks first")

-- 4. Relevance still counts: a better match beats a slightly fresher weak one.
bog.db:run("DELETE FROM memory")
put("strong", "rollback rollback rollback procedure for the rollback", "semantic", 3)
put("weak", "a passing note that mentions rollback once among many other words here", "semantic", 2)
eq(order("rollback")[1], "strong", "the strong match outranks a fresher weak one")

-- 5. Promotion: an episodic memory recalled PROMOTE_HITS times becomes
-- semantic, and then survives the decay that consolidation applies to its old
-- tier. Its unrecalled twin is forgotten.
bog.db:run("DELETE FROM memory")
put("used", "the release checklist lives in ops notes", "episodic", 1)
put("unused", "the staging password rotates on fridays", "episodic", 1)
for i = 1, R.PROMOTE_HITS do
  local text = mem.recall("release checklist", { now = NOW + i })
  ck(text:find("used", 1, true), "recall " .. i .. " returns it")
end
eq(row("used").tier, "semantic", "promoted to semantic after " .. R.PROMOTE_HITS .. " recalls")
eq(row("unused").tier, "episodic", "the unrecalled one stays episodic")
-- a peek is not a use
mem.recall("staging password", { now = NOW, peek = true })
eq(row("unused").hits, 0, "a peek counts no hit")
-- 60 days on: past episodic's forget point (~46 days), well inside semantic's
local later = NOW + 60 * DAY
local gone = R.sweep(later)
eq(gone, 1, "consolidation forgets one memory")
ck(row("used") ~= nil, "the promoted memory survives its old tier's decay as semantic")
ck(row("unused") == nil, "the unpromoted episodic one is forgotten")

-- 6. Importance exempts from consolidation; semantic is never swept.
put("keep", "incident review: always page the on-call", "working", 10, 0.9)
put("drop", "scratch: try the other flag", "working", 10)
put("fact", "the build uses ninja", "semantic", 3650)
R.sweep(NOW)
ck(row("keep") ~= nil, "an important working memory is kept")
ck(row("drop") == nil, "an unimportant ten-day-old working memory is forgotten")
ck(row("fact") ~= nil, "a ten-year-old semantic fact is never swept")

-- 7. The remember tool takes a tier and refuses a bad one.
local T = mem.tools.remember
eq(T.run({ title = "t1", body = "b", tier = "working", importance = 0.3 }), "Remembered: t1", "remember with a tier")
eq(row("t1").tier, "working", "the tier is stored")
ck(math.abs(row("t1").importance - 0.3) < 1e-9, "the importance is stored")
T.run({ title = "t1", body = "reworded" })
eq(row("t1").tier, "working", "rewording keeps the tier")
ck(T.run({ title = "t2", body = "b", tier = "forever" }):find("Tool error", 1, true), "an unknown tier is refused")
ck(T.run({ title = "t3", body = "b", importance = 2 }):find("Tool error", 1, true), "importance over 1 is refused")

-- 8. The vector arm: hits by meaning join the full-text ones, within scope.
bog.db:run("DELETE FROM memory")
put("strong", "rollback rollback rollback procedure for the rollback", "semantic", 3)
put("weak", "a passing note that mentions rollback once among many other words here", "semantic", 2)
put("meaning", "to undo a bad deploy, redeploy the previous build", "semantic", 2)
bog.store.mem_put("elsewhere", "revert steps for another project", "other-project", {})
local function id_of(title) return bog.db:query("SELECT id FROM memory WHERE title=?", { title })[1].id end
local arm_calls = 0
R.set_arm(function(query, project, limit)
  arm_calls = arm_calls + 1
  ck(type(limit) == "number" and limit > 0, "the arm is given a limit")
  return { { id = id_of("meaning"), similarity = 0.9 }, { id = id_of("weak"), similarity = 1.0 },
           { id = id_of("elsewhere"), similarity = 1.0 }, { id = "junk" } }
end, "test")
eq(R.arm_name(), "test", "the arm is registered")
local ranked = R.rank(R.candidates("rollback", nil), NOW)
local titles = {}
for _, r in ipairs(ranked) do titles[#titles + 1] = r.title end
local joined = "," .. table.concat(titles, ",") .. ","
ck(joined:find(",meaning,", 1, true), "a memory sharing no words with the query is found by the arm: " .. joined)
ck(not joined:find(",elsewhere,", 1, true), "but not one from another project: " .. joined)
eq(titles[1], "weak", "the arm's similarity lifts a weak full-text match above a strong one")
local m
for _, r in ipairs(ranked) do if r.title == "meaning" then m = r end end
ck(m and math.abs(m.score - R.score(m, 0.9, NOW)) < 1e-9, "an arm-only hit's relevance is its similarity")
local text = mem.recall("rollback", { now = NOW, peek = true })
ck(text:find("redeploy the previous build", 1, true), "recall shows the arm's hit")
R.set_arm(function() error("index down") end, "broken")
eq(R.rank(R.candidates("rollback", nil), NOW)[1].title, "strong", "an arm that fails leaves full-text ranking as it was")
ck(mem.recall("rollback", { now = NOW, peek = true }):find("rollback procedure", 1, true), "and recall still answers")
R.set_arm(nil)
eq(R.arm_name(), nil, "the arm is removed")
ck(not mem.recall("rollback", { now = NOW, peek = true }):find("redeploy", 1, true), "without it, full text alone")
ck(arm_calls >= 2, "the arm was asked")

io.write(string.format("recall_scoring: %d/%d passed\n", count - fails, count))
os.exit(fails == 0 and 0 or 1)
