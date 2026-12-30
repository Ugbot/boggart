-- proc.lua -- subprocesses on the libuv event loop.
--
-- Replaces the blocking sys.exec for the `bash` tool. The old path polled the
-- child's pipe inside C until it exited, which meant an agent running a build
-- froze the whole cooperative scheduler: lua/sched.lua never reached its
-- http.pump call, so *every other agent's LLM stream stalled too*. Swarm mode
-- was only concurrent until somebody shelled out.
--
-- Here the child's stdout/stderr arrive via uv.read_start callbacks, so the
-- work is entirely on the loop and a caller can yield between ticks. Being Lua
-- rather than C, this is also overlay-mutable like the rest of the harness --
-- the agent can rewrite how its own shell tool behaves.
--
--   local h = proc.start(cmd, timeout_sec)      -- shell, inherited env
--   local h = proc.start{ argv = {...} | cmd = "...", cwd = dir,
--                         env = { NAME = value }, timeout_s = n, grace_s = n,
--                         out_path = file, out_cap = bytes, tag = "owner:...",
--                         split_err = true }
--   h:poll()    -> "running" | "done"      (never blocks)
--   h:wait()    -> result                  (blocks; drives the loop itself)
--   h:result()  -> { out=, code=, timed_out=, truncated=,
--                    out_path=, out_bytes= }   (the last two when spooled)
--   h:kill()
--   proc.kill_all(sig)  -- every child this process started and has not reaped
--
-- stdin is always /dev/null (NUL on Windows). On timeout the process group gets
-- TERM, then KILL once grace_s (default 1) has passed with any member left; a
-- timed-out handle is not "done" until the group is gone or has been sent KILL.
-- With out_path, output goes to that file instead of memory: the first out_cap
-- bytes (default MAX_OUTPUT) are written, then one marker line, and the rest is
-- read and counted but dropped, so the child is never blocked or killed for
-- talking too much and the Lua heap does not grow with its output.
-- With tag, the live child is listed for proc.kill_tagged/count_tagged.
local uv = require("uv")

-- Platform facts come from the C core, never from sniffing package.config or a
-- path separator in here. sys.caps() answers the question this code actually
-- has -- "is there a process group to kill?" -- rather than "which OS is this?".
local caps = sys.caps()

local M = {}

M.MAX_OUTPUT = 16 * 1024 * 1024 -- match the old sys.exec cap
M.MAX_ERR = 64 * 1024   -- of a stderr kept apart (split_err)

-- Live children started with spec.tag, so their owner can find and stop them
-- without holding the handle (a caller several layers down started them).
local tagged = {}    -- handle -> tag

local Proc = {}
Proc.__index = Proc

-- Terminate the child and, where the platform allows it, its descendants:
-- shell commands routinely leave grandchildren behind, and killing only the
-- direct child would orphan them.
--
-- How that is achieved is sys.kill_tree's problem, not this file's. Whether it
-- is possible at all is caps.process_groups, which is false on Windows -- there
-- is no group to signal there, and doing better needs a Job Object that libuv
-- does not expose. Stated once, in C, rather than branched on here.
function Proc:kill(sig)
  if self.killed or not self.handle then return end
  self.killed = true
  local signum = (sig == "sigkill") and caps.SIGKILL or caps.SIGTERM
  -- sys.kill_tree owns the whole "how do I reach the descendants" question:
  -- negated pid on POSIX, direct process on Windows (no process groups there).
  local ok = self.pid and pcall(sys.kill_tree, self.pid, signum)
  if not ok then pcall(uv.process_kill, self.handle, sig or "sigterm") end
end

-- The children this process started and has not cleaned up yet. Each runs in
-- its own process group, so a signal to ours never reaches them; a process
-- that is being stopped (lua/runjob.lua's agent child on TERM) takes them down
-- through kill_all. Weak keys: a handle dropped without cleanup is collected.
M.live = setmetatable({}, { __mode = "k" })

-- on_live(pid, running): told when a child starts (true) and exits (false).
-- A worker actor's coordinator sets it, so the main thread knows the
-- processes a turn on that actor has running (workers.kill_actor_procs).
M.on_live = nil

function M.kill_all(sig)
  local n = 0
  for h in pairs(M.live) do
    if not h.done then h:kill(sig); n = n + 1 end
  end
  -- and those started by turns on worker actors: each state has its own
  -- registry, and a stopping process takes all of them down
  local W = package.loaded["workers"]
  if W and W.kill_actor_procs then
    local okw, m = pcall(W.kill_actor_procs, sig)
    if okw and type(m) == "number" then n = n + m end
  end
  return n
end

function Proc:_cleanup()
  if self.cleaned then return end
  self.cleaned = true
  M.live[self] = nil
  tagged[self] = nil
  for _, h in ipairs({ self.stdout, self.stderr, self.timer, self.hard, self.handle }) do
    if h and not uv.is_closing(h) then pcall(uv.close, h) end
  end
  if self.out_file then pcall(self.out_file.close, self.out_file); self.out_file = nil end
end

-- How long a spooled child's pipes may stay open after it exits. Output already
-- in the pipe arrives within a loop turn or two; a pipe still open after this
-- is held by a descendant, which the caller deals with (testrun kills the group).
M.DRAIN_MS = 250

-- Finished: exited, the timeout's KILL step settled, and (spooled) the output
-- drained or the drain window passed.
function Proc:_finished()
  if not self.done then return false end
  if self.timed_out and not self.hard_done then return false end
  if self.out_cap and self.eofs < 2 then
    self.exit_at = self.exit_at or uv.now()
    if uv.now() - self.exit_at < M.DRAIN_MS then return false end
  end
  return true
end

-- An exit can be reported before the output that preceded it: libuv reaps every
-- dead child on any SIGCHLD, so one child's exit also reports another that
-- finished since the loop last looked at its pipes, and the reader came away
-- with exit 0 and no output. Whatever a dead child wrote is in the pipe
-- already, so one whole turn after the exit delivers it. Not a wait for EOF:
-- a descendant left in the background holds the pipe open for as long as it
-- lives. (Spooled children wait DRAIN_MS instead, in _finished.)
function Proc:_drain()
  if self.done and not self.drained and not self.out_cap and self.eofs < 2 then uv.run("nowait") end
  if self.done then self.drained = true end
end

-- Has the child finished? Never blocks. One non-blocking turn of the loop is
-- enough to deliver whatever is ready.
function Proc:poll()
  if not self:_finished() then uv.run("nowait") end
  self:_drain()
  return self:_finished() and "done" or "running"
end

function Proc:result()
  local r = {
    out = table.concat(self.chunks),
    code = self.code or -1,
    timed_out = self.timed_out or false,
    truncated = self.truncated or false,
  }
  if self.err_chunks then
    r.err = table.concat(self.err_chunks)
    if r.code ~= 0 then r.out = r.out .. r.err end
  end
  if self.out_cap then
    r.out_path, r.out_bytes = self.out_path, self.nbytes
  end
  return r
end

-- One turn of the loop, for a caller that waits until something is done. Inside
-- a loop callback no turn can happen and nothing it waits for can arrive: uv.run
-- answers nil at once, and a wait that ignored that spun for ever (BBONE-210).
function M.turn(mode)
  local more, why = uv.run(mode or "once")
  if more == nil then
    error("cannot wait inside an event-loop callback (" .. tostring(why)
      .. "): wait from a coroutine under sched, or take a callback", 0)
  end
  return more
end

-- Blocking wait, for callers not running under the scheduler (the REPL,
-- one-shot, headless). Still uses the loop rather than a busy spin: "once"
-- blocks until *something* happens, so an idle child costs no CPU.
function Proc:wait()
  while not self:_finished() do
    -- "once" would block with nothing to wake it while only the drain window
    -- is left, so take that last stretch in short sleeps.
    if self.done and (not self.timed_out or self.hard_done) then uv.sleep(10); M.turn("nowait")
    else M.turn() end
  end
  self:_drain()
  self:_cleanup()
  uv.run("nowait") -- let the close callbacks retire
  return self:result()
end

-- Kill every live child started by one of the actors in `owners` (a set of
-- actor ids), process group and all. Returns how many were signalled.
function M.kill_owned(owners)
  local n = 0
  for h in pairs(M.live) do
    if not h.done and h.owner ~= nil and owners[h.owner] then
      h:kill("sigkill"); n = n + 1
    end
  end
  return n
end

-- Kill every live child whose tag starts with `prefix`, process group and all.
-- Returns how many were signalled. Their waiters see them finish as killed.
function M.kill_tagged(prefix)
  local n = 0
  for h, tag in pairs(tagged) do
    if tag:sub(1, #prefix) == prefix and not h.done then
      h:kill("sigkill"); n = n + 1
    end
  end
  return n
end

-- How many live children carry a tag starting with `prefix`.
function M.count_tagged(prefix)
  local n = 0
  for h, tag in pairs(tagged) do
    if tag:sub(1, #prefix) == prefix and not h.done then n = n + 1 end
  end
  return n
end

-- The marker that ends a spooled log cut at its cap.
function M.truncation_marker(cap)
  return string.format("\n[testrun] output truncated at %d bytes; the rest was dropped\n", cap)
end

-- Spooled output: write up to the cap, then the marker once, then count only.
local function spool(self, chunk)
  self.nbytes = self.nbytes + #chunk
  if self.truncated or not self.out_file then return end
  local room = self.out_cap - self.spooled
  if #chunk > room then
    if room > 0 then self.out_file:write(chunk:sub(1, room)) end
    self.spooled = self.out_cap
    self.truncated = true
    self.out_file:write(M.truncation_marker(self.out_cap))
    self.out_file:flush()
    return
  end
  self.out_file:write(chunk)
  self.spooled = self.spooled + #chunk
end

-- err_chunks: where the stderr of a child started with split_err goes
local function on_read(self, err_chunks)
  return function(err, chunk)
    if err then self.read_err = err; self.eofs = self.eofs + 1; return end
    if not chunk then self.eofs = self.eofs + 1; return end -- EOF
    if err_chunks then
      -- diagnostics: the first of them are enough, and never end the child
      if err_chunks.n < M.MAX_ERR then
        err_chunks[#err_chunks + 1] = chunk; err_chunks.n = err_chunks.n + #chunk
      end
      return
    end
    if self.out_cap then spool(self, chunk); return end
    if self.nbytes >= M.MAX_OUTPUT then
      if not self.truncated then self.truncated = true; self:kill("sigkill") end
      return
    end
    local take = chunk
    if self.nbytes + #chunk > M.MAX_OUTPUT then
      take = chunk:sub(1, M.MAX_OUTPUT - self.nbytes)
      self.truncated = true
      self:kill("sigkill")
    end
    self.chunks[#self.chunks + 1] = take
    self.nbytes = self.nbytes + #take
    -- a watcher of the live output (the bash tool's tool:output); never fatal
    if self.on_chunk then pcall(self.on_chunk, take) end
  end
end

-- The table form's env map as libuv wants it: a sorted "NAME=value" list.
-- Names are checked here because a stray '=' would silently redefine another
-- variable in the child.
local function env_list(env)
  local names = {}
  for name, v in pairs(env) do
    if type(name) ~= "string" or name == "" or name:find("[=%z]") then
      error("proc.start: invalid env name " .. string.format("%q", tostring(name)), 3)
    end
    if type(v) ~= "string" and type(v) ~= "number" then
      error("proc.start: env value for " .. name .. " must be a string", 3)
    end
    names[#names + 1] = name
  end
  table.sort(names)
  local list = {}
  for i, name in ipairs(names) do list[i] = name .. "=" .. tostring(env[name]) end
  return list
end

-- Normalise both call forms to (exe, args, cwd, env_list|nil, timeout).
--   proc.start(cmd, timeout_sec): `cmd` under the platform shell, the parent's
--     whole environment inherited. Every caller before BTEST-2 uses this form.
--   proc.start{ argv=, cmd=, cwd=, env=, timeout_s=, rlimits= }: argv runs the program
--     directly (PATH lookup in the child's env); cmd runs under the shell. When
--     `env` is given it is the child's EXACT environment -- nothing inherited --
--     which is how test and verification runs keep the parent's credentials
--     out of the child (lua/testrun/env.lua builds it). Omit env to inherit.
local function spec_of(a, b)
  local exe, flag = sys.shell()
  if type(a) ~= "table" then
    return exe, { flag, a }, nil, nil, b
  end
  local args
  if type(a.argv) == "table" and a.argv[1] then
    exe, args = tostring(a.argv[1]), {}
    for i = 2, #a.argv do args[#args + 1] = tostring(a.argv[i]) end
  elseif type(a.cmd) == "string" then
    args = { flag, a.cmd }
  else
    error("proc.start: spec needs argv (a non-empty list) or cmd (a string)", 3)
  end
  if a.cwd ~= nil and type(a.cwd) ~= "string" then error("proc.start: cwd must be a string", 3) end
  if a.out_path ~= nil and type(a.out_path) ~= "string" then error("proc.start: out_path must be a string", 3) end
  local env = (a.env ~= nil) and env_list(a.env) or nil
  return exe, args, a.cwd, env, a.timeout_s, a
end

-- Resource limits for the child (spec.rlimits): cpu seconds, as (address space)
-- and fsize bytes, nofile descriptors, each for every process of it by itself.
-- This binary execs itself as `boggart exec-limits ... -- program` (src/ljail.c), so
-- a program that cannot start is exit 127, and a limit that cannot be set 125,
-- not a spawn_error. What this OS does not hold is not set and is
-- listed in the handle's rlimits_unenforced.
M.RLIMITS = { "as", "cpu", "fsize", "nofile" }
local function limited(exe, args, limits)
  local have, argv, unenforced, known = caps.rlimits or {}, { "exec-limits" }, {}, 0
  if type(limits) ~= "table" then error("proc.start: rlimits must be a table", 3) end
  for _, k in ipairs(M.RLIMITS) do
    local v = limits[k]
    if v ~= nil then
      known = known + 1
      if math.type(v) ~= "integer" or v < 1 then error("proc.start: rlimits." .. k .. " must be a whole number above 0", 3) end
      if have[k] then argv[#argv + 1] = string.format("--%s=%d", k, v) else unenforced[#unenforced + 1] = k end
    end
  end
  for _ in pairs(limits) do known = known - 1 end
  if known ~= 0 then error("proc.start: rlimits takes " .. table.concat(M.RLIMITS, ", "), 3) end
  if #argv == 1 then return exe, args, unenforced end
  argv[#argv + 1] = "--"
  argv[#argv + 1] = exe
  table.move(args, 1, #args, #argv + 1, argv)
  return uv.exepath(), argv, unenforced
end

-- Start a child: `cmd` under the platform shell (the positional form), or the
-- table form above. A shell command goes to the shell as a single argument,
-- which is what lets us sidestep Win32 argv quoting entirely: cmd.exe does the
-- parsing, exactly as /bin/sh does.
-- Set (to a reason) by a caller that runs code inline on the loop where a
-- child would have to be waited for by turning the loop from inside one of its
-- own callbacks -- serve's HTTP /mcp (lua/mcpserve.lua). A start then fails
-- with that reason instead of re-entering uv_run.
M.spawn_blocked = nil

function M.start(cmd, timeout_sec)
  if M.spawn_blocked then error(M.spawn_blocked, 0) end
  local exe, args, cwd, env, spec
  exe, args, cwd, env, timeout_sec, spec = spec_of(cmd, timeout_sec)
  spec = spec or {}
  local self = setmetatable({
    chunks = {}, nbytes = 0, done = false, code = nil, eofs = 0, spooled = 0,
    timed_out = false, truncated = false, killed = false, cleaned = false,
    grace_s = tonumber(spec.grace_s) or 1,
    on_chunk = type(spec.on_chunk) == "function" and spec.on_chunk or nil,
  }, Proc)

  if spec.rlimits ~= nil then exe, args, self.rlimits_unenforced = limited(exe, args, spec.rlimits) end

  if spec.out_path then
    self.out_path = spec.out_path
    self.out_cap = math.max(0, math.floor(tonumber(spec.out_cap) or M.MAX_OUTPUT))
    local f, ferr = io.open(spec.out_path, "wb")
    if not f then
      self.done, self.hard_done, self.eofs, self.code = true, true, 2, 127
      self.spawn_error = "cannot open output file: " .. tostring(ferr)
      return self
    end
    self.out_file = f
  end

  self.stdout = uv.new_pipe(false)
  self.stderr = uv.new_pipe(false)

  local handle, pid = uv.spawn(exe, {
    args = args,
    cwd = cwd,
    env = env,
    stdio = { nil, self.stdout, self.stderr },
    -- Ask for our own process group where the platform has them, so a timeout
    -- can take the whole tree down rather than orphaning grandchildren.
    detached = caps.process_groups,
  }, function(code, signal)
    -- Signal deaths reported as 128+signum, matching the old sys.exec contract.
    self.code = (signal and signal ~= 0) and (128 + signal) or code
    self.done = true
    if self.pid and caps.process_groups then sys.track_group(self.pid, false) end
    if M.on_live and self.pid then pcall(M.on_live, self.pid, false) end
    if self.timer and not uv.is_closing(self.timer) then pcall(uv.timer_stop, self.timer) end
  end)

  if not handle then
    self.done = true
    self.code = 127
    self.eofs = 2
    self.spawn_error = "failed to spawn: " .. tostring(pid)
    if self.out_file then
      self.out_file:write(self.spawn_error, "\n")
      self.out_file:close()
      self.out_file = nil
    else
      self.chunks[1] = self.spawn_error
    end
    pcall(uv.close, self.stdout)
    pcall(uv.close, self.stderr)
    return self
  end

  self.handle, self.pid = handle, pid
  M.live[self] = true
  -- a signal that ends this process ends the command too (src/bogpaths.h)
  if caps.process_groups then sys.track_group(pid, true) end
  if M.on_live then pcall(M.on_live, pid, true) end
  -- which actor started it, so cancelling a turn can stop its processes
  local sched = package.loaded["sched"]
  self.owner = sched and sched.current and sched.current() or nil
  if type(spec.tag) == "string" and spec.tag ~= "" then tagged[self] = spec.tag end
  -- stderr folds into the same buffer, as sys.exec did: the model wants the
  -- diagnostics interleaved with the output, not separated. spec.split_err
  -- keeps it apart, for output that is data (a patch): result().err, and at
  -- the end of result().out when the child failed.
  if spec.split_err then self.err_chunks = { n = 0 } end
  uv.read_start(self.stdout, on_read(self))
  uv.read_start(self.stderr, on_read(self, self.err_chunks))

  if timeout_sec and timeout_sec > 0 then
    self.timer = uv.new_timer()
    -- libuv timers count from the loop's cached clock, which is only refreshed
    -- once per loop iteration; under load it can lag wall time, and the
    -- timeout would fire early by that lag. Refresh it before arming.
    uv.update_time()
    uv.timer_start(self.timer, math.floor(timeout_sec * 1000), 0, function()
      if self.done then return end
      self.timed_out = true
      self:kill("sigterm")
      -- Give the group grace_s to die politely, then KILL whatever is left of
      -- it -- the direct child exiting is not enough, a descendant that ignores
      -- TERM keeps the group alive. Checked every 100 ms so a group that goes
      -- quietly does not cost the whole grace.
      local t0 = uv.now()
      self.hard = uv.new_timer()
      uv.timer_start(self.hard, 100, 100, function()
        local alive = self.pid and caps.process_groups and sys.kill_tree(self.pid, 0)
        if not caps.process_groups then alive = not self.done end
        if alive and uv.now() - t0 >= self.grace_s * 1000 then
          if self.pid then pcall(sys.kill_tree, self.pid, caps.SIGKILL) end
          pcall(uv.process_kill, self.handle, "sigkill")
          alive = false
        end
        if not alive then
          self.hard_done = true
          pcall(uv.timer_stop, self.hard)
        end
      end)
    end)
  end

  return self
end

-- For a command that has children of its own (`boggart review`, `boggart
-- build`): each runs in its own process group, so whoever stops the command
-- would leave them running. On TERM or INT they are sent TERM too (an agent
-- child passes it on, lua/runjob.lua), before_exit runs (it cannot wait on the
-- loop), and the process exits.
local stop_signals = {}
function M.stop_with_children(before_exit)
  for name, code in pairs({ sigterm = 143, sigint = 130 }) do
    local okn, h = pcall(uv.new_signal)
    if okn and h then
      h:start(name, function()
        pcall(M.kill_all, "sigterm")
        if before_exit then pcall(before_exit) end
        os.exit(code)
      end)
      h:unref()
      stop_signals[#stop_signals + 1] = h
    end
  end
end

-- Cooperative sleep. Under a yieldable coroutine this arms a uv timer and
-- yields "proc" until it fires, so the studio frame loop and the swarm
-- scheduler keep turning; off a coroutine it is uv.sleep.
function M.sleep(sec)
  local ms = math.max(0, math.floor((tonumber(sec) or 0) * 1000 + 0.5))
  if ms <= 0 then return end
  local uv = require("uv")
  if not coroutine.isyieldable() then uv.sleep(ms); return end
  local t = uv.new_timer()
  local done = false
  uv.timer_start(t, ms, 0, function() done = true end)
  while not done do coroutine.yield("proc", t) end
  pcall(uv.close, t)
end

-- Convenience: run to completion. Takes either form of M.start. Under the
-- cooperative scheduler this yields between polls so every other agent keeps
-- running; off a coroutine it blocks on the loop. In the table form,
-- on_start = fn(h) sees the handle first (so a caller can kill it).
function M.run(cmd, timeout_sec)
  local h = M.start(cmd, timeout_sec)
  if type(cmd) == "table" and type(cmd.on_start) == "function" then pcall(cmd.on_start, h) end
  if coroutine.isyieldable() then
    while h:poll() == "running" do
      -- "proc" tells lua/sched.lua this actor is waiting on a child rather
      -- than on HTTP, so it keeps turning the loop instead of concluding the
      -- actor is blocked on mail that will never arrive.
      coroutine.yield("proc", h)
    end
    h:_cleanup()
    uv.run("nowait")
    return h:result()
  end
  return h:wait()
end

return M
