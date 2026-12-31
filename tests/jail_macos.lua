-- tests/jail_macos.lua -- `boggart jail` (src/ljail.c, BSWARM-32): one program
-- run inside the OS sandbox a JSON profile describes.
--
--   * a write inside write_roots lands; one outside fails and leaves no file
--   * read_deny keeps a credential file unreadable, its neighbours readable
--   * network deny refuses a connection to a local listener; loopback allows it
--   * a hidden file is neither read nor written, nor by moving a folder it is
--     in; a Unix socket outside the write roots and a denied port are refused
--   * an unknown profile field is exit 2, and the program never runs
--
-- The work happens where tests/jail_fixture.lua says, not in the temp dir: the
-- temp dirs are writable inside the jail, so an "outside" there would pass.
-- Skips (77) where this build has no jail backend or the OS will not apply
-- one (already inside a sandbox that forbids nesting), and says which.
local uv = require("uv")
local json = require("json")

local bin = os.getenv("BOGGART_TEST_BIN")
local backend = sys.caps().jail
if not (bin and bin ~= "" and backend == "seatbelt") then
  io.write("jail_macos: skipped (needs BOGGART_TEST_BIN and the seatbelt backend; this build has ",
    tostring(backend or "none"), ")\n")
  os.exit(77)
end

local fails, passes = 0, 0
local function ck(ok, msg)
  if ok then passes = passes + 1 else fails = fails + 1; io.write("  FAIL: ", msg, "\n") end
end
local function oneline(s) return (tostring(s or ""):gsub("\n", " | "):sub(1, 300)) end

local base, nowhere = dofile("tests/jail_fixture.lua")("jail", #"/outside/s")
if nowhere then
  io.write("jail_macos: skipped (", nowhere, ")\n")
  os.exit(77)
end
local work, outside = base .. "/work", base .. "/outside"
sys.mkdir_p(work); sys.mkdir_p(outside)
local function write_file(path, s) local f = assert(io.open(path, "w")); f:write(s); f:close() end

-- jail(profile, argv) -> output (stdout+stderr), exit code
local function jail(profile, argv)
  local args = { bin, "jail", "--profile", type(profile) == "string" and profile or json.encode(profile), "--" }
  for _, a in ipairs(argv) do args[#args + 1] = a end
  local r = require("proc").run({ argv = args, timeout_s = 30 })
  return r.out or "", r.code
end

-- Can the OS apply one here at all?
local probe_out, probe_code = jail({ write_roots = { work } }, { "/usr/bin/true" })
if probe_code == 125 then
  io.write("jail_macos: skipped (the OS refused to apply a sandbox here: ", oneline(probe_out), ")\n")
  sys.rmtree(base)
  os.exit(77)
end
ck(probe_code == 0, "a jailed /usr/bin/true exits 0 [" .. oneline(probe_out) .. "]")

-- ---- writes ------------------------------------------------------------------
local P = { write_roots = { work }, network = "deny" }
local out, code = jail(P, { "/bin/sh", "-c", "echo in > " .. work .. "/inside.txt" })
ck(code == 0 and sys.stat(work .. "/inside.txt") == "file", "a write inside write_roots lands [" .. oneline(out) .. "]")
out, code = jail(P, { "/bin/sh", "-c", "echo out > " .. outside .. "/escape.txt" })
ck(code ~= 0, "a write outside write_roots fails (exit " .. tostring(code) .. ")")
ck(sys.stat(outside .. "/escape.txt") == nil, "the file outside is absent")
ck(out:find("Operation not permitted", 1, true) ~= nil, "the program sees EPERM [" .. oneline(out) .. "]")
-- through a relative path from inside the root
out, code = jail(P, { "/bin/sh", "-c", "cd " .. work .. " && echo out > ../outside/rel.txt" })
ck(code ~= 0 and sys.stat(outside .. "/rel.txt") == nil, "'../' out of the root is refused too")
-- /dev/null stays writable: every shell redirects to it
out, code = jail(P, { "/bin/sh", "-c", "echo x > /dev/null && echo fine" })
ck(code == 0 and out:find("fine", 1, true), "/dev/null is writable [" .. oneline(out) .. "]")
-- ---- terminals ---------------------------------------------------------------
-- a program may open one of its own (script, expect, a test of a terminal
-- program) and write to the one it runs in, but not to the person's others
do
  out, code = jail(P, { "/usr/bin/script", "-q", "/dev/null", "/bin/sh", "-c", "echo to-my-tty > $(tty) && tty" })
  ck(code == 0 and out:find("to-my-tty", 1, true) and out:find("/dev/ttys%d"), "a sandboxed program opens a terminal [" .. oneline(out) .. "]")
  local at = work .. "/theirs"
  local prof = "'" .. json.encode(P) .. "'"
  -- another terminal, with a jailed command in it that writes to it by name, open until told
  os.execute(string.format("(/usr/bin/script -q /dev/null /bin/sh -c '\"$0\" jail --profile \"$1\" -- /bin/sh -c \"echo x > $(tty)\"; "
    .. "echo $? > \"$2.own\"; tty > \"$2.tmp\"; mv \"$2.tmp\" \"$2\"; n=0; while [ -e \"$2\" ] && [ $n -lt 300 ]; do sleep 0.1; n=$((n+1)); done' "
    .. "'%s' %s '%s' </dev/null >/dev/null 2>&1 &)", bin, prof, at))
  for _ = 1, 200 do if sys.stat(at) then break end; uv.sleep(50) end
  local theirs = (require("util").read_file(at) or ""):match("/dev/ttys%d+")
  ck(theirs ~= nil, "another terminal is open")
  ck((require("util").read_file(at .. ".own") or ""):match("%d+") == "0", "a jailed command writes to the terminal it runs in, by its name")
  if theirs then
    out, code = jail(P, { "/bin/sh", "-c", "echo x > " .. theirs })
    ck(code ~= 0 and out:find("Operation not permitted", 1, true), "and not to another one [" .. oneline(out) .. "]")
  end
  os.remove(at)
end
-- tmp=false (read-only mode) keeps the temp dirs closed as well
local tmpdir = os.getenv("TMPDIR") or "/tmp"
local probe_tmp = tmpdir:gsub("/+$", "") .. "/jail-probe-" .. tostring(sys.pid())
out, code = jail({ write_roots = {}, tmp = false }, { "/bin/sh", "-c", "echo x > " .. probe_tmp })
ck(code ~= 0 and sys.stat(probe_tmp) == nil, "tmp=false: the temp dir is not writable")
out, code = jail({ write_roots = {} }, { "/bin/sh", "-c", "echo x > " .. probe_tmp })
ck(code == 0 and sys.stat(probe_tmp) == "file", "tmp defaults on: the temp dir is writable [" .. oneline(out) .. "]")
os.remove(probe_tmp)

-- ---- read_deny ---------------------------------------------------------------
write_file(work .. "/.env", "SECRET=1\n")
write_file(work .. "/plain.txt", "plain\n")
local R = { write_roots = { work }, read_deny = { "**/.env", "**/.ssh/**" } }
out, code = jail(R, { "/bin/cat", work .. "/.env" })
ck(code ~= 0 and not out:find("SECRET", 1, true), "read_deny **/.env: .env is unreadable [" .. oneline(out) .. "]")
out, code = jail(R, { "/bin/cat", work .. "/plain.txt" })
ck(code == 0 and out:find("plain", 1, true), "read_deny leaves other files readable [" .. oneline(out) .. "]")
sys.mkdir_p(work .. "/.ssh")
write_file(work .. "/.ssh/id_x", "KEY\n")
out, code = jail(R, { "/bin/cat", work .. "/.ssh/id_x" })
ck(code ~= 0 and not out:find("KEY", 1, true), "read_deny **/.ssh/**: a key under it is unreadable")
out, code = jail(R, { "/bin/sh", "-c", "echo y > " .. work .. "/.env" })
ck(code ~= 0, "a read_deny path cannot be written either")

-- ---- network -----------------------------------------------------------------
-- A listener on this loop; the jailed curl runs while proc.run turns it.
local server = uv.new_tcp()
assert(uv.tcp_bind(server, "127.0.0.1", 0))
local port = uv.tcp_getsockname(server).port
local function answer(server, c)
  uv.accept(server, c)
  uv.read_start(c, function(err, chunk)
    if chunk then
      uv.write(c, "HTTP/1.0 200 OK\r\nContent-Length: 5\r\nConnection: close\r\n\r\nhello", function() uv.close(c) end)
      uv.read_stop(c)
    elseif not uv.is_closing(c) then uv.close(c) end
  end)
end
uv.listen(server, 16, function() answer(server, uv.new_tcp()) end)
local url = "http://127.0.0.1:" .. tostring(port) .. "/"
out, code = jail({ network = "deny" }, { "/usr/bin/curl", "-sS", "-m", "5", url })
ck(code ~= 0 and not out:find("hello", 1, true), "network deny: a local listener is unreachable [" .. oneline(out) .. "]")
out, code = jail({ network = "loopback" }, { "/usr/bin/curl", "-sS", "-m", "5", url })
ck(code == 0 and out:find("hello", 1, true), "network loopback: the local listener answers [" .. oneline(out) .. "]")
out, code = jail({ network = "allow" }, { "/usr/bin/curl", "-sS", "-m", "5", url })
ck(code == 0 and out:find("hello", 1, true), "network allow: the local listener answers")
uv.close(server)
-- loopback keeps every non-loopback address closed (checked on the policy:
-- the test must not depend on reaching the internet)
local pr = require("proc").run({ argv = { bin, "jail", "--profile", '{"network":"loopback"}', "--print" } })
ck(pr.code == 0 and pr.out:find("(deny network-outbound (remote ip))", 1, true)
   and pr.out:find('(allow network-outbound (remote ip "localhost:*"))', 1, true),
   "loopback: deny IP, then allow localhost [" .. oneline(pr.out) .. "]")

-- ports narrow loopback to localhost:<port>, for each of the three rules
pr = require("proc").run({ argv = { bin, "jail", "--profile", '{"network":"loopback","ports":[8080,5432]}', "--print" } })
ck(pr.code == 0 and pr.out:find('(allow network-outbound (remote unix-socket) (remote ip "localhost:8080") (remote ip "localhost:5432"))', 1, true)
   and pr.out:find('(allow network-bind (local unix-socket) (local ip "localhost:8080")', 1, true)
   and pr.out:find("(deny network-outbound)\n", 1, true)
   and not pr.out:find("localhost:*", 1, true),
   "loopback + ports: only those ports on localhost [" .. oneline(pr.out) .. "]")
local listener2 = uv.new_tcp()
assert(uv.tcp_bind(listener2, "127.0.0.1", 0))
local other = uv.tcp_getsockname(listener2).port
uv.listen(listener2, 4, function() end)
out, code = jail({ network = "loopback", ports = { other + 1 == 65536 and 1 or other + 1 } },
  { "/usr/bin/curl", "-sS", "-m", "5", "http://127.0.0.1:" .. tostring(other) .. "/" })
ck(code ~= 0, "loopback + ports: a localhost port not listed is refused [" .. oneline(out) .. "]")
uv.close(listener2)
-- a listed port is allowed whatever its number: the first form of these rules
-- refused about one in five, the same ones each time
do
  local refused, tried = {}, 0
  for p = 8003, 8042 do
    local l = uv.new_tcp()
    if uv.tcp_bind(l, "127.0.0.1", p) and uv.listen(l, 4, function() end) then
      tried = tried + 1
      local _, c = jail({ network = "loopback", ports = { p } }, { "/bin/bash", "-c", "exec 3<>/dev/tcp/127.0.0.1/" .. p })
      if c ~= 0 then refused[#refused + 1] = p end
    end
    uv.close(l)
  end
  ck(tried > 0 and #refused == 0, "loopback + ports: each listed port answers (" .. tried .. " tried, refused "
    .. table.concat(refused, " ") .. ")")
  -- and what is a file, not a port, is as reachable as before
  local sock = work .. "/s"
  local u = uv.new_pipe(false)
  if #sock < 100 and uv.pipe_bind(u, sock) then
    uv.listen(u, 4, function() answer(u, uv.new_pipe(false)) end)
    out, code = jail({ write_roots = { work }, network = "loopback", ports = { 8080 } },
      { "/usr/bin/curl", "-sS", "-m", "5", "--unix-socket", sock, "http://x/" })
    ck(code == 0 and out:find("hello", 1, true), "loopback + ports: a unix socket still connects [" .. oneline(out) .. "]")
  end
  uv.close(u)
end

-- ---- what makes a client the owner of a serve: hide, sockets, deny_ports, env_drop
do
  local hid = work .. "/data/serve"
  sys.mkdir_p(hid)
  write_file(hid .. "/token", "TOKEN\n")
  write_file(work .. "/data/other", "other\n")
  assert(uv.fs_symlink(hid, work .. "/way-in"))
  local H = { write_roots = { work }, network = "loopback", hide = { hid, work .. "/data/later/token" } }
  for what, cmd in pairs({
    ["read"] = "cat " .. hid .. "/token", ["read by a link"] = "cat " .. work .. "/way-in/token",
    ["read by another case"] = "cat " .. work .. "/DATA/SERVE/token",
    ["read by its number"] = "cat /.vol/" .. uv.fs_stat(hid .. "/token").dev .. "/" .. uv.fs_stat(hid .. "/token").ino,
    ["linked to be read"] = "ln " .. hid .. "/token " .. work .. "/hard; cat " .. work .. "/hard || echo not permitted; exit 1",
    ["cloned to be read"] = "cp -c " .. hid .. "/token " .. work .. "/clone && cat " .. work .. "/clone",
    ["listed"] = "ls " .. hid, ["written"] = "echo x > " .. hid .. "/token",
    ["moved to be read"] = "mv " .. hid .. " " .. work .. "/took && cat " .. work .. "/took/token",
    ["read where a folder above it was moved to"] = "mv " .. work .. "/data " .. work .. "/took && cat " .. work .. "/took/serve/token",
    ["made, where there is none yet"] = "mkdir -p " .. work .. "/data/later && echo x > " .. work .. "/data/later/token",
  }) do
    out, code = jail(H, { "/bin/sh", "-c", cmd })
    ck(code ~= 0 and not out:find("TOKEN", 1, true) and out:find("not permitted", 1, true), "a hidden file is not " .. what .. " [" .. oneline(out) .. "]")
  end
  out, code = jail(H, { "/bin/sh", "-c", "cat " .. work .. "/data/other && echo y > " .. work .. "/data/new" })
  ck(code == 0 and out:find("other", 1, true), "what is beside it is read and written [" .. oneline(out) .. "]")

  local short = dofile("tests/scratch_guard.lua").dir("bjs", #"/tmux-501/default")
  sys.mkdir_p(short .. "/tmux-501")
  local held = {}
  local function listen(path)
    local u = uv.new_pipe(false)
    assert(uv.pipe_bind(u, path)); uv.listen(u, 4, function() answer(u, uv.new_pipe(false)) end)
    held[#held + 1] = u
    return path
  end
  local function connects(profile, sock)
    out, code = jail(profile, { "/usr/bin/curl", "-sS", "-m", "5", "--unix-socket", sock, "http://x/" })
    return code == 0 and out:find("hello", 1, true) ~= nil
  end
  local away = listen(outside .. "/s")
  for _, net in ipairs({ "deny", "loopback", "allow" }) do
    ck(not connects({ write_roots = { work }, network = net }, away), "network " .. net .. ": a unix socket outside the write roots is refused")
  end
  ck(not connects({ write_roots = { work }, network = "loopback", ports = { 8080 } }, away), "loopback + ports: it is too")
  ck(connects({ write_roots = { work }, sockets = { away } }, away), "one the profile names connects [" .. oneline(out) .. "]")
  ck(connects({ write_roots = { work }, sockets = { outside } }, away), "so does one in a folder it names [" .. oneline(out) .. "]")
  local own, tmux = listen(short .. "/s"), listen(short .. "/tmux-501/default")
  ck(connects({}, own), "one in a temp dir connects [" .. oneline(out) .. "]")
  ck(not connects({ tmp = false }, own), "not without the temp dirs")
  ck(not connects({ hide = { own } }, own), "nor when it is hidden")
  ck(not connects({}, tmux), "nor a tmux server's")
  ck(not connects({ no_sockets = true }, own), "nor any with no_sockets")
  for _, u in ipairs(held) do uv.close(u) end
  sys.rmtree(short)

  local ports = {}
  for i = 1, 2 do
    local l = uv.new_tcp()
    assert(uv.tcp_bind(l, "127.0.0.1", 0)); uv.listen(l, 8, function() answer(l, uv.new_tcp()) end)
    ports[i], held[i] = uv.tcp_getsockname(l).port, l
  end
  for what, p in pairs({ allow = { network = "allow" }, loopback = { network = "loopback" },
                         ports = { network = "loopback", ports = ports } }) do
    p.deny_ports = { ports[1] }
    for i, host in ipairs({ "127.0.0.1", "localhost", "127.0.0.1" }) do
      out, code = jail(p, { "/usr/bin/curl", "-sS", "-m", "5", "http://" .. host .. ":" .. ports[i == 3 and 2 or 1] .. "/" })
      ck((code == 0) == (i == 3), what .. ": a denied port is refused, another is not (" .. host .. ") [" .. oneline(out) .. "]")
    end
  end
  uv.close(held[1]); uv.close(held[2])

  local r = require("proc").run({ timeout_s = 30, cmd = "JAIL_TOKEN=abc JAIL_KEEP=def '" .. bin
    .. "' jail --profile '{\"env_drop\":[\"JAIL_TOKEN\"]}' -- /usr/bin/env" })
  ck(r.code == 0 and r.out:find("JAIL_KEEP=def", 1, true) and not r.out:find("JAIL_TOKEN", 1, true),
    "env_drop: the program does not get that variable [" .. oneline(r.out) .. "]")
  -- another program that does the work outside is refused; checked on the
  -- policy, since open(1) would put a window on somebody's screen
  r = require("proc").run({ argv = { bin, "jail", "--profile", "{}", "--print" } })
  ck(r.out:find("(deny lsopen)", 1, true) and r.out:find("(deny appleevent-send)", 1, true), "open and Apple events are denied")
  for _, bad in ipairs({ '{"hide":["rel"]}', '{"sockets":["rel"]}', '{"deny_ports":[0]}', '{"env_drop":"X"}' }) do
    out, code = jail(bad, { "/usr/bin/true" })
    ck(code == 2, bad .. " is exit 2")
  end
end
out, code = jail('{"network":"loopback","ports":[0]}', { "/usr/bin/true" })
ck(code == 2, "a port outside 1..65535 is exit 2")
-- read_roots is Landlock's field: Seatbelt says so rather than ignore it
out, code = jail({ read_roots = { work } }, { "/usr/bin/true" })
ck(code == 2 and out:find("read_roots", 1, true), "read_roots on macOS is exit 2, naming it [" .. oneline(out) .. "]")

-- ---- env_allow ---------------------------------------------------------------
out, code = jail({ env_allow = { "PATH", "JAIL_KEEP" } }, { "/usr/bin/env" })
ck(code == 0 and out:find("PATH=", 1, true) and not out:find("HOME=", 1, true),
   "env_allow: only the listed variables reach the program [" .. oneline(out) .. "]")

-- ---- a bad profile runs nothing ----------------------------------------------
local marker = work .. "/must-not-exist"
out, code = jail({ write_roots = { work }, wrte_roots = { "/" } }, { "/usr/bin/touch", marker })
ck(code == 2, "an unknown profile field is exit 2 (got " .. tostring(code) .. ")")
ck(out:find("jail: unknown profile field", 1, true) ~= nil, "it says 'jail: unknown profile field' [" .. oneline(out) .. "]")
ck(sys.stat(marker) == nil, "the program did not run")
out, code = jail('{"network":"some"}', { "/usr/bin/touch", marker })
ck(code == 2 and sys.stat(marker) == nil, "an unknown network value is exit 2, nothing run")
out, code = jail('{"write_roots":"' .. work .. '"}', { "/usr/bin/touch", marker })
ck(code == 2 and sys.stat(marker) == nil, "write_roots as a string, not a list, is exit 2")
out, code = jail('{"write_roots":["relative/dir"]}', { "/usr/bin/touch", marker })
ck(code == 2 and sys.stat(marker) == nil, "a relative write root is exit 2")
out, code = jail("not json", { "/usr/bin/touch", marker })
ck(code == 2 and sys.stat(marker) == nil, "a profile that is not JSON is exit 2")
out, code = jail({}, { base .. "/no-such-program" })
ck(code == 127, "a program that cannot start is exit 127 (got " .. tostring(code) .. ")")

sys.rmtree(base)
io.write(string.format("jail_macos: %d passed, %d failed\n", passes, fails))
os.exit(fails == 0 and 0 or 1)
