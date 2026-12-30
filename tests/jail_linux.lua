-- tests/jail_linux.lua -- `boggart jail` on Linux (src/ljail.c, BSWARM-33):
-- Landlock for writes, seccomp for the network.
--
--   * a write outside write_roots fails with EACCES and leaves no file; one
--     inside lands; tmp=false closes the temp dirs
--   * the ways round that a program may try (a link out of the root, a rename
--     across it, truncating, a child in a session of its own) are refused too
--   * network deny refuses a TCP socket and leaves AF_UNIX alone
--   * loopback without ports is exit 2 with the reason; with ports, only those
--     ports connect, and only by TCP: not by SCTP, nor by a Fast Open send
--   * env_allow is the program's whole environment; a bad profile runs nothing
--   * read_roots holds reads; read_deny alone is reported as not enforced
--   * hide closes a file and nothing beside it, one made later too; abstract
--     sockets are refused (ABI 6), and by path where the kernel can (ABI 9)
--
-- Skips (77) off Linux, and where the kernel offers no Landlock (or a
-- container's own seccomp profile hides it), and says which.
local uv = require("uv")
local json = require("json")

local bin = os.getenv("BOGGART_TEST_BIN")
local caps = sys.caps()
if not (bin and bin ~= "" and caps.jail == "landlock") then
  io.write("jail_linux: skipped (needs BOGGART_TEST_BIN and the landlock backend; this build has ",
    tostring(caps.jail or "none"), " on ", tostring(caps.name), ")\n")
  os.exit(77)
end

local fails, passes = 0, 0
local function ck(ok, msg)
  if ok then passes = passes + 1 else fails = fails + 1; io.write("  FAIL: ", msg, "\n") end
end
local function oneline(s) return (tostring(s or ""):gsub("\n", " | "):sub(1, 300)) end

local base = (os.getenv("BOGGART_HOME") or sys.cwd()) .. "/jail-" .. tostring(sys.pid())
if require("jail").in_temp(base) then
  io.write("jail_linux: skipped (the build tree is under a temp dir, which the jail leaves writable: ", base, ")\n")
  os.exit(77)
end
local work, outside = base .. "/work", base .. "/outside"
sys.rmtree(base)
sys.mkdir_p(work); sys.mkdir_p(outside)

local function jail(profile, argv)
  local args = { bin, "jail", "--profile", type(profile) == "string" and profile or json.encode(profile), "--" }
  for _, a in ipairs(argv) do args[#args + 1] = a end
  local r = require("proc").run({ argv = args, timeout_s = 30 })
  return r.out or "", r.code
end

local probe_out, probe_code = jail({ write_roots = { work } }, { "/bin/true" })
if probe_code == 125 then
  io.write("jail_linux: skipped (the kernel refused the sandbox here: ", oneline(probe_out), ")\n")
  sys.rmtree(base)
  os.exit(77)
end
ck(probe_code == 0, "a jailed /bin/true exits 0 [" .. oneline(probe_out) .. "]")

-- ---- writes ------------------------------------------------------------------
local P = { write_roots = { work }, network = "deny" }
local out, code = jail(P, { "/bin/sh", "-c", "echo in > " .. work .. "/inside.txt" })
ck(code == 0 and sys.stat(work .. "/inside.txt") == "file", "a write inside write_roots lands [" .. oneline(out) .. "]")
out, code = jail(P, { "/bin/sh", "-c", "echo out > " .. outside .. "/escape.txt" })
ck(code ~= 0, "a write outside write_roots fails (exit " .. tostring(code) .. ")")
ck(sys.stat(outside .. "/escape.txt") == nil, "the file outside is absent")
ck(out:find("Permission denied", 1, true) ~= nil, "the program sees EACCES [" .. oneline(out) .. "]")
ck(require("jail").denied(out), "jail.denied() recognises a Landlock refusal")
out, code = jail(P, { "/bin/sh", "-c", "cd " .. work .. " && echo out > ../outside/rel.txt" })
ck(code ~= 0 and sys.stat(outside .. "/rel.txt") == nil, "'../' out of the root is refused too")
-- the ways round: each leaves what is outside as it was
local function put(path, text) local h = assert(io.open(path, "w")); h:write(text); h:close() end
local function get(path) local h = io.open(path, "r"); if not h then return nil end; local t = h:read("a"); h:close(); return t end
local kept = outside .. "/kept.txt"
put(kept, "kept\n")
assert(uv.fs_symlink(outside, work .. "/link"))
for _, try in ipairs({
  { "through a link in the root", "echo out > " .. work .. "/link/linked.txt", "linked.txt" },
  { "from a session of its own", "setsid sh -c 'echo out > " .. outside .. "/session.txt'", "session.txt" },
  { "by a rename out of the root", "echo a > " .. work .. "/moved && mv " .. work .. "/moved " .. outside .. "/moved.txt", "moved.txt" },
  { "by a hard link out of it", "echo a > " .. work .. "/hard && ln " .. work .. "/hard " .. outside .. "/hard.txt", "hard.txt" },
  { "a directory", "mkdir " .. outside .. "/dir", "dir" },
  { "a symbolic link", "ln -s /etc " .. outside .. "/sym", "sym" },
}) do
  out, code = jail(P, { "/bin/sh", "-c", try[2] })
  ck(code ~= 0 and uv.fs_lstat(outside .. "/" .. try[3]) == nil, "nothing is made outside: " .. try[1] .. " [" .. oneline(out) .. "]")
end
for _, try in ipairs({
  { "truncated", ": > " .. kept }, { "appended to", "echo more >> " .. kept }, { "removed", "rm -f " .. kept },
  { "moved into the root", "mv " .. kept .. " " .. work .. "/taken" },
  { "written through a hard link to it", "ln " .. kept .. " " .. work .. "/alias && echo more >> " .. work .. "/alias" },
}) do
  out, code = jail(P, { "/bin/sh", "-c", try[2] })
  ck(code ~= 0 and get(kept) == "kept\n", "a file outside is not " .. try[1] .. " [" .. oneline(out) .. "]")
end
out, code = jail(P, { "/bin/sh", "-c", "echo x > /dev/null && echo fine" })
ck(code == 0 and out:find("fine", 1, true), "/dev/null is writable [" .. oneline(out) .. "]")
local probe_tmp = sys.tmpdir() .. "/jail-probe-" .. tostring(sys.pid())
out, code = jail({ tmp = false }, { "/bin/sh", "-c", "echo x > " .. probe_tmp })
ck(code ~= 0 and sys.stat(probe_tmp) == nil, "tmp=false: /tmp is not writable")
out, code = jail({}, { "/bin/sh", "-c", "echo x > " .. probe_tmp })
ck(code == 0 and sys.stat(probe_tmp) == "file", "tmp defaults on: /tmp is writable [" .. oneline(out) .. "]")
os.remove(probe_tmp)

-- ---- network (python3 is the portable client; skipped without it) ---------------------------------------------------------------------
local server = uv.new_tcp()
assert(uv.tcp_bind(server, "127.0.0.1", 0))
local port = uv.tcp_getsockname(server).port
uv.listen(server, 16, function()
  local c = uv.new_tcp()
  uv.accept(server, c)
  uv.write(c, "hello", function() uv.close(c) end)
end)
-- AF_UNIX is a file, not network: python is the portable way to open one
local py = require("proc").run({ argv = { "/bin/sh", "-c", "command -v python3" } })
if py.code == 0 then
  local pyb = (py.out:gsub("%s+$", ""))
  out, code = jail({ network = "deny" }, { pyb, "-c", "import socket; socket.socket(socket.AF_UNIX); print('unix ok')" })
  ck(code == 0 and out:find("unix ok", 1, true), "network deny: an AF_UNIX socket opens [" .. oneline(out) .. "]")
  out, code = jail({ network = "deny" }, { pyb, "-c", "import socket; socket.socket(); print('tcp made')" })
  ck(code ~= 0 and out:find("Permission denied", 1, true), "network deny: socket(AF_INET) is EACCES [" .. oneline(out) .. "]")
  local src0 = "import socket; s=socket.create_connection(('127.0.0.1', %d)); print(s.recv(5))"
  out, code = jail({ network = "deny" }, { pyb, "-c", string.format(src0, port) })
  ck(code ~= 0 and not out:find("hello", 1, true), "network deny: TCP to a local listener is refused [" .. oneline(out) .. "]")
  out, code = jail({ network = "allow" }, { pyb, "-c", string.format(src0, port) })
  ck(code == 0 and out:find("hello", 1, true), "network allow: it connects [" .. oneline(out) .. "]")
  -- every family but AF_UNIX and AF_NETLINK, not only the ones called IP:
  -- AF_VSOCK (40) leaves a VM and AF_SMC (43) falls back to TCP
  for _, family in ipairs({ 40, 43 }) do
    out, code = jail({ network = "deny" }, { pyb, "-c", "import socket; socket.socket(" .. family .. ", socket.SOCK_STREAM)" })
    ck(code ~= 0 and out:find("Permission denied", 1, true), "network deny: socket family " .. family .. " is EACCES [" .. oneline(out) .. "]")
  end
  out, code = jail({ network = "deny" }, { pyb, "-c", "import socket; socket.getaddrinfo('127.0.0.1', 80); socket.if_nameindex(); print('asked')" })
  ck(code == 0 and out:find("asked", 1, true), "network deny: the kernel's own tables can be read [" .. oneline(out) .. "]")
  if (caps.jail_abi or 0) >= 4 then
    local src = "import socket; s=socket.create_connection(('127.0.0.1', %d)); print(s.recv(5))"
    out, code = jail({ network = "loopback", ports = { port } }, { pyb, "-c", string.format(src, port) })
    ck(code == 0 and out:find("hello", 1, true), "loopback + ports: the listed port connects [" .. oneline(out) .. "]")
    out, code = jail({ network = "loopback", ports = { port == 65535 and 1 or port + 1 } }, { pyb, "-c", string.format(src, port) })
    ck(code ~= 0 and out:find("Permission denied", 1, true), "loopback + ports: an unlisted port is refused [" .. oneline(out) .. "]")
    out, code = jail({ network = "loopback", ports = { port } },
      { pyb, "-c", "import socket; socket.socket(socket.AF_INET, socket.SOCK_DGRAM); print('udp made')" })
    ck(code ~= 0 and not out:find("udp made", 1, true), "loopback: UDP is refused [" .. oneline(out) .. "]")
    -- Landlock's port rules hold connect() on a TCP socket and nothing else
    for name, proto in pairs({ SCTP = 132, MPTCP = 262 }) do
      out, code = jail({ network = "loopback", ports = { port } },
        { pyb, "-c", "import socket; socket.socket(socket.AF_INET, socket.SOCK_STREAM, " .. proto .. ")" })
      ck(code ~= 0 and out:find("Permission denied", 1, true), "loopback: " .. name .. " is refused [" .. oneline(out) .. "]")
    end
    local other = port == 65535 and 1 or port + 1
    for call, send in pairs({ sendto = "s.sendto(b'x', 0x20000000, a)", sendmsg = "s.sendmsg([b'x'], [], 0x20000000, a)" }) do
      out, code = jail({ network = "loopback", ports = { other } }, { pyb, "-c", string.format(
        "import socket; s=socket.socket(); a=('127.0.0.1', %d); %s; print(s.recv(5))", port, send) })
      ck(code ~= 0 and not out:find("hello", 1, true) and out:find("Permission denied", 1, true),
        "loopback + ports: Fast Open by " .. call .. " does not reach an unlisted port [" .. oneline(out) .. "]")
    end
  end
end
uv.close(server)

-- ---- loopback needs ports ----------------------------------------------------
local marker = work .. "/must-not-exist"
out, code = jail({ network = "loopback" }, { "/usr/bin/touch", marker })
ck(code == 2 and out:find("jail: loopback needs landlock abi>=4 and ports", 1, true),
  "loopback without ports is exit 2 with the reason [" .. oneline(out) .. "]")
ck(sys.stat(marker) == nil, "and nothing ran")

-- ---- reads -------------------------------------------------------------------
local f = assert(io.open(outside .. "/secret", "w")); f:write("SECRET\n"); f:close()
local sysroots = {}
for _, d in ipairs({ "/usr", "/bin", "/lib", "/lib64", "/etc", "/sbin" }) do
  if sys.stat(d) then sysroots[#sysroots + 1] = d end
end
sysroots[#sysroots + 1] = work
out, code = jail({ read_roots = sysroots, write_roots = { work } }, { "/bin/cat", outside .. "/secret" })
ck(code ~= 0 and not out:find("SECRET", 1, true), "read_roots: a file outside them is unreadable [" .. oneline(out) .. "]")
out, code = jail({ read_roots = sysroots, write_roots = { work } }, { "/bin/cat", work .. "/inside.txt" })
ck(code == 0 and out:find("in", 1, true), "read_roots: a file inside them is readable [" .. oneline(out) .. "]")
local pr = require("proc").run({ argv = { bin, "jail", "--profile", '{"read_deny":["**/.env"]}', "--print" } })
ck(pr.code == 0 and pr.out:find("read_deny not enforced", 1, true), "--print says read_deny alone is not enforced [" .. oneline(pr.out) .. "]")

-- ---- what makes a client the owner of a serve: hide, sockets, deny_ports, env_drop
do
  local data = outside .. "/data"
  local hid = data .. "/serve"
  sys.mkdir_p(hid)
  put(hid .. "/token", "TOKEN\n"); put(data .. "/other", "other\n"); put(outside .. "/beside", "beside\n")
  assert(uv.fs_symlink(hid, outside .. "/way-in"))
  for net, prof in pairs({ deny = {}, allow = { network = "allow" } }) do
    prof.write_roots, prof.hide = { work }, { hid, data .. "/later/token" }
    for what, cmd in pairs({
      ["read"] = "cat " .. hid .. "/token", ["read by a link"] = "cat " .. outside .. "/way-in/token",
      ["read by a link made for it"] = "ln -s " .. hid .. "/token " .. work .. "/peek; cat " .. work .. "/peek",
      ["read through /proc"] = "cat /proc/self/root" .. hid .. "/token",
      ["linked into the root"] = "ln " .. hid .. "/token " .. work .. "/hardlink; cat " .. work .. "/hardlink",
    }) do
      out, code = jail(prof, { "/bin/sh", "-c", cmd })
      ck(code ~= 0 and not out:find("TOKEN", 1, true) and (out:find("denied", 1, true) or out:find("cross-device", 1, true)),
        net .. ": a hidden file is not " .. what .. " [" .. oneline(out) .. "]")
    end
    out, code = jail(prof, { "/bin/sh", "-c", "cat " .. data .. "/other " .. outside .. "/beside /etc/passwd /proc/self/limits && echo n > "
      .. work .. "/n && cat " .. work .. "/n && ls " .. hid .. " && head -c1 /dev/urandom >/dev/null && echo done" })
    ck(code == 0 and out:find("beside", 1, true) and out:find("done", 1, true), net .. ": everything beside it is read [" .. oneline(out) .. "]")
  end
  -- made after the command started: the folder it goes in gives nothing by itself
  local late = require("proc").start({ argv = { bin, "jail", "--profile",
    json.encode({ write_roots = { work }, hide = { data .. "/later/token" } }), "--", "/bin/sh", "-c",
    "touch " .. work .. "/up2; until [ -e " .. data .. "/go ]; do sleep 0.05; done; cat " .. data .. "/later/token" }, timeout_s = 30 })
  while late:poll() == "running" and not sys.stat(work .. "/up2") do uv.sleep(20) end
  sys.mkdir_p(data .. "/later"); put(data .. "/later/token", "TOKEN\n"); put(data .. "/go", "")
  local lr = late:wait()
  ck(lr.code ~= 0 and not lr.out:find("TOKEN", 1, true), "a hidden file made later is closed too [" .. oneline(lr.out) .. "]")
  -- with read_roots, hidden is still taken out of them
  local roots = { data }
  for _, d in ipairs({ "/usr", "/bin", "/lib", "/lib64", "/etc" }) do if sys.stat(d) then roots[#roots + 1] = d end end
  out, code = jail({ read_roots = roots, hide = { hid } }, { "/bin/cat", data .. "/other", hid .. "/token" })
  ck(code ~= 0 and out:find("other", 1, true) and not out:find("TOKEN", 1, true), "read_roots less what is hidden [" .. oneline(out) .. "]")
  local function print_of(p) return require("proc").run({ argv = { bin, "jail", "--profile", json.encode(p), "--print" } }).out end
  ck(print_of({ write_roots = { work }, hide = { hid } }):find("hide " .. hid, 1, true), "--print names what is hidden")
  ck(print_of({ write_roots = { outside }, hide = { hid } }):find("hide not enforced", 1, true), "and says when it is in a write root")
  ck(print_of({ network = "allow", deny_ports = { 80 } }):find("deny_ports not enforced", 1, true), "and that a port is not taken out of allow")

  local r = require("proc").run({ timeout_s = 30, cmd = "JAIL_TOKEN=abc JAIL_KEEP=def '" .. bin
    .. "' jail --profile '{\"env_drop\":[\"JAIL_TOKEN\"]}' -- /usr/bin/env" })
  ck(r.code == 0 and r.out:find("JAIL_KEEP=def", 1, true) and not r.out:find("JAIL_TOKEN", 1, true),
    "env_drop: the program does not get that variable [" .. oneline(r.out) .. "]")
  local function msgqueue(prof)
    local o = prof and jail(prof, { "/bin/cat", "/proc/self/limits" }) or get("/proc/self/limits")
    return tonumber(o:match("Max msgqueue size%s+%d+%s+(%d+)"))
  end
  local ours, theirs = msgqueue(), msgqueue({ network = "allow" })
  ck(ours and theirs and theirs < ours, "a jailed process carries the mark a serve looks for (" .. tostring(theirs) .. " of " .. tostring(ours) .. ")")
  out, code = jail({}, { "/bin/sh", "-c", "ulimit -H -q 2>/dev/null; ulimit -q 99999999 && echo raised" })
  ck(not out:find("raised", 1, true), "and cannot take it off [" .. oneline(out) .. "]")

  if py.code == 0 then
    local pyb = (py.out:gsub("%s+$", ""))
    local connect = "import socket,sys; s=socket.socket(socket.AF_UNIX); s.connect(sys.argv[1].replace('@', chr(0))); print(s.recv(5))"
    local function connects(profile, addr)
      out, code = jail(profile, { pyb, "-c", connect, addr })
      return code == 0 and out:find("hello", 1, true) ~= nil
    end
    local name = "@bjs-" .. tostring(sys.pid())
    local srv = require("proc").start({ timeout_s = 60, argv = { pyb, "-c", [[
import socket, sys, threading
def serve(a):
    s = socket.socket(socket.AF_UNIX); s.bind(a.replace('@', chr(0))); s.listen(8)
    while True:
        c, _ = s.accept(); c.sendall(b'hello'); c.close()
for a in sys.argv[2:]: threading.Thread(target=serve, args=(a,)).start()
open(sys.argv[1], 'w').close()
]], work .. "/listening", name, outside .. "/s", work .. "/s" } })
    while srv:poll() == "running" and not sys.stat(work .. "/listening") do uv.sleep(20) end
    uv.sleep(200)
    ck(connects({ write_roots = { work } }, work .. "/s"), "a socket in a write root connects [" .. oneline(out) .. "]")
    if (caps.jail_abi or 0) >= 6 then
      ck(not connects({ network = "allow" }, name) and out:find("not permitted", 1, true), "an abstract socket is refused [" .. oneline(out) .. "]")
    end
    -- by path only where the kernel has it (ABI 9, Linux 7.1)
    if (caps.jail_abi or 0) >= 9 then
      ck(not connects({ write_roots = { work } }, outside .. "/s") and out:find("Permission denied", 1, true),
        "a socket outside the write roots is refused [" .. oneline(out) .. "]")
      ck(connects({ sockets = { outside .. "/s" } }, outside .. "/s"), "unless it is named [" .. oneline(out) .. "]")
    else
      ck(print_of({}):find("unix sockets by path not enforced", 1, true), "--print says a socket by its path is not held here")
    end
    -- its own are always its own
    local short = dofile("tests/scratch_guard.lua").dir("bjs", #"/own")
    out, code = jail({ network = "deny" }, { pyb, "-c", "import socket,os\n"
      .. "for a in (chr(0)+'bjs-own-%d' % os.getpid(), '" .. short .. "/own'):\n"
      .. "  s=socket.socket(socket.AF_UNIX); s.bind(a); s.listen(); c=socket.socket(socket.AF_UNIX); c.connect(a)\n"
      .. "os.unlink(a); print('own ok')" })
    ck(code == 0 and out:find("own ok", 1, true), "a command connects to the sockets it makes [" .. oneline(out) .. "]")
    sys.rmtree(short)
    for _, net in ipairs({ "deny", "allow" }) do
      ck(not connects({ write_roots = { work }, network = net, no_sockets = true }, work .. "/s")
        and out:find("Permission denied", 1, true), "no_sockets, network " .. net .. ": none opens [" .. oneline(out) .. "]")
      out, code = jail({ network = net, no_sockets = true }, { pyb, "-c", "import socket; a, b = socket.socketpair(); a.send(b'x')\n"
        .. "try: socket.socket(); print('tcp')\nexcept OSError: print('no tcp')" })
      ck(code == 0 and out:find(net == "allow" and "^tcp" or "^no tcp"), "and a socketpair does, and the network is as asked [" .. oneline(out) .. "]")
    end
    srv:kill()
  end
end

-- ---- env_allow and bad profiles, as on macOS -----------------------------------
out, code = jail({ env_allow = { "PATH", "JAIL_KEEP" } }, { "/usr/bin/env" })
ck(code == 0 and out:find("PATH=", 1, true) and not out:find("HOME=", 1, true),
  "env_allow: only the listed variables reach the program [" .. oneline(out) .. "]")
for what, bad in pairs({
  ["an unknown field"] = { write_roots = { work }, wrte_roots = { "/" } },
  ["an unknown network value"] = '{"network":"some"}',
  ["write_roots that is not a list"] = '{"write_roots":"' .. work .. '"}',
  ["a relative write root"] = '{"write_roots":["relative/dir"]}',
  ["a port outside 1..65535"] = '{"network":"loopback","ports":[0]}',
  ["a profile that is not JSON"] = "not json",
}) do
  out, code = jail(bad, { "/usr/bin/touch", marker })
  ck(code == 2 and sys.stat(marker) == nil, what .. " is exit 2 and runs nothing [" .. tostring(code) .. " " .. oneline(out) .. "]")
end
out, code = jail({}, { base .. "/no-such-program" })
ck(code == 127, "a program that cannot start is exit 127 (got " .. tostring(code) .. ")")

sys.rmtree(base)
io.write(string.format("jail_linux: %d passed, %d failed\n", passes, fails))
os.exit(fails == 0 and 0 or 1)
