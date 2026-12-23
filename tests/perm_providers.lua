-- perm_providers: the extension boundary of the permission layer.
--   1. perm.add_provider answers asks for a turn that has no explicit hooks
--      (a serve job, -p, an unattended agent): it can park a write until
--      perm.resolve, refuse with a reason that reaches the tool result, or
--      let the ask expire. With no provider applying, the headless policy
--      decides as before; explicit hooks always win. The ask names the
--      model tool call (tool_use_id) it came from.
--      The tool that then runs can ask who approved it: a person, a provider
--      or the policy (invoke.approval, BBENCH-19 P4).
--   2. perm.gate / perm.ungate mark an extension's tool as asking and put
--      back exactly what was there.
--      How a gate ranks against rules, tool policy, modes and an agent's
--      own rules (BBONE-205).
--   3. prompt.add_frame_contributor adds text to the project frame; one that
--      raises is skipped with one log line and the frame still builds.
local perm = require("perm")
local prompt = require("prompt")
local fails = 0
local function ck(c, msg) if not c then fails = fails + 1; io.write("  FAIL: ", msg, "\n") end; return c end
local function eq(a, b, msg) return ck(a == b, string.format("%s (got %s, want %s)", msg, tostring(a), tostring(b))) end

local ws = (os.getenv("HOME") or "/tmp") .. string.format("/perm-providers-%d-%d", os.time(), math.random(1, 1e9))
sys.exec("mkdir -p '" .. ws .. "'", 10)
local function exists(p) local f = io.open(p, "r"); if f then f:close() end; return f ~= nil end
local function state()
  return { mode = "smart", approve_all = false, tool_policy = {}, rules = {}, headless = "deny", workspace = ws }
end
-- The serve runner's shape: no hooks at all (turn_opts({}, {})).
local function hookless() return perm.wrap_run(bog.tools.run, state(), {}) end

-- Run fn in a coroutine, resuming on every yield until it returns. on_yield
-- runs between resumes (to answer an ask, or just to let time pass).
local function drive(fn, on_yield, limit)
  local co = coroutine.create(fn)
  local result, yields = nil, 0
  local t0 = perm.clock()
  while true do
    local ok, a = coroutine.resume(co)
    if not ok then error(a, 0) end
    if coroutine.status(co) == "dead" then result = a; break end
    yields = yields + 1
    if on_yield then on_yield(yields, a) end
    if perm.clock() - t0 > (limit or 10) then error("drive: gave up waiting", 0) end
  end
  return result, yields
end

-- 1 ---------------------------------------------------------------------------
eq(next(perm.providers), nil, "no providers to start with")
eq(perm.approval_timeout(), 900, "approvals wait 900 s by default")

-- none registered: deny as before
local f0 = ws .. "/none.txt"
local out = drive(function() return hookless()("write", { path = f0, content = "x\n" }) end)
ck(tostring(out):find("permission_error"), "with no provider a hookless gated write is refused: " .. tostring(out))
ck(not exists(f0), "and nothing was written")

-- a provider parks the write until perm.resolve approves it
local asked
perm.add_provider("parker", { on_ask = function(rec) asked = rec end })
local f1 = ws .. "/parked.txt"
local mid_exists, mid_listed
out = drive(function() return hookless()("write", { path = f1, content = "parked\n" }) end,
  function(n)
    if n == 1 then
      mid_exists = exists(f1)
      for _, it in ipairs(perm.pending_list()) do
        if asked and it.request_id == asked.request_id then mid_listed = true end
      end
      ck(perm.resolve(asked.request_id, "approve"), "perm.resolve answers the provider's ask")
    end
  end)
ck(asked ~= nil, "the provider was asked")
eq(asked and asked.provider, "parker", "the record names its provider")
eq(mid_exists, false, "while parked, nothing is written")
eq(mid_listed, true, "the parked ask is listed with the pending approvals")
ck(not tostring(out):find("permission_error"), "approved, the write runs: " .. tostring(out))
ck(exists(f1), "the file exists after approval")
eq(#perm.pending_list(), 0, "the ask is settled")
perm.remove_provider("parker")

-- the ask names the model tool call it came from (BBONE-205), so a provider
-- answering from outside the process can key its record by the call
local keyed_rec
perm.add_provider("keyed", { on_ask = function(rec) keyed_rec = rec; return "deny" end })
local effects = require("effects")
local fk = ws .. "/keyed.txt"
drive(function()
  return effects.run({ thread_id = "th_keyed", round = 1, tool_use_id = "toolu_keyed_1", name = "write",
    input = { path = fk, content = "x\n" } }, hookless(), "write", { path = fk, content = "x\n" })
end)
eq(keyed_rec and keyed_rec.tool_use_id, "toolu_keyed_1", "a provider's ask carries the tool_use_id")
eq(keyed_rec and keyed_rec.thread_id, "th_keyed", "and the thread of the call")
eq(effects.call(), nil, "the call context ends with the call")
-- an ask relayed from another thread names its call explicitly
keyed_rec = nil
drive(function() return perm.ask_providers("write", { path = fk, content = "x\n" }, "why", state(),
  { tool_use_id = "toolu_relayed" }) end)
eq(keyed_rec and keyed_rec.tool_use_id, "toolu_relayed", "opts.tool_use_id names a relayed ask's call")
-- outside a model tool call there is no id to give
keyed_rec = nil
drive(function() return hookless()("write", { path = fk, content = "x\n" }) end)
ck(keyed_rec ~= nil and keyed_rec.tool_use_id == nil, "an ask outside a tool call has no tool_use_id")
perm.remove_provider("keyed")

-- a provider that does not apply leaves the headless policy in charge
local consulted = 0
perm.add_provider("picky", { applies = function(rec) consulted = consulted + 1; return rec.name == "bash" end,
  on_ask = function() return "approve" end })
local f2 = ws .. "/picky.txt"
out = drive(function() return hookless()("write", { path = f2, content = "x\n" }) end)
eq(consulted, 1, "applies is asked")
ck(tostring(out):find("permission_error") and not exists(f2), "no applicable provider: denied as before")
perm.remove_provider("picky")

-- a refusal's reason reaches the tool result
perm.add_provider("nay", { on_ask = function() return { decision = "deny", reason = "x-not-today", actor = "bot" } end })
local f3 = ws .. "/nay.txt"
local denied_rec
perm.providers.nay.on_deny = function(rec) denied_rec = rec end
out = drive(function() return hookless()("write", { path = f3, content = "x\n" }) end)
ck(tostring(out):find("permission_error"), "the provider's deny refuses the call")
ck(tostring(out):find("x-not-today", 1, true), "the provider's reason reaches the tool result: " .. tostring(out))
eq(denied_rec and denied_rec.actor, "bot", "on_deny sees the record with the actor")
ck(not exists(f3), "nothing written on deny")

-- explicit hooks win over any provider
local nay_asked = false
perm.providers.nay.on_ask = function() nay_asked = true; return "deny" end
local f4 = ws .. "/hooked.txt"
out = drive(function()
  return perm.wrap_run(bog.tools.run, state(), { on_ask = function(rec) rec.decision = "approve" end })(
    "write", { path = f4, content = "x\n" })
end)
eq(nay_asked, false, "an explicit on_ask hook is used, the provider is not asked")
ck(exists(f4), "the hook's approval runs the write")
-- an explicit hook's refusal reason reaches the result too
local f4b = ws .. "/hooked-no.txt"
out = drive(function()
  return perm.wrap_run(bog.tools.run, state(), {
    on_ask = function(rec) rec.decision, rec.reason = "reject", "hook-says-no" end })(
    "write", { path = f4b, content = "x\n" })
end)
ck(tostring(out):find("hook-says-no", 1, true), "a hook's rejection reason reaches the tool result: " .. tostring(out))
perm.remove_provider("nay")

-- priority: the higher one answers
perm.add_provider("low", { priority = 1, on_ask = function() return { decision = "deny", reason = "low-answered" } end })
perm.add_provider("high", { priority = 5, on_ask = function() return { decision = "deny", reason = "high-answered" } end })
out = drive(function() return hookless()("write", { path = ws .. "/prio.txt", content = "x\n" }) end)
ck(tostring(out):find("high-answered", 1, true), "the higher-priority provider answers: " .. tostring(out))
perm.remove_provider("low"); perm.remove_provider("high")

-- a provider that never answers: the ask expires (0.2 s) and is refused
perm.add_provider("silent", { timeout = 0.2, on_ask = function() end })
local f5 = ws .. "/silent.txt"
local t0 = perm.clock()
out = drive(function() return hookless()("write", { path = f5, content = "x\n" }) end,
  nil)
local waited = perm.clock() - t0
ck(tostring(out):find("expired", 1, true), "an unanswered ask expires: " .. tostring(out))
ck(waited >= 0.2 and waited < 5, "after its timeout (" .. waited .. " s)")
ck(not exists(f5), "nothing written on expiry")
eq(#perm.pending_list(), 0, "the expired ask is settled")
perm.remove_provider("silent")

-- a provider that raises fails closed
perm.add_provider("boom", { on_ask = function() error("provider broke") end })
out = drive(function() return hookless()("write", { path = ws .. "/boom.txt", content = "x\n" }) end)
ck(tostring(out):find("provider broke", 1, true) and not exists(ws .. "/boom.txt"), "a raising provider refuses: " .. tostring(out))
perm.remove_provider("boom")

-- BOGGART_APPROVAL_TIMEOUT sets the default
do
  local saved = os.getenv("BOGGART_APPROVAL_TIMEOUT")
  if sys.setenv then
    sys.setenv("BOGGART_APPROVAL_TIMEOUT", "42")
    eq(perm.approval_timeout(), 42, "BOGGART_APPROVAL_TIMEOUT overrides the default")
    sys.setenv("BOGGART_APPROVAL_TIMEOUT", saved or "")
  end
end

-- a thread agent's approver keeps its refusal reason (no boolean coercion)
do
  local saved = bog.approve
  bog.approve = function() return false, "agent-approver-reason" end
  local thread = require("thread")
  local opts = thread.agent_opts({ id = "a1", perms = nil })
  out = drive(function()
    return require("invoke").string(opts.invocation_context, "write", { path = ws .. "/agent.txt", content = "x\n" })
  end)
  bog.approve = saved
  ck(tostring(out):find("permission_error"), "the agent approver refuses: " .. tostring(out))
  do
    ck(tostring(out):find("agent-approver-reason", 1, true), "an agent approver's reason reaches the result: " .. tostring(out))
  end
end

-- who approved the call, as the running tool sees it (BBENCH-19 P4)
do
  local invoke = require("invoke")
  local seen
  bog.tools.register("who_approved", { description = "fixture", effect = "write",
    input_schema = { type = "object" }, run = function(a)
      if a.nested then bog.tools.run("who_nested", {}) end
      seen = invoke.approval()
      return "ran"
    end })
  local inner
  bog.tools.register("who_nested", { description = "fixture", effect = "read",
    input_schema = { type = "object" }, run = function() inner = invoke.approval(); return "ran" end })
  local function by(st, hooks, input)
    seen = nil
    local r = drive(function() return perm.wrap_run(bog.tools.run, st, hooks or {})("who_approved", input or {}) end)
    return seen or { kind = "did not run: " .. tostring(r) }
  end
  eq(invoke.approval(), nil, "outside a call there is no approval")
  perm.add_provider("reviewer", { on_ask = function() return { decision = "approve", actor = "alice" } end })
  local a = by(state())
  ck(a.kind == "provider" and a.name == "reviewer" and a.actor == "alice" and a.asked,
    "a provider's yes names the provider and its actor: " .. tostring(a.kind))
  a = by(state(), { on_ask = function(rec) rec.decision = "approve" end })
  ck(a.kind == "person" and a.name == nil and a.asked, "an interactive approver's yes is a person's: " .. tostring(a.kind))
  perm.remove_provider("reviewer")
  -- the process's own state is a floor under these two: it must not ask
  local floor = perm.state().mode
  perm.state().mode = "auto"
  local headless = state(); headless.headless = "allow"
  a = by(headless)
  ck(a.kind == "policy" and a.asked == true, "the headless policy's yes is the policy's: " .. tostring(a.kind))
  local auto = state(); auto.mode = "auto"
  a = by(auto)
  ck(a.kind == "policy" and a.asked == false, "a call nobody was asked about is the policy's: " .. tostring(a.kind))
  perm.state().mode = floor
  a = by(state(), { on_ask = function(rec) rec.decision, rec.approval = "approve", { kind = "root" } end })
  eq(a.kind, "policy", "an unknown label never reads as a person")
  a = by(state(), { on_ask = function(rec) rec.decision = "approve" end }, { nested = true })
  ck(a.kind == "person" and inner and inner.kind == "policy",
    "a nested call has its own approval and gives the outer one back")
  a.kind = "changed"
  eq(invoke.approval(), nil, "nothing is left behind after the call")
  bog.tools.registry.who_approved, bog.tools.registry.who_nested = nil, nil
end

-- 2 ---------------------------------------------------------------------------
local smart = { mode = "smart", approve_all = false, tool_policy = {} }
eq(perm.policy_for("read", smart), "allow", "read runs in smart mode")
perm.gate("read")
eq(perm.policy_for("read", smart), "ask", "perm.gate makes it ask")
ck(perm.gated("read"), "perm.gated reports it")
perm.ungate("read")
eq(perm.policy_for("read", smart), "allow", "perm.ungate restores the previous decision")
eq(perm.GATED.read, nil, "and leaves no GATED entry behind")
-- a tool core already gates stays gated after an extension's gate/ungate
perm.gate("bash"); perm.gate("bash"); perm.ungate("bash")
eq(perm.GATED.bash, true, "ungate puts back a core gate, even after two gates")
-- conditional gate
perm.gate("read", { when = function(input) return input.path == "secret" end })
eq(perm.policy_for("read", smart, { path = "secret" }), "ask", "a conditional gate asks for its inputs")
eq(perm.policy_for("read", smart, { path = "open" }), "allow", "and not for others")
perm.ungate("read")
eq(perm.GATED_IF.read, nil, "ungate removes the condition")
eq(perm.ungate("read"), false, "ungate of an ungated tool is a no-op")

-- How a gate ranks against rules (BBONE-205, docs/extending.md). A gate is
-- the default answer of the smart and accept-edits modes for a call no rule
-- speaks for. An explicit rule or per-tool policy outranks it either way; the
-- modes that do not consult defaults (auto, manual) ignore it; and the
-- narrowing layers (agent rules, policy scopes) apply after it and can only
-- make the verdict stricter.
perm.gate("read")
local function st(extra)
  local t = { mode = "smart", approve_all = false, tool_policy = {}, rules = {}, guards = false, workspace = ws }
  for k, v in pairs(extra or {}) do t[k] = v end
  return t
end
local rin = { path = ws .. "/ranked.txt" }
eq(perm.decide("read", rin, st()), "ask", "rank: with no rule, the gate asks in smart mode")
eq(perm.decide("read", rin, st({ mode = "edits" })), "ask", "rank: and in accept-edits mode")
eq(perm.decide("read", rin, st({ rules = { read = "allow" } })), "allow", "rank: a rule's allow outranks the gate")
eq(perm.decide("read", rin, st({ rules = { read = "deny" } })), "deny", "rank: a rule's deny outranks the gate")
eq(perm.decide("read", rin, st({ tool_policy = { read = "allow" } })), "allow",
  "rank: a per-tool always (tool_policy) outranks the gate")
eq(perm.decide("read", rin, st({ mode = "auto" })), "allow", "rank: auto mode does not consult the gate")
eq(perm.decide("read", rin, st({ approve_all = true })), "allow", "rank: nor does approve_all")
eq(perm.decide("read", rin, st({ mode = "manual", rules = {} })), "ask", "rank: manual mode asks anyway")
eq(perm.decide("read", rin, st({ agent_rules = { read = "allow" } })), "ask",
  "rank: an agent's own rules never widen past the gate")
eq(perm.decide("read", rin, st({ rules = { read = "allow" }, agent_rules = { read = "deny" } })), "deny",
  "rank: an agent's deny narrows a rule-allowed gated tool")
eq(perm.decide("read", rin, st({ mode = "auto", agent_rules = { read = "ask" } })), "ask",
  "rank: an agent's ask narrows even auto mode")
perm.ungate("read")
perm.gate("read", { when = function(input) return input.path == "secret" end })
eq(perm.decide("read", { path = "secret" }, st({ rules = { read = "allow" } })), "allow",
  "rank: a rule outranks a conditional gate too")
eq(perm.decide("read", { path = "open" }, st({ rules = { read = "ask" } })), "ask",
  "rank: a rule's ask holds where the conditional gate would not ask")
perm.ungate("read")

-- 3 ---------------------------------------------------------------------------
local base = prompt.project_frame()
prompt.add_frame_contributor("second", function() return "SECOND-CONTRIB" end, { order = 10 })
prompt.add_frame_contributor("first", function(ctx)
  ck(type(ctx) == "table", "a contributor gets a context")
  return "FIRST-CONTRIB"
end)
local frame = prompt.project_frame()
ck(frame and frame:find("FIRST-CONTRIB", 1, true), "a contributor's text is in the frame")
ck(frame and frame:find("FIRST-CONTRIB", 1, true) < frame:find("SECOND-CONTRIB", 1, true), "contributors run in order")
if base then ck(frame:find(base, 1, true) == 1, "core's frame comes first") end
local logged = {}
local real_stderr = io.stderr
io.stderr = { write = function(_, ...) for _, s in ipairs({ ... }) do logged[#logged + 1] = tostring(s) end end }
prompt.add_frame_contributor("broken", function() error("contributor exploded") end, { order = 5 })
local f_a = prompt.project_frame()
local f_b = prompt.project_frame()
io.stderr = real_stderr
local log = table.concat(logged)
ck(f_a and f_a:find("FIRST-CONTRIB", 1, true) and f_a:find("SECOND-CONTRIB", 1, true), "the frame builds past a raising contributor")
eq(f_a, f_b, "the frame is the same each time")
local _, lines = log:gsub("contributor exploded", "")
eq(lines, 1, "one log line for the failure, not one per turn")
ck(log:find("broken", 1, true), "the log names the contributor")
prompt.remove_frame_contributor("broken"); prompt.remove_frame_contributor("first"); prompt.remove_frame_contributor("second")
eq(prompt.project_frame(), base, "removing contributors restores core's frame")

sys.exec("rm -rf '" .. ws .. "'", 10)
if fails > 0 then io.write(fails, " failure(s)\n"); os.exit(1) end
io.write("perm_providers: ok\n")
