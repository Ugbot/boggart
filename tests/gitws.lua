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
io.write(string.format("gitws: %d passed, %d failed\n", passed, failed))
if failed > 0 then os.exit(1) end
