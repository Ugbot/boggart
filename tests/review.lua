-- review.lua -- the thread-review model (lua/review.lua): what a thread changed
-- against its base, per turn, per file, and which commits carry its trailer.
-- Runs against a real temp repo: a worktree branch with two commits and one
-- untracked file, then main moves on underneath it.
local review = require("review")
local json = require("json")
local uv = require("uv")

local passed, failed = 0, 0
local function ok(cond, name)
  if cond then passed = passed + 1 else failed = failed + 1; io.write("FAIL: ", name, "\n") end
end
local function eq(a, b, name)
  if a == b then passed = passed + 1
  else failed = failed + 1; io.write("FAIL: ", name, " (", tostring(a), " ~= ", tostring(b), ")\n") end
end

local ID = { "-c", "user.name=t", "-c", "user.email=t@example.invalid", "-c", "commit.gpgsign=false" }
local function g(dir, args)
  local argv = {}
  for _, a in ipairs(args) do argv[#argv + 1] = a end
  local out, code = git.run(dir, argv)
  assert(out and code == 0, "git " .. table.concat(args, " ") .. " failed: " .. tostring(out))
  return out
end
local function commit(dir, msg)
  local argv = {}
  for _, a in ipairs(ID) do argv[#argv + 1] = a end
  argv[#argv + 1] = "commit"; argv[#argv + 1] = "-q"; argv[#argv + 1] = "-m"; argv[#argv + 1] = msg
  return g(dir, argv)
end
local function write(path, text)
  local f = assert(io.open(path, "wb")); f:write(text); f:close()
end
local function lines(n, tag)
  local t = {}
  for i = 1, n do t[#t + 1] = tag .. " line " .. i end
  return table.concat(t, "\n") .. "\n"
end

-- ---- a repo with main, and a worktree branch off it -----------------------
local root = assert(uv.fs_mkdtemp(sys.tmpdir() .. "/bog-review-XXXXXX"))
local main = root .. "/main"
local wt = root .. "/wt"
assert(uv.fs_mkdir(main, 448))
g(main, { "init", "-q", "-b", "main" })
write(main .. "/base.txt", lines(3, "base"))
write(main .. "/.gitignore", "*.log\n")
write(main .. "/keep.log", "tracked although ignored\n")
g(main, { "add", "base.txt", ".gitignore" })
g(main, { "add", "-f", "keep.log" })
commit(main, "base")
g(main, { "worktree", "add", "-q", "-b", "feat", wt, "main" })

write(wt .. "/a.txt", lines(5, "a"))
g(wt, { "add", "a.txt" })
commit(wt, "add a\n\nBoggart-Thread: th1")
write(wt .. "/b.txt", lines(2, "b"))
g(wt, { "add", "b.txt" })
commit(wt, "add b\n\nBoggart-Thread: th10")
write(wt .. "/new.txt", lines(4, "new"))   -- untracked, never added

local head = g(wt, { "rev-parse", "HEAD" })

-- the reference numbers, straight from git
local function expected()
  local mb = g(wt, { "merge-base", "main", "HEAD" })
  local add, rem = 0, 0
  for a, r in g(wt, { "diff", "--numstat", mb }):gmatch("(%d+)%s+(%d+)%s+[^\n]+") do
    add = add + tonumber(a); rem = rem + tonumber(r)
  end
  return add + 4, rem, mb   -- + new.txt's four lines
end

local t = { cwd = wt, base = "main", id = "th1" }

local function check_thread(label)
  local r, err = review.thread(t)
  ok(r ~= nil, label .. ": review.thread returns a result (" .. tostring(err) .. ")")
  if not r then return end
  local add, rem, mb = expected()
  eq(#r.files, 3, label .. ": two commits plus one untracked file is three files")
  eq(r.head_sha, head, label .. ": head_sha is git rev-parse HEAD")
  eq(r.merge_base, mb, label .. ": merge_base is git merge-base main HEAD")
  eq(r.added, add, label .. ": added = numstat vs merge-base + untracked lines")
  eq(r.removed, rem, label .. ": removed = numstat vs merge-base")
  eq(r.branch, "feat", label .. ": branch is the worktree's branch")
  eq(r.thread_id, "th1", label .. ": thread_id carried through")
  eq(r.base, "main", label .. ": base carried through")
  local by = {}
  for _, f in ipairs(r.files) do by[f.path] = f end
  ok(by["a.txt"] and by["a.txt"].status == "A" and by["a.txt"].added == 5, label .. ": a.txt added, 5 lines")
  ok(by["b.txt"] and by["b.txt"].status == "A" and by["b.txt"].added == 2, label .. ": b.txt added, 2 lines")
  ok(by["new.txt"] and by["new.txt"].status == "A" and by["new.txt"].added == 4,
     label .. ": untracked new.txt counted, 4 lines")
  ok(not by["keep.log"], label .. ": a tracked-but-ignored file is not reported deleted")
  ok(not by["m.txt"], label .. ": main's own later commit is not the thread's change")
  ok(type(r.patch) == "string" and r.patch:find("+new line 1", 1, true), label .. ": patch includes the untracked file")
  eq(r.truncated, false, label .. ": a small patch is not truncated")
end

check_thread("before main moves")

-- the snapshot is read-only: index and status untouched
local status = g(wt, { "status", "--porcelain" })
eq(status, "?? new.txt", "status still shows only the untracked file after review")

-- main gains an unrelated commit
write(main .. "/m.txt", lines(7, "m"))
g(main, { "add", "m.txt" })
commit(main, "unrelated on main")
check_thread("after main moves")

-- ---- JSON, truncation, stat_only ------------------------------------------
local r = assert(review.thread(t))
local s, jerr = pcall(json.encode, r)
ok(s, "json.encode(review.thread(...)) succeeds: " .. tostring(jerr))
if s then
  local back = json.decode(jerr)
  eq(#back.files, 3, "json round trip keeps three files")
end
local small = assert(review.thread(t, { max_bytes = 100 }))
ok(#small.patch <= 100, "patch cut to max_bytes")
eq(small.truncated, true, "truncated flag set when cut")
eq(#small.files, 3, "truncation does not touch the file list")
local stat = assert(review.thread(t, { stat_only = true }))
eq(stat.patch, nil, "stat_only omits the patch")
eq(stat.added, r.added, "stat_only keeps the totals")
ok(pcall(json.encode, small) and pcall(json.encode, stat), "truncated and stat-only results encode")

local nr, nerr = review.thread({ cwd = wt, base = "no-such-branch" })
ok(nr == nil and type(nerr) == "string", "an unknown base is nil plus a reason")

-- ---- review.file ----------------------------------------------------------
local f = assert(review.file(t, "a.txt"))
eq(f.path, "a.txt", "file returns its path")
ok(f.patch:find("+a line 5", 1, true) and not f.patch:find("b.txt", 1, true), "file patch is that file only")
local un = assert(review.file(t, "new.txt"))
ok(un.patch:find("+new line 4", 1, true), "file patch covers an untracked file")
for _, bad in ipairs({ "../x", "/etc/passwd", "a/../../x", "..", "", "C:\\x" }) do
  local v, why = review.file(t, bad)
  ok(v == nil and type(why) == "string", "file rejects " .. string.format("%q", bad))
end
local magic = assert(review.file(t, ":(top)a.txt"))
eq(magic.patch, "", "pathspec magic is taken literally, not as magic")

-- ---- commits_for_thread ---------------------------------------------------
local c1 = review.commits_for_thread("th1", wt)
eq(#c1, 1, "exactly one commit carries Boggart-Thread: th1 (th10 is not th1)")
eq(c1[1], g(wt, { "rev-parse", "HEAD~1" }), "it is the first commit")
eq(#review.commits_for_thread("th10", wt), 1, "th10 finds its own commit")
eq(#review.commits_for_thread("nobody", wt), 0, "an unknown thread has no commits")
ok(pcall(json.encode, review.commits_for_thread("nobody", wt)), "an empty commit list encodes")

-- rev is a revision, never a git option: an option-shaped rev must not reach
-- git log's argv (where --output=<file> would write a file, for one)
eq(#review.commits_for_thread("th1", wt, "feat"), 1, "a branch name is a valid rev")
eq(#review.commits_for_thread("th1", wt, head), 1, "a full sha is a valid rev")
eq(#review.commits_for_thread("th10", wt, "HEAD~1"), 0, "rev limits the walk (th10 is above HEAD~1)")
local function exists(p) return uv.fs_stat(p) ~= nil end
local pwned = root .. "/pwned"
for _, bad in ipairs({ "--output=" .. pwned, "-o" .. pwned, "--all", "-p", "-", "--",
                       "--end-of-options", "HEAD --output=" .. pwned, "main..feat",
                       "no-such-rev", "", "HEAD\n--all", "HEAD\0x" }) do
  local shas, why = review.commits_for_thread("th1", wt, bad)
  ok(type(shas) == "table" and #shas == 0 and type(why) == "string",
     "commits_for_thread rejects rev " .. string.format("%q", bad))
end
ok(not exists(pwned), "no rev managed to make git write a file")
local tshas, twhy = review.commits_for_thread({ id = "th1", cwd = wt }, nil, "--output=" .. pwned)
ok(#tshas == 0 and type(twhy) == "string" and not exists(pwned), "the thread-table form validates rev too")

-- the thread base goes through the same check
for _, bad in ipairs({ "--output=" .. pwned, "-p", "HEAD\n--all", "main\0x" }) do
  local v, why = review.thread({ cwd = wt, base = bad })
  ok(v == nil and type(why) == "string", "thread rejects base " .. string.format("%q", bad))
  local fv, fwhy = review.file({ cwd = wt, base = bad }, "a.txt")
  ok(fv == nil and type(fwhy) == "string", "file rejects base " .. string.format("%q", bad))
end
ok(not exists(pwned), "no base managed to make git write a file")
local bysha = assert(review.thread({ cwd = wt, base = g(main, { "rev-parse", "main" }) }, { stat_only = true }))
eq(#bysha.files, 3, "a sha works as a base")

-- ---- review.turn ----------------------------------------------------------
local none = review.turn(t, 2)
ok(none and none.available == false and type(none.why) == "string", "no turn refs -> available=false, no raise")
local noid = review.turn({ cwd = wt, base = "main" }, 1)
ok(noid and noid.available == false, "a thread without an id has no turns")
local badid = review.turn({ cwd = wt, base = "main", id = "../x" }, 1)
ok(badid and badid.available == false, "a ref-unsafe thread id has no turns")

assert(git.checkpoint(wt, "refs/boggart/th1/turn-1"))
write(wt .. "/turn2.txt", lines(3, "t2"))
write(wt .. "/new.txt", lines(4, "new") .. "one more\n")
assert(git.checkpoint(wt, "refs/boggart/th1/turn-2"))
local tr = review.turn(t, 2)
ok(tr and tr.available == true, "turn 2 is available with turn-1 and turn-2 refs")
if tr and tr.available then
  local paths = {}
  for _, x in ipairs(tr.files) do paths[#paths + 1] = x.path end
  table.sort(paths)
  eq(table.concat(paths, ","), "new.txt,turn2.txt", "turn 2 reports only turn 2's files")
  eq(tr.added, 4, "turn 2 added lines")
  eq(tr.turn, 2, "turn number carried")
  ok(pcall(json.encode, tr), "a turn encodes")
end
local t1 = review.turn(t, 1)
ok(t1 and t1.available == false, "turn 1 without a turn-0 ref is unavailable")

-- ---- a patch written to a file as it is applies (BMUX-358) ------------------
-- its last lines are the ones trimming output breaks: a blank context line, and
-- a line that ends in CRLF
do
  write(main .. "/tail.txt", "one\ntwo\n\n\n\n")
  write(main .. "/crlf.txt", "one\r\n")
  g(main, { "add", "tail.txt", "crlf.txt" })
  commit(main, "files whose last lines matter")
  local wt2, back = root .. "/wt2", root .. "/back"
  g(main, { "worktree", "add", "-q", "-b", "tails", wt2, "main" })
  g(main, { "worktree", "add", "-q", "--detach", back, "main" })
  write(wt2 .. "/tail.txt", "one\nTWO\n\n\n\n")
  write(wt2 .. "/crlf.txt", "one\r\ntwo\r\n")
  local view = { cwd = wt2, base = "main", id = "th2" }
  local function read(p) local f2 = assert(io.open(p, "rb")); local d = f2:read("a"); f2:close(); return d end
  local function applies(label, patch, file, want)
    write(root .. "/p.diff", patch or "")
    local out, code = git.run(back, { "apply", "--whitespace=nowarn", root .. "/p.diff" })
    eq(code, 0, label .. ": git apply takes it (" .. tostring(out) .. ")")
    eq(read(back .. "/" .. file), want, label .. ": and makes the same file")
    g(back, { "checkout", "-q", "--", "." })
  end
  local function check(label)
    applies(label .. ", blank context last", (review.file(view, "tail.txt") or {}).patch, "tail.txt", "one\nTWO\n\n\n\n")
    applies(label .. ", CRLF last", (review.file(view, "crlf.txt") or {}).patch, "crlf.txt", "one\r\ntwo\r\n")
    -- what git says on stderr (a warning; here its trace) stays out of a patch,
    -- and is still there when git fails
    local uv, ship = require("uv"), require("ship")
    uv.os_setenv("GIT_TRACE", "1")
    local out, code = ship.git_any(wt2, { "diff" }, 30, true)
    local bad, bcode = ship.git_any(wt2, { "diff", "no-such-revision" }, 30, true)
    uv.os_unsetenv("GIT_TRACE")
    eq(code, 0, label .. ": git diff ran")
    eq(out:sub(1, 11), "diff --git ", label .. ": the patch starts the output")
    eq(out:find("trace:", 1, true), nil, label .. ": git's own messages are not in it")
    ok(bcode ~= 0 and bad:find("no-such-revision", 1, true), label .. ": a failure still says why")
    applies(label .. ", the whole thread", (review.thread(view) or {}).patch, "tail.txt", "one\nTWO\n\n\n\n")
  end
  check("inline")
  -- the serve's routes: git as proc children (ship.offloop)
  local sched, ran = require("sched"), false
  sched.add("review-offloop", coroutine.create(function()
    require("ship").offloop(check, "off the loop")
    ran = true
  end))
  sched.run({ should_stop = function() return not sched.alive("review-offloop") end })
  ok(ran, "the off-loop check ran")
  eq(g(wt2, { "rev-parse", "HEAD" }):find("%s"), nil, "git.run still drops the last newline of anything else")
end

io.write(string.format("review: %d passed, %d failed\n", passed, failed))
if failed > 0 then os.exit(1) end
