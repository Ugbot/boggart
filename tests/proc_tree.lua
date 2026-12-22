-- proc_tree.lua -- sys.proc_tree (src/lproctree.c, BMUX-45): for a pane's
-- shell, its current cwd (where `cd` took it), its descendants, and the TCP
-- ports they listen on, read from the kernel. A shell cds into a directory
-- and starts a listener as its child: the root reports that cwd, both pids,
-- and the listener's port under the child's pid. A pid that is gone is absent.
if package.config:sub(1, 1) == '\\' then io.write("proc_tree: no Windows backend, skipping\n"); os.exit(77) end
local passed, failed = 0, 0
local function ok(c, n) if c then passed = passed + 1 else failed = failed + 1; io.write("FAIL: ", n, "\n") end end
local function eq(a, b, n) ok(a == b, n .. " (" .. tostring(a) .. " ~= " .. tostring(b) .. ")") end
local uv = require("uv")

ok(type(sys.proc_tree) == "function", "sys.proc_tree exists")
local empty = sys.proc_tree({})
ok(type(empty) == "table" and next(empty) == nil, "no roots: empty table")

local dir = uv.fs_realpath(assert(uv.fs_mkdtemp((uv.fs_realpath(sys.tmpdir()) or "/tmp") .. "/ptree-XXXXXX")))
local portfile = dir .. "/port"
local script = dir .. "/listen.lua"
local f = assert(io.open(script, "w"))
f:write([[
  local uv = require("uv")
  local srv = uv.new_tcp()
  assert(srv:bind("127.0.0.1", 0))
  assert(srv:listen(8, function() end))
  local f = assert(io.open(os.getenv("PT_PORTFILE"), "w"))
  f:write(tostring(srv:getsockname().port)); f:close()
  local t = uv.new_timer(); t:start(20000, 0, function() srv:close(); t:close() end)
  uv.run()
]])
f:close()
local function q(s) return "'" .. s:gsub("'", "'\\''") .. "'" end
-- `; true` keeps sh as the parent instead of exec'ing the last command
local cmd = "cd " .. q(dir) .. " && PT_PORTFILE=" .. q(portfile) .. " " .. q(uv.exepath()) .. " --eval " .. q(script) .. "; true"
local child = uv.spawn("/bin/sh", { args = { "-c", cmd } }, function() end)
ok(child ~= nil, "spawned the shell")
local root = child and child:get_pid()

local function wait_for(pred, ms)
  local t0 = uv.hrtime()
  local t = uv.new_timer(); uv.timer_start(t, 5, 5, function() end)
  while not pred() and (uv.hrtime() - t0) / 1e6 < ms do uv.run("once") end
  uv.timer_stop(t); uv.close(t)
end
local port
wait_for(function()
  local pf = io.open(portfile); if not pf then return false end
  port = tonumber(pf:read("a")); pf:close(); return port ~= nil
end, 10000)
ok(port ~= nil, "the listener reported its port")

local info = sys.proc_tree({ root, 999999999 })
local r = info[root]
ok(type(r) == "table", "the shell is reported")
r = r or { pids = {}, listen = {} }
eq(r.cwd, dir, "cwd: where the shell cd'd")
ok(#r.pids >= 2 and r.pids[1] == root, "pids: the root first, then its child")
local found
for _, l in ipairs(r.listen) do if l.port == port then found = l end end
ok(found ~= nil, "the child's listening port " .. tostring(port) .. " is reported")
if found then
  ok(found.pid ~= root, "under the child's pid, not the shell's")
  eq(found.addr, "127.0.0.1", "its address")
  eq(found.family, "ipv4", "its family")
end
ok(info[999999999] == nil, "a pid that does not exist is absent")

if child then sys.kill_tree(root, 15); uv.process_kill(child, 15) end
wait_for(function() return sys.proc_tree({ root })[root] == nil end, 3000)
uv.fs_unlink(script); uv.fs_unlink(portfile); uv.fs_rmdir(dir)
io.write(string.format("proc_tree: %d passed, %d failed\n", passed, failed))
os.exit(failed == 0 and 0 or 1)
