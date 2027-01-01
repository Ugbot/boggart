-- service_cli.lua -- `boggart service install|status|uninstall` (BMUX-218)
-- with a scratch HOME and stand-in launchctl/systemctl only: nothing here
-- talks to the real service managers or loads a real unit.
--
--   #6259 install --dry-run prints a launchd plist (--platform macos) and a
--         systemd user unit (--platform linux) that run `boggart serve` with a
--         fixed BOGGART_HOME and BOGGART_SERVE_TOKEN_FILE, and writes nothing.
--         No token is printed or put in the unit.
--   #6260 install writes the unit and a 0600 token file and asks the stand-in
--         manager to load it; status reports installed and loaded, and
--         running once a serve started the way the unit says answers on the
--         port with that token; uninstall asks the manager to stop it and
--         removes the unit (the token file stays unless --purge-token).
--   A serve given an unreadable BOGGART_SERVE_TOKEN_FILE refuses to start.
local json = require("json")
local fails = 0
local function ck(ok, msg) if not ok then fails = fails + 1; io.write("  FAIL: ", msg, "\n") end; return ok end
local function eq(a, b, msg) return ck(a == b, string.format("%s (got %s, want %s)", msg, tostring(a), tostring(b))) end
local function oneline(s) return (tostring(s or ""):gsub("\n", " | "):sub(1, 600)) end

local bin = os.getenv("BOGGART_TEST_BIN")
if not (bin and bin ~= "" and package.config:sub(1, 1) == "/") then
  io.write("service_cli: skipped (needs BOGGART_TEST_BIN and a POSIX shell)\n")
  os.exit(77)
end
local function q(s) return "'" .. tostring(s):gsub("'", "'\\''") .. "'" end
local function sh(cmd) local p = io.popen(cmd .. " 2>&1"); local s = p:read("a"); p:close(); return s end
local function shc(cmd)
  local p = io.popen(cmd .. " 2>&1; echo \"::$?\""); local s = p:read("a"); p:close()
  local body, code = s:match("^(.-)::(%d+)%s*$")
  return body or s, tonumber(code)
end
-- stdout only
local function shout(cmd)
  local p = io.popen("(" .. cmd .. ") 2>/dev/null; echo \"::$?\""); local s = p:read("a"); p:close()
  local body, code = s:match("^(.-)::(%d+)%s*$")
  return body or s, tonumber(code)
end
local function read(path) local f = io.open(path, "r"); if not f then return nil end; local s = f:read("a"); f:close(); return s end
local function write(path, s) local f = assert(io.open(path, "w")); f:write(s); f:close() end
local function mode_of(path)
  return (sh("stat -c %a " .. q(path) .. " 2>/dev/null || stat -f %Lp " .. q(path)):gsub("%s+$", ""))
end

math.randomseed(os.time() + math.floor(os.clock() * 1e6))
local root = dofile("tests/scratch_guard.lua").dir("service")
local home, bh = root .. "/home", root .. "/bh"
sys.mkdir_p(home); sys.mkdir_p(bh)
os.execute(string.format("chmod 700 %q %q %q", root, home, bh))
-- stand-in service managers: log every call; `print`/`is-active` answer loaded
local log = root .. "/manager.log"
local fake = root .. "/fake-manager.sh"
write(fake, "#!/bin/sh\nprintf '%s\\n' \"$*\" >> " .. q(log) .. "\n"
  .. "case \"$1 $2\" in\n  'print '*) exit 0;;\n  '--user is-active') echo active; exit 0;;\n"
  .. "  '--user restart') [ ! -e " .. q(root .. "/refuse") .. " ] || { echo 'bad unit file setting'; exit 1; };;\nesac\nexit 0\n")
os.execute("chmod 755 " .. q(fake))
local env = string.format("env -u BOGGART_SERVE_TOKEN -u BOGGART_SERVE_TOKEN_FILE -u XDG_CONFIG_HOME HOME=%q "
  .. "BOGGART_HOME=%q BOGGART_LAUNCHCTL=%q BOGGART_SYSTEMCTL=%q", home, bh, fake, fake)
local function svc(args) return shout(string.format("cd %q && %s %q service %s </dev/null", root, env, bin, args)) end

local pid
local function body()
  local port = math.random(20000, 60000)

  -- ---- #6259: dry runs ----
  local mac, c1 = svc("install --dry-run --platform macos --port " .. port)
  eq(c1, 0, "dry run (macos) exits 0")
  ck(mac:find("<plist", 1, true) and mac:find("<key>Label</key>", 1, true), "a launchd plist [" .. oneline(mac) .. "]")
  ck(mac:find("<string>serve</string>", 1, true) and mac:find("<string>" .. port .. "</string>", 1, true),
    "it runs boggart serve on the port")
  ck(mac:find("<key>BOGGART_HOME</key>\n    <string>" .. bh .. "</string>", 1, true), "with the fixed home")
  ck(mac:find("<key>BOGGART_SERVE_TOKEN_FILE</key>\n    <string>" .. bh .. "/serve/service.token</string>", 1, true),
    "and the token file")
  ck(mac:find("<string>" .. bin .. "</string>", 1, true), "the binary is this one")
  local lin, c2 = svc("install --dry-run --platform linux --port " .. port .. " --name two")
  eq(c2, 0, "dry run (linux) exits 0")
  ck(lin:find("[Service]", 1, true) and lin:find("WantedBy=default.target", 1, true), "a systemd user unit [" .. oneline(lin) .. "]")
  ck(lin:find('ExecStart="' .. bin .. '" serve --host "127.0.0.1" --port ' .. port, 1, true), "ExecStart runs serve")
  ck(lin:find('Environment="BOGGART_HOME=' .. bh .. '"', 1, true), "Environment has the home")
  ck(lin:find('Environment="BOGGART_SERVE_TOKEN_FILE=' .. bh .. '/serve/service-two.token"', 1, true),
    "and the named token file")
  local undry, cu0 = svc("uninstall --dry-run --platform macos")
  eq(cu0, 0, "uninstall --dry-run exits 0 [" .. oneline(undry) .. "]")
  eq(sys.stat(bh .. "/boggart.db"), nil, "a dry run makes no store in BOGGART_HOME")
  -- .cache: Apple's translator makes ~/.cache/rosetta for any x86-64 program it starts
  eq(sh("find " .. q(home) .. " -mindepth 1 -not -path '*/.cache*' | wc -l"):gsub("%s+", ""), "0", "a dry run writes no unit")
  ck(not read(bh .. "/serve/service.token") and not read(bh .. "/serve/service-two.token"), "nor a token file")
  eq(read(log), nil, "a dry run calls no service manager")

  -- ---- #6260: install, status, uninstall (stand-in manager) ----
  local out, c3 = svc("install --platform macos --port " .. port)
  eq(c3, 0, "install exits 0 [" .. oneline(out) .. "]")
  local plist = home .. "/Library/LaunchAgents/boggart.serve.plist"
  ck(read(plist) and read(plist):find("<plist", 1, true), "the plist is written under HOME/Library/LaunchAgents")
  local tfile = bh .. "/serve/service.token"
  local tok = (read(tfile) or ""):match("^(%x+)")
  ck(tok and #tok >= 32, "a token file with a token")
  eq(mode_of(tfile), "600", "the token file is 0600")
  eq(mode_of(bh .. "/serve"), "700", "its directory is 0700")
  ck(not (read(plist) or ""):find(tok or "-", 1, true) and not out:find(tok or "-", 1, true),
    "the token is neither in the unit nor in the output")
  ck((read(log) or ""):find("bootstrap gui/%d+ " .. plist:gsub("%p", "%%%0")), "launchctl bootstrap was asked [" .. oneline(read(log)) .. "]")

  local st, c4 = svc("status --json --platform macos")
  eq(c4, 0, "status exits 0")
  local okj, s = pcall(json.decode, st)
  s = okj and type(s) == "table" and s or {}
  eq(s.installed, true, "status: installed [" .. oneline(st) .. "]")
  eq(s.loaded, true, "status: loaded (per the manager)")
  eq(s.running, false, "status: not running before a serve answers")
  eq(s.port, port, "status reads the port from the unit")

  -- start the serve the way the unit does: the fixed home and token file
  local slog = root .. "/serve.log"
  local p = io.popen(string.format("(cd %q && exec %s BOGGART_SERVE_TOKEN_FILE=%q %q serve --host 127.0.0.1 --port %d "
    .. ">>%q 2>&1 </dev/null) & echo $!", bh, env, tfile, bin, port, slog), "r")
  pid = tonumber(p:read("l")); p:close()
  local up
  for _ = 1, 200 do
    up = (read(slog) or ""):find("serving on", 1, true)
    if up then break end
    os.execute("sleep 0.1")
  end
  ck(up, "the serve came up with the token file [" .. oneline(read(slog)) .. "]")
  ck(not (read(slog) or ""):find(tok or "-", 1, true), "the serve does not print the file's token")
  local hc = sh(string.format("curl -s -o /dev/null -w '%%{http_code}' -H %s http://127.0.0.1:%d/threads",
    q("Authorization: Bearer " .. tostring(tok)), port))
  eq(hc, "200", "the file's token opens the serve")
  st = svc("status --json --platform macos")
  okj, s = pcall(json.decode, st)
  eq(okj and s.running, true, "status: running once the serve answers [" .. oneline(st) .. "]")
  local human = svc("status --platform macos")
  ck(human:find("running: yes", 1, true), "status in words says running [" .. oneline(human) .. "]")

  out = svc("uninstall --platform macos")
  ck(not read(plist), "uninstall removes the plist [" .. oneline(out) .. "]")
  ck((read(log) or ""):find("bootout gui/%d+/boggart%.serve\n"), "launchctl bootout was asked")
  ck(read(tfile), "the token file stays without --purge-token")
  st = svc("status --json --platform macos")
  okj, s = pcall(json.decode, st)
  eq(okj and s.installed, false, "status: not installed after uninstall")

  -- linux: the same through the stand-in systemctl
  out, c3 = svc("install --platform linux --no-load --port " .. port)
  eq(c3, 0, "install (linux, --no-load) exits 0")
  local unit = home .. "/.config/systemd/user/boggart-serve.service"
  ck(read(unit), "the unit is written under HOME/.config/systemd/user")
  ck(not (read(log) or ""):find("enable", 1, true), "--no-load does not enable it")
  out, c3 = svc("install --platform linux --port " .. port)
  -- a restart, since `enable --now` leaves a running serve on its old port and
  -- exits 0 for a unit that cannot start (scripts/qualify/service.sh)
  ck((read(log) or ""):find("--user enable boggart-serve.service\n--user restart boggart-serve.service\n", 1, true),
    "systemctl --user enable, then restart, were asked [" .. oneline(read(log)) .. "]")
  ck(out:find("journalctl --user -u boggart-serve.service", 1, true) and not out:find("serve.log", 1, true),
    "the log is the journal's [" .. oneline(out) .. "]")
  write(root .. "/refuse", "")
  out, c3 = shc(string.format("cd %q && %s %q service install --platform linux --port %d </dev/null", root, env, bin, port))
  os.remove(root .. "/refuse")
  ck(c3 == 1 and out:find("not started: systemctl --user restart: bad unit file setting", 1, true),
    "a unit systemd does not start is not reported as started [" .. oneline(out) .. "]")
  st = svc("status --json --platform linux")
  okj, s = pcall(json.decode, st)
  eq(okj and s.loaded, true, "status (linux): loaded")
  out = svc("uninstall --platform linux --purge-token")
  ck(not read(unit), "uninstall removes the unit")
  ck((read(log) or ""):find("--user disable --now boggart-serve.service", 1, true), "systemctl --user disable --now was asked")
  ck(not read(tfile), "--purge-token removes the token file")

  -- a serve with an unreadable token file refuses to start
  os.execute(string.format("kill -TERM %d 2>/dev/null", pid))
  for _ = 1, 100 do if not os.execute(string.format("kill -0 %d 2>/dev/null", pid)) then break end; os.execute("sleep 0.1") end
  os.execute(string.format("kill -KILL %d 2>/dev/null", pid)); pid = nil
  local r, rc = shc(string.format("cd %q && %s BOGGART_SERVE_TOKEN_FILE=%q %q serve --port 0 </dev/null",
    bh, env, root .. "/missing.token", bin))
  ck(rc ~= 0 and r:find("BOGGART_SERVE_TOKEN_FILE", 1, true), "a missing token file stops the serve [" .. oneline(r) .. "]")

  -- a home with '--' (an XML comment may not hold one) and a binary path with
  -- '$' (systemd expands it in ExecStart) (BMUX-297)
  local odd = root .. "/my--odd---home"
  sys.mkdir_p(odd)
  out, c3 = svc("install --platform macos --no-load --port " .. port .. " --name odd --home " .. q(odd))
  eq(c3, 0, "install with a home holding '--' [" .. oneline(out) .. "]")
  local oddplist = read(home .. "/Library/LaunchAgents/boggart.serve.odd.plist") or ""
  local comment = oddplist:match("<!%-%-(.-)%-%->") or ""
  ck(comment:find("boggart-service", 1, true) and not comment:find("--", 1, true), "the comment holds no '--' [" .. comment .. "]")
  st = svc("status --json --platform macos --name odd")
  okj, s = pcall(json.decode, st)
  s = okj and type(s) == "table" and s or {}
  eq(s.home, odd, "status reads the home back exactly")
  eq(s.token_file, odd .. "/serve/service-odd.token", "and the token file")
  out = svc("uninstall --platform macos --name odd --purge-token")
  ck(not read(odd .. "/serve/service-odd.token"), "so --purge-token finds the token file [" .. oneline(out) .. "]")
  local dollar = svc("install --dry-run --platform linux --port " .. port .. " --bin " .. q("/opt/a$HOME/boggart")
    .. " --home " .. q(root .. "/h$x"))
  -- systemd takes the program path literally ($$ would be two dollars) and
  -- expands only the arguments after it
  ck(dollar:find('ExecStart="/opt/a$HOME/boggart" serve', 1, true), "ExecStart's program keeps its $ [" .. oneline(dollar) .. "]")
  ck(dollar:find('Environment="BOGGART_HOME=' .. root .. '/h$x"', 1, true), "Environment, which is not expanded, does not")
  local quoted, cq = shc(string.format("cd %q && %s %q service install --dry-run --platform linux --bin %s </dev/null",
    root, env, bin, q('/opt/a "b"/boggart')))
  ck(cq == 2 and quoted:find("quote or a backslash", 1, true), "a program path systemd would refuse is refused first [" .. oneline(quoted) .. "]")
  -- the captured PATH: absolute directories, each once
  local pathed = shout(string.format("cd %q && PATH=%s:.::/usr/bin:rel/bin:/bin:/usr/bin %s %q service install --dry-run --platform linux </dev/null",
    root, "/usr/bin", env, bin))
  ck(pathed:find('Environment="PATH=/usr/bin:/bin"', 1, true), "the unit's PATH drops relative, empty and repeated entries ["
    .. oneline(pathed:match("PATH=[^\n]*")) .. "]")

  -- usage
  local _, cu = shc(string.format("%s %q service bogus </dev/null", env, bin))
  eq(cu, 2, "an unknown verb is a usage error")
end

local okr, e = xpcall(body, debug.traceback)
if pid then
  os.execute(string.format("kill -TERM %d 2>/dev/null", pid)); os.execute("sleep 1")
  os.execute(string.format("kill -KILL %d 2>/dev/null", pid))
end
if not okr then fails = fails + 1; io.write("  FAIL: error: ", tostring(e), "\n") end
if fails == 0 then
  sh("rm -rf " .. q(root))
  io.write("ok  service_cli\n")
  os.exit(0)
end
io.write(string.format("FAIL service_cli: %d check(s) failed (logs in %s)\n", fails, root))
os.exit(1)
