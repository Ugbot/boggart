-- tests/perm_base.lua -- a per-agent base permission state (BSWARM-21).
--
-- thread.new_agent{ perm_base = { mode, rules, headless, tool_policy } } runs one
-- agent under a fixed profile of its own instead of the shared global state, so
-- an embedder can run an unattended agent without changing what every other
-- agent and console session runs under. The global state must neither widen it
-- (an "auto" session, an "always allow") nor be decisive for it (a "smart"
-- session asking about a write the profile allows). Its sub-agents inherit the
-- profile and may only narrow it.
--
-- Fully offline: every model call goes through a scripted transport.
-- Run: boggart --eval tests/perm_base.lua
local fails, passes = 0, 0
local function ck(cond, msg)
  if cond then passes = passes + 1
  else fails = fails + 1; io.write("  FAIL: ", msg, "\n") end
end

bog.userdir = os.tmpname() .. "_boggart_perm_base_test"
sys.mkdir_p(bog.userdir)
if bog.db then bog.db:close() end
bog.db = nil
bog.store.open()
swarm.attach(bog.db)

bog.sched = require("sched")
bog.skills = require("skills")
bog.agents = require("agents")
bog.thread = require("thread")
bog.tools_swarm = require("tools_swarm")
bog.tools_swarm.register()
bog.thread.max_agents = 64 -- every case below builds agents; none are reaped
if bog.dispatch and bog.dispatch.set_enabled then pcall(bog.dispatch.set_enabled, false) end

local perm = require("perm")

-- The workspace: under the temp dir, and NOT the process cwd (ctest runs from
-- the source tree), so the outside-the-workspace guard is in play.
-- Rules match the canonical path the write capability resolves (realpath:
-- macOS's temp dir is a symlink into /private), so the workspace is canonical.
local function canon(p) return require("uv").fs_realpath(p) or p end
local base_dir = sys.tmpdir() .. "/bswarm21-" .. tostring(sys.pid and sys.pid() or os.time())
sys.mkdir_p(base_dir .. "/w"); sys.mkdir_p(base_dir .. "/w-other")
base_dir = canon(base_dir)
local W = base_dir .. "/w"
local OTHER = W .. "-other"
-- A path outside both, unique so a regression cannot clobber anything.
local TMPX = sys.tmpdir() .. "/bswarm21-x-" .. tostring(sys.pid and sys.pid() or os.time())
local cwd = (sys.cwd and sys.cwd()) or "."
ck(W:sub(1, #cwd) ~= cwd, "the process cwd is outside W")

local function denied(out)
  return type(out) == "string" and out:find("^Tool error: %[permission_error%]") ~= nil
end
local function exists(p) return sys.stat(p) == "file" end

-- The global state the rest of the process (the human's session) runs under.
local G = perm.state()
local function set_global(mode, approve_all)
  G.mode, G.approve_all = mode, approve_all
end

-- Agents are created by the embedder (no ambient invocation context).
local function agent(p)
  p = p or {}
  p.model = p.model or "mock"
  p.title = p.title or "perm_base"
  return bog.thread.new_agent(p)
end
local function write(rec, path)
  return rec.opts.run_tool("write", { path = path, content = "x" })
end

-- A human approver that says yes to everything: a profile agent is
-- unattended, so it must not be routed to it.
local real_approve = bog.approve
bog.approve = function() return true end

-- ---- 1. a global "auto" + "always allow" does not widen a profile ---------
do
  set_global("auto", true)
  local based = agent{ perm_base = { mode = "smart", headless = "deny" } }
  local plain = agent{}
  local out = write(based, W .. "/one.txt")
  ck(denied(out), "auto+approve_all global: perm_base{smart,deny} agent is refused write (got "
    .. tostring(out) .. ")")
  ck(not exists(W .. "/one.txt"), "...and nothing was written")
  ck(out:find("outside the workspace", 1, true), "...and the refusal says why (got " .. tostring(out) .. ")")
  local out2 = write(plain, W .. "/two.txt")
  ck(not denied(out2) and exists(W .. "/two.txt"),
    "a sibling without perm_base runs under the global state and may write (got " .. tostring(out2) .. ")")
  ck(based.perm_base and based.perm_base.mode == "smart", "the profile is stored on the record")
  ck(G.mode == "auto" and G.approve_all == true, "creating a profile agent does not touch the global state")
end

-- ---- 2. a rule profile allows its workspace and nothing else --------------
local RULES = { write = { [W .. "/**"] = "allow", ["*"] = "deny" } }
for _, g in ipairs({ { "auto", true }, { "smart", false }, { "manual", false } }) do
  set_global(g[1], g[2])
  local tag = "global " .. g[1] .. ": "
  local based = agent{ perm_base = { rules = RULES, headless = "deny" } }
  local target = W .. "/a-" .. g[1] .. ".txt"
  local out = write(based, target)
  ck(not denied(out) and exists(target), tag .. "perm_base rules allow write to <W>/a.txt (got " .. tostring(out) .. ")")
  local out2 = write(based, OTHER .. "/a.txt")
  ck(denied(out2) and not exists(OTHER .. "/a.txt"), tag .. "refuses <W>-other/a.txt (got " .. tostring(out2) .. ")")
  local out3 = write(based, TMPX)
  ck(denied(out3) and not exists(TMPX), tag .. "refuses /tmp/x (got " .. tostring(out3) .. ")")
end

-- ---- 3. the global rules still bind: the floor only narrows --------------
do
  set_global("auto", true)
  local saved = perm.rules
  perm.rules = { write = { [W .. "/blocked.txt"] = "deny" } }
  local based = agent{ perm_base = { rules = RULES, headless = "deny" } }
  local out = write(based, W .. "/blocked.txt")
  ck(denied(out) and not exists(W .. "/blocked.txt"),
    "a global deny rule still refuses a profile agent (got " .. tostring(out) .. ")")
  local tp = G.tool_policy
  G.tool_policy = { write = "deny" }
  local out2 = write(based, W .. "/tp.txt")
  ck(denied(out2), "a global tool_policy deny still refuses a profile agent")
  G.tool_policy = tp
  perm.rules = saved
end

-- ---- 4. a profile is hermetic: missing keys are defaults, not global ----
do
  set_global("auto", true)
  local based = agent{ perm_base = { rules = RULES } }
  ck(based.perm_base.headless == nil, "the caller's table is not mutated")
  -- no headless given: unattended asks fail closed even with an approver around
  local out = write(based, W .. "/../outside-ws.txt")
  ck(denied(out), "a profile with no headless key denies asks (got " .. tostring(out) .. ")")
  local chat = agent{ perm_base = { mode = "chat" } }
  ck(denied(chat.opts.run_tool("read", { path = W .. "/two.txt" })), "perm_base{chat} refuses every tool")
end

-- ---- 5. a child spawned through the spawn tool inherits the profile ------
do
  set_global("auto", true)
  local script, results = {}, {}
  local function tool_use(id, name, input)
    return { role = "assistant", stop = "tool_use",
             content = { { type = "tool_use", id = id, name = name, input = input } },
             usage = { output_tokens = 1 } }
  end
  local function scripted(id)
    return function(_, sink)
      local q = script[id]
      local reply = q and table.remove(q, 1)
      if reply then return reply, reply.stop end
      if sink then sink("done") end
      return { role = "assistant", content = { { type = "text", text = "done" } },
               usage = { output_tokens = 1 } }, "end_turn"
    end
  end
  local real_opts = bog.thread.agent_opts
  bog.thread.agent_opts = function(rec)
    local o = real_opts(rec)
    o.stream = scripted(rec.id)
    local run = o.run_tool
    o.run_tool = function(name, input)
      local r = run(name, input)
      results[rec.id] = results[rec.id] or {}
      table.insert(results[rec.id], { name = name, input = input, out = r })
      return r
    end
    return o
  end
  local spawned = {}
  local real_spawn = bog.thread.spawn
  bog.thread.spawn = function(p)
    local id = real_spawn(p)
    spawned[#spawned + 1] = id
    return id
  end

  local parent = agent{ perm_base = { rules = RULES, headless = "deny" } }
  parent.may_spawn = true
  script[parent.id] = { tool_use("p1", "spawn", { task = "write the scratch file" }) }
  -- The child is created inside the spawn tool, so its id is not known yet:
  -- script the next id the store will hand out by scripting on first use.
  local child_plan = {
    tool_use("c1", "write", { path = TMPX, content = "x" }),
    tool_use("c2", "write", { path = W .. "/child.txt", content = "x" }),
  }
  local real_new = bog.thread.new_agent
  local child_rec
  bog.thread.new_agent = function(p)
    local rec = real_new(p)
    if p.parent_id == parent.id and not child_rec then
      script[rec.id] = child_plan
      child_rec = rec
    end
    return rec
  end

  -- The parent runs as an actor (as an embedder's agent does), so the spawn
  -- tool knows who is spawning (sched.current()).
  local stop
  bog.sched.add(parent.id, coroutine.create(function()
    local _
    _, stop = bog.api.run_on(parent.session, "delegate", nil, parent.opts)
  end))
  bog.sched.run()
  ck(stop == "end_turn", "parent turn completed (stop=" .. tostring(stop) .. ")")
  local pr = results[parent.id] and results[parent.id][1]
  ck(#spawned == 1, "parent spawned one child through the spawn tool (got " .. tostring(pr and pr.out) .. ")")
  bog.sched.run()
  local cid = spawned[1]
  local crec_results = results[cid] or {}
  local w1, w2
  for _, r in ipairs(crec_results) do
    if r.name == "write" and r.input.path == TMPX then w1 = r.out end
    if r.name == "write" and r.input.path == W .. "/child.txt" then w2 = r.out end
  end
  ck(child_rec and child_rec.perm_base and child_rec.perm_base ~= parent.perm_base
     and child_rec.perm_base.headless == "deny", "the spawned child carries a copy of the parent's perm_base")
  ck(denied(w1) and not exists(TMPX), "child of a profile agent is refused write to /tmp/x (got " .. tostring(w1) .. ")")
  ck(not denied(w2) and exists(W .. "/child.txt"), "...and keeps what the profile allows (got " .. tostring(w2) .. ")")

  -- A trusted caller may hand a child a profile of its own: it only narrows.
  local narrow = real_new{ model = "mock", title = "narrow", parent_id = parent.id,
    perm_base = { mode = "auto", rules = { write = { [W .. "/n/**"] = "allow", ["*"] = "deny" } } } }
  local nb = narrow.perm_base or {}
  ck(nb.rules and nb.rules.write and nb.rules.write[W .. "/**"] == "allow" and nb.mode == nil,
    "a child's base is the parent's base, not its own")
  sys.mkdir_p(W .. "/n")
  ck(denied(narrow.opts.run_tool("write", { path = W .. "/wide.txt", content = "x" })),
    "a child-supplied perm_base narrows: <W>/wide.txt refused")
  ck(not denied(narrow.opts.run_tool("write", { path = W .. "/n/ok.txt", content = "x" })),
    "...and what both allow is still allowed")
  ck(denied(narrow.opts.run_tool("write", { path = TMPX, content = "x" })),
    "...and its mode=auto does not widen the parent's profile (/tmp/x refused)")

  bog.thread.new_agent = real_new
  bog.thread.spawn = real_spawn
  bog.thread.agent_opts = real_opts
end

-- ---- 6. a session's own agent can be pinned the same way -----------------
do
  set_global("auto", true)
  local sess = { id = bog.store.thread_create{ title = "pinned", model = "mock", status = "running" },
                 model = "mock", messages = {}, max_tokens = 1000,
                 perm_base = { rules = RULES, headless = "deny" } }
  local rec = bog.thread.session_agent(sess, {})
  ck(denied(write(rec, TMPX)) and not exists(TMPX), "a pinned session agent is refused /tmp/x under global auto")
  local ok_path = W .. "/sess.txt"
  ck(not denied(write(rec, ok_path)) and exists(ok_path), "...and may write inside its rules")
end

-- ---- nested: a profile agent created inside another agent's call context ---
-- The enclosing (non-based) context carries the human approver; the profile
-- agent's own headless="deny" must still answer its asks (docs/policy.md).
do
  set_global("smart", false)
  local invoke = require("invoke")
  local plain = agent{}
  local inner
  invoke.with_context(plain.opts.invocation_context, function()
    inner = agent{ perm_base = { mode = "smart", headless = "deny" } }
  end)
  local asked = 0
  local prev = bog.approve
  bog.approve = function() asked = asked + 1; return true end
  local out = write(inner, W .. "/nested.txt")
  bog.approve = prev
  ck(denied(out) and not exists(W .. "/nested.txt"),
    "nested perm_base{smart,deny} agent is refused even with an ancestor approver (got " .. tostring(out) .. ")")
  ck(asked == 0, "the ancestor's approver was not consulted (calls=" .. asked .. ")")
end

bog.approve = real_approve
set_global("smart", false)

-- ---- 7. a mode nobody knows never runs looser than it was meant ---------------
-- "manul" for "manual" used to run as smart, without a word. Asked for on the
-- command line, in the environment or in a repository's or the user's
-- settings it stops the run (exit 2) and the modes are named; one that got
-- into the store lets a person in, in the strictest mode, and says so.
local NAMES = "auto|edits|smart|manual|chat"
do
  local st = { mode = "manul", approve_all = true, tool_policy = { read = "allow" }, rules = {} }
  ck(perm.policy_for("read", st) == "deny", "a state in an unknown mode allows nothing, not even what is listed")
  local v, why = perm.decide("read", { path = W .. "/a" }, st)
  ck(v == "deny" and tostring(why):find(NAMES, 1, true), "and the refusal names the modes: " .. tostring(why))
  local okn, err = pcall(bog.thread.new_agent, { title = "typo", perm_base = { mode = "manul" } })
  ck(not okn and tostring(err):find(NAMES, 1, true), "an agent profile in an unknown mode is refused: " .. tostring(err))
  okn, err = pcall(bog.thread.new_agent, { title = "typo", perm_base = { mode = false } })
  ck(not okn and tostring(err):find(NAMES, 1, true), "and one whose mode is no text at all: " .. tostring(err))

  local TM, C = require("threadmode"), require("threadconfig")
  ck(TM.effective({ id = "t_x", meta = { perm_mode = "manul" } }) == "chat",
    "a thread row in a mode this build does not know runs in chat, not in the process's mode")
  ck(TM.effective({ id = "t_x", meta = {} }) == perm.state().mode, "a row without one follows the process")
  local repo = base_dir .. "/repo"
  sys.mkdir_p(repo .. "/.boggart")
  local function project(s)
    local f = assert(io.open(repo .. "/.boggart/project.json", "w")); f:write(s); f:close()
  end
  for _, c in ipairs({ { '{"perm_mode":"manul"}', true }, { '{"thread":{"perm_mode":"manul"}}', true },
    { '{"thread":{"perm_mode":7}}', true }, { '{"thread":{"perm_mode":"plan"}}', true },
    { '{"thread":{"perm_mode":null}}', false }, { '{"thread":{"perm_mode":"chat"}}', false },
    { '{"thread":{"perm_mode":"chat"},"perm_mode":"manul"}', false }, { '{}', false } }) do
    project(c[1])
    local p = C.mode_problem(repo)
    ck((p ~= nil) == c[2], c[1] .. ": " .. tostring(p))
    ck(p == nil or (p:find("project.json", 1, true) and p:find(NAMES, 1, true)), "the file and the modes are named: " .. tostring(p))
  end
  project('{"perm_mode":"ma\\u001b[2Jnul"}')
  ck(not C.mode_problem(repo):find("%c"), "a repository's text drives no terminal")
  project("{}")
  bog.store.kv_set("config.thread.perm_mode", "manul")
  local p = C.mode_problem(repo)
  ck(p and p:find("thread.perm_mode", 1, true) and p:find(NAMES, 1, true), "the user's own default is judged too: " .. tostring(p))
  bog.store.kv_del("config.thread.perm_mode")
end

-- the program itself
local bin = require("uv").exepath()
if package.config:sub(1, 1) == "/" and bin then
  local function q(s) return "'" .. tostring(s):gsub("'", "'\\''") .. "'" end
  local home = base_dir .. "/home"
  sys.mkdir_p(home)
  local function run(env, args, input)
    local p = io.popen(string.format("cd %s && printf %%s %s | env -u BOGGART_PERM_MODE -u ANTHROPIC_API_KEY "
      .. "HOME=%s BOGGART_HOME=%s NO_COLOR=1 %s %s %s 2>&1; echo \"EXIT=$?\"",
      q(W), q(input or ""), q(home), q(home .. "/bh"), env or "", q(bin), args), "r")
    local out = p:read("a"); p:close()
    return out, tonumber(out:match("EXIT=(%d+)%s*$"))
  end
  local function refused(env, args, from, input)
    local out, code = run(env, args, input)
    ck(code == 2, (env or "") .. " " .. args .. ": exit 2, got " .. tostring(code) .. ": " .. out)
    ck(out:find(from, 1, true) and out:find(NAMES, 1, true), args .. " says where and which modes there are: " .. out)
  end
  local E = "BOGGART_PERM_MODE=manul"
  for _, args in ipairs({ "-p hi", "--headless", "swarm 'do it'", "serve --port 0", "" }) do
    refused(E, args, "BOGGART_PERM_MODE", "hi")
    refused(nil, args .. " --perm manul", "--perm", "hi")
  end
  -- these read their own words: the variable is theirs, and no flag is passed over
  for _, args in ipairs({ "mcp", "thread list", "acp" }) do
    refused(E, args, "BOGGART_PERM_MODE")
    local out, code = run(nil, args .. " --perm chat")
    ck(code == 2, args .. " knows no --perm and says so (" .. tostring(code) .. ": " .. out .. ")")
  end
  refused("BOGGART_PERM_MODE=plan", "-p hi", "BOGGART_PERM_MODE")
  refused(nil, "-p hi --perm ''", "--perm")
  refused(E, "-p hi --output-format json", "BOGGART_PERM_MODE")
  local out, code = run("BOGGART_PERM_MODE=chat", "mcp")
  ck(code == 0, "a mode there is: `mcp` runs until its input ends (" .. tostring(code) .. ": " .. out .. ")")
  out, code = run(E, "--perm chat", "/mode\n/exit\n")
  ck(code == 0 and out:find("mode: chat", 1, true), "a flag beats the variable (" .. tostring(code) .. ": " .. out .. ")")

  -- what the store holds
  local function lua(src)
    local f = assert(io.open(base_dir .. "/x.lua", "w")); f:write(src); f:close()
    local o = run(nil, "--eval " .. q(base_dir .. "/x.lua"))
    return o
  end
  lua("bog.store.kv_set('config.perm.mode', 'manul')")
  refused(nil, "-p hi", "config.perm.mode")
  refused(nil, "serve --port 0", "config.perm.mode")
  out, code = run("BOGGART_PERM_MODE=smart", "mcp")
  ck(code == 0, "a run that is told its mode does not need the saved one (" .. tostring(code) .. ": " .. out .. ")")
  out, code = run(nil, "", "/mode\n/exit\n")
  ck(code == 0 and out:find("mode: chat", 1, true), "a person gets in, in the strictest mode: " .. out)
  ck(out:find("config.perm.mode", 1, true) and out:find(NAMES, 1, true) and out:find("/mode", 1, true),
    "and is told why and how to change it: " .. out)
  out, code = run(nil, "", "/mode manual\n/exit\n")
  ck(lua("io.write('M=', bog.store.kv_get('config.perm.mode'))"):find("M=manual", 1, true), "picking a mode mends the store")
  out = run(nil, "", "/mode\n/exit\n")
  ck(out:find("mode: manual", 1, true) and not out:find("config.perm.mode", 1, true), "and the next start has nothing to say: " .. out)
  out = run(nil, "--perm chat", "/mode\n/exit\n")
  ck(out:find("mode: chat", 1, true), "--perm applies to a session as well: " .. out)
  ck(lua("io.write('M=', bog.store.kv_get('config.perm.mode'))"):find("M=manual", 1, true), "and is not saved")
  lua("bog.store.kv_del('config.perm.mode')")

  -- a repository's project.json
  local R = base_dir .. "/proj"
  sys.mkdir_p(R .. "/.boggart")
  local f = assert(io.open(R .. "/.boggart/project.json", "w")); f:write('{"thread":{"perm_mode":"manul"}}'); f:close()
  os.execute(string.format("cd %s && git init -q . && git -c user.name=t -c user.email=t@example.invalid "
    .. "-c commit.gpgsign=false commit -q --allow-empty -m one", q(R)))
  refused(nil, "thread open --repo " .. q(R) .. " --title x", "project.json")
  out, code = run(nil, "thread list")
  ck(code == 0 and not out:find("t_", 1, true), "no thread was made: " .. out)
  out, code = run(nil, "thread open --repo " .. q(R) .. " --title x --mode manual")
  ck(code == 0, "a mode a person names is the thread's own (" .. tostring(code) .. ": " .. out .. ")")
  out, code = run(nil, "config explain thread.perm_mode --repo " .. q(R))
  ck(code == 0 and out:find("manul", 1, true) and out:find(NAMES, 1, true), "`config explain` says what is wrong: " .. out)
end

if bog.db then bog.db:close() end
pcall(sys.rmtree, base_dir)
pcall(sys.rmtree, bog.userdir)

if fails == 0 then
  io.write(string.format("ok  perm_base: %d checks\n", passes))
else
  io.write(string.format("FAILED: %d assertion(s), %d passed\n", fails, passes)); os.exit(1)
end
