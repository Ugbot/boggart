-- git_missing.lua -- git ops with no git on PATH fail cleanly and leave
-- nothing behind in libuv's process-wide state.
--
-- A git spawn that fails at exec still initialises the process handle and
-- starts the private loop's SIGCHLD watcher; lgit's git_exec closed only the
-- pipes, so uv_loop_close refused and the watcher (on git_exec's stack) stayed
-- in libuv's signal tree. A later process close on the main loop walked into
-- the dead frame: boggart segfaulted at exit in any container without git
-- (the musl static build in a bench task image). Run: boggart --eval tests/git_missing.lua
local uv = require("uv")
local passed, failed = 0, 0
local function ok(c, n) if c then passed = passed + 1 else failed = failed + 1; io.write("  FAIL: ", n, "\n") end end
if package.config:sub(1, 1) == "\\" then
  io.write("git_missing: skipped on Windows\n"); return
end
local q = function(s) return "'" .. s:gsub("'", "'\\''") .. "'" end
local empty = os.tmpname(); os.remove(empty); assert(uv.fs_mkdir(empty, 448))
local p = io.popen("cd " .. q(uv.cwd()) .. " && env PATH=" .. q(empty) .. " " .. q(uv.exepath())
  .. " --eval tests/fixtures/git_missing_child.lua 2>&1; echo \"rc=$?\"")
local out = p:read("a"); p:close()
uv.fs_rmdir(empty)
ok(out:find("rc=0", 1, true) ~= nil, "boggart exits cleanly after git failed to spawn (" .. out .. ")")
ok(out:find("is_repo=true:false,true:false,true:false", 1, true) ~= nil,
  "is_repo reports false when git cannot run (" .. out .. ")")
ok(out:find("child=0", 1, true) ~= nil, "a later process on the main loop is still reaped (" .. out .. ")")
io.write(string.format("git_missing: %d passed, %d failed\n", passed, failed))
if failed > 0 then os.exit(1) end
