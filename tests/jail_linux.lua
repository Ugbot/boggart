-- tests/jail_linux.lua -- `boggart jail` on Linux (src/ljail.c, BSWARM-33):
-- Landlock for writes, seccomp for the network.
--
--   * a write outside write_roots fails with EACCES and leaves no file; one
--     inside lands; tmp=false closes the temp dirs
--   * network deny refuses a TCP socket and leaves AF_UNIX alone
--   * loopback without ports is exit 2 with the reason; with ports, only those
--     ports connect
--   * read_roots holds reads; read_deny alone is reported as not enforced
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
out, code = jail(P, { "/bin/sh", "-c", "echo x > /dev/null && echo fine" })
ck(code == 0 and out:find("fine", 1, true), "/dev/null is writable [" .. oneline(out) .. "]")
local probe_tmp = "/tmp/jail-probe-" .. tostring(sys.pid())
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
  if (caps.jail_abi or 0) >= 4 then
    local src = "import socket; s=socket.create_connection(('127.0.0.1', %d)); print(s.recv(5))"
    out, code = jail({ network = "loopback", ports = { port } }, { pyb, "-c", string.format(src, port) })
    ck(code == 0 and out:find("hello", 1, true), "loopback + ports: the listed port connects [" .. oneline(out) .. "]")
    out, code = jail({ network = "loopback", ports = { port == 65535 and 1 or port + 1 } }, { pyb, "-c", string.format(src, port) })
    ck(code ~= 0 and out:find("Permission denied", 1, true), "loopback + ports: an unlisted port is refused [" .. oneline(out) .. "]")
    out, code = jail({ network = "loopback", ports = { port } },
      { pyb, "-c", "import socket; socket.socket(socket.AF_INET, socket.SOCK_DGRAM); print('udp made')" })
    ck(code ~= 0 and not out:find("udp made", 1, true), "loopback: UDP is refused [" .. oneline(out) .. "]")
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

sys.rmtree(base)
io.write(string.format("jail_linux: %d passed, %d failed\n", passes, fails))
os.exit(fails == 0 and 0 or 1)
