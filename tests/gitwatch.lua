-- gitwatch.lua -- git metadata for the workspace sidebar (BMUX-44,
-- lua/gitwatch.lua) against real repositories: branch t/x one commit ahead
-- of its upstream with a modified and an untracked file reads as branch t/x,
-- ahead 1, dirty, 2 files; a commit in a linked worktree and a `git switch`
-- are seen through file-system events with the poll turned off, the switch
-- inside 100 ms (HEAD read directly, BMUX-43); a settled
-- repository is not read again on its own (reading the status must not wake
-- its own watch); a directory outside any repository is `false`.
-- Exits 77 when git is not on PATH.
local passed, failed = 0, 0
local function ok(c, n) if c then passed = passed + 1 else failed = failed + 1; io.write("FAIL: ", n, "\n") end end
local function eq(a, b, n) ok(a == b, n .. " (" .. tostring(a) .. " ~= " .. tostring(b) .. ")") end
local uv = require("uv")
local GW = require("gitwatch")

-- ---- parsing, no git needed ------------------------------------------------------
do
  local s = GW.parse(table.concat({
    "# branch.oid 0123456789abcdef0123456789abcdef01234567",
    "# branch.head feature/x",
    "# branch.upstream origin/feature/x",
    "# branch.ab +3 -2",
    "1 .M N... 100644 100644 100644 aaa bbb src/a.c",
    "2 R. N... 100644 100644 100644 aaa bbb R100 new.c\told.c",
    "u UU N... 100644 100644 100644 100644 a b c conflict.c",
    "? notes.txt",
  }, "\n"))
  eq(s.branch, "feature/x", "parse: branch")
  eq(s.upstream, "origin/feature/x", "parse: upstream")
  eq(s.ahead, 3, "parse: ahead"); eq(s.behind, 2, "parse: behind")
  eq(s.files, 4, "parse: every entry is a file"); eq(s.untracked, 1, "parse: untracked")
  eq(s.conflicts, 1, "parse: conflicts"); ok(s.dirty, "parse: dirty")
  local d = GW.parse("# branch.oid (initial)\n# branch.head main\n")
  ok(d.head == nil and not d.dirty and d.files == 0, "parse: unborn and clean")
  local x = GW.parse("# branch.oid abc\n# branch.head (detached)\n")
  ok(x.detached and x.branch == nil, "parse: detached head")
  local b, det = GW.head("ref: refs/heads/feature/x\n")
  ok(b == "feature/x" and det == false, "head: a branch ref")
  local nb, ndet, oid = GW.head(string.rep("a", 40) .. "\n")
  ok(nb == nil and ndet == true and oid == string.rep("a", 40), "head: a detached object id")
  ok(GW.head("garbage") == nil and select(2, GW.head("garbage")) == nil, "head: anything else is unknown")
  local a, r = GW.numstat("3\t1\ta.c\n-\t-\timg.png\n10\t0\tb.c\n")
  eq(a, 13, "numstat: added"); eq(r, 1, "numstat: removed, binary counts zero")
end

do
  local out, code = git.run(".", { "--version" })
  if not out or code ~= 0 then
    io.write(string.format("gitwatch: %d passed, %d failed (git not available, skipping the rest)\n", passed, failed))
    os.exit(failed == 0 and 77 or 1)
  end
end

local function must(dir, args)
  local out, code = git.run(dir, args)
  if not out or code ~= 0 then error(table.concat(args, " ") .. " failed: " .. tostring(out)) end
  return out
end
local function write(p, s) local f = assert(io.open(p, "wb")); f:write(s); f:close() end
local function commit(dir, msg)
  must(dir, { "-c", "user.email=t@t", "-c", "user.name=t", "-c", "commit.gpgsign=false", "commit", "-q", "-m", msg })
end

-- realpath: the kernel and git report /private/var for /var on macOS
local TMP = uv.fs_realpath(sys.tmpdir()) or sys.tmpdir()
local root = string.format("%s/gitwatch-%d-%d", TMP, sys.pid(), os.time())
local origin, repo, wt, plain = root .. "/origin.git", root .. "/repo", root .. "/wt", root .. "/plain"
assert(sys.mkdir_p(origin)); assert(sys.mkdir_p(repo)); assert(sys.mkdir_p(plain))
must(origin, { "init", "-q", "--bare" })
must(repo, { "init", "-q" })
write(repo .. "/main.txt", "one\n")
must(repo, { "add", "main.txt" })
commit(repo, "initial")
must(repo, { "checkout", "-q", "-b", "t/x" })
must(repo, { "remote", "add", "origin", origin })
must(repo, { "push", "-q", "-u", "origin", "t/x" })
write(repo .. "/main.txt", "one\ntwo\n")
must(repo, { "add", "main.txt" })
commit(repo, "ahead")
write(repo .. "/main.txt", "one\ntwo\nthree\nfour\n")
write(repo .. "/new.txt", "untracked\n")
must(repo, { "branch", "other" })
must(repo, { "worktree", "add", "-q", wt, "-b", "wtb" })

-- how long a wait may go on before the thing waited for counts as missing. It
-- bounds a hang and measures nothing: a busy fseventsd has held events past the
-- 15 s this once was (BTEST-40).
local HANG_MS = 60000
local function wait_for(pred, ms)
  local t0 = uv.hrtime()
  local t = uv.new_timer()
  uv.timer_start(t, 5, 5, function() end)
  while not pred() and (uv.hrtime() - t0) / 1e6 < ms do uv.run("once") end
  uv.timer_stop(t); uv.close(t)
  return (uv.hrtime() - t0) / 1e6
end

-- settled: no read running or queued, and none started for quiet_ms. A
-- fixed sleep was not enough on a loaded machine: the subdirectory's or the
-- last switch's status read was still running when the idle check began.
local function settle(w, quiet_ms)
  local deadline = uv.hrtime() + HANG_MS * 1e6
  while uv.hrtime() < deadline do
    local reads = w.reads
    wait_for(function() return false end, quiet_ms or 300)
    local busy = false
    for _, r in pairs(w.repos) do if r.busy or r.again then busy = true end end
    if not busy and w.reads == reads then return true end
  end
  return false
end

-- flush: the file events from before the call have been delivered. Events come
-- roughly in order, but a busy fseventsd holds them for seconds, so no fixed
-- wait is long enough. A write outside every repository is watched for instead; it is
-- repeated because a stream the last new watch restarted can drop one. The
-- wait after it covers gitwatch's own debounce.
local mark = root .. "/mark"
assert(sys.mkdir_p(mark))
local marks, marked = 0, false
local mark_ev = uv.new_fs_event()
uv.fs_event_start(mark_ev, mark, {}, function(e, fname)
  -- only this call's file: an earlier call's repeat may still arrive
  if not e and fname and fname:match("([^/\\]+)$") == "m" .. marks then marked = true end
end)
uv.unref(mark_ev)
local function flush()
  local deadline = uv.hrtime() + HANG_MS * 1e6
  marks, marked = marks + 1, false
  while not marked and uv.hrtime() < deadline do
    write(mark .. "/m" .. marks, tostring(uv.hrtime()))
    wait_for(function() return marked end, 500)
  end
  wait_for(function() return false end, 200)
  return marked
end

-- A busy macOS drops file events: under load, one write in eight was reported to
-- no process at all, while later ones were (BTEST-40). With the poll off such a
-- change is never seen, however long the wait. So bare watchers on what gitwatch
-- watches note which files the kernel has reported, and reported() makes a change
-- again only while they have heard nothing either: one the kernel did report
-- and gitwatch missed still fails. They stay open to the end, since closing one
-- restarts the stream the others share.
local heard, bare = {}, {}   -- path -> when it was first reported
for _, d in ipairs({ repo .. "/.git", repo .. "/.git/refs/heads", wt }) do
  local ev = uv.new_fs_event()
  uv.fs_event_start(ev, d, {}, function(e, fname)
    local f = not e and fname and fname:match("([^/\\]+)$")
    if f and not heard[d .. "/" .. f] then heard[d .. "/" .. f] = uv.hrtime() end
  end)
  uv.unref(ev)
  bare[#bare + 1] = ev
end
-- change() writes `path` (heard[path] cleared first); done() is what it should lead to
local function reported(path, change, done)
  heard[path] = nil
  change()
  local t0 = uv.hrtime()
  while not done() and not heard[path] and (uv.hrtime() - t0) / 1e6 < HANG_MS do
    wait_for(function() return done() or heard[path] end, 1000)
    if not done() and not heard[path] then
      -- the same bytes, by rename, so nobody reads half a file
      local f = assert(io.open(path, "rb")); local text = f:read("a"); f:close()
      write(root .. "/again", text)
      assert(os.rename(root .. "/again", path))
    end
  end
  wait_for(done, HANG_MS)
end

local changes = {}
local w = GW.new{ poll_ms = 0, on_change = function(cwd, state) changes[#changes + 1] = { cwd = cwd, state = state } end }

-- ---- the acceptance repo -----------------------------------------------------------
eq(w:get(repo), nil, "first get starts the read and answers nil")
wait_for(function() return w:get(repo) end, HANG_MS)
local s = w:get(repo)
ok(type(s) == "table", "state arrives")
s = s or {}
eq(s.branch, "t/x", "branch")
eq(s.ahead, 1, "one commit ahead of origin/t/x")
eq(s.behind, 0, "none behind")
ok(s.dirty, "dirty")
eq(s.files, 2, "files: the modified and the untracked one")
eq(s.untracked, 1, "one untracked")
eq(s.added, 2, "diff size: two lines added against HEAD")
eq(s.removed, 0, "diff size: none removed")
ok(#changes >= 1 and changes[#changes].cwd == repo, "on_change names the cwd")

-- a subdirectory shares the repository's entry
assert(sys.mkdir_p(repo .. "/sub"))
wait_for(function() return w:get(repo .. "/sub") end, HANG_MS)
eq((w:get(repo .. "/sub") or {}).repo, s.repo, "a subdirectory reads its repository's state")

-- ---- settled means idle: the status read does not wake its own watch --------------
-- The setup's own writes can still be on their way here, and a read they cause
-- is right, so they are flushed first. Then one read is asked for and flushed
-- in turn: whatever it wrote has been reported by the time reads is counted.
-- A straggler can still slip past a mark, so a try with an extra read is
-- repeated, up to five times; a read that wakes its own watch adds one to
-- every try whose events arrive in time.
local extra
for _ = 1, 5 do
  ok(settle(w) and flush() and settle(w), "the repository settles, earlier file events in")
  local reads = w.reads
  w:refresh(repo)
  ok(settle(w) and flush(), "the asked-for read finishes, its file events in")
  extra = w.reads - reads - 1
  if extra == 0 then break end
end
eq(extra, 0, "no reads while nothing changes, beyond the one asked for")

-- ---- git switch, seen by event with the poll off ------------------------------------
must(repo, { "checkout", "-q", "--", "main.txt" })
os.remove(repo .. "/new.txt")
local HEAD = repo .. "/.git/HEAD"
reported(HEAD, function() must(repo, { "switch", "-q", "other" }) end,
  function() return (w:get(repo) or {}).branch == "other" end)
eq((w:get(repo) or {}).branch, "other", "git switch seen without a poll")
wait_for(function() return not (w:get(repo) or {}).dirty end, HANG_MS)
ok(not (w:get(repo) or {}).dirty, "clean after the changes are dropped")

-- ---- BMUX-43: a branch change shows inside 100 ms -----------------------------------
-- t/x and other are one commit, so each switch only rewrites HEAD; that is
-- read straight from the git directory, not after a git status (which alone
-- takes over 100 ms here). The settled repository is idle first, so nothing
-- else is in flight. The clock starts when the kernel's event for HEAD reaches
-- this process, marked by the bare libuv watcher on the git directory: with
-- fseventsd busy, events came over 200 ms late for everyone (BTEST-40). The
-- 100 ms is still wall-clock, and a loaded machine can
-- deschedule this process past it in any one try, so each switch gets up to
-- five tries (there and back); a HEAD read that waited on git status misses
-- every one. The same goes for the order: a status read started by an earlier
-- write's late event can run across the switch and rightly answer first, so
-- one try has to show the branch announced before the status.
local function switch_to(b)
  ok(settle(w), "settled before switching to " .. b)
  local seen = #changes
  local seen_at
  reported(HEAD, function() must(repo, { "switch", "-q", b }) end, function()
    if not seen_at and (w:get(repo) or {}).branch == b then seen_at = uv.hrtime() end
    return seen_at and heard[HEAD]
  end)
  local raw_at = heard[HEAD]
  local ms = seen_at and raw_at and (seen_at - raw_at) / 1e6 or math.huge
  -- t/x has an upstream that only git status reports: announced first
  -- without it, the branch came from HEAD and did not wait for the status
  local first = changes[seen + 1]
  return ms, b ~= "t/x" or (first and first.state.branch == "t/x" and first.state.upstream == nil)
end
for i, b in ipairs({ "t/x", "other", "t/x" }) do
  local from = (w:get(repo) or {}).branch
  local best, ordered = math.huge, false
  for _ = 1, 5 do
    local ms, from_head = switch_to(b)
    best, ordered = math.min(best, ms), ordered or from_head
    if best < 100 and ordered then break end
    switch_to(from)
  end
  ok(best < 100, "switch " .. i .. " to " .. b .. " seen in " .. string.format("%.0f", best) .. " ms of the kernel's event, under 100")
  ok(ordered, "switch " .. i .. " to " .. b .. ": the branch is announced from HEAD before git status")
end
wait_for(function() return (w:get(repo) or {}).upstream == "origin/t/x" end, HANG_MS)
eq((w:get(repo) or {}).upstream, "origin/t/x", "the full read follows and fills the upstream back in")
reported(HEAD, function() must(repo, { "switch", "-q", "other" }) end,
  function() return (w:get(repo) or {}).branch == "other" end)
eq((w:get(repo) or {}).upstream, nil, "t/x's upstream is not shown under other's name")
wait_for(function() return false end, 300)

-- ---- a commit in a linked worktree ---------------------------------------------------
wait_for(function() return w:get(wt) end, HANG_MS)
local before = w:get(wt) or {}
eq(before.branch, "wtb", "linked worktree branch")
ok(flush(), "the linked worktree's watches are live")
reported(wt .. "/w.txt", function() write(wt .. "/w.txt", "w\n") end,
  function() return (w:get(wt) or {}).dirty end)
ok((w:get(wt) or {}).dirty, "an untracked file in the linked worktree is seen")
local head
reported(repo .. "/.git/refs/heads/wtb", function()
  must(wt, { "add", "w.txt" })
  commit(wt, "from the worktree")
  head = must(wt, { "rev-parse", "HEAD" }):gsub("%s+$", "")
end, function() return (w:get(wt) or {}).head == head end)
eq((w:get(wt) or {}).head, head, "the linked worktree's commit is seen without a poll")
ok(not (w:get(wt) or {}).dirty, "and it is clean again")

-- ---- not a repository -------------------------------------------------------------------
wait_for(function() return w:get(plain) ~= nil end, HANG_MS)
eq(w:get(plain), false, "outside a repository: false")

-- ---- forget and close -----------------------------------------------------------------
w:forget(wt)
eq(#w:tracked(), 3, "forget drops the cwd")
uv.close(mark_ev)
for _, ev in ipairs(bare) do uv.close(ev) end
w:close()
eq(w:get(repo), nil, "closed: nothing")

-- the dirs stay for a post-mortem if anything failed; clean on success
if failed == 0 then sys.rmtree(root) end
io.write(string.format("gitwatch: %d passed, %d failed\n", passed, failed))
os.exit(failed == 0 and 0 or 1)
