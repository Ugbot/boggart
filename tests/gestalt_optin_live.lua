-- gestalt_optin_live.lua -- the built binary, booted for real in an isolated
-- home with GESTALT_URL unset, sends nothing to the old default addresses and
-- prints no 'gestalt:' line (BBONE-71). tests/gestalt_optin.lua proves the
-- client's logic with stubs; this one proves boot as shipped, so a default
-- URL that came back anywhere on the boot path would be caught.
--
-- Two witnesses: TCP listeners on 127.0.0.1:8080 and :17880 (the defaults the
-- client used to fall back to), bound when the port is free, and a spy
-- extension (tests/fixtures/gestalt_spy_ext.lua) that records every
-- http.request and log line made after extensions load, which is before boot
-- registers the client. A control run with GESTALT_URL pointed at a listener
-- of our own shows both witnesses do see a probe when one is sent.
local uv = require("uv")
local proc = require("proc")

if package.config:sub(1, 1) == "\\" then
  io.write("gestalt_optin_live: skipped (needs a POSIX shell)\n")
  os.exit(77)
end

local passed, failed = 0, 0
local function ok(cond, name)
  if cond then passed = passed + 1
  else failed = failed + 1; io.write("FAIL: ", name, "\n") end
end
local function q(s) return "'" .. tostring(s):gsub("'", "'\\''") .. "'" end
local function slurp(p)
  local f = io.open(p); if not f then return "" end
  local s = f:read("a"); f:close(); return s
end

-- Listeners. A connection is counted and closed at once, so a probe fails fast.
local hits = {}
local function listen(port)
  local srv = uv.new_tcp()
  if not srv:bind("127.0.0.1", port) then srv:close(); return nil end
  -- libuv may defer EADDRINUSE from bind to listen, so check both.
  local name = srv:getsockname()
  if not name then srv:close(); return nil end
  local bound = name.port -- port 0 asks for an ephemeral one
  local okl = srv:listen(16, function()
    local c = uv.new_tcp()
    if srv:accept(c) then hits[bound] = (hits[bound] or 0) + 1 end
    c:close()
  end)
  if not okl then srv:close(); return nil end
  return srv, bound
end

local servers, watched = {}, {}
for _, port in ipairs({ 8080, 17880 }) do
  local srv = listen(port)
  if srv then servers[#servers + 1] = srv; watched[#watched + 1] = port
  else io.write("note: 127.0.0.1:", port, " is in use here; the spy alone witnesses it\n") end
end
local ctl_srv, ctl_port = listen(0)
assert(ctl_srv, "an ephemeral listener")
servers[#servers + 1] = ctl_srv

-- Under the suite's own HOME (build/testhome/<suite>), reused run to run.
local root = (os.getenv("HOME") or ".") .. "/gestalt-live"
local spy_ext = uv.cwd() .. "/tests/fixtures/gestalt_spy_ext.lua"

-- One real boot: `boggart tracker list` passes the boot gate that registers
-- the client and needs no model. Everything it can read lives under `home`.
local function boot(name, gestalt_url)
  local home = root .. "/" .. name
  sys.mkdir_p(root); uv.fs_mkdir(home, 448)
  local spy = home .. "/spy.log"
  local f = assert(io.open(spy, "w")); f:close() -- a fresh record each run
  local env = {
    "HOME=" .. home, "BOGGART_HOME=" .. home .. "/.boggart",
    "PATH=" .. (os.getenv("PATH") or "/usr/bin:/bin"),
    "BOGGART_EXTENSIONS=" .. spy_ext, "GESTALT_SPY_FILE=" .. spy,
  }
  if gestalt_url then env[#env + 1] = "GESTALT_URL=" .. gestalt_url end
  local parts = {}
  for _, e in ipairs(env) do parts[#parts + 1] = q(e) end
  local cmd = "cd " .. q(home) .. " && env -i " .. table.concat(parts, " ") .. " "
    .. q(uv.exepath()) .. " tracker list 2>&1"
  local r = proc.run(cmd, 60)
  for _ = 1, 20 do uv.run("nowait") end -- take any accept still queued
  return r, slurp(spy)
end

local function count(s, pat)
  local n = 0
  for _ in s:gmatch(pat) do n = n + 1 end
  return n
end

-- ---- GESTALT_URL unset: silence ----------------------------------------------
local r, spy = boot("unset", nil)
ok(not r.timed_out, "unset boot finished")
ok(spy:find("loaded tracker", 1, true) ~= nil, "spy extension loaded in the real boot -- got: " .. spy)
ok(count(spy, "request [^\n]*:8080") == 0, "unset: no http.request to :8080")
ok(count(spy, "request [^\n]*:17880") == 0, "unset: no http.request to :17880")
ok(count(spy, "request [^\n]*/api/v1/") == 0, "unset: no Gestalt API request at all")
ok(count(spy, "log gestalt:") == 0, "unset: no 'gestalt:' log line")
ok(not r.out:find("gestalt:", 1, true), "unset: no 'gestalt:' line on the terminal -- got: " .. r.out)
for _, port in ipairs(watched) do
  ok((hits[port] or 0) == 0, "unset: listener on :" .. port .. " saw no connection")
end

-- ---- control: GESTALT_URL set to our listener ---------------------------------
local before = hits[ctl_port] or 0
r, spy = boot("set", "http://127.0.0.1:" .. ctl_port)
ok(not r.timed_out, "set boot finished")
ok(spy:find("request http://127.0.0.1:" .. ctl_port .. "/api/v1/compute", 1, true) ~= nil,
  "set: the spy sees the probe to GESTALT_URL -- got: " .. spy)
ok((hits[ctl_port] or 0) > before, "set: the listener sees the probe")
for _, port in ipairs(watched) do
  ok((hits[port] or 0) == 0, "set: still nothing on :" .. port)
end

-- ---- a verb that only talks to a serve: no probe, nothing on stderr (BMUX-279) --
do
  local SG = dofile("tests/scratch_guard.lua")("gol", "/tmp")
  local home, sock, errs = SG.root .. "/home", SG.root .. "/s", SG.root .. "/err"
  uv.fs_mkdir(home, 448)
  local base = "env -i PATH=" .. q(os.getenv("PATH") or "/usr/bin:/bin") .. " HOME=" .. q(home)
    .. " BOGGART_HOME=" .. q(home .. "/.boggart")
  local daemon = proc.start("exec " .. base .. " " .. q(uv.exepath()) .. " serve --socket " .. q(sock)
    .. " > " .. q(SG.root .. "/serve.log") .. " 2>&1", 300)
  local at, list = uv.hrtime() + 60e9, nil -- bounds a hang
  before = hits[ctl_port] or 0
  repeat
    list = proc.run("cd " .. q(home) .. " && " .. base .. " GESTALT_URL=http://127.0.0.1:" .. ctl_port .. " "
      .. q(uv.exepath()) .. " thread list --json --socket " .. q(sock) .. " 2> " .. q(errs), 60)
    for _ = 1, 20 do uv.run("nowait") end
  until list.code == 0 or uv.hrtime() > at
  ok(list.code == 0 and list.out:find("threads", 1, true) ~= nil, "thread list answers -- got: " .. list.out .. slurp(errs))
  ok(slurp(errs) == "", "thread list: nothing on stderr -- got: " .. slurp(errs))
  ok((hits[ctl_port] or 0) == before, "thread list: no connection to GESTALT_URL")
  daemon:kill(); daemon:wait()
  -- with no serve the command is the serve, and its turns may use the tools
  proc.run("cd " .. q(home) .. " && " .. base .. " GESTALT_URL=http://127.0.0.1:" .. ctl_port .. " "
    .. q(uv.exepath()) .. " thread list --json 2>&1", 60)
  for _ = 1, 20 do uv.run("nowait") end
  ok((hits[ctl_port] or 0) > before, "thread list without a serve: the in-process serve connects")
  for _, left in ipairs(SG.finish()) do ok(false, left) end
end

for _, s in ipairs(servers) do s:close() end
uv.run("nowait")

io.write(string.format("gestalt_optin_live: %d passed, %d failed (listeners on %s)\n",
  passed, failed, #watched > 0 and table.concat(watched, ",") or "none: ports in use"))
if failed > 0 then os.exit(1) end
