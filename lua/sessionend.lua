-- sessionend.lua -- the one place a session is declared over (BBONE-193).
--
-- Work that belongs at the end of a conversation (flushing pending graph
-- promotions, exporting a session, closing a remote handle) had no call site:
-- the process simply returned. An extension registers a finisher here and the
-- core calls it once per session, at whichever end the session reaches:
--
--   reason "headless"   a headless, oneshot or json run finished its turn
--   reason "tui"        the full-screen TUI exited
--   reason "repl"       the scrolling REPL exited (EOF or /exit)
--   reason "thread_archived" | "thread_removed" | "thread_landed"
--                       a serve thread closed; its session ends with it
--   reason "new"        /new (REPL, TUI, studio) or the studio's "New chat"
--                       left the conversation for a fresh one
--   reason "switch"     /resume or the studio's session picker opened another
--                       session; the one left behind ends
--   reason "studio"     the studio app quit
--
--   sessionend.register(name, fn)  fn(session_id, reason) -> any; replaces a
--                                  finisher of the same name, keeps its place
--   sessionend.unregister(name)
--   sessionend.finish(id, reason)  run every finisher, then emit session:end;
--                                  returns { [name] = result | {error=} }, or
--                                  nil, why when there is nothing to end
--   sessionend.reopen(id)          the session continues (resumed, unarchived),
--                                  so its next end runs the finishers again
--   sessionend.leave(reason)       finish the current session, if it has a row
--   sessionend.switch(id, open)    open(id) another session; when it opened and
--                                  the current one changed, the old one ends
--
-- Finishers are not event handlers on purpose: an event handler must not block
-- or yield, and a finisher's job is usually I/O. They run in the caller, each
-- under pcall, so one failing finisher neither stops the others nor the exit.
-- session:end is emitted afterwards for observers that only need to know.
local M = {}

-- On bog, like events' registrations, so /reload keeps what extensions
-- registered and which sessions already ended.
local state = bog.__sessionend
if not state then
  state = { finishers = {}, ended = {} }
  bog.__sessionend = state
end

function M.register(name, fn)
  if type(name) ~= "string" or name == "" then error("sessionend.register: name must be a string", 2) end
  if type(fn) ~= "function" then error("sessionend.register: fn must be a function", 2) end
  for _, f in ipairs(state.finishers) do
    if f.name == name then f.fn = fn; return end
  end
  state.finishers[#state.finishers + 1] = { name = name, fn = fn }
end

function M.unregister(name)
  for i, f in ipairs(state.finishers) do
    if f.name == name then table.remove(state.finishers, i); return true end
  end
  return false
end

function M.list()
  local out = {}
  for _, f in ipairs(state.finishers) do out[#out + 1] = f.name end
  return out
end

function M.ended(id) return id ~= nil and state.ended[id] == true end

function M.reopen(id)
  if id ~= nil then state.ended[id] = nil end
end

function M.finish(id, reason)
  -- A session that never ran a turn has no row and nothing to flush.
  if id == nil then return nil, "no session" end
  if state.ended[id] then return nil, "already ended" end
  state.ended[id] = true
  local results = {}
  -- A copy: a finisher may unregister itself.
  local list = {}
  for i, f in ipairs(state.finishers) do list[i] = f end
  -- drive: at a process exit this runs on the main thread, where a finisher
  -- doing I/O (which yields to the scheduler) would otherwise abort with
  -- "attempt to yield across a C-call boundary". Inside an actor it calls through.
  local sched = bog.sched or require("sched")
  for _, f in ipairs(list) do
    local ok, r = pcall(sched.drive, function() return f.fn(id, reason) end)
    if ok then
      results[f.name] = r == nil and true or r
    else
      results[f.name] = { error = tostring(r) }
      if bog.log then bog.log("sessionend: " .. f.name .. " failed for session " .. tostring(id) .. ": " .. tostring(r)) end
    end
  end
  if bog.events then pcall(bog.events.emit, "session:end", { id = id, reason = reason }) end
  return results
end

-- The session the process is talking in, if it has a row.
function M.current_id()
  local S = bog.active_session and bog.active_session() or bog.session
  return S and S.id
end

-- A person leaving the conversation in front of them (/new, quitting the
-- studio). Called before the session is replaced, while current_id still
-- names it.
function M.leave(reason)
  local out, why = M.finish(M.current_id(), reason)
  if reason == "new" then require("threadmode").hold_session(nil) end
  return out, why
end

-- Opening another session ends the one left behind, but only once the open
-- worked: a mistyped /resume id must not end the conversation still on screen.
-- Not hooked into bog.resume_session itself, because serve swaps the process
-- session between threads for every turn and those sessions are not over.
function M.switch(to_id, open)
  local from = M.current_id()
  local opened = open(to_id)
  -- a thread's session keeps the thread's sandbox (lua/threadmode.lua)
  if opened then require("threadmode").hold_session(to_id) end
  if opened and from ~= nil and from ~= M.current_id() then M.finish(from, "switch") end
  return opened
end

-- Serve threads: archiving, removing or landing a thread ends its session.
-- The finishers run as a background actor, not in the route handler that
-- emitted the event: a handler must not block, and the HTTP answer should not
-- wait on a flush.
local CLOSE = { ["thread:archived"] = "thread_archived", ["thread:removed"] = "thread_removed",
                ["thread:landed"] = "thread_landed" }

local function thread_session(tid)
  local ok, row = pcall(function() return require("threadstore").get(tid) end)
  return ok and row and row.session_id or nil
end

function M.install()
  if state.installed or not bog.events then return end
  state.installed = true
  bog.events.on("thread:*", function(name, d)
    local reason = CLOSE[name]
    if name == "thread:unarchived" then
      M.reopen(thread_session(d and d.thread_id))
      return
    end
    if not reason then return end
    local sid = thread_session(d and d.thread_id)
    if sid == nil or state.ended[sid] then return end
    local sched = bog.sched or require("sched")
    sched.add("sessionend:" .. tostring(sid), coroutine.create(function()
      M.finish(sid, reason)
    end), { background = true })
  end, { desc = "end a serve thread's session when the thread closes", source = "core" })
  bog.events.on("session:resumed", function(_, d) M.reopen(d and d.id) end,
    { desc = "a resumed session can end again", source = "core" })
end

return M
