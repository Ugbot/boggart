-- thread_worktree.lua -- a managed thread is a worktree on a real branch
-- (BMUX-138).
--
-- threadstore.create_worktree{repo=...} leaves exactly these behind, or nothing
-- at all: a worktree outside the user's repo on a new branch
-- boggart/<slug>-<shortid> at the resolved base, a thread row with managed=1,
-- a turn-0 checkpoint ref and a project root. The model's `worktree op=add`
-- goes through the same path.
--
-- Root identity: roots and thread cwds are stored canonical (symlinks
-- resolved), so a worktree made through one spelling of its path is found,
-- owned and torn down through any other spelling -- here a symlinked alias of
-- the temp directory, which is also what /tmp -> /private/tmp is on macOS.
--
-- Runs against a real throwaway repo; skips (77) when git is not on PATH.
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

if select(2, sh("git --version")) ~= 0 then
  io.write("thread_worktree: git not on PATH, skipping\n")
  os.exit(77)
end

-- ---- fixture: a store in a temp home and a one-commit repo -----------------
local original = assert(uv.cwd())
local tmp = os.tmpname()
os.remove(tmp)
-- `real` is the canonical temp directory; `alias` is a symlink to it, so every
-- path under alias is another spelling of a path under real.
assert(sys.mkdir_p(tmp .. "_d"))
local real = assert(uv.fs_realpath(tmp .. "_d"))
local alias = tmp .. "_alias"
assert(uv.fs_symlink(real, alias))
ok(alias ~= real and uv.fs_realpath(alias) == real, "the alias is a second spelling of the temp dir")

bog.userdir = real .. "/home"
assert(sys.mkdir_p(bog.userdir))
if bog.db then bog.db:close() end
bog.db = nil
bog.store.open()

local repo = real .. "/repo"
assert(sys.mkdir_p(repo))
local G = "git -C " .. q(repo) .. " "
local function wt_lines()
  local out = sh(G .. "worktree list")
  local n = 0
  for _ in out:gmatch("[^\n]+") do n = n + 1 end
  return n
end
assert(select(2, sh(G .. "init -q")) == 0)
sh(G .. "config user.name t"); sh(G .. "config user.email t@example.invalid")
sh(G .. "config commit.gpgsign false")
do local f = assert(io.open(repo .. "/a.txt", "w")); f:write("one\n"); f:close() end
assert(select(2, sh(G .. "add a.txt")) == 0)
assert(select(2, sh(G .. "commit -q -m init")) == 0)
local base_sha = sh(G .. "rev-parse HEAD")

local ts = require("threadstore")
local proj = require("project")

local function has_root(dir)
  for _, r in ipairs(proj.roots()) do if r == dir then return true end end
  return false
end

local result_ok, err = xpcall(function()
  -- a non-global project, so worktrees become roots
  assert(proj.create("wtproj", { repo }))
  assert(proj.switch("wtproj"))

  -- ---- create: worktree, branch, row, turn-0, root -------------------------
  -- reached through the alias: everything stored is still canonical
  local t, warn = ts.create_worktree{ repo = alias .. "/repo", title = "fix x" }
  ok(t ~= nil, "create_worktree returns a thread (" .. tostring(warn) .. ")")
  if not t then error("no thread") end
  ok(t.id:match("^t_[a-z2-7]+$") ~= nil, "thread id is t_<base32>: " .. tostring(t.id))
  eq(warn, nil, "a clean source checkout gives no warning")
  eq(sys.stat(t.cwd), "dir", "the thread's cwd exists")
  local short = t.id:sub(-6)
  eq(sh("git -C " .. q(t.cwd) .. " symbolic-ref HEAD"), "refs/heads/boggart/fix-x-" .. short,
     "the worktree is on refs/heads/boggart/fix-x-<shortid>, not detached")
  eq(sh("git -C " .. q(t.cwd) .. " rev-parse HEAD"), base_sha, "HEAD is the base")
  eq(t.base_sha, base_sha, "the row records base_sha")
  eq(t.branch, "boggart/fix-x-" .. short, "the row records the branch")
  eq(t.managed, true, "the row is managed")
  eq(t.state, "draft", "a new thread is a draft")
  eq(t.repo, repo, "the row records the canonical source repo, not the alias")
  ok(t.cwd:sub(1, #repo + 1) ~= repo .. "/", "the worktree is outside the user's repo")
  ok(t.cwd:sub(1, #bog.userdir + 11) == bog.userdir .. "/worktrees/",
     "the worktree lives under $BOGGART_HOME/worktrees: " .. t.cwd)
  ok(t.cwd:sub(-#t.id) == t.id, "the worktree directory is named by the thread id")
  local refs = sh(G .. "for-each-ref --format='%(refname)' refs/boggart/" .. t.id .. "/")
  eq(refs, "refs/boggart/" .. t.id .. "/turn-0", "turn-0 checkpoint ref exists right after create")
  ok(has_root(t.cwd), "the worktree is a root of the current project")

  -- ---- a dirty source checkout warns (its changes are not carried) ---------
  do local f = assert(io.open(repo .. "/a.txt", "a")); f:write("dirty\n"); f:close() end
  local d, dwarn = ts.create_worktree{ repo = repo, title = "dirty one" }
  ok(d ~= nil, "a dirty source still creates")
  ok(type(dwarn) == "string" and dwarn:find("uncommitted") ~= nil, "a dirty source warns: " .. tostring(dwarn))
  eq(d and sh("git -C " .. q(d.cwd) .. " status --porcelain"), "", "dirty changes are not carried over")
  sh(G .. "checkout -q -- a.txt")

  -- ---- an existing branch fails cleanly ------------------------------------
  local a = ts.create_worktree{ repo = repo, title = "first", branch = "feat/one" }
  ok(a ~= nil, "explicit branch create works")
  eq(a and sh("git -C " .. q(a.cwd) .. " symbolic-ref HEAD"), "refs/heads/feat/one", "explicit branch is used")
  local n0 = wt_lines()
  local rows0 = #ts.list()
  local b, berr = ts.create_worktree{ repo = repo, title = "second", branch = "feat/one" }
  eq(b, nil, "the same explicit branch again fails")
  ok(tostring(berr):find("branch exists") ~= nil, "... with 'branch exists': " .. tostring(berr))
  eq(wt_lines(), n0, "... and adds no worktree")
  eq(#ts.list(), rows0, "... and no row")

  -- ---- a base that does not resolve fails before anything is made ---------
  local c, cerr = ts.create_worktree{ repo = repo, title = "nope", base = "nope" }
  eq(c, nil, "base='nope' fails")
  ok(tostring(cerr):find("base does not resolve") ~= nil, "... with 'base does not resolve': " .. tostring(cerr))
  eq(wt_lines(), n0, "... and adds no worktree")

  -- ---- a failure after the worktree exists rolls everything back ----------
  local real_cp = git.checkpoint
  git.checkpoint = function() return nil, "injected checkpoint failure" end -- luacheck: ignore
  local rbpath = real .. "/rb_wt"
  local f, ferr = ts.create_worktree{ repo = repo, title = "rolled back", branch = "rb/one", path = rbpath }
  git.checkpoint = real_cp -- luacheck: ignore
  eq(f, nil, "a failing checkpoint fails create")
  ok(tostring(ferr):find("injected") ~= nil, "... and says why: " .. tostring(ferr))
  eq(wt_lines(), n0, "... and removes the worktree it made")
  ok(select(2, sh(G .. "rev-parse --verify --quiet refs/heads/rb/one")) ~= 0, "... and deletes the branch")
  eq(#ts.list(), rows0, "... and leaves no thread row")
  ok(not has_root(rbpath), "... and no project root")

  -- ---- the model's worktree tool records a managed thread -----------------
  -- made through the alias spelling, removed through the canonical one
  assert(uv.chdir(repo))
  local tool = require("gittools").tools.worktree
  local P_alias, P_real = alias .. "/wtb1", real .. "/wtb1"
  local out = tool.run{ op = "add", path = P_alias, branch = "b1" }
  ok(type(out) == "string" and out:find("worktree added", 1, true) ~= nil, "worktree tool adds: " .. tostring(out))
  ok(out:find("now a root of project 'wtproj'", 1, true) ~= nil, "the reply says it is a root: " .. out)
  local entry
  local porcelain = sh(G .. "worktree list --porcelain")
  for block in (porcelain .. "\n\n"):gmatch("(.-)\n\n") do
    if block:match("^worktree ([^\n]+)") == P_real then entry = block end
  end
  ok(entry ~= nil, "the tool's worktree is listed")
  ok(entry and entry:find("branch refs/heads/b1", 1, true) ~= nil and not entry:find("detached"),
     "the tool's worktree is on branch b1, not detached")
  local row = ts.by_cwd(P_real)[1]
  ok(row ~= nil and row.managed == true, "the tool's worktree has a managed threads row at the canonical path")
  eq(row and row.branch, "b1", "the tool's thread records its branch")
  eq(row and row.title, "wtb1", "the tool's thread is titled by the basename")
  ok(has_root(P_real), "the root is stored canonical")
  ok(not has_root(P_alias), "... not under the alias spelling")
  ok(proj.owns(P_alias .. "/a.txt"), "the project owns the worktree through the alias")
  ok(proj.owns(P_real .. "/a.txt"), "... and through the canonical path")

  local rout = tool.run{ op = "remove", path = P_real }
  ok(rout:find("worktree removed", 1, true) ~= nil, "remove through the other spelling: " .. rout)
  ok(not has_root(P_real), "the root is gone after removal through the other spelling")
  ok(not proj.owns(P_alias .. "/a.txt"), "... and the project no longer owns it")
  eq(ts.get(row.id).state, "removed", "the thread row is marked removed")

  -- and the reverse: made canonical, removed through the alias
  local out2 = tool.run{ op = "add", path = real .. "/wtb2", branch = "b2" }
  ok(out2:find("worktree added", 1, true) ~= nil, "second tool add: " .. out2)
  ok(has_root(real .. "/wtb2"), "second worktree is a root")
  local row2 = ts.by_cwd(real .. "/wtb2")[1]
  tool.run{ op = "remove", path = alias .. "/wtb2" }
  ok(not has_root(real .. "/wtb2"), "removing through the alias drops the canonical root")
  eq(row2 and ts.get(row2.id).state, "removed", "... and marks its thread removed")

  -- a detached worktree is no thread but still a root, with the same identity
  local out3 = tool.run{ op = "add", path = alias .. "/wtd", detach = true }
  ok(out3:find("detached", 1, true) ~= nil, "detached add: " .. out3)
  ok(has_root(real .. "/wtd"), "a detached worktree's root is canonical")
  eq(#ts.by_cwd(real .. "/wtd"), 0, "a detached worktree makes no thread row")
  tool.run{ op = "remove", path = real .. "/wtd" }
  ok(not has_root(real .. "/wtd"), "and leaves the roots on removal")

  -- a root written by the old code under a non-canonical spelling still goes
  local p = proj.get("wtproj")
  p.roots[#p.roots + 1] = alias .. "/legacy"
  bog.store.project_put("wtproj", { roots = p.roots })
  proj.remove_root(nil, real .. "/legacy")
  local legacy = false
  for _, r in ipairs(proj.roots()) do if r:find("/legacy$") then legacy = true end end
  ok(not legacy, "a legacy non-canonical root is removed by its canonical spelling")

  -- tidy the fixtures' worktrees (directories stay under the temp dir)
  for _, w in ipairs({ t, d, a }) do if w then git.worktree_remove(repo, w.cwd) end end
end, debug.traceback)
uv.chdir(original)
if not result_ok then failed = failed + 1; io.write("FAIL: error: ", tostring(err), "\n") end

io.write(string.format("thread_worktree: %d passed, %d failed\n", passed, failed))
os.exit(failed == 0 and 0 or 1)
