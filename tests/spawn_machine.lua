-- spawn_machine: a child agent on another machine (BBONE-221, lua/machines.lua).
-- Two real serves with homes of their own stand in for two computers: "here",
-- where a thread's agent spawns with placement {machine = "attic"}, and
-- "attic", on a unix socket, with an older clone of the same origin.
--   * the child starts from the parent's last commit, though attic's clone
--     lacks it and the origin commit before it; its write asks a person here,
--     under the child's name, and nothing is written before the yes; the work
--     comes back as a branch here and the thread there is gone
--   * a refusal here is a refusal there; no branch is made for no change
--   * its commands run there in a sandbox at least as strict as the parent's,
--     and a serve that does not say which one it would use gets no child
--   * "always" is kept on the child's thread there and nowhere here
--   * stopping the parent stops the child, and what it had done comes back
--   * a task of a goal can name the machine: its branch is reviewed and merged
--     here like any other (BSWARM-11, lua/goaltasks.lua)
--   * what another machine cannot keep is refused before anything is sent
--   * with nobody to ask (-p) the child's calls are refused
--   * a child left behind by a serve that died is listed and recovered
local json = require("json")
local F = dofile("tests/serve_fixture.lua")("spawn_machine")
local ck, eq, q = F.ck, F.eq, F.q

local A = F.root .. "/attic"
for _, d in ipairs({ A, A .. "/home", A .. "/bh", A .. "/run" }) do sys.mkdir_p(d) end
os.execute(string.format("chmod 700 %q %q %q %q", A, A .. "/home", A .. "/bh", A .. "/run"))
local sock, clone = A .. "/run/a.sock", A .. "/src"
local hold, hold2 = F.root .. "/release", F.root .. "/release2"

local function write_call(id, path, text)
  return { tool_use = { id = id, name = "write", input = { path = path, content = text } } }
end
local function spawn_call(id, task, name, extra)
  local input = { task = task, name = name, placement = { machine = "attic" } }
  for k, v in pairs(extra or {}) do input[k] = v end
  return { tool_use = { id = id, name = "spawn", input = input } }
end
local function parent(match, task, name)
  return { match = match, replies = { spawn_call("toolu_" .. name, task, name),
    { await_spawned = { id = "toolu_w" .. name, timeout_s = 200 } }, { text = "parent of " .. name .. " done" } } }
end
F.start_model({ routes = {
  { match = "Review one task's work: far", replies = { { text = '{"accept": true, "summary": "fine"}' } } },
  { match = "C-GOAL", replies = { write_call("toolu_c8", "far.txt", "from afar\n"), { text = "child did its part" } } },
  parent("P-OK", "C-OK make a file", "ok"),
  { match = "C-OK", replies = { write_call("toolu_c1", "made.txt", "made there\n"), { text = "child wrote it" } } },
  parent("P-NO", "C-NO make a file", "no"),
  { match = "C-NO", replies = { write_call("toolu_c2", "refused.txt", "x\n"), { text = "child was refused" } } },
  parent("P-HELD", "C-HELD run it", "held"),
  { match = "C-HELD", replies = { { tool_use = { id = "toolu_ch", name = "bash", input = { command = "echo x > held.txt" } } },
    { text = "child was held" } } },
  parent("P-OLD", "C-OLD never runs", "old"),
  parent("P-ALWAYS", "C-ALWAYS make two", "always"),
  { match = "C-ALWAYS", replies = { write_call("toolu_c3", "one.txt", "1\n"), write_call("toolu_c4", "two.txt", "2\n"),
    { text = "child wrote both" } } },
  parent("P-STOP", "C-STOP write then wait", "stop"),
  { match = "C-STOP", replies = { write_call("toolu_c5", "partial.txt", "half\n"), { wait_file = hold, text = "too late" } } },
  parent("P-LOST", "C-LOST write then wait", "lost"),
  { match = "C-LOST", replies = { write_call("toolu_c6", "found.txt", "found\n"), { wait_file = hold2, text = "finished alone" } } },
  parent("P-ALONE", "C-ALONE make a file", "alone"),
  { match = "C-ALONE", replies = { write_call("toolu_c7", "alone.txt", "x\n"), { text = "child gave up" } } },
  { match = "P-GONE", replies = {
    { tool_use = { id = "toolu_g1", name = "spawn", input = { task = "t", placement = { machine = "gone" } } } },
    { await_spawned = { id = "toolu_g2", timeout_s = 60 } }, { text = "gone done" } } },
  { match = "P-BAD", replies = {
    { tool_use = { id = "toolu_b1", name = "spawn", input = { task = "t", placement = { machine = "cellar" } } } },
    spawn_call("toolu_b2", "t", "verified", { verify = { cmd = "true" } }),
    { text = "bad done" } } },
  { match = "P-RULE", replies = { spawn_call("toolu_r1", "t", "ruled"), { text = "rule done" } } },
} })

-- attic: a clone from before the last two commits here
local env_a = F.env:gsub(F.root:gsub("%p", "%%%0") .. "/home", A .. "/home"):gsub(F.root:gsub("%p", "%%%0") .. "/bh", A .. "/bh")
local apid
local function attic(method, path, body)
  local raw = F.sh(string.format("curl -s --max-time 60 --unix-socket %s -X %s -H 'content-type: application/json' %s http://localhost%s",
    q(sock), method, body and ("--data-binary " .. q(json.encode(body))) or "", q(path)))
  local okj, dec = pcall(json.decode, raw)
  return okj and dec or raw
end
local function start_attic()
  local p = io.popen(string.format("(cd %q && exec %s %q serve --socket %q --model claude-test-local >>%q 2>&1 </dev/null) & echo $!",
    A, env_a, F.bin, sock, A .. "/serve.log"), "r")
  apid = tonumber(p:read("l")); p:close()
  return ck(F.wait_for(function() return type(attic("GET", "/threads")) == "table" end),
    "attic came up [" .. F.oneline(F.read(A .. "/serve.log")) .. "]")
end
local function attic_threads() local r = attic("GET", "/threads?view=all"); return type(r) == "table" and r.threads or {} end

local function thread(id) local s, b = F.http("GET", "/threads/" .. id); return s == 200 and b.thread or {} end
local function asks(id) local s, b = F.http("GET", "/threads/" .. id .. "/approvals"); return s == 200 and b.approvals or {} end
local function begin(text, sandbox)
  local s, b = F.http("POST", "/threads", { repo = F.repo, title = text, mode = "smart", sandbox = sandbox })
  eq(s, 201, text .. ": thread opened [" .. F.oneline(json.encode(b)) .. "]")
  local id = b.thread.id
  s, b = F.http("POST", "/threads/" .. id .. "/prompt", { text = text })
  eq(s, 202, text .. ": prompt accepted")
  return id
end
local function first_ask(id) return F.wait_for(function() return asks(id)[1] end) end
local function answer(id, ask, d) return F.http("POST", "/threads/" .. id .. "/approvals/" .. ask.request_id, { decision = d }) end
local function ended(id) return F.wait_for(function() local t = thread(id).recent_turns; return t and t[#t] end) end
local function child_of(id) local _, b = F.http("GET", "/threads/" .. id .. "/children"); return (b.children or {})[1] or {} end
-- what the model was told a tool said
local function told(id)
  for l in (F.read(F.reqlog) or ""):gmatch("[^\n]+") do
    local okj, r = pcall(json.decode, l)
    for _, m in ipairs(okj and type(r) == "table" and r.messages or {}) do
      for _, b in ipairs(type(m.content) == "table" and m.content or {}) do
        if b.type == "tool_result" and b.tool_use_id == id then
          return type(b.content) == "string" and b.content or json.encode(b.content)
        end
      end
    end
  end
  return ""
end
local function at(ref, file) return F.git(F.repo, "show " .. ref .. ":" .. file) end

local function body()
  F.sh("git clone -q " .. q(F.origin) .. " " .. q(clone))
  F.write(F.repo .. "/b.txt", "pushed later\n"); F.sh(F.G .. "add -A"); F.sh(F.G .. "commit -q -m second"); F.sh(F.G .. "push -q")
  F.write(F.repo .. "/c.txt", "never pushed\n"); F.sh(F.G .. "add -A"); F.sh(F.G .. "commit -q -m third")
  local head = F.git(F.repo, "rev-parse HEAD")
  F.write(F.root .. "/bh/config.json", json.encode({ machines = { attic = { socket = sock, repos = { [F.repo] = clone } } } }))
  if not (start_attic() and F.start_serve()) then return end

  -- a write there is asked about here, then comes back as a branch
  local id = begin("P-OK")
  local ask = first_ask(id)
  if not ck(ask, "the child's write asks here [" .. F.oneline(told("toolu_wok") .. told("toolu_ok")) .. "]") then return end
  eq(ask.tool, "machine_call", "as a call on another machine")
  ck(tostring(ask.summary):find("on attic, write:", 1, true) and tostring(ask.summary):find("made.txt", 1, true),
    "that says where and what: " .. tostring(ask.summary))
  eq(ask.agent, "ok", "under the child's name")
  ck(type(ask.diff) == "table" and ask.diff.added == 1, "with the diff made there")
  local there = attic_threads()
  eq(#there, 1, "one thread on attic")
  eq(there[1] and there[1].effective_mode, "smart", "in the parent's mode")
  local boxed = require("jail").backend() ~= nil
  if boxed then
    eq(type(there[1] and there[1].sandbox) == "table" and there[1].sandbox.mode, "workspace-write", "held to the sandbox this serve runs in")
  end
  ck(there[1] and sys.stat(there[1].cwd .. "/c.txt") == "file", "started from the commit never pushed")
  ck(there[1] and sys.stat(there[1].cwd .. "/made.txt") ~= "file", "nothing is written before the answer")
  local s = answer(id, ask, "allow")
  eq(s, 200, "answered here")
  local t = ended(id)
  eq(t and t.state, "done", "the parent's turn ends")
  local said = told("toolu_wok")
  ck(said:find("1 of 1 agents succeeded", 1, true) and said:find("child wrote it", 1, true) and said:find("ran on attic", 1, true),
    "the parent gets the child's answer: " .. F.oneline(said))
  local c = child_of(id)
  eq(c.machine, "attic", "the child's row says where it ran"); eq(c.outcome, "ok", "and how it ended")
  ck(c.branch and at(c.branch, "made.txt") == "made there", "its work is on a branch here: " .. tostring(c.branch))
  eq(F.git(F.repo, "rev-parse " .. tostring(c.branch) .. "~1"), head, "one commit on top of the parent's")
  eq(F.git(F.repo, "rev-parse HEAD"), head, "and the checkout here is as it was")
  eq(#attic_threads(), 0, "nothing is left on attic")
  eq(F.git(clone, "branch --list 'boggart/*'"), "", "not a branch either")

  -- refused here: refused there
  id = begin("P-NO")
  ask = first_ask(id)
  if ck(ask, "the second child asks") then answer(id, ask, "deny") end
  ended(id)
  said = told("toolu_wno")
  ck(said:find("child was refused", 1, true) and said:find("1 of its calls were refused here", 1, true) and said:find("changed no files", 1, true),
    "a refusal reaches the child: " .. F.oneline(said))
  eq(child_of(id).branch, nil, "no branch for no change")

  -- a parent in a stricter sandbox of its own
  if boxed then
    id = begin("P-HELD", "read-only")
    ask = first_ask(id)
    if ck(ask, "the held child asks [" .. F.oneline(told("toolu_held")) .. "]") then
      there = attic_threads()[1] or {}
      eq(type(there.effective_sandbox) == "table" and there.effective_sandbox.mode, "read-only", "its thread there is read-only")
      answer(id, ask, "allow")
    end
    ended(id)
    said = told("toolu_ch")
    if not said:find("could not be applied", 1, true) then
      ck(said:find("sandbox (read-only", 1, true), "and its command wrote nothing: " .. F.oneline(said))
      eq(child_of(id).branch, nil, "so nothing came back")
    end
  end

  -- "always" stays with the child's thread there
  id = begin("P-ALWAYS")
  ask = first_ask(id)
  if ck(ask, "the third child asks") then
    eq(json.encode(ask.scopes), '["thread"]', "a rule can only be kept for the child's thread")
    local _, r = answer(id, ask, "always")
    eq(r.scope, "thread", "and is")
  end
  t = ended(id)
  eq(t and t.state, "done", "its second write asked nobody")
  c = child_of(id)
  ck(c.branch and at(c.branch, "one.txt") == "1" and at(c.branch, "two.txt") == "2", "both files came back")
  local _, perms = F.http("GET", "/permissions")
  ck(not json.encode(perms):find("machine_call", 1, true), "no rule was kept here: " .. F.oneline(json.encode(perms)))

  -- stopping the parent stops the child, and its work so far comes back
  id = begin("P-STOP")
  ask = first_ask(id)
  if ck(ask, "the fourth child asks") then answer(id, ask, "allow") end
  ck(F.wait_for(function() local a = attic_threads()[1]; return a and sys.stat(a.cwd .. "/partial.txt") == "file" end), "it wrote a file")
  eq((F.http("POST", "/threads/" .. id .. "/cancel", {})), 202, "the parent is cancelled")
  ck(F.wait_for(function() return #attic_threads() == 0 end), "the child there is stopped and its thread removed")
  c = F.wait_for(function() local k = child_of(id); return k.branch and k end) or child_of(id)
  eq(c.outcome, "cancelled", "its row says it was stopped")
  ck(c.branch and at(c.branch, "partial.txt") == "half", "what it had written came back")
  F.write(hold, "")

  -- a goal's task there
  local s0, b0 = F.http("POST", "/threads", { repo = F.repo, title = "a goal", mode = "auto" })
  eq(s0, 201, "goal: thread opened")
  s0, b0 = F.http("POST", "/goals", { thread = b0.thread.id, task = "one file", verify = "grep afar far.txt",
    tasks = { { name = "far", task = "C-GOAL make a file", machine = "attic" } } })
  eq(s0, 202, "goal: taken")
  ask = first_ask(b0.thread_id)
  eq(ask and ask.agent, "far", "goal: its write asks here, under the task's name")
  if ask then answer(b0.thread_id, ask, "allow") end
  local goal = F.wait_for(function()
    local _, r = F.http("GET", "/goals/" .. tostring(b0.goal_id))
    return type(r) == "table" and r.goal and r.goal.status ~= "running" and r.goal
  end) or { workers = {}, integration = {} }
  eq(goal.status, "met", "goal: met [" .. F.oneline(tostring(goal.detail)) .. "]")
  eq((goal.workers[1] or {}).machine, "attic", "goal: the work was done on attic")
  ck(goal.integration.branch and at(goal.integration.branch, "far.txt") == "from afar", "goal: and merged here")
  eq(#attic_threads(), 0, "goal: nothing is left on attic")

  -- refused before anything is sent
  id = begin("P-BAD")
  ended(id)
  ck(told("toolu_b1"):find("no machine cellar is set up (there is: attic)", 1, true), "an unknown machine: " .. told("toolu_b1"))
  ck(told("toolu_b2"):find("`verify` cannot be kept on another machine", 1, true), "an exit check: " .. told("toolu_b2"))
  local function rule(verdict)
    return (F.http("POST", "/permissions/tools", { scope = "global", provider = "builtin", tool = "bash", verdict = verdict }))
  end
  eq(rule("block"), 200, "a standing rule is set")
  id = begin("P-RULE")
  ended(id)
  ck(told("toolu_r1"):find("which another machine would not enforce", 1, true), "an agent under a rule: " .. told("toolu_r1"))
  eq(#attic_threads(), 0, "attic heard of none of them")
  eq(rule("default"), 200, "and cleared")
  F.stop_serve()

  -- nobody to ask
  local out = F.shout(string.format("cd %q && %s %q -p P-ALONE --model claude-test-local </dev/null", F.repo, F.env, F.bin))
  ck(told("toolu_walone"):find("1 of its calls were refused here", 1, true), "-p: the child's write is refused ["
    .. F.oneline(told("toolu_walone")) .. "] " .. F.oneline(out))
  eq(#attic_threads(), 0, "-p: and nothing is left there")
  local function connect(args) return F.shc(string.format("cd %q && %s %q connect %s </dev/null", F.root, F.env, F.bin, args)) end
  local quiet = connect("machines")
  ck(quiet:find("attic%s+up") and not quiet:find("left on", 1, true), "machines: up, with nothing left behind: " .. F.oneline(quiet))

  -- a machine that is not there
  F.write(F.root .. "/bh/config.json", json.encode({ machines = { attic = { socket = sock, repos = { [F.repo] = clone } },
    gone = { socket = A .. "/run/none.sock", repos = { [F.repo] = clone } }, bad = { url = "http://127.0.0.1:1", token = "x" } } }))
  F.shout(string.format("cd %q && %s %q -p P-GONE --model claude-test-local </dev/null", F.repo, F.env, F.bin))
  ck(told("toolu_g2"):find("did not start: cannot reach gone", 1, true), "an unreachable machine: " .. F.oneline(told("toolu_g2")))
  local three, tcode = connect("machines")
  ck(three:find("gone%s+unreachable") and three:find("bad: keep the token in a file", 1, true) and tcode == 1,
    "machines: says what is wrong with each: " .. F.oneline(three))

  -- this side dies: the child finishes alone and its work is fetched later
  if not F.start_serve() then return end
  id = begin("P-LOST")
  ask = first_ask(id)
  if ck(ask, "the last child asks") then answer(id, ask, "allow") end
  ck(F.wait_for(function() local a = attic_threads()[1]; return a and sys.stat(a.cwd .. "/found.txt") == "file" end), "it wrote its file")
  os.execute("kill -KILL " .. F.pid); F.pid = nil; F.write(F.pidfile, "")
  local listed = F.wait_for(function() local o = connect("machines"); return o:find("left on attic", 1, true) and o end) or connect("machines")
  ck(listed:find("attic%s+up") and listed:find("left on attic: t_", 1, true), "machines lists it: " .. F.oneline(listed))
  F.write(hold2, "")
  ck(F.wait_for(function() local a = attic_threads()[1]; return a and a.active_turn == json.null end), "it finished alone")
  local o2, code = connect("machines recover")
  eq(code, 0, "recover: " .. F.oneline(o2))
  local branch = o2:match("on branch (%S+):")
  ck(branch and at(branch, "found.txt") == "found", "its work is a branch here")
  ck(connect("machines recover"):find("nothing to recover", 1, true), "and nothing is left to recover")
  eq(#attic_threads(), 0, "nor on attic")
  -- a serve there from before a thread had a sandbox does not say what it would use
  if boxed then
    os.execute("kill -TERM " .. apid .. " 2>/dev/null")
    F.wait_for(function() return not os.execute("kill -0 " .. apid .. " 2>/dev/null") end)
    sys.mkdir_p(A .. "/bh/lua")
    local src, n = F.read(F.cwd .. "/lua/threadmode.lua"):gsub("\nreturn M%s*$", "\nfunction M.effective_sandbox() end\nreturn M\n")
    eq(n, 1, "an older serve is made up")
    F.write(A .. "/bh/lua/threadmode.lua", src)
    if not (start_attic() and F.start_serve()) then return end
    id = begin("P-OLD")
    ended(id)
    ck(told("toolu_wold"):find("does not say which sandbox", 1, true), "which gets no child: " .. F.oneline(told("toolu_wold")))
    ck(F.wait_for(function() return #attic_threads() == 0 end), "nor keeps the thread")
  end
  local h = connect("attic health")
  ck(h:find("%S") and not h:find("boggart connect:", 1, true), "a machine's name works as a connect target: " .. F.oneline(h))
end

local okb, err = xpcall(body, debug.traceback)
if apid then os.execute("kill -TERM " .. apid .. " 2>/dev/null"); F.sleep(1); os.execute("kill -KILL " .. apid .. " 2>/dev/null") end
if F.fails > 0 or not okb then io.write("attic log: ", F.oneline((F.read(A .. "/serve.log") or ""):sub(-600)), "\n") end
F.finish(okb, err)
