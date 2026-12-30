-- serve_thread_sandbox: a thread with a sandbox of its own (BSWARM-34,
-- lua/threadmode.lua) on a real serve with the stand-in model. The serve runs
-- its commands in the default sandbox, workspace-write, and everything asks
-- nobody (mode auto), so only the thread's own sandbox stands in the way.
--   * a read-only thread's bash writes nothing, and is told whose limit it was;
--     another thread of the same serve writes as before
--   * so does the agent it spawns, which asked for "off", and the thread that
--     agent has, the worktree thread it makes, a fork, a second thread on its
--     checkout and an export imported again are read-only too
--   * set on a thread with a turn running, it holds from the next command;
--     "process" takes it away; "off" is refused, as nothing can loosen a serve
--   * a restart keeps it, also for a call that was approved after the restart
--   * the thread view, the CLI and GET .../mode show it
local json = require("json")
local F = dofile("tests/serve_fixture.lua")("serve_thread_sandbox")
local ck, eq = F.ck, F.eq
F.env = F.env:gsub("^env ", "env -u BOGGART_SANDBOX -u BOGGART_SANDBOX_NETWORK -u BOGGART_SANDBOX_WRITE "
  .. "-u BOGGART_SANDBOX_PORTS ", 1) .. " BOGGART_PERM_MODE=auto"
local jail = require("jail")

local go = F.root .. "/go"
local function bash(id, cmd) return { tool_use = { id = id, name = "bash", input = { command = cmd } } } end
F.start_model({ routes = {
  { match = "A-GO", replies = {
    bash("toolu_a1", "echo x > a1.txt"), { text = "one" },
    { tool_use = { id = "toolu_a2", name = "spawn", input = { task = "A-KID write", name = "kid", sandbox = "off" } } },
    { await_spawned = { id = "toolu_a3", timeout_s = 100 } }, { text = "two" },
    { tool_use = { id = "toolu_a4", name = "worktree", input = { op = "add", path = F.root .. "/extra", branch = "extra" } } },
    { text = "three" },
    bash("toolu_a5", "echo x > a5.txt"), { text = "four" },
    bash("toolu_a6", "echo x > a6.txt"), { text = "five" } } },
  { match = "A-KID", replies = { bash("toolu_k1", "echo x > kid.txt"), { text = "kid done" } } },
  { match = "B-GO", replies = {
    bash("toolu_b1", "echo x > b1.txt"), { text = "one" },
    bash("toolu_b2", "echo x > b2.txt"),
    { wait_file = go, tool_use = { id = "toolu_b3", name = "bash", input = { command = "echo x > b3.txt" } } },
    { text = "two" } } },
  { match = "C-GO", replies = { bash("toolu_c1", "echo x > c1.txt"), { text = "one" } } },
} })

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
local function open(body)
  body.repo = body.repo or (not body.reuse_worktree_of and F.repo or nil)
  local s, b = F.http("POST", "/threads", body)
  eq(s, 201, "opened " .. tostring(body.title) .. " [" .. F.oneline(json.encode(b)) .. "]")
  return type(b) == "table" and b.thread or {}
end
local function thread(id) local s, b = F.http("GET", "/threads/" .. id); return s == 200 and b.thread or {} end
local turns = {}
local function turn(id, text)
  eq((F.http("POST", "/threads/" .. id .. "/prompt", { text = text })), 202, text .. ": prompt accepted")
  turns[id] = (turns[id] or 0) + 1
  return ck(F.wait_for(function() local t = thread(id); return t.active_turn == json.null and (t.turns or 0) >= turns[id] end),
    text .. ": the turn ended")
end
local function file(t, name) return sys.stat(tostring(t.cwd) .. "/" .. name) end
local function own(t) return type(t.sandbox) == "table" and t.sandbox.mode or t.sandbox end
local function set(id, body) return F.http("POST", "/threads/" .. id .. "/mode", body) end

local function body()
  if not F.start_serve() then return end
  if not jail.backend() then
    local s, b = F.http("POST", "/threads", { repo = F.repo, sandbox = "read-only" })
    eq(s, 400, "where there is no sandbox, a thread cannot be given one")
    ck(tostring(b.error):find("no sandbox for commands", 1, true), "and is told so: " .. tostring(b.error))
    return
  end

  -- what a client may ask for
  for _, bad in ipairs({ "off", "yolo", { network = "deny" }, { mode = "read-only", network = "some" },
                         { mode = "read-only", write_roots = { "/" } }, 7 }) do
    eq((F.http("POST", "/threads", { repo = F.repo, sandbox = bad })), 400, "refused: " .. json.encode({ bad }))
  end
  local _, perms = F.http("GET", "/permissions")
  eq(perms.sandbox and perms.sandbox.mode, "workspace-write", "the serve's own sandbox is beside its mode")

  local A = open({ title = "alpha", sandbox = "read-only" })
  eq(own(A), "read-only", "A's own sandbox")
  eq(A.effective_sandbox and A.effective_sandbox.mode, "read-only", "and what its commands get")
  eq(A.effective_sandbox and A.effective_sandbox.source, "thread", "which is its own doing")
  local B = open({ title = "bravo" })
  eq(B.sandbox, json.null, "B has none of its own")
  eq(B.effective_sandbox and B.effective_sandbox.mode, "workspace-write", "and runs in the serve's")

  turn(A.id, "A-GO")
  local said = told("toolu_a1")
  if said:find("could not be applied", 1, true) then
    io.write("serve_thread_sandbox: the OS refused to apply a sandbox here; the jailed runs skipped\n"); return
  end
  eq(file(A, "a1.txt"), nil, "A's bash wrote nothing")
  ck(said:find("sandbox (read-only", 1, true) and said:find("boggart thread mode", 1, true),
    "and was told why and how to change it: " .. F.oneline(said))
  turn(B.id, "B-GO")
  eq(file(B, "b1.txt"), "file", "B's wrote [" .. F.oneline(told("toolu_b1")) .. "]")

  -- the agent A spawns, and that agent's thread
  turn(A.id, "again")
  ck(told("toolu_a2"):find('"sandbox":"read-only"', 1, true), "spawn says what the child got: " .. told("toolu_a2"))
  ck(told("toolu_k1"):find("sandbox (read-only", 1, true), "the child's bash is refused: " .. F.oneline(told("toolu_k1")))
  local _, kids = F.http("GET", "/threads/" .. A.id .. "/children")
  local kid = type(kids) == "table" and kids.children and kids.children[1] or {}
  local kt = thread(tostring(kid.thread_id or kid.id))
  eq(own(kt), "read-only", "its thread is read-only for whoever prompts it next")
  ck(file(A, "kid.txt") == nil and file(kt, "kid.txt") == nil, "and nothing was written")

  -- what it makes by other means
  turn(A.id, "more")
  local made
  local _, all = F.http("GET", "/threads?view=all")
  for _, t in ipairs(type(all) == "table" and all.threads or {}) do if t.branch == "extra" then made = t end end
  if ck(made, "A's worktree tool made a thread [" .. F.oneline(told("toolu_a4")) .. "]") then
    eq(own(made), "read-only", "which is read-only too")
  end

  -- copies
  local s, b = F.http("POST", "/threads/" .. A.id .. "/fork", { turn = 1 })
  eq(s, 202, "a fork is under way")
  local op = type(b) == "table" and b.op and F.wait_op("/threads/open/" .. b.op.id) or {}
  eq(op.result and own(op.result.thread), "read-only", "a fork of A is read-only [" .. F.oneline(json.encode(op)) .. "]")
  eq(own(open({ title = "beside", reuse_worktree_of = A.id })), "read-only", "a second thread on A's checkout is too")
  s, b = F.http("POST", "/threads/" .. A.id .. "/move", {})
  op = s == 202 and F.wait_op("/threads/" .. A.id .. "/ops/" .. b.op.id) or {}
  local ex = op.result or {}
  s, b = F.http("POST", "/threads/import", { bundle = ex.dir, sha256 = ex.sha256, repo = F.repo, branch = "moved" })
  op = s == 202 and F.wait_op("/threads/open/" .. b.op.id) or {}
  eq(op.result and own(op.result.thread), "read-only", "and what is imported from its export [" .. F.oneline(json.encode(op)) .. "]")

  -- given while a turn runs
  eq((F.http("POST", "/threads/" .. B.id .. "/prompt", { text = "again" })), 202, "B runs again")
  ck(F.wait_for(function() return file(B, "b2.txt") == "file" end), "its first command writes")
  s, b = set(B.id, { sandbox = { mode = "read-only", network = "deny" } })
  eq(s, 200, "B is made read-only while it runs")
  eq(b.effective_sandbox and b.effective_sandbox.network, "deny", "without a network")
  F.write(go, "")
  ck(F.wait_for(function() local t = thread(B.id); return t.active_turn == json.null and t.turns == 2 end), "the turn ends")
  eq(file(B, "b3.txt"), nil, "its next command wrote nothing [" .. F.oneline(told("toolu_b3")) .. "]")

  -- shown
  local out = F.cli("mode " .. B.id)
  ck(out:find("^serve %(auto%)\nsandbox read%-only, network deny\n"), "thread mode shows it: " .. F.oneline(out))
  out = F.cli("show " .. B.id)
  ck(out:find("sandbox%s+read%-only, network deny"), "so does thread show: " .. F.oneline(out))
  local _, m = F.http("GET", "/threads/" .. A.id .. "/mode")
  eq(m.sandbox and m.sandbox.mode, "read-only", "and GET mode")

  -- a restart: a parked call approved after it, and the next turn
  local C = open({ title = "charlie", mode = "smart", sandbox = "read-only" })
  eq((F.http("POST", "/threads/" .. C.id .. "/prompt", { text = "C-GO" })), 202, "C runs")
  local function ask() local st, r = F.http("GET", "/threads/" .. C.id .. "/approvals"); return st == 200 and r.approvals[1] end
  ck(F.wait_for(ask), "C's bash asks")
  F.stop_serve()
  if not F.start_serve() then return end
  local a = F.wait_for(ask)
  if ck(a, "the ask is still there after a restart") then
    eq((F.http("POST", "/threads/" .. C.id .. "/approvals/" .. a.request_id, { decision = "allow" })), 200, "approved")
    local r = F.wait_for(function()
      local _, l = F.http("GET", "/threads/" .. C.id .. "/events/log?since=0")
      for _, e in ipairs(type(l) == "table" and l.events or {}) do
        local text = json.encode(e)
        if text:find("sandbox (read-only", 1, true) then return text end
      end
    end, 300)
    ck(r, "the approved call ran in C's sandbox and was refused [" .. F.oneline(F.read(F.out):sub(-500)) .. "]")
    eq(file(C, "c1.txt"), nil, "it wrote nothing")
  end
  eq(own(thread(A.id)), "read-only", "A is read-only after the restart")
  turn(A.id, "still")
  eq(file(A, "a5.txt"), nil, "and its bash writes nothing [" .. F.oneline(told("toolu_a5")) .. "]")

  -- and taken away again, from the CLI, by a person
  local env = F.env
  F.env = env .. " BOGGART_AGENT_SHELL=1"
  local _, refused = F.cli("mode " .. A.id .. " --sandbox process")
  F.env = env
  eq(refused, 4, "a shell an agent drives cannot")
  eq(own(thread(A.id)), "read-only", "and it is as it was")
  out = F.cli("mode " .. A.id .. " --sandbox process")
  ck(out:find("sandbox serve (workspace-write", 1, true), "thread mode --sandbox process: " .. F.oneline(out))
  eq(thread(A.id).sandbox, json.null, "A has none of its own now")
  turn(A.id, "free")
  eq(file(A, "a6.txt"), "file", "and writes [" .. F.oneline(told("toolu_a6")) .. "]")
end

F.finish(xpcall(body, debug.traceback))
