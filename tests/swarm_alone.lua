-- swarm_alone.lua -- a swarm on one machine needs nothing but Boggart and a
-- model: no hub, no serve, no daemon of any kind (docs/team.md, "Without a hub").
--
-- The real binary, in a new home with an empty environment, is given one prompt.
-- Its agent spawns three more, each writes a file, and it waits for all three.
-- While every one of them is at work, held by the stand-in model:
--   * the run is one process: nothing else on this machine was started by it;
--   * it listens on nothing and is connected to the model alone (needs lsof);
-- and when it has ended, every agent finished, its files are there, no process
-- is left, and its home holds no key, socket or address of a hub or a serve.
--
-- Needs BOGGART_TEST_BIN, python3 and a POSIX shell.
-- Run: BOGGART_TEST_BIN=$PWD/boggart ./boggart --eval tests/swarm_alone.lua
local bin = os.getenv("BOGGART_TEST_BIN")
if not (bin and bin ~= "") or package.config:sub(1, 1) == "\\" then
  io.write("swarm_alone: skipped (needs BOGGART_TEST_BIN and a POSIX shell)\n"); os.exit(77)
end
local json, uv, util = require("json"), require("uv"), require("util")
local fails, count = 0, 0
local function ck(c, msg) count = count + 1; if not c then fails = fails + 1; io.write("  FAIL: ", msg, "\n") end; return c end
local function eq(a, b, msg) return ck(a == b, string.format("%s (got %s, want %s)", msg, tostring(a), tostring(b))) end
local function q(s) return "'" .. tostring(s):gsub("'", "'\\''") .. "'" end
local function sh(cmd) local p = io.popen(cmd .. " 2>&1"); local s = p:read("a"); p:close(); return s end
local function until_(secs, f)
  local at = uv.hrtime() + secs * 1e9
  repeat
    local v = f()
    if v then return v end
    uv.sleep(50)
  until uv.hrtime() > at
end
if sh("command -v python3"):gsub("%s", "") == "" then io.write("swarm_alone: skipped (needs python3)\n"); os.exit(77) end

local SG = dofile("tests/scratch_guard.lua")("alone")
local ROOT = SG.root
local home, work = ROOT .. "/home", ROOT .. "/work"
sys.mkdir_p(home); sys.mkdir_p(work)

-- ---- the model ----------------------------------------------------------------------
local NAMES = { "alpha", "bravo", "charlie" }
local lead, routes = {}, {}
for i, n in ipairs(NAMES) do
  lead[i] = { tool_use = { id = "toolu_s" .. i, name = "spawn", input = { task = "TASK-" .. n .. " write your file", name = n } } }
  routes[i] = { match = "TASK-" .. n, replies = {
    { tool_use = { id = "toolu_w" .. i, name = "write", input = { path = n .. ".txt", content = n .. " was here\n" } } },
    { wait_file = ROOT .. "/go", text = n .. " has finished" } } }
end
lead[#lead + 1] = { await_spawned = { id = "toolu_wait", timeout_s = 240 } }
lead[#lead + 1] = { text = "all three are back" }
routes[#routes + 1] = { match = "LEAD-THE-SWARM", replies = lead }
assert(util.write_file(ROOT .. "/script.json", json.encode({ routes = routes })))
local srv = io.popen(string.format("exec python3 -u %s %s 280 %s", q(sys.cwd() .. "/tests/fixtures/http/messages_server.py"),
  q(ROOT .. "/asked.jsonl"), q(ROOT .. "/script.json")), "r")
local port = tonumber(srv:read("l"))

-- ---- the run ---------------------------------------------------------------------------
local log = ROOT .. "/run.log"
local env = string.format("env -i PATH=/usr/bin:/bin:/usr/sbin:/sbin LANG=en_GB.UTF-8 TMPDIR=%s HOME=%s BOGGART_HOME=%s "
  .. "BOGGART_HEADLESS_POLICY=allow ANTHROPIC_API_KEY=test-key ANTHROPIC_BASE_URL=http://127.0.0.1:%d ",
  q(ROOT), q(home), q(home), port or 0)
local p = io.popen(string.format("cd %s && (%s %s -p LEAD-THE-SWARM --model claude-test-local; echo EXIT=$?) >%s 2>&1 </dev/null & echo $!",
  q(work), env, q(bin), q(log)), "r")
SG.track(tonumber(p:read("l"))); p:close()

-- every process that names this test's directory, in its command line or its
-- environment, but for the shell the run was typed into and the model
local function processes()
  local out = {}
  for l in sh((uv.os_uname().sysname == "Darwin" and "ps -xEww" or "ps xeww") .. " -o pid=,command="):gmatch("[^\n]+") do
    local pid, cmd = l:match("^%s*(%d+)%s+(.*)$")
    if cmd and cmd:find(ROOT, 1, true) and not cmd:find("messages_server.py", 1, true) and not cmd:find("^%S*sh %-c ")
      and tonumber(pid) ~= uv.os_getpid() then out[#out + 1] = { pid = pid, cmd = cmd } end
  end
  return out
end
local function shown(list) local t = {}; for i, x in ipairs(list) do t[i] = x.pid .. " " .. x.cmd:sub(1, 120) end; return table.concat(t, " | ") end

local held = until_(240, function()
  local n, s = 0, util.read_file(ROOT .. "/asked.jsonl") or ""
  for _, name in ipairs(NAMES) do
    for line in s:gmatch("[^\n]+") do
      local ok, r = pcall(json.decode, line)
      if ok and #(r.messages or {}) == 3 and json.encode(r.messages[1]):find("TASK-" .. name, 1, true) then n = n + 1; break end
    end
  end
  return n == #NAMES
end)
ck(held, "three agents are at work at once: " .. tostring(util.read_file(log)))
local procs = processes()
eq(#procs, 1, "and all of it is one process: " .. shown(procs))
local lsof = sh("command -v lsof || ls /usr/sbin/lsof"):match("(/%S+)\n")
if lsof and procs[1] then
  local links = {}
  for l in sh(lsof .. " -nP -a -p " .. procs[1].pid .. " -i"):gmatch("[^\n]+") do
    if l:find("TCP", 1, true) or l:find("UDP", 1, true) then links[#links + 1] = l end
  end
  local strays = {}
  for _, l in ipairs(links) do if not l:find("->127.0.0.1:" .. port, 1, true) then strays[#strays + 1] = l end end
  ck(#links >= #NAMES, "each agent has its own line to the model: " .. #links)
  eq(#strays, 0, "it listens on nothing and talks to nothing but the model: " .. table.concat(strays, " | "))
else
  io.write("swarm_alone: no lsof, so its connections were not looked at\n")
end
util.write_file(ROOT .. "/go", "")

-- ---- how it ended ------------------------------------------------------------------------
local out = until_(240, function() local s = util.read_file(log) or ""; return s:find("EXIT=%d") and s end) or tostring(util.read_file(log))
ck(out:find("EXIT=0", 1, true), "the run succeeds: " .. out)
ck(out:find("all three are back", 1, true), "with the lead agent's answer: " .. out)
local last = {}
for line in (util.read_file(ROOT .. "/asked.jsonl") or ""):gmatch("[^\n]+") do last = json.decode(line) end
for _, n in ipairs(NAMES) do
  eq(util.read_file(work .. "/" .. n .. ".txt"), n .. " was here\n", n .. " wrote its file")
  ck(json.encode(last.messages or {}):find(n .. " has finished", 1, true), "and the lead agent was told " .. n .. "'s answer")
end
ck(until_(60, function() return #processes() == 0 end), "no process is left: " .. shown(processes()))
for _, f in ipairs({ "serve", "team", "bmux" }) do ck(not sys.stat(home .. "/" .. f), "its home has no " .. f .. " directory") end
local sockets = sh("find " .. q(home) .. " -type s -o -name '*.token' -o -name '*.pid'")
eq(sockets, "", "nor a socket, a token or a pid file")

if port then pcall(http.request, { url = "http://127.0.0.1:" .. port .. "/quit", method = "GET", timeout = 5 }) end
srv:close()
for _, w in ipairs(SG.finish()) do ck(false, w) end
if fails > 0 then io.write("FAIL swarm_alone: ", fails, " of ", count, " check(s)\n"); os.exit(1) end
print("swarm_alone: " .. count .. " checks passed")
