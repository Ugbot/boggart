-- tests/ctxgraph_backend.lua -- the graph-memory port's contract, for any backend.
--
-- Runs every port operation (lua/ctxgraph/backend.lua) against a backend and
-- checks what the core relies on. It runs here against the SQLite backend and
-- an in-memory fake (tests/ctxgraph_fakebackend.lua), which is what shows the
-- port is not SQLite-shaped. An extension's backend reuses it unchanged:
--
--   BOGGART_GRAPH_CONTRACT=<name> boggart --eval tests/ctxgraph_backend.lua
--
-- loads the backend registered (or loadable) under <name> and checks only it.
-- Run: boggart --eval tests/ctxgraph_backend.lua
bog.store.open()
local port = require("ctxgraph.backend")
local ex = require("ctxgraph.extract")
local fails = 0
local function ck(ok, msg) if not ok then fails = fails + 1; io.write("  FAIL: ", msg, "\n") end end
local function eq(a, b, msg) ck(a == b, string.format("%s (got %s, want %s)", msg, tostring(a), tostring(b))) end

local function rec(id, typ, title, seq, extra)
  local r = { id = id, type = typ, title = title, stub = title .. " stub", seq = seq, tokens = 1,
              frontmatter = { n = seq, flag = true, label = "x" }, links = {} }
  for k, v in pairs(extra or {}) do r[k] = v end
  r.digest = r.digest or ex.sha(id)
  return r
end
local function ids(rs)
  local out = {}
  for i, r in ipairs(rs) do out[i] = r.id end
  return table.concat(out, ",")
end

local function contract(be, label)
  local function L(m) return label .. ": " .. m end
  ck(port.check(be), L("implements every operation"))
  -- a fresh pair of sessions per run: the contract runs against any backend,
  -- including persistent ones a test cannot clear, and must be re-runnable
  local sid = string.format("c-%s-%d-%d", label, os.time(), math.random(1, 1e9))
  local other = sid .. "-other"
  -- put_nodes: one batch, links included
  ck(be.put_nodes(sid, {
    rec("s/1/step/1", "step", "first step", 1, { body = "ran pytest on the zebra module", body_ref = "/tmp/x", raw = "[]" }),
    rec("s/1/step/2", "step", "second step", 2, { body = "edited the parser" }),
    rec("file/a.py", "file", "a.py", 3),
    rec("file/a.py@v1", "version", "a.py v1", 4, { links = { { type = "version_of", dst = "file/a.py" } } }),
    rec("file/a.py@v2", "version", "a.py v2", 5, { links = { { type = "version_of", dst = "file/a.py" } } }),
    rec("s/1/span/1", "span", "a span", 6, { links = { { type = "contains", dst = "s/1/step/1" },
                                                       { type = "contains", dst = "s/1/step/2" } } }),
  }), L("put_nodes"))
  ck(be.put_edges(sid, { { src = "s/1/step/1", type = "reads", dst = "file/a.py" },
                         { src = "s/1/step/2", type = "edits", dst = "file/a.py" },
                         { src = "s/1/step/2", type = "edits", dst = "file/a.py" } }), L("put_edges"))
  -- get: every LOKF field round-trips
  local r = be.get(sid, "s/1/step/1")
  ck(r and port.valid_record(r), L("get returns a valid record"))
  eq(r and r.body, "ran pytest on the zebra module", L("body round-trips"))
  eq(r and r.body_ref, "/tmp/x", L("body_ref round-trips"))
  eq(r and r.raw, "[]", L("raw round-trips"))
  eq(r and r.frontmatter.n, 1, L("a number in frontmatter round-trips"))
  eq(r and r.frontmatter.flag, true, L("a boolean in frontmatter round-trips"))
  eq(r and r.digest, ex.sha("s/1/step/1"), L("digest round-trips"))
  eq(r and r.stub, "first step stub", L("stub round-trips"))
  eq(#be.get(sid, "s/1/span/1").links, 2, L("two contains links"))
  eq(be.get(sid, "missing"), nil, L("get of an unknown id is nil"))
  -- graph walks, in seq order
  eq(ids(be.children(sid, "s/1/span/1", "contains")), "s/1/step/1,s/1/step/2", L("children by edge type"))
  eq(ids(be.children(sid, "s/1/span/1")), "s/1/step/1,s/1/step/2", L("children, any edge type"))
  eq(ids(be.referrers(sid, "file/a.py")), "s/1/step/1,s/1/step/2,file/a.py@v1,file/a.py@v2", L("referrers, deduplicated"))
  eq(ids(be.referrers(sid, "file/a.py", "edits")), "s/1/step/2", L("referrers by edge type"))
  eq(ids(be.versions(sid, "file/a.py")), "file/a.py@v1,file/a.py@v2", L("versions oldest first"))
  eq(ids(be.scan(sid, { "step" })), "s/1/step/1,s/1/step/2", L("scan by type"))
  eq(#be.scan(sid), 6, L("scan everything"))
  -- replace in place
  be.put_nodes(sid, { rec("file/a.py", "file", "a.py", 3, { stub = "a.py v2" }) })
  eq(be.get(sid, "file/a.py").stub, "a.py v2", L("an entity is replaced in place"))
  eq(#be.scan(sid, { "file" }), 1, L("...not duplicated"))
  -- a procedure (BBENCH-19 P3): steps to follow again, with what taught them
  local steps = "1. export PYTHONPATH=src\n2. python -m pytest\n"
  be.put_nodes(sid, { rec("procedure/run-tests", "procedure", "run the wombat tests", 6, { body = steps,
    links = { { type = "derived_from", dst = "s/1/step/1" } } }) })
  local p = be.get(sid, "procedure/run-tests")
  ck(p and p.type == "procedure" and port.valid_record(p), L("a procedure is a valid record"))
  eq(p and p.body, steps, L("...whose steps round-trip"))
  ck(p and #p.links == 1 and p.links[1].type == "derived_from" and p.links[1].dst == "s/1/step/1", L("...and its links"))
  eq(ids(be.scan(sid, { "procedure" })), "procedure/run-tests", L("scan finds procedures"))
  local ph = be.search(sid, "wombat", { types = { "procedure" } })
  eq(ph[1] and ph[1].type, "procedure", L("search finds procedures by type"))
  be.put_nodes(sid, { rec("procedure/run-tests", "procedure", "run the wombat tests", 6, { body = "make check\n" }) })
  eq(be.get(sid, "procedure/run-tests").body, "make check\n", L("a better procedure replaces the old one"))
  -- search: returns stubs with ids, honours limit and types
  local hs
  local hits = be.search(sid, "zebra", { limit = 5 })
  eq(hits[1] and hits[1].id, "s/1/step/1", L("search finds body text"))
  ck(hits[1] and hits[1].stub == "first step stub" and hits[1].type == "step", L("a hit carries stub and type"))
  eq(#be.search(sid, "step", { limit = 1 }), 1, L("search honours limit"))
  eq(#be.search(sid, "a.py", { types = { "version" } }), 2, L("search filters by type"))
  eq(#be.search(sid, "\"NEAR( -- *", {}), 0, L("search survives query syntax"))
  -- read modes (BBENCH-19 P1): a hit says where it lives, and only a wider
  -- mode than the default reaches past the session's own graph
  local function scopes(hs)
    local n = { session = 0, project = 0, ["global"] = 0 }
    for _, h in ipairs(hs) do local s = h.scope or "session"; n[s] = (n[s] or 0) + 1 end
    return n
  end
  if be.read_modes and be.read_modes.project then
    local mate, stranger = sid .. "-mate", sid .. "-stranger"
    local project = "/p/" .. sid
    be.set_project(sid, project); be.set_project(mate, project); be.set_project(stranger, project .. "-x")
    be.put_nodes(mate, { rec("s/2/step/1", "step", "mate step", 1, { body = "the zebra module again" }) })
    be.put_nodes(stranger, { rec("s/3/step/1", "step", "stranger step", 1, { body = "a zebra elsewhere" }) })
    for _, o in ipairs({ {}, { mode = "session" } }) do
      hs = be.search(sid, "zebra", o)
      ck(#hs == 1 and scopes(hs).session == 1, L("session mode reads this graph only (" .. #hs .. " hits)"))
    end
    hs = be.search(sid, "zebra", { mode = "project" })
    ck(#hs == 2 and scopes(hs).session == 1 and scopes(hs).project == 1, L("project mode adds the project's other graphs"))
    ck(hs[1].id == "s/1/step/1" and hs[2] and hs[2].sid == mate and hs[2].id == "s/2/step/1",
      L("...after its own, naming the graph a hit lives in"))
    eq(#be.search(sid, "zebra", { mode = "project", limit = 1 }), 1, L("...within the limit"))
    eq(#be.search(sid, "zebra", { mode = "project", exclude = { [mate] = true } }), 1, L("...leaving out excluded graphs"))
    ck(not pcall(be.search, sid, "zebra", { mode = "everything" }), L("an unknown mode is an error"))
  end
  -- claims: only add; state is the one mutation
  local claim = rec("claim/1", "claim", "a.py parses", 7, { state = "unverified",
    links = { { type = "about", dst = "file/a.py" } } })
  local id, created = be.record_claim(sid, claim)
  ck(id == "claim/1" and created, L("record_claim adds"))
  local _, again = be.record_claim(sid, rec("claim/1", "claim", "changed", 8, { state = "reproduced" }))
  ck(not again and be.get(sid, "claim/1").title == "a.py parses", L("record_claim never overwrites"))
  ck(be.set_claim_state(sid, "claim/1", "refuted"), L("set_claim_state"))
  eq(be.get(sid, "claim/1").state, "refuted", L("state changed"))
  ck(not be.set_claim_state(sid, "file/a.py", "refuted"), L("set_claim_state refuses a non-claim"))
  -- who moved the claim and on what evidence travel with the state (BBENCH-19 P5)
  ck(be.set_claim_state(sid, "claim/1", "reproduced", { actor = "user", evidence = "s/9/step/4" }),
     L("set_claim_state with actor and evidence"))
  local cl = be.get(sid, "claim/1")
  ck(cl.state == "reproduced" and cl.frontmatter.state_actor == "user" and cl.frontmatter.state_evidence == "s/9/step/4",
     L("actor and evidence recorded"))
  ck(cl.title == "a.py parses", L("...without touching the claim itself"))
  ck(be.set_claim_state(sid, "claim/1", "refuted", { actor = "policy:tests" }), L("a later change"))
  cl = be.get(sid, "claim/1")
  ck(cl.frontmatter.state_actor == "policy:tests" and cl.frontmatter.state_evidence == nil,
     L("a later change replaces, never mixes, the earlier change's fields"))
  ck(not be.set_claim_state(sid, "claim/1", "maybe"), L("an unknown state is refused"))
  ck(not be.set_claim_state(sid, "claim/1", "refuted", { actor = 7 }), L("a non-string actor is refused"))
  eq(be.get(sid, "claim/1").state, "refuted", L("a refused change leaves the state alone"))
  -- meta
  eq(be.meta(sid, "steps"), nil, L("meta unset is nil"))
  be.meta(sid, "steps", "41")
  eq(be.meta(sid, "steps"), "41", L("meta round-trips"))
  -- isolation: nothing crosses sessions
  eq(be.get(other, "s/1/step/1"), nil, L("get is scoped to the session"))
  eq(#be.scan(other), 0, L("scan is scoped to the session"))
  eq(#be.search(other, "zebra", {}), 0, L("search is scoped to the session"))
  eq(be.meta(other, "steps"), nil, L("meta is scoped to the session"))
  -- export
  local b = be.export_bundle(sid)
  eq(#b.records, 8, L("export_bundle has every record"))
  local bad = 0
  for _, x in ipairs(b.records) do if not port.valid_record(x) then bad = bad + 1 end end
  eq(bad, 0, L("every exported record is LOKF-shaped"))
end

local only = os.getenv("BOGGART_GRAPH_CONTRACT")
if only and only ~= "" then
  contract(assert(require("ctxgraph").get_backend(only)), only)
else
  contract(require("ctxgraph.sqlite"), "sqlite")
  contract(dofile("tests/ctxgraph_fakebackend.lua")(), "fake")
  -- the widest mode a backend honours, never wider than what was asked for
  eq(port.read_mode({}, "open"), "session", "a backend that lists no read modes reads its session")
  eq(port.read_mode(require("ctxgraph.sqlite"), "open"), "project", "sqlite has nothing wider than a project")
  eq(port.read_mode({ read_modes = { session = true, open = true } }, "project"), "session", "a mode is never widened")
  ck(not port.read_mode({}, "all"), "a word that is not a mode is refused")
  -- registration checks the port
  local cg = require("ctxgraph")
  ck(not cg.register_backend("broken", { put_nodes = function() end }), "a backend missing operations is refused")
  ck(not cg.register_backend("local", dofile("tests/ctxgraph_fakebackend.lua")()), "a tier name cannot be a backend")
end

-- Another connection (the journal writer, another process) commits between a
-- batch's first read and its first write. A batch that began as a reader fails
-- there at once with "database is locked", without waiting out busy_timeout;
-- one that holds the write lock from the start makes the other side wait.
if not (only and only ~= "") then
  local sq = require("ctxgraph.sqlite")
  local sid = "990003"
  dofile("tests/ctxgraph_fresh.lua")({ sid })
  local path
  for _, r in ipairs(bog.db:query("PRAGMA database_list")) do if r.name == "main" then path = r.file end end
  local other = assert(db.open(path))
  other:run("PRAGMA busy_timeout=0")
  local tried, took
  local plain = rec("s/" .. sid .. "/step/1", "step", "raced", 1)
  -- `type` is read after put_one's SELECT and before its INSERT
  local racing = setmetatable({}, { __index = function(_, k)
    if k == "type" and not tried then
      tried = true
      took = other:run("INSERT OR REPLACE INTO ctx_meta(session, key, value) VALUES (?,?,?)", { "990004", "race", "1" })
    end
    return plain[k]
  end })
  local okp, perr = pcall(sq.put_nodes, sid, { racing })
  ck(tried, "the other writer ran in the middle of the batch")
  ck(okp, "a batch survives another writer: " .. tostring(perr))
  ck(not took, "the batch held the write lock from its start")
  eq(#sq.scan(sid), 1, "the record landed")
  -- inside a caller's transaction the batch nests, and rolls back with it
  assert(bog.db:exec("BEGIN IMMEDIATE"))
  ck(pcall(sq.put_nodes, sid, { rec("s/" .. sid .. "/step/2", "step", "nested", 2) }), "a batch nests in a transaction")
  eq(#sq.scan(sid), 2, "the nested record is visible inside it")
  assert(bog.db:exec("ROLLBACK"))
  eq(#sq.scan(sid), 1, "the caller's rollback takes it back")
  ck(not pcall(sq.put_nodes, sid, { rec("s/" .. sid .. "/step/3", "step", "half", 3), { id = {} } }), "a bad record fails")
  eq(#sq.scan(sid), 1, "a failed batch leaves nothing")
  other:close()
  dofile("tests/ctxgraph_fresh.lua")({ sid, "990004" })
end

if fails == 0 then io.write("ok  ctxgraph_backend: the port's contract holds\n")
else io.write(string.format("FAIL ctxgraph_backend: %d check(s) failed\n", fails)); os.exit(1) end
