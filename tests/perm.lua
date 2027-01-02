-- perm.lua -- the permission policy engine: rules, guards, agent narrowing.
--
-- The mode enum (auto/smart/manual/chat) answers "how much should it ask?" and
-- nothing else, which is why "git is fine, never touch ~/.ssh" had nowhere to
-- live. These tests pin the layer that answers WHICH call: glob rules over the
-- tool's subject, three guards everyone else ships (secrets, outside the
-- workspace, doom loops), and the rule that an agent may narrow what it
-- inherited but never widen it -- the property that makes a sub-agent profile
-- a safety statement instead of a suggestion.
--
-- The most important test in here is the last one: with no rules configured,
-- every decision must be exactly what the mode enum said before this existed.
local passed, failed = 0, 0
local function ok(cond, name)
  if cond then passed = passed + 1 else failed = failed + 1; io.write("FAIL: ", name, "\n") end
end
local function eq(a, b, name)
  if a == b then passed = passed + 1
  else failed = failed + 1; io.write("FAIL: ", name, " (", tostring(a), " ~= ", tostring(b), ")\n") end
end

local perm = require "perm"
local function json_lite(t)
  local keys = {}
  for k in pairs(t) do keys[#keys + 1] = k end
  table.sort(keys)
  local parts = {}
  for _, k in ipairs(keys) do parts[#parts + 1] = k .. "=" .. tostring(t[k]) end
  return "{" .. table.concat(parts, ",") .. "}"
end

-- ---- glob ----------------------------------------------------------------
ok(perm.glob("*", "anything"), "* matches anything")
ok(perm.glob("git *", "git status"), "prefix glob matches")
ok(not perm.glob("git *", "npm install"), "prefix glob rejects another command")
ok(perm.glob("src/**", "src/a/b/c.lua"), "** crosses separators")
ok(not perm.glob("src/*", "src/a/b.lua"), "single * does not cross a separator")
ok(perm.glob("src/*", "src/a.lua"), "single * matches within a segment")
ok(perm.glob("**/.env", "/deep/path/.env"), "leading ** matches a deep path")
ok(perm.glob("?.lua", "a.lua"), "? matches exactly one character")
ok(not perm.glob("?.lua", "ab.lua"), "? does not match two")
-- a dot in the pattern is a literal dot, not "any character"
ok(not perm.glob("a.lua", "axlua"), "pattern metacharacters are escaped")

-- ---- subjects ------------------------------------------------------------
eq(perm.subject("bash", { command = "ls -l" }), "ls -l", "bash matches on its command")
eq(perm.subject("edit", { path = "src/x.lua" }), "src/x.lua", "edit matches on its path")
eq(perm.subject("web_search", { query = "acp spec" }), "acp spec", "an unknown tool still has a subject")

-- ---- rules ---------------------------------------------------------------
local rules = {
  ["*"] = "ask",
  bash = { ["*"] = "ask", ["git *"] = "allow", ["sudo *"] = "deny" },
  edit = { ["src/**"] = "allow" },
}
eq(perm.rule_for("bash", { command = "git status" }, rules), "allow", "a rule allows git")
eq(perm.rule_for("bash", { command = "sudo rmdir /" }, rules), "deny", "a rule denies sudo")
eq(perm.rule_for("bash", { command = "make" }, rules), "ask", "the tool catch-all applies")
eq(perm.rule_for("edit", { path = "src/a.lua" }, rules), "allow", "a path rule allows in-tree edits")
eq(perm.rule_for("read", { path = "README.md" }, rules), "ask", "the global catch-all applies")
eq(perm.rule_for("read", { path = "README.md" }, {}), nil, "an empty rule table has no opinion")

-- The tool's own table outranks the "*" catch-all even when the catch-all is
-- stricter -- otherwise "* = ask" would make every specific allow unreachable.
eq(perm.rule_for("bash", { command = "git log" }, { ["*"] = "deny", bash = { ["git *"] = "allow" } }),
   "allow", "a tool rule beats the catch-all")

-- ---- guards --------------------------------------------------------------
local st = { mode = "auto", tool_policy = {} }
local v, why = perm.guard("read", { path = "/home/x/project/.env" }, st)
eq(v, "deny", "reading a .env is denied by the secret guard")
ok(why and why:find("credential"), "the secret guard says why")
eq((perm.guard("read", { path = "src/a.lua" }, st)), nil, "an ordinary file passes the guards")

local st2 = { mode = "auto", tool_policy = {} }
v, why = perm.guard("read", { path = "/etc/passwd" }, st2)
eq(v, "ask", "a path outside the workspace asks")
ok(why and why:find("workspace"), "the workspace guard says why")

ok(perm.outside_workspace("../../etc/passwd"), "a relative path that climbs out is outside")
ok(not perm.outside_workspace("src/a.lua"), "an in-tree relative path is inside")
ok(not perm.outside_workspace("./a/../b.lua"), "climbing back inside is still inside")

-- ---- the workspace boundary (BMUX-122) ------------------------------------
-- Inside means "is cwd, or under cwd/", never "starts with the same letters",
-- after '..' is folded and symlinks are resolved; and a project root (a task
-- worktree registered beside the repo) counts as inside too.
do
  local real_cwd = sys.cwd
  local saved_project = package.loaded.project
  local roots = {}
  package.loaded.project = { roots = function() return roots end }
  sys.cwd = function() return "/x/repo" end

  ok(perm.outside_workspace("/x/repo-other/secret"), "a sibling sharing the prefix is outside")
  ok(not perm.outside_workspace("/x/repo"), "cwd itself is inside")
  ok(not perm.outside_workspace("/x/repo/src/a.lua"), "a file under cwd is inside")
  ok(not perm.outside_workspace("/x/repo/"), "cwd with a trailing slash is inside")
  ok(perm.outside_workspace("/x/repo/../repo-other/a"), "'..' out of cwd into a sibling is outside")
  ok(not perm.outside_workspace("/x/repo/a/../b"), "'..' that stays under cwd is inside")
  ok(not perm.outside_workspace("/x/repo//src/./a.lua"), "'//' and '.' are folded")
  ok(perm.outside_workspace("../repo-other/a"), "a relative climb into a sibling is outside")

  roots = { "/x/repo", "/x/repo-wtA" }
  ok(not perm.outside_workspace("/x/repo-wtA/src/f.c"), "a project root (worktree) counts as inside")
  ok(not perm.outside_workspace("/x/repo-wtA"), "the root itself is inside")
  ok(perm.outside_workspace("/x/repo-wtAB/f"), "a root's prefix-sibling is still outside")
  ok(perm.outside_workspace("/x/repo-other/secret"), "unrelated siblings stay outside with roots set")

  -- a project module that is absent or broken must not make everything inside
  package.loaded.project = { roots = function() error("no store in this mode") end }
  ok(perm.outside_workspace("/x/repo-wtA/src/f.c"), "a failing project module adds no roots")
  ok(not perm.outside_workspace("/x/repo/src/a.lua"), "and cwd still works")

  -- real directories: symlinks resolve, and macOS /tmp -> /private/tmp is
  -- canonicalised on both sides
  roots = {}
  package.loaded.project = { roots = function() return roots end }
  local uv = require("uv")
  local base = (sys.tmpdir() or "/tmp"):gsub("/+$", "") .. "/perm-bmux122-" .. tostring(sys.pid and sys.pid() or os.time()) .. "-" .. tostring(os.time())
  local repo, outer, wt = base .. "/repo", base .. "/outer", base .. "/repo-wt"
  for _, d in ipairs({ base, repo, outer, wt, repo .. "/src" }) do uv.fs_mkdir(d, 448) end
  uv.fs_symlink(outer, repo .. "/escape")
  uv.fs_symlink(wt, repo .. "/towt")
  uv.fs_symlink(base .. "/nowhere", repo .. "/dangling")
  sys.cwd = function() return repo end

  ok(not perm.outside_workspace(repo .. "/src/a.lua"), "real dir: a new file under cwd is inside")
  ok(not perm.outside_workspace("src/a.lua"), "real dir: a relative in-tree path is inside")
  ok(perm.outside_workspace(repo .. "/escape/x"), "real dir: a symlink inside cwd pointing outside is outside")
  ok(perm.outside_workspace("escape/x"), "real dir: the same symlink by a relative path is outside")
  ok(perm.outside_workspace(repo .. "/dangling"), "real dir: a dangling symlink to outside is outside")
  ok(perm.outside_workspace(repo .. "/towt/f.c"), "real dir: a symlink to a non-root dir is outside")
  roots = { repo, wt }
  ok(not perm.outside_workspace(repo .. "/towt/f.c"), "real dir: a symlink whose target is under a root is inside")
  local realrepo = uv.fs_realpath(repo)
  ok(not perm.outside_workspace(realrepo .. "/src/a.lua"), "real dir: the canonical spelling of cwd is inside")

  -- '..' after a symlink climbs from the link's TARGET, as the kernel does, not
  -- from the link's spelling: folding '..' first turns repo/deep/../secret
  -- into repo/secret, while the kernel opens outer/secret.
  roots = {}
  uv.fs_mkdir(outer .. "/deep", 448)
  uv.fs_symlink(outer .. "/deep", repo .. "/deep")
  uv.fs_symlink("deep", repo .. "/hop")                -- relative link to a link
  uv.fs_symlink("../outer/deep", repo .. "/rel")       -- relative link climbing out
  uv.fs_symlink(repo .. "/src", repo .. "/insrc")      -- a link that stays inside
  uv.fs_symlink("loop", repo .. "/loop")               -- a link to itself
  ok(perm.outside_workspace(repo .. "/deep/../secret"), "symlink escape: link/../x climbs from the target")
  ok(perm.outside_workspace("deep/../secret"), "symlink escape: the same by a relative path")
  ok(perm.outside_workspace("./deep/./../secret"), "symlink escape: '.' does not hide it")
  ok(perm.outside_workspace(repo .. "/hop/../secret"), "symlink escape: through a chain of links")
  ok(perm.outside_workspace(repo .. "/rel/../secret"), "symlink escape: through a relative link")
  ok(perm.outside_workspace(repo .. "/src/../deep/../secret"), "symlink escape: after an in-tree '..'")
  ok(perm.outside_workspace(repo .. "/nothere/../deep/../secret"), "symlink escape: after a missing dir and '..'")
  ok(perm.outside_workspace(repo .. "/deep/../deep/../secret"), "symlink escape: repeated hops")
  ok(not perm.outside_workspace(repo .. "/deep/../../repo/src/a.lua"), "a climb that lands back in cwd is inside")
  ok(not perm.outside_workspace(repo .. "/insrc/../a.lua"), "an in-tree link's '..' stays inside")

  -- BMUX-240: the inbox's "always" for write (tool_policy.write = allow) covers
  -- writes inside the workspace and never widens the boundary: a dangling
  -- leaf link to outside and a '../' climb still ask; a path rule still can.
  local always = { mode = "smart", approve_all = false, tool_policy = { write = "allow", edit = "allow" }, rules = {} }
  eq((perm.decide("write", { path = "src/new.txt" }, always)), "allow", "always: an in-workspace write runs")
  local av, awhy = perm.decide("write", { path = "dangling" }, always)
  eq(av, "ask", "always: a write through a dangling link to outside still asks")
  ok(awhy and awhy:find("outside the workspace", 1, true), "always: and says outside the workspace")
  eq((perm.decide("write", { path = "../outer/abs.txt" }, always)), "ask", "always: a '../' write to outside still asks")
  eq((perm.decide("edit", { path = base .. "/outer/x" }, always)), "ask", "always: an absolute edit outside still asks")
  eq((perm.decide("write", { path = outer .. "/abs.txt" },
    { mode = "smart", tool_policy = { write = "allow" }, rules = { write = { [outer .. "/**"] = "allow" } } })),
    "allow", "a path rule (not an always) can still allow a named outside path")
  eq((perm.decide("write", { path = "../outer/abs.txt" }, { mode = "smart", tool_policy = { write = "deny" }, rules = {} })),
    "deny", "a tool_policy deny still denies outside")
  -- BMUX-238: the ask names where a write outside the workspace lands
  local lrec = perm.request("write", { path = "dangling", content = "x\n" })
  ok(lrec.target and lrec.target:sub(-8) == "/nowhere", "a dangling link's ask carries its resolved target [" .. tostring(lrec.target) .. "]")
  ok(tostring(lrec.summary):find("-> " .. lrec.target, 1, true), "and its summary shows it")
  eq(perm.request("write", { path = "src/in.txt", content = "x\n" }).target, nil, "an in-workspace write has no target line")
  ok(perm.outside_workspace(repo .. "/loop/x"), "a symlink loop is treated as outside")
  -- the workspace side resolves the same way: cwd spelled through a link
  uv.fs_symlink(repo, base .. "/alias")
  sys.cwd = function() return base .. "/alias" end
  ok(not perm.outside_workspace("src/a.lua"), "cwd via a link: in-tree is inside")
  ok(perm.outside_workspace("deep/../secret"), "cwd via a link: the escape is still outside")
  ok(perm.outside_workspace("../outer/x"), "cwd via a link: '..' climbs from the real cwd")
  sys.cwd = function() return repo end
  -- a root reached through a link and '..' resolves the same way
  roots = { repo, repo .. "/deep/.." }
  ok(not perm.outside_workspace(outer .. "/secret"), "a root spelled link/.. resolves to the link target's parent")
  roots = {}

  sys.cwd = real_cwd
  package.loaded.project = saved_project
end

-- doom loop: the same call three times running
local st3 = { mode = "auto", tool_policy = {} }
eq((perm.guard("bash", { command = "make" }, st3)), nil, "first identical call is fine")
eq((perm.guard("bash", { command = "make" }, st3)), nil, "second identical call is fine")
v, why = perm.guard("bash", { command = "make" }, st3)
eq(v, "ask", "the third identical call in a row asks")
ok(why and why:find("times running"), "the loop guard says why")
-- a different call in between resets it
local st4 = { mode = "auto", tool_policy = {} }
perm.guard("bash", { command = "make" }, st4)
perm.guard("bash", { command = "ls" }, st4)
eq((perm.guard("bash", { command = "make" }, st4)), nil, "a different call breaks the streak")

-- the same call is the same arguments, whatever a tool calls them
do
  local function third(name, a, b, c)
    local st = { mode = "auto", tool_policy = {} }
    perm.guard(name, a, st); perm.guard(name, b, st)
    return (perm.guard(name, c, st))
  end
  eq(third("svc_get", { id = 1 }, { id = 2 }, { id = 3 }), nil, "three records of a service are three calls")
  eq(third("svc_get", { id = 1 }, { id = 1 }, { id = 1 }), "ask", "one record three times running asks")
  eq(third("read", { path = "a", start_line = 1 }, { path = "a", start_line = 121 }, { path = "a", start_line = 241 }), nil,
     "three pages of a file are three calls")
  eq(third("read", { path = "a", start_line = 1 }, { start_line = 1, path = "a" }, { path = "a", start_line = 1 }), "ask",
     "the order the arguments came in does not matter")
  local big = ("x"):rep(5000)
  eq(third("svc_put", { text = big .. "1" }, { text = big .. "2" }, { text = big .. "3" }), nil, "long arguments are compared whole")
  eq(third("svc_put", { text = big }, { text = big }, { text = big }), "ask", "and the same long ones ask")
  eq(third("bash", { command = "make", timeout_s = 1 }, { command = "make", timeout_s = 2 }, { command = "make" }), "ask",
     "a command is the same with another timeout")
  eq(third("bash", { command = "make", cwd = "a" }, { command = "make", cwd = "b" }, { command = "make", cwd = "c" }), nil,
     "and another in another directory")
end

-- guards are a default, not a law
local st5 = { mode = "auto", tool_policy = {}, guards = false }
eq((perm.guard("read", { path = "/home/x/.env" }, st5)), nil, "guards can be turned off")

-- ---- decide: precedence ---------------------------------------------------
local d = { mode = "smart", tool_policy = {}, rules = rules }
eq((perm.decide("bash", { command = "git status" }, d)), "allow",
   "a rule allows what smart mode would have asked about")
eq((perm.decide("bash", { command = "sudo x" }, d)), "deny", "a rule denies")
eq((perm.decide("read", { path = "README.md" }, { mode = "smart", tool_policy = {} })), "allow",
   "with no rules, read follows the mode enum")

-- An explicit runtime grant can relax a default, never inherited restrictions.
eq((perm.decide("bash", { command = "sudo x" }, { mode = "smart", tool_policy = { bash = "allow" } })),
   "allow", "an explicit tool_policy entry wins")
eq(perm.policy_for("bash", {mode="chat",tool_policy={bash="allow"}}), "deny",
   "mode-only chat policy survives explicit allow")
for _, st in ipairs({
  {mode="chat",tool_policy={bash="allow"}},
  {mode="auto",tool_policy={bash="allow"},agent_rules={bash="deny"}},
  {mode="auto",tool_policy={bash="allow"},rules={bash="deny"}},
}) do
  eq(perm.decide("bash",{command="echo safe"},st), "deny", "explicit allow cannot widen a restriction")
end
eq(perm.decide("read",{path="/home/x/.ssh/id_rsa"},{mode="auto",tool_policy={read="allow"}}),
   "deny", "explicit allow cannot bypass credential guard")
eq(perm.decide("read",{path="a.lua"},{mode="auto",tool_policy={read="typo"}}),
   "deny", "unknown tool policy fails closed")
local restricted = {mode="auto", guards=false, tool_policy={read="allow"},
  policy_scopes={{id="project",revision=1,capabilities={allow={"read"}},approval=true}},
  capabilities={read={id="read",version="1",effect="read"}}}
eq(perm.decide("read",{path="a.lua"},restricted), "ask", "generic policy composes through legacy decision")
restricted.capabilities = {}
eq(perm.decide("read",{path="a.lua"},restricted), "deny", "unregistered capability is denied under generic policy")
restricted.policy_scopes[1].limits = {tokens=-1}
eq(perm.decide("read",{path="a.lua"},restricted), "deny", "invalid generic scopes fail closed")

-- a rule cannot un-deny a credential file
eq((perm.decide("read", { path = "/home/x/.ssh/id_rsa" },
     { mode = "auto", tool_policy = {}, rules = { read = { ["**"] = "allow" } } })),
   "deny", "no rule can open a credential file")

-- chat mode still refuses everything
eq((perm.decide("read", { path = "a.lua" }, { mode = "chat", tool_policy = {}, rules = rules })),
   "deny", "chat mode denies regardless of rules")

-- ---- agent narrowing ------------------------------------------------------
local base = { mode = "auto", tool_policy = {},
               agent_rules = { bash = { ["*"] = "deny" }, read = { ["**"] = "ask" } } }
eq((perm.decide("bash", { command = "ls" }, base)), "deny", "an agent profile can deny what the mode allowed")
eq((perm.decide("read", { path = "a.lua" }, base)), "ask", "an agent profile can downgrade allow to ask")
-- and the other direction must NOT work
local narrow = { mode = "manual", tool_policy = {},
                 agent_rules = { bash = { ["*"] = "allow" } } }
eq((perm.decide("bash", { command = "ls" }, narrow)), "ask",
   "an agent profile cannot widen what it inherited")
local denied = { mode = "auto", tool_policy = {}, rules = { bash = { ["*"] = "deny" } },
                 agent_rules = { bash = { ["*"] = "allow" } } }
eq((perm.decide("bash", { command = "ls" }, denied)), "deny",
   "an agent profile cannot overturn a deny rule")

eq(perm.stricter("allow", "ask"), "ask", "stricter picks ask over allow")
eq(perm.stricter("deny", "ask"), "deny", "stricter picks deny over ask")
eq(perm.stricter(nil, "allow"), "allow", "stricter tolerates a missing side")

-- ---- the veto hook --------------------------------------------------------
-- events could watch a tool call but never stop one. A handler that returns
-- {deny=true} refuses it, and its reason reaches the model.
local seen = nil
-- handlers are called fn(event_name, data), the same as every other subscriber
local handle = bog.events.on("tool:authorize", function(_, ev)
  seen = ev
  if ev.tool == "bash" and tostring(ev.input.command):find("push %-%-force") then
    return { deny = true, reason = "this repo forbids force-push" }
  end
end)
local ran = {}
local old_headless=perm.state().headless
perm.state().headless="allow"
local run = perm.wrap_run(function(name, input) ran[#ran + 1] = name; return "ok" end,
                          { mode = "auto", tool_policy = {}, headless="allow" })
eq(run("bash", { command = "git status" }), "ok", "an un-vetoed call runs")
ok(seen and seen.tool == "bash", "the hook sees the call")
local refused = run("bash", { command = "git push --force" })
ok(tostring(refused):find("permission_error"), "a vetoed call is refused")
ok(tostring(refused):find("forbids force%-push"), "the veto reason reaches the model")
eq(#ran, 1, "the vetoed call never reached the tool")
bog.events.off(handle)
perm.state().headless=old_headless

-- ---- the invariant: no rules means no change ------------------------------
-- Every mode, every gated and ungated tool, with an empty rule table: the
-- answer must be identical to the mode enum's own. This is what makes the
-- engine additive rather than a behaviour change.
for _, mode in ipairs({ "auto", "smart", "manual", "chat" }) do
  for _, tool in ipairs({ "read", "list", "write", "edit", "bash" }) do
    local plain = { mode = mode, tool_policy = {} }
    local before = perm.policy_for(tool, plain)
    local after = perm.decide(tool, { path = "src/in_tree.lua", command = "make" },
                              { mode = mode, tool_policy = {} })
    eq(after, before, string.format("%s/%s unchanged with no rules", mode, tool))
  end
end

for _, profile in ipairs({"deny", "queue", "typo", false}) do
  eq(perm.headless_decision("write", {mode="manual",headless=profile}),
    profile=="queue" and "queue" or "deny", "unattended profile never silently grants")
end
eq(perm.headless_decision("write", {mode="manual"}), "deny", "missing unattended profile denies")
eq(perm.headless_decision("write", {mode="manual",headless="allow"}), "allow", "explicit legacy allow profile")

-- ---- the mode persists across surfaces and restarts -------------------------
do
  local saved_state, saved_store = bog.perm_state, bog.store
  local kv = {}
  bog.store = { kv_get = function(k) return kv[k] end, kv_set = function(k, v) kv[k] = v end }
  bog.perm_state = nil
  eq(perm.state().mode, "smart", "fresh store: default mode")
  perm.set_mode("auto")
  eq(kv[perm.MODE_KEY], "auto", "set_mode persists the mode")
  perm.state().approve_all = true
  bog.perm_state = nil -- a new process, or the other front end
  eq(perm.state().mode, "auto", "a new state reads the persisted mode")
  eq(perm.state().approve_all, false, "always-allow does not carry across")
  kv[perm.MODE_KEY] = "bogus"; bog.perm_state = nil
  eq(perm.state().mode, "chat", "an unknown stored mode is the strictest, not the default")
  eq(tostring(perm.state().notice):find("bogus", 1, true) ~= nil, true, "and the front ends have something to say about it")
  -- state() before the store exists must not pin the default forever
  bog.store = nil; bog.perm_state = nil
  eq(perm.state().mode, "smart", "no store yet: default")
  kv[perm.MODE_KEY] = "manual"
  bog.store = { kv_get = function(k) return kv[k] end, kv_set = function(k, v) kv[k] = v end }
  eq(perm.state().mode, "manual", "hydrates once the store appears")
  -- the real store module exists from boot, before it is open: no pinning
  local open = false
  bog.perm_state = nil
  bog.store = { is_open = function() return open end,
                kv_get = function(k) return open and kv[k] or nil end,
                kv_set = function(k, v) kv[k] = v end }
  eq(perm.state().mode, "smart", "store not open yet: default")
  open = true
  eq(perm.state().mode, "manual", "...then the stored mode once it opens")
  perm.set_mode("nonsense")
  eq(kv[perm.MODE_KEY], "manual", "an invalid set_mode is not persisted")
  bog.perm_state, bog.store = saved_state, saved_store
end

-- ---- the session's own agent follows the live state (Studio's flow) ------------
-- A turn's agent context is made when the message is sent; the studio then gates
-- every tool call through perm.wrap_run with that context as the parent. "Always
-- allow" or a switch to Autonomous made DURING the turn must apply to the next
-- call. A spawned agent must not widen that way.
do
  local thread = require "thread"
  local saved = bog.perm_state
  bog.perm_state = { mode = "smart", approve_all = false, tool_policy = {}, hydrated = true }
  perm.GATED.probe_gated = true
  bog.tools.register("probe_gated", { description = "test", input_schema = { type = "object" },
    run = function() return "ran" end })
  local asked = 0
  local function gate(ctx, view)
    return perm.wrap_run(bog.tools.run, view, { context = ctx,
      on_ask = function(rec) asked = asked + 1; rec.decision = "reject" end })
  end
  local view = { mode = "smart", approve_all = false, tool_policy = bog.perm_state.tool_policy }

  local rec = thread.session_agent({ id = "perm-live", messages = {} })
  local ctx = rec.opts.invocation_context
  local out = gate(ctx, view)("probe_gated", {})
  ok(asked == 1 and out:find("permission_error", 1, true), "smart: a gated tool asks")

  -- "always allow", mid-turn: same context, next call
  bog.perm_state.approve_all, view.approve_all = true, true
  asked = 0
  out = gate(ctx, view)("probe_gated", {})
  eq(out, "ran", "always allow applies to the next call in the same turn")
  ok(asked == 0, "and nothing is asked")

  -- Autonomous, mid-turn
  bog.perm_state.approve_all, view.approve_all = false, false
  bog.perm_state.mode, view.mode = "auto", "auto"
  asked = 0
  out = gate(ctx, view)("probe_gated", {})
  eq(out, "ran", "switching to Autonomous applies to the next call in the same turn")

  -- and back: a narrower mode narrows at once too
  bog.perm_state.mode, view.mode = "smart", "smart"
  asked = 0
  out = gate(ctx, view)("probe_gated", {})
  ok(asked == 1, "switching back to smart asks again at once")

  -- a spawned agent keeps its floor: a later grant never widens it
  local child = { id = "perm-child", allow = nil }
  local cctx = thread.agent_opts(child).invocation_context
  bog.perm_state.approve_all = true
  asked = 0
  out = gate(cctx, { mode = "smart", approve_all = true, tool_policy = {} })("probe_gated", {})
  ok(asked == 1, "a spawned agent is not widened by a later grant")

  bog.tools.registry.probe_gated, perm.GATED.probe_gated = nil, nil
  bog.perm_state = saved
end

-- ---- "always allow" settles the guards that can only ask -------------------
-- Clicking Always allow used to be answered by the outside-workspace and
-- repeated-call guards asking again, so the same question kept coming back.
do
  local st = { mode = "smart", approve_all = false, tool_policy = {}, rules = {} }
  local v = perm.decide("write", { path = "/definitely/outside/ws/x.txt" }, st)
  eq(v, "ask", "outside the workspace asks before always-allow")
  st.approve_all = true
  v = perm.decide("write", { path = "/definitely/outside/ws/x.txt" }, st)
  eq(v, "allow", "always-allow stops the outside-workspace ask")
  v = perm.decide("write", { path = "/home/u/.env" }, st)
  eq(v, "deny", "always-allow never softens a credentials deny")
  local loop = { mode = "smart", approve_all = true, tool_policy = {}, rules = {} }
  for _ = 1, 5 do v = perm.decide("bash", { command = "ls" }, loop) end
  eq(v, "allow", "always-allow stops the doom-loop ask")
end

-- ---- the ship verbs: gated as model tools, never asked when a human calls them --
do
  ok(perm.GATED.commit and perm.GATED.push, "commit and push are gated tools")
  eq(perm.policy_for("commit", { mode = "smart", tool_policy = {} }), "ask", "smart asks before a model commit")
  eq(perm.policy_for("push", { mode = "smart", tool_policy = {} }), "ask", "smart asks before a model push")
  ok(require("tools").registry.commit and require("tools").registry.push,
     "commit and push are registered model tools")

  -- A model tool call in smart mode goes through the approval wrap and asks.
  local asked = 0
  local run = perm.wrap_run(require("tools").run, { mode = "smart", approve_all = false, tool_policy = {} },
    { on_ask = function(rec) asked = asked + 1; rec.decision = "reject" end })
  local out = run("commit", { message = "x" })
  ok(asked == 1 and tostring(out):find("permission_error"), "the model's commit tool asks in smart mode")

  -- A human-started ship.commit is not a tool call: no approval record at all.
  local repo = (os.getenv("HOME") or "/tmp") .. string.format("/perm-ship-%d-%d", os.time(), math.random(1, 1e9))
  sys.exec("mkdir -p '" .. repo .. "' && cd '" .. repo .. "' && git init -q"
    .. " && git config user.name t && git config user.email t@t.invalid && git config commit.gpgsign false"
    .. " && echo hi > a.txt", 30)
  local real_request, requests = perm.request, 0
  perm.request = function(...) requests = requests + 1; return real_request(...) end
  local before = #perm.pending_list()
  local c, err = require("ship").commit{ cwd = repo, message = "direct" }
  perm.request = real_request
  ok(c and c.sha, "a direct ship.commit commits (" .. tostring(err) .. ")")
  eq(requests, 0, "a direct ship.commit never builds a permission request")
  eq(#perm.pending_list(), before, "a direct ship.commit leaves no pending approval")

  -- The model's commit/push run in a workspace directory: a cwd outside the
  -- workspace gets the same guard a path tool's path does, in every mode.
  eq(perm.subject("push", { cwd = "/usr" }), "/usr", "the ship tools' subject is their cwd")
  eq(perm.subject("commit", { message = "m" }), ".", "no cwd means the working directory")
  local auto = { mode = "auto", approve_all = false, tool_policy = {}, rules = {} }
  for _, tool in ipairs({ "commit", "push" }) do
    local v, why = perm.decide(tool, { cwd = "/usr", message = "m" }, auto)
    eq(v, "ask", tool .. " with a cwd outside the workspace asks even in auto")
    eq(why, "outside the workspace", tool .. " says why")
    v = perm.decide(tool, { cwd = "../../../../../../../../usr", message = "m" }, auto)
    eq(v, "ask", tool .. ": a cwd climbing out with .. is outside too")
    v = perm.decide(tool, { message = "m" }, auto)
    eq(v, "allow", tool .. " in the workspace runs in auto")
  end
  -- integrate (BSWARM-22) runs git in its cwd and can move that repo's base:
  -- the same boundary, in every mode that would otherwise run it
  local icall = { cwd = "/usr", base = "main", branches = { "a", "b" }, approve = true }
  eq(perm.subject("integrate", icall), "/usr", "integrate's subject is its cwd")
  for _, m in ipairs({ "auto", "edits", "smart" }) do
    local v, why = perm.decide("integrate", icall, { mode = m, approve_all = false, tool_policy = {}, rules = {} })
    eq(v, "ask", "integrate with a cwd outside the workspace asks in " .. m)
    eq(why, "outside the workspace", "integrate says why in " .. m)
  end
  eq(perm.decide("integrate", { base = "main", branches = { "a" } }, auto), "allow",
    "integrate in the workspace runs in auto")
  eq(perm.decide("integrate", { base = "main", branches = { "a" } },
    { mode = "smart", approve_all = false, tool_policy = {}, rules = {} }), "ask", "smart asks before integrate")
  -- the approval card says where, what onto what, and whether it moves the base
  eq(perm.summarise("integrate", icall), "/usr: a b -> main [apply]", "integrate's ask summary")
  eq(perm.summarise("integrate", { base = "main", branches = { "a" } }), ".: a -> main [plan]",
    "a plan call is marked plan and defaults to the working directory")
  -- what the model wrote is painted on the card: escape sequences, C1 controls
  -- and bidi overrides in it are replaced, the words around them kept (BMUX-281)
  do
    local evil = "a\27[2Kb\194\155c\226\128\174d\226\129\166e"
    local function clean(s, what)
      s = tostring(s)
      ok(not s:find("\27", 1, true) and not s:find("\194\155", 1, true) and not s:find("\226\128\174", 1, true)
        and not s:find("\226\129\166", 1, true), what .. " has no control or bidi characters")
      ok(s:find("a?[2Kb?c?d?e", 1, true) ~= nil, what .. " shows where they were (" .. s .. ")")
    end
    clean(perm.summarise("integrate", { cwd = "/w/" .. evil, base = "main", branches = { "x" } }), "integrate's cwd")
    clean(perm.summarise("integrate", { base = "main", branches = { evil } }), "integrate's branches")
    clean(perm.summarise("integrate", { base = evil, branches = { "x" } }), "integrate's base")
    clean(perm.summarise("bash", { command = "echo " .. evil }), "a bash command")
    clean(perm.request("write", { path = "/nowhere/" .. evil, content = "x" }).summary, "a write's path")
    eq(perm.summarise("bash", { command = "a\n\tb \195\169" }), "a\n\tb \195\169", "newlines, tabs and other text are kept")
  end
  -- a rule can target integrate by where it runs
  eq(perm.decide("integrate", { cwd = "/usr", base = "main", branches = { "a" } },
    { mode = "auto", approve_all = false, tool_policy = {}, rules = { integrate = { ["/usr"] = "deny" } } }),
    "deny", "a rule on integrate's cwd holds")

  -- and the tool itself hands that cwd to ship, defaulting to the project root
  local seen
  local real_ship = package.loaded.ship
  package.loaded.ship = { push = function(o) seen = o; return { remote = "origin" } end,
                          commit = function(o) seen = o; return { sha = "x" } end }
  require("tools").registry.push.run({ remote = "origin" })
  local root = require("tools").project_root()
  ok(seen and (seen.cwd == root or seen.cwd == "."), "push defaults its cwd to the project root (" .. tostring(seen and seen.cwd) .. ")")
  require("tools").registry.commit.run({ message = "m", cwd = "sub" })
  eq(seen and seen.cwd, "sub", "commit passes the given cwd through")
  -- BTEAM-53: a model commit names the running scheduler agent and the
  -- session in its trailers (Boggart-Agent / Boggart-Session), and never a
  -- placeholder agent id when no scheduler agent is running.
  local real_sched, real_active = bog.sched, bog.active_session
  bog.sched = setmetatable({ current = function() return "a7" end }, { __index = real_sched })
  bog.active_session = function() return { id = 9 } end
  require("tools").registry.commit.run({ message = "m", cwd = "sub" })
  eq(seen and seen.agent_id, "a7", "a model commit carries the running agent id")
  eq(seen and seen.session_id, 9, "and the active session id")
  bog.sched = setmetatable({ current = function() return nil end }, { __index = real_sched })
  require("tools").registry.commit.run({ message = "m", cwd = "sub" })
  eq(seen and seen.agent_id, nil, "no running agent: no placeholder agent id on a commit")
  bog.sched, bog.active_session = real_sched, real_active
  package.loaded.ship = real_ship
end

-- A parked write or edit carries its path and hunk, so a client that cannot
-- read the file (an HTTP console, Fleet) can judge it (BMUX-154 / BMUX-157).
do
  local tmp = (os.getenv("HOME") or "/tmp") .. string.format("/perm-ask-%d-%d.txt", os.time(), math.random(1, 1e9))
  local rec = perm.request("write", { path = tmp, content = "hi\nthere\n" })
  local d = perm.ask_diff(rec)
  ok(d ~= nil, "a write ask carries a diff")
  eq(d and d.path, tmp, "the ask diff names the path")
  eq(d and d.added, 2, "the ask diff counts added lines")
  eq(d and d.hunk[1] and d.hunk[1][1], "+", "the hunk's first row is an addition")
  eq(d and d.hunk[1] and d.hunk[1][2], "hi", "the hunk carries the new text")
  eq(d and d.truncated, false, "a small hunk is whole")
  local big = {}
  for i = 1, 100 do big[i] = string.rep("x", 1000) end
  local bd = perm.ask_diff(perm.request("write", { path = tmp, content = table.concat(big, "\n") }))
  ok(bd and #bd.hunk == 40 and bd.truncated == true, "a big hunk is cut to 40 rows and says so")
  ok(bd and #bd.hunk[1][2] == 400, "a long line is cut to 400 bytes")
  -- 399 ASCII bytes then a 3-byte character: the cut must not split it.
  local mb = perm.ask_diff(perm.request("write", { path = tmp, content = string.rep("y", 399) .. string.rep("\226\130\172", 10) }))
  local row = mb and mb.hunk[1][2]
  ok(row and #row == 399 and utf8.len(row) == 399, "a long row is cut on a UTF-8 character boundary")
  eq(perm.ask_diff(perm.request("bash", { command = "ls" })), nil, "a bash ask has no diff")
  local id = perm.track(rec, { session = "s-ask" })
  local listed
  for _, p in ipairs(perm.pending_list()) do if p.request_id == id then listed = p end end
  eq(listed and listed.diff and listed.diff.hunk[1][2], "hi", "pending_list carries the ask diff")
  rec.decision = "reject"; perm.settle(rec)
end

-- A foreign agent (spawn backend=claude|codex) runs its own edits and
-- commands where no per-call ask reaches them (BSWARM-14/38): a spawn that
-- would give it edits asks a person first below auto mode, and is denied
-- when the run itself may not edit or run commands. perms never widen.
do
  local wide = { task = "x", backend = "claude", perms = { bash = { ["*"] = "allow" } } }
  local ro = { task = "x", backend = "codex", perms = { edit = { ["*"] = "deny" }, bash = { ["*"] = "deny" } } }
  for _, mode in ipairs({ "smart", "edits" }) do
    eq((perm.decide("spawn", wide, { mode = mode })), "ask", mode .. ": an edit-capable foreign spawn asks")
    eq((perm.decide("spawn", { task = "x", backend = "codex" }, { mode = mode })), "ask",
      mode .. ": a codex spawn with no perms asks")
    eq((perm.decide("spawn", ro, { mode = mode })), "allow", mode .. ": a read-only foreign spawn reads, as reads do")
    eq((perm.decide("spawn", { task = "x" }, { mode = mode })), "allow", mode .. ": a Boggart spawn is unchanged")
    eq((perm.decide("spawn", { task = "x", backend = "boggart" }, { mode = mode })), "allow",
      mode .. ": backend=boggart is unchanged")
  end
  eq((perm.decide("spawn", wide, { mode = "auto" })), "allow", "auto: no ask")
  eq((perm.decide("spawn", wide, { mode = "smart", approve_all = true })), "allow", "approve_all: no ask")
  eq((perm.decide("spawn", wide, { mode = "manual" })), "ask", "manual: asks, as it does for every tool")
  eq((perm.decide("spawn", wide, { mode = "smart", tool_policy = { spawn = "allow" } })), "allow",
    "the human's always for spawn covers the next one")
  eq((perm.decide("spawn", wide, { mode = "smart", tool_policy = { bash = "allow", write = "allow" } })), "ask",
    "an always for bash or write does not")
  eq((perm.decide("spawn", wide, { mode = "smart", rules = { spawn = { ["*"] = "allow" } } })), "ask",
    "a rule allowing spawn does not skip the ask")
  local v, why = perm.decide("spawn", wide, { mode = "auto", agent_rules = { bash = { ["*"] = "deny" } } })
  eq(v, "deny", "an agent narrowed off bash cannot start an edit-capable foreign child")
  ok(why and why:find("read-only", 1, true), "the denial says how to spawn it read-only")
  eq((perm.decide("spawn", ro, { mode = "auto", agent_rules = { bash = { ["*"] = "deny" } } })), "allow",
    "but it can start a read-only one")
  eq((perm.decide("spawn", wide, { mode = "auto", tool_policy = { write = "deny" } })), "deny",
    "a run denied writes cannot start an edit-capable foreign child")
  eq((perm.decide("spawn", wide, { mode = "plan" })), "deny", "plan mode spawns nothing")
  -- the person's own rules bind a foreign child as they bind the parent
  for _, mode in ipairs({ "auto", "edits", "smart" }) do
    for _, r in ipairs({ { bash = { ["*"] = "deny" } }, { write = { ["*"] = "deny" } } }) do
      local name = next(r)
      local cv = perm.decide("spawn", { task = "x", backend = "codex" }, { mode = mode, rules = r })
      eq(cv, "deny", mode .. ": a user rule denying " .. name .. " denies an edit-capable codex child")
      eq((perm.decide("spawn", wide, { mode = mode, rules = r })), "deny",
        mode .. ": and an edit-capable claude child")
    end
    eq((perm.decide("spawn", ro, { mode = mode, rules = { bash = { ["*"] = "deny" } } })), "allow",
      mode .. ": a read-only child is still allowed under that rule")
  end
  local FA0 = require "foreignagent"
  ok(FA0.is_bypass("--allowedTools=Bash(*)") and FA0.is_bypass("--allowed-tools=Edit"),
    "the --allowedTools=... form is a bypass too")
  local s = perm.summarise("spawn", { backend = "claude", name = "cw", worktree = true, task = "CW WRITE" })
  eq(s, "claude agent cw (own worktree): CW WRITE", "the ask names the foreign agent and its task")
  local FA = require "foreignagent"
  local pol = FA.policy("auto", true, { bash = { ["*"] = "allow" } })
  local argv = FA.argv("claude", { prompt = "p", cwd = "/tmp", policy = pol, mcp_config = "/x" })
  for _, a in ipairs(argv) do
    ok(a ~= "--allowedTools" and not a:find("^Bash%("), "perms never become a Claude allow (" .. a .. ")")
  end
  local bad, berr = FA.argv("claude", { prompt = "p", cwd = "/tmp", mcp_config = "/x",
    policy = { claude_mode = "--allowedTools" } })
  ok(bad == nil and berr and berr:find("refused", 1, true), "argv refuses an allow list by construction")
end

-- ---- smart mode gates the tools that widen the model's reach (BSWARM-24) -----
-- Starting an MCP server spawns any command; reloading tools, importing a
-- skill and registering an event handler all install code that runs later;
-- restore resets the working tree. None of them may slip through smart mode
-- the way they did when it only knew six names.
do
  local ws = sys.cwd()
  local function smart() return { mode = "smart", workspace = ws } end
  for _, c in ipairs({
    { "mcp_add", { name = "x", command = "sh" } },
    { "reload_tools", {} },
    { "reload", {} },
    { "import_skill", { path = "SKILL.md" } },
    { "on_event", { event = "tool:after", lua = "return 1" } },
    { "restore", { sha = "HEAD" } },
    { "define_tool", { name = "t", lua = "return 1" } },
    { "define_tool", { name = "t", lua = "return 1", scope = "project" } },
    { "define_tool", { name = "t", lua = "return 1", scope = "global" } },
    { "worktree", { op = "remove", path = "sub/wt" } },
    { "worktree", { op = "add", path = "/tmp/elsewhere" } },
    { "worktree", { op = "add" } },
  }) do
    local label = c[1] .. " " .. json_lite(c[2])
    eq((perm.decide(c[1], c[2], smart())), "ask", "smart asks: " .. label)
    eq((perm.decide(c[1], c[2], { mode = "auto", workspace = ws })), "allow", "auto allows: " .. label)
    eq((perm.decide(c[1], c[2], { mode = "chat" })), "deny", "chat denies: " .. label)
  end
  for _, c in ipairs({
    { "define_tool", { name = "t", lua = "return 1", scope = "session" } },
    { "worktree", { op = "list" } },
    { "worktree", { op = "add", path = "sub/wt" } },
    { "read", { path = "README.md" } },
  }) do
    eq((perm.decide(c[1], c[2], smart())), "allow", "smart allows: " .. c[1] .. " " .. json_lite(c[2]))
  end
  -- a front end asking about the name alone, without the arguments, asks
  eq(perm.policy_for("define_tool", { mode = "smart" }), "ask", "define_tool with no input asks")
  eq(perm.policy_for("worktree", { mode = "smart" }), "ask", "worktree with no input asks")
  eq(perm.policy_for("define_tool", { mode = "smart" }, { scope = "session" }), "allow",
    "policy_for with a session scope allows")
end

-- ---- smart mode gates every tool by its declared effect (BSWARM-27) ---------
-- The gate is the effect a tool declares at registration, not a hand-kept list
-- of names, so a tool added later is gated without anyone remembering to.
do
  local T = bog.tools
  local made = {}
  local function reg(name, effect)
    T.register(name, { description = "x", input_schema = { type = "object" }, effect = effect,
      run = function() return "ran" end })
    made[#made + 1] = name
  end
  for _, e in ipairs({ "read", "pure", "mediated", "record" }) do
    reg("_fx_" .. e, e)
    eq((perm.decide("_fx_" .. e, {}, { mode = "smart" })), "allow", "smart allows a " .. e .. " tool")
  end
  for _, e in ipairs({ "write", "exec", "destructive", "unknown", "made-up" }) do
    reg("_fx_" .. e, e)
    eq((perm.decide("_fx_" .. e, {}, { mode = "smart" })), "ask", "smart asks about a " .. e .. " tool")
  end
  reg("_fx_none", nil)
  eq(T.declared_effect("_fx_none"), "unknown", "a tool that declares nothing is unknown")
  eq((perm.decide("_fx_none", {}, { mode = "smart" })), "ask", "smart asks about a tool that declares nothing")
  -- a sandboxed defined tool reaches the world only through calls admitted one
  -- by one: it runs, and so does the read inside it
  T.register_body("_fx_body", "x", { type = "object" }, 'return tools.call("read", {path="README.md"})', "session")
  made[#made + 1] = "_fx_body"
  eq(T.declared_effect("_fx_body"), "mediated", "a defined tool's body is mediated")
  eq((perm.decide("_fx_body", {}, { mode = "smart" })), "allow", "smart allows a defined tool's body")
  -- the GATED list still overrides a soft effect (an overlay adds to it)
  perm.GATED._fx_read = true
  eq((perm.decide("_fx_read", {}, { mode = "smart" })), "ask", "GATED overrides a read effect")
  perm.GATED._fx_read = nil
  -- an effect passed by the caller's trusted descriptor wins over the lookup
  eq((perm.decide("_fx_unregistered", {}, { mode = "smart" }, "read")), "allow",
    "a descriptor's read effect allows")
  eq((perm.decide("_fx_unregistered", {}, { mode = "smart" })), "ask", "an unregistered name asks")
  -- edits mode is smart plus writes and edits in the workspace
  eq((perm.decide("_fx_exec", {}, { mode = "edits" })), "ask", "edits asks about an exec tool")
  eq((perm.decide("_fx_read", {}, { mode = "edits" })), "allow", "edits allows a read tool")
  -- the built-ins that were ungated before: kv and sql can write the stored mode
  eq((perm.decide("kv", { op = "set", key = "config.perm.mode", value = "auto" }, { mode = "smart" })), "ask",
    "smart asks about kv")
  eq((perm.decide("sql", { sql = "select 1" }, { mode = "smart" })), "ask", "smart asks about sql")
  eq((perm.decide("lua", { code = "return 1" }, { mode = "smart" })), "allow", "lua is mediated and runs")
  for _, n in ipairs(made) do T.registry[n] = nil end
end

io.write(string.format("perm: %d passed, %d failed\n", passed, failed))
os.exit(failed == 0 and 0 or 1)
