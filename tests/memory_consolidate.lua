-- memory_consolidate.lua -- expired working memories are summarised into one
-- episodic memory before they are forgotten (BTEAM-29, lua/consolidate.lua).
--   1. with a model: one summary per project, projects and crews never mixed,
--      the working rows gone, important and current ones kept;
--   2. a note changed, or forgotten, while the model wrote is not folded;
--   3. a failing model keeps the notes for the next run, and not for ever;
--   4. with no model they are forgotten at once, by a write as before;
--   5. the batch is bounded;
--   6. the summary, recalled often enough, moves on to semantic;
--   7. a serve runs it on its own timer.
-- The model is a function here and the clock is an argument.
local fails, count = 0, 0
local function ck(c, msg) count = count + 1; if not c then fails = fails + 1; io.write("  FAIL: ", msg, "\n") end; return c end
local function eq(a, b, msg) return ck(a == b, string.format("%s (got %s, want %s)", msg, tostring(a), tostring(b))) end

local base = os.tmpname() .. "_boggart_consolidate"
bog.userdir = base .. "/home"
sys.mkdir_p(bog.userdir)
if bog.db then bog.db:close() end
bog.db = nil
bog.store.open()
local C, R, mem, route = require("consolidate"), require("recall"), require("memory"), require("route")
local DAY = 86400
local NOW = 2000000000
local model = { model = "small", name = "utility" }
route.utility_configured = function() return model end
local calls = {}
local answer = function() return "The parser was fixed.\27[31m" end
C.summarize = function(system, user, r) calls[#calls + 1] = { system = system, user = user, route = r }; return answer(#calls) end

local function put(title, body, project, days, importance, tier)
  bog.store.mem_put(title, body, project, { tier = tier or "working", importance = importance })
  bog.db:run("UPDATE memory SET updated=? WHERE title=? AND COALESCE(project,'')=?",
    { NOW - math.floor(days * DAY), title, project or "" })
end
local function rows(where)
  return bog.db:query("SELECT * FROM memory WHERE " .. (where or "1=1") .. " ORDER BY id")
end
local function reset() bog.db:run("DELETE FROM memory"); calls = {} end
-- as the serve does: an actor on the scheduler
bog.sched = require("sched")
local function run(now)
  local out
  local h = bog.events.on("memory:consolidated", function(_, d) out = d end)
  ck(C.tick(now or NOW), "a run starts")
  bog.sched.run()
  bog.events.off(h)
  return out or {}
end

-- ---- 1. with a model
put("a1", "parser: off by one in peek", "alpha", 10)
put("a2", "parser: fixed, tests added", "alpha", 9)
put("b1", "beta secret plan", "beta", 10)
put("c1", "crew note", "crew:eng", 10)
put("now", "still working on this", "alpha", 1)
put("keep", "important", "alpha", 30, 0.9)
local out = run()
eq(#calls, 3, "one call per project")
eq(calls[1].route, model, "to the utility model")
ck(calls[1].user:find("off by one", 1, true) and calls[1].user:find("tests added", 1, true), "with a project's expired notes")
for _, c in ipairs(calls) do
  ck(not (c.user:find("beta secret", 1, true) and c.user:find("parser", 1, true)), "projects are never mixed")
  ck(not c.user:find("still working", 1, true) and not c.user:find("important", 1, true), "nor current or important ones sent")
end
local a = rows("project='alpha' AND tier='episodic'")
eq(#a, 1, "alpha's notes are one episodic memory")
eq(a[1] and a[1].body, "The parser was fixed.[31m", "of what the model wrote, control bytes dropped")
eq(a[1] and a[1].updated, NOW, "dated now")
eq(#rows("project='beta' AND tier='episodic'"), 1, "beta has its own")
eq(#rows("project='crew:eng' AND tier='episodic'"), 1, "and the crew")
eq(#rows("tier='working'"), 2, "the notes it was made from are gone, the current and the important one are not")
eq(out.summarised, 3, "the run says so"); eq(out.folded, 4, "and how many notes went in")
eq(#rows("body LIKE '%beta secret%'"), 0, "none left")
run()
eq(#calls, 3, "a second run has nothing to do")
-- the same day's next batch does not collide with the first
put("a3", "later note", "alpha", 10)
run()
eq(#rows("project='alpha' AND tier='episodic'"), 2, "a second summary the same day is a second memory")

-- ---- 2. a note that changes while the model writes
reset()
put("x1", "one", "alpha", 10); put("x2", "forget me", "alpha", 10)
answer = function() bog.store.mem_del("x2", "alpha"); return "one, and forget me" end
out = run()
eq(out.failed, 1, "a note forgotten meanwhile stops the fold")
eq(#rows("body LIKE '%forget me%'"), 0, "and does not live on in a summary")
eq(#rows("title='x1'"), 1, "the other waits for the next run")
answer = function() bog.db:run("UPDATE memory SET accessed=? WHERE title='x1'", { NOW }); return "one" end
run()
eq((rows("title='x1'")[1] or {}).tier, "working", "a note recalled meanwhile is in use, and stays")

-- ---- 3. a model that fails
reset()
put("y1", "one", "alpha", 10)
for _, bad in ipairs({ function() error("no route to host") end, function() return "  \n" end }) do
  answer = bad
  out = run()
  eq(out.failed, 1, "a failed call is counted")
  eq(#rows("title='y1'"), 1, "and the note kept for the next run")
end
-- a write sweeps by the real clock: it leaves a newly expired one to a serve
for title, days in pairs({ fresh = 8, stale = 20 }) do
  put(title, "one", "alpha", 0)
  bog.db:run("UPDATE memory SET updated=? WHERE title=?", { os.time() - days * DAY, title })
end
mem.remember("other", "a write")
eq(#rows("title='fresh'"), 1, "a write leaves an expired note for a serve to summarise")
eq(#rows("title='stale'"), 0, "but not for ever")
bog.db:run("DELETE FROM memory WHERE title<>'y1'")
run(NOW + C.SPARE_S)
eq(#rows("title='y1'"), 0, "past the spare time it is forgotten without a summary")
answer = function() return "NOTHING" end
put("y2", "ran ls", "alpha", 10)
run()
eq(#rows("title='y2'") + #rows("tier='episodic'"), 0, "notes with nothing in them leave nothing")

-- ---- 4. no model
reset()
model = nil
eq(C.spare(), 0, "with no model a write waits for nothing")
put("z1", "one", "alpha", 10)
out = run()
eq(#calls, 0, "no call"); eq(out.forgotten, 1, "a plain delete"); eq(#rows(), 0, "it is gone")
model = { model = "small", name = "utility" }
eq(C.spare(), C.SPARE_S, "with one, a write leaves them for a serve")

-- ---- 5. bounds
reset()
answer = function() return "summary" end
for p = 1, 5 do for i = 1, 25 do put("n" .. i, string.rep("x", 5000), "p" .. p, 10) end end
out = run()
eq(#calls, C.GROUPS, "a run makes a bounded number of calls")
local big = 0
for _, c in ipairs(calls) do big = math.max(big, #c.user) end
ck(big <= C.INPUT_MAX, "of a bounded size: " .. big)
ck(out.folded <= C.GROUPS * C.BATCH and out.folded > 0, "over a bounded batch: " .. tostring(out.folded))
eq(#rows("tier='working'"), 125 - out.folded, "the rest wait")

-- ---- 6. on to semantic
reset()
answer = function() return "the release was cut from main" end
put("r1", "release from main", nil, 10)
run()
for i = 1, R.PROMOTE_HITS do mem.recall("release main", { now = NOW + i }) end
eq((rows()[1] or {}).tier, "semantic", "a summary recalled " .. R.PROMOTE_HITS .. " times is semantic")

-- ---- 7. a serve's timer
local bin = os.getenv("BOGGART_TEST_BIN")
if package.config:sub(1, 1) ~= "\\" and bin and bin ~= "" then
  local uv, util = require("uv"), require("util")
  local home = base .. "/serve"
  sys.mkdir_p(home .. "/lua")
  assert(util.write_file(home .. "/lua/consolidate_probe.lua", string.format([[
return function(bog)
  local C = require("consolidate")
  C.FIRST_S = 1
  require("route").utility_configured = function() return { model = "small" } end
  C.summarize = function() return "serve wrote this" end
  bog.events.on("memory:consolidated", function()
    local f = io.open(%q, "w")
    for _, r in ipairs(bog.db:query("SELECT tier,body FROM memory")) do f:write(r.tier, "=", r.body, "\n") end
    f:close()
  end)
  local start = C.start
  C.start = function(...)
    bog.store.mem_put("w", "old note", nil, { tier = "working" })
    bog.db:run("UPDATE memory SET updated=?", { os.time() - 8 * 86400 })
    return start(...)
  end
end
]], base .. "/ran")))
  local log = base .. "/serve.log"
  local p = io.popen(string.format("exec env -u BOGGART_SERVE_TOKEN HOME=%s BOGGART_HOME=%s BOGGART_EXTENSIONS=consolidate_probe "
    .. "ANTHROPIC_API_KEY=k ANTHROPIC_BASE_URL=http://127.0.0.1:1 '%s' serve --port 0 --model claude-test-local >%s 2>&1 </dev/null & echo $!",
    home, home, bin, log))
  local pid = tonumber(p:read("l")); p:close()
  local at = uv.hrtime() + 120e9
  while not (util.read_file(base .. "/ran") or ""):find("\n", 1, true) and uv.hrtime() < at do uv.sleep(50) end
  eq(util.read_file(base .. "/ran"), "episodic=serve wrote this\n", "a serve consolidates on its timer: "
    .. tostring(util.read_file(log)))
  os.execute(string.format("kill -KILL %d 2>/dev/null", pid))
end

if fails > 0 then io.write("FAIL memory_consolidate: ", fails, " of ", count, " check(s) (", base, ")\n"); os.exit(1) end
if bog.db then bog.db:close(); bog.db = nil end
sys.rmtree(base)
print("memory_consolidate: " .. count .. " checks passed")
