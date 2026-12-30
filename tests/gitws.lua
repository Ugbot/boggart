-- gitws.lua -- the `git` C capability (src/lgit.c) against a REAL repository.
--
-- tests/gitcmd.lua stubs sys.exec, so nothing else runs lgit against git itself.
-- This suite builds a throwaway repo (committed file, untracked file, ignored
-- file, a linked worktree) and checks the snapshot/checkpoint paths end to end:
-- the tree they write, that they leave the user's index and status alone, and
-- that they leave no temp index behind in the temp directory. The second half
-- (BMUX-130) checks git.diff / git.diff_stat: untracked files, checkpoint
-- diffs, unborn HEAD, linked worktrees and code_review's setup.
--
-- The fixture builder is shared shape for later git-workspace suites; keep it
-- argv-only (git.run) and give every commit an explicit identity, since CI has
-- none configured. Exits 77 (ctest SKIP_RETURN_CODE) when git is not on PATH.

local passed, failed = 0, 0
local function ok(cond, name)
  if cond then passed = passed + 1 else failed = failed + 1; io.write("FAIL: ", name, "\n") end
end
local function eq(a, b, name)
  if a == b then passed = passed + 1
  else failed = failed + 1; io.write("FAIL: ", name, " (", tostring(a), " ~= ", tostring(b), ")\n") end
end

local SEP = package.config:sub(1, 1)
local function join(a, b) return a .. SEP .. b end

-- ---- skip when git is absent --------------------------------------------------
do
  local out, code = git.run(".", { "--version" })
  if not out or code ~= 0 then
    io.write("gitws: git not available (", tostring(code or out), "), skipping\n")
    os.exit(77)
  end
end

local function must(dir, args, what)
  local out, code = git.run(dir, args)
  if not out or code ~= 0 then
    error(string.format("fixture: %s failed (%s): %s", what or args[1], tostring(code), tostring(out)))
  end
  return out
end

local function write(path, text)
  local f = assert(io.open(path, "wb"))
  f:write(text)
  f:close()
end

-- ---- fixture ------------------------------------------------------------------
-- root/repo : main.txt committed, .gitignore committed (ignores *.log),
--             new.txt untracked, debug.log ignored
-- root/wt   : linked worktree of repo, wtnew.txt untracked
local TMP = sys.tmpdir()
math.randomseed(os.time() + (sys.pid and sys.pid() or 0))
local root = join(TMP, string.format("gitws-%d-%06d", sys.pid and sys.pid() or 0, math.random(0, 999999)))
local repo = join(root, "repo")
local wt = join(root, "wt")
local bare = join(root, "plain")
assert(sys.mkdir_p(repo))
assert(sys.mkdir_p(bare))

local function commit(dir, msg)
  must(dir, { "-c", "user.email=t@t", "-c", "user.name=t", "-c", "commit.gpgsign=false",
              "commit", "-q", "-m", msg }, "commit")
end

must(repo, { "init", "-q" }, "init")
write(join(repo, "main.txt"), "committed\n")
write(join(repo, ".gitignore"), "*.log\n")
must(repo, { "add", "main.txt", ".gitignore" }, "add")
commit(repo, "initial")
write(join(repo, "new.txt"), "untracked\n")
write(join(repo, "debug.log"), "ignored\n")
must(repo, { "worktree", "add", "-q", "../wt" }, "worktree add")
write(join(wt, "wtnew.txt"), "worktree untracked\n")

-- ---- helpers ------------------------------------------------------------------
local function count_temp()
  local n = 0
  for _, name in ipairs(sys.listdir(TMP) or {}) do
    if name:sub(1, 8) == "bog-idx-" or name:sub(1, 9) == "bog-snap-" then n = n + 1 end
  end
  return n
end

local function count_snap()
  local n = 0
  for _, name in ipairs(sys.listdir(TMP) or {}) do
    if name:sub(1, 9) == "bog-snap-" then n = n + 1 end
  end
  return n
end

local function tree_files(dir, tree)
  local out = must(dir, { "ls-tree", "-r", "--name-only", tree }, "ls-tree")
  local set = {}
  for line in out:gmatch("[^\n]+") do set[line] = true end
  return set
end

local function index_state(dir)
  return must(dir, { "diff", "--cached", "--name-only" }, "diff --cached"),
         must(dir, { "status", "--porcelain" }, "status")
end

local has_snapshot = type(git.snapshot) == "function"
ok(has_snapshot, "git.snapshot is exported")

-- ---- no temp index is left behind ----------------------------------------------
local before = count_temp()
local cached0, status0 = index_state(repo)
for i = 1, 3 do
  local sha, err = git.checkpoint(repo, "refs/boggart/gitws/" .. i)
  ok(sha and #sha == 40, "checkpoint " .. i .. " returns a commit sha (" .. tostring(err) .. ")")
end
if has_snapshot then
  for i = 1, 3 do
    local tree, err = git.snapshot(repo)
    ok(tree and #tree == 40, "snapshot " .. i .. " returns a tree sha (" .. tostring(err) .. ")")
  end
end
eq(count_temp(), before, "bog-idx-*/bog-snap-* count unchanged after 3 checkpoints and 3 snapshots")

-- ---- user index and status untouched -------------------------------------------
local cached1, status1 = index_state(repo)
eq(cached1, cached0, "git diff --cached --name-only unchanged by snapshot/checkpoint")
eq(status1, status0, "git status --porcelain unchanged by snapshot/checkpoint")
ok(status0:find("new.txt", 1, true) ~= nil, "fixture: new.txt shows as untracked")

-- ---- snapshot contents ------------------------------------------------------------
if has_snapshot then
  local tree = git.snapshot(repo)
  ok(type(tree) == "string" and tree:match("^%x+$") ~= nil and #tree == 40, "snapshot is 40-hex")
  local files = tree and tree_files(repo, tree) or {}
  ok(files["main.txt"], "snapshot lists the committed file")
  ok(files[".gitignore"], "snapshot lists .gitignore")
  ok(files["new.txt"], "snapshot lists the untracked file")
  ok(not files["debug.log"], "snapshot omits the ignored file")

  -- checkpoint commits the same tree
  local sha = git.checkpoint(repo, "refs/boggart/gitws/same")
  local ctree = sha and must(repo, { "rev-parse", sha .. "^{tree}" }, "rev-parse tree")
  eq(ctree, tree, "checkpoint commits the snapshot tree")

  -- a non-repo fails cleanly and leaves nothing behind
  -- The temp dir may sit inside some repo (ctest's lives in the build tree);
  -- CMake sets GIT_CEILING_DIRECTORIES to it so discovery stops there.
  ok(not git.is_repo(bare), "fixture: the plain dir is not inside any work tree")
  local snaps = count_snap()
  local t2, err = git.snapshot(bare)
  ok(t2 == nil and type(err) == "string" and #err > 0, "snapshot on a non-repo returns nil, err")
  eq(count_snap(), snaps, "snapshot on a non-repo leaves no bog-snap-* entry")

  -- inside a linked worktree: its own untracked file, its own index
  local wcached0, wstatus0 = index_state(wt)
  local wtree, werr = git.snapshot(wt)
  ok(wtree and #wtree == 40, "snapshot in a linked worktree succeeds (" .. tostring(werr) .. ")")
  local wfiles = wtree and tree_files(wt, wtree) or {}
  ok(wfiles["wtnew.txt"], "worktree snapshot includes the worktree's untracked file")
  ok(wfiles["main.txt"], "worktree snapshot includes the committed file")
  ok(not wfiles["new.txt"], "worktree snapshot does not see the main tree's untracked file")
  local wcached1, wstatus1 = index_state(wt)
  eq(wcached1, wcached0, "worktree index unchanged by snapshot")
  eq(wstatus1, wstatus0, "worktree status unchanged by snapshot")
  eq(count_temp(), before, "no temp entries left after the worktree and non-repo snapshots")
end

-- ---- teardown -----------------------------------------------------------------
git.worktree_remove(repo, wt)
sys.rmtree(root)

-- ==== git.diff / git.diff_stat (BMUX-130) ========================================
local uv = require("uv")
local function has(s, pat, name)
  ok(type(s) == "string" and s:find(pat, 1, true) ~= nil,
     name .. (type(s) == "string" and "" or (" [got " .. tostring(s) .. "]")))
end

local function exists(path) return sys.stat(path) ~= nil end

-- git in a dir, argv-safe; asserts success.
local function g(dir, args)
  local full = { "-c", "user.name=t", "-c", "user.email=t@example.com",
                 "-c", "commit.gpgsign=false", "-c", "core.hooksPath=/dev/null" }
  for _, a in ipairs(args) do full[#full + 1] = a end
  local out, code = git.run(dir, full)
  assert(code == 0, "git " .. table.concat(args, " ") .. " failed: " .. tostring(out))
  return out
end

local function snapcount()
  local n = 0
  for _, name in ipairs(sys.listdir(sys.tmpdir()) or {}) do
    if type(name) == "table" then name = name.name end
    if type(name) == "string" and name:find("^bog%-snap%-") then n = n + 1 end
  end
  return n
end
local snap0 = snapcount()

local droot = assert(uv.fs_mkdtemp((sys.tmpdir() or "/tmp") .. "/bog-gitws-XXXXXX"))
local function newrepo(name, commit)
  local d = droot .. "/" .. name
  assert(sys.mkdir_p(d))
  g(d, { "init", "-q", "-b", "main" })
  if commit then
    write(d .. "/base.txt", "base\n")
    g(d, { "add", "base.txt" })
    g(d, { "commit", "-q", "-m", "base" })
  end
  return d
end

local function count(s, needle)
  local n, i = 0, 1
  while true do
    local a, b = s:find(needle, i, true)
    if not a then return n end
    n, i = n + 1, b + 1
  end
end

-- 1. only change is an untracked file: the diff names it with a '+' line.
do
  local r = newrepo("untracked", true)
  write(r .. "/new.txt", "hello untracked\n")
  local before = g(r, { "status", "--porcelain" })
  local d = git.diff(r)
  has(d, "new.txt", "untracked: diff names new.txt")
  has(d, "+hello untracked", "untracked: diff has the '+' content line")
  has(d, "new file", "untracked: new.txt is a new file")
  local after = g(r, { "status", "--porcelain" })
  eq(after, before, "untracked: status unchanged by git.diff")
  has(after, "?? new.txt", "untracked: new.txt is still untracked after git.diff")
  eq(g(r, { "diff", "--cached", "--name-only" }), "", "untracked: user index untouched")
  -- the paths filter narrows the diff
  write(r .. "/other.txt", "other\n")
  local only = git.diff(r, "HEAD", { "other.txt" })
  has(only, "other.txt", "paths: filtered diff names other.txt")
  ok(only and not only:find("new.txt", 1, true), "paths: filtered diff leaves out new.txt")
end

-- 2. checkpoint diffs: untracked files captured in a checkpoint are not
--    reported as deleted; edits and new files are.
do
  local r = newrepo("ckpt", true)
  write(r .. "/a.txt", "one\n")
  local sha, err = git.checkpoint(r, "refs/boggart/checkpoints/t1")
  ok(sha ~= nil, "ckpt: checkpoint taken " .. tostring(err))
  write(r .. "/new2.txt", "two\n")
  write(r .. "/a.txt", "one\nmore\n")
  local d = git.diff(r, "refs/boggart/checkpoints/t1")
  ok(d and not d:find("deleted file", 1, true), "ckpt: no 'deleted file' in the checkpoint diff")
  has(d, "diff --git a/a.txt b/a.txt", "ckpt: a.txt diffed")
  has(d, "+more", "ckpt: a.txt edit shown")
  has(d, "b/new2.txt\nnew file", "ckpt: new2.txt is a new file")
  local st = git.diff_stat(r, "refs/boggart/checkpoints/t1")
  has(st, "M\ta.txt", "diff_stat: a.txt modified")
  has(st, "A\tnew2.txt", "diff_stat: new2.txt added")
  ok(st and not st:find("D\t", 1, true), "diff_stat: nothing deleted")
  local ns = git.diff_stat(r, "refs/boggart/checkpoints/t1", { numstat = true })
  ok(type(ns) == "table" and type(ns.files) == "table", "numstat: returns a table")
  if type(ns) == "table" and type(ns.files) == "table" then
    local by = {}
    for _, f in ipairs(ns.files) do by[f.path] = f end
    ok(by["a.txt"] and by["a.txt"].added == 1 and by["a.txt"].removed == 0, "numstat: a.txt +1 -0")
    ok(by["new2.txt"] and by["new2.txt"].added == 1 and by["new2.txt"].removed == 0, "numstat: new2.txt +1 -0")
    eq(ns.added, 2, "numstat: total added")
    eq(ns.removed, 0, "numstat: total removed")
  end

  -- deleting a tracked file after a checkpoint: exactly one deletion
  local sha2 = git.checkpoint(r, "refs/boggart/checkpoints/t2")
  ok(sha2 ~= nil, "ckpt: second checkpoint taken")
  os.remove(r .. "/base.txt")
  local d2 = git.diff(r, "refs/boggart/checkpoints/t2")
  eq(count(d2 or "", "deleted file"), 1, "ckpt: exactly one 'deleted file' entry")
  has(d2, "a/base.txt", "ckpt: the deletion is base.txt")
end

-- 2b. restore puts the tree back exactly and touches nothing else (BMUX-131).
do
  local r = newrepo("restore", true)
  local function read(p) local f = io.open(p, "rb"); if not f then return nil end local s = f:read("a"); f:close(); return s end
  write(r .. "/.gitignore", "*.log\n")
  write(r .. "/tracked.txt", "v1\n")
  g(r, { "add", ".gitignore", "tracked.txt" }); g(r, { "commit", "-q", "-m", "two" })
  write(r .. "/b.txt", "b at t1\n")             -- untracked, captured
  write(r .. "/keep.log", "ignored\n")
  local T1 = "refs/boggart/checkpoints/t1"
  assert(git.checkpoint(r, T1))
  local head, branch = g(r, { "rev-parse", "HEAD" }), g(r, { "symbolic-ref", "HEAD" })
  local status = g(r, { "status", "--porcelain" })

  write(r .. "/b.txt", "b later\n")
  write(r .. "/tracked.txt", "v2\n")
  os.remove(r .. "/base.txt")
  sys.mkdir_p(r .. "/newdir/deep")
  write(r .. "/newdir/deep/added.txt", "added\n")
  write(r .. "/added [1].txt", "added\n")
  local function refs() return g(r, { "for-each-ref", "--format=%(refname) %(objectname)" }) end

  -- a bad ref changes nothing, and leaves no safety checkpoint
  local before_refs = refs()
  for _, bad in ipairs({ "refs/boggart/checkpoints/nope", "--output=x", "" }) do
    local n, err = git.restore(r, bad)
    ok(n == nil and type(err) == "string" and #err > 0, "restore: bad ref '" .. bad .. "' -> nil, err")
  end
  eq(refs(), before_refs, "restore: a bad ref writes no ref")
  eq(read(r .. "/b.txt"), "b later\n", "restore: a bad ref changes no file")

  local res, rerr = git.restore(r, T1)
  ok(type(res) == "table", "restore returns a table (" .. tostring(rerr) .. ")")
  res = type(res) == "table" and res or {}
  eq(res.removed, 2, "restore: two files removed")
  eq(res.written, 3, "restore: three files written")
  ok(not exists(r .. "/newdir") and not exists(r .. "/added [1].txt"), "restore: files added since are gone, and the directory with them")
  eq(read(r .. "/b.txt"), "b at t1\n", "restore: the untracked file has its t1 content")
  eq(read(r .. "/tracked.txt"), "v1\n", "restore: the tracked file has its t1 content")
  eq(read(r .. "/base.txt"), "base\n", "restore: a file deleted since is back")
  eq(git.diff(r, T1), "", "restore: no difference from t1")
  eq(read(r .. "/keep.log"), "ignored\n", "restore: an ignored file is kept")
  eq(g(r, { "status", "--porcelain" }), status, "restore: the index is unchanged")
  has(status, "?? b.txt", "restore: b.txt is still untracked")
  eq(g(r, { "rev-parse", "HEAD" }), head, "restore: HEAD unchanged")
  eq(g(r, { "symbolic-ref", "HEAD" }), branch, "restore: branch unchanged")

  -- the safety checkpoint undoes the restore
  ok(tostring(res.safety):find("^refs/boggart/checkpoints/pre%-restore%-%d+") ~= nil, "restore names its safety ref (" .. tostring(res.safety) .. ")")
  local back = git.restore(r, tostring(res.safety))
  ok(type(back) == "table" and back.safety ~= res.safety, "restoring the safety ref takes one of its own")
  eq(read(r .. "/newdir/deep/added.txt"), "added\n", "restore to safety: the removed file is back")
  eq(read(r .. "/b.txt"), "b later\n", "restore to safety: edits are back")
  ok(not exists(r .. "/base.txt"), "restore to safety: the deletion is back")

  -- a captured file ignored since: written back, and its later content is in
  -- the safety checkpoint, not lost
  write(r .. "/.gitignore", "*.log\nb.txt\n")
  local res2 = git.restore(r, T1)
  ok(type(res2) == "table", "restore over a file ignored since")
  eq(read(r .. "/b.txt"), "b at t1\n", "a file ignored since is restored")
  eq(res2 and g(r, { "show", res2.safety .. ":b.txt" }), "b later", "and its content before is in the safety checkpoint")

  -- a directory of ignored files where the checkpoint has a file: refused
  -- with nothing changed, never deleted
  os.remove(r .. "/b.txt"); sys.mkdir_p(r .. "/b.txt")
  write(r .. "/b.txt/only.log", "precious\n")
  write(r .. "/tracked.txt", "v3\n")
  local r3, e3 = git.restore(r, T1)
  ok(r3 == nil and tostring(e3):find("only.log", 1, true) ~= nil, "an ignored file in the way is named (" .. tostring(e3) .. ")")
  eq(read(r .. "/b.txt/only.log"), "precious\n", "and kept")
  eq(read(r .. "/tracked.txt"), "v3\n", "and nothing else changed")
end

-- 2c. a restore across a case-only rename, where the disk ignores case: both
-- spellings are one file, which must be there afterwards, under the old name.
do
  local r = newrepo("restore-case", true)
  local function names(d)
    local t = {}
    for name in uv.fs_scandir_next, assert(uv.fs_scandir(d)) do if name ~= ".git" then t[#t + 1] = name end end
    table.sort(t); return table.concat(t, " ")
  end
  local function read(p) local f = io.open(p, "rb"); if not f then return nil end local s = f:read("a"); f:close(); return s end
  if not exists(r .. "/BASE.TXT") then
    io.write("gitws: the disk tells case apart, skipping the case-only renames\n")
  else
    sys.mkdir_p(r .. "/Docs")
    write(r .. "/Docs/a.md", "a\n"); write(r .. "/Docs/b.md", "b\n")
    g(r, { "add", "Docs" }); g(r, { "commit", "-q", "-m", "docs" })
    write(r .. "/readme.txt", "v1\n")                  -- untracked
    write(r .. "/same.txt", "same\n")
    sys.mkdir_p(r .. "/Notes"); write(r .. "/Notes/n.md", "n\n")
    local T = "refs/boggart/checkpoints/case"
    assert(git.checkpoint(r, T))
    assert(uv.fs_rename(r .. "/readme.txt", r .. "/README.txt"))
    write(r .. "/README.txt", "v2, longer\n")
    assert(uv.fs_rename(r .. "/same.txt", r .. "/Same.txt"))
    assert(uv.fs_rename(r .. "/Notes", r .. "/notes"))
    g(r, { "mv", "Docs", "docs-x" }); g(r, { "mv", "docs-x", "docs" })
    eq(names(r), "README.txt Same.txt base.txt docs notes", "case: renamed on disk")

    local res, err = git.restore(r, T)
    ok(type(res) == "table", "case: restored (" .. tostring(err) .. ")")
    res = res or {}
    eq(names(r), "Docs Notes base.txt readme.txt same.txt", "case: every file is there under its old spelling")
    eq(names(r .. "/Docs") .. " " .. names(r .. "/Notes"), "a.md b.md n.md", "case: and the renamed directories' files")
    eq(read(r .. "/readme.txt"), "v1\n", "case: with the content of the checkpoint")
    -- (Docs is left out: the index, not touched, still spells it docs)
    eq(git.diff(r, T, { "readme.txt", "README.txt", "same.txt", "Same.txt", "Notes", "notes" }), "",
      "case: no difference from the checkpoint")
    eq(string.format("%s %s", res.removed, res.written), "5 5", "case: the counts are the five renames")
    eq((g(r, { "ls-tree", "-r", "--name-only", tostring(res.safety) }):gsub("\n", " ")),
      "README.txt Same.txt base.txt docs/a.md docs/b.md notes/n.md", "case: the safety checkpoint has each file once")

    ok(git.restore(r, tostring(res.safety)) ~= nil, "case: and restores")
    eq((names(r):gsub("Docs ", "")), "README.txt Same.txt base.txt notes", "case: back to the new spellings")
    eq(read(r .. "/docs/a.md"), "a\n", "case: with the tracked files still there")
    eq(read(r .. "/README.txt"), "v2, longer\n", "case: with the later content")

    -- a directory of ignored files under the other spelling is still in the way
    os.remove(r .. "/Same.txt"); sys.mkdir_p(r .. "/SAME.txt")
    write(r .. "/SAME.txt/only.log", "precious\n"); write(r .. "/.gitignore", "*.log\n")
    local r2, e2 = git.restore(r, T)
    ok(r2 == nil and tostring(e2):find("only.log", 1, true) ~= nil, "case: an ignored file in the way is named (" .. tostring(e2) .. ")")
    eq(read(r .. "/SAME.txt/only.log"), "precious\n", "case: and kept")
  end
end

-- 2d. an ignored file, or link, standing where the checkpoint has a directory:
-- it has to go, so its content is in the safety checkpoint.
do
  local r = newrepo("restore-parent", true)
  local function read(p) local f = io.open(p, "rb"); if not f then return nil end local s = f:read("a"); f:close(); return s end
  sys.mkdir_p(r .. "/out/sub"); sys.mkdir_p(r .. "/lnk")
  write(r .. "/out/x", "x\n"); write(r .. "/out/sub/y", "y\n"); write(r .. "/lnk/z", "z\n")
  local T = "refs/boggart/checkpoints/parent"
  assert(git.checkpoint(r, T))
  os.remove(r .. "/out/x"); os.remove(r .. "/out/sub/y"); os.remove(r .. "/lnk/z")
  assert(uv.fs_rmdir(r .. "/out/sub")); assert(uv.fs_rmdir(r .. "/out")); assert(uv.fs_rmdir(r .. "/lnk"))
  write(r .. "/out", "precious\n")
  local linked = uv.fs_symlink("../plain-dir", r .. "/lnk")   -- needs a privilege on Windows
  write(r .. "/.gitignore", "out\nlnk\n")
  local res, err = git.restore(r, T)
  ok(type(res) == "table", "a file where a directory was: restored (" .. tostring(err) .. ")")
  local safety = tostring((res or {}).safety)
  eq(read(r .. "/out/x"), "x\n", "and the directory's file is back")
  eq(read(r .. "/out/sub/y"), "y\n", "and the one below it")
  eq(git.run(r, { "show", safety .. ":out" }), "precious", "the ignored file is in the safety checkpoint")
  if linked then
    eq(read(r .. "/lnk/z"), "z\n", "a link where a directory was: the file is back")
    eq(git.run(r, { "show", safety .. ":lnk" }), "../plain-dir", "the ignored link is in the safety checkpoint")
  end
  ok(git.restore(r, safety) ~= nil and read(r .. "/out") == "precious\n", "and restoring that puts the file back")
end

-- 2e. a worktree added inside the repository since is left alone, so it is not
-- counted as removed.
do
  local r = newrepo("restore-nested", true)
  local T = "refs/boggart/checkpoints/nested"
  assert(git.checkpoint(r, T))
  assert(git.worktree_add(r, r .. "/wt"))
  write(r .. "/wt/n.txt", "n\n"); write(r .. "/later.txt", "later\n")
  local res, err = git.restore(r, T)
  ok(type(res) == "table", "nested worktree: restored (" .. tostring(err) .. ")")
  res = res or {}
  ok(exists(r .. "/wt/n.txt") and not exists(r .. "/later.txt"), "the worktree is kept, the later file removed")
  eq(string.format("%s %s", res.removed, res.written), "1 0", "only the file is counted")
end

-- 3. clean tree -> '' and the model tool says '(no differences)'.
do
  local r = newrepo("clean", true)
  eq(git.diff(r), "", "clean: git.diff is empty")
  eq(git.diff_stat(r), "", "clean: diff_stat is empty")
  local here = sys.cwd()
  assert(uv.chdir(r))
  local tools = require("gittools").tools
  eq(tools.git_diff.run({}), "(no differences)", "clean: git_diff tool says (no differences)")
  -- an untracked file makes the model tool see it too
  write(r .. "/u.txt", "u\n")
  has(tools.git_diff.run({}), "u.txt", "git_diff tool sees an untracked file")
  assert(uv.chdir(here))
end

-- 4. a linked worktree with an untracked file; an unborn-HEAD repo.
do
  local r = newrepo("wtmain", true)
  local wt = droot .. "/wt"
  local okw, werr = git.worktree_add(r, wt, "HEAD")
  ok(okw, "worktree: added " .. tostring(werr))
  write(wt .. "/wt_new.txt", "in worktree\n")
  local d = git.diff(wt)
  has(d, "wt_new.txt", "worktree: diff names the untracked file")
  has(g(wt, { "status", "--porcelain" }), "?? wt_new.txt", "worktree: still untracked after diff")
  eq(git.diff(r), "", "worktree: the main checkout is unaffected")

  local u = newrepo("unborn", false)
  write(u .. "/first.txt", "first\n")
  local du, uerr = git.diff(u)
  ok(du ~= nil, "unborn: diff works without a HEAD " .. tostring(uerr))
  has(du, "first.txt", "unborn: diff names first.txt")
  has(du, "+first", "unborn: diff has the content line")
  has(git.diff_stat(u), "A\tfirst.txt", "unborn: diff_stat marks first.txt added")
end

-- 5. refs that look like options are refused, not passed to git.
do
  local r = newrepo("optref", true)
  local d, err = git.diff(r, "--output=" .. r .. "/leak")
  ok(d == nil and err ~= nil, "option-looking ref is refused")
  ok(not exists(r .. "/leak"), "option-looking ref wrote nothing")
end

-- 6. code_review's setup does not bail on a repo whose only change is untracked.
do
  local r = newrepo("review", true)
  write(r .. "/brand_new.lua", "return 1\n")
  local here = sys.cwd()
  assert(uv.chdir(r))
  local skill = require("skills").load("code_review")
  local res = skill.before({ args = {} })
  assert(uv.chdir(here))
  ok(type(res) == "table" and res.done == nil, "code_review: untracked-only change is reviewed, not skipped"
     .. (type(res) == "table" and res.done and (" [" .. res.done .. "]") or ""))
  ok(type(res) == "table" and res.set and type(res.set.diff) == "string"
     and res.set.diff:find("brand_new.lua", 1, true) ~= nil, "code_review: pinned diff names the new file")
end

-- no temp index left behind by the diffs above
eq(snapcount(), snap0, "no bog-snap-* temp dirs left behind")

sys.rmtree(droot)
-- ==== worktrees as task workspaces (BMUX-133) ===================================
-- A worktree an agent works in must be ON A BRANCH, or its commits belong to
-- nothing and commit/push/PR need git surgery. git.worktree_add takes an
-- optional branch and creates it with -b (never -B: an existing branch is an
-- error, not something to reset), and the model-facing `worktree` tool defaults
-- to a 'boggart/<name>' task branch unless asked to detach. Runs last: it wraps
-- the git global and stubs the project module.
do
  local function q(s) return "'" .. tostring(s):gsub("'", "'\\''") .. "'" end
  local function sh(cmd)
    local p = io.popen(cmd .. " 2>&1")
    local out = p:read("a"); p:close()
    return (out:gsub("%s+$", ""))
  end
  local function exists(path)
    local f = io.open(path, "r")
    if f then f:close(); return true end
    return sh("test -e " .. q(path) .. " && echo yes || echo no") == "yes"
  end

  if type(_G.git) ~= "table" or type(git.worktree_add) ~= "function" then
    io.write("gitws: git capability missing\n"); os.exit(1)
  end

  -- a throwaway repository with one commit on 'main'
  local base = os.tmpname()
  os.remove(base)
  local repo = base .. "_gitws_repo"
  local GIT = "git -c user.name=t -c user.email=t@example.invalid "
  sh("mkdir -p " .. q(repo))
  sh(GIT .. "-C " .. q(repo) .. " init -q -b main")
  sh("printf 'one\\n' > " .. q(repo .. "/a.txt"))
  sh(GIT .. "-C " .. q(repo) .. " add a.txt")
  sh(GIT .. "-C " .. q(repo) .. " commit -q -m init")
  local main_sha = sh("git -C " .. q(repo) .. " rev-parse refs/heads/main")
  ok(#main_sha == 40 or #main_sha == 64, "fixture repo has a commit on main")

  -- 1. the C capability: a branch argument creates that branch with -b
  local wt = base .. "_gitws_wt"
  local r1, e1 = git.worktree_add(repo, wt, "HEAD", "task/a")
  ok(r1, "worktree_add with a branch succeeds (" .. tostring(e1) .. ")")
  eq(sh("git -C " .. q(wt) .. " rev-parse --abbrev-ref HEAD"), "task/a",
     "the new worktree is on branch task/a")
  ok(sh("git -C " .. q(repo) .. " worktree list"):find("[task/a]", 1, true),
     "git worktree list shows [task/a]")

  -- 1b. without a branch the capability keeps its old detached behaviour
  local wtd = base .. "_gitws_wtd"
  ok(git.worktree_add(repo, wtd, "HEAD"), "worktree_add without a branch still works")
  eq(sh("git -C " .. q(wtd) .. " rev-parse --abbrev-ref HEAD"), "HEAD",
     "without a branch the worktree is detached")

  -- 1c. an existing branch is refused, never reset
  local exist_wt = base .. "_gitws_exist"
  local r1c, e1c = git.worktree_add(repo, exist_wt, "HEAD", "main")
  ok(r1c == nil and tostring(e1c):find("branch exists: main", 1, true),
     "an existing branch is refused with 'branch exists' (" .. tostring(e1c) .. ")")
  ok(not exists(exist_wt), "a refused branch creates no directory")

  -- 5. a commit in the worktree advances task/a and leaves main alone
  sh("printf 'two\\n' > " .. q(wt .. "/b.txt"))
  sh(GIT .. "-C " .. q(wt) .. " add b.txt")
  sh(GIT .. "-C " .. q(wt) .. " commit -q -m work")
  local task_sha = sh("git -C " .. q(repo) .. " rev-parse refs/heads/task/a")
  ok(task_sha ~= main_sha and task_sha == sh("git -C " .. q(wt) .. " rev-parse HEAD"),
     "a commit in the worktree advances refs/heads/task/a")
  eq(sh("git -C " .. q(repo) .. " rev-parse refs/heads/main"), main_sha,
     "the main checkout's branch sha is unchanged")
  eq(sh("git -C " .. q(repo) .. " rev-parse --abbrev-ref HEAD"), "main",
     "the main checkout stays on main")

  -- ---- the model-facing `worktree` tool ------------------------------------
  -- gittools works in "." (the project directory); point it at the fixture by
  -- wrapping the git global so "." means the fixture repository, and keep the
  -- project-root bookkeeping out of this test's way.
  local real_git = _G.git
  _G.git = setmetatable({}, { __index = function(_, k)
    local f = real_git[k]
    if type(f) ~= "function" then return f end
    return function(dir, ...) if dir == "." then dir = repo end; return f(dir, ...) end
  end })
  package.loaded.project = { is_global = function() return true end }
  package.loaded.gittools = nil
  local gittools = require("gittools")
  local tool = gittools.tools.worktree

  ok(tool.input_schema.properties.branch and tool.input_schema.properties.branch.type == "string",
     "the worktree schema has a 'branch' string")
  ok(tool.input_schema.properties.detach and tool.input_schema.properties.detach.type == "boolean",
     "the worktree schema has a 'detach' boolean")

  -- 2. no branch given -> boggart/<basename>
  local wt2 = base .. "_gitws_wt2"
  local name2 = wt2:match("([^/]+)$")
  local out2 = tool.run({ op = "add", path = wt2 })
  eq(sh("git -C " .. q(wt2) .. " rev-parse --abbrev-ref HEAD"), "boggart/" .. name2,
     "a default task branch boggart/<basename> is created")
  ok(out2:find("worktree added at " .. wt2 .. " on branch boggart/" .. name2, 1, true),
     "the reply names the branch (" .. out2 .. ")")

  -- explicit branch through the tool
  local wt4 = base .. "_gitws_wt4"
  local out4 = tool.run({ op = "add", path = wt4, branch = "task/b" })
  ok(out4:find("on branch task/b", 1, true), "an explicit branch is used (" .. out4 .. ")")

  -- 3. an existing branch -> validation error naming it; its sha is unchanged
  local before = sh("git -C " .. q(repo) .. " rev-parse refs/heads/task/a")
  local wt5 = base .. "_gitws_wt5"
  local out3 = tool.run({ op = "add", path = wt5, branch = "task/a", ref = "main" })
  ok(out3:find("Tool error: [validation_error]", 1, true) and out3:find("task/a", 1, true),
     "an existing branch is a validation error naming it (" .. out3 .. ")")
  eq(sh("git -C " .. q(repo) .. " rev-parse refs/heads/task/a"), before,
     "the existing branch's sha is unchanged")
  ok(not exists(wt5), "a refused existing branch creates no directory")

  -- 4. detach=true -> detached HEAD
  local wt3 = base .. "_gitws_wt3"
  local out5 = tool.run({ op = "add", path = wt3, detach = true })
  ok(out5:find("worktree added at " .. wt3, 1, true), "detach add succeeds (" .. out5 .. ")")
  ok(sh("git -C " .. q(repo) .. " worktree list"):find(wt3:match("([^/]+)$") .. "%s+%x+ %(detached HEAD%)"),
     "detach=true gives (detached HEAD)")

  -- 6. a malformed branch name -> validation error and no directory
  local wt6 = base .. "_gitws_wt6"
  local out6 = tool.run({ op = "add", path = wt6, branch = "bad..name" })
  ok(out6:find("Tool error: [validation_error]", 1, true) and out6:find("bad..name", 1, true),
     "a malformed branch name is a validation error (" .. out6 .. ")")
  ok(not exists(wt6), "a malformed branch name creates no directory")
  local out7 = tool.run({ op = "add", path = wt6, branch = "-x" })
  ok(out7:find("Tool error: [validation_error]", 1, true), "a branch starting with '-' is refused")
  ok(not exists(wt6), "a dash branch creates no directory")
  local out8 = tool.run({ op = "add", path = wt6, branch = "x", detach = true })
  ok(out8:find("Tool error: [validation_error]", 1, true), "branch and detach together are refused")

  -- a checkpoint is restored and diffed by the label it was given (BMUX-353)
  write(join(repo, "label.txt"), "then\n")
  ok(gittools.tools.checkpoint.run({ label = "my label" }):find("refs/boggart/checkpoints/my_label", 1, true), "a labelled checkpoint")
  write(join(repo, "label.txt"), "now\n")
  has(gittools.tools.git_diff.run({ ref = "my label" }), "-then", "git_diff takes a label")
  has(gittools.tools.restore.run({ sha = "my label" }), "restored working tree to refs/boggart/checkpoints/my_label",
    "restore takes a label")
  do
    local f = assert(io.open(join(repo, "label.txt"), "rb"))
    eq(f:read("a"), "then\n", "and the file is back"); f:close()
  end
  has(gittools.tools.restore.run({ sha = "no such" }), "Tool error", "an unknown label is an error")

  -- remove still works, and branches survive the worktree
  for _, p in ipairs({ wt2, wt3, wt4 }) do
    ok(tool.run({ op = "remove", path = p }):find("worktree removed", 1, true), "remove " .. p)
  end
  ok(sh("git -C " .. q(repo) .. " show-ref --verify refs/heads/boggart/" .. name2):find(" refs/heads/"),
     "a task branch outlives its worktree")

  -- the git_worktree skill names every worktree its run left behind, on a
  -- branch or detached, and none that was there before (BMUX-134). wt and wtd
  -- from above are still checked out, so they are the pre-existing ones.
  do
    local skills = require("skills")
    local function during(fn)
      return skills.unit({ "git_worktree" }, function() fn(); return "the answer" end):invoke({})
    end
    eq(during(function() end), "the answer", "no new worktree: the result is unchanged")
    local d, b = base .. "_gitws_leak_d", base .. "_gitws_leak_b"
    local r = during(function() assert(git.worktree_add(repo, d, "HEAD")) end)
    ok(r:find("^the answer\n\n%(worktree note: 1 extra worktree%(s%)") and r:find("_gitws_leak_d (detached)", 1, true),
      "one detached worktree left behind is named (" .. r .. ")")
    ok(not r:find("_gitws_wt", 1, true), "a worktree that was there before is not")
    r = during(function() assert(git.worktree_add(repo, b, "HEAD", "task/leak")) end)
    ok(r:find("(worktree note: 1 extra worktree(s)", 1, true) and r:find("_gitws_leak_b on task/leak", 1, true),
      "one branch worktree left behind is named with its branch (" .. r .. ")")
    ok(not r:find("_gitws_leak_d", 1, true), "and the earlier leak is not repeated")
    git.worktree_remove(repo, d); git.worktree_remove(repo, b)
  end

  _G.git = real_git
  for _, p in ipairs({ wt, wtd }) do git.worktree_remove(repo, p) end
  -- the fixture is left under TMPDIR (rm is not ours to run here); it is small.
end

-- ==== inherited repo-redirecting env (BMUX-130 #6179) ==========================
-- boggart started from a git hook (or a shell with GIT_INDEX_FILE exported)
-- inherits GIT_INDEX_FILE / GIT_DIR / GIT_WORK_TREE / ... . lgit must not pass
-- those to its git children: they would read and write some other repo's
-- index. Only an override lgit sets itself (the throwaway snapshot index)
-- reaches the child.
do
  local eroot = assert(uv.fs_mkdtemp((sys.tmpdir() or "/tmp") .. "/bog-gitenv-XXXXXX"))
  local R = join(eroot, "r")
  local other = join(eroot, "other")
  assert(sys.mkdir_p(R)); assert(sys.mkdir_p(other))
  g(R, { "init", "-q" })
  write(join(R, "base.txt"), "base\n")
  g(R, { "add", "base.txt" }); g(R, { "commit", "-q", "-m", "base" })
  write(join(R, "a.txt"), "a\n")
  g(R, { "add", "a.txt" })
  g(other, { "init", "-q" })

  local bogus_index = join(eroot, "bogus-index")
  local vars = {
    GIT_INDEX_FILE = bogus_index,
    GIT_DIR = join(other, ".git"),
    GIT_WORK_TREE = other,
    GIT_OBJECT_DIRECTORY = join(eroot, "no-objects"),
    GIT_ALTERNATE_OBJECT_DIRECTORIES = join(eroot, "no-alt"),
    GIT_COMMON_DIR = join(eroot, "no-common"),
    GIT_NAMESPACE = "bogus-ns",
  }
  local function set_all(t)
    for k, v in pairs(t) do assert(uv.os_setenv(k, v), "setenv " .. k) end
  end
  local function unset_all(t)
    for k in pairs(t) do uv.os_unsetenv(k) end
  end

  -- one variable at a time, then all together
  local function check(label)
    local out, code = git.run(R, { "status", "--porcelain" })
    eq(code, 0, label .. ": status exits 0 (" .. tostring(out) .. ")")
    has(out, "A  a.txt", label .. ": status reads the repo's own index")
    ok(not (out or ""):find("?? a.txt", 1, true), label .. ": a.txt is not reported untracked")
    ok(not exists(bogus_index), label .. ": the inherited GIT_INDEX_FILE is not created")
    eq(git.is_repo(R), true, label .. ": is_repo still true")
  end
  for k, v in pairs(vars) do
    set_all({ [k] = v })
    check(k)
    unset_all({ [k] = v })
  end
  set_all(vars)
  check("all vars")

  -- snapshot sets its own GIT_INDEX_FILE: that override still wins, and the
  -- user's real index is untouched.
  if has_snapshot then
    local tree, err = git.snapshot(R)
    ok(tree and #tree == 40, "snapshot under a hostile env succeeds (" .. tostring(err) .. ")")
    local files = tree and tree_files(R, tree) or {}
    ok(files["a.txt"] and files["base.txt"], "snapshot under a hostile env captures the repo's files")
    ok(not exists(bogus_index), "snapshot does not write the inherited GIT_INDEX_FILE")
    local out = git.run(R, { "status", "--porcelain" })
    has(out, "A  a.txt", "index unchanged after snapshot under a hostile env")
  end
  unset_all(vars)
  -- the parent's own environment is left as it was set (scrub is child-only)
  set_all({ GIT_NAMESPACE = "kept" })
  eq(uv.os_getenv("GIT_NAMESPACE"), "kept", "scrubbing does not alter the parent env")
  unset_all({ GIT_NAMESPACE = true })
end

-- ---- every synchronous git call has a deadline (BMUX-237 item 3) ------------
-- git.run blocks its caller (often the serve loop); a git that hangs -- here an
-- alias whose shell child sleeps and keeps the capture pipes open -- is killed
-- at BOGGART_GIT_TIMEOUT_S and the call returns 124 with the reason.
if SEP == "/" then
  local uv = require("uv")
  uv.os_setenv("BOGGART_GIT_TIMEOUT_S", "0.5")
  local t0 = uv.hrtime()
  local out, code = git.run(".", { "-c", "alias.boghang=!sleep 6", "boghang" })
  local secs = (uv.hrtime() - t0) / 1e9
  ok(secs < 4, string.format("a hung git returns at its deadline (%.2f s)", secs))
  eq(code, 124, "... with exit code 124")
  ok(type(out) == "string" and out:find("deadline", 1, true) ~= nil, "... and says why (" .. tostring(out) .. ")")
  local v, vc = git.run(".", { "--version" })
  eq(vc, 0, "a git that finishes in time is unaffected by the deadline (" .. tostring(v) .. ")")
  uv.os_setenv("BOGGART_GIT_TIMEOUT_S", "0")
  local v2, vc2 = git.run(".", { "--version" })
  eq(vc2, 0, "BOGGART_GIT_TIMEOUT_S=0 turns the deadline off (" .. tostring(v2) .. ")")
  uv.os_unsetenv("BOGGART_GIT_TIMEOUT_S")

  -- what git started (a hook's or an alias's own children) dies with it
  -- (BMUX-302): git leads a process group and the group is killed
  local dd = assert(uv.fs_mkdtemp((sys.tmpdir() or "/tmp") .. "/bog-gitdl-XXXXXX"))
  local function slurp(p)
    local f = io.open(p, "rb"); if not f then return nil end
    local s = f:read("a"); f:close(); return s
  end
  local function gone(pid)
    local t = uv.hrtime()
    while uv.kill(pid, 0) == 0 do
      if (uv.hrtime() - t) / 1e9 > 10 then uv.kill(pid, "sigkill"); return false end
      uv.sleep(20)
    end
    return true
  end
  uv.os_setenv("BOGGART_GIT_TIMEOUT_S", "3")
  local _, kc = git.run(".", { "-c", "alias.boghang=!sleep 61 & echo $! > '" .. dd .. "/pid'; wait", "boghang" })
  eq(kc, 124, "an alias waiting on its own child is killed at the deadline")
  local kid = tonumber((slurp(dd .. "/pid") or ""):match("%d+"))
  ok(kid ~= nil, "... which had started")
  if kid then ok(gone(kid), "... and the child it left is killed too") end
  uv.os_unsetenv("BOGGART_GIT_TIMEOUT_S")

  -- a worktree add killed at its deadline leaves neither the worktree nor the
  -- new branch: nothing has a row for them, so no gc would find them
  local R = dd .. "/r"
  assert(sys.mkdir_p(R))
  g(R, { "init", "-q", "-b", "main" })
  write(R .. "/base.txt", "base\n")
  g(R, { "add", "base.txt" }); g(R, { "commit", "-q", "-m", "base" })
  write(R .. "/.git/hooks/post-checkout", "#!/bin/sh\necho x >> '" .. dd .. "/ran'\nsleep 61\n")
  assert(uv.fs_chmod(R .. "/.git/hooks/post-checkout", 493))
  local ship = require("ship")
  local sched = require("sched")
  local function killed_add(label, fn)
    local before = #(slurp(dd .. "/ran") or "")
    local path, branch = dd .. "/wt-" .. label, "boggart/" .. label
    local added, why
    -- the deadline has to fall in the hook's sleep: on a busy machine git may
    -- not have got that far in three seconds, so it is given longer
    for _, limit in ipairs({ "3", "12", "40" }) do
      uv.os_setenv("BOGGART_GIT_TIMEOUT_S", limit)
      added, why = fn(path, branch)
      uv.os_unsetenv("BOGGART_GIT_TIMEOUT_S")
      if added or #(slurp(dd .. "/ran") or "") > before then break end
    end
    ok(not added, label .. ": the add fails (" .. tostring(why) .. ")")
    ok(#(slurp(dd .. "/ran") or "") > before, label .. ": git had made the worktree by then")
    ok(sys.stat(path) == nil, label .. ": its directory is gone")
    ok(not g(R, { "worktree", "list", "--porcelain" }):find("wt-" .. label, 1, true), label .. ": it is not registered")
    eq(g(R, { "branch", "--list", branch }), "", label .. ": the new branch is gone")
  end
  killed_add("direct", function(p, b) return ship.worktree_open(R, p, "HEAD", b) end)
  killed_add("actor", function(p, b)
    local saved, res = ship.TIMEOUT_S, nil
    ship.TIMEOUT_S = tonumber(uv.os_getenv("BOGGART_GIT_TIMEOUT_S"))
    sched.add("gitws-add", coroutine.create(function()
      res = table.pack(ship.offloop(ship.worktree_open, R, p, "HEAD", b))
    end))
    sched.run({ should_stop = function() return not sched.alive("gitws-add") end })
    ship.TIMEOUT_S = saved
    if not res then return nil, "never came back" end
    return res[1], res[2]
  end)
  -- a sparse add checks nothing out, so no post-checkout: the hook that runs
  -- once the branch is made stops it there, before the worktree is whole
  write(R .. "/.git/hooks/reference-transaction", "#!/bin/sh\n[ \"$1\" = committed ] || exit 0\n"
    .. "grep -q ' 0\\{40\\} refs/heads/boggart/sparse' && exit 0\necho x >> '" .. dd .. "/ran'\nsleep 61\n")
  assert(uv.fs_chmod(R .. "/.git/hooks/reference-transaction", 493))
  killed_add("sparse", function(p, b) return ship.worktree_open(R, p, "HEAD", b, { sparse = { "sub" } }) end)
  -- a worktree that was at the path before the call is not ours to remove
  uv.os_unsetenv("BOGGART_GIT_TIMEOUT_S")
  write(R .. "/.git/hooks/post-checkout", "#!/bin/sh\nexit 0\n")
  write(R .. "/.git/hooks/reference-transaction", "#!/bin/sh\nexit 0\n")
  g(R, { "worktree", "add", "-q", "-b", "mine", dd .. "/mine", "HEAD" })
  write(dd .. "/mine/work.txt", "work\n")
  local again = git.worktree_add(R, dd .. "/mine", "HEAD", "boggart/other")
  ok(not again and sys.stat(dd .. "/mine/work.txt") ~= nil, "an add at an existing worktree fails and leaves it alone")
end

io.write(string.format("gitws: %d passed, %d failed\n", passed, failed))
if failed > 0 then os.exit(1) end
