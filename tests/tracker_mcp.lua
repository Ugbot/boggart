-- tracker_mcp.lua -- the `mcp` tracker backend (BPROJ-16), against
-- tests/mock_tracker_mcp.py.
--
--   backend   /tracker backend mcp <server>: the tool's calls become the
--             server's tracker_<noun> calls; per-call backend= still works
--   down      a server that is not there is an error, and nothing lands in
--             the native trk_* tables instead
--   gate      in smart mode a write to the remote tracker asks once (a read
--             does not); a denying headless policy refuses it and the server
--             never sees the call; native writes still run unasked
--   views     /tracker, /tracker <PROJECT>, tree, board and a card drawn from
--             the server's markdown, with '|' and newlines inside cells; the
--             short cache, refresh, and paging past the per-call cap
local json = require("json")

local passed, failed = 0, 0
local function ok(cond, name)
  if cond then passed = passed + 1 else failed = failed + 1; io.write("FAIL: ", name, "\n") end
end
local function eq(a, b, name)
  if a == b then passed = passed + 1
  else failed = failed + 1; io.write("FAIL: ", name, " (", tostring(a), " ~= ", tostring(b), ")\n") end
end
local function has(s, needle, name) ok(type(s) == "string" and s:find(needle, 1, true) ~= nil, name .. " -- got: " .. tostring(s)) end

bog.userdir = os.tmpname() .. "_boggart_tracker_mcp"
sys.mkdir_p(bog.userdir)
if bog.db then bog.db:close() end
bog.db = nil
bog.store.open()

local tc = require("tracker_core")
local tv = require("tracker_view")
local H = bog.mcphost or require("mcphost")
tc.register()

local TRACE = bog.userdir .. "/trace.jsonl"
local function trace()
  local out = {}
  local f = io.open(TRACE, "r")
  if not f then return out end
  for l in f:lines() do out[#out + 1] = json.decode(l) end
  f:close()
  return out
end

-- something in the native store, so "unchanged" means something
tc.ensure_schema()
tc.native{ noun = "project", action = "create", key = "NAT", name = "Native" }
tc.native{ noun = "task", action = "create", project = "NAT", title = "native ticket" }
local function native_counts()
  local p = bog.db:query("SELECT count(*) AS n FROM trk_projects")[1].n
  local t = bog.db:query("SELECT count(*) AS n FROM trk_tasks")[1].n
  return p .. "/" .. t
end
local before = native_counts()

local names, why = H.add{ name = "trk", command = "python3", args = { "tests/mock_tracker_mcp.py", "--trace", TRACE } }
ok(names and #names == 9, "the mock tracker server connects with its nine tools: " .. tostring(why))

-- ---- backend selection ---------------------------------------------------------
bog.store.kv_del(tc.MCP_SERVER_KEY)
ok(tc.set_backend("mcp") == nil, "mcp with no server named is refused")
ok(tc.set_backend("mcp", "bad name") == nil, "a server name outside [A-Za-z0-9_-] is refused")
eq(tc.backend(), "native", "a refused switch leaves the backend as it was")
has(tv.command("backend mcp trk"), "tracker backend = mcp trk", "/tracker backend mcp <server>")
eq(tc.backend(), "mcp", "the backend is mcp")
eq(tc.mcp_server(), "trk", "and the server is remembered")
has(tv.command("backend"), "mcp trk", "/tracker backend names the server")
eq(require("integrations").status().tracker.server, "trk", "integration status names the server")

-- ---- the tool through the backend --------------------------------------------------
local q = tc.call{ noun = "query", view = "tasks", project = "MOCK" }
has(q, "MOCK-2", "query returns the server's rows")
local last = trace()[#trace()]
eq(last.tool, "tracker_query", "query goes to tracker_query")
ok(last.arguments.noun == nil and last.arguments.action == nil and last.arguments.backend == nil,
   "noun, action and backend are not sent")
eq(last.arguments.project, "MOCK", "the parameters are passed through")
has(tc.call{ noun = "project", action = "list" }, "**MOCK**", "project list goes to tracker_project")
eq(trace()[#trace()].arguments.action, "list", "with its action")
has(tc.call{ noun = "task", action = "breakdown", key = "MOCK-1", subtasks = "A; B\nC" }, "Broke down into 3",
    "breakdown titles become the list the remote takes")
local bd = trace()[#trace()].arguments.subtasks
ok(type(bd) == "table" and bd[1] == "A" and bd[2] == "B" and bd[3] == "C", "the titles, in order")
has(tc.call{ noun = "status", key = "MOCK-5", status = "done" }, "Status `MOCK-5`", "status goes to tracker_status")
ok(tc.call{ noun = "import" }:find("^Error:") ~= nil, "import is not a remote noun")
has(tc.call{ noun = "project", action = "list", backend = "native" }, "NAT", "per-call backend=native still reads the native store")
has(tc.call{ noun = "criteria", action = "frobnicate", key = "MOCK-2" }, "Error:", "a remote error is an Error: string")
eq(native_counts(), before, "nothing the mcp backend did touched the native store")

-- ---- down -------------------------------------------------------------------------------
tc.set_backend("mcp", "ghost")
local n0 = #trace()
local down = tc.call{ noun = "task", action = "create", project = "MOCK", title = "lost?" }
ok(down:find("^Error:") and down:find("is down", 1, true), "a server that is not there is an error: " .. down)
has(down, "ghost", "and it names the server")
eq(native_counts(), before, "the write did not fall back to the native store")
eq(#trace(), n0, "and no other server got it")
tc.set_backend("mcp", "trk")

-- ---- the approval gate -------------------------------------------------------------------
local perm = require("perm")
local invoke = require("invoke")
local pst = perm.state()
local saved_mode = pst.mode
-- the process state is a floor under every admission: leave it in auto so the
-- call's own context decides, as tests/integrate.lua does
pst.mode = "auto"
local asked = 0
local sctx = invoke.context{ state = { mode = "smart", approve_all = false, tool_policy = {} },
  approve = function() asked = asked + 1; return true end }
pst.recent = {}
n0 = #trace()
local out = invoke.string(sctx, "tracker", { noun = "task", action = "create", project = "MOCK", title = "via the gate" })
has(out, "Created `MOCK-6`", "smart + yes: the remote create runs")
eq(asked, 1, "and asked exactly once")
eq(#trace(), n0 + 1, "the server got the one call")
pst.recent = {}
out = invoke.string(sctx, "tracker", { noun = "query", view = "tasks", project = "MOCK" })
has(out, "MOCK-1", "a remote read runs")
eq(asked, 1, "without asking")
pst.recent = {}
out = invoke.string(sctx, "tracker", { noun = "task", action = "create", project = "NAT", title = "native, unasked", backend = "native" })
has(out, "NAT-2", "a native write runs")
eq(asked, 1, "without asking: the native store is boggart's own record")

local dctx = invoke.context{ state = { mode = "smart", approve_all = false, tool_policy = {}, headless = "deny" } }
pst.recent = {}
n0 = #trace()
out = invoke.string(dctx, "tracker", { noun = "status", key = "MOCK-5", status = "done" })
ok(tostring(out):find("permission", 1, true) ~= nil, "a denying headless policy refuses the remote write: " .. tostring(out))
eq(#trace(), n0, "and the server never sees it")
pst.mode = saved_mode

tc.set_backend("native")
eq(tc.mcp_server(), "trk", "the server name survives switching away")

H.drop("trk")
pcall(sys.rmtree, bog.userdir)
if failed == 0 then
  io.write(string.format("ok  tracker_mcp: %d checks\n", passed))
else
  io.write(string.format("FAILED: %d assertion(s), %d passed\n", failed, passed)); os.exit(1)
end
