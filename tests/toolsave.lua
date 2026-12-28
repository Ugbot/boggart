-- toolsave.lua -- BBONE-136, 137, 138, 141: a program saves a function it
-- wrote as a tool (tools.save with the function itself, not a string), gets
-- advisory warnings that never block, updates against an expected revision,
-- runs keep the saved-tool versions they were admitted with, and saved tools
-- show up in tools.search with their scope, revision and usage.
local tools = require("tools")
local json = require("json")
require("perm").state().headless = "allow"

local passed, failed = 0, 0
local function ok(cond, name)
  if cond then passed = passed + 1
  else failed = failed + 1; io.write("FAIL: ", name, "\n") end
end
local function eq(a, b, name)
  if a == b then passed = passed + 1
  else failed = failed + 1; io.write("FAIL: ", name, " (", tostring(a), " ~= ", tostring(b), ")\n") end
end
-- A program that waits (define_tool for a project tool asks git for HEAD)
-- yields, so it runs as a scheduler actor the way a turn runs it.
local function lua(code)
  return require("sched").drive(function() return tools.run("lua", { code = code }) end)
end
local function decoded(s)
  local okd, v = pcall(json.decode, s)
  return okd and v or { raw = s }
end

-- The suite's HOME outlives a run, so each run names its own tools.
local tag = string.format("%d_%d", os.time(), math.random(1e6))
local function nm(base) return base .. "_" .. tag end

-- Project-scope saves land in that HOME too. Earlier runs' frobnicate tools
-- outrank this run's in tools.search once about ten have piled up, pushing it
-- off the first page, so clear what earlier (or crashed) runs left behind.
-- Loading tools already registered those files, so drop the entries as well.
do
  local dir = tools.tools_dir("project")
  for _, f in ipairs(sys.listdir(dir) or {}) do
    local stale = f:match("^(frobnicate_[%d_]+)%.lua$") or f:match("^(pinned_[%d_]+)%.lua$")
    if stale then
      os.remove(dir .. "/" .. f)
      tools.registry[stale] = nil
    end
  end
end

-- ---- BBONE-136: save a function reference with the locals it reaches --------
do
  local name = nm("greet")
  local out = lua(([[
local PREFIX = "hi "
local limits = { max = 3 }
local function shout(s) return (s:upper()) end
local function fact(n) if n <= 1 then return 1 end return n * fact(n - 1) end
local function greet(args)
  local n = math.min(args.n or 1, limits.max)
  return PREFIX .. shout(args.who) .. " " .. fact(n)
end
local r = tools.save{ name = %q, fn = greet, description = "greet someone loudly",
  input_schema = { type = "object", properties = { who = { type = "string" }, n = { type = "integer" } } },
  scope = "session" }
return json.encode(r)
]]):format(name))
  local r = decoded(out)
  ok(r.ok == true, "tools.save of a multi-line local function succeeds: " .. out)
  ok(type(r.revision) == "string" and #r.revision == 12, "the save reports its revision")
  eq(tools.run(name, { who = "ann", n = 5 }), "hi ANN 6",
    "the saved tool runs with its helper, its recursive helper and its constants")
  local d = tools.registry[name]
  ok(d and d.body and not d.body:find("tools.save", 1, true),
    "the stored body holds the function, not the program that saved it")
  eq(d and d.revision, r.revision, "the registry entry carries the reported revision")
end

do -- a function written inline in the save call itself (expression form)
  local name = nm("inline")
  local out = lua(([[tools.save{ name = %q, fn = function(args) return "v:" .. tostring(args.v) end, description = "inline", input_schema = { type = "object", properties = { v = { type = "string" } } }, scope = "session" }]]):format(name))
  ok(out:find('"ok":true', 1, true), "an inline function on one line is isolated: " .. out)
  eq(tools.run(name, { v = "x" }), "v:x", "and runs as a tool")
end

do -- what cannot be written out is refused with the name to fix
  local out = lua(([[
local co = coroutine.create(function() end)
local function f(args) return tostring(co) end
return json.encode(tools.save{ name = %q, fn = f, description = "d", scope = "session" })
]]):format(nm("bad")))
  local r = decoded(out)
  ok(r.ok == false and tostring(r.error):find("upvalue co ", 1, true), "an upvalue that is not data is named: " .. out)
  ok(tools.registry[nm("bad")] == nil, "and nothing was saved")
  local out2 = lua('return json.encode(tools.save{ name = "x_' .. tag .. '", fn = "return 1" })')
  ok(decoded(out2).ok == false and out2:find("the function itself", 1, true), "a string fn is refused: " .. out2)
end

-- ---- BBONE-137: advisory validation never blocks -----------------------------
do
  local name = nm("warned")
  local out = lua(([[
local function f(a, b) return { 1, 2 } end
return json.encode(tools.save{ name = %q, fn = f, scope = "session",
  input_schema = { type = "object", properties = { q = {} }, required = { "zz" } },
  example = {} })
]]):format(name))
  local r = decoded(out)
  ok(r.ok == true, "a save with warnings still saves: " .. out)
  local w = table.concat(r.warnings or {}, "\n")
  ok(w:find("no description", 1, true), "missing description is a warning")
  ok(w:find("property q has no type", 1, true), "an untyped property is a warning")
  ok(w:find("required zz", 1, true), "a required name that is not a property is a warning")
  ok(w:find("one table", 1, true), "a function taking two parameters is a warning")
  ok(tools.registry[name] ~= nil, "and the tool is live")
  local out2 = lua(([[
local function f(args) return function() end end
return json.encode(tools.save{ name = %q, fn = f, description = "d", scope = "session",
  input_schema = { type = "object", properties = {} }, example = {} })
]]):format(nm("fnret")))
  local r2 = decoded(out2)
  ok(r2.ok == true and table.concat(r2.warnings or {}, " "):find("not a string or JSON data", 1, true),
    "an example call returning a function is a warning, not a refusal: " .. out2)
end

-- ---- BBONE-138: expected revision, and runs pinned at admission -------------
do
  local name = nm("pinned")
  local define = tools.registry.define_tool.run
  local first = define{ name = name, description = "pinned", lua = 'return "v1"', scope = "project",
    expected_revision = "none" }
  local rev1 = first:match("revision=(%x+)")
  ok(rev1 ~= nil, "define_tool reports the revision it wrote: " .. first)
  local again = define{ name = name, description = "pinned", lua = 'return "dup"', scope = "project",
    expected_revision = "none" }
  ok(again:find("revision conflict", 1, true), "create-only refuses an existing tool: " .. again)
  local stale = define{ name = name, description = "pinned", lua = 'return "x"', scope = "project",
    expected_revision = "000000000000" }
  ok(stale:find("revision conflict", 1, true) and stale:find(rev1, 1, true),
    "a stale expected revision is refused and told the live one: " .. stale)
  eq(tools.run(name, {}), "v1", "a refused update left the live body alone")
  eq(tools.current_revision("project", name), rev1, "the live revision is the one reported")

  -- A run admitted under v1 keeps v1 for every call it makes, even after a
  -- redefinition lands mid-run; the next run sees v2.
  local out = lua(([[
local before = tools.call(%q, {})
local r = tools.call("define_tool", { name = %q, description = "pinned", lua = 'return "v2"',
  scope = "project", expected_revision = %q })
local after = tools.call(%q, {})
return before .. "|" .. after .. "|" .. tostring(r:find("revision=", 1, true) ~= nil)
]]):format(name, name, rev1, name))
  eq(out, "v1|v1|true", "a run keeps the revision it was admitted with")
  eq(tools.run(name, {}), "v2", "a run admitted after the update gets the new revision")
  ok(tools.current_revision("project", name) ~= rev1, "the update moved the revision")

  -- The saving run itself sees what it saved.
  local out2 = lua(([[
local before = tools.call(%q, {})
local r = tools.save{ name = %q, fn = function(args) return "v3" end, description = "pinned", scope = "project",
  expected_revision = %q }
return before .. "|" .. tools.call(%q, {}) .. "|" .. tostring(r.ok)
]]):format(name, name, tools.current_revision("project", name), name))
  eq(out2, "v2|v3|true", "a program that saves a tool and calls it gets what it saved")
  local revs = require("toolrevisions").list(tools.tools_dir("project"), name)
  ok(#revs >= 2, "every replaced body was kept as a revision")
end

-- ---- BBONE-141: saved tools in tools.search ---------------------------------
do
  local name = nm("frobnicate")
  local out = lua(([[
local r = tools.save{ name = %q, fn = function(args) return "frob" end,
  description = "frobnicate the widget catalogue", input_schema = { type = "object", properties = {} },
  scope = "project" }
tools.call(%q, {})
return json.encode(tools.search("frobnicate widget catalogue"))
]]):format(name, name))
  local s = decoded(out)
  local hit, provider
  for _, r in ipairs(s.results or {}) do
    if r.name == name then hit = r elseif r.saved == nil then provider = r end
  end
  ok(hit and hit.saved, "the saved tool is found by what it does, marked saved: " .. out)
  ok(hit and hit.saved and hit.saved.scope == "project" and hit.saved.revision == tools.registry[name].revision,
    "with its scope and live revision")
  if bog.db and bog.store and bog.store.tool_stats then
    ok(hit and hit.saved and hit.saved.calls >= 1, "and its usage count")
  end
  ok(provider == nil or provider.saved == nil, "built-in tools carry no saved block")
end

-- ---- a saved tool's own calls are asked about (BBONE-145) ------------------------
-- Saving a tool approves nothing it does later: a call it makes to a tool that
-- asks parks inside the saved tool's run, which then goes on or is refused.
do
  local perm = require("perm")
  local name = "parks_" .. tag
  local made = lua(string.format([[return json.encode(tools.save{ name = %q, description = "writes a file",
    input_schema = { type = "object", properties = { path = { type = "string" } } },
    fn = function(args) return "tool saw: " .. tools.call("write", { path = args.path, content = "x" }) end })]], name))
  ok(decoded(made).ok == true, "the tool is saved (" .. tostring(made) .. ")")
  local function run_parked(path, verdict)
    local asked
    local st = { mode = "smart", tool_policy = {}, tool_table = false, workspace = bog.userdir }
    local run = perm.wrap_run(tools.run, st, { owns_mode = true, on_ask = function(rec) asked = rec end })
    local out
    local co = coroutine.create(function() out = run(name, { path = path }) end)
    local function step()
      local okr, why = coroutine.resume(co)
      if not okr then error(debug.traceback(co, tostring(why)), 0) end
    end
    for _ = 1, 1000 do
      if asked or coroutine.status(co) == "dead" then break end
      step()
    end
    ok(asked and asked.name == "write", verdict .. ": the nested write asks (" .. tostring(asked and asked.name or out) .. ")")
    if not asked then return out end
    for _ = 1, 3 do step() end
    eq(coroutine.status(co), "suspended", verdict .. ": the saved tool waits for the answer")
    ok(perm.pending[asked.request_id] == asked, verdict .. ": and the ask is in the pending list")
    eq(sys.stat(path), nil, verdict .. ": nothing is written while it waits")
    assert(perm.resolve(asked.request_id, verdict))
    for _ = 1, 1000 do
      if coroutine.status(co) == "dead" then break end
      step()
    end
    eq(coroutine.status(co), "dead", verdict .. ": the answer lets the run finish")
    eq(perm.pending[asked.request_id], nil, verdict .. ": and settles the ask")
    return out
  end
  local yes, no = bog.userdir .. "/" .. name .. "_yes", bog.userdir .. "/" .. name .. "_no"
  local out = run_parked(yes, "approve")
  local f = io.open(yes, "rb")
  eq(f and f:read("a"), "x", "approve: the parked write ran")
  ok(tostring(out):find("tool saw: ", 1, true) == 1, "approve: the saved tool went on with its answer (" .. tostring(out) .. ")")
  out = run_parked(no, "reject")
  eq(sys.stat(no), nil, "reject: nothing was written")
  ok(tostring(out):find("permission_error", 1, true) ~= nil, "reject: the saved tool sees the refusal (" .. tostring(out) .. ")")
end

io.write(string.format("toolsave: %d passed, %d failed\n", passed, failed))
if failed > 0 then os.exit(1) end
