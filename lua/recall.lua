-- recall.lua -- how memory recall ranks, promotes and forgets (BTEAM-28, BTEAM-29).
--
-- Full-text order alone answered "which memory mentions these words most",
-- and a note from this morning about the bug being fixed ranked level with
-- one from a finished project last spring. A recall is scored instead:
--
--   score = w.relevance * relevance + w.recency * recency + w.importance * importance
--
--   relevance   the FTS5 bm25 rank against the best match of this recall (0..1);
--               1 for every row when there is no full-text query. With a
--               vector arm (below), the larger of that and the row's
--               similarity to the query, so a memory that says the same thing
--               in other words is not scored as no match at all
--   recency     0.5 ^ (age / half_life of the row's tier), age measured from
--               the later of its last write and its last use by a recall
--   importance  what the writer said it weighs (0..1, default 0.5)
--
-- Tiers say how long something stays current:
--   working     what is being done now: half-life a day
--   episodic    what happened: a week
--   semantic    what is known: three months (every memory written before
--               tiers, and the default for `remember`)
--   procedural  how things are done: a year
--
-- Use moves a memory up: each recall that returns a memory counts a hit, and
-- PROMOTE_HITS hits in working or episodic move it one tier up, onto the
-- longer half-life. Consolidation (sweep) forgets working and episodic
-- memories whose recency has fallen under FORGET_BELOW unless they were marked
-- important; semantic and procedural memories are never swept. So a memory
-- that keeps being used survives the decay that removes one that is not.
--
-- The own-project-first rule of lua/store.lua still holds: scores order rows
-- within the current project and within global, never global above own.
--
-- The vector arm. Full text finds a memory only by the words it shares with
-- the query. An arm is a function an extension registers (M.set_arm) that
-- answers, for a query and project, memories by meaning:
--
--   arm(query, project, limit) -> { { id = <memory id>, similarity = 0..1 }, ... }
--
-- Its hits join the full-text candidates (fetched by id, within the same
-- project scope, so an arm cannot surface another project's memories) and its
-- similarity feeds relevance. An arm that errors, is slow to load or answers
-- nothing leaves recall as full text alone: the arm can only add.
--
-- Everything takes `now` so a test can move the clock without sleeping.
local M = {}

M.ARM_LIMIT = 20

local DAY = 86400

M.TIERS = {
  working    = { half_life = 1 * DAY },
  episodic   = { half_life = 7 * DAY },
  semantic   = { half_life = 90 * DAY },
  procedural = { half_life = 365 * DAY },
}
M.DEFAULT_TIER = "semantic"
M.DEFAULT_IMPORTANCE = 0.5
M.WEIGHTS = { relevance = 0.5, recency = 0.3, importance = 0.2 }

-- Hits in a tier before a memory moves to the next one.
M.PROMOTE_HITS = 3
M.PROMOTE = {
  working  = { hits = M.PROMOTE_HITS, to = "episodic" },
  episodic = { hits = M.PROMOTE_HITS, to = "semantic" },
}
-- Recency under which consolidation forgets a working or episodic memory
-- (about 6.6 half-lives), and the importance that exempts one.
M.FORGET_BELOW = 0.01
M.KEEP_IMPORTANCE = 0.8
M.SWEPT = { "working", "episodic" }

function M.now() return os.time() end

function M.valid_tier(t) return type(t) == "string" and M.TIERS[t] ~= nil end

function M.tier_of(row) return M.valid_tier(row.tier) and row.tier or M.DEFAULT_TIER end

function M.recency(row, now)
  local at = math.max(tonumber(row.updated) or 0, tonumber(row.accessed) or 0)
  local age = math.max(0, (now or M.now()) - at)
  return 0.5 ^ (age / M.TIERS[M.tier_of(row)].half_life)
end

local function clamp01(x) return math.max(0, math.min(1, x)) end

-- relevance of each row against the best rank in the set. bm25 ranks are
-- negative, more negative being better; a set with no ranks is all 1. In a
-- ranked set, a row with no rank came from the vector arm only: no words in
-- common, so its relevance is its similarity alone.
local function relevances(rows)
  local best
  for _, r in ipairs(rows) do
    local k = tonumber(r.rank)
    if k and (not best or k < best) then best = k end
  end
  local out = {}
  for i, r in ipairs(rows) do
    local k = tonumber(r.rank)
    if not best or best >= 0 then out[i] = 1
    elseif not k then out[i] = 0
    else out[i] = clamp01(k / best) end
    local sim = tonumber(r.similarity)
    if sim then out[i] = math.max(out[i], clamp01(sim)) end
  end
  return out
end

-- ---- the vector arm ------------------------------------------------------------

local arm, arm_name

-- set_arm(fn, name?): register the vector arm (nil to remove it).
function M.set_arm(fn, name)
  if fn ~= nil and type(fn) ~= "function" then error("recall.set_arm: a function or nil", 2) end
  arm, arm_name = fn, fn and (name or "vector") or nil
end

function M.arm_name() return arm_name end

-- candidates(query, project) -> rows: full-text matches, plus what the arm
-- found, each row carrying .similarity when the arm scored it.
function M.candidates(query, project)
  local rows = bog.store.mem_search(query, project)
  if not arm or type(query) ~= "string" or query:match("^%s*$") then return rows end
  local ok, hits = pcall(arm, query, project, M.ARM_LIMIT)
  if not ok or type(hits) ~= "table" then return rows end
  local sim, missing = {}, {}
  for _, h in ipairs(hits) do
    local id = type(h) == "table" and math.tointeger(tonumber(h.id))
    local s = type(h) == "table" and tonumber(h.similarity)
    if id and s and (sim[id] == nil or s > sim[id]) then sim[id] = s end
  end
  local have = {}
  for _, r in ipairs(rows) do
    have[r.id] = true
    if sim[r.id] then r.similarity = sim[r.id] end
  end
  for id in pairs(sim) do if not have[id] then missing[#missing + 1] = id end end
  if #missing > 0 then
    table.sort(missing)
    for _, r in ipairs(bog.store.mem_by_ids(missing, project)) do
      r.similarity = sim[r.id]
      rows[#rows + 1] = r
    end
  end
  return rows
end

-- score(row, relevance, now) -> number
function M.score(row, rel, now)
  local w = M.WEIGHTS
  local imp = tonumber(row.importance)
  imp = imp and clamp01(imp) or M.DEFAULT_IMPORTANCE
  return w.relevance * (rel or 1) + w.recency * M.recency(row, now) + w.importance * imp
end

-- rank(rows, now) -> rows, sorted, each carrying .score. Own-project rows stay
-- ahead of crew ones, and those ahead of global ones, whatever they score
-- (lua/store.lua's rule).
local GROUP = { project = 1, crew = 2, org = 3 }
function M.rank(rows, now)
  now = now or M.now()
  local rel = relevances(rows)
  local order = {}
  for i, r in ipairs(rows) do
    r.score = M.score(r, rel[i], now)
    order[i] = { row = r, i = i }
  end
  table.sort(order, function(a, b)
    local ga = GROUP[a.row.scope] or (a.row.project == nil and 3 or 1)
    local gb = GROUP[b.row.scope] or (b.row.project == nil and 3 or 1)
    if ga ~= gb then return ga < gb end
    if a.row.score ~= b.row.score then return a.row.score > b.row.score end
    return a.i < b.i
  end)
  local out = {}
  for i, o in ipairs(order) do out[i] = o.row end
  return out
end

-- touch(rows, now): the rows a recall returned were used.
function M.touch(rows, now)
  local ids = {}
  for _, r in ipairs(rows) do if r.id then ids[#ids + 1] = r.id end end
  if #ids > 0 then bog.store.mem_touch(ids, now or M.now(), M.PROMOTE) end
end

-- expired_before(tier, now) -> the time a memory of the tier must have been
-- written or used after, or its recency is under FORGET_BELOW.
function M.expired_before(tier, now)
  local max_age = M.TIERS[tier].half_life * (math.log(1 / M.FORGET_BELOW) / math.log(2))
  return (now or M.now()) - math.floor(max_age)
end

-- sweep(now, spare?) -> number forgotten, over every project. spare: seconds
-- more that expired working memories are left for a serve to summarise
-- (lua/consolidate.lua).
function M.sweep(now, spare)
  now = now or M.now()
  local n = 0
  for _, tier in ipairs(M.SWEPT) do
    local before = M.expired_before(tier, now) - (tier == "working" and spare or 0)
    n = n + bog.store.mem_sweep(tier, before, M.KEEP_IMPORTANCE)
  end
  return n
end

return M
