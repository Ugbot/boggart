-- coordinator_grandchildren.lua -- a child on a worker actor spawns and awaits
-- children of its own, and pause/resume of a child reaches its actor
-- (actors-and-bus Phase 4; BSWARM-83).
--
-- coordinator_children put a spawned child's turn on an actor but left the
-- swarm tools off it, so a child on an actor could not fan out, and pausing
-- the child only stopped its parked scheduler actor on main while the turn
-- ran on. Here, with api.agent_free_main on: a child's spawn and await run
-- back on main inside the child's own scheduler actor, so the grandchild is
-- parented under the child and its result reaches the child's mailbox; and
-- supervisor.pause of a child parks the thread running its turn.
-- Run: boggart --eval tests/coordinator_grandchildren.lua
local uv = require("uv")

local passed, failed = 0, 0
local function ok(c, n) if c then passed = passed + 1 else failed = failed + 1; io.write("  FAIL: ", n, "\n") end end

if not bog.db then bog.store.open() end
swarm.attach(bog.db)
bog.sched = require("sched")
bog.skills = require("skills")
bog.agents = require("agents")
bog.thread = require("thread")
bog.tools_swarm = require("tools_swarm")
bog.tools_swarm.register()
auth.set("api_key", "test-key")
bog.thread.max_agents = 4
local supervisor = require("supervisor")

-- Every agent's model, on its actor, keyed by its task:
--   "grand"  spawn a leaf, await it, report what came back
--   "slow"   hold the CPU for ~1.2 s of wall time, then answer
--   anything else  answer with where it ran
local MODEL = [=[
local json = require("json")
local uv = require("uv")
local round = 0
local function last_result(body)
  local m = body.messages[#body.messages]
  for _, b in ipairs(type(m.content) == "table" and m.content or {}) do
    if b.type == "tool_result" then
      return type(b.content) == "string" and b.content or json.encode(b.content)
    end
  end
  return ""
end
local function call(id, name, input)
  return { role = "assistant", content = { { type = "tool_use", id = id, name = name, input = input } } }, "tool_use"
end
local function say(text, sink)
  if sink then sink(text) end
  return { role = "assistant", content = { { type = "text", text = text } },
    usage = { input_tokens = 1, output_tokens = 1 } }, "end_turn"
end
return {
  stream = function(body, sink)
    round = round + 1
    local w = rawget(_G, "worker")
    local where = (type(w) == "table" and w.stopped ~= nil) and "on-actor" or "on-main"
    local first = body.messages[1] and body.messages[1].content
    if type(first) == "table" then first = first[1] and first[1].text end
    first = tostring(first)
    if first:find("grand", 1, true) then
      if round == 1 then return call("g1", "spawn", { task = "leaf" }) end
      if round == 2 then
        local okd, r = pcall(json.decode, last_result(body))
        local id = okd and type(r) == "table" and r.spawned
        if not id then return say("SPAWN-FAILED " .. last_result(body), sink) end
        return call("g2", "await", { ids = { id }, timeout_s = 30 })
      end
      return say("PARENT " .. where .. " AWAITED " .. last_result(body), sink)
    end
    if first:find("slow", 1, true) then
      local t0 = uv.hrtime()
      while uv.hrtime() - t0 < 1.2e9 do end
    end
    return say("leaf " .. where, sink)
  end,
}
]=]

bog.api.agent_free_main = true
bog.thread.child_actors = true
bog.thread.child_actor_setup = MODEL

local function new_child(task)
  local rec = bog.thread.new_agent({ task = task }, nil)
  local box = {}
  bog.sched.add(rec.id, coroutine.create(function() box.result = bog.thread._run(rec, task) end))
  return rec, box
end

-- ---- a child on an actor spawns and awaits a grandchild -------------------------
local main0 = bog.api.main_turns
local rec = new_child("grand")
bog.sched.run()
local said = rec.answer_text or ""
ok(said:find("PARENT on-actor AWAITED", 1, true), "the child ran on an actor and awaited its own child (" .. said .. ")")
ok(said:find("leaf on-actor", 1, true), "the grandchild's turn ran on an actor too")
ok(said:find("1 of 1 agents succeeded", 1, true), "and the grandchild succeeded")
ok(bog.api.main_turns == main0, "no agent turn started on the main thread (" .. (bog.api.main_turns - main0) .. ")")
local grand
for _, r in ipairs(bog.store.thread_list(true) or {}) do
  if r.parent_id == rec.id then grand = r end
end
ok(grand ~= nil, "the grandchild's thread row is parented under the child")
ok(grand and grand.status == "done", "the grandchild's row is done (" .. tostring(grand and grand.status) .. ")")
ok(bog.sched.count() == 0, "no scheduler actor is left behind (" .. bog.sched.count() .. ")")
ok(next(require("workers").coordinators) == nil, "no actor coordinator is left registered")

-- ---- pause and resume of a child reach the thread running its turn --------------
local slow = new_child("slow")
local seen = {}
local probe = uv.new_timer()
local phase, t_start = "wait", uv.hrtime()
probe:start(20, 20, function()
  local c = bog.thread.actor_turns[slow.id]
  local el = (uv.hrtime() - t_start) / 1e6
  if phase == "wait" and c and el > 200 then
    supervisor.pause(slow.id)
    phase, t_start = "pausing", uv.hrtime()
  elseif phase == "pausing" then
    local st = c and c:status()
    if st == "paused" then
      seen.paused = true
      seen.inspect = supervisor.inspect(slow.id)
      phase, t_start = "held", uv.hrtime()
    elseif el > 3000 then
      seen.paused_status = st
      supervisor.resume(slow.id)
      phase = "done"
    end
  elseif phase == "held" and el > 300 then
    -- still parked a beat later: the pause held at the safepoint
    seen.held = c and c:status() == "paused"
    supervisor.resume(slow.id)
    phase = "done"
  elseif phase == "done" then
    probe:stop()
  end
end)
bog.sched.run()
probe:stop(); probe:close()
ok(seen.paused, "supervisor.pause of a child parked its actor (status " .. tostring(seen.paused_status) .. ")")
ok(seen.held, "the actor stayed parked while the child was paused")
ok(seen.inspect and seen.inspect.paused == true, "supervisor.inspect reports the child paused")
ok((slow.answer_text or ""):find("leaf on-actor", 1, true),
  "after resume the child's turn finished (" .. tostring(slow.answer_text) .. ")")
ok(bog.thread.actor_turns[slow.id] == nil, "the child's actor handle was let go")

-- ---- and one that waits for the main thread --------------------------------------
-- A turn asks the main thread for its tool list before each request, and for
-- each tool that runs there. A pause that lands in such a wait has to hold too.
local workers, served = require("workers"), 0
local c = workers.coordinator("leaf", { inline = true, setup = MODEL, thread_row = false,
  offer_fn = function() served = served + 1; return nil end })
local function until_(cond)
  local t0 = uv.hrtime()
  while not cond() and uv.hrtime() - t0 < 30e9 do uv.run("nowait"); uv.sleep(5) end
  return cond()
end
ok(until_(function() return c.calls[1] ~= nil end), "the turn asked the main thread and waits")
c:pause()
ok(until_(function() return c:status() == "paused" end), "a pause holds it there (status " .. tostring(c:status()) .. ")")
c:resume()
ok(until_(function() c:serve_pending(); return c.finished end), "resumed and answered, the turn goes on")
ok(served > 0 and (c.text or ""):find("leaf on-actor", 1, true), "to its end (" .. tostring(c.text) .. ")")
c:close()

bog.thread.child_actors = false
bog.thread.child_actor_setup = nil
bog.api.agent_free_main = false

io.write(string.format("coordinator_grandchildren: %d passed, %d failed\n", passed, failed))
if failed > 0 then os.exit(1) end
