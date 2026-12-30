-- leftovers_check.lua -- tests/leftovers.lua does what a test run relies on:
-- a process a test left running fails the run, is named with its test and
-- stopped; a checkpoint's index a test left fails it too; the directories go,
-- with what is in them; a run that left nothing passes; a second run of the
-- same build at once is neither cleaned up under nor blamed; and what a killed
-- run left is cleared by the next one.
if package.config:sub(1, 1) == "\\" then os.exit(77) end
local uv, proc = require("uv"), require("proc")
local function q(s) return "'" .. s:gsub("'", "'\\''") .. "'" end
local base = assert(uv.fs_realpath(assert(uv.fs_mkdtemp((os.getenv("TMPDIR") or "/tmp"):gsub("/+$", "") .. "/lo-XXXXXX"))))
local root, exe = base .. "/root", uv.exepath()
local names = assert(io.open(base .. "/names", "w")); names:write("alpha\nbeta\n"); names:close()
-- a run is the ctest process: two live ones here, and one that is gone
local me, other = tostring(uv.os_getpid()), tostring(uv.os_getppid())
local function call(what, run)
  return proc.run(string.format("exec env BOGGART_LEFTOVERS=%s BOGGART_LEFTOVERS_ROOT=%s BOGGART_LEFTOVERS_NAMES=%s "
    .. "BOGGART_LEFTOVERS_BIN=%s BOGGART_LEFTOVERS_TESTTMP=%s BOGGART_LEFTOVERS_RUN=%s %s --eval tests/leftovers.lua",
    what, q(root), q(base .. "/names"), q(base .. "/no-such-program"), q(base .. "/testtmp"), run or me, q(exe)), 120)
end
local function touch(path) assert(io.open(path, "w")):close() end
local ok, why = xpcall(function()
  local r = call("begin"); assert(r.code == 0, r.out)
  assert(uv.fs_stat(root).mode & 511 == 448, "the root is private")
  assert(uv.fs_stat(root .. "/alpha") and uv.fs_stat(root .. "/beta"), "every test has a directory")
  touch(root .. "/alpha/file")
  sys.mkdir_p(base .. "/testtmp/gamma/dir"); touch(base .. "/testtmp/gamma/dir/file")
  r = call("begin"); assert(r.code == 0 and uv.fs_stat(root .. "/alpha/file"), "asked twice, a run keeps what it has")
  r = call("end"); assert(r.code == 0 and r.out:find("leftovers: none", 1, true), r.out)
  assert(not uv.fs_stat(root), "the directories are gone")
  assert(uv.fs_stat(base .. "/testtmp/gamma") and not uv.fs_stat(base .. "/testtmp/gamma/dir"), "one in the build tree is emptied")
  r = call("end"); assert(r.code == 0, "asked twice, there is nothing to do: " .. r.out)

  -- a test that leaves a process behind
  assert(call("begin").code == 0)
  local left = proc.start("TMPDIR=" .. q(root .. "/beta") .. " exec " .. q(exe) .. " --eval tests/fixtures/sleeps.lua", 200)
  local deadline = uv.hrtime() + 60e9
  while not left:result().out:find("asleep", 1, true) and uv.hrtime() < deadline do uv.run("nowait"); uv.sleep(20) end
  r = call("end")
  assert(r.code == 1 and r.out:find("beta left process " .. tostring(left.pid), 1, true), "it is named with its test: " .. r.out)
  left:wait(); assert(left.done and not uv.fs_stat(root), "it was stopped and the directories are gone")

  -- a checkpoint that did not remove its index, in either kind of directory
  assert(call("begin").code == 0)
  sys.mkdir_p(root .. "/alpha/bog-snap-aaaaaa"); sys.mkdir_p(base .. "/testtmp/gamma/bog-snap-bbbbbb")
  r = call("end")
  assert(r.code == 1 and r.out:find("alpha left a checkpoint's index", 1, true) and r.out:find("gamma left a checkpoint's index", 1, true), r.out)
  assert(not uv.fs_stat(root), "and the directories are gone")

  -- another run of this build at the same time
  assert(call("begin", other).code == 0); touch(root .. "/alpha/file")
  assert(call("begin").code == 0 and uv.fs_stat(root .. "/alpha/file"), "a second run does not clear the first one's files")
  r = call("end"); assert(r.code == 77 and uv.fs_stat(root .. "/alpha/file"), "nor remove them when it ends: " .. r.out)
  assert(call("end", other).code == 0 and not uv.fs_stat(root), "the last one out does")

  -- a run that was killed: its number is no longer a process
  local gone = proc.run("echo $$", 60).out:match("%d+")
  assert(call("begin", gone).code == 0); touch(root .. "/alpha/file")
  assert(call("begin").code == 0 and not uv.fs_stat(root .. "/alpha/file"), "the next run clears what it left")
  assert(call("end").code == 0)

  -- not a directory of ours alone: refused, never used
  assert(uv.fs_mkdir(root, 493)); assert(uv.fs_chmod(root, 493))
  r = call("begin"); assert(r.code ~= 0 and r.out:find("not a private directory", 1, true), r.out)
end, debug.traceback)
sys.rmtree(base)
if not ok then io.stderr:write(tostring(why), "\n"); os.exit(1) end
io.write("leftovers_check: ok\n")
