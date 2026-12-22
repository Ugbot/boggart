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
-- owner(agent) -> the owner string a take by `agent` in this process records,
-- so a caller that kept only an item's id can still finish it.
M.owner = worker_id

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
local notify
function M.put(key, value, opts)
  assert(type(key) == "string" and key ~= "", "bb.put: key must be a non-empty string")
  opts = opts or {}
  local v, cur = store():bb_put(key, enc(value), opts.expect, tostring(opts.writer or M.current()), M.now())
  if v then notify(key) end
  return v, cur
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

-- cursor() -> the latest change seq: changes(cursor()) is what happens next.
function M.cursor() return store():bb_seq() end

-- ---- watch -------------------------------------------------------------------
-- watch(prefix, fn, opts) -> handle; handle:stop() ends it.
-- fn(rows) is called with each batch of changes under `prefix` (rows as
-- bb.changes returns them) made after the watch started, in change order.
-- Writes through this process's bb.put reach watchers before put returns, so
-- an in-process reader never polls. Other processes' writes have no way to
-- signal this one, so one shared timer (opts.interval_ms, the smallest asked
-- for wins) reads the change log while any watch is open; it is unref'd so a
-- watch alone never keeps the loop, and so the process, alive.
-- opts.since: start from that cursor instead of now (replay what was missed).
M.WATCH_MS = 250
local watches, nwatches = {}, 0
local timer, timer_ms

local function deliver(w)
  -- A callback that writes under its own prefix would re-enter here; the outer
  -- call's loop picks those rows up, so the inner call need do nothing.
  if w.busy or w.stopped then return end
  w.busy = true
  while not w.stopped do
    local rows, cur = M.changes(w.cursor, w.prefix)
    if #rows == 0 then break end
    w.cursor = cur
    local ok, err = pcall(w.fn, rows)
    if not ok then
      w.errors = (w.errors or 0) + 1
      w.last_error = tostring(err)
    end
  end
  w.busy = false
end

function M.poll_watches()
  local list = {}
  for w in pairs(watches) do list[#list + 1] = w end
  for _, w in ipairs(list) do deliver(w) end
end

local function stop_timer()
  if timer then
    local uv = require("uv")
    pcall(uv.timer_stop, timer)
    pcall(uv.close, timer)
    timer, timer_ms = nil, nil
  end
end

local function arm_timer(ms)
  local okuv, uv = pcall(require, "uv")
  if not okuv or not uv.new_timer then return end
  if timer and timer_ms <= ms then return end
  stop_timer()
  timer, timer_ms = uv.new_timer(), ms
  uv.timer_start(timer, ms, ms, function()
    local ok, err = pcall(M.poll_watches)
    if not ok and bog and bog.log then pcall(bog.log, "bb.watch: " .. tostring(err)) end
  end)
  if uv.unref then pcall(uv.unref, timer) end
end

function M.watch(prefix, fn, opts)
  assert(type(fn) == "function", "bb.watch: fn must be a function")
  opts = opts or {}
  local w = { prefix = prefix, fn = fn, cursor = opts.since or M.cursor() }
  function w:stop()
    if self.stopped then return end
    self.stopped = true
    watches[self] = nil
    nwatches = nwatches - 1
    if nwatches == 0 then stop_timer() end
  end
  watches[w] = true
  nwatches = nwatches + 1
  arm_timer(opts.interval_ms or M.WATCH_MS)
  return w
end

notify = function(key)
  if nwatches == 0 then return end
  for w in pairs(watches) do
    if w.prefix == nil or key:sub(1, #w.prefix) == w.prefix then deliver(w) end
  end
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
-- opts.prefix: take from any queue whose name starts with it.
function M.take_work(opts)
  opts = opts or {}
  local r = store():work_take(worker_id(opts.agent), opts.ttl or M.WORK_TTL_S, opts.queue, M.now(), opts.prefix)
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

-- give_back(item) -> true | nil: hand a taken item back untouched, for a taker
-- that finds it cannot do it. It is open again at once (no lease to wait out).
function M.give_back(it)
  return store():work_fail(it.id, it.owner, nil, true, M.now())
end

-- cancel(queue) -> n: no more takes of the queue's open items.
function M.cancel(queue) return store():work_cancel(queue, M.now()) end

-- forget(queue, all) -> n: delete the queue's items; held ones stay unless all.
function M.forget(queue, all) return store():work_forget(queue, all and true or false) end

function M.work_get(id) return item(store():work_get(tostring(id))) end

-- work(queue) -> every item; a claimed item whose lease ran out shows
-- status "expired", since the next take will hand it on.
function M.work(queue, prefix)
  local rows = store():work_list(queue, prefix)
  local t = M.now()
  for _, r in ipairs(rows) do
    item(r)
    if r.status == "claimed" and r.lease_until <= t then r.status = "expired" end
  end
  return rows
end

-- ---- the coordination view ---------------------------------------------------

local LIVE = { open = true, claimed = true, expired = true }

-- board() -> { claims = {...}, queues = {...} }: who holds what and which work
-- is waiting, in one read, for a view to draw (Studio's Fleet workspace). One
-- claim row per holder, so a shared read claim shows every reader with its own
-- intent and lease. Queues with live items (open or held) come first, each
-- with its counts and the items someone holds; a queue that is only history
-- (done, failed, cancelled) follows, so the work in flight is never pushed
-- off the bottom of a short pane by finished plans.
function M.board()
  local t = M.now()
  local out = { claims = {}, queues = {} }
  for _, c in ipairs(claims.list()) do
    for _, h in ipairs(c.holders) do
      out.claims[#out.claims + 1] = {
        resource = c.path, holder = h.holder, mode = h.mode, intent = h.intent,
        ticket = h.ticket, pid = h.pid,
        -- lease_until 0 is "no expiry" (an attached claim's process renews it)
        ttl_left = (h.lease_until or 0) > 0 and math.max(0, h.lease_until - claims.now()) or nil,
      }
    end
  end
  local by = {}
  for _, r in ipairs(M.work()) do
    local q = by[r.queue]
    if not q then
      q = { queue = r.queue, open = 0, claimed = 0, expired = 0, done = 0, failed = 0,
            cancelled = 0, total = 0, live = 0, held = {} }
      by[r.queue] = q
      out.queues[#out.queues + 1] = q
    end
    q.total = q.total + 1
    q[r.status] = (q[r.status] or 0) + 1
    if LIVE[r.status] then q.live = q.live + 1 end
    if r.status == "claimed" or r.status == "expired" then
      local p = r.payload
      q.held[#q.held + 1] = {
        id = r.id, owner = r.owner, attempts = r.attempts, status = r.status,
        title = type(p) == "table" and type(p.title) == "string" and p.title or r.id,
        lease_left = math.max(0, (r.lease_until or 0) - t),
      }
    end
  end
  -- stable: a queue keeps its place among its peers from one frame to the next
  local order = {}
  for i, q in ipairs(out.queues) do order[q] = i end
  table.sort(out.queues, function(a, b)
    if (a.live > 0) ~= (b.live > 0) then return a.live > 0 end
    return order[a] < order[b]
  end)
  return out
end

-- ---- the tools a model is offered -------------------------------------------
-- Facts only: claims have their own tools (claim/release/claims, lua/claims.lua)
-- and work items theirs (take_work/work_done/..., lua/workitems.lua). A model
-- cannot hold a watch open across turns, so bb_changes is its watch: it hands
-- back a cursor to pass next time.

local function show(v)
  if v == nil then return "(none)" end
  if type(v) == "string" then return v end
  local ok, s = pcall(json.encode, v)
  return ok and s or tostring(v)
end

local MAX_ROWS = 200

M.tools = {
  bb_get = {
    description = "Read a fact from the shared blackboard (seen by every agent and "
      .. "boggart process on this machine). Returns its value and version; pass "
      .. "that version as 'expect' to bb_put to update it without clobbering a "
      .. "concurrent writer.",
    input_schema = { type = "object",
      properties = { key = { type = "string" } }, required = { "key" } },
    run = function(a)
      if type(a.key) ~= "string" or a.key == "" then
        return "Tool error: [validation_error] key must be a non-empty string"
      end
      local v, ver, writer = M.get(a.key)
      if ver == 0 then return string.format("%s: (no such fact) version 0", a.key) end
      return string.format("%s = %s\nversion %d%s", a.key, show(v), ver,
        writer and writer ~= "" and (", written by " .. writer) or "")
    end,
  },

  bb_put = {
    description = "Write a fact to the shared blackboard. 'value' is any JSON value; "
      .. "omit it to delete the fact. With 'expect' (the version you read; 0 = must "
      .. "not exist yet) the write is a compare-and-set and is refused if someone "
      .. "else wrote first: re-read with bb_get and decide again.",
    input_schema = { type = "object",
      properties = {
        key = { type = "string" },
        value = { description = "any JSON value; omit to delete" },
        expect = { type = "integer", description = "the version you read" },
      }, required = { "key" } },
    run = function(a)
      if type(a.key) ~= "string" or a.key == "" then
        return "Tool error: [validation_error] key must be a non-empty string"
      end
      local v, cur = M.put(a.key, a.value, { expect = a.expect })
      if not v then
        return string.format("Tool error: [conflict] %s is at version %d, not %d; re-read it with bb_get",
          a.key, cur or 0, a.expect or 0)
      end
      return string.format("%s %s, now version %d", a.key, a.value == nil and "deleted" or "written", v)
    end,
  },

  bb_facts = {
    description = "List the live facts on the shared blackboard under a key prefix "
      .. "(all facts when no prefix), with their versions.",
    input_schema = { type = "object",
      properties = { prefix = { type = "string" } } },
    run = function(a)
      local rows = M.facts(a.prefix)
      if #rows == 0 then return "(no facts)" end
      local out = {}
      for i, r in ipairs(rows) do
        if i > MAX_ROWS then
          out[#out + 1] = string.format("... %d more; narrow the prefix", #rows - MAX_ROWS)
          break
        end
        out[#out + 1] = string.format("%s = %s  (v%d)", r.key, show(r.value), r.version)
      end
      return table.concat(out, "\n")
    end,
  },

  bb_changes = {
    description = "What changed on the shared blackboard since a cursor: writes and "
      .. "deletes in order, and the cursor to pass next time. Start with since=0, "
      .. "or omit it to get only the current cursor.",
    input_schema = { type = "object",
      properties = { since = { type = "integer" }, prefix = { type = "string" } } },
    run = function(a)
      if a.since == nil then return "cursor " .. M.cursor() end
      local rows, cur = M.changes(a.since, a.prefix, MAX_ROWS)
      local out = {}
      for _, r in ipairs(rows) do
        out[#out + 1] = string.format("%s %s  (v%d by %s)", r.key,
          r.deleted and "deleted" or ("= " .. show(r.value)), r.version, r.writer or "?")
      end
      out[#out + 1] = "cursor " .. cur .. (#rows == MAX_ROWS and " (more: call again)" or "")
      return table.concat(out, "\n")
    end,
  },
}

return M
