-- toolsearch.lua -- deferred tool schemas: what is offered, what loads them,
-- and that a small (skill-scoped) surface is left alone.
local ts = require("toolsearch")
-- The deferral mechanics below run in "all" mode; the defaults per route are
-- checked further down with the real mode function.
local real_mode = ts.mode
ts.mode = function() return "all" end

local passed, failed = 0, 0
local function ok(cond, name)
  if cond then passed = passed + 1
  else failed = failed + 1; io.write("FAIL: ", name, "\n") end
end
local function names(list)
  local s = {}
  for _, t in ipairs(list) do s[t.name] = t end
  return s
end
local function use(name, input)
  return { role = "assistant", content = { { type = "tool_use", id = "t" .. name,
    name = name, input = input or {} } } }
end

local all = bog.tools.schemas()
ok(#all > ts.THRESHOLD, "registry is big enough to defer")
ok(names(all).tool_search, "tool_search is registered")

-- ---- a fresh session: core in full, the rest as stubs ----------------------
local sess = { messages = {} }
local offer = names(ts.offer(all, sess))
ok(offer.read and offer.bash and offer.edit, "core primitives offered in full")
ok(not offer.goap and not offer.loop and not offer.define_skill, "non-core tools deferred")
ok(offer.tool_search, "tool_search offered when anything is deferred")
ok(offer.tool_search.description:find("%- goap:"), "deferred tools listed as stubs")
ok(not offer.tool_search.description:find("%- read:"), "core tools not stubbed")
local full, small = 0, 0
for _, t in ipairs(all) do full = full + #json.encode(t) end
for _, t in pairs(offer) do small = small + #json.encode(t) end
ok(small < full / 2, string.format("offer is much smaller (%d of %d chars)", small, full))

-- ---- tool_search loads by exact name and by keyword ------------------------
local out = ts.run({ query = "select:goap,nope" })
ok(out:find("Loaded 1 tool") and out:find("\"goap\"") and out:find("Unknown: nope"),
   "select: returns the schema and names the unknown")
ok(ts.run({ query = "plan step" }):find("plan_step"), "keywords rank by name and description")
ok(ts.run({ query = "+plan_" , max_results = 50 }):find("plan_new"), "+prefix filters names")
ok(ts.run({ query = "  " }):find("^Tool error"), "empty query is a validation error")

sess.messages[#sess.messages + 1] = use("tool_search", { query = "select:goap" })
offer = names(ts.offer(all, sess))
ok(offer.goap, "a select: in the transcript loads the tool")
ok(not offer.goap_unrelated and not offer.loop, "and only that tool")

-- ---- direct calls and define_tool also load --------------------------------
sess.messages[#sess.messages + 1] = use("loop", {})
sess.messages[#sess.messages + 1] = use("define_tool", { name = "freshly_made" })
local _ = ts.offer(all, sess)
ok(ts.loaded(sess).loop, "a direct call loads its tool")
ok(ts.loaded(sess).freshly_made, "define_tool loads the tool it made")

-- ---- a shrunk transcript (compaction) is rescanned ------------------------
sess.messages = { use("tool_search", { query = "select:plan_new" }) }
offer = names(ts.offer(all, sess))
ok(offer.plan_new and not offer.goap, "rescan after the transcript shrinks")

-- ---- small surfaces and the off switch pass through ----------------------
local few = { all[1], all[2], all[3] }
ok(#ts.offer(few, sess) == 3, "a small list is offered whole")
local with_ts = { all[1], { name = "tool_search", description = "", input_schema = {} } }
ok(#ts.offer(with_ts, sess) == 1, "bare tool_search dropped when nothing is deferred")
local saved_mode = ts.mode
ts.mode = function() return false end
ok(#ts.offer(all, sess) == #all - 1, "disabled: everything but tool_search offered")
ts.mode = saved_mode

-- ---- local endpoints defer only MCP tools ---------------------------------
ok(ts.is_local("http://127.0.0.1:8099") and ts.is_local("http://localhost:8090/v1")
   and ts.is_local("http://[::1]:8000"), "loopback urls are local")
ok(not ts.is_local("https://api.anthropic.com") and not ts.is_local(nil),
   "remote and unset urls are not local")
ts.mode = real_mode
local lsess = { messages = {}, resolved_route = { url = "http://127.0.0.1:8099" } }
if os.getenv("BOGGART_TOOL_SEARCH") == nil then
  local mcp = 0
  for _, t in ipairs(all) do if t.name:sub(1, 5) == "mcp__" then mcp = mcp + 1 end end
  local lo = ts.offer(all, lsess)
  if mcp == 0 then
    ok(#lo == #all - 1, "a local route with no MCP tools is offered every tool")
  else
    ok(#lo == #all - 1 - mcp + 1, "a local route defers only the MCP tools")
  end
  local fake = {}
  for _, t in ipairs(all) do fake[#fake + 1] = t end
  fake[#fake + 1] = { name = "mcp__fake__probe", description = "probe", input_schema = { type = "object" } }
  local lf = names(ts.offer(fake, lsess))
  ok(not lf["mcp__fake__probe"] and lf["tool_search"], "local: an MCP tool goes behind tool_search")
  ok(lf["read"] ~= nil or lf["bash"] ~= nil, "local: built-ins stay offered")
  lsess.resolved_route.url = "https://api.anthropic.com"
  ok(#ts.offer(all, lsess) == #all - 1, "a remote route is offered whole by default")
  ok(ts.mode({ url = "https://api.anthropic.com" }) == false, "tool search is off for a hosted endpoint by default")
end

-- ---- a deferred tool still dispatches ------------------------------------
local r = bog.tools.run("tool_search", { query = "select:kv" })
ok(type(r) == "string" and r:find("\"kv\""), "tool_search runs through the registry")

io.write(string.format("toolsearch: %d passed, %d failed\n", passed, failed))
if failed > 0 then os.exit(1) end
