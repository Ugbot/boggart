-- workitems.lua -- the shared board of claimable work items: the open tasks of
-- an HTN plan that any idle worker may take (docs/runtime-plan.md §1).
--
-- The HTN executor (lua/htn.lua) posts an unordered method's subtasks here as
-- one group, then waits for the group to finish. Every worker -- the executor
-- itself, a worker loop in this or another boggart process, or a model-driven
-- agent through the take_work / work_done / work_failed tools -- takes items
-- one at a time, and a take hands out each item to exactly one worker. That is
-- the whole of the parallelism story: unordered subtasks are just items, and
-- workers race to claim them.
--
-- The items live on the shared blackboard's work queue (lua/bb.lua over
-- src/lbb.c), one bb queue per group under the "work/" prefix, so the board is
-- the same for every coroutine of this process and every other boggart process
-- on the machine. A take is one SQL statement, which is what makes "exactly
-- one worker" hold across processes. A claim is a lease: a worker that dies
-- holding one does not freeze its item forever, because the next take hands an
-- expired item on, and the dead holder's late report is refused.
--
-- Payloads must be JSON-encodable (they cross processes). A worker identity is
-- a name; the board records it with this process's pid (bb.owner), so the same
-- name in two processes is two workers.
local bb = require("bb")

local M = {}

M.LIMITS = { items = 4096, lease_s = 600 }
M.PREFIX = "work/"

-- Seconds; bb's clock, so a test that steps bb.now past a lease moves this too.
M.clock = function() return bb.now() end

local function queue(group) return M.PREFIX .. group end

-- Ids must be unique across every process sharing the store and across a
-- restart that reuses a pid, so they carry the pid and the start time.
local seed = string.format("%d.%d", sys.pid(), os.time())
local next_id = 0

-- The board's view of a bb row: the fields callers used before the board moved
-- to the store, with the outcome split back into result / error / ban.
local function view(r)
  if not r then return nil end
  local p = type(r.payload) == "table" and r.payload or {}
  local it = {
    id = r.id, group = p.group or r.queue:sub(#M.PREFIX + 1), status = r.status,
    title = p.title or r.id, description = p.description or "",
    payload = p.data, depends_on = r.deps or {},
    owner = (r.owner and r.owner ~= "") and (r.owner:match("^(.*)@%d+$") or r.owner) or nil,
    bb_owner = r.owner, lease_until = r.lease_until, attempts = r.attempts,
  }
  local res = r.result
  if r.status == "failed" then
    if type(res) == "table" and res.error ~= nil then
      it.error, it.ban, it.ran = res.error, res.ban, res.ran
    else
      it.error = res
    end
  elseif r.status == "done" then
    if type(res) == "table" and res.ran then
      it.result, it.applied_by, it.ran = res.result, res.applied_by, true
    else
      it.result = res
    end
  end
  return it
end

local function live_count()
  local n = 0
  for _, r in ipairs(bb.work(nil, M.PREFIX)) do
    if r.status == "open" or r.status == "claimed" or r.status == "expired" then n = n + 1 end
  end
  return n
end

-- Post a group of items. specs: list of { title=, description=, payload=,
-- depends_on={id,...}? }. Returns the list of new ids, in spec order.
function M.post(group, specs)
  assert(type(group) == "string" and group ~= "", "group must be a non-empty string")
  assert(type(specs) == "table", "specs must be a list")
  if live_count() + #specs > M.LIMITS.items then
    return nil, string.format("work board full (%d live items)", M.LIMITS.items)
  end
  local ids = {}
  for _, s in ipairs(specs) do
    next_id = next_id + 1
    local id = string.format("%s#%s.%d", group, seed, next_id)
    local ok, why = bb.add_work(id, {
      group = group, title = s.title or ("item " .. next_id),
      description = s.description or "", data = s.payload,
    }, { queue = queue(group), deps = s.depends_on })
    if not ok then return nil, "work item " .. id .. ": " .. tostring(why) end
    ids[#ids + 1] = id
  end
  return ids
end

-- Take the first open item whose dependencies are done, optionally restricted
-- to one group. The claim is the caller's until done/fail or the lease runs out.
function M.take_work(worker, group)
  worker = tostring(worker or "main")
  local r = bb.take_work({ agent = worker, ttl = M.LIMITS.lease_s,
    queue = group and queue(group) or nil, prefix = group == nil and M.PREFIX or nil })
  if not r then return nil end
  r.deps = {}
  return view(r)
end

-- Only the holder may finish an item; a worker whose lease expired and was
-- re-handed must not overwrite the new holder's outcome. The store refuses such
-- a write in the same statement that checks it; the reads here only say why.
local function refuse(id, worker)
  local r = bb.work_get(tostring(id))
  if not r or r.queue:sub(1, #M.PREFIX) ~= M.PREFIX then return nil, "no work item " .. tostring(id) end
  if r.status ~= "claimed" then
    return nil, string.format("work item %s is %s, not claimed", r.id, r.status)
  end
  return nil, string.format("work item %s is held by %s", r.id, tostring(view(r).owner))
end

-- meta (from an HTN executor, not a model): { applied_by = token } on done --
-- whose world already has the item's effect -- and { ban = key } on fail.
function M.done(id, worker, result, meta)
  local stored = result
  if meta then stored = { ran = true, result = result, applied_by = meta.applied_by } end
  if not bb.done({ id = tostring(id), owner = bb.owner(tostring(worker or "main")) }, stored) then
    return refuse(id, worker)
  end
  return view(bb.work_get(tostring(id)))
end

function M.fail(id, worker, err, meta)
  local stored = err or "failed"
  if meta then stored = { ran = true, error = err or "failed", ban = meta.ban } end
  if not bb.fail({ id = tostring(id), owner = bb.owner(tostring(worker or "main")) }, stored) then
    return refuse(id, worker)
  end
  return view(bb.work_get(tostring(id)))
end

-- Hand a taken item back, open again at once, for a taker that cannot do it.
function M.release(it)
  return bb.give_back({ id = it.id, owner = it.bb_owner })
end

function M.get(id)
  local r = bb.work_get(tostring(id))
  if not r or r.queue:sub(1, #M.PREFIX) ~= M.PREFIX then return nil end
  return view(r)
end

-- Cancel what nobody has started: a group whose parent already failed must not
-- keep handing out work. Claimed items run on; their outcome is ignored.
function M.cancel_group(group) bb.cancel(queue(group)) end

-- Counts for one group, plus its items in post order. An item whose lease ran
-- out still counts as claimed: the next take hands it on.
function M.group(group)
  local g = { total = 0, open = 0, claimed = 0, done = 0, failed = 0, cancelled = 0, items = {} }
  for _, r in ipairs(bb.work(queue(group))) do
    local it = view(r)
    local st = it.status == "expired" and "claimed" or it.status
    g.total = g.total + 1
    g[st] = (g[st] or 0) + 1
    g.items[#g.items + 1] = it
  end
  return g
end

-- Drop finished groups so a long session does not accumulate every plan's
-- history. Called by the executor once it has read a group's outcome.
function M.forget_group(group) bb.forget(queue(group)) end

function M.list()
  local out = {}
  for _, r in ipairs(bb.work(nil, M.PREFIX)) do out[#out + 1] = view(r) end
  return out
end

-- Empty the whole board, held items included (tests; a wedged board).
function M.reset()
  local seen = {}
  for _, r in ipairs(bb.work(nil, M.PREFIX)) do
    if not seen[r.queue] then seen[r.queue] = true; bb.forget(r.queue, true) end
  end
end

-- ---- the tools a model-driven worker uses ----------------------------------

local function current()
  return tostring((bog and bog.current_agent)
    or (bog and bog.session and bog.session.id)
    or "main")
end

M.tools = {
  take_work = {
    description = "Claim the next open work item from the shared board (the "
      .. "unordered subtasks of a running HTN plan, in this or another boggart "
      .. "process). Each item goes to exactly one worker. Do what it describes, "
      .. "then report with work_done or work_failed, passing the item's id. "
      .. "Returns '(no work)' when nothing is open.",
    input_schema = { type = "object",
      properties = { group = { type = "string", description = "only take from this group" } } },
    run = function(a)
      local it = M.take_work(current(), a.group)
      if not it then return "(no work)" end
      return string.format("work item %s [%s]: %s\n%s", it.id, it.group, it.title, it.description)
    end,
  },

  work_done = {
    description = "Report a claimed work item as done, with an optional result.",
    input_schema = { type = "object",
      properties = { id = { type = "string" }, result = { type = "string" } },
      required = { "id" } },
    run = function(a)
      local it, err = M.done(a.id, current(), a.result)
      if not it then return "Tool error: [validation_error] " .. err end
      return string.format("work item %s done", it.id)
    end,
  },

  work_failed = {
    description = "Report a claimed work item as failed, with the reason. The plan "
      .. "that posted it fails that step and replans.",
    input_schema = { type = "object",
      properties = { id = { type = "string" }, error = { type = "string" } },
      required = { "id" } },
    run = function(a)
      local it, err = M.fail(a.id, current(), a.error)
      if not it then return "Tool error: [validation_error] " .. err end
      return string.format("work item %s failed", it.id)
    end,
  },

  work_items = {
    description = "List the shared work board: every item, its group, status and holder.",
    input_schema = { type = "object", properties = {} },
    run = function()
      local all = M.list()
      if #all == 0 then return "(work board empty)" end
      local out = {}
      for _, it in ipairs(all) do
        out[#out + 1] = string.format("%-28s %-9s %-12s %s", it.id, it.status, it.owner or "-", it.title)
      end
      return table.concat(out, "\n")
    end,
  },
}

return M
