-- llmstation.lua -- the LLM Station MCP wrapper: it detects a local install and,
-- when present, exposes its tools over boggart's MCP host. These tests exercise
-- detection and the dormant path (no binary -> no-op, never raises); they do not
-- spawn the real MCP adapter.
local ls = require("llmstation")

local passed, failed = 0, 0
local function ok(cond, name)
  if cond then passed = passed + 1
  else failed = failed + 1; io.write("FAIL: ", name, "\n") end
end
local function eq(a, b, name)
  if a == b then passed = passed + 1
  else failed = failed + 1; io.write("FAIL: ", name, " (", tostring(a), " ~= ", tostring(b), ")\n") end
end

eq(ls.SERVER, "llm-station", "server name is stable (tools register as mcp__llm-station__*)")

-- binary()/available() never raise, whatever the machine has installed
local bin = ls.binary()
ok(bin == nil or type(bin) == "string", "binary() returns nil or a path, never errors")
eq(type(ls.available()), "boolean", "available() is a boolean")
eq(ls.available(), bin ~= nil, "available() agrees with binary()")

-- the explicit override is honoured (create a stand-in binary, point at it)
do
  local real = os.getenv
  local fake = os.tmpname()
  local f = io.open(fake, "w"); f:write("#!/bin/sh\n"); f:close()
  os.getenv = function(n) -- luacheck: ignore
    if n == "BOGGART_LLM_STATION" then return fake end
    return real(n)
  end
  eq(ls.binary(), fake, "binary() honours the BOGGART_LLM_STATION override")
  ok(ls.available(), "available() true when the override points at a real file")
  os.getenv = real -- luacheck: ignore
  os.remove(fake)
end

-- autostart is always safe and returns a boolean
do
  local okc, res = pcall(ls.autostart)
  ok(okc, "autostart never raises")
  eq(type(res), "boolean", "autostart returns a boolean")
  local ok2, res2 = pcall(ls.autostart)
  ok(ok2, "a second autostart never raises")
  eq(type(res2), "boolean", "a second autostart still returns a boolean")
  if res then eq(res2, true, "a second autostart is a no-op once connected") end
  -- when LLM Station is not installed here, it must be a dormant no-op
  if not ls.available() then
    eq(res, false, "autostart is a no-op when llm-station is absent")
    local names, err = ls.attach()
    ok(names == nil and type(err) == "string", "attach reports why it could not connect")
  end
end

-- BSTAT-32: an installed binary beats a source build; builds only with
-- dev_builds; neither -> nil and the report says "llm-station not installed".
do
  local home = os.tmpname(); os.remove(home)
  local made = {}
  local function touch(p)
    local dir = p:match("^(.*)/[^/]+$")
    sys.mkdir_p(dir)
    local f = assert(io.open(p, "w")); f:write("#!/bin/sh\n"); f:close()
    made[#made + 1] = p
  end
  local noenv = function() return nil end
  local base = { home = home, getenv = noenv, path_lookup = function() return nil end, system_dirs = {} }
  local function with(extra)
    local o = {}; for k, v in pairs(base) do o[k] = v end
    for k, v in pairs(extra or {}) do o[k] = v end
    return o
  end
  local build = home .. "/llm-station/build-mcp/llm-station"
  touch(build)
  local p, why = ls.locate(with{ dev_builds = false })
  ok(p == nil and why == "llm-station not installed", "a source build alone is ignored without dev_builds")
  local rows = ls.report(".", with{ dev_builds = false })
  eq(rows[1][2], "llm-station not installed", "report names a missing install")
  local dp, dsrc = ls.locate(with{ dev_builds = true })
  ok(dp == build and dsrc == "dev_build", "dev_builds opts into a source build and records the source")
  local inst = home .. "/.local/opt/llm-station/current/bin/llm-station"
  touch(inst)
  local ip, isrc = ls.locate(with{ dev_builds = true })
  ok(ip == inst and isrc == "installed", "an installed binary beats a newer source build")
  local sys_dir = home .. "/brew/bin"
  touch(sys_dir .. "/llm-station")
  local sp, ssrc = ls.locate(with{ system_dirs = { sys_dir }, home = home .. "/none" })
  ok(sp == sys_dir .. "/llm-station" and ssrc == "system", "a Homebrew/system bin dir is found")
  local onp = home .. "/onpath/llm-station"; touch(onp)
  local pp, psrc = ls.locate(with{ path_lookup = function() return onp end, system_dirs = { sys_dir } })
  ok(pp == onp and psrc == "path", "PATH beats the per-user install")
  -- the setting can name the checkout: a source tree kept anywhere is found
  local other = home .. "/src/station-dev/build-x/llm-station"
  touch(other)
  local op, osrc = ls.locate(with{ home = home .. "/none", dev_builds = home .. "/src/station-dev" })
  ok(op == other and osrc == "dev_build", "dev_builds given a path searches that checkout")
  local gp = ls.locate(with{ home = home .. "/none",
    getenv = function(n) if n == "BOGGART_STATION_DEV_BUILDS" then return home .. "/src/station-dev/" end end })
  eq(gp, other, "BOGGART_STATION_DEV_BUILDS given a path searches that checkout")
  ok(ls.locate(with{ home = home .. "/none", dev_builds = "off" }) == nil, "a word other than on is off")
  local ep, esrc = ls.locate(with{ getenv = function(n) if n == "BOGGART_LLM_STATION" then return build end end })
  ok(ep == build and esrc == "env", "the env override wins over everything")
  -- leave nothing behind: files, then their now-empty parent dirs
  for i = #made, 1, -1 do
    os.remove(made[i])
    local d = made[i]:match("^(.*)/[^/]+$")
    while d and #d > #home do os.remove(d); d = d:match("^(.*)/[^/]+$") end
  end
  os.remove(home)
end

-- BSTAT-32: daemon ownership. A daemon boggart did not start is reported as
-- external with its pid, and stop/restart refuse it.
do
  local saved = { port = ls.port, pid = ls.listener_pid, cmd = ls.cmdline, locate = ls.locate }
  local saved_store = bog.store
  local mem = {}
  bog.store = { kv_get = function(k) return mem[k] end, kv_set = function(k, v) mem[k] = v end }
  ls.port = function() return 7700 end
  ls.listener_pid = function() return 4242 end
  ls.cmdline = function() return "llm-station mcp --workspace /x" end
  ls.locate = function() return "/fake/llm-station", "installed" end
  local d = ls.daemon(".")
  ok(d.owner == "external" and d.pid == 4242 and d.port == 7700, "unclaimed daemon is external, with pid")
  local rows = ls.report(".")
  ok(rows[2][2]:match("^external, pid 4242") ~= nil, "report shows the external daemon's pid")
  local stn = require("stationlink")
  local okc, why = stn.stop(".")
  ok(okc == nil and tostring(why):match("^refusing") and tostring(why):match("4242"),
    "stop refuses a daemon boggart did not start")
  eq(ls.claim("."), 4242, "claim records the listening pid")
  eq(ls.daemon(".").owner, "boggart", "a claimed daemon is Boggart-owned")
  ok(ls.report(".")[2][2]:match("^Boggart%-owned") ~= nil, "report shows Boggart-owned")
  ls.listener_pid = function() return 5555 end
  eq(ls.daemon(".").owner, "external", "a replaced daemon (new pid) is external again")
  ls.listener_pid = function() return nil end
  eq(ls.daemon(".").owner, "none", "nothing listening reports none")
  ls.port, ls.listener_pid, ls.cmdline, ls.locate = saved.port, saved.pid, saved.cmd, saved.locate
  bog.store = saved_store
end

io.write(string.format("llmstation: %d passed, %d failed\n", passed, failed))
if failed > 0 then os.exit(1) end
