-- agent_free_main.lua -- no agent turn runs on the main thread by default
-- (actors-and-bus Phase 4; BSWARM-83 #6887).
--
-- api.agent_free_main is on by default: a turn that would run its model loop
-- on main is refused. What used to stay there now crosses to a worker actor:
--   * a model handoff's request view (threadmodel.view) crosses as its data,
--     and the actor sends the summary in place of the earlier messages;
--   * specialist dispatch is decided on main before the turn crosses: a
--     delegated turn is answered by its specialist, any other one crosses;
--   * a caller outside the scheduler (a plain call from a main chunk) runs
--     the turn as a one-shot scheduler actor, which then crosses;
--   * a spawned child with a real model goes on an actor without
--     BOGGART_CHILD_ACTORS.
-- The turns that stay on main by design are exempt and counted
-- (api.main_exempt): an in-process transport (a test's or bench's scripted
-- model, an http stub, a stubbed run_on) and learned routing (a workflow run,
-- no model loop). Anything else on main is refused, loudly.
-- Run: boggart --eval tests/agent_free_main.lua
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

ok(os.getenv("BOGGART_AGENT_FREE_MAIN") ~= nil or bog.api.agent_free_main == true,
  "agent_free_main is on by default")
bog.api.agent_free_main = true
bog.api.actor_turns = true

-- The model on the actor: says where it ran and what the request carried.
bog.api.actor_setup = [=[
return {
  stream = function(body, sink)
    local w = rawget(_G, "worker")
    local where = (type(w) == "table" and w.stopped ~= nil) and "on-actor" or "on-main"
    local parts = {}
    for _, m in ipairs(body.messages or {}) do
      local c = m.content
      if type(c) == "string" then parts[#parts + 1] = c
      else
        for _, b in ipairs(type(c) == "table" and c or {}) do
          if b.type == "text" then parts[#parts + 1] = b.text end
        end
      end
    end
    local text = "model " .. where .. " n=" .. #(body.messages or {}) .. " saw=" .. table.concat(parts, "|")
    if sink then sink(text) end
    return { role = "assistant", content = { { type = "text", text = text } } }, "end_turn"
  end,
}
]=]

-- run(fn) runs fn as a scheduler actor until it is done
local n_run = 0
local function run(fn)
  n_run = n_run + 1
  local id = "afm:" .. n_run
  local res
  bog.sched.add(id, coroutine.create(function() res = table.pack(pcall(fn)) end))
  local t0 = os.time()
  bog.sched.run({ should_stop = function() return bog.sched.by_id[id] == nil or os.time() - t0 > 20 end })
  return res or { false, "timed out" }
end
local function turn(S, text, opts)
  local out = {}
  local r = run(function()
    return bog.api.run_on(S, text, function(t) out[#out + 1] = t end, opts)
  end)
  return r, table.concat(out)
end
local NOTOOLS = function() return {} end

-- ---- a model handoff's request view crosses as data -------------------------------
local tm = require("threadmodel")
bog.new_session(); local S = bog.session
S.messages = {
  { role = "user", content = "OLD-QUESTION" },
  { role = "assistant", content = { { type = "text", text = "OLD-ANSWER" } } },
}
local h = { summary = "HANDOFF-SUMMARY", at = 2,
  digest = require("threadops")._msg_digest(S.messages, 2) }
local view = tm.view(h)
ok(type(view) == "function" and tm.spec_of(view) and tm.spec_of(view).summary == "HANDOFF-SUMMARY",
  "a handoff view says what it was made from")
ok(tm.spec_of(function() end) == nil, "any other function is no handoff")
local main0 = bog.api.main_turns
local r, text = turn(S, "NEW-QUESTION", { tools = NOTOOLS, messages_view = view })
ok(r[1], "the handoff turn finished (" .. tostring(r[2]) .. ")")
ok(text:find("model on-actor", 1, true), "its model loop ran on a worker actor (" .. text .. ")")
ok(text:find("HANDOFF-SUMMARY", 1, true) and not text:find("OLD-QUESTION", 1, true)
  and text:find("NEW-QUESTION", 1, true),
  "the actor sent the summary in place of the messages before the switch (" .. text .. ")")
ok(bog.api.main_turns == main0, "no turn ran on main")
ok(#S.messages == 4 and S.messages[1].content == "OLD-QUESTION",
  "the transcript itself keeps every message (" .. #S.messages .. ")")

-- a view that is not a handoff has no plain form: refused, not run on main
bog.new_session(); local S1 = bog.session
r = turn(S1, "hello", { tools = NOTOOLS, messages_view = function(m) return m end })
ok(not r[1] and tostring(r[2]):find("refused on the main thread", 1, true)
  and tostring(r[2]):find("messages_view", 1, true),
  "a turn that cannot cross is refused, saying why (" .. tostring(r[2]) .. ")")

-- ---- specialist dispatch ----------------------------------------------------------
local real_dispatch = bog.dispatch
local delegated = {}
local assess_on = {}
bog.dispatch = {
  depth = 0,
  enabled = function() return true end,
  assess = function(req)
    local w = rawget(_G, "worker")
    assess_on[#assess_on + 1] = (type(w) == "table" and w.stopped ~= nil) and "actor" or "main"
    if req:find("SPECIALIST", 1, true) then
      return { delegate = true, skills = { "rust" }, match = "rust", reason = "novel" }
    end
    return { delegate = false, skills = {}, reason = "familiar" }
  end,
  delegate = function(req) delegated[#delegated + 1] = req; return "SPECIALIST-ANSWER", true end,
}
bog.new_session(); local S2 = bog.session
main0 = bog.api.main_turns
r, text = turn(S2, "an ordinary request", { tools = NOTOOLS })
ok(r[1] and text:find("model on-actor", 1, true),
  "with dispatch on, a turn it does not delegate crosses to an actor (" .. tostring(r[2]) .. " " .. text .. ")")
ok(#delegated == 0 and assess_on[1] == "main" and #assess_on == 1,
  "dispatch was decided once, on main (" .. table.concat(assess_on, ",") .. ")")
bog.new_session(); local S3 = bog.session
r, text = turn(S3, "a SPECIALIST request", { tools = NOTOOLS })
ok(r[1] and r[3] == "delegated" and text:find("SPECIALIST-ANSWER", 1, true),
  "a delegated turn is answered by its specialist (" .. tostring(r[3]) .. " " .. text .. ")")
ok(#delegated == 1 and S3.messages[#S3.messages].role == "assistant", "and the answer joins the session")
ok(bog.api.main_turns == main0, "neither ran a model loop on main")
bog.dispatch = real_dispatch

-- ---- a caller outside the scheduler ---------------------------------------------
bog.new_session(); local S4 = bog.session
main0 = bog.api.main_turns
local out4 = {}
local ok4, e4 = pcall(bog.api.run_on, S4, "from a plain call", function(t) out4[#out4 + 1] = t end,
  { tools = NOTOOLS })
local text4 = table.concat(out4)
ok(ok4 and text4:find("model on-actor", 1, true),
  "a plain call from a main chunk runs its turn on an actor (" .. tostring(e4) .. " " .. text4 .. ")")
ok(bog.api.main_turns == main0, "not on main")

-- ---- exempt by design: an in-process transport ------------------------------------
bog.new_session(); local S5 = bog.session
main0 = bog.api.main_turns
local ex0 = bog.api.main_exempt_turns["in-process transport"] or 0
local where5
r = turn(S5, "hello", { tools = NOTOOLS, stream = function(_, sink)
  local w = rawget(_G, "worker")
  where5 = (type(w) == "table" and w.stopped ~= nil) and "actor" or "main"
  if sink then sink("hi") end
  return { role = "assistant", content = { { type = "text", text = "hi" } } }, "end_turn"
end })
ok(r[1] and where5 == "main", "a scripted transport runs on main, not refused (" .. tostring(r[2]) .. ")")
ok(bog.api.main_turns == main0 + 1 and bog.api.main_exempt_turns["in-process transport"] == ex0 + 1,
  "and is counted as an exempt main turn")
ok(bog.api.main_exempt({}, {}) == nil, "a plain turn is not exempt")
ok(bog.api.main_exempt({ learning = {} }, {}) == "learned routing", "learned routing is exempt by design")

-- ---- the guard refuses everything else -------------------------------------------
bog.new_session(); local S6 = bog.session
r = turn(S6, "hello", { tools = NOTOOLS, on_main = true })
ok(not r[1] and tostring(r[2]):find("refused on the main thread", 1, true),
  "a turn held on main with a real model is refused (" .. tostring(r[2]) .. ")")

-- ---- a spawned child goes on an actor by default ---------------------------------
local th = require("thread")
local was = th.child_actors
th.child_actors = false
local ctx = require("invoke").context({ state = { mode = "auto" } })
ok(th.on_actor({ opts = { invocation_context = ctx } }) == true,
  "a child with a real model runs on an actor without BOGGART_CHILD_ACTORS")
ok(th.on_actor({ opts = { invocation_context = ctx, stream = function() end } }) == false,
  "a child with an in-process transport stays on main, as its turn is exempt")
ok(th.on_actor({ foreign = true, opts = {} }) == false,
  "a foreign agent is a subprocess: main only reads its IO")
th.child_actors = was

bog.api.actor_setup = nil
io.write(string.format("agent_free_main: %d passed, %d failed\n", passed, failed))
if failed > 0 then os.exit(1) end
