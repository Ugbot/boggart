-- tests/readline_clock.lua -- a timer started after a prompt gets its full time.
-- sys.readline blocks the thread while a person types, so the uv loop's cached
-- clock falls behind by that long, and libuv arms timers from the cached clock:
-- a 2 s timeout begun after a 3 s pause at the prompt used to expire as soon as
-- any other event (a socket connecting) woke the loop.
-- The child waits at the prompt for longer than its timer lasts.
local uv = require "uv"

if os.getenv("READLINE_CLOCK_CHILD") then
  uv.update_time()
  io.write("ready\n"); io.flush()
  local line = sys.readline("")
  local t0, fired = uv.hrtime(), nil
  local t = uv.new_timer()
  t:start(600, 0, function() fired = (uv.hrtime() - t0) // 1000000; t:close() end)
  -- anything else waking the loop is what brings its clock up to date
  local other = uv.new_timer()
  other:start(5, 0, function() other:close() end)
  while not fired do uv.run("once") end
  io.write("line=", tostring(line), " fired=", fired, "\n"); io.flush()
  os.exit(0)
end

local env = { "READLINE_CLOCK_CHILD=1" }
for k, v in pairs(uv.os_environ()) do env[#env + 1] = k .. "=" .. v end
local stdin, stdout = uv.new_pipe(false), uv.new_pipe(false)
local out, code, asked = "", nil, false
local child = uv.spawn(uv.exepath(), { args = { "--eval", "tests/readline_clock.lua" },
  env = env, stdio = { stdin, stdout, 2 } }, function(c) code = c end)
assert(child, "the child did not start")
local limit = uv.new_timer()
limit:start(60000, 0, function() pcall(child.kill, child, "sigkill") end)
local pause = uv.new_timer()
stdout:read_start(function(_, chunk)
  if chunk then out = out .. chunk end
  if not asked and out:find("ready", 1, true) then
    asked = true
    pause:start(1500, 0, function() stdin:write("hello\n") end)
  end
end)
while code == nil or stdout:is_active() do uv.run("once") end
limit:stop()
local line, fired = out:match("line=(%S+) fired=(%d+)")
assert(line == "hello", "the child read the line: " .. out)
assert(tonumber(fired) >= 550, "a 600 ms timer begun after 1.5 s at the prompt fired after " .. fired .. " ms")
print("readline_clock: ok")
