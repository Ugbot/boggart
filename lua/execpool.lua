-- execpool.lua -- the executor process pool for code-mode programs (BBONE-120)
-- and for tools that say they are CPU-bound (`cpu = true`, BSWARM-104).
--
-- A code-mode program (an `exec` run, lua/mcpcode.lua) is model-written code
-- run for an MCP client. In the server process its budgets bound it, but a
-- hole in the sandbox, an allocator bug or a native crash would cost the
-- whole harness: every other run, the store connection, the session. So the
-- program runs in a child, `boggart exec-worker` (lua/execworker.lua), and
-- this process keeps everything with authority:
--
--   * every crossing the program makes (tools.call, sys.*, tools.search, ...)
--     comes back here as a frame and is admitted here, under the run's
--     authority (the code-mode floor and the headless rules) and charged to
--     the run's budgets (lua/tools.lua pooled_lua). The worker holds none.
--   * the run's wall-clock deadline is kept here: a run stopped for any
--     reason (timeout, cancel, end_task, server shutdown) has its scheduler
--     actor killed, and sched's kill hook kills the worker it was using. A
--     program spinning in C, or ignoring its own budget, dies with it.
--   * a worker that dies, sends a broken frame or is killed is replaced, not
--     reused; a worker that finished cleanly goes back to the pool.
--
-- Workers talk over their stdin/stdout with u32-framed values
-- (lua/execwire.lua). A worker reads its stdin blocking, so when this process
-- goes away its next read is EOF and it exits: no worker outlives its parent
-- by more than the program it is running, and that is bounded by the
-- program's own instruction, memory and running-time budgets.
--
-- A CPU-bound tool's body runs here for another reason: every agent shares the
-- one Lua thread, and a body that computes for 200 ms on it holds all of them
-- (docs/research/2026-12-22-lua-thread-stalls.md). The bodies computing at
-- once are bounded by M.cpu_slots(), below the core count, so they cannot
-- starve that thread either; past it a call waits its turn. A call holds no
-- slot while one of its own crossings is answered: it computes nothing then,
-- and a tool that calls another CPU-bound tool cannot wait for itself.
--
--   M.run({ code=, timeout_ms= }, admit) -> text | nil, why
--     admit(msg) -> reply: called for each crossing, on the calling coroutine
--     (it may yield, like any tool call).
--     spec.on_print(text): what the program prints, as it arrives (the first
--     64 KB; the returned text has all of it).
--   M.run({ tool=, body=, args=, limit_ms= }, admit) -> { value = } | nil, why, code
--     one call of a tool's body, under a slot. limit_ms: how long it may go
--     without answering before its worker is killed (code "timeout").
--   M.stats() -> { live, idle, busy, spawned, killed, max, cpu = { slots, busy, waiting } }
--   M.shutdown()  close every worker (an idle one exits on EOF, others are killed)
local wire = require("execwire")
local M = {}

M.MAX_WORKERS = tonumber(os.getenv("BOGGART_EXEC_POOL_MAX") or "") or 16
M.WARM = 1               -- idle workers kept ready once the pool is in use
M.BOOT_MS = 60000        -- a worker that is not ready by then is killed
M.MAX_RUNS = 64          -- runs one worker serves before it is retired
M.CPU_WORKERS = math.tointeger(tonumber(os.getenv("BOGGART_CPU_WORKERS") or "")) or 4

local workers = {}       -- every live worker
local owned = {}         -- scheduler actor id -> { [worker] = true }
local counts = { spawned = 0, killed = 0 }
local hooked = false

local function uv() return require("uv") end

-- For a host that cannot start children: BOGGART_EXEC_POOL=0 runs programs and
-- tool bodies in this process.
function M.enabled()
  local v = os.getenv("BOGGART_EXEC_POOL")
  return not (v == "0" or v == "off" or v == "false")
end

-- ---- slots for CPU-bound tools ------------------------------------------------
-- How many bodies may compute at once: what is configured, and always a core
-- left for the Lua thread.
function M.cpu_slots()
  local u = uv()
  local cores = u.available_parallelism and u.available_parallelism() or #(u.cpu_info() or {})
  return math.max(1, math.min(M.CPU_WORKERS, cores - 1, M.MAX_WORKERS))
end

local held = {}          -- slot -> true: { owner = scheduler actor id }
local waiting = {}       -- slots asked for, longest wait first (each is one parked call)

local function count_held()
  local n = 0
  for _ in pairs(held) do n = n + 1 end
  return n
end

-- give up a slot, or the wait for one
local function leave(slot)
  if not held[slot] then
    for i, s in ipairs(waiting) do if s == slot then table.remove(waiting, i); return end end
    return
  end
  held[slot] = nil
  while waiting[1] and count_held() < M.cpu_slots() do
    local w = table.remove(waiting, 1)
    held[w] = true
    w.decision = true -- wakes the call parked on it
  end
end

local function enter(slot)
  if count_held() < M.cpu_slots() then held[slot] = true; return end
  slot.decision = nil
  waiting[#waiting + 1] = slot
  while not slot.decision do coroutine.yield("block", slot) end
end

-- what a killed actor held or was waiting for: its coroutine is not unwound
local function leave_all(owner)
  local mine = {}
  for _, s in ipairs(waiting) do if s.owner == owner then mine[#mine + 1] = s end end
  for s in pairs(held) do if s.owner == owner then mine[#mine + 1] = s end end
  for _, s in ipairs(mine) do leave(s) end
end

local function exe()
  return os.getenv("BOGGART_EXEC_WORKER") or uv().exepath()
end

local function drop(w)
  for i, x in ipairs(workers) do
    if x == w then table.remove(workers, i); break end
  end
  if w.owner and owned[w.owner] then
    owned[w.owner][w] = nil
    if next(owned[w.owner]) == nil then owned[w.owner] = nil end
  end
  w.owner = nil
end

-- Kill a worker and close its handles. It is never reused.
local function kill(w, why)
  if w.dead then return end
  w.dead = why or "killed"
  counts.killed = counts.killed + 1
  drop(w)
  if w.proc and not w.exited then pcall(w.proc.kill, w.proc, "sigkill") end
  for _, h in ipairs({ w.stdin, w.stdout, w.stderr }) do
    if h and not h:is_closing() then pcall(h.close, h) end
  end
end
M.kill = kill

local function send(w, msg)
  if w.dead then return false, "worker is gone (" .. w.dead .. ")" end
  local f, why = wire.frame(msg)
  if not f then
    -- what the program asked for cannot cross (a function in a result): it
    -- gets an error in its place, and the worker stays in step
    f = wire.frame({ t = "reply", err = { code = "runtime_error", retryable = false,
      message = "the result could not be sent to the program: " .. tostring(why) } })
  end
  w.stdin:write(f)
  return true
end

local function died_why(w)
  if w.exited then
    if w.exit_signal and w.exit_signal ~= 0 then return "worker died (signal " .. w.exit_signal .. ")" end
    return "worker exited (code " .. tostring(w.exit_code) .. ")"
  end
  return "worker " .. tostring(w.dead or "gone")
end

-- The next frame from `w`, or nil and why when it died or broke. Parks the
-- calling actor on the child ("proc") so the loop keeps turning; off a
-- coroutine it turns the loop itself. until_ms: give up then (nil: never;
-- the run's own deadline is kept by its owner, which kills the worker).
local function await(w, until_ms)
  local u = uv()
  local timer
  while true do
    local msg, rest = wire.take(w.buf)
    if msg == false then
      if timer then timer:stop(); timer:close() end
      kill(w, "broken")
      return nil, "worker sent a broken frame: " .. tostring(rest)
    end
    if msg ~= nil then
      w.buf = rest
      if timer then timer:stop(); timer:close() end
      return msg
    end
    if w.exited or w.dead then
      if timer then timer:stop(); timer:close() end
      local why = died_why(w)
      kill(w, w.dead or "exited")
      return nil, why
    end
    if until_ms then
      local left = until_ms - u.now()
      if left <= 0 then
        if timer then timer:stop(); timer:close() end
        kill(w, "timeout")
        return nil, "worker did not answer in time", "timeout"
      end
      -- something must wake the loop at the deadline when the child is silent
      if not timer then timer = u.new_timer(); timer:start(left + 1, 0, function() end) end
    end
    if coroutine.isyieldable() then coroutine.yield("proc", w) else require("proc").turn() end
  end
end

local function install_hook()
  if hooked then return end
  hooked = true
  -- A run is stopped by killing its actor (mcpcode stop, sched.kill); the
  -- worker running its program goes in the same motion.
  require("sched").on_kill(function(id)
    leave_all(id)
    local set = owned[id]
    if not set then return end
    for w in pairs(set) do kill(w, "stopped") end
    owned[id] = nil
  end)
end

local function spawn()
  local u = uv()
  local w = { buf = "", state = "booting", runs = 0, errbuf = {} }
  w.stdin, w.stdout, w.stderr = u.new_pipe(false), u.new_pipe(false), u.new_pipe(false)
  local proc, pid = u.spawn(exe(), {
    args = { "exec-worker" },
    stdio = { w.stdin, w.stdout, w.stderr },
  }, function(code, signal)
    w.exited, w.exit_code, w.exit_signal = true, code, signal
    if w.proc and not w.proc:is_closing() then w.proc:close() end
    if not w.dead then kill(w, "exited") end
  end)
  if not proc then
    for _, h in ipairs({ w.stdin, w.stdout, w.stderr }) do pcall(h.close, h) end
    return nil, "cannot start exec worker: " .. tostring(pid)
  end
  w.proc, w.pid = proc, pid
  counts.spawned = counts.spawned + 1
  w.stdout:read_start(function(err, data)
    if data then
      w.buf = w.buf .. data
      -- a background worker becomes idle on its ready frame, here, since
      -- nobody is awaiting it
      if w.state == "booting" then
        local msg, rest = wire.take(w.buf)
        if msg == false then kill(w, "broken")
        elseif msg ~= nil then
          w.buf = rest
          if msg.t == "ready" then w.state = "idle" else kill(w, "broken") end
        end
      end
    elseif err or data == nil then
      if not w.exited and not w.dead then kill(w, "closed") end
    end
  end)
  w.stderr:read_start(function(_, data)
    -- kept small: it says why a worker died, it is not a log
    if data and #w.errbuf < 32 then w.errbuf[#w.errbuf + 1] = data end
  end)
  workers[#workers + 1] = w
  w.boot_deadline = u.now() + M.BOOT_MS
  return w
end

local function count(state)
  local n = 0
  for _, w in ipairs(workers) do if w.state == state and not w.dead then n = n + 1 end end
  return n
end

-- Keep M.WARM workers booting or idle, so the next run does not pay a boot.
local function refill()
  local ready = count("idle") + count("booting")
  while ready < M.WARM and #workers < M.MAX_WORKERS do
    if not spawn() then return end
    ready = ready + 1
  end
end
M.refill = refill

-- The worker is `owner`'s from here on, so killing the owner kills it.
local function claim(w, owner)
  w.claimed = true
  if owner then
    w.owner = owner
    owned[owner] = owned[owner] or {}
    owned[owner][w] = true
  end
  return w
end
local function unclaim(w)
  w.claimed = nil
  local set = w.owner and owned[w.owner]
  if set then
    set[w] = nil
    if next(set) == nil then owned[w.owner] = nil end
  end
  w.owner = nil
end

-- An idle worker for `owner`, booting one if needed. -> worker | nil, why
-- It is claimed before anything here yields: two calls that both found the one
-- booting worker would otherwise both take it.
local function acquire(owner)
  for _, w in ipairs(workers) do
    if w.state == "idle" and not w.dead and not w.claimed then return claim(w, owner) end
  end
  local w
  for _, x in ipairs(workers) do
    if x.state == "booting" and not x.dead and not x.claimed then w = x; break end
  end
  if not w then
    if #workers >= M.MAX_WORKERS then
      return nil, string.format("all %d exec workers are busy; wait for a run to finish", M.MAX_WORKERS)
    end
    local why
    w, why = spawn()
    if not w then return nil, why end
  end
  claim(w, owner)
  -- wait for its ready frame (the read callback flips the state)
  local u = uv()
  local timer
  while w.state == "booting" and not w.dead and not w.exited do
    if u.now() >= w.boot_deadline then kill(w, "boot timeout"); break end
    if not timer then
      timer = u.new_timer()
      timer:start(math.max(1, w.boot_deadline - u.now() + 1), 0, function() end)
    end
    if coroutine.isyieldable() then coroutine.yield("proc", w) else require("proc").turn() end
  end
  if timer then timer:stop(); timer:close() end
  if w.state ~= "idle" or w.dead then
    local err = table.concat(w.errbuf)
    local why = w.dead == "boot timeout" and "exec worker did not start in time" or died_why(w)
    kill(w, w.dead or "boot")
    return nil, why .. (err ~= "" and (": " .. err:sub(1, 500)) or "")
  end
  return w
end

function M.run(spec, admit)
  install_hook()
  local sched = package.loaded["sched"]
  local owner = sched and sched.current and sched.current() or nil
  local slot = spec.tool and { owner = owner, wait_kind = "worker" } or nil
  local w, out
  local function let_go()
    if not out and slot then leave(slot) end
    out = true
  end
  -- __close is any way out of here; __gc is a coroutine nobody resumes again
  -- (an event handler that yielded is dropped), which never gets that far
  local guard <close> = setmetatable({}, { __close = let_go, __gc = function()
    if out then return end
    let_go()
    if w then kill(w, "abandoned") end
  end })
  if slot then enter(slot) end
  local why
  w, why = acquire(owner)
  if not w then return nil, why end
  w.state = "busy"
  w.runs = w.runs + 1
  refill()
  local ok, err = send(w, spec.tool and { t = "tool", name = spec.tool, body = spec.body, args = spec.args }
    or { t = "run", code = spec.code, timeout_ms = spec.timeout_ms, live = spec.on_print and true or nil })
  if not ok then kill(w); return nil, err end
  while true do
    local msg, werr, code = await(w, spec.limit_ms and uv().now() + spec.limit_ms)
    if not msg then return nil, werr, code end
    if msg.t == "call" and type(msg.name) == "string" then
      if slot then leave(slot) end
      local reply = admit(msg)
      if slot then enter(slot) end
      if w.dead then return nil, died_why(w) end
      send(w, reply)
    elseif msg.t == "out" and type(msg.text) == "string" then
      if spec.on_print then pcall(spec.on_print, msg.text) end
    elseif msg.t == "note" then
      pcall(require("events").notify, msg.text, msg.level)
    elseif msg.t == "done" then
      unclaim(w)
      -- a worker whose program hit a budget is retired rather than trusted
      -- with the next one: its state after an abort is not worth reasoning about
      if w.runs >= M.MAX_RUNS or msg.retire then kill(w, "retired") else w.state = "idle" end
      refill()
      if spec.tool then return { value = msg.value } end
      return type(msg.text) == "string" and msg.text or tostring(msg.text)
    else
      kill(w, "broken")
      return nil, "worker sent an unexpected frame"
    end
  end
end

function M.stats()
  return { live = #workers, idle = count("idle"), busy = count("busy"), booting = count("booting"),
           spawned = counts.spawned, killed = counts.killed, max = M.MAX_WORKERS,
           cpu = { slots = M.cpu_slots(), busy = count_held(), waiting = #waiting } }
end

-- The pids of the live workers, for a caller that must check one is gone.
function M.pids()
  local out = {}
  for _, w in ipairs(workers) do out[#out + 1] = { pid = w.pid, state = w.state } end
  return out
end

-- Close every worker: idle ones exit on EOF, busy ones are killed. So is one
-- that is still starting: it reads its stdin only when it is ready, and until
-- then it would go on setting itself up, in the user's data folder too, after
-- this process has gone.
function M.shutdown()
  local snap = {}
  for _, w in ipairs(workers) do snap[#snap + 1] = w end
  for _, w in ipairs(snap) do
    if w.state ~= "idle" then kill(w, "shutdown")
    else
      w.dead = "closed"
      drop(w)
      for _, h in ipairs({ w.stdin, w.stdout, w.stderr }) do
        if h and not h:is_closing() then pcall(h.close, h) end
      end
    end
  end
end

return M
