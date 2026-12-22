-- bb.lua -- the shared blackboard (docs/runtime-plan.md §1): the coordination
-- state every agent reads and writes, in every thread and every boggart
-- process on the machine. Three kinds of entry:
--
--   facts       key -> value, versioned. bb.put with opts.expect is a
--               compare-and-set: a write against a stale version is refused
--               and told the version that won, so the writer re-reads instead
--               of clobbering.
--   claims      resource -> {holder, mode, ttl, intent}: lua/claims.lua's
--               store-backed claims (BSWARM-53). A claim with a ttl is a lease
--               that expires unless renewed by claiming again, so a crashed
--               agent cannot freeze a resource.
--   work items  open tasks with dependencies. bb.take_work hands each ready
--               item to exactly one taker; a taker that dies loses it when its
--               lease runs out, and its late result is then refused.
--
-- The storage and every atomic step are C (src/lbb.c, on bog.repo); this file
-- is the Lua surface: value encoding, who the caller is, defaults. Values are
-- any JSON-encodable Lua value. lua/blackboard.lua is something else: one
-- agent's private boolean beliefs for the GOAP planner.
local json = require("json")
local claims = require("claims")

local M = {}

M.WORK_TTL_S = 300   -- a taken item's lease; renew with bb.renew for long work

-- Seconds. Replaceable so a test can step past a lease without sleeping.
M.now = os.time

-- Before the store is open (a bare --eval script) a private in-memory database
-- stands in, as for claims: the board is then process-local.
local repo_lib = repo
local private, private_repo
local function store()
  if bog and bog.repo then return bog.repo end
  if not private then
    private = assert(db.open(":memory:"))
    private_repo = repo_lib.sqlite(private)
  end
  return private_repo
end

-- The caller as a writer/holder name: the agent (claims.current), and for work
-- items also the process, since two processes both have a "main" agent and the
-- owner is what makes a late done() from a dead taker distinguishable.
function M.current() return claims.current() end
local function worker_id(agent)
  return tostring(agent or M.current()) .. "@" .. tostring(sys.pid())
end

local function enc(v)
  if v == nil then return nil end
  return json.encode(v)
end
local function dec(s)
  if s == nil then return nil end
  local ok, v = pcall(json.decode, s)
  if ok then return v end
  return s
end

-- ---- facts ------------------------------------------------------------------

-- put(key, value, opts) -> version | nil, current_version
-- opts.expect: the version the caller read (0 = must not exist yet); without
-- it the write is unconditional. value nil deletes (the version still moves on).
function M.put(key, value, opts)
  assert(type(key) == "string" and key ~= "", "bb.put: key must be a non-empty string")
  opts = opts or {}
  return store():bb_put(key, enc(value), opts.expect, tostring(opts.writer or M.current()), M.now())
end
M.post = M.put

-- get(key) -> value | nil, version, writer, updated
function M.get(key)
  local v, ver, writer, updated = store():bb_get(key)
  return dec(v), ver, writer, updated
end

function M.del(key, opts) return M.put(key, nil, opts) end

-- update(key, fn, tries) -> new_value, version | nil, "contended"
-- Read-modify-write under CAS: fn(old) returns the new value; retried when
-- another writer got in between.
function M.update(key, fn, tries)
  for _ = 1, tries or 50 do
    local old, ver = M.get(key)
    local new = fn(old)
    local v = M.put(key, new, { expect = ver })
    if v then return new, v end
  end
  return nil, "contended"
end

-- facts(prefix) -> { {key, value, version, writer, updated} } (live facts)
function M.facts(prefix)
  local rows = store():bb_list(prefix)
  for _, r in ipairs(rows) do r.value = dec(r.value) end
  return rows
end

-- changes(since, prefix, limit) -> rows, cursor: what changed after `since`
-- (deletions have no value). Poll with the returned cursor to watch.
function M.changes(since, prefix, limit)
  local rows, last = store():bb_changes(since or 0, prefix, limit)
  for _, r in ipairs(rows) do r.value = dec(r.value); r.deleted = r.value == nil end
  return rows, last
end

-- ---- claims (lua/claims.lua) -------------------------------------------------

-- claim(resource, mode, ttl, intent, holder) -> claim | nil, held_by
-- mode "write" (default) is exclusive, "read" shared. With a ttl the claim is
-- a lease of that many seconds that outlives this process and expires unless
-- claimed again; without one it lives as long as this process (renewed on use).
function M.claim(res, mode, ttl, intent, holder)
  holder = tostring(holder or M.current())
  mode = mode == "read" and "read" or "write"
  local opts = { intent = intent }
  if ttl then opts.detached, opts.lease = true, math.max(1, math.floor(ttl)) end
  local ok, held = claims.claim(res, mode, holder, opts)
  if not ok then return nil, held end
  return { resource = res, mode = mode, holder = holder, ttl = ttl, intent = intent }
end

-- release(claim | resource, holder)
function M.release(c, holder)
  local res = type(c) == "table" and c.resource or c
  holder = tostring((type(c) == "table" and c.holder) or holder or M.current())
  claims.release(res, holder)
  claims.release(res, holder, { detached = true })
end

-- claims(filter) -> the coordination view: every live claim, any process.
function M.claims(filter) return claims.list(filter) end

-- ---- work items --------------------------------------------------------------

local seq = 0
-- add_work(id, payload, opts) -> id | nil, "exists"
-- opts: queue (a plan or pool name), priority (higher first), deps (ids that
-- must be done first). id nil makes one up.
function M.add_work(id, payload, opts)
  opts = opts or {}
  if id == nil then
    seq = seq + 1
    id = string.format("w-%d-%d-%d", M.now(), sys.pid(), seq)
  end
  local ok, why = store():work_add(tostring(id), enc(payload), opts.queue, opts.priority, opts.deps, M.now())
  if not ok then return nil, why end
  return tostring(id)
end

local function item(r)
  if not r then return nil end
  r.payload = dec(r.payload)
  r.result = dec(r.result)
  return r
end

-- take_work(opts) -> item | nil: the highest-priority ready item, now ours
-- until item.lease_until. opts: queue, ttl, agent.
function M.take_work(opts)
  opts = opts or {}
  local r = store():work_take(worker_id(opts.agent), opts.ttl or M.WORK_TTL_S, opts.queue, M.now())
  return item(r)
end

-- done(item, result) -> true | nil: nil when the item is no longer ours (the
-- lease ran out and someone else took it), so the result is not recorded twice.
function M.done(it, result)
  return store():work_done(it.id, it.owner, enc(result), M.now())
end

-- fail(item, why, opts) -> true | nil; opts.retry puts it back as open.
function M.fail(it, why, opts)
  return store():work_fail(it.id, it.owner, enc(why), opts and opts.retry or false, M.now())
end

-- renew(item, ttl) -> lease_until | nil
function M.renew(it, ttl)
  local u = store():work_renew(it.id, it.owner, ttl or M.WORK_TTL_S, M.now())
  if u then it.lease_until = u end
  return u
end

function M.work_get(id) return item(store():work_get(tostring(id))) end

-- work(queue) -> every item; a claimed item whose lease ran out shows
-- status "expired", since the next take will hand it on.
function M.work(queue)
  local rows = store():work_list(queue)
  local t = M.now()
  for _, r in ipairs(rows) do
    item(r)
    if r.status == "claimed" and r.lease_until <= t then r.status = "expired" end
  end
  return rows
end

return M
