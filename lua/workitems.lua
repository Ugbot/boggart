-- workitems.lua -- the shared board of claimable work items: the open tasks of
-- an HTN plan that any idle worker may take (docs/runtime-plan.md §1).
--
-- The HTN executor (lua/htn.lua) posts an unordered method's subtasks here as
-- one group, then waits for the group to finish. Every worker -- the executor
-- itself, an in-process worker loop, or a model-driven agent through the
-- take_work / work_done / work_failed tools -- takes items one at a time, and a
-- take hands out each item to exactly one worker. That is the whole of the
-- parallelism story: unordered subtasks are just items, and workers race to
-- claim them.
--
-- It is a Lua table, so it is shared by every coroutine of one process (a
-- swarm's agents are coroutines of one Lua state), not across processes. A
-- claim is a lease: a worker that dies holding one does not freeze its item
-- forever, because an expired claim goes back to open on the next take.
local M = {}

M.LIMITS = { items = 4096, lease_s = 600 }

local items = {}    -- id -> item
local order = {}    -- ids in post order, so takes are first-posted-first-out
local next_id = 0

-- Injectable for tests that need to expire a lease without sleeping.
M.clock = os.time

local function live_count()
  local n = 0
  for _, it in pairs(items) do
    if it.status == "open" or it.status == "claimed" then n = n + 1 end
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
    local id = next_id
    items[id] = {
      id = id, group = group, status = "open",
      title = s.title or ("item " .. id), description = s.description or "",
      payload = s.payload, depends_on = s.depends_on or {},
      owner = nil, lease_until = nil, result = nil, error = nil,
    }
    order[#order + 1] = id
    ids[#ids + 1] = id
  end
  return ids
end

local function deps_done(it)
  for _, d in ipairs(it.depends_on) do
    local dep = items[d]
    if not dep or dep.status ~= "done" then return false end
  end
  return true
end

-- Take the first open item whose dependencies are done, optionally restricted
-- to one group. The claim is the caller's until done/fail or the lease runs out.
function M.take_work(worker, group)
  worker = tostring(worker or "main")
  local now = M.clock()
  for _, id in ipairs(order) do
    local it = items[id]
    if it and (group == nil or it.group == group) then
      if it.status == "claimed" and it.lease_until and it.lease_until < now then
        -- The holder went quiet past its lease; hand the item to someone alive.
        it.status, it.owner, it.lease_until = "open", nil, nil
      end
      if it.status == "open" and deps_done(it) then
        it.status, it.owner = "claimed", worker
        it.lease_until = now + M.LIMITS.lease_s
        return it
      end
    end
  end
  return nil
end

-- Only the holder may finish an item; a worker whose lease expired and was
-- re-handed must not overwrite the new holder's outcome.
local function finish(id, worker, status, field, value)
  local it = items[tonumber(id)]
  if not it then return nil, "no work item " .. tostring(id) end
  if it.status ~= "claimed" then
    return nil, string.format("work item %d is %s, not claimed", it.id, it.status)
  end
  if worker ~= nil and it.owner ~= tostring(worker) then
    return nil, string.format("work item %d is held by %s", it.id, tostring(it.owner))
  end
  it.status = status
  it[field] = value
  it.lease_until = nil
  return it
end

function M.done(id, worker, result) return finish(id, worker, "done", "result", result) end
function M.fail(id, worker, err) return finish(id, worker, "failed", "error", err or "failed") end

function M.get(id) return items[tonumber(id)] end

-- Cancel what nobody has started: a group whose parent already failed must not
-- keep handing out work. Claimed items run on; their outcome is ignored.
function M.cancel_group(group)
  for _, it in pairs(items) do
    if it.group == group and it.status == "open" then it.status = "cancelled" end
  end
end

-- Counts for one group, plus its items in post order.
function M.group(group)
  local g = { total = 0, open = 0, claimed = 0, done = 0, failed = 0, cancelled = 0, items = {} }
  for _, id in ipairs(order) do
    local it = items[id]
    if it and it.group == group then
      g.total = g.total + 1
      g[it.status] = g[it.status] + 1
      g.items[#g.items + 1] = it
    end
  end
  return g
end

-- Drop finished groups so a long session does not accumulate every plan's
-- history. Called by the executor once it has read a group's outcome.
function M.forget_group(group)
  local keep = {}
  for _, id in ipairs(order) do
    local it = items[id]
    if it and it.group == group and it.status ~= "claimed" then
      items[id] = nil
    elseif it then
      keep[#keep + 1] = id
    end
  end
  order = keep
end

function M.list()
  local out = {}
  for _, id in ipairs(order) do out[#out + 1] = items[id] end
  return out
end

function M.reset()
  items, order, next_id = {}, {}, 0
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
      .. "unordered subtasks of a running HTN plan). Each item goes to exactly one "
      .. "worker. Do what it describes, then report with work_done or work_failed. "
      .. "Returns '(no work)' when nothing is open.",
    input_schema = { type = "object",
      properties = { group = { type = "string", description = "only take from this group" } } },
    run = function(a)
      local it = M.take_work(current(), a.group)
      if not it then return "(no work)" end
      return string.format("work item %d [%s]: %s\n%s", it.id, it.group, it.title, it.description)
    end,
  },

  work_done = {
    description = "Report a claimed work item as done, with an optional result.",
    input_schema = { type = "object",
      properties = { id = { type = "integer" }, result = { type = "string" } },
      required = { "id" } },
    run = function(a)
      local it, err = M.done(a.id, current(), a.result)
      if not it then return "Tool error: [validation_error] " .. err end
      return string.format("work item %d done", it.id)
    end,
  },

  work_failed = {
    description = "Report a claimed work item as failed, with the reason. The plan "
      .. "that posted it fails that step and replans.",
    input_schema = { type = "object",
      properties = { id = { type = "integer" }, error = { type = "string" } },
      required = { "id" } },
    run = function(a)
      local it, err = M.fail(a.id, current(), a.error)
      if not it then return "Tool error: [validation_error] " .. err end
      return string.format("work item %d failed", it.id)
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
        out[#out + 1] = string.format("%4d %-10s %-9s %-12s %s", it.id, it.group,
          it.status, it.owner or "-", it.title)
      end
      return table.concat(out, "\n")
    end,
  },
}

return M
