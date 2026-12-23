-- tests/ctxgraph_tools.lua -- the graph-memory tools and the harness's own
-- expansion: expand / graph_recall / note round trips against a compacted
-- conversation, and auto-expand firing on a path, a package and a repeated
-- error, within its cap of two records and its token budget, once each.
-- Run: boggart --eval tests/ctxgraph_tools.lua
bog.store.open()
dofile("tests/ctxgraph_fresh.lua")({ 401, 402, 403, 404, 405, 406 })
local util = require("util")
local gtools = require("ctxgraph.tools")
local ex_sha = require("ctxgraph.extract").sha
local fails = 0
local function ck(ok, msg) if not ok then fails = fails + 1; io.write("  FAIL: ", msg, "\n") end end
local function eq(a, b, msg) ck(a == b, string.format("%s (got %s, want %s)", msg, tostring(a), tostring(b))) end

local msgs = dofile("tests/ctxgraph_fixture.lua")()
-- a step whose output was too big to keep inline: shape_result saved it
local big = {}
for i = 1, 2000 do big[i] = "build log line " .. i end
local shaped = util.shape_result(table.concat(big, "\n"), { max_bytes = 6000, head_lines = 100 })
msgs[#msgs + 1] = { role = "assistant", content = { { type = "tool_use", id = "big", name = "bash", input = { command = "make all" } } } }
msgs[#msgs + 1] = { role = "user", content = { { type = "tool_result", tool_use_id = "big", content = "[exit=0]\n" .. shaped } } }
msgs[#msgs + 1] = { role = "assistant", content = { { type = "tool_use", id = "last", name = "bash", input = { command = "true" } } } }
msgs[#msgs + 1] = { role = "user", content = { { type = "tool_result", tool_use_id = "last", content = "[exit=0]" } } }

local sess = { id = 401, model = "mock", memory = "local", messages = msgs, context_limit = 8000, compact_ratio = 0.01 }
bog.session = sess
ck(bog.api.compact(sess, { stream = function() error("no model call expected") end, system = function() return "" end }),
  "compacted")
local outline_text = sess.messages[1].content
eq(#sess.messages, 3, "only the last call and its result are kept")

local function run(name, input) return bog.tools.run(name, input) end

-- ---- expand ------------------------------------------------------------------------
local out = run("expand", { id = "file/src/parser.py" })
ck(out:find("versions:", 1, true) and out:find("file/src/parser.py@v4", 1, true), "expand a file: its versions")
ck(out:find("s/401/step/8", 1, true), "...and the steps that touched it")
out = run("expand", { id = "s/401/span/3" })
ck(out:find("s/401/step/9", 1, true) and out:find("pytest", 1, true), "expand a span: its steps")
out = run("expand", { id = "s/401/step/42" })
ck(out:find("make all", 1, true) and out:find("[full output", 1, true) and out:find("build log line 150\n", 1, true),
  "expand a step: its messages and the saved full output")
ck(not out:find("build log line 1500", 1, true), "the read-back is bounded like tool output")
out = run("expand", { id = "s/401/step/6" })
ck(out:find("s/401/step/6/reasoning", 1, true) and not out:find("needed for the grammar", 1, true),
  "a step's reasoning stays collapsed")
out = run("expand", { id = "s/401/step/6/reasoning" })
ck(out:find("needed for the grammar", 1, true), "...until it is expanded itself")
ck(run("expand", { id = "nope" }):find("^Tool error:"), "an unknown id is an error")
eq(sess.messages[1].content, outline_text, "expanding never touches the outline")

-- ---- graph_recall -----------------------------------------------------------------
out = run("graph_recall", { query = "grammarkit" })
ck(out:find("pkg/pip/grammarkit", 1, true), "recall finds the package by name")
out = run("graph_recall", { query = "NameError arith" })
ck(out:find("error/", 1, true), "recall finds the error text")
ck(run("graph_recall", { query = "zebra quokka" }):find("^No records match"), "recall with no hits says so")
ck(out:find("(best first;", 1, true), "the header promises the backend's ranking, not recency: " .. out)
-- A backend's coverage report reaches the model (BBENCH-19 P2): one line,
-- also when nothing matched, so a partial search is not read as a miss.
do
  local be = require("ctxgraph").backend(sess)
  local search = be.search
  be.search = function(...)
    local hits = search(...)
    hits.coverage = { legs = { "text", "vector" }, missing = "vector", why = "embedder offline", pending = 3 }
    return hits
  end
  local ok, got = pcall(run, "graph_recall", { query = "grammarkit" })
  local none_ok, none = pcall(run, "graph_recall", { query = "zebra quokka" })
  be.search = search
  ck(ok and got:find("coverage: legs=text,vector; missing=vector; pending=3; why=embedder offline", 1, true),
     "recall renders the backend's coverage: " .. tostring(got))
  ck(none_ok and none:find("^No records match") and none:find("missing=vector", 1, true),
     "...and on a miss: " .. tostring(none))
end

-- ---- note ---------------------------------------------------------------------------
out = run("note", { text = "the tests need PYTHONPATH=src", about = "src/parser.py" })
local cid = out:match("Noted (claim/%x+)")
ck(cid, "note records a claim: " .. out)
local be = require("ctxgraph").backend(sess)
local c = cid and be.get("401", cid)
eq(c and c.state, "unverified", "a model's note is unverified")
local about
for _, l in ipairs(c and c.links or {}) do if l.type == "about" then about = l.dst end end
eq(about, "file/src/parser.py", "...about the file it names")
ck(run("note", { text = "the tests need PYTHONPATH=src", about = "src/parser.py" }):find("^Already noted"),
  "claims only add: the same note twice is one claim")
eq(sess.messages[1].content, outline_text, "a note does not change the outline before the next compaction")

-- ---- note_state: a claim moves on evidence, and says who moved it (BBENCH-19 P5) ----------
do
  local perm = require("perm")
  local function as(st, hooks, input)
    st.rules, st.tool_policy, st.guards = {}, {}, false
    return perm.wrap_run(bog.tools.run, st, hooks)("note_state", input)
  end
  local floor = perm.state().mode
  perm.state().mode = "auto"
  local step = "s/401/step/9"
  local move = { id = cid, state = "reproduced", evidence = step }
  out = as({ mode = "smart", headless = "deny" }, {}, move)
  ck(out:find("permission_error", 1, true) and be.get("401", cid).state == "unverified",
    "smart mode asks before a claim is marked reproduced: " .. out)
  out = as({ mode = "smart" }, { on_ask = function(rec) rec.decision, rec.actor = "approve", "alice" end }, move)
  c = be.get("401", cid)
  ck(c.state == "reproduced" and c.frontmatter.state_actor == "person:alice" and c.frontmatter.state_evidence == step,
    "a person's yes is recorded with the evidence: " .. out)
  eq(c.title, "the tests need PYTHONPATH=src", "...on the same claim")
  ck(run("graph_recall", { query = "PYTHONPATH", limit = 50 }):find("[reproduced] the tests need", 1, true),
    "recall shows the new state, not the one the stub was made with")
  ck(run("expand", { id = cid }):find("state: reproduced (by person:alice, evidence " .. step .. ")", 1, true),
    "expand shows who and on what")
  perm.add_provider("reviewer", { on_ask = function() return "approve" end })
  as({ mode = "smart" }, {}, { id = cid, state = "refuted", evidence = step })
  perm.remove_provider("reviewer")
  eq(be.get("401", cid).frontmatter.state_actor, "provider:reviewer", "a provider's yes names the provider")
  as({ mode = "smart", headless = "allow" }, {}, move)
  eq(be.get("401", cid).frontmatter.state_actor, "policy", "the headless policy's yes is the policy's")
  as({ mode = "auto" }, {}, { id = cid, state = "unverified" })
  c = be.get("401", cid)
  ck(c.state == "unverified" and c.frontmatter.state_actor == "model" and c.frontmatter.state_evidence == nil,
    "with nobody asked it is the model's own doing: " .. tostring(c.frontmatter.state_actor))
  -- what is refused, leaving the claim alone
  local function refused(input, why, what)
    local r = as({ mode = "auto" }, {}, input)
    ck(r:find("Tool error", 1, true) and r:find(why, 1, true), what .. ": " .. r)
  end
  refused({ id = cid, state = "reproduced" }, "requires 'evidence'", "no evidence")
  refused({ id = cid, state = "reproduced", evidence = "s/401/step/999" }, "no record", "evidence that does not exist")
  refused({ id = cid, state = "reproduced", evidence = cid }, "not evidence", "a claim as its own evidence")
  refused({ id = cid, state = "certain", evidence = step }, "requires 'state'", "an unknown state")
  refused({ id = "file/src/parser.py", state = "refuted", evidence = step }, "no claim", "a record that is not a claim")
  local seen
  for _, r in ipairs(be.scan("401", { "claim" })) do if r.frontmatter.by == "harness" then seen = r.id end end
  refused({ id = seen, state = "refuted", evidence = step }, "harness observed", "what the harness saw")
  eq(be.get("401", cid).state, "unverified", "a refused change leaves the state alone")
  perm.state().mode = floor
end

-- ---- a procedure an extension put (BBENCH-19 P3) --------------------------------------
be.put_nodes("401", { { id = "procedure/release", type = "procedure", title = "cut a release", stub = "cut a release",
  body = "1. tag it\n2. push the tag", digest = ex_sha("release"), seq = 9000, frontmatter = {},
  links = { { type = "derived_from", dst = "s/401/step/1" } } } })
ck(run("graph_recall", { query = "release tag" }):find("- procedure/release  cut a release", 1, true), "recall finds it")
out = run("expand", { id = "procedure/release" })
ck(out:find("2. push the tag", 1, true) and out:find("derived_from -> s/401/step/1", 1, true),
  "expand shows its steps and where it came from: " .. out)
ck(require("ctxgraph.outline").render(be, "401", "t", { cap_tokens = 100000 })
  :find("Procedures:\n- procedure/release  cut a release", 1, true), "an outline lists it")

-- ---- auto-expand --------------------------------------------------------------------
local function round(calls, result_text)
  local msg = { role = "assistant", content = {} }
  local rmsg = { role = "user", content = {} }
  for i, c in ipairs(calls) do
    msg.content[i] = { type = "tool_use", id = "r" .. i, name = c[1], input = c[2] }
    rmsg.content[i] = { type = "tool_result", tool_use_id = "r" .. i, content = result_text or "[exit=0]" }
  end
  return msg, rmsg
end
local function harness_blocks(rmsg)
  local n, bytes = 0, 0
  for _, b in ipairs(rmsg.content) do
    if b.type == "text" and b.text:find("^%[harness: auto%-expanded") then n = n + 1; bytes = bytes + #b.text end
  end
  return n, bytes
end
local g0 = sess.usage.graph.expands_harness
-- names a file, a package and repeats a known error: three candidates, cap two
local msg, rmsg = round({ { "read", { path = "src/arith.py" } },
                          { "bash", { command = "pip install grammarkit && python -m pytest tests/test_parser.py" } } },
  "[exit=1]\nE   AssertionError: expected 3, got None")
eq(gtools.after_round(sess, msg, rmsg), 2, "auto-expand: at most two records per step")
local n, bytes = harness_blocks(rmsg)
eq(n, 2, "two marked harness blocks on the round's results")
ck(bytes <= require("ctxgraph").AUTOEXPAND_TOKENS * 4, "within the token budget (" .. bytes .. " bytes)")
ck(rmsg.content[3].text:find("error/", 1, true), "the repeated error comes first")
ck(rmsg.content[4].text:find("file/src/arith.py", 1, true), "then the file")
eq(sess.usage.graph.expands_harness - g0, 2, "telemetry: harness expansions counted")
msg, rmsg = round({ { "read", { path = "src/arith.py" } } })
eq(gtools.after_round(sess, msg, rmsg), 0, "a record already expanded is not expanded again")
msg, rmsg = round({ { "bash", { command = "pip install grammarkit" } } })
eq(gtools.after_round(sess, msg, rmsg), 1, "the package left over from the cap comes next time")
msg, rmsg = round({ { "read", { path = "src/lexer.py" } } })
sess.graph_autoexpand = false
eq(gtools.after_round(sess, msg, rmsg), 0, "auto-expand can be switched off")
sess.graph_autoexpand = nil
msg, rmsg = round({ { "read", { path = "src/parser.pyc" } } })
eq(gtools.after_round(sess, msg, rmsg), 0, "a path that only contains a known path is not a match")
eq(sess.messages[1].content, outline_text, "auto-expand never touches the outline")

-- ---- reads across conversations of one project (BPROJ-31) ------------------------------
-- A later conversation in the same project finds what 401 recorded; one in
-- another project does not, and cannot expand 401's records by id either.
do
  local cg = require("ctxgraph")
  local project = cg.project(sess)
  ck(type(project) == "string" and project ~= "", "the compaction recorded 401's project")
  local b = { id = 403, model = "mock", memory = "local", messages = {} }
  cg.mark_project(b, project)
  bog.session = b
  out = run("graph_recall", { query = "grammarkit" })
  ck(out:find("from earlier conversations in this project:", 1, true)
     and out:find("@401:pkg/pip/grammarkit", 1, true), "a new conversation recalls 401's package: " .. out)
  out = run("expand", { id = "@401:pkg/pip/grammarkit" })
  ck(out:find("(from conversation 401)", 1, true) and out:find("grammarkit", 1, true), "...and expands it by that id: " .. out)
  ck(run("expand", { id = "@401:nope" }):find("^Tool error:"), "an unknown foreign id is an error")
  -- the model picks how far to read (BBENCH-19 P1)
  ck(run("graph_recall", { query = "grammarkit", mode = "session" }):find("^No records match"),
    "mode=session keeps recall to this conversation")
  ck(run("graph_recall", { query = "grammarkit", mode = "project" }):find("@401:pkg/pip/grammarkit", 1, true),
    "mode=project reads the project")
  out = run("graph_recall", { query = "grammarkit", mode = "open" })
  ck(out:find("coverage: mode=project (open is not available here)", 1, true) and out:find("@401:", 1, true),
    "a wider mode than the backend has says what was read: " .. out)
  ck(run("graph_recall", { query = "x", mode = "everything" }):find("^Tool error:"), "an unknown mode is an error")
  b.graph_cross_session = false
  ck(run("graph_recall", { query = "grammarkit", mode = "project" }):find("mode=session", 1, true),
    "asking for more does not get round the switch")
  ck(run("graph_recall", { query = "grammarkit" }):find("^No records match"), "cross-session reads can be switched off")
  b.graph_cross_session = nil

  local other = { id = 404, model = "mock", memory = "local", messages = {} }
  cg.mark_project(other, "/somewhere/else")
  bog.session = other
  ck(run("graph_recall", { query = "grammarkit" }):find("^No records match"), "another project sees nothing of 401")
  ck(run("expand", { id = "@401:pkg/pip/grammarkit" }):find("not in this project", 1, true),
     "...and cannot expand its records")
end

-- ---- a backend with a wider scope than a project (BBENCH-19 P1) --------------------------
do
  local cg = require("ctxgraph")
  local fake = dofile("tests/ctxgraph_fakebackend.lua")()
  assert(cg.register_backend("wide", fake))
  local w = { id = 405, model = "mock", memory = "wide", messages = {} }
  cg.mark_project(w, "/wide")
  bog.session = w
  local function rec(id, title) return { id = id, type = "command", title = title, stub = title, seq = 1, digest = ex_sha(id) } end
  fake.put_nodes("405", { rec("cmd/own", "own quagga") })
  fake.set_project("406", "/wide")
  fake.put_nodes("406", { rec("cmd/mate", "mate quagga") })
  fake.share({ rec("@global/cmd", "shared quagga") })
  out = run("graph_recall", { query = "quagga" })
  eq(fake.last_mode, "project", "recall asks the backend for the project by default")
  ck(out:find("- cmd/own", 1, true) and out:find("- @406:cmd/mate", 1, true) and not out:find("@global", 1, true),
    "...and shows nothing wider: " .. out)
  out = run("graph_recall", { query = "quagga", mode = "open" })
  local a1, a2 = out:find("- @406:cmd/mate", 1, true), out:find("from outside this project:\n- @global/cmd", 1, true)
  ck(a1 and a2 and a1 < a2, "mode=open adds what lies outside the project, under its own heading: " .. out)
  ck(run("expand", { id = "@global/cmd" }):find("shared quagga", 1, true), "...by an id expand takes as it is")
  out = run("graph_recall", { query = "quagga", mode = "open", limit = 2 })
  ck(out:find("^2 records") and not out:find("@global", 1, true), "the limit covers every scope, own first: " .. out)
  -- a backend that answers wider than it was asked is held to the request
  local search = fake.search
  fake.search = function(sid, q, o) local c = {}; for k, v in pairs(o) do c[k] = v end; c.mode = "open"; return search(sid, q, c) end
  out = run("graph_recall", { query = "quagga", mode = "session" })
  ck(out:find("^1 record ") and out:find("cmd/own", 1, true), "hits past the asked-for mode are dropped: " .. out)
  cg.unregister_backend("wide")
end

-- ---- off the graph tier ------------------------------------------------------------
bog.session = { id = 402, model = "mock", messages = {} }
ck(run("expand", { id = "x" }):find("graph memory is off", 1, true), "the tools refuse on the summary tier")

if fails == 0 then io.write("ok  ctxgraph_tools: expand, graph_recall, note and auto-expand\n")
else io.write(string.format("FAIL ctxgraph_tools: %d check(s) failed\n", fails)); os.exit(1) end
