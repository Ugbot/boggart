-- limits.lua -- the wall-clock deadline and the USD budget an agent runs under
-- (BSWARM-46, BSWARM-47).
--
-- A spawned worker already had an output-token ceiling and a round cap, but
-- neither says anything about time or money: a child stuck in a slow stream
-- could hold its coordinator's await for half an hour, and a fan-out on an
-- expensive model had no ceiling short of the provider's invoice. Both limits
-- live on the session, so the turn loop (api.run_on) enforces them the same way
-- for the lone agent, a spawned child and a goal.
--
--   sess.deadline_at   absolute monotonic ms; a turn stops with stop="deadline"
--                      before a model call or tool dispatch past it, and an
--                      in-flight model call is abandoned when it arrives
--   sess.budget_usd    USD ceiling over this agent AND everything it spawned;
--                      checked before each model call, stop="budget_usd"
--   sess.spend         the ledger node: { usd, tree, kids, parent }
--
-- Money is an ESTIMATE off the pricing table (api.price_known), as /cost is: a
-- ceiling a coordinator can rely on to stop a runaway, not an invoice.
local M = {}

-- Monotonic milliseconds. hrtime, not uv.now(): uv.now is the loop's cached
-- time and lags inside a long-running resume, which would let a deadline slip.
function M.now_ms()
  local ok, uv = pcall(require, "uv")
  if ok and uv and uv.hrtime then return uv.hrtime() / 1e6 end
  return os.time() * 1000
end

-- The stops that cut a turn off before it was done, as against the model ending
-- it: its rounds, output tokens, time or money ran out.
M.CUT = { max_rounds = true, token_budget = true, deadline = true, budget_usd = true }

-- ---- deadline ---------------------------------------------------------------

-- The absolute deadline for an agent that asks for `deadline_s` under `parent`
-- (a session or nil): its own, cut to what the parent has left. A child can
-- never outlive the parent's deadline, so a coordinator's limit bounds the
-- whole fan-out under it. nil when neither has one.
function M.deadline_for(deadline_s, parent)
  local own
  local s = tonumber(deadline_s)
  if s and s == s and s > 0 then own = M.now_ms() + s * 1000 end
  local inherited = type(parent) == "table" and tonumber(parent.deadline_at) or nil
  if own and inherited then return math.min(own, inherited) end
  return own or inherited
end

-- Seconds left before sess's deadline (may be <= 0), or nil without one.
function M.remaining_s(sess)
  local at = type(sess) == "table" and tonumber(sess.deadline_at)
  if not at then return nil end
  return (at - M.now_ms()) / 1000
end

function M.expired(sess)
  local r = M.remaining_s(sess)
  return r ~= nil and r <= 0
end

-- Abandon whatever a yielded wait was parked on, so a cancelled request does
-- not keep a socket, timer or child process alive. Every handle the yield
-- protocol carries (an http request, a uv timer, a proc handle) has close or
-- kill; neither is fatal when it is already gone.
local function release(arg)
  if arg == nil then return end
  pcall(function()
    if type(arg) == "table" and arg.kill then arg:kill("sigkill")
    elseif arg.close then arg:close() end
  end)
end

-- Run fn(...) under deadline_at (absolute ms): its yields (the scheduler's
-- io/proc protocol) pass straight through, and once the deadline passes the
-- call is abandoned at its next wake-up. A timer armed at the deadline is what
-- makes "next wake-up" prompt: the scheduler sleeps in uv.run until some handle
-- fires, and a stalled stream fires nothing.
-- -> true, results...   or   false, "deadline"
function M.bounded(deadline_at, fn, ...)
  if not deadline_at then return true, fn(...) end
  if not coroutine.isyieldable() then return true, fn(...) end
  if M.now_ms() >= deadline_at then return false, "deadline" end
  local uv = require("uv")
  local timer = uv.new_timer()
  -- A uv timer counts from the loop's cached time, which is stale after any
  -- long stretch without a loop turn; refresh it so the timer does not fire
  -- early, and re-arm it if it fires before the deadline anyway (a lost
  -- wake-up would leave a stalled stream parked past its deadline).
  local fired = false
  local function arm()
    fired = false
    if uv.update_time then uv.update_time() end
    local wait_ms = math.max(1, math.ceil(deadline_at - M.now_ms()))
    uv.timer_start(timer, wait_ms, 0, function() fired = true end)
  end
  arm()
  local inner = coroutine.create(fn)
  local args = table.pack(...)
  local res = table.pack(coroutine.resume(inner, table.unpack(args, 1, args.n)))
  while true do
    if not res[1] then
      pcall(uv.close, timer)
      error(res[2], 0)
    end
    if coroutine.status(inner) == "dead" then
      pcall(uv.close, timer)
      return true, table.unpack(res, 2, res.n)
    end
    -- pass the yield up to the scheduler; the deadline check happens each time
    -- we are resumed, before the inner call gets to run again
    local kind, arg = res[2], res[3]
    local back = table.pack(coroutine.yield(kind, arg))
    if M.now_ms() >= deadline_at then
      release(arg)
      pcall(coroutine.close, inner)
      pcall(uv.close, timer)
      return false, "deadline"
    end
    if fired then arm() end
    res = table.pack(coroutine.resume(inner, table.unpack(back, 1, back.n)))
  end
end

-- ---- USD budget -------------------------------------------------------------

-- The ledger node for a session, created on first use. `parent` links it into
-- its spawner's node so a child's spend counts against every ancestor's
-- budget; `kids` keeps the per-child breakdown /cost prints.
function M.node(sess)
  if type(sess) ~= "table" then return nil end
  local n = sess.spend
  if type(n) ~= "table" then
    n = { usd = 0, tree = 0, kids = {} }
    sess.spend = n
  end
  return n
end

-- Link a child session's ledger under its parent's. id and name label the
-- child in the /cost breakdown.
function M.adopt(child, parent, id, name)
  local cn = M.node(child)
  cn.id, cn.name = id, name
  local pn = parent and M.node(parent)
  if pn and pn ~= cn then
    cn.parent = pn
    pn.kids[#pn.kids + 1] = cn
  end
  return cn
end

-- Record `usd` spent by sess's own model call: its own total, and the subtree
-- total of it and every ancestor.
function M.charge(sess, usd)
  usd = tonumber(usd) or 0
  if usd <= 0 then return end
  local n = M.node(sess)
  n.usd = n.usd + usd
  while n do
    n.tree = n.tree + usd
    n = n.parent
  end
end

-- Is sess or any ancestor over its budget? Budgets are held on the ledger
-- nodes (node.budget, set from sess.budget_usd when the session is limited)
-- and measured from node.base, so a goal can cap what it spends from now on.
-- -> the over-budget node, or nil
function M.over_budget(sess)
  local n = type(sess) == "table" and sess.spend
  if type(sess) == "table" and sess.budget_usd and not (n and n.budget) then
    n = M.node(sess); n.budget = tonumber(sess.budget_usd)
  end
  while n do
    if n.budget and (n.tree - (n.base or 0)) >= n.budget then return n end
    n = n.parent
  end
  return nil
end

-- What may still be spent before a budget of sess or of any ancestor is
-- reached, in USD (0: nothing). nil when there is no budget.
function M.left(sess)
  M.over_budget(sess) -- puts a budget set on the session on its node
  local n, left = type(sess) == "table" and sess.spend or nil, nil
  while n do
    if n.budget then left = math.min(left or math.huge, math.max(0, n.budget - (n.tree - (n.base or 0)))) end
    n = n.parent
  end
  return left
end

-- What sess and everything it spawned has spent so far, in estimated USD:
-- the per-node cost a Fleet row shows (BMUX-338). nil before any spend.
function M.spent(sess)
  local n = type(sess) == "table" and sess.spend
  if type(n) ~= "table" or type(n.tree) ~= "number" or n.tree <= 0 then return nil end
  return n.tree
end

-- Set (or clear, with nil) a USD budget on sess measured from what it has
-- already spent. Returns a function restoring the previous budget, for a
-- caller that limits a session only for a while (a goal).
function M.limit_usd(sess, usd)
  local n = M.node(sess)
  local old_b, old_base, old_s = n.budget, n.base, sess.budget_usd
  n.budget, n.base = tonumber(usd), n.tree
  sess.budget_usd = tonumber(usd)
  return function() n.budget, n.base, sess.budget_usd = old_b, old_base, old_s end
end

-- The /cost breakdown: this agent's own spend, each direct child's subtree,
-- and their sum. The total IS the sum of the lines (not separately measured),
-- so the per-child figures always add up to it.
-- -> { own = usd, kids = { { id, name, usd } }, total = usd } or nil
function M.breakdown(sess)
  local n = type(sess) == "table" and sess.spend
  if type(n) ~= "table" then return nil end
  local out = { own = n.usd, kids = {}, total = n.usd }
  for _, k in ipairs(n.kids) do
    out.kids[#out.kids + 1] = { id = k.id, name = k.name, usd = k.tree }
    out.total = out.total + k.tree
  end
  return out
end

-- The /cost lines for sess's sub-agents: one per direct child (its whole
-- subtree) and the total, every figure labelled an estimate. Empty when the
-- session spawned nothing, so /cost is unchanged for a lone agent.
function M.render_breakdown(sess)
  local b = M.breakdown(sess)
  if not b or #b.kids == 0 then return "" end
  local L = { string.format("  this agent      $%.4f (estimated)", b.own) }
  for _, k in ipairs(b.kids) do
    L[#L + 1] = string.format("  agent %-9s $%.4f (estimated)%s", tostring(k.id), k.usd,
      k.name and ("  " .. tostring(k.name)) or "")
  end
  L[#L + 1] = string.format("  total           $%.4f (estimated, incl. sub-agents)", b.total)
  return table.concat(L, "\n") .. "\n"
end

-- The note a stopped turn leaves in the transcript, in the same shape as the
-- token-budget stop: plainly a failure, never mistaken for an answer.
function M.note(stop, sess)
  if stop == "deadline" then
    return "[deadline] stopped: the wall-clock deadline passed. The turn did not "
      .. "converge; treat this as a failure, not a completion."
  end
  local n = M.over_budget(sess)
  return string.format("[budget] stopped: spent an estimated $%.4f (budget $%.4f). "
    .. "The turn did not converge; treat this as a failure, not a completion.",
    n and (n.tree - (n.base or 0)) or 0, n and n.budget or 0)
end

return M
