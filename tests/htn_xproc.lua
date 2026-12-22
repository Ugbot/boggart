-- htn_xproc.lua -- an HTN plan's unordered subtasks are work items on the
-- shared blackboard (lua/workitems.lua over lua/bb.lua), so worker processes
-- take and run them (BSWARM-81/82). The parent defines the domain through the
-- define_htn tool, which stores it; the children have never seen it and load
-- it from the store. Each subtask runs exactly once across all processes, the
-- parent continues only when the whole group is done, the effects of items
-- run elsewhere land in the parent's world, and an item that fails in another
-- process fails the parent's method, which replans.
-- Run: BOGGART_TEST_BIN=build/boggart build/boggart --eval tests/htn_xproc.lua
if package.config:sub(1, 1) == "\\" then
  io.write("htn_xproc: skipped (POSIX shell needed to background a child)\n")
  os.exit(77)
end
bog.store.open()
local bb = require("bb")
local htn = require("htn")
local work = require("workitems")
local tools = require("tools")

local passed, failed = 0, 0
local function ok(cond, name)
  if cond then passed = passed + 1
  else failed = failed + 1; io.write("FAIL: ", name, "\n") end
end

-- the test home persists between runs; start from an empty board
bb.get("init")
for _, t in ipairs({ "bb_facts", "bb_work", "bb_work_deps" }) do bog.db:exec("DELETE FROM " .. t) end

local bin = os.getenv("BOGGART_TEST_BIN") or "./boggart"
local dir = sys.tmpdir() .. "/htn-xproc-" .. sys.pid()
assert(sys.mkdir_p(dir))
local function sh(cmd) return os.execute(cmd) end
local function q(s) return "'" .. tostring(s):gsub("'", "'\\''") .. "'" end
local function exists(p) local f = io.open(p, "r"); if f then f:close() end; return f ~= nil end
local function wait_for(p, what)
  for _ = 1, 1200 do
    if exists(p) then return true end
    sh("sleep 0.05")
  end
  error("timed out waiting for " .. what)
end

-- ---- the domain, defined through the tool (and so stored) -------------------
local function define(spec)
  local out = tools.run("define_htn", spec)
  ok(out:find("stored", 1, true), "define_htn stored " .. spec.name .. ": " .. out)
end
define({ name = "xfan", methods = { { name = "only", subtasks = {
  { task = "xparts" },
  { tool = "merge", pre = { a = true, b = true, c = true, d = true }, effect = { merged = true } },
} } } })
define({ name = "xparts", methods = { { name = "split", order = "unordered", subtasks = {
  { tool = "part_a", effect = { a = true } }, { tool = "part_b", effect = { b = true } },
  { tool = "part_c", effect = { c = true } }, { tool = "part_d", effect = { d = true } },
} } } })
define({ name = "xbuild", methods = {
  { name = "parallel", order = "unordered", subtasks = {
      { tool = "slow_ok", effect = { half = true } }, { tool = "part_bad" } } },
  { name = "serial", subtasks = { { tool = "serial_build", effect = { built = true } } } },
} })

-- ---- worker processes --------------------------------------------------------
-- Each logs "<who> <tool>" for every tool it runs; part_bad fails anywhere.
local KIDS = 2
local stop = dir .. "/stop"
for k = 1, KIDS do
  local script = dir .. "/kid" .. k .. ".lua"
  local f = assert(io.open(script, "w"))
  f:write(string.format([[
bog.store.open()
local htn = require("htn")
local name, log, ready, stop, fin = %q, %q, %q, %q, %q
-- the domain was defined in another process: planning here loads it
local tree = htn.plan("xfan", {})
-- written aside and renamed: the parent waits for the file to exist, and a
-- loaded run read it between open and write
local r = assert(io.open(ready .. ".tmp", "w")); r:write(tree and "planned" or "no plan"); r:close()
assert(os.rename(ready .. ".tmp", ready))
local function dispatch(tool)
  local f = assert(io.open(log, "a")); f:write(name, " ", tool, "\n"); f:close()
  os.execute("sleep 0.2")  -- long enough that the others take their own items
  if tool == "part_bad" then return "Tool error: [runtime_error] part_bad broke in " .. name end
  return "ran " .. tool
end
while not io.open(stop, "r") do
  if not htn.work_once(name, nil, { dispatch = dispatch }) then os.execute("sleep 0.02") end
end
local d = assert(io.open(fin, "w")); d:write("ok"); d:close()
]], "kid" .. k, dir .. "/kid" .. k .. ".log", dir .. "/kid" .. k .. ".ready", stop,
    dir .. "/kid" .. k .. ".fin"))
  f:close()
  sh(q(bin) .. " --eval " .. q(script) .. " >" .. q(dir .. "/kid" .. k .. ".out") .. " 2>&1 &")
end
-- The children poll until they see the stop file. If the parent dies before
-- it writes one they would poll forever in this test home and take the next
-- run's items (seen after a loaded run died, BTEST-38), so any error writes it.
local function stop_children() local g = io.open(stop, "w"); if g then g:close() end end
local ran, why = xpcall(function()
for k = 1, KIDS do wait_for(dir .. "/kid" .. k .. ".ready", "child " .. k .. " to start") end
for k = 1, KIDS do
  local f = io.open(dir .. "/kid" .. k .. ".ready"); local s = f:read("a"); f:close()
  ok(s == "planned", "child " .. k .. " planned with the stored domain: " .. s)
end

-- ---- the parent runs the plan ------------------------------------------------
local lead_log = dir .. "/lead.log"
local function world()
  local w = {}
  return w,
    function() local s = {} for k in pairs(w) do s[k] = true end return s end,
    function(e) for k, v in pairs(e or {}) do w[k] = v and true or nil end end
end
local function lead_dispatch(tool)
  local f = assert(io.open(lead_log, "a")); f:write("lead ", tool, "\n"); f:close()
  -- The lead holds its item until a worker process has run one, so the
  -- cross-process check below does not rest on the children polling within
  -- the lead's 0.2 s per item: on a loaded machine they did not, and the lead
  -- ran all four.
  if tool:match("^part_") then
    for _ = 1, 1200 do
      if exists(dir .. "/kid1.log") or exists(dir .. "/kid2.log") then break end
      sh("sleep 0.05")
    end
  end
  sh("sleep 0.2")
  if tool == "part_bad" then return "Tool error: [runtime_error] part_bad broke in lead" end
  return "ran " .. tool
end
-- the parent is a plain --eval script (no scheduler to yield to), so it waits
-- on its group by sleeping between looks
local function wait() sh("sleep 0.05"); return true end

local function runs()
  local by_tool, by_who = {}, {}
  for _, p in ipairs({ lead_log, dir .. "/kid1.log", dir .. "/kid2.log" }) do
    if exists(p) then
      for line in io.lines(p) do
        local who, tool = line:match("^(%S+) (%S+)$")
        by_tool[tool] = by_tool[tool] or {}
        table.insert(by_tool[tool], who)
        by_who[who] = (by_who[who] or 0) + 1
      end
    end
  end
  return by_tool, by_who
end

local w, snap, apply = world()
local r = htn.run("xfan", { dispatch = lead_dispatch, snapshot = snap, apply = apply,
  worker = "lead", wait = wait })
ok(r.ok, "xfan completed: " .. tostring(r.error))
local by_tool, by_who = runs()
local once = true
for _, t in ipairs({ "part_a", "part_b", "part_c", "part_d" }) do
  if not by_tool[t] or #by_tool[t] ~= 1 then once = false end
end
ok(once, "every unordered subtask ran exactly once across the processes")
ok((by_who.kid1 or 0) + (by_who.kid2 or 0) >= 1,
  string.format("worker processes took items (lead %d, kid1 %d, kid2 %d)",
    by_who.lead or 0, by_who.kid1 or 0, by_who.kid2 or 0))
ok(by_tool.merge and #by_tool.merge == 1 and by_tool.merge[1] == "lead", "the ordered step ran once, in the parent")
ok(w.a and w.b and w.c and w.d and w.merged,
  "effects of items run elsewhere were applied to the parent's world")
ok(#work.list() == 0, "the finished group left the board")

-- ---- a step failing in any process fails the method and replans --------------
w, snap, apply = world()
r = htn.run("xbuild", { dispatch = lead_dispatch, snapshot = snap, apply = apply,
  worker = "lead", wait = wait })
ok(r.ok, "xbuild recovered: " .. tostring(r.error))
ok(r.attempts[1] and r.attempts[1].ok == false and r.attempts[1].banned == "xbuild/parallel",
  "the failed item banned the unordered method: " .. tostring(r.attempts[1] and r.attempts[1].banned))
ok(tostring(r.attempts[1].error):find("part_bad broke", 1, true), "the failure carries the step's error")
ok(r.tree and r.tree.method == "serial" and w.built, "the replan ran the serial method")
by_tool = runs()
ok(by_tool.part_bad and #by_tool.part_bad == 1, "part_bad ran once (by " ..
  tostring(by_tool.part_bad and by_tool.part_bad[1]) .. ")")

end, debug.traceback)
stop_children()
if not ran then io.write("htn_xproc: ", tostring(why), "\n"); os.exit(1) end
for k = 1, KIDS do wait_for(dir .. "/kid" .. k .. ".fin", "child " .. k .. " to stop") end
sys.rmtree(dir)
io.write(string.format("htn_xproc: %d passed, %d failed\n", passed, failed))
if failed > 0 then os.exit(1) end
