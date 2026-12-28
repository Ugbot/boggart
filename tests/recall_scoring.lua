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

-- 9. Scopes: a crew memory is its members' alone, in any project (BTEAM-27).
bog.db:run("DELETE FROM memory")
local P, access, project = require("principals"), require("access"), require("project")
local me = P.acting()
local real_acting, who = P.acting, me
P.acting = function() return who end
local function as(p, fn) who = p; local r = table.pack(pcall(fn)); who = me; assert(r[1], r[2]); return table.unpack(r, 2, r.n) end
assert(access.join("human:ana", "eng"))
assert(access.join("human:bo", "ops"))
local T = mem.tools
local real_current, proj_now = project.current, "p1"
project.current = function() return proj_now end
local said = as("human:ana", function()
  return T.remember.run({ title = "runbook", body = "rotate the signing key", scope = "crew" }) end)
eq(said, "Remembered: runbook", "a member saves a crew memory, her only team implied")
ck(as("human:ana", function() return T.recall.run({ query = "signing" }) end):find("(crew eng)", 1, true),
  "she recalls it, labelled with its crew")
proj_now = "p2"
ck(as("human:ana", function() return T.recall.run({ query = "signing" }) end):find("rotate", 1, true),
  "and in another project")
for name, q in pairs({ ["full text"] = "signing", ["no query"] = "", ["LIKE"] = "%" }) do
  eq(as("human:bo", function() return T.recall.run({ query = q }) end), "(no matching memories)",
    "a non-member does not recall it: " .. name)
end
local crew_id = id_of("runbook")
eq(as("human:bo", function() return #bog.store.mem_by_ids({ crew_id }, "p2") end), 0, "nor by id, for a vector arm")
ck(not as("human:bo", mem.index_text):find("runbook", 1, true), "nor in the prompt's index")
ck(as("human:ana", mem.index_text):find("runbook", 1, true), "which has it for a member")
ck(as("human:bo", function() return T.remember.run({ title = "runbook", body = "x", scope = "crew", team = "eng" }) end)
  :find("not a member of team eng", 1, true), "a non-member cannot write it")
ck(as("human:bo", function() return T.forget.run({ title = "runbook", team = "eng" }) end)
  :find("not a member", 1, true), "or forget it")
as("human:ana", function()
  T.remember.run({ title = "runbook", body = "signing for this project" })
  T.remember.run({ title = "policy", body = "signing is required", scope = "org" })
end)
local all = as("human:ana", function() return R.rank(R.candidates("signing", "p2"), NOW) end)
eq(#all, 3, "the same title in a project and a crew are two memories")
eq(all[1].scope .. "," .. all[2].scope .. "," .. all[3].scope, "project,crew,org", "ordered project, crew, org")
local only = as("human:ana", function() return T.recall.run({ query = "signing", scope = "crew" }) end)
ck(only:find("rotate", 1, true) and not only:find("required", 1, true), "recall can ask for one scope")
ck(as("human:bo", function() return T.recall.run({ query = "signing" }) end):find("required", 1, true),
  "an org memory is everyone's")
ck(T.remember.run({ title = "t", body = "b", scope = "galaxy" }):find("scope must be", 1, true), "an unknown scope is refused")
eq(as("human:ana", function() return T.forget.run({ title = "runbook", team = "eng" }) end), "Forgot: runbook",
  "a member forgets it")
eq(#as("human:ana", function() return R.candidates("signing", "p2") end), 2, "and only the crew's is gone")
project.current, P.acting = real_current, real_acting

io.write(string.format("recall_scoring: %d/%d passed\n", count - fails, count))
os.exit(fails == 0 and 0 or 1)
