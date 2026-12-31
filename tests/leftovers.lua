-- leftovers.lua -- a test run leaves no process and no temporary file behind.
--
-- ctest runs this file twice around every run, whatever was selected (fixture
-- `leftovers`, end of CMakeLists.txt). Each test has a TMPDIR of its own,
-- BOGGART_LEFTOVERS_ROOT/<test>, short enough for a Unix socket however long
-- the TMPDIR ctest was started with is, and a shorter one with a number.
--   leftovers_begin  makes those directories (BOGGART_LEFTOVERS=begin)
--   leftovers        after the last test: fails on a process a test left
--                    running, names it and stops it, and on the throwaway
--                    index of a checkpoint (src/lgit.c); then removes the
--                    directories, with whatever is in them, and empties those
--                    of the suites that have theirs in the build tree
-- A process is one of the run's when its command line or environment names the
-- root (its TMPDIR) or its program is in BOGGART_LEFTOVERS_BIN. macOS does not
-- show the environment of its own programs, so a bare /bin/sleep gets away.
-- Two runs of one build at once share the root: the last one out cleans up,
-- and processes are only checked when a run had the build to itself.
--
-- A suite that needs a directory for a Unix socket asks tests/scratch_guard.lua
-- for one; none names a path in /tmp itself (tests/test_registration.lua). What
-- appeared there during the run is listed in the output, but not failed on:
-- another build's tests may have made it.
local uv = require("uv")
local root, names, bin = os.getenv("BOGGART_LEFTOVERS_ROOT"), os.getenv("BOGGART_LEFTOVERS_NAMES"), os.getenv("BOGGART_LEFTOVERS_BIN")
if not (root and names and bin) then io.write("leftovers: skipped (ctest sets it up)\n"); os.exit(77) end
local begin = os.getenv("BOGGART_LEFTOVERS") == "begin"
local run = os.getenv("BOGGART_LEFTOVERS_RUN") or tostring(uv.os_getppid())   -- the ctest this is a test of
local runs = root .. "/.runs"

local function lines(path)
  local out, f = {}, io.open(path, "r")
  if f then for l in f:lines() do out[#out + 1] = l end; f:close() end
  return out
end
local function entries(dir)
  local out, scan = {}, uv.fs_scandir(dir)
  while scan do
    local n = uv.fs_scandir_next(scan); if not n then break end
    out[#out + 1] = n
  end
  return out
end
-- pid -> command line and environment, of this user's processes. macOS does not
-- run ps in a sandbox: `blind`, and the run is not called clean for it.
local blind = false
local function processes()
  local out = {}
  local p = assert(io.popen((uv.os_uname().sysname == "Darwin" and "ps -xEww" or "ps xeww") .. " -o pid=,command= 2>/dev/null"))
  blind = true
  for l in p:lines() do
    blind = false
    local pid, cmd = l:match("^%s*(%d+)%s+(.*)$")
    pid = tonumber(pid)
    if pid and pid ~= uv.os_getpid() and (cmd:find(root .. "/", 1, true) or cmd:find(bin, 1, true) == 1) then out[pid] = cmd end
  end
  p:close()
  return out
end
local function others()
  local n = 0
  for _, pid in ipairs(entries(runs)) do
    if pid ~= run then
      if uv.kill(tonumber(pid) or 0, 0) == 0 then n = n + 1 else os.remove(runs .. "/" .. pid) end
    end
  end
  return n
end

if begin then
  -- the name is known in advance, so take a directory only if it is ours alone
  uv.fs_mkdir(root, 448)
  local st = assert(uv.fs_lstat(root))
  assert(st.type == "directory" and st.uid == uv.getuid() and st.mode & 511 == 448, root .. " is not a private directory of this user")
  if others() == 0 and not uv.fs_stat(runs .. "/" .. run) then
    -- nothing else runs: what is here is from a run that was killed
    assert(sys.rmtree(root)); assert(uv.fs_mkdir(root, 448))
  end
  uv.fs_mkdir(runs, 448)
  local there, f = processes(), assert(io.open(runs .. "/" .. run, "w"))
  for pid in pairs(there) do f:write(pid, "\n") end   -- somebody's own use of this build
  f:close()
  for _, n in ipairs(lines(names)) do uv.fs_mkdir(root .. "/" .. n, 448) end
  os.exit(0)
end

local mine = runs .. "/" .. run
local started = uv.fs_stat(mine)
if not started then io.write("leftovers: nothing was started under this ctest\n"); os.exit(0) end
local before = {}
for _, pid in ipairs(lines(mine)) do before[tonumber(pid) or 0] = true end
os.remove(mine)
if others() > 0 then io.write("leftovers: skipped, another run is using this build\n"); os.exit(77) end

-- a process told to stop may take a moment
local left
local deadline = uv.hrtime() + 20e9
repeat
  left = processes()
  for pid in pairs(before) do left[pid] = nil end
  if not next(left) then break end
  uv.sleep(200)
until uv.hrtime() > deadline
local count = 0
for pid, cmd in pairs(left) do
  count = count + 1
  local test = cmd:match("TMPDIR=" .. root:gsub("%p", "%%%0") .. "/([%w_.-]+)") or "a test"
  io.write("FAIL: ", test, " left process ", pid, " running: ", (cmd:sub(1, 200):gsub("%c", " ")), "\n")
  uv.kill(pid, "sigterm")
end
local inbuild = os.getenv("BOGGART_LEFTOVERS_TESTTMP")
for _, base in ipairs({ root, inbuild }) do
  for _, test in ipairs(entries(base)) do
    for _, n in ipairs(entries(base .. "/" .. test)) do
      if n:find("^bog%-idx%-") or n:find("^bog%-snap%-") then
        count = count + 1
        io.write("FAIL: ", test, " left a checkpoint's index: ", base, "/", test, "/", n, "\n")
      end
    end
  end
end
local tmp, note = "/tmp", {}
for _, n in ipairs(entries(tmp)) do
  local st = uv.fs_lstat(tmp .. "/" .. n)
  if st and st.uid == uv.getuid() and st.birthtime.sec >= started.birthtime.sec and tmp .. "/" .. n ~= root then note[#note + 1] = n end
end
table.sort(note)
if #note > 0 then io.write("made directly in /tmp meanwhile (", #note, "): ", table.concat(note, " "), "\n") end
-- the suites that need their TMPDIR in the build tree (git discovery capped there)
for _, d in ipairs(inbuild and entries(inbuild) or {}) do
  for _, n in ipairs(entries(inbuild .. "/" .. d)) do sys.rmtree(inbuild .. "/" .. d .. "/" .. n) end
end
if not sys.rmtree(root) then count = count + 1; io.write("FAIL: ", root, " could not be removed\n") end
if count == 0 and blind then io.write("leftovers: skipped, ps does not run here: processes were not looked at\n"); os.exit(77) end
if count == 0 then io.write("leftovers: none\n") end
os.exit(count == 0 and 0 or 1)
