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

-- ---- what a fresh session is offered, and loading a big tool (BBENCH-34) -------
-- As a run has it: the swarm and story tools registered too. Every byte here
-- is sent with every request, so the bound is what it costs today: a change
-- that grows a core tool's schema past it has to be a decision. The core tools
-- are offered with their short texts (lua/toolbrief.lua); of what is left, most
-- is names, types and enums, and about 750 bytes the names of the deferred tools.
do
  local saved = ts.mode
  ts.mode = function() return "select" end
  require("tools_swarm").register()
  require("story").register()
  local list = bog.tools.schemas()
  local s2 = { messages = { { role = "user", content = "hello" } } }
  local fresh, bytes = ts.offer(list, s2), 0
  for _, t in ipairs(fresh) do bytes = bytes + #json.encode(t) end
  ok(names(fresh).spawn and names(fresh).tool_search, "a fresh offer has spawn and tool_search")
  ok(bytes <= 12000, "a fresh session is offered at most 12,000 bytes of tools (" .. bytes .. ")")
  for _, n in ipairs({ "checkpoint", "restore", "history", "git_diff" }) do
    ok(not names(fresh)[n] and names(fresh).tool_search.description:find(n, 1, true), n .. " is offered by name")
  end
  for text, n in pairs({ ["undo that edit and restore the file as it was"] = "restore",
      ["take a checkpoint before you start"] = "checkpoint", ["what is the diff since the last checkpoint?"] = "git_diff",
      ["show me the history of checkpoints"] = "history" }) do
    ok(names(ts.offer(list, { messages = { { role = "user", content = text } } }))[n], "'" .. text .. "' brings " .. n)
  end

  -- the short texts change words, never what can be called: without its
  -- descriptions an offered schema is the registry's
  local B, reg = require("toolbrief"), bog.tools.registry
  local function bare(v)
    if type(v) ~= "table" or v == json.array then return v end
    local r = {}
    for k, x in pairs(v) do if not (k == "description" and type(x) == "string") then r[k] = bare(x) end end
    return r
  end
  local short = {}
  for name in pairs(B.TEXT) do short[#short + 1] = name end
  local loaded = names(ts.offer(list, { messages = { use("tool_search", { query = "select:" .. table.concat(short, ",") }) } }))
  for name, brief in pairs(B.TEXT) do
    local d, t = reg[name], loaded[name]
    ok(d and t, name .. " has a short text and is offered")
    if d and t then
      ok(brief.of == B.of(d), name .. "'s definition is the one its short text is for; if it was changed, check the text in "
        .. "lua/toolbrief.lua and set of = \"" .. B.of(d) .. "\"")
      ok(json.encode(bare(t.input_schema)) == json.encode(bare(d.input_schema)), name .. " is offered with every parameter it has")
      ok(t.description == brief[1] and d.description ~= brief[1], name .. ": short in the offer, whole in the registry")
      for path in pairs(brief.params or {}) do ok(B.at(d.input_schema, path), name .. " has a parameter " .. path) end
    end
  end
  for p, node in pairs(names(fresh).spawn.input_schema.properties) do
    ok(type(node.description) == "string" and #node.description > 8, "spawn's offer says what " .. p .. " takes")
  end
  -- the whole text is one call away, and there when nothing is deferred
  local whole = reg.spawn.input_schema.properties.backend.description
  ok(not json.encode(names(fresh).spawn):find("codex -s read-only", 1, true), "spawn's offer leaves the finer points out")
  ok(ts.run({ query = "select:spawn" }):find(json.encode(whole), 1, true), "tool_search select:spawn gives them")
  ok(names(fresh).spawn.description:find('tool_search "select:spawn"', 1, true), "and spawn says so")
  ts.mode = function() return false end
  ok(names(ts.offer(list, s2)).spawn.input_schema.properties.backend.description == whole,
    "with no tool_search in the offer the whole text is in it")
  ts.mode = function() return "select" end
  ok(names(ts.offer(list, s2)).spawn == names(fresh).spawn, "the short schema is made once")
  -- a tool of the user's under a core name is offered in its own words
  local own = { name = "history", description = "Look things up in the ledger.", input_schema = reg.history.input_schema }
  ok(B.schema(own) == own, "a redefined tool is not given the built-in's short text")
  own = { name = "history", description = reg.history.description, input_schema = { type = "object",
    properties = { day = { type = "string", description = "which day" } } } }
  ok(B.schema(own) == own, "nor is one that takes something else")
  ok(not names(fresh).story, "story is not among them")
  local found = ts.run({ query = "story" })
  ok(found:find('"story"', 1, true) ~= nil, "tool_search('story') finds the story tool")
  s2.messages[#s2.messages + 1] = use("tool_search", { query = "story" })
  ok(names(ts.offer(list, s2)).story, "and the next request offers it")
  local st = require("perm").state()
  local headless = st.headless
  st.headless = "allow"
  local got = bog.tools.run("story", { noun = "book", action = "get", book = sys.cwd() .. "/tests/fixtures/story/structured" })
  st.headless = headless
  ok(type(got) == "string" and got:find("structured", 1, true) and not got:find("^Error") and not got:find("^Tool error"),
    "a story call then works (" .. tostring(got):sub(1, 200) .. ")")
  ts.mode = saved
end

-- ---- the story tool belongs to a book (BBENCH-42) ------------------------------
-- Its description shares words with coding requests, so the prompt's words
-- offered 20 KB of it to turns about C files.
do
  local saved, cwd = ts.mode, sys.cwd
  ts.mode = function() return "select" end
  require("story").register()
  local list = bog.tools.schemas()
  local function offered(text)
    return names(ts.offer(list, { messages = { { role = "user", content = text } } })).story ~= nil
  end
  for _, text in ipairs({ "review the code", "fix the failing test in src/main.c", "check the style of this line",
                          "write the user story for the login scene" }) do
    ok(not offered(text), "outside a book story is not offered for: " .. text)
  end
  local home = cwd()
  sys.cwd = function() return home .. "/tests/fixtures/story/structured" end
  for _, text in ipairs({ "make chapter 3 longer", "rewrite the opening", "carry on" }) do
    ok(offered(text), "inside a book story is offered for: " .. text)
  end
  sys.cwd = cwd
  ok(not offered("rewrite the opening"), "and no longer once the book is left")
  ts.mode = saved
end

-- ---- a deferred tool still dispatches ------------------------------------
local r = bog.tools.run("tool_search", { query = "select:kv" })
ok(type(r) == "string" and r:find("\"kv\""), "tool_search runs through the registry")

-- ---- programs: tools.search / tools.describe inside the tool environment ----
do
  local invoke = require("invoke")
  local auto = { mode = "auto", guards = false }
  local function prog(code, allow)
    return invoke.string(invoke.context({ state = auto, allow = allow }), "lua", { code = code })
  end
  local top = prog([[local r = tools.search("plan step", {limit = 3})
    return r.results[1].name .. "|" .. #r.results .. "|" .. r.total .. "|" .. r.results[1].signature]])
  local name, n, total, sig = tostring(top):match("^(.-)|(%d+)|(%d+)|(.*)$")
  ok(name == "plan_step", "tools.search ranks inside a program (" .. tostring(top) .. ")")
  ok(tonumber(n) == 3 and tonumber(total) >= 3, "tools.search honours limit and reports a total")
  ok(sig and sig:find("^plan_step%(") and #sig <= 512, "results carry a one-line signature")
  local second = prog([[local a = tools.search("plan", {limit = 2})
    local b = tools.search("plan", {limit = 2, offset = 2})
    return a.results[1].name ~= b.results[1].name and b.offset == 2 and "paged" or "same"]])
  ok(second == "paged", "offset pages through the results")
  local d = prog([[local r = tools.describe({"plan_step", "no_such_tool"})
    return r[1].name .. "|" .. type(r[1].input_schema) .. "|" .. tostring(r[2].error)]])
  ok(d == "plan_step|table|not found", "tools.describe returns schemas and says what is missing (" .. tostring(d) .. ")")
  ok(prog([[return tools.describe("plan_step")[1].name]]) == "plan_step", "describe takes one name too")

  -- the declaration: the whole input type, a shared shape written once
  local point = { type = "object", required = { "x" },
    properties = { x = { type = "number" }, y = { type = "number", description = "up" } } }
  local function at(desc) local p = { description = desc }; for k, v in pairs(point) do p[k] = v end; return p end
  bog.tools.register("_draw", { description = "Draw.", effect = "read", run = function() return "" end,
    input_schema = { type = "object", required = { "from" },
      ["$defs"] = { Node = { type = "object", properties = { kids = { type = "array", items = { ["$ref"] = "#/$defs/Node" } } } } },
      properties = { from = at("where the line starts"), to = at(), via = { type = "array", items = point },
        style = { type = "object", properties = { dash = { enum = { "solid", "dotted" } } } },
        label = { anyOf = { { type = "string" }, { type = "array", items = { type = "integer" } } } },
        tree = { ["$ref"] = "#/$defs/Node" } } } })
  local decl = prog([[return tools.describe("_draw")[1].declaration]])
  local want = table.concat({
    "type From = {", "  x: number", "  y?: number -- up", "}",
    "type Node = {", "  kids?: Node[]", "}",
    "_draw(args: {",
    "  from: From -- where the line starts",
    "  label?: string | integer[]",
    "  style?: {",
    '    dash?: "solid"|"dotted"',
    "  }",
    "  to?: From",
    "  tree?: Node",
    "  via?: From[]",
    "})" }, "\n")
  ok(decl == want, "describe carries a full declaration with shared named types:\n" .. tostring(decl))
  bog.tools.registry._draw = nil
  local bad
  for _, n in ipairs(bog.tools.names()) do
    local okd, text = pcall(require("toolindex").declaration, n, bog.tools.registry[n])
    if not okd or type(text) ~= "string" or not text:find(n .. "(", 1, true) then bad = n .. ": " .. tostring(text) end
  end
  ok(not bad, "every registered tool has a declaration (" .. tostring(bad) .. ")")

  -- asked for nothing, search lists what there is, by name
  local list = prog([[local a, b = tools.search(), tools.search("  ", {limit = 2, offset = 1})
    local r = a.results
    for i = 2, #r do if r[i - 1].name >= r[i].name then return "out of order at " .. r[i].name end end
    for _, x in ipairs(r) do if x.name == "plan_step" then a.step = x.signature end end
    return a.total .. "|" .. #r .. "|" .. tostring(a.step) .. "|" .. #b.results .. "|"
      .. tostring(b.results[1].name == r[2].name)]])
  local all, shown, step, two, paged = tostring(list):match("^(%d+)|(%d+)|(.-)|(%d+)|(.*)$")
  ok(tonumber(all) and tonumber(all) > 50 and tonumber(shown) == math.min(100, tonumber(all)),
     "an empty search lists the tools (" .. tostring(list) .. ")")
  ok(step and step:find("^plan_step%(") and not step:find("%-%-") and not step:find(": "), "each with its arguments, by name")
  ok(two == "2" and paged == "true", "and pages like any search")
  ok(tostring(prog([[return tools.search({"plan"})]])):find("validation_error", 1, true), "a table is not a query")
  ok(prog([[print(tools.describe("plan_step"))]]):find('^%[{"declaration"'), "printing a table prints its data")
  ok(prog([[local v = json.decode('{"none":null,"n":[1]}'); v.list = json.array; print(v); return v]])
     == '{"list":[],"n":[1],"none":null}\n{"list":[],"n":[1],"none":null}', "null and json.array print and return as themselves")
  ok(prog([[local t = {}; t.me = t; print(t); return "on"]]):find("^table: .*on$"), "a table in itself prints, and the run goes on")
  ok(prog([[print({ f = print }, { 1, 2 }, "x")]]):find("^table: [^\t]+\t%[1,2%]\tx$"), "one with a function in it as before")

  -- policy: what the caller may not run is not listed or described
  local st = require("perm").state()
  local saved = st.tool_policy
  st.tool_policy = { plan_step = "deny" }
  local hidden = prog([[local r = tools.search("plan step", {limit = 50})
    for _, x in ipairs(r.results) do if x.name == "plan_step" then return "listed" end end
    return tools.describe("plan_step")[1].error or "described"]])
  ok(hidden == "not found", "a tool policy deny hides the tool from search and describe (" .. tostring(hidden) .. ")")
  ok(not ts.run({ query = "plan step" }):find("\"plan_step\""), "and from the model's tool_search")
  st.tool_policy = saved

  local allow = { lua = true, ["registry.search"] = true, ["registry.describe"] = true, plan_new = true }
  local scoped = prog([[local seen = {}
    for _, x in ipairs(tools.search("plan", {limit = 50}).results) do seen[#seen + 1] = x.name end
    return table.concat(seen, ",")]], allow)
  ok(scoped:find("plan_new") and not scoped:find("plan_step"),
     "an agent's allow set narrows what search lists (" .. tostring(scoped) .. ")")
  ok(tostring(prog([[return tools.search("plan")]], { lua = true })):find("not permitted"),
     "search is a capability of its own: an allow set without it is refused")
end

io.write(string.format("toolsearch: %d passed, %d failed\n", passed, failed))
if failed > 0 then os.exit(1) end
