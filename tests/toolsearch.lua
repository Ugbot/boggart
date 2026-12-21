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
if os.getenv("BOGGART_TOOL_SEARCH") == nil then
  ok(ts.mode({ url = "https://api.anthropic.com" }) == "select", "live selection is the default (hosted)")
  ok(ts.mode({ url = "http://127.0.0.1:8099" }) == "select", "live selection is the default (local)")
end

-- ---- live selection ---------------------------------------------------------
do
  local saved = ts.mode
  ts.mode = function() return "select" end
  -- a synthetic registry: the real tools plus a big MCP server
  local big = {}
  for _, t in ipairs(all) do big[#big + 1] = t end
  local function mk(name, desc) big[#big + 1] = { name = name, description = desc, input_schema = { type = "object" } } end
  mk("mcp__gw__execute_blender_render", "Render the current blender scene to an image file")
  mk("mcp__gw__execute_blender_open", "Open a blender file")
  mk("mcp__gw__execute_harvest_gate", "Run the harvest gate on a branch")
  for i = 1, 300 do mk("mcp__gw__execute_task_" .. i, "Run background task number " .. i .. " on the engine") end

  local function sess_for(text) return { messages = { { role = "user", content = text } } } end
  local function picked(offer)
    local out = {}
    for _, t in ipairs(offer) do if not ts.CORE[t.name] and t.name ~= ts.NAME then out[t.name] = true end end
    return out
  end

  local story = sess_for("I open the gate and walk into the courtyard")
  local so = ts.offer(big, story)
  ok(next(picked(so)) == nil, "a story turn selects nothing beyond the core (verbs alone do not qualify)")
  local json = require("json")
  local idx
  for _, t in ipairs(so) do if t.name == ts.NAME then idx = t end end
  ok(idx and #idx.description < 4000, "the deferred index stays compact with 300+ deferred tools ("
     .. (idx and #idx.description or -1) .. " bytes)")
  ok(idx and idx.description:find("mcp__gw__* (", 1, true), "the index groups MCP tools by server")

  local bl = sess_for("render the blender scene to a png")
  local bo = picked(ts.offer(big, bl))
  ok(bo["mcp__gw__execute_blender_render"], "a blender request selects the blender render tool")
  ok(not bo["mcp__gw__execute_harvest_gate"], "and not an unrelated tool")

  -- stable within a turn, grow-only across turns
  local a1 = picked(ts.offer(big, bl))
  ok(a1["mcp__gw__execute_blender_render"], "a second request in the same turn keeps the selection")
  bl.messages[#bl.messages + 1] = { role = "assistant", content = { { type = "text", text = "done" } } }
  bl.messages[#bl.messages + 1] = { role = "user", content = "now run background task 7" }
  local a2 = picked(ts.offer(big, bl))
  ok(a2["mcp__gw__execute_blender_render"], "a later turn keeps what earlier turns selected")

  -- the optional Jev selector (tool.select) chooses among BM25's candidates
  local TR = require("toolroute")
  local real_en, real_sel = TR.select_enabled, TR.select
  local seen_pool
  TR.select_enabled = function() return true end
  TR.select = function(_, pool) seen_pool = pool; return { "mcp__gw__execute_blender_open" } end
  local js = picked(ts.offer(big, sess_for("render the blender scene to a png")))
  ok(js["mcp__gw__execute_blender_open"] and not js["mcp__gw__execute_blender_render"],
     "with tool.select on, Jev's pick is what gets selected")
  ok(seen_pool and #seen_pool > 0 and #seen_pool <= ts.JEV_CANDIDATES, "Jev sees BM25's top candidates")
  TR.select = function() return nil end
  local fb = picked(ts.offer(big, sess_for("render the blender scene to a png")))
  ok(fb["mcp__gw__execute_blender_render"], "Jev abstaining falls back to BM25")
  seen_pool = nil
  TR.select = function(_, pool) seen_pool = pool; return {} end
  ts.offer(big, sess_for("I open the gate and walk into the courtyard"))
  ok(seen_pool == nil, "no BM25 candidates: Jev is not asked at all")
  TR.select_enabled, TR.select = real_en, real_sel
  ts.mode = saved
end

-- ---- a deferred tool still dispatches ------------------------------------
local r = bog.tools.run("tool_search", { query = "select:kv" })
ok(type(r) == "string" and r:find("\"kv\""), "tool_search runs through the registry")

io.write(string.format("toolsearch: %d passed, %d failed\n", passed, failed))
if failed > 0 then os.exit(1) end
