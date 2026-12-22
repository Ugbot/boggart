-- tests/tracker_routes.lua -- the tracker on the server (BMUX-166), over real
-- HTTP (tests/serve_fixture.lua), read-only:
--
--   * GET /tracker/projects lists the native store's projects with counts
--   * GET /tracker/tasks?project=T lists both tickets with key/title/status,
--     ?status= narrows (#5874)
--   * GET /tracker/tasks/T-1 returns the ticket with its criteria (text, test,
--     last result), children and tags (#5874)
--   * an unknown key is 404, a malformed one 400, a write method is 404
--   * a read-scoped token may read every route
--   * under the mcp backend (BPROJ-17) the three routes answer from the
--     tracker server (tests/mock_tracker_mcp.py) in the same shapes, filters
--     applied; a server that is down is 503, never the native store's rows
local json = require("json")
local F = dofile("tests/serve_fixture.lua")("tracker_routes")
local ck, eq = F.ck, F.eq

local result_ok, err = xpcall(function()
  local out, code = F.eval([[
    if not bog.db then bog.store.open() end
    local tc = require("tracker_core")
    local function T(a) local r = tc.native(a); assert(not tostring(r):find("^Error"), r); return r end
    T{ noun = "project", action = "create", key = "T", name = "Test" }
    T{ noun = "task", action = "create", project = "T", title = "Fix the login flow",
       description = "The login button does nothing on Safari." }
    T{ noun = "criteria", action = "add", key = "T-1", text = "clicking login opens the form",
       test_ref = "tests/login.lua" }
    T{ noun = "criteria", action = "add", key = "T-1", text = "a test covers the Safari path" }
    T{ noun = "task", action = "create", project = "T", title = "Second ticket", parent = "T-1" }
    T{ noun = "status", key = "T-2", status = "in_progress" }
    print("seeded")
  ]])
  ck(code == 0 and out:find("seeded", 1, true), "tracker seeded [" .. F.oneline(out) .. "]")
  if not F.start_serve() then return end

  local s, b = F.http("GET", "/tracker/projects")
  eq(s, 200, "GET /tracker/projects [" .. F.oneline(json.encode(b)) .. "]")
  local p = type(b) == "table" and b.projects and b.projects[1] or {}
  eq(p.key, "T", "project T listed")
  eq(p.name, "Test", "with its name")
  eq(p.next_key, "T-3", "and its next key")
  eq(p.open, 2, "two open tickets")
  eq(p.counts and p.counts.in_progress, 1, "counts by status")

  s, b = F.http("GET", "/tracker/tasks?project=T")
  eq(s, 200, "GET /tracker/tasks?project=T")
  local tasks = type(b) == "table" and b.tasks or {}
  eq(#tasks, 2, "both tickets listed")
  eq(tasks[1] and tasks[1].key, "T-1", "T-1 first")
  eq(tasks[1] and tasks[1].title, "Fix the login flow", "with its title")
  eq(tasks[1] and tasks[1].status, "open", "and its status")
  eq(tasks[2] and tasks[2].status, "in_progress", "T-2 in progress")
  s, b = F.http("GET", "/tracker/tasks?project=T&status=in_progress")
  eq(#(type(b) == "table" and b.tasks or {}), 1, "?status narrows")

  s, b = F.http("GET", "/tracker/tasks/T-1")
  eq(s, 200, "GET /tracker/tasks/T-1 [" .. F.oneline(json.encode(b)) .. "]")
  local t = type(b) == "table" and b.task or {}
  eq(t.key, "T-1", "the ticket")
  eq(t.description, "The login button does nothing on Safari.", "its description")
  eq(#(t.criteria or {}), 2, "both criteria")
  eq(t.criteria and t.criteria[1] and t.criteria[1].text, "clicking login opens the form", "criterion text")
  eq(t.criteria and t.criteria[1] and t.criteria[1].test_ref, "tests/login.lua", "criterion test")
  eq(t.children and t.children[1] and t.children[1].key, "T-2", "its child")
  eq(t.parent, json.null, "no parent")
  s, b = F.http("GET", "/tracker/tasks/t-2")
  eq(s, 200, "a lower-case key is found")
  eq(type(b) == "table" and b.task and b.task.parent, "T-1", "T-2's parent")

  eq((F.http("GET", "/tracker/tasks/T-99")), 404, "an unknown key is 404")
  eq((F.http("GET", "/tracker/tasks/not%20a%20key")), 400, "a malformed key is 400")
  eq((F.http("POST", "/tracker/tasks/T-1", {})), 404, "no write route")

  -- a read-scoped token reads the tracker
  local mint = F.eval([[
    local tok, rec = require("servetokens").mint("read", "tracker")
    print("TOKEN=" .. tostring(tok))
  ]])
  local rtok = mint:match("TOKEN=(%S+)")
  if ck(rtok and rtok ~= "nil", "a read token minted [" .. F.oneline(mint) .. "]") then
    local admin = F.token
    F.token = rtok
    eq((F.http("GET", "/tracker/tasks/T-1")), 200, "a read token reads a ticket")
    eq((F.http("GET", "/tracker/projects")), 200, "and the projects")
    eq((F.http("POST", "/threads", { repo = F.repo })), 403, "but writes nothing")
    F.token = admin
  end

  -- ---- the mcp backend (BPROJ-17): the routes read the server the tracker
  -- tool talks to (tests/mock_tracker_mcp.py), in the same shapes
  local trace = F.root .. "/trk_trace.jsonl"
  sys.mkdir_p(F.root .. "/bh/lua")
  F.write(F.root .. "/bh/lua/mcp_servers.lua", string.format(
    "return { { name = 'trk', command = 'python3', args = { %q, '--trace', %q } } }\n",
    F.cwd .. "/tests/mock_tracker_mcp.py", trace))
  out, code = F.eval([[
    if not bog.db then bog.store.open() end
    print("SET=" .. tostring(require("tracker_core").set_backend("mcp", "trk")))
  ]])
  ck(code == 0 and out:find("SET=mcp", 1, true), "backend set to mcp trk [" .. F.oneline(out) .. "]")

  s, b = F.http("GET", "/tracker/projects")
  eq(s, 200, "mcp: GET /tracker/projects [" .. F.oneline(json.encode(b)) .. "]")
  eq(type(b) == "table" and b.backend, "mcp trk", "mcp: the reply names the server")
  local mp = type(b) == "table" and b.projects or {}
  eq(#mp, 2, "mcp: the server's two projects, not the native one")
  eq(mp[1] and mp[1].key, "MOCK", "mcp: MOCK first")
  eq(mp[1] and mp[1].next_key, "MOCK-6", "mcp: its next key")
  eq(mp[1] and mp[1].close_policy, "advisory", "mcp: its policy")
  eq(mp[1] and mp[1].open, 4, "mcp: open count from the rollup")
  eq(mp[1] and mp[1].counts and mp[1].counts.done, 1, "mcp: counts by status")

  s, b = F.http("GET", "/tracker/tasks?project=MOCK")
  eq(s, 200, "mcp: GET /tracker/tasks?project=MOCK")
  local keys = {}
  for _, r in ipairs(type(b) == "table" and b.tasks or {}) do keys[#keys + 1] = r.key end
  eq(table.concat(keys, " "), "MOCK-1 MOCK-2 MOCK-3 MOCK-4 MOCK-5", "mcp: every ticket in key order")
  eq(b.tasks and b.tasks[1] and b.tasks[1].title, "Epic | with a bar", "mcp: an escaped bar is a bar")
  eq(b.tasks and b.tasks[2] and b.tasks[2].parent, "MOCK-1", "mcp: with its parent")
  s, b = F.http("GET", "/tracker/tasks?project=MOCK&status=open&open=1&limit=2")
  keys = {}
  for _, r in ipairs(type(b) == "table" and b.tasks or {}) do keys[#keys + 1] = r.key end
  eq(table.concat(keys, " "), "MOCK-1 MOCK-3", "mcp: ?status and ?limit apply")
  s, b = F.http("GET", "/tracker/tasks?tag=alpha&q=FIRST")
  keys = {}
  for _, r in ipairs(type(b) == "table" and b.tasks or {}) do keys[#keys + 1] = r.key end
  eq(table.concat(keys, " "), "MOCK-2", "mcp: ?tag and ?q (any case) apply across projects")

  s, b = F.http("GET", "/tracker/tasks/mock-2")
  eq(s, 200, "mcp: GET /tracker/tasks/mock-2 [" .. F.oneline(json.encode(b)) .. "]")
  t = type(b) == "table" and b.task or {}
  eq(t.key, "MOCK-2", "mcp: the ticket")
  eq(t.parent, "MOCK-1", "mcp: its parent")
  eq(#(t.criteria or {}), 2, "mcp: both criteria")
  eq(t.criteria and t.criteria[1] and t.criteria[1].last_result, "pass", "mcp: a criterion's last result")
  eq(t.children and t.children[1] and t.children[1].key, "MOCK-4", "mcp: its child")
  eq(t.tags and t.tags[1], "alpha", "mcp: its tag")
  s, b = F.http("GET", "/tracker/tasks/MOCK-1")
  eq(type(b) == "table" and b.task and b.task.description, "The epic.\nSecond line of it.", "mcp: a description keeps its newline")
  s, b = F.http("GET", "/tracker/tasks/MOCK-3")
  eq(type(b) == "table" and b.task and b.task.depends_on and b.task.depends_on[1], "MOCK-2", "mcp: its dependency")
  eq((F.http("GET", "/tracker/tasks/MOCK-99")), 404, "mcp: an unknown key is 404")
  eq((F.http("GET", "/tracker/tasks/T-1")), 404, "mcp: a native-only key is not served from the native store")
  local tf = F.read(trace) or ""
  ck(tf:find('"tracker_query"', 1, true) ~= nil, "mcp: the server was asked")

  -- a server that is not there: 503 naming it, never the native store's rows
  out, code = F.eval([[
    if not bog.db then bog.store.open() end
    print("SET=" .. tostring(require("tracker_core").set_backend("mcp", "ghost")))
  ]])
  ck(out:find("SET=mcp", 1, true), "backend set to mcp ghost")
  s, b = F.http("GET", "/tracker/tasks?project=T")
  eq(s, 503, "mcp down: GET /tracker/tasks is 503 [" .. F.oneline(json.encode(b)) .. "]")
  ck(F.oneline(json.encode(b)):find("ghost", 1, true) ~= nil, "mcp down: the error names the server")
  eq((F.http("GET", "/tracker/projects")), 503, "mcp down: GET /tracker/projects is 503")
  eq((F.http("GET", "/tracker/tasks/T-1")), 503, "mcp down: GET /tracker/tasks/T-1 is 503, not the native ticket")
end, debug.traceback)
F.finish(result_ok, err)
