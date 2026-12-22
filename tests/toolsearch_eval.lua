-- toolsearch_eval.lua -- hit@10 for tool search over a pinned catalog
-- (tests/fixtures/toolsearch_catalog.lua), with a floor enforced here.
--
-- hit@10: the share of queries whose expected tool is in the first ten
-- results. The old term-overlap ranking is scored alongside as the baseline
-- the hybrid ranking has to beat; both numbers are printed so a ranking
-- change shows its effect in the test log.
local TI = require("toolindex")
local fx = dofile("tests/fixtures/toolsearch_catalog.lua")

local passed, failed = 0, 0
local function ok(cond, name)
  if cond then passed = passed + 1
  else failed = failed + 1; io.write("FAIL: ", name, "\n") end
end

-- Raised only when ranking gets better; lowering it needs a reason in the
-- commit that does it.
local FLOOR = 0.95

-- The ranking tool_search used before the hybrid index: substring term
-- overlap, name hits weighing more (lua/toolsearch.lua before BBONE-109).
local function baseline(cat, query)
  local terms = {}
  for w in query:lower():gmatch("%S+") do terms[#terms + 1] = w end
  local scored = {}
  for _, c in ipairs(cat) do
    local name, desc = c.name:lower(), c.description:lower()
    local s = 0
    for _, t in ipairs(terms) do
      if name == t then s = s + 10 elseif name:find(t, 1, true) then s = s + 4 end
      if desc:find(t, 1, true) then s = s + 1 end
    end
    if s > 0 then scored[#scored + 1] = { name = c.name, s = s } end
  end
  table.sort(scored, function(a, b) if a.s ~= b.s then return a.s > b.s end return a.name < b.name end)
  local out = {}
  for i, x in ipairs(scored) do out[i] = { name = x.name } end
  return out
end

local function hit_at(k, ranker, misses)
  local hits = 0
  for _, q in ipairs(fx.queries) do
    local r = ranker(fx.tools, q[1])
    local found = false
    for i = 1, math.min(k, #r) do if r[i].name == q[2] then found = true; break end end
    if found then hits = hits + 1 elseif misses then misses[#misses + 1] = q[1] .. " -> " .. q[2] end
  end
  return hits / #fx.queries
end

ok(#fx.tools >= 200 and #fx.queries >= 50, "the pinned catalog and query set are loaded")

local misses = {}
local hybrid = hit_at(10, TI.rank, misses)
local base = hit_at(10, baseline)
local hybrid1 = hit_at(1, TI.rank)
io.write(string.format("hit@10 hybrid %.3f  baseline %.3f  (hit@1 hybrid %.3f, %d queries, %d tools)\n",
  hybrid, base, hybrid1, #fx.queries, #fx.tools))
for _, m in ipairs(misses) do io.write("  miss: ", m, "\n") end
ok(hybrid >= FLOOR, string.format("hybrid hit@10 %.3f meets the floor %.2f", hybrid, FLOOR))
ok(hybrid > base, string.format("hybrid hit@10 %.3f beats term overlap %.3f", hybrid, base))

-- ---- ranking properties the eval leans on ----------------------------------
local function top(q, n)
  local r = TI.rank(fx.tools, q)
  local out = {}
  for i = 1, math.min(n or 1, #r) do out[i] = r[i].name end
  return out
end
ok(top("renders blender scenes")[1] == "mcp__gw__execute_blender_render",
   "stemming: an inflected query finds the tool")
ok(top("mcp__github__close_issue")[1] == "mcp__github__close_issue", "an exact name ranks first")
-- "execute" is in 130 names and "blender" in four: the rare word decides
local r = top("execute blender", 4)
local all_blender = true
for _, n in ipairs(r) do if not n:find("blender", 1, true) then all_blender = false end end
ok(#r == 4 and all_blender, "a rare name word outranks a common one")

-- ---- an embedding list is fused in when a host provides one ---------------
-- A toy embedder: one dimension per concept, so "photo" lands near "image"
-- tools without sharing a word with them. It stands in for a real model and
-- shows the vector list rescuing a query the lexical list cannot.
local CONCEPTS = {
  { "photo", "screenshot" },
  { "email", "gmail", "mail", "inbox" },
}
local function embed(texts)
  local out = {}
  for i, text in ipairs(texts) do
    local v = {}
    for d, words in ipairs(CONCEPTS) do
      v[d] = 0
      for _, w in ipairs(words) do if text:lower():find(w, 1, true) then v[d] = v[d] + 1 end end
    end
    out[i] = v
  end
  return out
end
local function rank_of(name, q)
  for i, x in ipairs(TI.rank(fx.tools, q)) do if x.name == name then return i end end
  return math.huge
end
local before = rank_of("mcp__browser__screenshot", "grab a photo")
TI.set_embedder(embed)
local after = rank_of("mcp__browser__screenshot", "grab a photo")
ok(after <= 3 and after < before, string.format(
  "the vector list lifts a synonym match (rank %s -> %s)", tostring(before), tostring(after)))
ok(top("mcp__github__close_issue")[1] == "mcp__github__close_issue",
   "with vectors on, an exact name still ranks first")
local hybrid_v = hit_at(10, TI.rank)
ok(hybrid_v >= FLOOR, string.format("hit@10 with vectors %.3f still meets the floor", hybrid_v))
TI.set_embedder(function() error("embedding backend down") end)
ok(rank_of("mcp__gw__execute_blender_render", "render blender scene") == 1,
   "a failing embedder falls back to lexical ranking")
TI.set_embedder(nil)

io.write(string.format("toolsearch_eval: %d passed, %d failed\n", passed, failed))
if failed > 0 then os.exit(1) end
