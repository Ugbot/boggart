-- serve_actor_turns.lua -- a serve job's turn off the main thread
-- (actors-and-bus Phase 4; BSWARM-83).
--
-- With api.agent_free_main on, the serve loop (serveloop.run_turn) runs a
-- job's model loop on a worker actor through workers.session_turn, main-gated:
--   * the turn completes and is not refused, and no agent turn starts on main;
--   * each tool call comes back and runs on main through the gated run_tool
--     perm.turn_opts built (a deny policy there refuses on the actor's behalf);
--   * turn:start / turn:end / turn:text reach main's listeners under the
--     serve session's id, and serve:done carries the streamed text;
--   * the transcript comes back into the serve session;
--   * cancelling the job kills the actor running its turn.
-- Before this, the serve loop called api.run_on on main, which
-- agent_free_main refuses.
-- Run: boggart --eval tests/serve_actor_turns.lua
local passed, failed = 0, 0
local function ok(c, n) if c then passed = passed + 1 else failed = failed + 1; io.write("  FAIL: ", n, "\n") end end

if not bog.db then bog.store.open() end
swarm.attach(bog.db)
bog.sched = require("sched")
auth.set("api_key", "test-key")
local perm = require("perm")
local workers = require("workers")
local serveloop = require("serveloop")
local control = require("control")
perm.state().mode = "auto"
perm.state().headless = "allow"
bog.log_tool = function() end
bog.new_session()

local TOOLS = [=[
bog.tools.register("probe", { description = "fixture", effect = "read",
  input_schema = { type = "object", properties = { tag = { type = "string" } } },
  run = function(input)
    local w = rawget(_G, "worker")
    local where = (type(w) == "table" and w.stopped ~= nil) and "actor" or "main"
    return "PROBE-RAN " .. tostring(input and input.tag) .. " " .. where
  end })
]=]
assert(load(TOOLS))()

-- The model, on its actor: "call:<tool>:<json>" in the last user prompt is
-- run in turn; "sleep" holds the reply (for the cancel); then it reports.
serveloop.actor_setup = TOOLS .. [=[
local json = require("json")
local round = 0
return {
  stream = function(body, sink)
    round = round + 1
    local prompt
    for i = #body.messages, 1, -1 do
      local m = body.messages[i]
      if m.role == "user" then
        local c = m.content
        if type(c) == "table" then c = c[1] and c[1].type == "text" and c[1].text or nil end
        if type(c) == "string" then prompt = c; break end
      end
    end
    prompt = tostring(prompt)
    if prompt:find("sleep", 1, true) then
      local t0 = os.time()
      local n = 0
      while os.time() - t0 < 30 do n = n + 1 end
    end
    local calls = {}
    for name, input in prompt:gmatch("call:([%w_]+):(%b{})") do
      calls[#calls + 1] = { name = name, input = json.decode(input) }
    end
    local c = calls[round]
    if c then
      return { role = "assistant", content = { { type = "tool_use", id = "c" .. round,
        name = c.name, input = c.input } } }, "tool_use"
    end
    local w = rawget(_G, "worker")
    local where = (type(w) == "table" and w.stopped ~= nil) and "on-actor" or "on-main"
    local seen = {}
    for _, m in ipairs(body.messages) do
      for _, b in ipairs(type(m.content) == "table" and m.content or {}) do
        if b.type == "tool_result" then
          seen[#seen + 1] = "[" .. (type(b.content) == "string" and b.content or json.encode(b.content)) .. "]"
        end
      end
    end
    local text = string.format("model %s seen=%s", where, table.concat(seen, ""))
    if sink then sink(text) end
    return { role = "assistant", content = { { type = "text", text = text } },
      usage = { input_tokens = 1, output_tokens = 1 } }, "end_turn"
  end,
}
]=]

bog.api.agent_free_main = true
local main0 = bog.api.main_turns

local seen = {}
local hs = {}
for _, name in ipairs({ "turn:start", "turn:end", "turn:text", "serve:done" }) do
  hs[#hs + 1] = bog.events.on(name, function(_, d) seen[#seen + 1] = { name = name, d = d } end)
end
local function done_for(id)
  for _, e in ipairs(seen) do if e.name == "serve:done" and e.d.id == id then return e.d end end
end

local loop = serveloop.start({ control = control, actor = "serve:test" })
local function run_job(id, text, timeout)
  bog.events.emit("serve:prompt", { id = id, text = text, source = "test" })
  workers.wait_until(function() return done_for(id) ~= nil end, timeout or 20, true)
  return done_for(id)
end

-- ---- a turn with a tool call -------------------------------------------------
local d = run_job("j1", 'call:probe:{"tag":"one"}')
ok(d ~= nil, "the job finished")
d = d or {}
ok(d.ok == true, "and succeeded (" .. tostring(d.result) .. ")")
ok(tostring(d.text):find("model on-actor", 1, true), "its model loop ran on a worker actor (" .. tostring(d.text) .. ")")
ok(tostring(d.text):find("[PROBE-RAN one main]", 1, true), "its tool was admitted and run on main")
ok(bog.api.main_turns == main0, "no agent turn started on the main thread")
local S = bog.active_session()
local sid = d.session_id
local starts, ends, texts = 0, 0, 0
for _, e in ipairs(seen) do
  if e.d and e.d.session == sid and sid ~= nil then
    if e.name == "turn:start" then starts = starts + 1 end
    if e.name == "turn:end" then ends = ends + 1 end
    if e.name == "turn:text" then texts = texts + 1 end
  end
end
ok(starts == 1 and ends == 1, "turn:start and turn:end reached main under the session (" .. starts .. "/" .. ends .. ")")
ok(texts >= 1, "turn:text reached main's listeners")
ok(S and S.messages and #S.messages >= 4, "the transcript came back into the serve session ("
  .. tostring(S and S.messages and #S.messages) .. ")")

-- ---- main's gate decides: a deny policy refuses ------------------------------
perm.state().tool_policy = { probe = "deny" }
d = run_job("j2", 'call:probe:{"tag":"two"}') or {}
ok(d.ok == true, "the denied job still finished (" .. tostring(d.result) .. ")")
ok(not tostring(d.text):find("PROBE-RAN two", 1, true), "the denied tool did not run")
ok(tostring(d.text):find("permission_error", 1, true), "it was refused by main's gate (" .. tostring(d.text) .. ")")
perm.state().tool_policy = {}

-- ---- cancel kills the actor ------------------------------------------------------
bog.events.emit("serve:prompt", { id = "j3", text = "sleep", source = "test" })
local live = false
workers.wait_until(function()
  for _, c in pairs(workers.coordinators) do if not c.closed then live = true end end
  return live
end, 10, true)
ok(live, "the sleeping turn's actor is live")
control.cancelled["j3"] = true
local d3
workers.wait_until(function() d3 = done_for("j3"); return d3 ~= nil end, 10, true)
ok(d3 and d3.cancelled == true, "the job was cancelled")
local left = 0
for _, c in pairs(workers.coordinators) do if not c.closed then left = left + 1 end end
ok(left == 0, "and its actor was killed with it (" .. left .. " live)")

loop:stop()
workers.wait_until(function() return loop:done() end, 5, true)
for _, h in ipairs(hs) do bog.events.off(h) end
bog.api.agent_free_main = false
serveloop.actor_setup = nil
io.write(string.format("serve_actor_turns: %d passed, %d failed\n", passed, failed))
if failed > 0 then os.exit(1) end
