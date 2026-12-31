-- scopes.lua -- tool scopes (§9) and provenance/usage accounting (§17, §24).
--
-- The paper's argument for scopes is that global persistence is the one to be
-- careful with, and that project scope is what makes "a later session starts
-- with better operational knowledge than the first" actually true. boggart had
-- exactly one scope before this, and it was the global one.
--
-- The argument for the counters is sharper: a tool costing 2,000 tokens to
-- build that saves 50 once is noise, while one that removes four round trips on
-- each of twenty later calls is infrastructure -- and nothing can tell those
-- apart without measuring.
local passed, failed = 0, 0
local function ok(cond, name)
  if cond then passed = passed + 1 else failed = failed + 1; io.write("FAIL: ", name, "\n") end
end
local function eq(a, b, name)
  if a == b then passed = passed + 1
  else failed = failed + 1; io.write("FAIL: ", name, " (", tostring(a), " ~= ", tostring(b), ")\n") end
end

bog.userdir = os.tmpname() .. "_boggart_scopes"
sys.mkdir_p(bog.userdir)
if bog.db then bog.db:close() end
bog.db = nil
bog.store.open()
bog.session.id = 4242

-- The project scope records the repository's git revision, so run inside a
-- scratch repository of our own instead of whatever the test's cwd is: a
-- build directory outside any work tree (an exported source tree) has none.
local proj = bog.userdir .. "/proj"
sys.mkdir_p(proj)
local function qq(s) return "'" .. tostring(s):gsub("'", "'\\''") .. "'" end
assert(os.execute("cd " .. qq(proj) .. " && git init -q . && git -c user.name=t -c user.email=t@t.invalid "
  .. "commit -q --allow-empty -m init >/dev/null 2>&1"), "scratch repository")
assert(require("uv").chdir(proj))
bog.tools.forget_project()   -- boot resolved the root from the old cwd

local T = bog.tools

-- ---- project identity ----
local root = T.project_root()
ok(type(root) == "string" and #root > 0, "project_root returns a path")
eq(sys.stat(root), "dir", "project root is a real directory")
eq(T.project_root(), root, "project_root is stable across calls")
-- The bucket must live under the user's own directory, never inside the repo:
-- a tool committed to a checkout would be executable code injected into anyone
-- who runs an agent there (paper §16.7).
ok(T.tools_dir("project"):find(bog.userdir, 1, true) == 1,
   "project tools are stored under the user dir, not in the repository")
ok(T.tools_dir("project") ~= T.tools_dir("global"), "project and global buckets differ")
ok(T.tools_dir("project"):find("boggart", 1, true) ~= nil,
   "the bucket name is recognisable (basename + digest)")

-- ---- the three scopes ----
eq(T.run("define_tool", { name = "s_tool", description = "session", scope = "session",
                          lua = "return 'S'" }):find("session") ~= nil, true,
   "session scope is reported back")
-- A session tool dies with the process (it ran above in smart mode without an
-- ask). A project or global one is code every later session runs, so smart
-- asks first (BSWARM-24); nobody here can answer, so it is refused and nothing
-- is written or registered. The rest of this file is about scopes, so auto.
local perm = require("perm")
perm.state().mode = "smart"
for _, scope in ipairs({ "project", "global" }) do
  local r = T.run("define_tool", { name = "refused_" .. scope, description = "x", scope = scope,
                                   lua = "return 1" })
  ok(tostring(r):find("permission_error", 1, true) ~= nil, "smart: a " .. scope .. " define_tool asks")
  eq(T.registry["refused_" .. scope], nil, "smart: the refused " .. scope .. " tool is not registered")
end
perm.state().mode = "auto"
T.run("define_tool", { name = "p_tool", description = "project", lua = "return 'P'" })
T.run("define_tool", { name = "g_tool", description = "global", scope = "global",
                       lua = "return 'G'" })

eq(T.run("s_tool", {}), "S", "session tool runs")
eq(T.run("p_tool", {}), "P", "project tool runs")
eq(T.run("g_tool", {}), "G", "global tool runs")

eq(T.registry["p_tool"].scope, "project", "default scope is project")
eq(T.registry["p_tool"].project, root, "project tool records its project")
eq(T.registry["g_tool"].project, "", "global tool has no project")

-- ---- persistence follows the scope ----
eq(sys.stat(T.tools_dir("project") .. "/s_tool.lua"), nil, "session tool is NOT written to disk")
eq(sys.stat(T.tools_dir("project") .. "/p_tool.lua"), "file", "project tool is written to the project bucket")
eq(sys.stat(T.tools_dir("global") .. "/g_tool.lua"), "file", "global tool is written to the global bucket")
eq(sys.stat(T.tools_dir("global") .. "/p_tool.lua"), nil, "a project tool does not leak into global")

-- ---- a bad scope is a validation error, not a silent default ----
local bad = T.run("define_tool", { name = "x", description = "d", scope = "everywhere",
                                   lua = "return 1" })
ok(bad:find("[validation_error]", 1, true) ~= nil, "an unknown scope is rejected")
ok(bad:find("everywhere", 1, true) ~= nil, "the rejection names the offending scope")

-- ---- reload: project and global come back, session does not ----
package.loaded["tools"] = nil
bog.tools = require("tools")
T = bog.tools
ok(T.registry["p_tool"] ~= nil, "project tool survives a reload")
ok(T.registry["g_tool"] ~= nil, "global tool survives a reload")
eq(T.registry["s_tool"], nil, "session tool does NOT survive a reload")
eq(T.registry["p_tool"].scope, "project", "scope is restored from the bucket it was found in")

-- ---- project tools shadow global ones of the same name ----
-- More specific knowledge about *this* repository should beat a general helper.
T.run("define_tool", { name = "dual", description = "global one", scope = "global",
                       lua = "return 'from-global'" })
T.run("define_tool", { name = "dual", description = "project one", scope = "project",
                       lua = "return 'from-project'" })
package.loaded["tools"] = nil
bog.tools = require("tools")
T = bog.tools
eq(T.run("dual", {}), "from-project", "the project tool shadows the global one")

-- ---- provenance (§17) ----
local rows = bog.store.tool_stats(root)
local by = {}
for _, r in ipairs(rows) do by[r.name .. "/" .. r.scope] = r end
ok(by["p_tool/project"] ~= nil, "project tool was recorded")
ok(by["g_tool/global"] ~= nil, "global tool was recorded")
-- Read back explicitly rather than with an `or` fallback: the first version of
-- this assertion masked a real bug, because tool_stats did not SELECT the
-- column at all and `nil or 4242` happily passed.
eq(by["p_tool/project"].created_session, 4242, "creating session is recorded and returned")
ok(by["p_tool/project"].version ~= nil, "boggart version is recorded and returned")
ok(by["p_tool/project"].created > 0, "creation time is recorded")
ok(by["p_tool/project"].git_rev ~= nil, "the git revision at creation is recorded (staleness, §18)")
eq(by["g_tool/global"].git_rev, nil, "a global tool has no repository revision")

-- ---- usage accounting (§24) ----
for _ = 1, 7 do T.run("p_tool", {}) end
T.run("define_tool", { name = "flaky", description = "always fails", lua = "error('nope')" })
T.run("flaky", {}); T.run("flaky", {}); T.run("flaky", {})

local rows2 = bog.store.tool_stats(root)
local by2 = {}
for _, r in ipairs(rows2) do by2[r.name] = r end
ok(by2["p_tool"].calls >= 7, "calls are counted (" .. by2["p_tool"].calls .. ")")
eq(by2["p_tool"].failures, 0, "a healthy tool records no failures")
eq(by2["flaky"].calls, 3, "a failing tool still counts its calls")
eq(by2["flaky"].failures, 3, "failures are counted separately -- this is the health signal")
ok(by2["p_tool"].last_used > 0, "last_used is stamped")

-- Time is wall time (BSWARM-84). A generated tool that waits -- here on a
-- trusted helper that blocks for 200 ms without using the CPU -- has to be
-- charged for the wait: most real tools spend their time on IO, and CPU time
-- (os.clock) would record them as nearly free.
T.register("_nap", { description = "blocks 200 ms", effect = "read",
  input_schema = { type = "object", properties = {} },
  run = function() require("uv").sleep(200); return "rested" end })
T.run("define_tool", { name = "sleeper", description = "waits on a helper",
                       lua = "return tools.call('_nap', {})" })
eq(T.run("sleeper", {}), "rested", "the generated tool reached its helper")
local slept
for _, r in ipairs(bog.store.tool_stats(root)) do if r.name == "sleeper" then slept = r end end
ok(slept and slept.total_ms >= 200,
   "a tool that waits 200 ms is charged >= 200 ms (got " .. tostring(slept and slept.total_ms) .. ")")
T.registry["_nap"] = nil

-- Re-defining a tool must not wipe its history: the counters describe the
-- procedure, and losing them on every edit would defeat the measurement.
local before = by2["p_tool"].calls
T.run("define_tool", { name = "p_tool", description = "project v2", lua = "return 'P2'" })
local by3 = {}
for _, r in ipairs(bog.store.tool_stats(root)) do by3[r.name] = r end
eq(by3["p_tool"].calls, before, "re-defining a tool keeps its call history")
eq(T.run("p_tool", {}), "P2", "...but the new body takes effect")

-- ---- staleness (§18): procedural memory that can notice it may be wrong ----
-- A tool encoding "metadata lives in this file, in this shape" can quietly stop
-- being true. The repository moving is the cheapest signal that it might have,
-- which is what makes this memory verifiable rather than stale prose. It is a
-- hint, not a verdict -- most commits invalidate nothing.
eq(T.stale_note("p_tool", T.registry["p_tool"]), nil, "no note while HEAD is unchanged")
ok(T.report({}):find(" ok ", 1, true) ~= nil, "report marks a current tool ok")

local real_rev = T.current_rev
bog.db:run("UPDATE tools SET git_rev='deadbee' WHERE scope='project'")
T.current_rev = function() return "cafe123" end
local note = T.stale_note("p_tool", T.registry["p_tool"])
ok(note ~= nil, "a moved HEAD produces a note")
ok(note and note:find("deadbee", 1, true) and note:find("cafe123", 1, true),
   "the note names both revisions")
ok(T.report({}):find("stale", 1, true) ~= nil, "report marks it stale")
eq(T.stale_note("g_tool", T.registry["g_tool"]), nil,
   "a global tool is never stale -- it is not tied to a repository")

-- the hint rides on failures only: a working tool should not be second-guessed
T.run("define_tool", { name = "boom", description = "d",
  lua = "return 'Tool error: [runtime_error] nope'" })
ok(T.run("boom", {}):find("may have moved", 1, true) ~= nil,
   "a failing project tool carries the staleness hint")
ok(not T.run("p_tool", {}):find("may have moved", 1, true),
   "a succeeding tool does not")
T.current_rev = real_rev

-- ---- the report surfaces all of it ----
local rep = T.report({})
ok(rep:find("p_tool", 1, true) ~= nil, "report lists model-defined tools")
ok(rep:find("scope", 1, true) ~= nil, "report shows scope")
ok(rep:find("calls", 1, true) ~= nil, "report shows call counts")
ok(T.report({ name = "flaky" }):find("error('nope')", 1, true) ~= nil,
   "report can show a tool's source")
-- built-ins are not "learned" and should not clutter the learned list
ok(not rep:match("\nread%s+%w+%s+%d"), "built-in tools are excluded from the learned list")

-- ---- several repositories in one process (BSWARM-118) ----
-- A serve's threads and a child in a worktree work in other places than the
-- process does. What is theirs follows the directory they work in.
local other, tree = bog.userdir .. "/other", bog.userdir .. "/tree"
sys.mkdir_p(other .. "/sub")
assert(os.execute("cd " .. qq(other) .. " && git init -q . && git -c user.name=t -c user.email=t@t.invalid "
  .. "commit -q --allow-empty -m other >/dev/null 2>&1 && cd " .. qq(proj)
  .. " && git worktree add -q -b side " .. qq(tree) .. " >/dev/null 2>&1"), "a second repository and a worktree")
other, tree = require("uv").fs_realpath(other), require("uv").fs_realpath(tree)
local workdir = T.agent_workdir
local function at(dir, fn, ...)
  T.agent_workdir = function() return dir end
  local r = table.pack(fn(...))
  T.agent_workdir = workdir
  return table.unpack(r, 1, r.n)
end
local function listed(name) for _, n in ipairs(T.names()) do if n == name then return true end end return false end
local function count(project, name)
  for _, r in ipairs(bog.store.tool_stats(project)) do
    if r.name == name and r.project == project then return r.calls, r end
  end
end

eq(at(other .. "/sub", T.project_root), other, "the root is that of the caller's own directory")
eq(T.project_root(), root, "and asking there changed nothing here")
eq(at(tree, T.project_root), tree, "a worktree is a checkout of its own")
eq(at(tree, T.repo_root), root, "of the same repository")
ok(at(tree, listed, "p_tool") and at(tree, T.run, "p_tool", {}) == "P2", "whose project tools it has")
ok(not at(other, listed, "p_tool"), "another repository is not offered them")
ok(at(other, T.run, "p_tool", {}):find("unknown tool", 1, true) ~= nil, "nor can it run them")
eq(at(other, T.run, "dual", {}), "from-global", "and has the global tool a project one hides elsewhere")

at(other, T.run, "define_tool", { name = "p_tool", description = "the other one", lua = "return 'OTHER'" })
eq(at(other, T.run, "p_tool", {}), "OTHER", "a tool of the same name is that repository's")
eq(T.run("p_tool", {}), "P2", "and this one still has its own")
eq(at(other, function() return T.registry.p_tool.description end), "the other one", "the entry is the caller's")
eq(count(other, "p_tool"), 1, "each is counted under its own repository")
local _, mine = count(root, "p_tool")
local _, theirs = count(other, "p_tool")
ok(mine.git_rev and theirs.git_rev and mine.git_rev ~= theirs.git_rev, "with that repository's revision")
eq(at(other, T.current_rev), theirs.git_rev, "which is what HEAD is there")
ok(at(other, T.report, {}):find("the other one", 1, true) ~= nil, "a report is of the caller's tools")
ok(not at(other, T.report, {}):find("flaky", 1, true), "and of no other repository's")

-- a commit or push that names no directory is of the caller's checkout
local ship, went = package.loaded.ship, nil
package.loaded.ship = { push = function(o) went = o.cwd; return { remote = "origin" } end }
at(tree, T.registry.push.run, { remote = "origin" })
eq(went, tree, "a push from a worktree is of that worktree")
package.loaded.ship = ship

-- the team folder is the checkout's, else its repository's
local moot = require("moot")
eq(at(tree, moot.root), tree .. "/.boggart/team", "a worktree's own team folder")
sys.mkdir_p(proj .. "/.boggart/team")
eq(at(tree, moot.root), root .. "/.boggart/team", "or the one its repository has")
eq(at(other, moot.root), other .. "/.boggart/team", "never another repository's")

-- one name is one tool to whoever sets it
at(other, T.run, "define_tool", { name = "p_tool", description = "for now", scope = "session", lua = "return 'S'" })
eq(at(other, T.run, "p_tool", {}), "S", "a session tool takes the place of the project's own")
eq(T.run("p_tool", {}), "P2", "but not of another project's")
T.registry.p_tool = nil
eq(T.registry.p_tool, nil, "a tool taken away is gone")
at(other, function() T.registry.p_tool = nil end)
T.reload_tools()
eq(T.run("p_tool", {}), "P2", "and a rescan finds the saved one")
eq(at(other, T.run, "p_tool", {}), "OTHER", "there as well")

-- removed for good
local share = require("toolshare")
ok(at(other, share.remove, "p_tool", "project"), "one repository's tool is removed")
eq(at(other, function() return T.registry.p_tool end), nil, "it is gone there")
eq(count(other, "p_tool"), nil, "with its count")
eq(T.run("p_tool", {}), "P2", "and here still")
ok(share.remove("dual", "global"), "a global tool hidden here is removed")
eq(at(other, function() return T.registry.dual end), nil, "from every repository")
eq(T.run("dual", {}), "from-project", "but the one that hid it")

-- tools saved when a worktree was a project of its own are not lost
local slug_dir = at(other, T.tools_dir, "project")
ok(slug_dir ~= at(tree, T.tools_dir, "project"), "two repositories, two places")
local tree2 = bog.userdir .. "/tree2"
assert(os.execute("git -C " .. qq(proj) .. " worktree add -q -b side2 " .. qq(tree2) .. " >/dev/null 2>&1"))
tree2 = require("uv").fs_realpath(tree2)
local h = 5381
for i = 1, #tree2 do h = (h * 33 + tree2:byte(i)) % 0x7FFFFFFF end
local kept = bog.userdir .. "/projects/tree2-" .. string.format("%08x", h) .. "/tools"
sys.mkdir_p(kept)
require("util").write_file(kept .. "/old_tool.lua", T.render_tool_file("old_tool", "from before",
  { type = "object", properties = {} }, "return 'OLD'"))
eq(at(tree2, T.run, "old_tool", {}), "OLD", "a worktree with saved tools of its own goes on with them")
eq(at(tree2, T.repo_root), tree2, "and files there")

-- git can be told to look no higher than a directory
local env = os.getenv("GIT_CEILING_DIRECTORIES")
require("uv").os_setenv("GIT_CEILING_DIRECTORIES", "/nowhere:" .. other)
T.forget_project()
eq(at(other .. "/sub", T.project_root), other .. "/sub", "and a repository above that is not the caller's")
eq(at(other, T.project_root), other, "though the directory itself is looked at")
if env then require("uv").os_setenv("GIT_CEILING_DIRECTORIES", env)
else require("uv").os_unsetenv("GIT_CEILING_DIRECTORIES") end
T.forget_project()

-- a named project: its first root is the project, for each checkout of its roots
local P = require("project")
assert(P.create("pair", { root, other }))
assert(P.switch("pair"))
eq(T.repo_root(), root, "a named project's first root")
eq(at(tree, T.repo_root), root, "a worktree of it is that project")
eq(at(other, T.repo_root), root, "and so is its second root")
eq(at(other, T.project_root), other, "whose checkout is still its own")
P.remove_root("pair", other)
eq(at(other, T.repo_root), other, "a root taken out is a project of its own at once")
P.switch("global")

if bog.db then bog.db:close() end
sys.rmtree(bog.userdir)

io.write(string.format("\n%d passed, %d failed\n", passed, failed))
return failed == 0 and 0 or 1
