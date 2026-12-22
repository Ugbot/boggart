-- perm_providers: the extension boundary of the permission layer.
--   1. perm.add_provider answers asks for a turn that has no explicit hooks
--      (a serve job, -p, an unattended agent): it can park a write until
--      perm.resolve, refuse with a reason that reaches the tool result, or
--      let the ask expire. With no provider applying, the headless policy
--      decides as before; explicit hooks always win.
--   2. perm.gate / perm.ungate mark an extension's tool as asking and put
--      back exactly what was there.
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
