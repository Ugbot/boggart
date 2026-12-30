-- BMUX-56: `boggart ssh HOST` ensures a serve on the host, forwards its
-- socket and attaches. The host is this machine behind tests/fixtures/
-- fake_ssh.py (a separate HOME, a Unix-socket relay for -L), so no sshd.
-- Criteria #6063 (--print-only prints the three commands; a full run answers
-- `ctl health` through the forward) and #6064 (a second run starts no second
-- serve; the local dir is 0700 and the local socket is gone after exit).
if package.config:sub(1, 1) == "\\" then return 0 end
local uv = require("uv")
local proc = require("proc")
local function q(s) return "'" .. tostring(s):gsub("'", "'\\''") .. "'" end

local exe = os.getenv("BOGGART_TEST_BIN") or uv.exepath()
local src = debug.getinfo(1, "S").source:sub(2):match("^(.*)/[^/]*$") or "tests"
local fake = src .. "/fixtures/fake_ssh.py"
assert(uv.fs_stat(fake), "fixture missing: " .. fake)
-- Short paths: a Unix socket path is capped near 104 bytes on macOS.
local dir = dofile("tests/scratch_guard.lua").dir("bssh")
local lhome, rhome = dir .. "/l", dir .. "/r"
assert(uv.fs_mkdir(lhome, 448)); assert(uv.fs_mkdir(rhome, 448))
local log = dir .. "/ssh.log"

local function run(args, with)
  local cmd = "exec " .. (with or "") .. "env BOGGART_HOME=" .. q(lhome) .. " BOGGART_SSH=" .. q(fake)
    .. " FAKE_SSH_HOME=" .. q(rhome) .. " FAKE_SSH_LOG=" .. q(log)
    .. " " .. q(exe) .. " ssh " .. args .. " 2>&1"
  return proc.run(cmd, 90)
end
local function read(p) local f = io.open(p); if not f then return "" end local s = f:read("a"); f:close(); return s end
local function count(s, pat) local n = 0; for _ in s:gmatch(pat) do n = n + 1 end; return n end

local remote_sock = rhome .. "/boggart-run/t.sock"
local local_sock = lhome .. "/remote/fakehost-t.sock"

local ok, failure = xpcall(function()
  -- usage errors are exit 2 and run nothing
  local r = run("")
  assert(r.code == 2 and r.out:find("a host is required", 1, true), r.out)
  r = run("-oProxyCommand=x")
  assert(r.code == 2, r.out)
  r = run("--help")
  assert(r.code == 0 and r.out:find("usage: boggart ssh HOST", 1, true), r.out)

  -- #6063: --print-only prints the ensure, the forward and the attach, and
  -- runs nothing (no ssh call is logged)
  r = run("fakehost --session t --print-only")
  assert(r.code == 0, r.out)
  local lines = {}
  for l in r.out:gmatch("[^\n]+") do if l:sub(1, 1) ~= "#" then lines[#lines + 1] = l end end
  assert(#lines == 3, r.out)
  assert(lines[1]:find(" fakehost ", 1, true) and lines[1]:find("/bin/sh -c", 1, true)
    and lines[1]:find("boggart-ssh t", 1, true), lines[1])
  assert(lines[2]:find("-N", 1, true) and lines[2]:find("ExitOnForwardFailure=yes", 1, true)
    and lines[2]:find("StreamLocalBindUnlink=yes", 1, true)
    and lines[2]:find("-L " .. local_sock .. ":{socket} fakehost", 1, true), lines[2])
  assert(lines[3] == "boggart bmux --socket " .. local_sock, lines[3])
  assert(read(log) == "", "print-only ran ssh: " .. read(log))

  -- #6063: a full run starts the serve on the host and `ctl health` answers
  -- through the forward
  r = run("fakehost --session t --check --remote-bin " .. q(exe))
  assert(r.code == 0, r.out)
  assert(r.out:find("serve started at " .. remote_sock, 1, true), r.out)
  assert(r.out:find('"ok"', 1, true) or r.out:find("ok", 1, true), r.out)
  assert(uv.fs_stat(remote_sock), "remote serve socket exists")
  assert(read(log) == "exec fakehost\nforward fakehost\n", read(log))

  -- #6064: the local directory is private and the forward is gone
  local st = assert(uv.fs_stat(lhome .. "/remote"))
  assert(st.mode & 511 == 448, string.format("remote dir mode %o", st.mode & 511))
  assert(not uv.fs_stat(local_sock), "local socket removed after exit")
  local remote_run = assert(uv.fs_stat(rhome .. "/boggart-run"))
  assert(remote_run.mode & 511 == 448, "remote run dir is 0700")

  -- #6064: a second run reuses the serve; there is still exactly one
  r = run("fakehost --session t --check --remote-bin " .. q(exe))
  assert(r.code == 0, r.out)
  assert(r.out:find("serve already running at " .. remote_sock, 1, true), r.out)
  local ps = proc.run("ps -ax -o command", 10).out
  assert(count(ps, "serve %-%-socket " .. remote_sock:gsub("%p", "%%%0")) == 1, ps)
  assert(not uv.fs_stat(local_sock), "local socket removed after the second exit")

  -- with no --remote-bin and a PATH that lacks it, as a command run over ssh
  -- has: ~/.local/bin is looked in, after the install layout
  local plain = "env PATH=/usr/bin:/bin:/usr/sbin:/sbin "
  local python = proc.run("command -v python3", 10).out:match("(/%S+)/python3")
  if python then plain = "env PATH=/usr/bin:/bin:/usr/sbin:/sbin:" .. q(python) .. " " end
  r = run("fakehost --session t --check", plain)
  assert(r.code == 127 and r.out:find("~/.local/bin/boggart", 1, true), "no boggart anywhere is an error that says where it looked: " .. r.out)
  local function put(rel, body)
    assert(sys.mkdir_p(rhome .. "/" .. rel:match("^(.*)/")))
    local f = assert(io.open(rhome .. "/" .. rel, "w")); f:write(body); f:close()
    assert(uv.fs_chmod(rhome .. "/" .. rel, 448))
  end
  put(".local/bin/boggart", "#!/bin/sh\necho local >>\"$HOME/used\"\nexec " .. q(exe) .. " \"$@\"\n")
  r = run("fakehost --session t --check", plain)
  assert(r.code == 0 and r.out:find("already running at " .. remote_sock, 1, true), r.out)
  assert(read(rhome .. "/used") == "local\n", "~/.local/bin/boggart was used: " .. read(rhome .. "/used"))
  put(".local/opt/boggart/current/bin/boggart", "#!/bin/sh\necho installed >>\"$HOME/used\"\nexec " .. q(exe) .. " \"$@\"\n")
  r = run("fakehost --session t --check", plain)
  assert(r.code == 0 and read(rhome .. "/used") == "local\ninstalled\n", "the install layout comes first: " .. r.out)

  -- a host without the binary is an error, not a hang, and leaves no socket
  r = run("fakehost --session nope --check --remote-bin /nonexistent/boggart")
  assert(r.code ~= 0, r.out)
  assert(not uv.fs_stat(lhome .. "/remote/fakehost-nope.sock"))
end, debug.traceback)

proc.run("pkill -f " .. q("serve --socket " .. remote_sock), 10)
proc.run("rm -rf " .. q(dir), 10)
if not ok then error(failure, 0) end
print("ssh_route ok")
return 0
