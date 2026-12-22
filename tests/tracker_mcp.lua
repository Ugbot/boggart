-- tracker_mcp.lua -- the `mcp` tracker backend (BPROJ-16) and the tracker
-- views over its rows (BPROJ-17), against tests/mock_tracker_mcp.py.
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
local src = require("tracker_source")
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
local vdown = tv.command("", 100)
has(vdown, "tracker:", "the views say so too")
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

-- ---- the table parser ---------------------------------------------------------------------
do
  local rows, total = src.parse_table(table.concat({
    "**T**", "",
    "| key | title | description |",
    "| --- | --- | --- |",
    "| A-1 | one \\| two | first line",
    "second line |",
    "| A-2 | plain | |",
    "", "*Rows 1-2 of 9*" }, "\n"))
  eq(#rows, 2, "two rows, one of them over two lines")
  eq(rows[1].title, "one | two", "an escaped bar is a bar in the cell")
  eq(rows[1].description, "first line\nsecond line", "a newline in a cell is kept")
  eq(rows[2].key, "A-2", "the row after a multi-line one parses")
  eq(rows[2].description, "", "an empty cell is empty")
  eq(total, 9, "the paging footer gives the total")
end

-- ---- the views over the server's rows -------------------------------------------------
src.refresh()
local projects = tv.command("", 100)
has(projects, "MOCK", "/tracker lists the server's projects")
has(projects, "SIDE", "all of them")
ok(not projects:find("NAT", 1, true), "and not the native store's")
local pm = tv.projects_model()
eq(pm.projects[1].key, "MOCK", "projects in key order")
eq(pm.projects[1].open, 4, "open counts from the rollup")
eq(pm.projects[1].done, 1, "done counts from the rollup")

local nxt = tv.next_model("MOCK")
local section = {}
for _, s in ipairs(nxt.sections) do for _, r in ipairs(s.rows) do section[r.key] = s.title; section[r.key .. "note"] = r.note end end
eq(section["MOCK-2"], "In progress", "in progress")
eq(section["MOCK-3"], "Blocked", "a ticket waiting on an unfinished one is blocked")
eq(section["MOCK-3note"], "waits on MOCK-2", "and says on what")
eq(section["MOCK-1"], "Waiting on subtasks", "an epic with open children waits on them")
eq(section["MOCK-5"], "Ready", "the rest is ready")
eq(nxt.next, "MOCK-6", "the next key from the project list")
has(tv.command("MOCK", 100), "MOCK-3", "/tracker MOCK renders")

local tree = tv.tree_model("MOCK")
local order, depth = {}, {}
for _, r in ipairs(tree.rows) do order[#order + 1] = r.key; depth[r.key] = r.depth end
eq(table.concat(order, " "), "MOCK-1 MOCK-2 MOCK-4 MOCK-3 MOCK-5", "the tree nests children under parents")
eq(depth["MOCK-4"], 2, "a grandchild is two deep")
has(tv.command("MOCK tree", 100), "MOCK-4", "/tracker MOCK tree renders")
has(tv.command("MOCK done", 100), "MOCK-4", "/tracker MOCK done lists the finished ticket")

local board = tv.board_model("MOCK")
local col = {}
for _, c in ipairs(board.columns) do for _, r in ipairs(c.rows) do col[r.key] = c.status end end
eq(col["MOCK-4"], "done", "the board puts tickets in their status column")

local card = tv.card_model("MOCK-2")
eq(card.criteria_pass, 1, "the card counts passing criteria")
eq(#card.criteria, 2, "from tracker_criteria")
eq(card.children[1] and card.children[1].key, "MOCK-4", "and lists the children")
eq(card.blocks[1] and card.blocks[1].key, "MOCK-3", "and what it blocks")
eq(card.tags[1], "alpha", "and its tags")
local epic = tv.command("MOCK-1", 100)
has(epic, "Epic | with a bar", "a card title keeps its bar")
has(epic, "Second line of it.", "and its description keeps the second line")
ok(tv.has_task("MOCK-2") and not tv.has_task("MOCK-99"), "has_task asks the remote rows")
ok(tv.has_project("SIDE") and not tv.has_project("NAT"), "has_project too")

-- the cache: a repaint does not go back to the server; refresh does
n0 = #trace()
tv.projects_model(); tv.next_model("MOCK")
eq(#trace(), n0, "views within the TTL are served from the cache")
has(tv.command("refresh"), "refreshed", "/tracker refresh")
tv.projects_model()
ok(#trace() > n0, "and the next view reads the server again")

-- paging past the per-call cap
src.refresh()
local saved_page = src.PAGE
src.PAGE = 2
local all = src.tasks("MOCK")
src.PAGE = saved_page
eq(#all, 5, "tasks page through the server's limit")

-- ---- native views are untouched ---------------------------------------------------------
tc.set_backend("native")
has(tv.command("", 100), "NAT", "back on native, /tracker shows the native store")
ok(not tv.command("", 100):find("MOCK", 1, true), "and not the server's")
eq(tc.mcp_server(), "trk", "the server name survives switching away")

H.drop("trk")
pcall(sys.rmtree, bog.userdir)
if failed == 0 then
  io.write(string.format("ok  tracker_mcp: %d checks\n", passed))
else
  io.write(string.format("FAILED: %d assertion(s), %d passed\n", failed, passed)); os.exit(1)
end
