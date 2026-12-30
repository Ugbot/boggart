-- actor_front_turns.lua -- a front end's turn off the main thread
-- (actors-and-bus Phase 4; BSWARM-83).
--
-- The REPL, the cTUI, the studio, turnevents, loop and the cost ledger all
-- call api.run_on on the main thread from a scheduler actor. run_on now
-- crosses such a turn to a worker actor (workers.session_turn), main-gated:
--   * the model loop runs on the actor; no agent turn runs on main;
--   * each tool call runs on main through the caller's run_tool;
--   * the caller's hooks (on_text, on_tool with its input, on_think) run in
--     the caller's own coroutine, so sched.current() names its actor (the
--     studio attributes output that way), in the order the model produced
--     them, each tool's marker before the call it marks;
--   * the system prompt and tool list are built on main for every request, so
--     a tool offered only after a call (load_tools) reaches the next request;
--   * what run_on keeps on the session (messages, usage) comes back;
--   * a turn with an in-process transport (opts.stream) still runs on main;
--   * an actor that dies before it reports ends the turn with an error instead
--     of leaving its caller waiting forever.
-- Before this, every one of these turns ran on main.
-- Run: boggart --eval tests/actor_front_turns.lua
local passed, failed = 0, 0
local function ok(c, n) if c then passed = passed + 1 else failed = failed + 1; io.write("  FAIL: ", n, "\n") end end

if not bog.db then bog.store.open() end
swarm.attach(bog.db)
bog.sched = require("sched")
auth.set("api_key", "test-key")
local perm = require("perm")
perm.state().mode = "auto"
perm.state().headless = "allow"
bog.log_tool = function() end
local json = require("json")

ok(os.getenv("BOGGART_ACTOR_TURNS") ~= nil or bog.api.actor_turns == true,
  "main turns cross to actors by default")
-- the rest is about a crossing turn even where the environment opts out
bog.api.actor_turns = true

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

-- The model on its actor. Round 1: think, then call probe. Round 2: report
-- where it ran, what it saw and the tool names each request offered.
bog.api.actor_setup = TOOLS .. [=[
local json = require("json")
local round, offered = 0, {}
return {
  stream = function(body, sink, think)
    round = round + 1
    local names = {}
    for _, t in ipairs(body.tools or {}) do names[#names + 1] = t.name end
    table.sort(names)
    offered[#offered + 1] = table.concat(names, ",")
    if round == 1 then
      if think then think("pondering the probe") end
      bog.log("asking again")
      return { role = "assistant", content = { { type = "tool_use", id = "c1",
        name = "probe", input = { tag = "one" } } }, usage = { input_tokens = 5, output_tokens = 2 } }, "tool_use"
    end
    local w = rawget(_G, "worker")
    local where = (type(w) == "table" and w.stopped ~= nil) and "on-actor" or "on-main"
    local seen = {}
    for _, m in ipairs(body.messages) do
      for _, b in ipairs(type(m.content) == "table" and m.content or {}) do
        if b.type == "tool_result" then seen[#seen + 1] = "[" .. tostring(b.content) .. "]" end
      end
    end
    local text = string.format("model %s seen=%s offers=%s", where, table.concat(seen),
      table.concat(offered, "|"))
    if sink then sink(text) end
    return { role = "assistant", content = { { type = "text", text = text } },
      usage = { input_tokens = 7, output_tokens = 3 } }, "end_turn"
  end,
}
]=]

-- ---- a front end's turn: hooks, tools, offers, session ------------------------
bog.new_session(); local S = bog.session
local main0 = bog.api.main_turns
local log, owner_seen = {}, {}
local OWNER = "front:test"
local granted = false
local result, terr
local function note(kind, v)
  log[#log + 1] = kind .. ":" .. tostring(v)
  owner_seen[#owner_seen + 1] = bog.sched.current()
end
local main_log = bog.log
bog.log = function(msg, from) note("log", tostring(msg) .. "/" .. tostring(from)) end
bog.sched.add(OWNER, coroutine.create(function()
  local okr, msg, stop = pcall(bog.api.run_on, S, "use the probe", function(t) note("text", t) end, {
    system = function() return "you are a test" end,
    -- what this front end offers changes once probe has run (a tool loaded
    -- mid-turn): the second request must carry it
    tools = function()
      local list = { { name = "probe", description = "fixture",
        input_schema = { type = "object", properties = { tag = { type = "string" } } } } }
      if granted then
        list[#list + 1] = { name = "later", description = "loaded mid-turn",
          input_schema = { type = "object", properties = {} } }
      end
      return list
    end,
    run_tool = function(name, input)
      note("run", name)
      local r = bog.tools.run(name, input)
      granted = true
      return r
    end,
    on_tool = function(name, input) note("tool", name .. "/" .. tostring(input and input.tag)) end,
    on_think = function(t) note("think", t) end,
  })
  if okr then result = { msg = msg, stop = stop } else terr = msg end
end))
bog.sched.run({ should_stop = function() return bog.sched.by_id[OWNER] == nil end })
bog.log = main_log

ok(terr == nil, "the turn finished (" .. tostring(terr) .. ")")
local text = ""
for _, l in ipairs(log) do if l:sub(1, 5) == "text:" then text = text .. l:sub(6) end end
ok(text:find("model on-actor", 1, true), "its model loop ran on a worker actor (" .. text .. ")")
ok(text:find("[PROBE-RAN one main]", 1, true), "its tool ran on main through the caller's run_tool")
ok(bog.api.main_turns == main0, "no agent turn ran on the main thread")
ok(text:find("offers=probe|later,probe", 1, true),
  "the tool list is built on main for each request (" .. text .. ")")
local order = table.concat(log, " ")
ok(order:find("think:pondering the probe", 1, true), "on_think got the model's reasoning (" .. order .. ")")
local i_think = order:find("think:", 1, true)
local i_tool = order:find("tool:probe/one", 1, true)
local i_run = order:find("run:probe", 1, true)
local i_text = order:find("text:", 1, true)
ok(i_tool ~= nil, "on_tool got the call's name and input (" .. order .. ")")
ok(i_think and i_tool and i_run and i_text and i_think < i_tool and i_tool < i_run and i_run < i_text,
  "hooks ran in the order of the turn: think, tool marker, the call, then the answer (" .. order .. ")")
local i_log = order:find("log:asking again/" .. OWNER, 1, true)
ok(i_log and i_think < i_log and i_log < i_tool,
  "a notice the model loop logs comes to main's bog.log, in order and with its owner (" .. order .. ")")
local all_owner = #owner_seen > 0
for _, id in ipairs(owner_seen) do if id ~= OWNER then all_owner = false end end
ok(all_owner, "every hook ran in the caller's own coroutine")
ok(result and result.stop == "end_turn", "run_on returns the stop reason (" .. tostring(result and result.stop) .. ")")
ok(result and type(result.msg) == "table" and result.msg.role == "assistant", "and the last assistant message")
local last = S.messages[#S.messages]
ok(#S.messages == 4 and last.role == "assistant", "the transcript came back into the session (" .. #S.messages .. ")")
ok(S.usage and S.usage.input == 12 and S.usage.output == 5,
  "the turn's token usage came back to the session (" .. json.encode(S.usage or {}) .. ")")

-- ---- an in-process transport stays on main --------------------------------------
bog.new_session(); local S2 = bog.session
local main1 = bog.api.main_turns
local where2
bog.sched.add("front:stream", coroutine.create(function()
  pcall(bog.api.run_on, S2, "hello", nil, {
    tools = function() return {} end,
    stream = function(_, sink)
      local w = rawget(_G, "worker")
      where2 = (type(w) == "table" and w.stopped ~= nil) and "actor" or "main"
      if sink then sink("hi") end
      return { role = "assistant", content = { { type = "text", text = "hi" } } }, "end_turn"
    end,
  })
end))
bog.sched.run({ should_stop = function() return bog.sched.by_id["front:stream"] == nil end })
ok(where2 == "main", "a turn with its own transport runs on main (" .. tostring(where2) .. ")")
ok(bog.api.main_turns == main1 + 1, "and is counted as a main turn")

-- ---- a checkpoint that raises stops the turn (BSWARM-106) ----------------------
-- A caller ends a turn by raising from opts.checkpoint (a parked approval).
-- On main that stops run_on before its next request; a crossed turn must
-- stop there too and raise the caller's own error, not run on to an answer.
bog.api.actor_setup = TOOLS .. [=[
local round = 0
return {
  stream = function(body, sink)
    round = round + 1
    if round == 1 then
      return { role = "assistant", content = { { type = "tool_use", id = "p1",
        name = "probe", input = { tag = "park" } } } }, "tool_use"
    end
    if sink then sink("ran on after the park") end
    return { role = "assistant", content = { { type = "text", text = "ran on after the park" } } }, "end_turn"
  end,
}
]=]
bog.new_session(); local SP = bog.session
local PARKED = { parked = true }
local errp, textp, saves = nil, {}, 0
bog.sched.add("front:park", coroutine.create(function()
  local okr, e = pcall(bog.api.run_on, SP, "write it", function(t) textp[#textp + 1] = t end, {
    tools = function() return { { name = "probe", description = "fixture",
      input_schema = { type = "object", properties = { tag = { type = "string" } } } } } end,
    run_tool = function(name, input) return bog.tools.run(name, input) end,
    checkpoint = function()
      saves = saves + 1
      local last = SP.messages[#SP.messages]
      for _, b in ipairs(last and type(last.content) == "table" and last.content or {}) do
        -- as a parked approval does: drop the call's result so the
        -- transcript ends on the unanswered call, then end the turn
        if b.type == "tool_result" then SP.messages[#SP.messages] = nil; error(PARKED) end
      end
    end,
  })
  errp = (not okr) and e or "no error"
end))
local tp = os.time()
bog.sched.run({ should_stop = function()
  return bog.sched.by_id["front:park"] == nil or os.time() - tp > 20
end })
ok(errp == PARKED, "run_on raises the checkpoint's own error (" .. tostring(errp) .. ")")
ok(#textp == 0, "the model was not asked again after the raise (" .. table.concat(textp) .. ")")
local lastp = SP.messages[#SP.messages]
ok(#SP.messages == 2 and lastp.role == "assistant",
  "the session keeps what the checkpoint left: it ends on the unanswered call (" .. #SP.messages .. ")")
ok(saves >= 1, "the checkpoint ran on main")

-- ---- what a checkpoint stores after a compaction --------------------------------
-- A compaction puts a new, shorter list in place of the transcript. The copy
-- the owner stores as the turn goes has to follow it, or a process that dies
-- before the turn ends leaves the old messages with the new last one after them.
bog.api.actor_setup = TOOLS .. [=[
local round = 0
bog.api.maybe_compact = function(sess)
  if round == 1 then
    local n = #sess.messages
    sess.messages = { { role = "user", content = "THE SUMMARY" }, sess.messages[n - 1], sess.messages[n] }
  end
end
return { stream = function(_, sink)
  round = round + 1
  if round < 3 then
    return { role = "assistant", content = { { type = "tool_use", id = "k" .. round,
      name = "probe", input = { tag = "k" .. round } } }, usage = {} }, "tool_use"
  end
  if sink then sink("compacted") end
  return { role = "assistant", content = { { type = "text", text = "compacted" } }, usage = {} }, "end_turn"
end }
]=]
bog.new_session(); local SC = bog.session
for i = 1, 3 do
  SC.messages[#SC.messages + 1] = { role = "user", content = "old question " .. i }
  SC.messages[#SC.messages + 1] = { role = "assistant", content = "old answer " .. i }
end
local stored, errc = {}, nil
bog.sched.add("front:compact", coroutine.create(function()
  local okr, e = pcall(bog.api.run_on, SC, "go on", nil, { tools = function() return {} end,
    run_tool = function(name, input) return bog.tools.run(name, input) end,
    checkpoint = function() stored[#stored + 1] = json.encode(SC.messages) end })
  errc = (not okr) and e or nil
end))
local tc0 = os.time()
bog.sched.run({ should_stop = function()
  return bog.sched.by_id["front:compact"] == nil or os.time() - tc0 > 20
end })
ok(errc == nil, "the compacted turn finished (" .. tostring(errc) .. ")")
local after, mixed = 0, nil
for _, m in ipairs(stored) do
  if m:find('"k2"', 1, true) then
    after = after + 1
    if m:find("old question", 1, true) or not m:find("THE SUMMARY", 1, true) then mixed = mixed or m end
  end
end
ok(after >= 2, "the turn was stored as it went on after the compaction (" .. after .. ")")
ok(mixed == nil, "and what was stored is the compacted transcript (" .. tostring(mixed) .. ")")

-- ---- an actor that dies before it reports ---------------------------------------
bog.api.actor_setup = 'error("setup blew up")'
bog.new_session(); local S3 = bog.session
local err3, done3
local t0 = os.time()
bog.sched.add("front:dies", coroutine.create(function()
  local okr, e = pcall(bog.api.run_on, S3, "hello", nil, { tools = function() return {} end })
  done3, err3 = true, (not okr) and e or nil
end))
bog.sched.run({ should_stop = function()
  return bog.sched.by_id["front:dies"] == nil or os.time() - t0 > 20
end })
ok(done3 == true, "a turn whose actor died ends instead of waiting forever")
ok(tostring(err3):find("setup blew up", 1, true) ~= nil,
  "and raises the actor's error (" .. tostring(err3) .. ")")
bog.api.actor_setup = nil

io.write(string.format("actor_front_turns: %d passed, %d failed\n", passed, failed))
if failed > 0 then os.exit(1) end
