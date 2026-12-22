-- supervisor_steer.lua -- supervisor.steer / supervisor.inspect against a real
-- running agent (BSWARM-69). The model is a scripted transport (opts.stream);
-- the scheduler, the session and api.run_on are the real ones.
--
-- Round 1 the agent calls a tool. While that tool runs -- the agent mid-turn --
-- the test inspects it (status, queue depth, current step) and steers it. Round
-- 2's request must carry the steering text: that is "reaches the next turn".
-- Run: boggart --eval tests/supervisor_steer.lua
local json = require("json")

local passed, failed = 0, 0
local function ok(cond, name)
  if cond then passed = passed + 1 else failed = failed + 1; io.write("FAIL: ", name, "\n") end
end
local function eq(a, b, name)
  if a == b then passed = passed + 1
  else failed = failed + 1; io.write("FAIL: ", name, "\n  got:  ", tostring(a), "\n  want: ", tostring(b), "\n") end
end

bog.userdir = os.tmpname() .. "_boggart_supsteer_test"
sys.mkdir_p(bog.userdir)
if bog.db then bog.db:close() end
bog.db = nil
bog.store.open()
swarm.attach(bog.db)

bog.sched = require("sched")
bog.skills = require("skills")
bog.agents = require("agents")
bog.thread = require("thread")
auth.set("api_key", "test-key")
local sup = require("supervisor")

local function text_of(msg)
  if type(msg.content) == "string" then return msg.content end
  local t = {}
  for _, b in ipairs(msg.content or {}) do
    if b.type == "text" then t[#t + 1] = b.text end
    if b.type == "tool_result" then t[#t + 1] = tostring(b.content) end
  end
  return table.concat(t, "\n")
end

local rec = bog.thread.new_agent{ title = "steer target" }
rec.skills, rec.allow, rec.instructions = {}, nil, nil
rec.opts = bog.thread.agent_opts(rec)

local mid, steered, steer_err, ctl_steer
local requests = {}
local obs = bus.subscribe("ctl:steer", function(_, p) ctl_steer = json.decode(p) end)

bog.tools.register("probe", {
  description = "test probe", input_schema = { type = "object", properties = {} }, effect = "pure",
  run = function()
    mid = sup.inspect(rec.id)
    steered, steer_err = sup.steer(rec.id, "STEER: also check the lexer")
    return "probe ok"
  end,
})

rec.opts.stream = function(body, sink)
  -- snapshot now: the message tables are the session's own and change later
  local seen = {}
  for _, m in ipairs(body.messages) do seen[#seen + 1] = text_of(m) end
  requests[#requests + 1] = table.concat(seen, "\n")
  local msg, stop
  if #requests == 1 then
    msg, stop = { role = "assistant", content = {
      { type = "text", text = "probing" },
      { type = "tool_use", id = "tu1", name = "probe", input = {} } } }, "tool_use"
  else
    msg, stop = { role = "assistant", content = { { type = "text", text = "done" } } }, "end_turn"
  end
  msg.usage = { input_tokens = 10, output_tokens = 5 }
  return msg, stop
end

bog.sched.add(rec.id, coroutine.create(function()
  bog.api.run_on(rec.session, "go", nil, rec.opts)
end))
bog.sched.run()

-- ---- steer -----------------------------------------------------------------
eq(steered, true, "steer on a running agent succeeds (" .. tostring(steer_err) .. ")")
eq(#requests, 2, "the agent made a second request after the tool")
ok(requests[2] and requests[2]:find("STEER: also check the lexer", 1, true),
   "the steering text rides the agent's next model request")
ok(not requests[1]:find("STEER:", 1, true), "and was not in the request before it")
ok(ctl_steer and ctl_steer.id == rec.id and ctl_steer.ok == true, "steer is observable as ctl:steer")
ok(ctl_steer and ctl_steer.text == nil, "the ctl stream does not carry the steering text")

-- ---- inspect (taken mid-turn, inside the tool) -----------------------------
ok(type(mid) == "table", "inspect returns a table for a running agent")
if mid then
  eq(mid.id, rec.id, "inspect: id")
  eq(mid.status, "runnable", "inspect: status of the running actor")
  eq(mid.paused, false, "inspect: not paused")
  eq(mid.queue.total, 0, "inspect: nothing queued before the steer")
  eq(mid.step.turn, 1, "inspect: on its first model turn")
  eq(mid.step.tool, "probe", "inspect: current step is the probe tool")
end

-- after the steer but before the next turn: the queue shows it
do
  local r2 = bog.thread.new_agent{ title = "idle" }
  ok(sup.steer(r2.id, "queued guidance"), "steer an idle agent")
  local s = sup.inspect(r2.id)
  eq(s and s.status, "idle", "an agent with no actor is idle")
  eq(s and s.queue.steer, 1, "the steer is counted in the queue depth")
  swarm.send(0, r2.id, "mail")
  s = sup.inspect(r2.id)
  eq(s and s.queue.mailbox, 1, "mailbox messages count too")
  eq(s and s.queue.total, 2, "total queue depth")
end

-- ---- unknown ids -------------------------------------------------------------
local r, why = sup.inspect(987654)
ok(r == nil and tostring(why):find("no agent 987654", 1, true), "inspect of an unknown id is a clear error: " .. tostring(why))
local s2, why2 = sup.steer(987654, "x")
ok(s2 == nil and tostring(why2):find("987654", 1, true), "steer of an unknown id is an error: " .. tostring(why2))
local s3, why3 = sup.steer(rec.id, "")
ok(s3 == nil and why3, "steer without text is refused")

bus.unsubscribe(obs)
io.write(failed == 0 and ("supervisor_steer: all " .. passed .. " passed\n")
                      or ("supervisor_steer: " .. failed .. " FAILED, " .. passed .. " passed\n"))
os.exit(failed == 0 and 0 or 1)
