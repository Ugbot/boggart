-- team_roles_drill.lua -- the acceptance drill for shared roles (BTEAM-77;
-- docs/team.md, "Team quickstart"): two machines, two teams, one shared role,
-- one private skill, and each side sees exactly its intersection.
--   1. ana's machine is in eng and ops. She writes skills for both and one of
--      her own, makes the role `reviewer` and shares it with eng;
--   2. bo's machine gets only an invitation into eng. It names no principal of
--      its own, so it has the OS account's until the join says who bo is;
--   3. after a sync bo has the eng role and skill and nothing else: not the
--      ops role or skill, not ana's private skill, listed, loaded or on disk;
--      a session in the role is offered the role's tools and skills only;
--   4. bo and ana both edit the shared skill without seeing the other's edit.
--      Bo's syncs back beside ana's: her file is untouched, both machines read
--      the same winner and report the other as a conflict;
--   5. both serves work: ana updates the shared skill, bo syncs, and
--      an agent bo's own serve spawns carries it out in the new text; each
--      machine's inbox holds its own agent's ask and no other;
--   6. who may answer bo's ask: not ana's owner token, not bo's hub key, not a
--      read pairing; a write pairing bo gave may allow the one call, not make
--      a rule of it, and stops when bo takes it back. Bo's hub key neither sees
--      nor answers ana's asks;
--   7. the hub is killed: bo's serve goes on working, and what bo wrote while it
--      was away goes up once when it is back;
--   8. ana takes bo's key back: bo gets nothing more, and keeps working alone;
--   9. bo's machine never held a word of what is private to ana or ops;
--  10. leaving the hub gives bo's machine its own name back.
-- Both machines are `boggart` processes with homes of their own; the hub is a
-- `boggart serve` on ana's, and each has a stand-in model of its own. With
-- BOGGART_DRILL_SECOND="HOST PATH", bo's machine is HOST, reached by ssh, where
-- PATH is a boggart of the same version; the hub's port is carried there by ssh
-- too. Sections 5 to 9 need python3, git and curl, on both machines.
if package.config:sub(1, 1) == "\\" then return 0 end
local bin = os.getenv("BOGGART_TEST_BIN")
if not bin or bin == "" then io.write("team_roles_drill: skipped (needs BOGGART_TEST_BIN)\n"); os.exit(77) end
local json = require("json")
local proc = require("proc")
local uv = require("uv")
local util = require("util")

local fails, count = 0, 0
local function ck(c, msg) count = count + 1; if not c then fails = fails + 1; io.write("  FAIL: ", msg, "\n") end; return c end
local function eq(a, b, msg) return ck(a == b, string.format("%s (got %s, want %s)", msg, tostring(a), tostring(b))) end
local function shq(s) return "'" .. tostring(s):gsub("'", "'\\''") .. "'" end

local base = os.tmpname() .. "_boggart_rolesdrill"
local second, second_bin = (os.getenv("BOGGART_DRILL_SECOND") or ""):match("^(%S+)%s+(%S+)$")
local function away(who) return second ~= nil and who ~= "ana" end
-- a shell command on that person's machine
local function sh(who, cmd)
  if away(who) then cmd = "ssh -o BatchMode=yes " .. shq(second) .. " " .. shq(cmd) end
  return proc.run(cmd .. " 2>&1", 120)
end
-- the same file there
local function put(who, path)
  if away(who) then
    sh(who, "mkdir -p " .. shq(base))
    local r = proc.run("scp -q -o BatchMode=yes " .. shq(path) .. " " .. shq(second .. ":" .. path) .. " 2>&1", 120)
    eq(r.code, 0, "copied to " .. who .. "'s machine: " .. tostring(r.out))
  end
  return shq(path)
end
local model = {}   -- who -> the port of the stand-in model on their machine
local function env(who)
  if away(who) then sh(who, "mkdir -p " .. shq(base .. "/" .. who)) else sys.mkdir_p(base .. "/" .. who) end
  -- USER is the account's name, not the member's: they often differ
  return string.format("env -u BOGGART_SERVE_TOKEN -u BOGGART_SERVE_TOKEN_FILE -u BOGGART_PRINCIPAL -u BOGGART_TEAMS "
    .. "USER=%s HOME=%s BOGGART_HOME=%s BOGGART_TEAM_DIR=%s ANTHROPIC_API_KEY=test-key "
    .. "BOGGART_SERVE_PRINT_TOKEN=1 ANTHROPIC_BASE_URL=http://127.0.0.1:%d ", who == "ana" and "ana" or "dev7",
    shq(base .. "/" .. who), shq(base .. "/" .. who), shq(base .. "/" .. who .. "-team"), model[who] or 1)
end
local function on(who, args)
  local r = sh(who, env(who) .. shq(away(who) and second_bin or bin) .. " " .. args)
  return r.out or "", r.code
end
local function must(who, args)
  local out, code = on(who, args)
  eq(code, 0, who .. ": boggart " .. args .. ": " .. out)
  return out
end
-- what a command answered as JSON; a notice on stderr may come before it
local function decoded(out)
  local ok, v = pcall(json.decode, out)
  if not ok then ok, v = pcall(json.decode, tostring(out):match("\n([%[{].*)$")) end
  return ok and type(v) == "table" and v or {}
end
local function body(who, name, text, tools)
  local p = base .. "/" .. name .. ".json"
  assert(util.write_file(p, json.encode({ description = name, instructions = text, tools = tools or { "read" } })))
  return put(who, p)
end
local function artifacts(who)
  local names, by = {}, {}
  for _, a in ipairs(decoded(must(who, "team artifacts --json")).artifacts or {}) do
    names[#names + 1] = a.kind .. "/" .. a.id; by[a.kind .. "/" .. a.id] = a
  end
  table.sort(names)
  return table.concat(names, " "), by
end

local tunnel
-- ---- what runs on a machine: a serve, and the model it talks to -------------------
local procs = {}   -- { who, pid }: everything started, stopped at the end
local function start(who, cmd, log)
  local started = tonumber((sh(who, cmd .. " >" .. shq(log) .. " 2>&1 </dev/null & echo $!").out or ""):match("(%d+)"))
  procs[#procs + 1] = { who = who, pid = started }
  return started
end
local function alive(who, pid) return pid ~= nil and sh(who, "kill -0 " .. pid).code == 0 end
local function until_(secs, f)
  local at = uv.hrtime() + secs * 1e9
  repeat
    local v = f()
    if v then return v end
    uv.sleep(100)
  until uv.hrtime() > at
end
local function kill(who, pid)
  sh(who, "kill -KILL " .. pid)
  ck(until_(60, function() return not alive(who, pid) end), who .. "'s process " .. pid .. " is gone")
end
local serve = {}   -- who -> { pid, port, token, log }
local function start_serve(who)
  local s = serve[who] or { port = 0, n = 0 }
  s.n = s.n + 1
  local log = base .. "/" .. who .. "-serve" .. s.n .. ".log"
  s.pid = start(who, env(who) .. shq(away(who) and second_bin or bin) .. " serve --port " .. s.port
    .. " --model claude-test-local", log)
  local said
  local port = until_(120, function()
    said = sh(who, "cat " .. shq(log)).out or ""
    return said:match("token: %x+") and said:match("serving on http://127%.0%.0%.1:(%d+)")
  end)
  if not ck(port, who .. "'s serve came up: " .. tostring(said)) then return nil end
  s.port, s.token = tonumber(port), said:match("token: (%x+)")
  serve[who] = s
  return s
end
-- a request to `at`'s serve, made on that machine, with whatever bearer
local function http(at, bearer, method, path, b)
  local out = sh(at, "curl -sS --max-time 60 -X " .. method .. " "
    .. (bearer and ("-H " .. shq("Authorization: Bearer " .. bearer) .. " ") or "")
    .. (b and ("-H 'content-type: application/json' --data-binary " .. shq(json.encode(b)) .. " ") or "")
    .. "-w '\\n%{http_code}' " .. shq("http://127.0.0.1:" .. serve[at].port .. path)).out or ""
  local text, c = out:match("^(.*)\n(%d+)%s*$")
  return tonumber(c), decoded(text or "")
end
-- the stand-in Messages API there; what it was asked is in <who>-asked.jsonl
local function start_model(who, routes)
  local py, script = base .. "/messages_server.py", base .. "/" .. who .. "-script.json"
  assert(util.write_file(py, util.read_file("tests/fixtures/http/messages_server.py")))
  assert(util.write_file(script, json.encode({ routes = routes })))
  put(who, py); put(who, script)
  local log = base .. "/" .. who .. "-model.log"
  start(who, "exec python3 -u " .. shq(py) .. " " .. shq(base .. "/" .. who .. "-asked.jsonl") .. " 900 " .. shq(script), log)
  local said
  model[who] = tonumber(until_(60, function() said = sh(who, "cat " .. shq(log)).out or ""; return said:match("^(%d+)") end))
  return ck(model[who], who .. "'s stand-in model came up: " .. tostring(said))
end
-- the first request of the conversation that opens with `needle`
local function asked(who, needle)
  for line in (sh(who, "cat " .. shq(base .. "/" .. who .. "-asked.jsonl")).out or ""):gmatch("[^\n]+") do
    local r = decoded(line)
    if json.encode((r.messages or {})[1] or {}):find(needle, 1, true) then return r end
  end
end
-- a repository to work in; -> its path
local function repo(who)
  local r = base .. "/" .. who .. "-repo"
  local g = "git -C " .. shq(r) .. " -c user.name=t -c user.email=t@example.invalid -c commit.gpgsign=false "
  local made = sh(who, "git init -q -b main " .. shq(r) .. " && " .. g .. "commit -q --allow-empty -m init")
  eq(made.code, 0, who .. "'s repository: " .. tostring(made.out))
  return r
end
-- one thread, one prompt, on that person's own serve; -> the thread
local function work(who, dir, text)
  local c, b = http(who, serve[who].token, "POST", "/threads", { repo = dir, title = text })
  eq(c, 201, who .. " opens a thread: " .. json.encode(b))
  local t = type(b.thread) == "table" and b.thread or {}
  c, b = http(who, serve[who].token, "POST", "/threads/" .. tostring(t.id) .. "/prompt", { text = text })
  eq(c, 202, who .. " prompts it: " .. json.encode(b))
  return t
end
local function idle(who, t)
  return until_(120, function()
    local c, b = http(who, serve[who].token, "GET", "/threads/" .. tostring(t.id))
    return c == 200 and b.thread and b.thread.active_turn == json.null
  end)
end
local function asks(who, bearer)
  local c, b = http(who, bearer or serve[who].token, "GET", "/approvals")
  return c == 200 and type(b.approvals) == "table" and b.approvals or {}, c
end
local function one_ask(who)
  local list = until_(120, function() local l = asks(who); return l[1] and l end) or {}
  eq(#list, 1, "one ask is waiting on " .. who .. "'s serve")
  return list[1] or {}
end
-- bo's machine pairs someone in: -> their token, its id
local function pair(who, scope, label)
  local p = decoded(must(who, "serve pair --json --scope " .. scope .. " --label " .. label
    .. " --url http://127.0.0.1:" .. serve[who].port))
  local c, b = http(who, tostring(p.url):match("#pair=(.+)$"), "POST", "/pair", {})
  eq(c, 201, who .. " pairs " .. label .. " in, " .. scope .. ": " .. json.encode(b))
  return b.token, b.id
end

local function drill()
  sys.mkdir_p(base)
  -- ---- 1. ana's machine ------------------------------------------------------------
  must("ana", "team join eng"); must("ana", "team join ops")
  must("ana", "team share skill checklist --team eng --file " .. body("ana", "checklist", "read the diff twice"))
  must("ana", "team share skill runbook --team ops --file " .. body("ana", "runbook", "restart the pager"))
  must("ana", "team share skill diary --file " .. body("ana", "diary", "ana's own notes"))
  must("ana", "role create reviewer skill:checklist skill:diary tool:list")
  must("ana", "team share role reviewer --team eng")
  must("ana", "role create oncall skill:runbook")
  must("ana", "team share role oncall --team ops")
  eq((artifacts("ana")), "role/oncall role/reviewer skill/checklist skill/diary skill/runbook", "ana sees all of hers")

  if not start_model("ana", {
    { match = "ANA-WORK", replies = {
      { tool_use = { id = "toolu_a1", name = "write", input = { path = "ana.txt", content = "ana's\n" } } },
      { text = "ana's work is done" } } } }) then return end
  if not start_serve("ana") then return end
  local port = serve.ana.port
  if second then
    local spec = string.format("127.0.0.1:%s:127.0.0.1:%s", port, port)
    tunnel = proc.start({ argv = { "ssh", "-N", "-o", "BatchMode=yes", "-o", "ExitOnForwardFailure=yes", "-R", spec, second } })
    local until_ = uv.hrtime() + 60e9
    repeat
      uv.sleep(200)
      local up = sh("bo", "nc -z 127.0.0.1 " .. port).code == 0
    until up or uv.hrtime() > until_
  end
  local link = decoded(must("ana", "team hub invite bo --team eng --json --url http://127.0.0.1:" .. port)).url
  if not ck(type(link) == "string", "an invite link") then return end

  -- ---- 2. bo's machine: the link and nothing else -----------------------------------
  local out, code = must("bo", "team join " .. shq(link))
  ck(out:find("human:bo", 1, true), "bo joins: " .. out)
  local mine = decoded(must("bo", "team mine --json"))
  eq(mine.principal, "human:bo", "the machine acts as who the invitation is for")
  eq(table.concat(type(mine.teams) == "table" and mine.teams or {}, ","), "eng", "in eng only")
  must("bo", "team sync")

  -- ---- 3. exactly the intersection --------------------------------------------------
  eq((artifacts("bo")), "role/reviewer skill/checklist", "bo sees the eng role and skill, nothing else")
  local files = sh("bo", "cd " .. shq(base .. "/bo-team") .. " && find . -type f").out or ""
  ck(not files:find("ops/", 1, true) and not files:find("_private", 1, true), "nothing else reached the disk: " .. files)
  local roles = decoded(must("bo", "role list --json"))
  eq(#roles, 1, "one role"); eq((roles[1] or {}).name, "reviewer", "reviewer")
  local _, rcode = on("bo", "role show oncall")
  eq(rcode, 1, "the ops role is no role there")
  local probe = base .. "/probe.lua"
  assert(util.write_file(probe, [[
local SK, R = require("skills"), require("roles")
local sess = {}
local role = assert(R.use(sess, "reviewer"))
local _, allow = R.resolve(role)
local offer = {}
for t in pairs(allow) do offer[#offer + 1] = t end
table.sort(offer)
io.write("PROBE", require("json").encode({ checklist = (SK.load("checklist") or {}).instructions,
  diary = SK.load("diary") ~= nil, runbook = SK.load("runbook") ~= nil,
  oncall = R.use({}, "oncall") ~= nil, role = sess.role, offer = table.concat(offer, ",") }), "\n")
return 0
]]))
  local got = decoded(must("bo", "--eval " .. put("bo", probe)):match("PROBE(%b{})") or "")
  eq(got.checklist, "read the diff twice", "the role's skill loads")
  eq(got.diary, false, "ana's private skill does not, though the role names it")
  eq(got.runbook, false, "nor the ops skill")
  eq(got.oncall, false, "nor can a session be the ops role")
  eq(got.role, "reviewer", "a session runs as reviewer")
  eq(got.offer, "list,read", "offered the role's tool and its skill's, no more")
  local again = decoded(must("bo", "team sync --json"))
  ck(again.pulled == 0 and again.pushed == 0, "a second sync moves nothing")

  -- ---- 4. two edits, neither lost ---------------------------------------------------
  local before = {}
  must("ana", "team share skill checklist --team eng --file " .. body("ana", "checklist", "ana: and run the tests"))
  local dir = base .. "/ana-team/eng/skill/checklist"
  for _, f in ipairs(sys.listdir(dir) or {}) do before[f] = util.read_file(dir .. "/" .. f) end
  must("bo", "team share skill checklist --team eng --file " .. body("bo", "checklist", "bo: read the tests first"))
  local r = decoded(must("bo", "team sync --json"))
  eq(r.pushed, 1, "bo's edit goes up"); eq(r.pulled, 1, "ana's comes down")
  local kept, total = true, 0
  for f, was in pairs(before) do total = total + 1; kept = kept and util.read_file(dir .. "/" .. f) == was end
  ck(total == 2 and kept, "every version ana had is as she left it")
  eq(#(sys.listdir(dir) or {}), 3, "with bo's beside them")
  local _, a = artifacts("ana")
  local _, b = artifacts("bo")
  a, b = a["skill/checklist"] or {}, b["skill/checklist"] or {}
  eq(a.version, b.version, "both machines read the same version")
  -- which one wins is the later clock's business; the other is never dropped
  local other = (a.conflicts or {})[1]
  eq(#(a.conflicts or {}), 1, "and the other is reported beside it")
  eq((b.conflicts or {})[1], other, "on both")
  local authors = {}
  for _, ref in ipairs({ tostring(a.version), tostring(other) }) do
    authors[#authors + 1] = tostring(decoded(util.read_file(dir .. "/" .. ref .. ".json") or "").from)
  end
  table.sort(authors)
  eq(table.concat(authors, " "), "human:ana human:bo", "one is ana's and one is bo's")
  must("bo", "team share skill checklist --team eng --file " .. body("bo", "checklist", "tests first, then run them"))
  must("bo", "team move skill checklist --team eng")
  must("bo", "team sync")
  _, a = artifacts("ana")
  eq(#((a["skill/checklist"] or {}).conflicts or {}), 0, "bo's merge settles it on ana's machine")

  -- ---- 5. both serves work, on the skill as it now is ---------------------------------
  must("ana", "team share skill checklist --team eng --file "
    .. body("ana", "checklist", "CHECKLIST-FIVE: write the notes last", { "read", "write" }))
  eq(decoded(must("bo", "team sync --json")).pulled, 1, "ana's update of the skill reaches bo's machine")
  local function spawns(id, task, reply)
    return { { tool_use = { id = id, name = "spawn", input = { task = task, name = "helper", skills = { "checklist" } } } },
             { await_spawned = { id = id .. "w", timeout_s = 300 } }, { text = reply } }
  end
  if not start_model("bo", {
    { match = "BO-WORK", replies = spawns("toolu_b1", "BO-HELPER write the notes", "bo's work is done") },
    { match = "BO-HELPER", replies = {
      { tool_use = { id = "toolu_b2", name = "write", input = { path = "notes.txt", content = "bo's\n" } } },
      { text = "the notes are written" } } },
    { match = "BO-ALONE", replies = spawns("toolu_b3", "BO-SECOND say hello", "bo's machine works alone") },
    { match = "BO-SECOND", replies = { { text = "hello" } } } }) then return end
  if not start_serve("bo") then return end
  local ana_repo, bo_repo = repo("ana"), repo("bo")
  local ta, tb = work("ana", ana_repo, "ANA-WORK write a file"), work("bo", bo_repo, "BO-WORK have the notes written")
  local ask_a, ask_b = one_ask("ana"), one_ask("bo")
  eq(ask_b.agent, "helper", "bo's ask is the agent his serve spawned")
  ck(tostring(ask_a.summary):find("ana.txt", 1, true) and tostring(ask_b.summary):find("notes.txt", 1, true),
    "each inbox holds its own machine's ask: " .. tostring(ask_a.summary) .. " / " .. tostring(ask_b.summary))
  local sent = asked("bo", "BO-HELPER")
  ck(sent and json.encode(sent.system):find("CHECKLIST-FIVE", 1, true), "and that agent works from ana's update")
  local _, roster = http("bo", serve.bo.token, "GET", "/agents")
  local src = ((roster.agents or {})[1] or {}).skill_sources or {}
  ck(src.checklist and src.checklist.from == "human:ana" and tostring(src.checklist.version):find("-", 1, true),
    "bo's serve says whose skill it runs and which version: " .. json.encode(roster))

  -- ---- 6. who may answer ---------------------------------------------------------------
  local bokey = decoded(sh("bo", "cat " .. shq(base .. "/bo/team/hub.json")).out).token
  ck(type(bokey) == "string", "bo's machine holds a key to the hub")
  local answer_a, answer_b = "/approvals/" .. tostring(ask_a.id), "/approvals/" .. tostring(ask_b.id)
  eq((http("bo", nil, "POST", answer_b, { decision = "allow" })), 401, "nobody answers bo's ask without a token")
  eq((http("bo", serve.ana.token, "POST", answer_b, { decision = "allow" })), 401, "nor does owning the hub")
  eq((http("bo", bokey, "POST", answer_b, { decision = "allow" })), 401, "nor does the hub's key to bo")
  eq(select(2, asks("ana", bokey)), 403, "bo's key does not list ana's asks")
  eq((http("ana", bokey, "POST", answer_a, { decision = "allow" })), 403, "nor answer one")
  local looks, looks_id = pair("bo", "read", "ana-looks")
  eq((asks("bo", looks)[1] or {}).id, ask_b.id, "someone bo let look sees his ask")
  eq((http("bo", looks, "POST", answer_b, { decision = "allow" })), 403, "and cannot answer it")
  local helps, helps_id = pair("bo", "write", "ana-helps")
  eq((http("bo", helps, "POST", answer_b, { decision = "always" })), 403, "someone bo let help makes no lasting rule")
  eq((asks("bo")[1] or {}).id, ask_b.id, "after all of that the ask still waits")
  local notes = tostring(tb.cwd) .. "/notes.txt"
  ck(sh("bo", "test -e " .. shq(notes)).code ~= 0, "and nothing was written")
  local c, res = http("bo", helps, "POST", answer_b, { decision = "allow" })
  eq(c, 200, "they may allow the one call: " .. json.encode(res))
  eq(type(res.decided_by) == "table" and res.decided_by.token, helps_id, "and the answer says whose it was")
  eq((http("bo", serve.bo.token, "POST", answer_b, { decision = "deny" })), 409, "a second answer comes too late")
  ck(idle("bo", tb), "bo's turn ends")
  eq(sh("bo", "cat " .. shq(notes)).out, "bo's\n", "with the notes written")
  eq((http("ana", serve.ana.token, "POST", answer_a, { decision = "deny" })), 200, "ana answers her own")
  ck(idle("ana", ta), "ana's turn ends")
  ck(not sys.stat(tostring(ta.cwd) .. "/ana.txt"), "and what she refused was not written")
  must("bo", "serve tokens rm " .. helps_id); must("bo", "serve tokens rm " .. looks_id)
  eq(select(2, asks("bo", helps)), 401, "taken back, the pairing opens nothing")

  -- ---- 7. the hub goes away and comes back -----------------------------------------------
  kill("ana", serve.ana.pid)
  must("bo", "team share note log --team eng --file " .. body("bo", "log", "written while the hub was away"))
  out, code = on("bo", "team sync")
  ck(code == 1 and out:find("cannot reach", 1, true), "with no hub a sync says so: " .. out)
  local alone = work("bo", bo_repo, "BO-ALONE carry on")
  ck(idle("bo", alone), "and bo's agents work on without it")
  local _, h = http("bo", serve.bo.token, "GET", "/threads/" .. tostring(alone.id) .. "/history")
  ck(json.encode(h):find("bo's machine works alone", 1, true), "to the end: " .. json.encode(h):sub(1, 400))
  if not start_serve("ana") then return end
  r = decoded(must("bo", "team sync --json"))
  eq(r.pushed, 1, "the hub is back: what bo wrote meanwhile goes up"); eq(r.pulled, 0, "nothing comes twice")
  r = decoded(must("bo", "team sync --json"))
  ck(r.pushed == 0 and r.have == 0 and r.pulled == 0, "and one more sync moves nothing")
  eq(#(sys.listdir(base .. "/ana-team/eng/note/log") or {}), 1, "ana has it once")

  -- ---- 8. ana takes bo's key back ----------------------------------------------------------
  local key_id = decoded(must("bo", "team hub status --json")).token_id
  must("ana", "serve tokens rm " .. tostring(key_id))
  must("ana", "team share skill checklist --team eng --file " .. body("ana", "checklist", "CHECKLIST-SIX: after bo left"))
  out, code = on("bo", "team sync")
  ck(code == 1 and out:find("401", 1, true), "bo's key opens nothing: " .. out)
  eq((http("ana", bokey, "GET", "/team/artifacts?since=0")), 401, "asked for by hand either")
  ck(sh("bo", "grep -rl CHECKLIST-SIX " .. shq(base .. "/bo-team") .. " " .. shq(base .. "/bo")).out == "",
    "the version made after that never reached bo's machine")
  local later = work("bo", bo_repo, "BO-ALONE again")
  ck(idle("bo", later), "bo's own serve is his: it still runs his work")

  -- ---- 9. what was never bo's ------------------------------------------------------------
  for _, text in ipairs({ "ana's own notes", "restart the pager", serve.ana.token }) do
    eq(sh("bo", "grep -rlF " .. shq(text) .. " " .. shq(base .. "/bo-team") .. " " .. shq(base .. "/bo")).out, "",
      "no file on bo's machine holds ana's or ops' own: " .. text)
  end
  -- and what is: his key to the hub, in one file only he can read
  local keyfile = base .. "/bo/team/hub.json"
  local function holds_key() return (sh("bo", "grep -rlF " .. shq(bokey) .. " " .. shq(base .. "/bo-team") .. " " .. shq(base .. "/bo")).out) end
  eq(holds_key(), keyfile .. "\n", "the key bo was given is in one file")
  ck((sh("bo", "ls -l " .. shq(keyfile)).out or ""):find("^%-rw%-%-%-%-%-%-%-"), "which nobody else can read")

  -- ---- 10. leaving gives the machine its own name back ---------------------------------
  must("bo", "team hub leave")
  eq(decoded(must("bo", "team mine --json")).principal, "human:dev7", "bo's machine is the account's again")
  eq((artifacts("bo")), "", "and sees nothing of eng")
  eq(holds_key(), "", "and keeps no key")
  -- a machine that says who it is keeps that, and is told what it means
  link = decoded(must("ana", "team hub invite cy --team eng --json --url http://127.0.0.1:" .. port)).url
  local zed = env("cy"):gsub(" USER=", " BOGGART_PRINCIPAL=human:zed USER=", 1)
  local r2 = sh("cy", zed .. shq(away("cy") and second_bin or bin) .. " team join " .. shq(tostring(link)))
  ck(r2.code == 0 and r2.out:find("acts as human:zed", 1, true), "a configured principal is kept: " .. tostring(r2.out))
end

local ok, err = xpcall(drill, debug.traceback)
if not ok then fails = fails + 1; io.write("  FAIL: ", tostring(err), "\n") end
for _, p in ipairs(procs) do if p.pid and alive(p.who, p.pid) then kill(p.who, p.pid) end end
if tunnel then tunnel:kill("sigterm") end
if fails > 0 then io.write("FAIL team_roles_drill: ", fails, " of ", count, " check(s) (", base, ")\n"); os.exit(1) end
if second then
  local p = base .. "/clean.lua"
  assert(util.write_file(p, "sys.rmtree(" .. string.format("%q", base) .. ")"))
  on("bo", "--eval " .. put("bo", p))
end
sys.rmtree(base)
print("team_roles_drill: " .. count .. " checks passed" .. (second and " with bo's machine on " .. second or ""))
