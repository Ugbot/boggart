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
end, debug.traceback)
F.finish(result_ok, err)
