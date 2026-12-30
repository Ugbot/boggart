-- sessionlog_turns.lua -- a turn on a worker thread adds its own messages to
-- the session log, and nothing else (BSWARM-118).
--
-- The worker sends the whole transcript back when the turn ends. Taken as it
-- came, every message was a new table, which the log reads as a rewritten
-- transcript: it wrote a reset and the whole conversation again after each
-- turn, so a session cost the square of its length.
--
-- Then the log is held to what it is for: a process killed at any checkpoint of
-- a turn leaves a log that replays, that agrees with the stored transcript, and
-- a resume that has everything said before the kill.
-- Run: boggart --eval tests/sessionlog_turns.lua
local uv, json = require("uv"), require("json")
local passed, failed = 0, 0
local function ok(c, n) if c then passed = passed + 1 else failed = failed + 1; io.write("  FAIL: ", n, "\n") end end
local function q(s) return "'" .. tostring(s):gsub("'", "'\\''") .. "'" end

-- One session whose turns run on a worker: `call:N` in the prompt makes N calls
-- of a tool first. Shared with the processes that are killed.
local SETUP = [==[
if not bog.db then bog.store.open() end
swarm.attach(bog.db)
bog.sched = require("sched")
auth.set("api_key", "test-key")
bog.log_tool = function() end
bog.api.actor_turns = true
local st = require("perm").state()
st.mode, st.headless = "auto", "allow"
bog.tools.register("probe", { description = "fixture", effect = "read", input_schema = { type = "object" },
  run = function(i) return "result " .. tostring(i.n) .. " " .. ("x"):rep(400) end })
bog.api.actor_setup = [=[
return { stream = function(body, sink)
  local turn, want, had = nil, 0, 0
  for _, m in ipairs(body.messages) do
    for _, b in ipairs(type(m.content) == "table" and m.content or { { type = "text", text = m.content } }) do
      if b.type == "text" and m.role == "user" and b.text:find("^turn ") then
        turn, want, had = b.text:match("^turn (%d+)"), tonumber(b.text:match("call:(%d+)")) or 0, 0
      elseif b.type == "tool_result" then had = had + 1 end
    end
  end
  local usage = { input_tokens = 5, output_tokens = 2 }
  if had < want then
    return { role = "assistant", usage = usage, content = { { type = "text", text = "calling" },
      { type = "tool_use", id = "t" .. turn .. "c" .. had, name = "probe", input = { n = had, nested = { a = {}, b = 1.5 } } } } },
      "tool_use"
  end
  local text = "answer " .. turn .. " " .. ("y"):rep(300)
  if sink then sink(text) end
  return { role = "assistant", usage = usage, content = { { type = "text", text = text } } }, "end_turn"
end }
]=]
local function one_turn(S, text)
  local okr, err
  bog.sched.add("front:test", coroutine.create(function()
    okr, err = pcall(bog.api.run_on, S, text, nil, { system = function() return "s" end,
      tools = function() return {} end, checkpoint = function() bog.save_session() end })
  end))
  bog.sched.run()
  assert(okr, tostring(err))
  bog.save_session()
end
]==]
local one_turn = assert(load(SETUP .. "return one_turn"))()

-- ---- what a turn writes ---------------------------------------------------------
bog.new_session(); local S = bog.session
local function size()
  local r = bog.db:query("SELECT COUNT(*) AS n, COALESCE(SUM(LENGTH(payload)),0) AS bytes, "
    .. "COALESCE(SUM(kind='entry_reset'),0) AS resets FROM records WHERE run_id=? "
    .. "AND kind IN ('entry','entry_reset')", { S.id or -1 })[1]
  return r
end
local TURNS = 40
local first, last, worst, total = nil, nil, 0, 0
for t = 1, TURNS do
  local held, before = #(S.messages or {}), size()
  one_turn(S, "turn " .. t .. " call:" .. (t % 3))
  local after, new = size(), #S.messages - held
  last = { rows = after.n - before.n, bytes = after.bytes - before.bytes, new = new }
  first = first or last
  worst, total = math.max(worst, last.rows - new), total + last.bytes
end
io.write(string.format("  %d turns, %d messages: turn 1 wrote %d rows, %d bytes; turn %d wrote %d rows, %d bytes; "
  .. "%d bytes in all\n", TURNS, #S.messages, first.rows, first.bytes, TURNS, last.rows, last.bytes, total))
ok(worst == 0, "no turn wrote more rows than it had new messages (worst: " .. worst .. " more)")
ok(last.rows == last.new, "the last turn wrote its own " .. last.new .. " messages (" .. last.rows .. " rows)")
ok(size().resets == 0, "the log was never started again (" .. size().resets .. ")")
local msgs, why = bog.sessionlog.replay(S.id)
ok(msgs and json.encode(msgs) == json.encode(S.messages), "and it replays to the transcript (" .. tostring(why) .. ")")

-- a transcript that really was rewritten is still stored again, once
local short = {}
for i = #S.messages - 3, #S.messages do short[#short + 1] = S.messages[i] end
S.messages = short
while S.messages[1].role ~= "user" or type(S.messages[1].content) == "table" and S.messages[1].content[1].type == "tool_result" do
  table.remove(S.messages, 1)
end
one_turn(S, "turn 99 call:1")
ok(size().resets == 1, "a cut transcript starts the log again once (" .. size().resets .. ")")
msgs = bog.sessionlog.replay(S.id)
ok(msgs and json.encode(msgs) == json.encode(S.messages), "and it replays to the shorter one")

-- ---- a kill at every checkpoint --------------------------------------------------
if package.config:sub(1, 1) ~= "/" then
  io.write("  the kill part needs a POSIX shell\n")
else
  local tmp = os.tmpname(); os.remove(tmp); tmp = tmp .. "_slt"
  assert(sys.mkdir_p(tmp))
  local function write(p, s) local f = assert(io.open(p, "w")); f:write(s); f:close() end
  -- two whole turns, then one killed: at its save number K, before or after it
  write(tmp .. "/turns.lua", SETUP .. [==[
local json = require("json")
bog.new_session(); local S = bog.session
one_turn(S, "turn 1 call:1"); one_turn(S, "turn 2 call:0")
local k, when, n, save = tonumber(os.getenv("KILL_AT")), os.getenv("KILL_WHEN"), 0, bog.save_session
local function die() require("uv").kill(sys.pid(), "sigkill") end
bog.save_session = function()
  n = n + 1
  if n == k and when == "before" then die() end
  save()
  -- what a resume has to have: written once the save is over
  local f = assert(io.open(os.getenv("SAVED"), "w")); f:write(json.encode(S.messages)); f:close()
  if n == k then die() end
end
one_turn(S, "turn 3 call:1")
os.exit(0, true)
]==])
  write(tmp .. "/look.lua", [==[
if not bog.db then bog.store.open() end
local id = bog.db:query("SELECT MAX(id) AS id FROM sessions")[1].id
local blob = (bog.store.sess_load(id) or {}).messages or {}
local log, why = bog.sessionlog.replay(id)
local start = bog.sessionlog.for_resume(id, blob)
print("LOOK " .. require("json").encode({ blob = blob, log = log or false, why = why or false, start = start }))
os.exit(0, true)
]==])
  local function run(home, script, env)
    local p = assert(io.popen("HOME=" .. q(home) .. " BOGGART_HOME=" .. q(home .. "/b") .. " SAVED=" .. q(home .. "/saved")
      .. " " .. (env or "") .. " " .. q(uv.exepath()) .. " --eval " .. q(tmp .. "/" .. script) .. " 2>&1; echo EXIT $?"))
    local out = p:read("a"); p:close()
    return out, tonumber(out:match("EXIT (%d+)%s*$"))
  end
  local function prefix(a, b)
    for i = 1, #a do if json.encode(a[i]) ~= json.encode(b[i]) then return false end end
    return #a <= #b
  end
  local kills, finished, k = 0, false, 0
  while not finished and k < 40 do
    k = k + 1
    for _, when in ipairs({ "before", "after" }) do
      local home = tmp .. "/" .. k .. when
      assert(sys.mkdir_p(home))
      local out, code = run(home, "turns.lua", "KILL_AT=" .. k .. " KILL_WHEN=" .. when)
      if code == 0 then finished = true
      else
        local at = "killed " .. when .. " save " .. k .. ": "
        kills = kills + 1
        ok(code == 137, at .. "it was the kill that ended it (" .. tostring(code) .. " " .. out:sub(1, 300) .. ")")
        local seen = run(home, "look.lua")
        local okd, look = pcall(json.decode, seen:match("LOOK (%b{})") or "")
        ok(okd and type(look) == "table", at .. "the store opens (" .. seen:sub(1, 300) .. ")")
        if okd and type(look) == "table" then
          local f = io.open(home .. "/saved")
          local saved = f and json.decode(f:read("a")) or {}
          if f then f:close() end
          ok(type(look.log) == "table", at .. "the log replays (" .. tostring(look.why) .. ")")
          ok(type(look.log) == "table" and prefix(look.log, look.blob), at .. "and agrees with the stored transcript")
          ok(type(look.log) == "table" and #look.log >= 6, at .. "and has the turns before ("
            .. (type(look.log) == "table" and #look.log or 0) .. ")")
          ok(#look.start >= #saved and prefix(saved, look.start), at .. "a resume has all that was saved ("
            .. #look.start .. " of " .. #saved .. ")")
        end
      end
    end
  end
  ok(finished and kills >= 6, "the turn was killed at each of its checkpoints (" .. kills .. ")")
  sys.rmtree(tmp)
end

io.write(string.format("sessionlog_turns: %d passed, %d failed\n", passed, failed))
if failed > 0 then os.exit(1) end
