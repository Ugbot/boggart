-- Run by tests/git_missing.lua with no git on PATH: each git call fails to
-- spawn, then a process runs and is reaped on the main loop, and the state
-- closes. Before the fix a failed spawn left its private loop's SIGCHLD
-- watcher in libuv's shared signal tree after git_exec returned, and closing
-- the main loop's process handle walked into it (a segfault at exit on musl).
local uv = require("uv")
local results = {}
for i = 1, 3 do
  local ok, v = pcall(git.is_repo, ".")
  results[#results + 1] = tostring(ok) .. ":" .. tostring(v)
end
local rok, rv = pcall(git.run, { "status" }, ".")
local exited
local h = uv.spawn("/bin/sh", { args = { "-c", "exit 0" } }, function(code) exited = code end)
while exited == nil do uv.run("once") end
if h and not h:is_closing() then h:close() end
-- a second process, unreaped by anyone, left for the state's close
uv.spawn("/bin/sh", { args = { "-c", "sleep 5" } }, function() end)
io.write("is_repo=", table.concat(results, ","), " run_ok=", tostring(rok), " child=", tostring(exited), "\n")
