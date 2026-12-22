-- recall.lua -- how memory recall ranks, promotes and forgets (BTEAM-28, BTEAM-29).
--
-- Full-text order alone answered "which memory mentions these words most",
-- and a note from this morning about the bug being fixed ranked level with
-- one from a finished project last spring. A recall is scored instead:
--
--   score = w.relevance * relevance + w.recency * recency + w.importance * importance
--
--   relevance   the FTS5 bm25 rank against the best match of this recall (0..1);
--               1 for every row when there is no full-text query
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
-- Everything takes `now` so a test can move the clock without sleeping.
local M = {}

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
-- negative, more negative being better; a set with no ranks is all 1.
local function relevances(rows)
  local best
  for _, r in ipairs(rows) do
    local k = tonumber(r.rank)
    if k and (not best or k < best) then best = k end
  end
  local out = {}
  for i, r in ipairs(rows) do
    local k = tonumber(r.rank)
    if not k or not best or best >= 0 then out[i] = 1
    else out[i] = clamp01(k / best) end
  end
  return out
end

-- score(row, relevance, now) -> number
function M.score(row, rel, now)
  local w = M.WEIGHTS
  local imp = tonumber(row.importance)
  imp = imp and clamp01(imp) or M.DEFAULT_IMPORTANCE
  return w.relevance * (rel or 1) + w.recency * M.recency(row, now) + w.importance * imp
end

-- rank(rows, now) -> rows, sorted, each carrying .score. Own-project rows stay
-- ahead of global ones whatever they score (lua/store.lua's rule).
function M.rank(rows, now)
  now = now or M.now()
  local rel = relevances(rows)
  local order = {}
  for i, r in ipairs(rows) do
    r.score = M.score(r, rel[i], now)
    order[i] = { row = r, i = i }
  end
  table.sort(order, function(a, b)
    local ga, gb = a.row.project == nil, b.row.project == nil
    if ga ~= gb then return gb end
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

-- sweep(now) -> number forgotten. Consolidation over every project.
function M.sweep(now)
  now = now or M.now()
  local n = 0
  for _, tier in ipairs(M.SWEPT) do
    -- the age at which recency reaches FORGET_BELOW
    local max_age = M.TIERS[tier].half_life * (math.log(1 / M.FORGET_BELOW) / math.log(2))
    n = n + bog.store.mem_sweep(tier, now - math.floor(max_age), M.KEEP_IMPORTANCE)
  end
  return n
end

return M
