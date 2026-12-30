-- toolshare.lua -- BBONE-139 and BBONE-140: a private tool reaches the shared
-- scope only through publish_tool (owner review of the exact source in the
-- ask, the reviewed revision named, the harden evidence gate passed), runs
-- admitted before a publish keep the revision they pinned, and a shared tool
-- another shared tool calls cannot be removed.
local tools = require("tools")
local toolshare = require("toolshare")
local perm = require("perm")
local util = require("util")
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
local function drive(f) return require("sched").drive(f) end
local function run(name, args) return drive(function() return tools.run(name, args) end) end
local function define(name, body, scope)
  local out = run("define_tool", { name = name, description = "test tool " .. name, lua = body,
    scope = scope or "global" })
  return out:match("revision=(%x+)"), out
end
local function publish(a) return run("publish_tool", a) end
local function refused(s) return type(s) == "string" and s:match("^Tool error:") ~= nil end

-- The suite's HOME outlives a run, so each run names its own tools.
local tag = string.format("%d_%d", os.time(), math.random(1e6))
local function nm(base) return base .. "_" .. tag end
local shared_dir = toolshare.dir()
local global_dir = tools.tools_dir("global")

-- ---- BBONE-139: publish through review, expected revision and evidence -----
local A = nm("alpha")
local revA = define(A, 'return "a:" .. tostring(args.x or "")')
ok(revA ~= nil, "define_tool reports alpha's revision")
local private_text = util.read_file(global_dir .. "/" .. A .. ".lua")

do
  local out = run("define_tool", { name = nm("direct"), description = "d", lua = 'return "d"',
    scope = "shared" })
  ok(refused(out) and out:find("publish_tool", 1, true) ~= nil,
    "define_tool cannot write to the shared scope: " .. out)
  ok(sys.stat(shared_dir .. "/" .. nm("direct") .. ".lua") == nil, "and nothing was written there")
end

do
  local out = publish({ name = A, cases = { { args = { x = 1 } } } })
  ok(refused(out) and out:find("expected_revision", 1, true) ~= nil,
    "publishing without naming the reviewed revision is refused: " .. out)
  out = publish({ name = A, expected_revision = "000000000000", cases = { { args = { x = 1 } } } })
  ok(refused(out) and out:find("revision conflict", 1, true) ~= nil,
    "publishing a revision other than the live source is refused: " .. out)
  out = publish({ name = A, expected_revision = revA })
  ok(refused(out) and out:find("evidence_missing", 1, true) ~= nil,
    "with no case and no recorded use the evidence gate refuses: " .. out)
  out = publish({ name = A, expected_revision = revA, cases = { { args = { x = 1 }, expect = "zzz" } } })
  ok(refused(out) and out:find("verifier_failed", 1, true) ~= nil,
    "a failing case refuses the publish: " .. out)
  ok(sys.stat(shared_dir .. "/" .. A .. ".lua") == nil, "a refused publish writes nothing shared")
  eq(tools.registry[A].scope, "global", "and the private tool is still the live one")
end

-- The ask a person answers carries the exact source, and auto mode still asks.
do
  local input = { name = A, expected_revision = revA }
  local rec = perm.request("publish_tool", input)
  ok(tostring(rec.summary):find(revA, 1, true) ~= nil, "the ask names the revision: " .. tostring(rec.summary))
  local r = toolshare.review(input)
  eq(r and r.new, private_text, "the reviewed text is the private tool file byte for byte")
  ok(rec.diff ~= nil, "the ask carries a diff of that source against the shared copy")
  local stale = toolshare.review({ name = A, expected_revision = "111111111111" })
  ok(stale.summary:find("will be refused", 1, true) ~= nil, "a stale revision is flagged in the ask")
  eq((perm.decide("publish_tool", input, { mode = "smart", tool_table = false })), "ask",
    "publish_tool asks for review in smart mode")
  eq((perm.decide("publish_tool", input, { mode = "edits", tool_table = false,
    rules = { publish_tool = "allow" } })), "ask",
    "and where a rule would allow it")
  eq((perm.decide("publish_tool", input, { mode = "smart", tool_table = false,
    tool_policy = { publish_tool = "allow" } })), "allow",
    "the owner's own always for publish_tool skips the review")
  eq((perm.decide("publish_tool", input, { mode = "auto", tool_table = false,
    tool_policy = { publish_tool = "deny" } })), "deny", "a deny still denies")
end

do
  local out = publish({ name = A, expected_revision = revA, cases = { { args = { x = 1 }, expect = "a:1" } } })
  ok(not refused(out), "a reviewed revision with a passing case publishes: " .. out)
  eq(util.read_file(shared_dir .. "/" .. A .. ".lua"), private_text,
    "the shared file is exactly the reviewed source")
  eq(tools.current_revision("shared", A), revA, "so the shared revision is the reviewed one")
  ok(sys.stat(global_dir .. "/" .. A .. ".lua") == nil, "the private copy no longer shadows it")
  local kept = require("toolrevisions").list(global_dir, A)
  ok(kept[1] and kept[1].id == revA, "the private copy is kept in its revisions")
  eq(tools.registry[A].scope, "shared", "the shared tool is the live one")
  eq(run(A, { x = 2 }), "a:2", "and it runs")
end

-- Recorded use without failures is evidence on its own (harden.tool_gate).
do
  local h = require("harden")
  ok(h.tool_gate({ stats = { calls = 5, failures = 0 }, min_obs = 3 }) == true,
    "enough recorded calls without failure pass the gate")
  local g, e = h.tool_gate({ stats = { calls = 5, failures = 1 }, min_obs = 3 })
  ok(g == nil and e.code == "evidence_missing", "a recorded failure holds it back")
  g, e = h.tool_gate({ cases = { { passed = true }, { passed = false, detail = "x" } } })
  ok(g == nil and e.code == "verifier_failed", "one failing case beats a passing one")
end

-- ---- republish: the shared revision being replaced must be named -----------
local revA2 = define(A, 'return "A2:" .. tostring(args.x or "")')
do
  local out = publish({ name = A, expected_revision = revA2, cases = { { args = { x = 1 } } } })
  ok(refused(out) and out:find("shared_revision", 1, true) ~= nil,
    "replacing a shared tool needs the shared revision it replaces: " .. out)
  out = publish({ name = A, expected_revision = revA2, shared_revision = "222222222222",
    cases = { { args = { x = 1 } } } })
  ok(refused(out) and out:find("revision conflict", 1, true) ~= nil, "a stale shared revision is refused")
end

-- A run admitted before the publish keeps the revision it pinned: the shared
-- revA is live when it starts, and it defines and publishes revA2 itself.
ok(not refused(run("remove_tool", { name = A, scope = "global" })), "the unpublished copy is dropped")
eq(run(A, { x = 1 }), "a:1", "so the shared revision is live again")
do
  local code = ([[
local before = tools.call(%q, { x = 1 })
tools.call("define_tool", { name = %q, description = %q, scope = "global",
  lua = 'return "A2:" .. tostring(args.x or "")' })
local r = tools.call("publish_tool", { name = %q, expected_revision = %q, shared_revision = %q,
  cases = { { args = { x = 1 }, expect = "A2:1" } } })
local after = tools.call(%q, { x = 1 })
return before .. "|" .. after .. "|" .. r
]]):format(A, A, "test tool " .. A, A, revA2, revA, A)
  local out = run("lua", { code = code })
  local before, after, msg = out:match("^(.-)|(.-)|(.*)$")
  eq(before, "a:1", "the run was admitted with shared revision " .. revA .. " live: " .. out)
  eq(after, "a:1", "it keeps that pin across the publish of " .. revA2)
  ok(msg and msg:find("Published", 1, true) ~= nil, "the publish inside the run succeeded: " .. tostring(msg))
  eq(tools.current_revision("shared", A), revA2, "the shared copy is the new revision")
  eq(run(A, { x = 3 }), "A2:3", "a run admitted afterwards gets it")
end

-- ---- BBONE-140: dependency protection -------------------------------------
local P = nm("priv")
define(P, 'return "p"')
local B = nm("beta")
do
  local revB = define(B, ('return "b>" .. tools.call(%q, {})'):format(P))
  local out = publish({ name = B, expected_revision = revB, cases = { { args = {} } } })
  ok(refused(out) and out:find(P, 1, true) ~= nil and out:find("not shared", 1, true) ~= nil,
    "a tool that calls a private tool cannot be published: " .. out)
  -- calling a built-in is fine; calling a shared tool is fine
  revB = define(B, ('local a = tools.call(%q, { x = 9 }); return "b>" .. a'):format(A))
  out = publish({ name = B, expected_revision = revB, cases = { { args = {}, expect = "b>A2:9" } } })
  ok(not refused(out), "a tool that calls only shared tools publishes: " .. out)
end

-- A case may compute up to its deadline: it does so in a pool worker, so the
-- loop goes on for every other agent, and what the loop let in meanwhile is seen.
do
  local uv, pool = require("uv"), require("execpool")
  local C, ASK, EDIT = nm("computes"), nm("ask"), nm("edits")
  local turned, busy = false, 0
  tools.register(ASK, { description = "has the loop turned", effect = "pure",
    input_schema = { type = "object", properties = {} }, run = function()
      for _, w in ipairs(pool.pids()) do if w.state == "busy" then busy = busy + 1 end end
      return turned and "turned" or "no"
    end })
  local rev = define(C, ([[for _ = 1, 100 do
    if tools.call(%q, {}) == "turned" then return "turned" end
    local t0 = os.clock() while os.clock() - t0 < 0.01 do end
  end return "stood still"]]):format(ASK))
  local timer = uv.new_timer()
  timer:start(1, 0, function() turned = true end)
  local out = publish({ name = C, expected_revision = rev, cases = { { args = {}, expect = "turned" } } })
  timer:stop(); timer:close()
  ok(not refused(out), "the loop turns while a case computes: " .. out)
  ok(busy > 0, "the case ran in a pool worker")

  local path = global_dir .. "/" .. C .. ".lua"
  local function edited(what)
    tools.register(EDIT, { description = "an edit by someone else", effect = "pure",
      input_schema = { type = "object", properties = {} }, run = function() what(); return "ok" end })
    local r = define(C, ("return tools.call(%q, {})"):format(EDIT))
    return r, publish({ name = C, expected_revision = r, shared_revision = tools.current_revision("shared", C),
      cases = { { args = {} } } })
  end
  local shared_was = util.read_file(shared_dir .. "/" .. C .. ".lua")
  local _, said = edited(function() util.write_file(path, util.read_file(path) .. "\n-- a later edit\n") end)
  ok(refused(said) and said:find("changed while its cases ran", 1, true), "an edit made during the cases is seen: " .. said)
  ok((util.read_file(path) or ""):find("a later edit", 1, true), "and is not archived away")
  _, said = edited(function() util.write_file(shared_dir .. "/" .. C .. ".lua", shared_was .. "\n-- another publish\n") end)
  ok(refused(said) and said:find("changed while its cases ran", 1, true), "so is another publish: " .. said)
  ok((util.read_file(shared_dir .. "/" .. C .. ".lua") or ""):find("another publish", 1, true), "which is not written over")
  tools.registry[ASK], tools.registry[EDIT] = nil, nil
  run("remove_tool", { name = C, scope = "shared" }); run("remove_tool", { name = C, scope = "global" })
end

do
  local deps = toolshare.dependents(A)
  eq(#deps == 1 and deps[1], B, "beta is recorded as depending on alpha")
  local out = run("remove_tool", { name = A, scope = "shared" })
  ok(refused(out) and out:find(B, 1, true) ~= nil,
    "a shared tool another shared tool calls cannot be removed: " .. out)
  ok(sys.stat(shared_dir .. "/" .. A .. ".lua") == "file", "it is still there")
  out = run("remove_tool", { name = B, scope = "shared" })
  ok(not refused(out), "the caller can be removed: " .. out)
  ok(tools.registry[B] == nil, "and leaves the registry")
  ok(#require("toolrevisions").list(shared_dir, B) >= 1, "it was archived first")
  out = run("remove_tool", { name = A, scope = "shared" })
  ok(not refused(out), "with no dependents left, alpha can be removed: " .. out)
  ok(sys.stat(shared_dir .. "/" .. A .. ".lua") == nil, "and is gone")
  out = run("remove_tool", { name = P, scope = "global" })
  ok(not refused(out), "private tools are removed without a dependency check: " .. out)
end

-- Removing a project or global tool brings back the tool it shadowed.
do
  local S = nm("shadow")
  local rev = define(S, 'return "shared"')
  publish({ name = S, expected_revision = rev, cases = { { args = {} } } })
  define(S, 'return "global"')
  eq(run(S, {}), "global", "a global tool shadows the shared one of the same name")
  run("remove_tool", { name = S, scope = "global" })
  eq(run(S, {}), "shared", "removing it makes the shared one live again")
  run("remove_tool", { name = S, scope = "shared" })
end

io.write(string.format("toolshare: %d passed, %d failed\n", passed, failed))
if failed > 0 then os.exit(1) end
