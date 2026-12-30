-- snapshot_files.lua -- the git-free checkpoint backend (lua/snapshot.lua,
-- BPROJ-26) in a folder with no repo:
--
--   * capability detection: a git work tree uses git, a plain folder the file
--     store, the home directory nothing (with a reason)
--   * `checkpoint` / `restore` / `git_diff` / `history` work in the plain
--     folder through the file store: restore rewrites changed and deleted
--     files, removes ones made since, keeps file modes, and checkpoints the
--     tree it replaced first
--   * per-turn checkpoints of the active session land there too, with the
--     git backend's no-op reuse and keep bound
--   * the stat cache notices a same-size edit, and a symlink is never followed
--   * doctor names the backend
local uv = require("uv")

local passed, failed = 0, 0
local function ok(cond, name)
  if cond then passed = passed + 1 else failed = failed + 1; io.write("FAIL: ", name, "\n") end
end
local function eq(a, b, name)
  if a == b then passed = passed + 1
  else failed = failed + 1; io.write("FAIL: ", name, " (", tostring(a), " ~= ", tostring(b), ")\n") end
end
local function q(s) return "'" .. tostring(s):gsub("'", "'\\''") .. "'" end
local function sh(cmd)
  local p = io.popen(cmd .. " 2>&1; echo \"::$?\"")
  local out = p:read("a"); p:close()
  local body, code = out:match("^(.-)::(%d+)%s*$")
  return ((body or out):gsub("%s+$", "")), tonumber(code)
end
local function write(path, s) local f = assert(io.open(path, "wb")); f:write(s); f:close() end
-- the tool bodies directly: checkpoint and restore are gated, and the gate is
-- not under test
local function read(path)
  local f = io.open(path, "rb"); if not f then return nil end
  local s = f:read("a"); f:close(); return s
end

local original = assert(uv.cwd())
local tmp = os.tmpname()
os.remove(tmp)
assert(sys.mkdir_p(tmp .. "_d"))
local real = assert(uv.fs_realpath(tmp .. "_d"))
local plain = real .. "/plain"
assert(sys.mkdir_p(plain .. "/sub"))
-- the store goes in a data dir of the test's own
local saved_userdir = bog.userdir
bog.userdir = real .. "/data"
assert(sys.mkdir_p(bog.userdir))

local SN = require("snapshot")
local GT = require("gittools")
local tools = require("tools")
local S = { id = 77, messages = {} }
local saved_active = bog.active_session
bog.active_session = function() return S end

local result_ok, err = xpcall(function()
  -- detection --------------------------------------------------------------------
  eq(SN.backend(plain), "files", "a plain folder uses the file store")
  eq(SN.backend(original), (select(2, sh("git --version")) == 0) and "git" or "files",
    "the source checkout uses git when git is there")
  -- $HOME under ctest is inside the build tree, a git work tree; stand one in
  local fake_home = real .. "/home"
  assert(sys.mkdir_p(fake_home))
  local saved_home = sys.home
  sys.home = function() return fake_home end
  local home_b, home_why = SN.backend(fake_home)
  sys.home = saved_home
  ok(home_b == nil and tostring(home_why):find("home directory"), "the home directory is refused, with a reason")
  ok(SN.describe(plain):find("^files %(") and SN.describe(plain):find(real .. "/data/snapshots/", 1, true),
    "describe names the backend and the store")

  uv.chdir(plain)
  write(plain .. "/a.txt", "one\ntwo\nthree\n")
  write(plain .. "/sub/b.txt", "bee\n")
  write(plain .. "/run.sh", "#!/bin/sh\necho hi\n")
  sys.chmod(plain .. "/run.sh", tonumber("755", 8))

  -- checkpoint / diff / restore through the tools ---------------------------------
  local out = tools.registry.checkpoint.run({ label = "before" })
  ok(out:find("checkpoint 'before' %-> %x+ %(refs/boggart/checkpoints/before%)"), "checkpoint works with no repo: " .. out)
  eq(tools.run("git_diff", {}), "(no differences)", "nothing changed since the checkpoint")

  write(plain .. "/a.txt", "one\nTWO\nthree\n")
  os.remove(plain .. "/sub/b.txt")
  write(plain .. "/new.txt", "fresh\n")
  sys.chmod(plain .. "/run.sh", tonumber("644", 8))
  local d = tools.run("git_diff", { ref = "before" })
  ok(d:find("--- a/a.txt", 1, true) and d:find("-two", 1, true) and d:find("+TWO", 1, true),
    "diff shows the edited line")
  ok(d:find("+++ /dev/null", 1, true) and d:find("-bee", 1, true), "diff shows the deleted file")
  ok(d:find("--- /dev/null", 1, true) and d:find("+fresh", 1, true), "diff shows the new file")

  local r = tools.registry.restore.run({ sha = "before" })
  ok(r:find("^restored working tree to %x+"), "restore by label: " .. r)
  eq(read(plain .. "/a.txt"), "one\ntwo\nthree\n", "the edit is undone")
  eq(read(plain .. "/sub/b.txt"), "bee\n", "the deleted file is back")
  eq(read(plain .. "/new.txt"), nil, "the file made since is removed")
  local _, _, _, mode = sys.stat(plain .. "/run.sh")
  eq(mode, tonumber("755", 8), "the file's mode is restored")
  local safety = r:match("the tree before is (%S+)%)")
  ok(safety and safety:find("^refs/boggart/checkpoints/pre%-restore%-"), "restore names its safety checkpoint")
  -- and the restore is itself undoable
  tools.registry.restore.run({ sha = safety })
  eq(read(plain .. "/new.txt"), "fresh\n", "restoring the safety checkpoint undoes the restore")
  eq(read(plain .. "/a.txt"), "one\nTWO\nthree\n", "including the edit")
  tools.registry.restore.run({ sha = "before" })

  -- an id prefix works, and a bad name says so
  local id = assert(SN.checkpoint(plain, "refs/boggart/checkpoints/again"))
  ok(tools.registry.restore.run({ sha = id:sub(1, 10) }):find("^restored"), "restore by id prefix")
  ok(tools.registry.restore.run({ sha = "no-such" }):find("no checkpoint no%-such"), "an unknown name is an error")

  -- a label is found as it was given, spaces and all (BMUX-353)
  tools.registry.checkpoint.run({ label = "two words" })
  ok(tools.registry.restore.run({ sha = "two words" }):find("^restored"), "restore by a label with a space")

  -- restores in one second: each safety checkpoint keeps its own name
  do
    local real_time, now = os.time, os.time()
    os.time = function(t) if t then return real_time(t) end return now end
    write(plain .. "/new.txt", "first\n")
    local s1 = assert(SN.restore(plain, "before")).safety
    write(plain .. "/new.txt", "second\n")
    local s2 = assert(SN.restore(plain, "before")).safety
    os.time = real_time
    ok(s1 ~= s2, "two restores in one second have two safety refs (" .. s1 .. ")")
    assert(SN.restore(plain, s1))
    eq(read(plain .. "/new.txt"), "first\n", "the first one's tree is still there")
    assert(SN.restore(plain, s2))
    eq(read(plain .. "/new.txt"), "second\n", "and the second's")
    assert(SN.restore(plain, "before"))
  end

  -- a file renamed by case only is one file on a disk that ignores case: it
  -- must be there after the restore
  if read(plain .. "/A.TXT") then
    assert(uv.fs_rename(plain .. "/a.txt", plain .. "/A.txt"))
    assert(SN.restore(plain, "before"))
    eq(read(plain .. "/a.txt"), "one\ntwo\nthree\n", "a case-only rename is undone and the file kept")
  end

  -- the stat cache: a same-size edit in the same second is still seen
  write(plain .. "/a.txt", "one\ntwX\nthree\n")
  ok(tools.run("git_diff", { ref = id }):find("+twX", 1, true), "a same-size, same-second edit is diffed")

  -- a symlink is not followed, so restore cannot write through it
  write(plain .. "/a.txt", "one\ntwo\nthree\n")
  local outside = real .. "/outside"
  assert(sys.mkdir_p(outside))
  sh("ln -s " .. q(outside) .. " " .. q(plain .. "/link"))
  local lid = assert(SN.checkpoint(plain, "refs/boggart/checkpoints/withlink"))
  local lm = assert(SN.history({ cwd = plain, limit = 1 }))
  eq(lm[1].sha, lid, "history's newest is the last checkpoint")
  write(outside .. "/x.txt", "outside\n")
  SN.restore(plain, lid)
  eq(read(outside .. "/x.txt"), "outside\n", "a file behind a symlink is not touched by restore")
  sh("rm -f " .. q(plain .. "/link"))

  -- per-turn checkpoints of the active session -------------------------------------
  local h = GT.install_auto_checkpoint()
  ok(h ~= nil, "the turn:end hook installs")
  write(plain .. "/a.txt", "turn one\n")
  bog.events.emit("turn:end", { session = S.id, stop = "end_turn" })
  bog.events.emit("turn:end", { session = S.id, stop = "end_turn" })
  write(plain .. "/sub/b.txt", "turn three\n")
  bog.events.emit("turn:end", { session = S.id, stop = "end_turn" })
  bog.events.emit("turn:end", { session = 999, stop = "end_turn" })
  local rows = assert(GT.history({ session = S.id }))
  eq(#rows, 3, "three turns, three checkpoints; another session's turn wrote none")
  eq(rows[1].turn, 3, "newest first")
  eq(table.concat(rows[1].files, ","), "sub/b.txt", "turn 3 changed sub/b.txt")
  eq(#rows[2].files, 0, "the no-op turn changed nothing")
  eq(rows[2].sha, rows[3].sha, "and reuses turn 1's snapshot")
  ok(#assert(GT.history({ path = "sub" })) >= 1, "a directory path filter matches files under it")
  local ht = tools.run("history", { session = tostring(S.id) })
  ok(ht:find("session 77 turn 3", 1, true) and ht:find("sub/b.txt", 1, true), "the history tool reads the file store")

  -- restore to turn 1
  tools.registry.restore.run({ sha = rows[3].sha })
  eq(read(plain .. "/sub/b.txt"), "bee\n", "restoring turn 1 undoes turn 3")

  local keep = GT.SESSION_KEEP
  GT.SESSION_KEEP = 2
  write(plain .. "/c.txt", "see\n")
  bog.events.emit("turn:end", { session = S.id, stop = "end_turn" })
  GT.SESSION_KEEP = keep
  local rs = assert(GT.history({ session = S.id }))
  eq(#rs, 2, "SESSION_KEEP bounds the turn refs kept")
  eq(rs[1].turn, 4, "numbering continues")

  -- a tree over the file bound is refused, not cut short
  local maxf = SN.MAX_FILES
  SN.MAX_FILES = 2
  local cp, why = SN.checkpoint(plain, "refs/boggart/checkpoints/toobig")
  SN.MAX_FILES = maxf
  ok(cp == nil and tostring(why):find("too big"), "a tree over MAX_FILES is refused")

  -- doctor names the backend
  local doc = bog.lifecycle.doctor()
  ok(doc:find("checkpoints%s+files %(") ~= nil, "doctor reports the file backend for a plain folder")
end, debug.traceback)

uv.chdir(original)
bog.active_session = saved_active
bog.userdir = saved_userdir
if bog.__auto_checkpoint then bog.events.off(bog.__auto_checkpoint); bog.__auto_checkpoint = nil end
sh("rm -rf " .. q(real))
if not result_ok then io.write("FAIL: ", tostring(err), "\n"); failed = failed + 1 end

io.write(string.format("snapshot_files: %d passed, %d failed\n", passed, failed))
if failed > 0 then os.exit(1) end
