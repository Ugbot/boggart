-- tests/ctxgraph_fresh.lua -- start a ctxgraph suite from empty graphs.
--
-- The suites use fixed session ids so their expected ids ("s/701/step/3") are
-- readable, and ctest gives each suite a persistent home (build/testhome/<suite>).
-- A second run in the same build dir would find the first run's records under
-- those ids. This clears the given sessions' graphs in the local (SQLite)
-- backend and their `graph` telemetry rows (lua/ctxgraph.lua M.count), and
-- nothing else, before a suite writes anything:
--
--   dofile("tests/ctxgraph_fresh.lua")({ 701, 702 })
--
-- Run as a suite itself (boggart --eval tests/ctxgraph_fresh.lua, BTEST-3) it
-- checks that it clears the named sessions and nothing else.
local function fresh(sids)
  local sq = require("ctxgraph.sqlite")
  assert(sq.available())   -- opens the store and ensures the tables
  local c = bog.db
  for _, sid in ipairs(sids) do
    sid = tostring(sid)
    if sq.fts then
      assert(c:run("DELETE FROM ctx_fts WHERE rowid IN (SELECT rowid FROM ctx_nodes WHERE session=?)", { sid }))
    end
    for _, t in ipairs({ "ctx_nodes", "ctx_edges", "ctx_meta" }) do
      assert(c:run("DELETE FROM " .. t .. " WHERE session=?", { sid }))
    end
    assert(c:run("DELETE FROM records WHERE kind='graph' AND run_id=?", { sid }))
  end
end

local main = type(boggart) == "table" and type(boggart.eval_file) == "string"
  and boggart.eval_file:match("ctxgraph_fresh%.lua$")
if not main then return fresh end

-- Self-test: two sessions with a node, a meta row and a graph telemetry row
-- each; clearing one leaves the other whole.
local sq = require("ctxgraph.sqlite")
assert(sq.available())
local c = bog.db
local A, B = "990001", "990002"
fresh({ A, B })
for _, sid in ipairs({ A, B }) do
  sq.put_nodes(sid, { { id = "n1", type = "note", title = "fresh " .. sid, body = "body " .. sid,
                        links = { { type = "ref", dst = "n1" } } } })
  sq.meta(sid, "k", "v")
  assert(c:run("INSERT INTO records(kind, run_id) VALUES ('graph', ?)", { sid }))
end
local function count(sid)
  local n = 0
  for _, t in ipairs({ "ctx_nodes", "ctx_edges", "ctx_meta" }) do
    n = n + c:query("SELECT COUNT(*) AS n FROM " .. t .. " WHERE session=?", { sid })[1].n
  end
  return n + c:query("SELECT COUNT(*) AS n FROM records WHERE kind='graph' AND run_id=?", { sid })[1].n
end
local before_a, before_b = count(A), count(B)
fresh({ A })
local fails = 0
local function ck(cond, msg) if not cond then fails = fails + 1; io.write("FAIL: ", msg, "\n") end end
ck(before_a >= 4, "session A was seeded (" .. before_a .. " rows)")
ck(count(A) == 0, "session A is empty after fresh (" .. count(A) .. " rows left)")
ck(count(B) == before_b, "session B is untouched")
ck(sq.get(A, "n1") == nil and sq.get(B, "n1") ~= nil, "get sees the same")
if sq.fts then
  ck(#sq.search(A, "fresh") == 0, "the search index forgot session A")
end
fresh({ B })
io.write(fails == 0 and "ok  ctxgraph_fresh\n" or ("FAILED: " .. fails .. "\n"))
return fails == 0 and 0 or 1
