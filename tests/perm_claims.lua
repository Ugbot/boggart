-- perm_claims: a provider may decide an ask that has a front end of its own
-- (perm.add_provider's `claims`), and a handler may refuse `/trust full`.
--   1. the terminal bar, the serve's inbox, Studio's agent gate and a plain
--      on_ask hook show the ask; what is answered there goes to the provider,
--      and only the provider's own yes runs the call.
--   2. "always" and "block" are refused and widen nothing.
--   3. it fails closed: hooks that raise, a yes written past perm.answer, a
--      call approved before a restart.
--   4. an ask nobody claims is answered as before.
local perm = require("perm")
local approvals = require("approvals")
local fails = 0
local function ck(c, msg) if not c then fails = fails + 1; io.write("  FAIL: ", msg, "\n") end; return c end
local function eq(a, b, msg) return ck(a == b, string.format("%s (got %s, want %s)", msg, tostring(a), tostring(b))) end
local function has(s, w, msg) return ck(tostring(s):find(w, 1, true), msg .. " [" .. tostring(s) .. "]") end

local ran, approval = 0, nil
bog.tools.register("_claimed", { description = "t", params = "x?", effect = "write",
  run = function() ran, approval = ran + 1, require("invoke").approval(); return "did it" end })
local function state() return { mode = "manual", approve_all = false, tool_policy = {}, guards = false, entries = {} } end

-- A turn: the call runs in a coroutine, resumed until it ends or stays parked.
local function turn(fn)
  local t = {}
  t.co = coroutine.create(function() t.out = table.pack(fn()) end)
  function t.step(n)
    for _ = 1, n or 3 do
      if coroutine.status(t.co) == "dead" then break end
      assert(coroutine.resume(t.co))
    end
    return coroutine.status(t.co) == "dead"
  end
  t.step()
  return t
end

-- the provider: it takes one answer per ask and decides when told to
local P = { asks = {}, answers = {}, done = {} }
local function install(over)
  local spec = {
    claims = function(rec) return rec.name == "_claimed" end,
    on_ask = function(rec) P.asks[#P.asks + 1] = rec end,
    on_answer = function(rec, a)
      if rec.told then return nil, "already answered" end
      rec.told = true
      P.answers[#P.answers + 1] = a
      return true
    end,
    on_done = function(rec) P.done[#P.done + 1] = rec end,
  }
  for k, v in pairs(over or {}) do spec[k] = v end
  P.asks, P.answers, P.done, ran, approval = {}, {}, {}, 0, nil
  perm.add_provider("board", spec)
end
local function decide(rec, d, o) o = o or {}; o.provider = "board"; return perm.answer(rec, d, o) end

ck(not pcall(perm.add_provider, "half", { on_ask = print, claims = print }), "claims without on_answer is refused")

-- the terminal bar -------------------------------------------------------------
local gate = assert(loadfile("lua/tui/gate.lua"))()
do
  install()
  local st = state()
  local t = turn(function() return gate.run_tool(st)("_claimed", {}) end)
  local rec = st.pending
  ck(rec and rec == P.asks[1] and #P.asks == 1, "the bar shows the ask the provider got, once")
  gate.key(st, { key = "char", char = "a" })
  has((st.entries[#st.entries] or {}).text, "not always", "'a' is refused, and says so")
  ck(not st.approve_all and not perm.state().approve_all and #P.answers == 0, "and widens nothing")
  gate.key(st, { key = "char", char = "y" })
  eq(#P.answers, 1, "'y' goes to the provider")
  eq(P.answers[1].decision, "approve", "as a yes")
  eq(rec.decision, nil, "and decides nothing")
  gate.key(st, { key = "char", char = "y" })
  eq(#P.answers, 1, "a second one is not taken")
  ck(not t.step() and ran == 0 and st.pending == rec, "the call waits and the bar stays")
  ck(decide(rec, "approve", { reason = "ok" }), "the provider approves")
  ck(t.step() and t.out[1] == "did it" and ran == 1, "now it runs, once")
  eq(st.pending, nil, "the bar is gone")
  eq(#P.done, 1, "the provider hears that it is over")
  ck(approval and approval.kind == "provider" and approval.name == "board", "and the tool learns who approved it")

  t = turn(function() return gate.run_tool(st)("_claimed", {}) end)
  rec = st.pending
  decide(rec, "reject", { reason = "not today" })
  ck(t.step() and ran == 1 and st.pending == nil, "one decided elsewhere clears the bar without a key")
  has(t.out[1], "not today", "and the reason reaches the model")

  -- a sub-agent's ask on the same bar
  local was = bog.approve
  gate.install_approve(st)
  t = turn(function() return bog.approve("_claimed", {}, 77) end)
  rec = st.pending
  ck(rec and rec.claim, "a sub-agent's ask is claimed too")
  gate.key(st, { key = "enter" })
  ck(not t.step(), "enter does not decide it")
  decide(rec, "approve")
  ck(t.step() and t.out[1] == true and t.out[3].kind == "provider", "the provider does")
  bog.approve = was
end

-- the serve's inbox --------------------------------------------------------------
do
  install()
  local t = turn(function()
    return perm.wrap_run(bog.tools.run, state(), { on_ask = function() end })("_claimed", {})
  end)
  local rec = P.asks[1]
  local item
  for _, it in ipairs(approvals.list()) do if it.id == rec.request_id then item = it end end
  eq(item and table.concat(item.decisions, ","), "allow,deny", "the inbox offers no rule for it")
  local _, code = approvals.decide(rec.request_id, "always")
  eq(code, "unsupported_decision", "always is refused")
  _, code = approvals.decide(rec.request_id, "block")
  eq(code, "unsupported_decision", "and so is block")
  local res = approvals.decide(rec.request_id, "allow", { principal = "p1" })
  ck(res and res.outcome == "sent" and rec.decision == nil, "allow is sent on")
  eq(P.answers[1].by and P.answers[1].by.principal, "p1", "with who answered")
  _, code = approvals.decide(rec.request_id, "deny")
  eq(code, "stale_request", "a second answer is stale")
  ck(not t.step() and ran == 0, "the call waits")
  decide(rec, "approve")
  ck(t.step() and ran == 1, "and runs on the provider's yes")
end

-- Studio's gate for the agents it started -------------------------------------------
do
  install()
  local was, view = { bog.approve, bog.approvals, package.loaded["core.studio"] }, state()
  package.loaded["core.studio"] = { view = view }
  assert(loadfile("studio/data/shell/agent/approval.lua"))().install()
  local t = turn(function() return bog.approve("_claimed", {}, 78) end)
  local ok, why = bog.approvals.decide(78, "always")
  ck(not ok and tostring(why):find("not always", 1, true), "Approve all is refused: " .. tostring(why))
  ok, why = bog.approvals.decide(78, "approve")
  ck(ok and why == "sent" and not t.step(), "Approve is sent, and the agent waits")
  decide(P.asks[1], "approve")
  ck(t.step() and t.out[1] == true and #P.done == 1, "until the provider approves")
  t = turn(function() return bog.approve("_claimed", {}, 78) end)
  ck(not t.step() and #P.asks == 2, "and the refused Approve all let nothing else through")
  bog.approve, bog.approvals, package.loaded["core.studio"] = was[1], was[2], was[3]
end

-- fail closed --------------------------------------------------------------------------
do
  local function once(hooks)
    local t = turn(function() return perm.wrap_run(bog.tools.run, state(), hooks)("_claimed", {}) end)
    t.step(10)
    return t.out and t.out[1] or "still waiting"
  end
  local shown = 0
  local yes = { on_ask = function(rec) shown = shown + 1; rec.decision = "approve" end }
  install()
  has(once(yes), "has not approved it", "a yes written straight on the record is no yes")
  install{ claims = function() error("lost its list") end }
  has(once(yes), "lost its list", "a claims that raises refuses")
  install{ on_ask = function() error("no line to the board") end }
  has(once(yes), "no line to the board", "an on_ask that raises refuses")
  eq(shown, 1, "and there is nothing left to show for either")
  install{ on_answer = function() error("boom") end }
  local t = turn(function() return perm.wrap_run(bog.tools.run, state(), { on_ask = function() end })("_claimed", {}) end)
  local ok, why = perm.resolve(P.asks[1].request_id, "approve")
  ck(not ok and tostring(why):find("boom", 1, true) and not t.step(), "an on_answer that raises decides nothing")
  perm.expire(P.asks[1], "timeout")
  ck(t.step() and #P.done == 1, "the front end's deadline still ends the ask, as a refusal")
  install()
  has(once{ untracked = true, on_ask = yes.on_ask }, "ask for the call again", "a call approved before a restart does not run")
  eq(ran, 0, "none of them ran")
  install{ on_ask = function() return { decision = "approve", actor = "ana" } end }
  eq(once(yes), "did it", "a provider may answer at once")
  eq(approval.actor, "ana", "in its own name")
end

-- with no front end it is asked first, whatever else would take the ask --------------------
do
  install()
  perm.add_provider("other", { priority = 99, on_ask = function() return "approve" end })
  local t = turn(function() return perm.wrap_run(bog.tools.run, state(), {})("_claimed", {}) end)
  ck(#P.asks == 1 and not t.step(), "a claim outranks another provider's priority")
  decide(P.asks[1], "approve")
  ck(t.step() and ran == 1 and #P.done == 1, "and is asked, and told, once")
  perm.remove_provider("other")
end

-- unclaimed: as before --------------------------------------------------------------------
do
  install{ claims = function() return false end }
  local st = state()
  local t = turn(function() return gate.run_tool(st)("_claimed", {}) end)
  gate.key(st, { key = "char", char = "y" })
  ck(t.step() and ran == 1 and approval.kind == "person", "an unclaimed 'y' runs the call")
  t = turn(function() return gate.run_tool(st)("_claimed", {}) end)
  local was = perm.state().approve_all
  gate.key(st, { key = "char", char = "a" })
  ck(t.step() and ran == 2 and st.approve_all == true, "and 'a' allows the rest")
  perm.state().approve_all = was
  eq(#P.asks, 0, "the provider had no part in it")
  perm.remove_provider("board")
end

-- /trust full ---------------------------------------------------------------------------------
do
  local was = bog.skill_trust
  bog.skill_trust = "sandboxed"
  local function refuse() return { deny = true, reason = "not here" } end
  local h = bog.events.on("skill:trust", refuse)
  bog.handle_command("/trust full")
  eq(bog.skill_trust, "sandboxed", "a handler refuses full trust")
  bog.events.off(h)
  h = bog.events.on("skill:trust", function() error("broken") end)
  bog.handle_command("/trust full")
  eq(bog.skill_trust, "sandboxed", "one that raises does too")
  bog.events.off(h)
  bog.handle_command("/trust full")
  eq(bog.skill_trust, "full", "with none it is as before")
  h = bog.events.on("skill:trust", refuse)
  bog.handle_command("/trust sandboxed")
  eq(bog.skill_trust, "sandboxed", "going back asks nobody")
  bog.events.off(h)
  bog.skill_trust = was
end

bog.tools.registry._claimed = nil
if fails > 0 then io.write("perm_claims: ", fails, " failed\n"); os.exit(1) end
io.write("perm_claims: ok\n")
