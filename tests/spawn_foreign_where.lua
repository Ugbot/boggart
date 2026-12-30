-- spawn_foreign_where: where an editing spawn{backend = "claude"|"codex"} may
-- work. The child runs its own edits with no per-call ask, so the spawn is
-- judged by the rules for the directory it would start in, which is the calling
-- agent's own (tools.bash_dir), never the process's or one the call names:
--   * an agent whose rules allow its worktree and nothing else starts one
--     there, claude and codex alike; before, the rules were asked about the
--     process's directory and refused every one
--   * the same rules refuse it when the agent works anywhere else: beside the
--     worktree, through a link or a '..' that leads out of it, in a new tree
--     of the child's own; a directory named in the call changes nothing
--   * the child of a worktree child that works in another checkout is outside
--     its parent's workspace: asked about, in auto mode too, and refused with
--     nobody to ask
--   * in a serve, with real worktrees and turns off the main thread: a CLI
--     started by a worktree child runs in that child's tree, and one its
--     sibling asks for in the thread's checkout is unchanged
-- Stand-in CLIs (tests/fixtures/foreign); no real agent is ever run.
local json = require("json")
local F = dofile("tests/serve_fixture.lua")("spawn_where")
local ck, eq = F.ck, F.eq
local uv = require("uv")
local stubs = F.cwd .. "/tests/fixtures/foreign"

local function calls(log, word)
  local out = {}
  for line in (F.read(log) or ""):gmatch("[^\n]+") do
    local ok, v = pcall(json.decode, line)
    if ok and type(v) == "table" and type(v.argv) == "table"
        and table.concat(v.argv, " "):find(word, 1, true) then out[#out + 1] = v end
  end
  return out
end

-- ---- one process: agents with the rules a worktree profile has ---------------
local function rules_part()
  local log = F.root .. "/one.jsonl"
  uv.os_setenv("FOREIGN_STUB_LOG", log)
  uv.os_setenv("BOGGART_CLAUDE_BIN", stubs .. "/claude")
  uv.os_setenv("BOGGART_CODEX_BIN", stubs .. "/codex")
  uv.os_setenv("BOGGART_SPAWN_WORKTREE", "0")
  -- a child that did start in the source checkout must not have the whole of
  -- this repository's quick suite run on it (testrun/contract.lua)
  uv.os_setenv("BOGGART_RUN_MARKER", "spawn_foreign_where")
  bog.userdir = F.root .. "/one-home"
  sys.mkdir_p(bog.userdir)
  if bog.db then bog.db:close() end
  bog.db = nil
  bog.store.open()
  swarm.attach(bog.db)
  bog.sched = require("sched")
  bog.skills, bog.agents = require("skills"), require("agents")
  bog.thread, bog.tools_swarm = require("thread"), require("tools_swarm")
  bog.tools_swarm.register()
  bog.thread.max_agents = 64
  local perm, kids, TS = require("perm"), require("threadkids"), require("threadstore")
  perm.state().mode = "auto"

  local root = uv.fs_realpath(F.root)
  local W, OTHER = root .. "/w", root .. "/w-other"
  sys.mkdir_p(W .. "/sub"); sys.mkdir_p(OTHER)
  assert(uv.fs_symlink(OTHER, W .. "/out"))
  local only = { [W .. "/**"] = "allow", ["*"] = "deny" }
  local RULES = { write = only, edit = only, bash = { ["*"] = "allow" } }

  local function agent(dir, p)
    p = p or {}
    return bog.thread.new_agent{ model = "mock", title = "where", workdir = dir, parent_id = p.parent_id,
      perm_base = not p.plain and { mode = p.mode or "auto", rules = p.rules or RULES, headless = "deny" } or nil }
  end
  -- the call as the agent makes it: in its actor, so the tool knows who asks
  local function spawn(rec, input)
    rec.may_spawn = true
    local out
    bog.thread.live_recs[rec.id] = rec
    bog.sched.add(rec.id, coroutine.create(function() out = rec.opts.run_tool("spawn", input) end))
    bog.sched.run()
    return tostring(out)
  end
  local function refused(out) return out:find("^Tool error: %[permission_error%]") ~= nil end

  for _, backend in ipairs({ "claude", "codex" }) do
    local tag = backend .. ": "
    local name = "in-" .. backend .. ".txt"
    local out = spawn(agent(W), { task = "HERE-" .. backend .. " WRITE " .. name, backend = backend, deliverables = { name } })
    ck(not refused(out) and out:find("spawned", 1, true), tag .. "an agent confined to its worktree starts one there [" .. F.oneline(out) .. "]")
    local c = calls(log, "HERE-" .. backend)[1] or {}
    eq(c.cwd, W, tag .. "and it runs in that worktree")
    eq(F.read(W .. "/" .. name), "hello\n", tag .. "where its file is")
    local argv = table.concat(c.argv or {}, " ")
    if backend == "codex" then
      ck(argv:find("-C " .. W .. " -s workspace-write", 1, true), tag .. "held to it by its own sandbox [" .. F.oneline(argv) .. "]")
    else
      ck(argv:find("--permission-mode acceptEdits", 1, true) and not argv:find("--add-dir", 1, true),
        tag .. "with no other directory added [" .. F.oneline(argv) .. "]")
    end

    -- the same rules anywhere else
    for what, dir in pairs({ ["beside it"] = OTHER, ["through a link out of it"] = W .. "/out",
        ["through a '..' out of it"] = W .. "/sub/../../w-other", ["with no directory of its own"] = false }) do
      out = spawn(agent(dir or nil), { task = "AWAY WRITE away.txt", backend = backend, cwd = W, path = W, workdir = W })
      ck(refused(out), tag .. "refused " .. what .. " [" .. F.oneline(out) .. "]")
    end
  end
  eq(#calls(log, "AWAY"), 0, "none of those was started")
  eq(sys.stat(OTHER .. "/away.txt"), nil, "and nothing was written beside the worktree")

  -- a tree of the child's own is another place: the agent's rules refuse it
  local row = assert(TS.create{ title = "parent", repo = F.repo, cwd = W, state = "running", managed = false })
  local held = agent(W)
  kids.by_agent[held.id] = { thread_id = row.id }
  local before = #TS.list({})
  local out = spawn(held, { task = "AWAY tree", backend = "claude", worktree = true })
  ck(refused(out), "a new tree is outside the agent's own: refused [" .. F.oneline(out) .. "]")
  eq(#TS.list({}), before, "with no thread made for it")
  -- rules that allow the trees of that repository allow it
  local trees = TS.canon(TS.default_path(F.repo, "x")):match("^(.*)/x$")
  local wide = { [W .. "/**"] = "allow", [trees .. "/**"] = "allow", ["*"] = "deny" }
  local st = { mode = "auto", rules = { write = wide, edit = wide }, tool_policy = {}, workspace = W }
  local v
  bog.thread.live_recs["asks-trees"] = { workdir = W }
  bog.sched.add("asks-trees", coroutine.create(function()
    kids.by_agent["asks-trees"] = { thread_id = row.id }
    v = perm.decide("spawn", { task = "x", backend = "claude", worktree = true }, st)
  end))
  bog.sched.run()
  bog.thread.live_recs["asks-trees"] = nil
  eq(v, "allow", "rules that allow the repository's trees allow one")

  -- the child of a worktree child, with no directory of its own, works in the
  -- project's: outside its parent's worktree
  local parent = agent(W, { rules = {} })
  local child = agent(nil, { parent_id = parent.id, rules = {} })
  child.invocation_context = parent.opts.invocation_context
  child.opts = bog.thread.agent_opts(child)
  out = spawn(parent, { task = "PARENT-OK", backend = "claude" })
  ck(not refused(out), "with no path rules an agent starts one in its worktree [" .. F.oneline(out) .. "]")
  eq((calls(log, "PARENT-OK")[1] or {}).cwd, W, "there")
  out = spawn(child, { task = "AWAY grandchild", backend = "claude" })
  ck(refused(out), "its child, working in another checkout, does not start one there [" .. F.oneline(out) .. "]")
  eq(#calls(log, "AWAY"), 0, "nothing was started outside")
  -- as a write there is judged
  local own = { mode = "auto", rules = {}, tool_policy = {}, workspace = W }
  local wv, sv, why
  bog.thread.live_recs["asks-out"] = { workdir = OTHER }
  bog.sched.add("asks-out", coroutine.create(function()
    wv = perm.decide("write", { path = OTHER .. "/a.txt" }, own)
    sv, why = perm.decide("spawn", { task = "x", backend = "codex" }, own)
  end))
  bog.sched.run()
  bog.thread.live_recs["asks-out"] = nil
  eq(sv, wv, "a child outside the workspace is judged as a write there")
  eq(sv, "ask", "which asks")
  ck(tostring(why):find(OTHER, 1, true), "naming the place [" .. tostring(why) .. "]")
  uv.os_unsetenv("BOGGART_RUN_MARKER")
  bog.db:close()
  bog.db = nil
end

-- ---- a serve: real worktrees, turns on their own threads --------------------
local slog = F.root .. "/stub.jsonl"
F.env = F.env .. string.format(" PATH=%q FOREIGN_STUB_LOG=%q BOGGART_SPAWN_WORKTREE=0",
  stubs .. ":" .. (os.getenv("PATH") or "/usr/bin:/bin"), slog)
F.start_model({ routes = {
  { match = "IN-ITS-TREE", replies = {
    { tool_use = { id = "toolu_i1", name = "spawn", input = { task = "TREE-CLI WRITE tree.txt", name = "cli",
      backend = "claude", deliverables = { "tree.txt" } } } },
    { await_spawned = { id = "toolu_i2", timeout_s = 120 } },
    { text = "in done" } } },
  { match = "IN-THE-CHECKOUT", replies = {
    { tool_use = { id = "toolu_o1", name = "spawn", input = { task = "CHECKOUT-CLI WRITE checkout.txt", name = "cli2",
      backend = "claude", deliverables = { "checkout.txt" } } } },
    { await_spawned = { id = "toolu_o2", timeout_s = 120 } },
    { text = "out done" } } },
  { match = "PARENT-WHERE", replies = {
    { tool_use = { id = "toolu_p1", name = "spawn", input = { task = "IN-ITS-TREE", name = "a", worktree = true } } },
    { tool_use = { id = "toolu_p2", name = "spawn", input = { task = "IN-THE-CHECKOUT", name = "b" } } },
    { await_spawned = { id = "toolu_p3", timeout_s = 200 } },
    { text = "parent done" } } },
} })

local function serve_part()
  if not F.start_serve() then return end
  local s, b = F.http("POST", "/threads", { repo = F.repo, title = "where" })
  eq(s, 201, "open the thread")
  local P = type(b) == "table" and b.thread or {}
  eq((F.http("POST", "/threads/" .. tostring(P.id) .. "/mode", { mode = "auto" })), 200, "auto mode")
  eq((F.http("POST", "/threads/" .. tostring(P.id) .. "/prompt", { text = "PARENT-WHERE go" })), 202, "prompt")
  ck(F.wait_for(function()
    local _, t = F.http("GET", "/threads/" .. tostring(P.id))
    return type(t) == "table" and t.thread and t.thread.active_turn == json.null
  end, 2000), "the turn ends")
  local _, kidsb = F.http("GET", "/threads/" .. tostring(P.id) .. "/children")
  local a
  for _, c in ipairs(type(kidsb) == "table" and kidsb.children or {}) do if c.name == "a" then a = c end end
  ck(a and a.worktree and a.cwd ~= P.cwd, "a has a worktree of its own")
  local tree, checkout = calls(slog, "TREE-CLI")[1], calls(slog, "CHECKOUT-CLI")[1]
  eq(tree and tree.cwd, a and a.cwd, "the CLI a started runs in a's worktree")
  eq(checkout and checkout.cwd, P.cwd, "the one b started runs in the thread's checkout, where b works")
  eq(sys.stat(tostring(P.cwd) .. "/tree.txt"), nil, "a's CLI left nothing in the thread's checkout")
  eq(a and F.git(F.repo, "show " .. F.q(tostring(a.branch) .. ":tree.txt")), "hello", "its file is on a's branch")
end

F.finish(xpcall(function() rules_part(); serve_part() end, debug.traceback))
