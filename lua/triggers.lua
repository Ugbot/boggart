-- triggers.lua -- what starts work when nobody is typing.
--
-- boggart ran to quiescence and exited, so every turn began with a human. That
-- is the whole "autonomy" gap: a coding agent can live with it, and a process
-- that is supposed to notice an invoice, a push, or 9am cannot. This module is
-- the trigger source -- schedules and event bindings -- and it is Lua on
-- purpose, sitting on top of the two things that are not:
--
--   C   the uv loop (timers), and the inbound socket (src/lserve.c) that turns
--       a webhook into an event. Neither is expressible in Lua.
--   Lua when a schedule fires, what it means, what it runs, how it persists.
--       All of which people will want to change, so none of it is compiled in.
--
-- A trigger is { name, when, run, enabled }:
--   when = { every = 300 }               -- seconds
--   when = { at = "09:00" }              -- local clock, daily
--   when = { on = "hook:push" }          -- an event, including any webhook
--   run  = "a prompt to run"             -- or a function(ctx)
--   run  = { command = "review", ... }   -- `boggart review` or `boggart build`
--                                        -- on a signed GitHub delivery
--                                        -- (lua/triggerrun.lua)
--
-- and, for a prompt, where it runs (BMUX-214):
--   target = { thread = "t_..." }        -- posted into that thread (queued
--                                        -- behind a running turn)
--   target = { new_thread = { repo = "/abs/repo", title?, base?, model? } }
--                                        -- a fresh thread per firing
--   no target                            -- a thread-less session of the
--                                        -- trigger's own (made on first fire,
--                                        -- kept as t.sid), in the serve's home
--                                        -- directory: never whichever thread
--                                        -- was bound last
--
-- Firing publishes `trigger:fired` and then does the work. In `boggart serve`
-- that means a queued turn; anywhere else a handler can pick it up. The trigger
-- does not care which -- it names the occasion, not the consumer.
local M = {}

M.list = {}          -- name -> trigger
M.KV_KEY = "triggers"
local timer = nil
local bound = {}     -- name -> events handle, for `on` triggers
M.DELIVER_WAITING = 20
local delivering = {} -- trigger -> the firings waiting behind its running delivery

-- ---------------------------------------------------------------------------
-- persistence: the kv table, so a schedule survives a restart
-- ---------------------------------------------------------------------------

local function serialise()
  local out = {}
  for name, t in pairs(M.list) do
    -- a function body cannot be persisted; those live only for this process
    if type(t.run) == "string" or type(t.run) == "table" then
      out[#out + 1] = { name = name, when = t.when, run = t.run, enabled = t.enabled, authority_binding=t.authority_binding, restrictions=t.restrictions,
        target = t.target, sid = t.sid }
    end
  end
  return out
end

function M.save()
  local json = require "json"
  local okj, s = pcall(json.encode, serialise())
  if okj and bog.db then pcall(function() bog.store.kv_set(M.KV_KEY, s) end) end
  return okj
end

function M.load()
  if not bog.db then return 0 end
  local okv, raw = pcall(function() return bog.store.kv_get(M.KV_KEY) end)
  if not okv or type(raw) ~= "string" or raw == "" then return 0 end
  local json = require "json"
  local okj, list = pcall(json.decode, raw)
  if not okj or type(list) ~= "table" then return 0 end
  local n = 0
  for _, t in ipairs(list) do
    if type(t) == "table" and t.name then
      local opts = { enabled = t.enabled ~= false, quiet = true, authority_binding=t.authority_binding, restrictions=t.restrictions,
        target = t.target, sid = t.sid }
      if type(t.run) == "table" then
        -- one that no longer checks (an option this Boggart does not have)
        -- must not stop the serve from starting
        local oka, why = pcall(M.add, t.name, t.when, t.run, opts)
        if oka then n = n + 1
        else io.stderr:write("boggart: trigger " .. tostring(t.name) .. " not restored: " .. tostring(why) .. "\n") end
      else
        M.add(t.name, t.when, t.run, opts)
        n = n + 1
      end
    end
  end
  return n
end

-- ---------------------------------------------------------------------------
-- the table
-- ---------------------------------------------------------------------------

-- check_target(target) -> target | nil, why
function M.check_target(target)
  if target == nil then return nil end
  if type(target) ~= "table" then return nil, "`target` must be a table" end
  if target.thread ~= nil then
    if target.new_thread ~= nil then return nil, "`target` names one of thread or new_thread" end
    if type(target.thread) ~= "string" or not target.thread:match("^t_[2-7a-z]+$") or #target.thread > 40 then
      return nil, "target.thread must be a thread id"
    end
    return { thread = target.thread }
  end
  local nt = target.new_thread
  if type(nt) ~= "table" then return nil, "`target` needs thread or new_thread" end
  if type(nt.repo) ~= "string" or nt.repo:sub(1, 1) ~= "/" then
    return nil, "target.new_thread.repo must be an absolute path"
  end
  local out = { repo = nt.repo }
  for _, k in ipairs({ "title", "base", "model", "provider" }) do
    if nt[k] ~= nil then
      if type(nt[k]) ~= "string" then return nil, "target.new_thread." .. k .. " must be a string" end
      out[k] = nt[k]
    end
  end
  return { new_thread = out }
end

-- add(name, when, run, opts) -> trigger. opts.target: see the header.
function M.add(name, when, run, opts)
  opts = opts or {}
  if type(name) ~= "string" or name == "" then error("triggers.add: a trigger needs a name", 2) end
  if type(when) ~= "table" then error("triggers.add: `when` must be a table", 2) end
  local target, twhy = M.check_target(opts.target)
  if opts.target ~= nil and not target then error("triggers.add: " .. tostring(twhy), 2) end
  if type(run) == "table" then
    local spec, why = require("triggerrun").check(run, when)
    if target then spec, why = nil, "a command runs in run.repo and takes no `target`" end
    if not spec then error("triggers.add: " .. tostring(why), 2) end
    run = spec
  end
  M.remove(name, true)   -- replacing is the common case; do not stack handlers
  local t = {
    name = name, when = when, run = run,
    authority_binding=opts.authority_binding, restrictions=opts.restrictions,
    enabled = opts.enabled ~= false,
    fired = 0, last = nil, next_at = nil,
    target = target, sid = opts.sid,
  }
  if when.every then
    t.next_at = os.time() + math.max(1, math.floor(tonumber(when.every) or 60))
  elseif when.at then
    t.next_at = M.next_clock_time(when.at)
  elseif when.on then
    bound[name] = bog.events.on(when.on, function(_, data)
      M.fire(name, require("trigger_authority").propagate(data,{ event = when.on, data = data }))
    end, { desc = "trigger " .. name, source = "triggers.lua" })
  end
  M.list[name] = t
  if not opts.quiet then M.save() end
  return t
end

function M.remove(name, quiet)
  if bound[name] then bog.events.off(bound[name]); bound[name] = nil end
  local had = M.list[name]
  M.list[name] = nil
  if had and type(had.run) == "table" then require("triggerrun").stop(name, "the trigger was removed") end
  had = had ~= nil
  if had and not quiet then M.save() end
  return had
end

function M.enable(name, on)
  local t = M.list[name]
  if not t then return false end
  t.enabled = on ~= false
  if not t.enabled and type(t.run) == "table" then require("triggerrun").stop(name, "the trigger was turned off") end
  M.save()
  return true
end

-- Seconds-since-epoch of the next "HH:MM" in local time, today or tomorrow.
function M.next_clock_time(hhmm, now)
  local h, m = tostring(hhmm):match("^(%d%d?):(%d%d)$")
  if not h then return nil end
  now = now or os.time()
  local d = os.date("*t", now)
  local target = os.time({ year = d.year, month = d.month, day = d.day,
                           hour = tonumber(h), min = tonumber(m), sec = 0 })
  if target <= now then target = target + 24 * 3600 end
  return target
end

-- ---------------------------------------------------------------------------
-- firing
-- ---------------------------------------------------------------------------

function M.fire(name, ctx)
  local t = M.list[name]
  if not t or not t.enabled then return false end
  if t.authority_binding and not require("trigger_authority").available(t.authority_binding) then
    t.last_error="trigger_authority_unavailable"
    bog.events.emit("trigger:error",{name=name,error=t.last_error})
    return false
  end
  local ran
  if type(t.run) == "table" then
    -- a command for a GitHub delivery: most deliveries ask for nothing, and
    -- those are not firings
    local why, code
    ran, why, code = require("triggerrun").fire(t, ctx)
    if not ran then
      if code == "skipped" then t.last_skip = why
      else
        t.last_error = tostring(code) .. ": " .. tostring(why)
        bog.events.emit("trigger:error", { name = name, error = t.last_error })
      end
      return false, why
    end
  end
  t.last_error=nil
  t.fired = t.fired + 1
  t.last = os.time()
  bog.events.emit("trigger:fired", { name = name, when = t.when, at = t.last })
  if type(t.run) == "function" then
    local A=require("trigger_authority")
    local envelope={}
    if t.authority_binding then A.attach(envelope,t.authority_binding,t.restrictions) end
    local okr, err = pcall(function()
      return A.execute(envelope,function() return A.execute(ctx or {},t.run,ctx or {}) end)
    end)
    if not okr then
      t.last_error=tostring(err)
      bog.events.emit("trigger:error", { name = name, error = t.last_error })
    end
  elseif type(t.run) == "string" and t.run ~= "" then
    -- The same door a webhook or a human uses: queue a prompt. Nothing here
    -- runs a turn directly -- a timer callback is not a place to spend minutes.
    local A=require("trigger_authority")
    if t.target then
      -- into a thread (BMUX-214): the thread API queues the turn there,
      -- carrying the trigger's authority the way a plain job does
      local env = {}
      if t.authority_binding then A.attach(env,t.authority_binding,t.restrictions) end
      A.propagate(ctx or {},env)
      local decorate = A.bound(env) and function(job) A.propagate(env, job) end or nil
      local function settle(okd, res, code, why)
        if not okd or not res then
          t.last_error = okd and (tostring(code) .. ": " .. tostring(why)) or tostring(res)
          bog.events.emit("trigger:error", { name = name, error = t.last_error })
          return false
        end
        t.last_thread = res.thread_id
        bog.events.emit("trigger:delivered", { name = name, thread_id = res.thread_id, created = res.created })
        return true
      end
      -- In a serve the delivery runs in a background actor with its git off
      -- the loop (BMUX-237): a new_thread target makes a worktree, and a
      -- timer callback or the fire route must not hold the serve loop while
      -- git runs. Every git call there has its deadline (ship.run_git). The
      -- outcome is trigger:delivered or trigger:error and t.last_error.
      local sched = (bog and bog.sched) or package.loaded.sched
      local TA = package.loaded.threadapi
      if M.deliver_offloop and TA and TA._opened and sched and sched.add then
        -- One delivery of a trigger at a time (BMUX-314): a firing meanwhile
        -- waits its turn, at most DELIVER_WAITING of them, so an event that
        -- fires fast cannot open worktrees all at once or queue for ever.
        local line = delivering[t]
        if line and #line >= M.DELIVER_WAITING then
          t.last_error = "busy: " .. #line .. " deliveries of this trigger are waiting; this firing was dropped"
          bog.events.emit("trigger:error", { name = name, error = t.last_error })
          return false
        end
        local n = t.fired
        local function start()
          sched.add("triggers:deliver:" .. name .. ":" .. tostring(n), coroutine.create(function()
            -- removed, replaced or disabled while it waited: not delivered
            if M.list[name] == t and t.enabled then
              pcall(settle, pcall(require("ship").offloop, M.deliver, t, ctx, decorate))
            end
            local nxt = table.remove(delivering[t], 1)
            if nxt then nxt() else delivering[t] = nil end
          end), { background = true })
        end
        if line then line[#line + 1] = start
        else delivering[t] = {}; start() end
        return true
      end
      return settle(pcall(M.deliver, t, ctx, decorate))
    end
    -- no target: the trigger's own thread-less session, never the thread
    -- bound last (BMUX-214)
    local sid, swhy = M.session_for(t)
    if not sid then
      t.last_error = "trigger_no_session: " .. tostring(swhy)
      bog.events.emit("trigger:error", { name = name, error = t.last_error })
      return false
    end
    local event={ id = "trigger-" .. name .. "-" .. tostring(t.fired), text=t.run, source="trigger:"..name, sid = sid }
    if t.authority_binding then A.attach(event,t.authority_binding,t.restrictions) end
    A.propagate(ctx or {},event)
    bog.events.emit("serve:prompt",event)
  end
  return true
end

M.deliver_offloop = true

-- deliver(t, ctx) -> {thread_id, created?} | nil, code, why: a targeted
-- trigger's prompt through the thread API (lua/threadapi.lua trigger_prompt).
-- Replaceable in tests.
function M.deliver(t, ctx, decorate)
  local okt, TA = pcall(require, "threadapi")
  if not okt then return nil, "unavailable", tostring(TA) end
  return TA.trigger_prompt(t.target, t.run, "trigger:" .. t.name, decorate)
end

-- session_for(t) -> sid | nil, why: the trigger's thread-less session, made
-- on its first firing and kept (t.sid, persisted). A session that became a
-- thread's, or went away, is replaced.
function M.session_for(t)
  local store = bog and bog.store
  if not (store and store.sess_create and bog.db) then return nil, "no session store" end
  if t.sid ~= nil then
    local row = bog.db:query("SELECT id FROM sessions WHERE id=?", { t.sid })[1]
    local okts, TS = pcall(require, "threadstore")
    local owned = okts and TS.by_session(t.sid)
    if row and not owned then return t.sid end
  end
  local okc, sid = pcall(store.sess_create, "trigger: " .. t.name)
  if not okc or not sid then return nil, tostring(sid) end
  t.sid = sid
  M.save()
  return sid
end

-- One pass over the clock-driven triggers. Exposed (rather than hidden in the
-- timer) so a test can advance time without waiting for it.
function M.tick(now)
  now = now or os.time()
  local fired = 0
  for name, t in pairs(M.list) do
    if t.enabled and t.next_at and now >= t.next_at then
      if t.when.every then
        t.next_at = now + math.max(1, math.floor(tonumber(t.when.every) or 60))
      elseif t.when.at then
        t.next_at = M.next_clock_time(t.when.at, now)
      end
      if M.fire(name, { scheduled = true }) then fired = fired + 1 end
    end
  end
  if M.workflows then fired=fired+M.workflows:tick(now) end
  return fired
end

-- ---------------------------------------------------------------------------
-- the clock
-- ---------------------------------------------------------------------------

-- start() puts one uv timer on the loop. One, not one per trigger: a hundred
-- schedules should not be a hundred handles, and a second of resolution is
-- plenty for anything a person writes a schedule for.
function M.start()
  if timer then return timer end
  if package.loaded.triggerrun then package.loaded.triggerrun.stopping = nil end
  local uv = require("uv")
  timer = uv.new_timer()
  uv.timer_start(timer, 1000, 1000, function() M.tick() end)
  uv.unref(timer)   -- never hold the process open by itself
  return timer
end

function M.stop()
  if package.loaded.triggerrun then package.loaded.triggerrun.stop() end
  if not timer then return false end
  local uv = require("uv")
  pcall(uv.timer_stop, timer)
  pcall(uv.close, timer)
  timer = nil
  return true
end

function M.status()
  local out = {}
  for name, t in pairs(M.list) do
    local command = type(t.run) == "table" and t.run or nil
    out[#out + 1] = {
      name = name, when = t.when, enabled = t.enabled, fired = t.fired,
      last = t.last, next_at = t.next_at, error=t.last_error,
      target = t.target, sid = t.sid, last_thread = t.last_thread,
      available=not t.authority_binding or require("trigger_authority").available(t.authority_binding),
      run = command and require("triggerrun").describe(command) or type(t.run) == "string" and t.run or "<function>",
      command = command, last_skip = t.last_skip, runs = command and require("triggerrun").list(name) or nil,
    }
  end
  table.sort(out, function(a, b) return a.name < b.name end)
  return out
end

-- Host configuration reconstructs trusted bindings; persisted rows alone grant nothing.
function M.configure_workflows(opts)
  M.workflows=require("workflow_triggers").open(opts or {db=bog.db})
  return M.workflows
end
function M.bind(spec)
  if not M.workflows then M.configure_workflows{db=bog.db} end
  return M.workflows:bind(spec)
end
function M.run(name,origin,occurrence)
  if not M.workflows then return nil,{code="trigger_binding_unavailable"} end
  return M.workflows:run(name,origin,occurrence)
end
return M
