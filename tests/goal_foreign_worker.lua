-- goal_foreign_worker.lua -- another coding agent as a goal's worker
-- (BSWARM-14). A persisted goal's turns spawn backend = "claude" children
-- through the stand-in CLI (tests/fixtures/foreign). Checked over the routes a
-- client uses:
--   * GET /goals/:id lists the child as that goal's worker, with its prompt,
--     its result, usage and cost; its progress events name the worker thread,
--     and GET /goals/locate leads from the worker back to the goal
--   * steering or prompting a running headless child is refused as
--     409 child_thread, not accepted and lost
--   * interrupting it (POST /threads/:id/cancel) kills its process group,
--     shows on the goal as a cancelled worker, unblocks the turn that awaits
--     it, and leaves the goal resumable: the resumed goal finishes
-- Run: boggart --eval tests/goal_foreign_worker.lua (from the source root)
local uv = require("uv")
if not os.execute("command -v python3 >/dev/null 2>&1") then
  io.write("SKIP goal_foreign_worker: python3 is not installed\n"); os.exit(77)
end
local cwd = assert(uv.cwd())
local root = os.tmpname() .. "_goal_foreign"
sys.mkdir_p(root .. "/work")
bog.userdir = root .. "/home"
sys.mkdir_p(bog.userdir)
uv.os_setenv("HOME", root .. "/home")
uv.os_setenv("PATH", cwd .. "/tests/fixtures/foreign:" .. (os.getenv("PATH") or "/usr/bin:/bin"))
local slog = root .. "/stub.jsonl"
uv.os_setenv("FOREIGN_STUB_LOG", slog)
if bog.db then bog.db:close(); bog.db = nil end
bog.store.open()

local json = require("json")
local G, GS, events, tools = require("goal"), require("goalstore"), bog.events, require("tools")
require("perm").set_mode("auto")
bog.activate_agents()
bog.thread.max_agents = 8
require("threadapi")
local routes = require("control").routes

-- the workers' directory: in the checkout itself a child would be held to the
-- tests boggart.tests.lua declares, this one among them
tools.project_root = function() return root .. "/work" end

local fails, count = 0, 0
local function ck(c, msg) count = count + 1; if not c then fails = fails + 1; io.write("  FAIL: ", msg, "\n") end; return c end
local function eq(a, b, msg) return ck(a == b, string.format("%s (got %s, want %s)", msg, tostring(a), tostring(b))) end
local function read(p) local f = io.open(p, "r"); if not f then return "" end; local s = f:read("a"); f:close(); return s end

-- one request through the route table, as serve dispatches it
local function http(method, path, body)
  for _, r in ipairs(routes) do
    if r.method == method then
      local caps = table.pack(path:match(r.pattern))
      if caps[1] then
        local st, out = r.fn({ method = method, path = path, query = "", headers = {},
          body = body and json.encode(body) or "" }, table.unpack(caps, 1, caps.n))
        return st, type(out) == "string" and json.decode(out) or out
      end
    end
  end
  error("no route " .. method .. " " .. path)
end
-- wait in the actor until fn() is true; the deadline is only for a hang
local function wait_for(fn, what)
  local t0 = uv.hrtime()
  while not fn() do
    if (uv.hrtime() - t0) / 1e9 > 120 then error("timed out waiting for " .. what, 0) end
    coroutine.yield()
  end
end
local function alive(pid) return uv.kill(pid, 0) == 0 end

local progress = {}
events.on("thread:child_progress", function(_, d) progress[#progress + 1] = d end)
local function seen(tid, kind)
  for _, p in ipairs(progress) do if p.child_thread == tid and p.kind == kind then return p end end
end

local function spawn(input)
  input.backend = "claude"
  local out = tools.run("spawn", input)
  local okj, r = pcall(json.decode, out)
  if not okj then error("spawn: " .. tostring(out), 0) end
  return r
end

-- the goal's own conversation: what its turns' await listens as
local sid = bog.store.thread_create({ title = "the goal's conversation" })
bog.active_session = function() return { id = sid } end
local gid, done, hung, awaited, resumed_prompt
local spec = { task = "ship it with help", persist = true, max_turns = 2, session = { id = sid } }
local n = 0
spec.runner = function(prompt, sink)
  n = n + 1
  gid = GS.active()
  if n == 1 then
    done = spawn{ task = "look at the parser", name = "looker" }
    ck(tostring(tools.run("await", { ids = { done.spawned }, timeout_s = 120 })):find("claude stub done", 1, true),
      "the goal's turn reads the worker's answer")
  elseif n == 2 then
    hung = spawn{ task = "HANG on this", name = "hanger" }
    wait_for(function() return read(slog .. ".pids"):find("%d+ %d+") end, "the stub to hang")
    local st, b = http("GET", "/goals/" .. gid)
    local w
    for _, x in ipairs(b.goal.workers) do if x.id == hung.thread then w = x end end
    ck(w and w.live and w.outcome == "running", "the running worker is shown live on the goal")
    for _, delivery in ipairs({ "steer", "queue" }) do
      st, b = http("POST", "/threads/" .. hung.thread .. "/prompt", { text = "try the lexer", delivery = delivery })
      eq(st, 409, delivery .. ": a headless child takes no message")
      eq(b.code, "child_thread", delivery .. ": and the refusal says why")
    end
    st, b = http("POST", "/threads/" .. hung.thread .. "/cancel", {})
    eq(st, 202, "the running worker can be interrupted")
    awaited = tostring(tools.run("await", { ids = { hung.spawned }, timeout_s = 120 }))
  else
    resumed_prompt = prompt
    sink("all good " .. G.SENTINEL)
  end
end

local okr, err = xpcall(function()
  bog.sched.drive(function()
    local r = G.run(spec)
    ck(not r.met, "the goal ran out of turns without finishing")
  end)
  ck(done and done.thread, "the first spawn made a worker thread")
  ck(hung and hung.thread, "so did the second")

  local st, b = http("GET", "/goals/" .. gid)
  eq(st, 200, "GET /goals/:id")
  local by = {}
  for _, w in ipairs(b.goal.workers) do by[w.id] = w end
  eq(#b.goal.workers, 2, "both children are the goal's workers")
  local w = by[done.thread] or {}
  eq(w.backend, "claude", "the worker names its backend")
  eq(w.task, "look at the parser", "and carries its prompt")
  eq(w.outcome, "ok", "and its result")
  eq(w.usage and w.usage.output, 12, "and what it used")
  eq(w.cost_usd, 0.0012, "and what it cost")
  local p = seen(done.thread, "prompt")
  ck(p and p.text:find("look at the parser", 1, true), "the prompt is announced on the worker's thread")
  ck(seen(done.thread, "done"), "and so is the end of its run")
  local text = ""
  for _, m in ipairs((bog.store.thread_load(tonumber(w.sid)) or {}).messages or {}) do text = text .. json.encode(m) end
  ck(text:find("look at the parser", 1, true) and text:find("claude stub done", 1, true),
    "the worker's session holds the prompt and the answer")

  local h = by[hung.thread] or {}
  eq(h.outcome, "cancelled", "the interrupt is shown on the goal")
  eq(h.live, false, "and the worker is not live")
  ck(awaited:find("cancelled", 1, true), "the turn that awaited it was told: " .. awaited:sub(1, 200))
  for pid in read(slog .. ".pids"):gmatch("%d+") do
    bog.sched.drive(function() wait_for(function() return not alive(tonumber(pid)) end, "pid " .. pid .. " to go") end)
  end
  st, b = http("GET", "/goals/locate/" .. hung.thread)
  eq(st, 200, "GET /goals/locate/:worker")
  eq(b.goal_id, gid, "leads back to the goal")

  eq(GS.status_of(gid), "unmet", "the goal stopped, unfinished")
  local again = assert(GS.resume(gid, { max_turns = 4 }))
  again.runner, again.session = spec.runner, spec.session
  local r = bog.sched.drive(function() return G.run(again) end)
  ck(r.met, "the goal resumed after the interrupt and finished")
  ck(resumed_prompt and resumed_prompt:find("ship it with help", 1, true), "on the same task")
  eq(GS.status_of(gid), "met", "and says so")
end, debug.traceback)
if not okr then ck(false, tostring(err)) end
sys.rmtree(root)

if fails > 0 then io.write("FAIL goal_foreign_worker: ", fails, " of ", count, " check(s)\n"); os.exit(1) end
print("goal_foreign_worker: " .. count .. " checks passed")
