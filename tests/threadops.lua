-- threadops.lua -- the thread loop (lua/threadops.lua): open a managed thread,
-- bind it (its session, its worktree as the process cwd, its lease), diff it
-- against its base, commit and push it through perm with the default-branch
-- guard, read a stored transcript back as items, and bind a queued job's
-- session at turn start.
--
-- Runs against a real throwaway repo with a bare "origin"; skips (77) when git
-- is not on PATH.
local uv = require("uv")
local json = require("json")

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
  io.write("threadops: git not on PATH, skipping\n")
  os.exit(77)
end

local original = assert(uv.cwd())
local tmp = os.tmpname()
os.remove(tmp)
assert(sys.mkdir_p(tmp .. "_d"))
local real = assert(uv.fs_realpath(tmp .. "_d"))

bog.userdir = real .. "/home"
assert(sys.mkdir_p(bog.userdir))
if bog.db then bog.db:close() end
bog.db = nil
bog.store.open()

local repo = real .. "/repo"
local bare = real .. "/origin.git"
assert(sys.mkdir_p(repo))
local G = "git -C " .. q(repo) .. " "
assert(select(2, sh("git init -q -b main " .. q(repo))) == 0)
sh(G .. "config user.name t"); sh(G .. "config user.email t@example.invalid")
sh(G .. "config commit.gpgsign false")
do local f = assert(io.open(repo .. "/a.txt", "w")); f:write("one\n"); f:close() end
sh(G .. "add -A"); sh(G .. "commit -q -m init")
assert(select(2, sh("git init -q --bare " .. q(bare))) == 0)
sh(G .. "remote add origin " .. q(bare))
sh(G .. "push -q origin main")
sh(G .. "remote set-head origin main")

local T = require("threadops")
local ts = require("threadstore")
local perm = require("perm")
T.set_home(real)
uv.chdir(real)

local result_ok, err = xpcall(function()
  -- ---- open ------------------------------------------------------------------
  local nope, code = T.open({})
  eq(nope, nil, "open needs a repo"); eq(code, "bad_request", "open without repo is bad_request")
  local _, ncode = T.open({ repo = real .. "/missing" })
  eq(ncode, "not_found", "open of a missing directory is not_found")
  local _, gcode = T.open({ repo = real })
  eq(gcode, "bad_request", "open of a non-repo is bad_request")

  local seen = {}
  bog.events.on("thread:updated", function(_, d) seen[#seen + 1] = d.thread end, { desc = "test" })
  local t = assert(T.open({ repo = repo, title = "Fix the thing" }))
  ok(t.id:match("^t_") ~= nil, "open returns a thread id")
  eq(t.managed, true, "the thread is managed")
  eq(t.state, "draft", "a new thread is a draft")
  ok(t.branch:match("^boggart/fix%-the%-thing%-") ~= nil, "on its own branch: " .. tostring(t.branch))
  ok(t.cwd ~= repo and sys.stat(t.cwd) == "dir", "with its own worktree")
  eq(t.sid, nil, "no session before it is bound")
  ok(#seen >= 1 and seen[#seen].id == t.id, "open emits thread:updated")

  -- ---- bind ------------------------------------------------------------------
  local b, sid = T.bind(t.id)
  ok(b ~= nil, "bind succeeds")
  ok(sid ~= nil and tonumber(sid) ~= nil, "bind creates the thread's session: " .. tostring(sid))
  eq(uv.cwd(), t.cwd, "bind enters the worktree (process cwd)")
  eq(sys.cwd(), t.cwd, "sys.cwd follows")
  eq(tostring(bog.active_session().id), sid, "the thread's session is active")
  eq(ts.get(t.id).session_id, tonumber(sid), "session_id recorded on the row")
  eq(T.current(), t.id, "current names the bound thread")
  ok(ts.lease_live(t.id), "this process holds the thread's lease")
  eq(T.list()[1].id, t.id, "list shows it (newest first)")
  eq(T.list()[1].current, true, "list marks the bound thread")
  eq(T.list()[1].sid, sid, "list carries the session id")

  -- ---- busy ------------------------------------------------------------------
  assert(T.begin_turn(nil))
  ok(T.busy(), "begin_turn marks a turn running")
  eq(ts.get(t.id).state, "running", "the bound thread is running")
  local _, bcode = T.bind(t.id)
  eq(bcode, "busy", "bind is refused while a turn runs")
  local _, ucode = T.unbind()
  eq(ucode, "busy", "unbind is refused while a turn runs")
  T.end_turn()
  ok(not T.busy(), "end_turn clears busy")
  eq(ts.get(t.id).state, "idle", "the thread is idle after its turn")
  eq(ts.get(t.id).meta.turns, 1, "the turn was counted")
  local _, rc = git.run(t.cwd, { "rev-parse", "--verify", "-q", "refs/boggart/" .. t.id .. "/turn-1" })
  eq(rc, 0, "end_turn takes the turn-1 checkpoint")

  -- ---- diff ------------------------------------------------------------------
  do local f = assert(io.open(t.cwd .. "/b.txt", "w")); f:write("new\n"); f:close() end
  do local f = assert(io.open(t.cwd .. "/a.txt", "w")); f:write("one\ntwo\n"); f:close() end
  local d = assert(T.diff(t.id))
  eq(#d.files, 2, "the diff shows two files")
  eq(d.added, 2, "two lines added")
  ok(d.patch:find("+two", 1, true) ~= nil, "the patch is the real diff")
  eq(d.thread_id, t.id, "the diff names its thread")
  local fd = assert(T.diff(t.id, { path = "b.txt" }))
  ok(fd.patch:find("+new", 1, true) ~= nil, "a one-file diff")
  local _, dcode = T.diff("t_nope")
  eq(dcode, "not_found", "diff of an unknown thread")

  -- ---- commit: perm and the guard ---------------------------------------------
  local st = perm.state()
  st.mode = "smart"
  local _, ccode = T.commit(t.id, "")
  eq(ccode, "bad_request", "commit needs a message")
  local _, acode, awhy = T.commit(t.id, "Add b")
  eq(acode, "confirm_required", "smart mode asks: commit needs confirmation (" .. tostring(awhy) .. ")")
  perm.rules = { bash = { ["git commit*"] = "deny" } }
  local _, dncode = T.commit(t.id, "Add b", { confirmed = true })
  eq(dncode, "forbidden", "a deny rule refuses the commit even when confirmed")
  perm.rules = {}
  local c = assert(T.commit(t.id, "Add b", { confirmed = true }))
  ok(c.sha and #c.sha >= 40, "commit returns the sha")
  eq(c.branch, t.branch, "on the thread's branch")
  eq(#c.files, 2, "both files committed (untracked included)")
  local log = sh("git -C " .. q(t.cwd) .. " log -1 --format=%B")
  ok(log:find("Boggart-Thread: " .. t.id, 1, true) ~= nil, "the commit carries the thread trailer")
  eq(require("review").commits_for_thread(t.id, t.cwd)[1], c.sha, "review finds the commit by trailer")
  local _, ecode = T.commit(t.id, "again", { confirmed = true })
  eq(ecode, "conflict", "nothing to commit")
  eq(select(2, sh(G .. "rev-parse --verify -q refs/heads/main")), 0, "main still exists")
  eq(sh(G .. "log -1 --format=%s main"), "init", "main is untouched by the thread's commit")

  st.mode = "auto"
  do local f = assert(io.open(t.cwd .. "/c.txt", "w")); f:write("c\n"); f:close() end
  ok(T.commit(t.id, "Add c") ~= nil, "auto mode commits without confirmation")

  -- the default-branch guard: an unmanaged thread on main in the repo itself
  local raw = assert(ts.create({ title = "on main", repo = repo, cwd = repo, branch = "main", base = "main",
    base_sha = sh(G .. "rev-parse HEAD"), managed = false, state = "idle" }))
  do local f = assert(io.open(repo .. "/m.txt", "w")); f:write("m\n"); f:close() end
  local _, mcode, mwhy = T.commit(raw.id, "onto main", { confirmed = true })
  eq(mcode, "forbidden", "never commits onto the default branch (" .. tostring(mwhy) .. ")")
  local _, pmcode = T.push(raw.id, { confirmed = true })
  eq(pmcode, "forbidden", "never pushes the default branch")
  os.remove(repo .. "/m.txt")
  eq(T.default_branch(repo), "main", "default_branch reads origin/HEAD")

  -- ---- push ------------------------------------------------------------------
  local _, rcode = T.push(t.id, { remote = "nowhere", confirmed = true })
  eq(rcode, "not_found", "push to an unknown remote")
  local _, brcode = T.push(t.id, { remote = "-x" })
  eq(brcode, "bad_request", "a remote that looks like an option is refused")
  st.mode = "smart"
  local _, pacode = T.push(t.id)
  eq(pacode, "confirm_required", "push asks in smart mode")
  local p = assert(T.push(t.id, { confirmed = true }))
  eq(p.branch, t.branch, "pushed the thread's branch")
  eq(sh("git -C " .. q(bare) .. " rev-parse refs/heads/" .. t.branch), p.sha, "the remote has the branch at the commit")
  eq(sh("git -C " .. q(bare) .. " log -1 --format=%s main"), "init", "the remote's main is untouched")

  -- ---- history ----------------------------------------------------------------
  local hs = bog.store.sess_create("hist", "m", nil)
  bog.store.sess_save(hs, "hist", "m", {
    { role = "user", content = "hello there" },
    { role = "assistant", content = {
      { type = "thinking", thinking = "hmm" },
      { type = "text", text = "I'll look." },
      { type = "tool_use", id = "tu1", name = "read", input = { path = "a.txt" } } } },
    { role = "user", content = { { type = "tool_result", tool_use_id = "tu1",
      content = { { type = "text", text = "one" } } } } },
    { role = "assistant", content = { { type = "text", text = "It says one." } } },
  })
  local h = assert(T.history(hs))
  eq(h.total, 4, "history counts the messages")
  eq(h.more, false, "one page")
  local kinds = {}
  for _, it in ipairs(h.items) do kinds[#kinds + 1] = it.kind end
  eq(table.concat(kinds, ","), "user,thinking,text,tool,tool_result,text", "history items in order")
  eq(h.items[4].name, "read", "the tool item carries the tool name")
  eq(h.items[5].id, "tu1", "the result names its call")
  eq(h.items[5].preview, "one", "with a preview")
  eq(h.items[1].index, 1, "items carry their message index")
  local h2 = assert(T.history(hs, { limit = 2 }))
  eq(h2.first, 3, "a page is the last `limit` messages"); eq(h2.more, true, "more before it")
  local h3 = assert(T.history(hs, { before = h2.first, limit = 2 }))
  eq(h3.first, 1, "paging backwards"); eq(h3.last, 2, "up to before-1")
  local _, hcode = T.history(99999)
  eq(hcode, "not_found", "history of an unknown session")
  ok(json.encode(h) ~= nil, "history encodes as JSON")

  -- ---- bind_session and begin_turn(sid) ----------------------------------------
  local r = T.bind_session(hs)
  eq(r, false, "a session with no thread binds no thread")
  eq(uv.cwd(), real, "and runs in the home directory")
  eq(tostring(bog.active_session().id), tostring(hs), "that session is active")
  eq(T.current(), nil, "no thread is current")
  ok(not ts.lease_live(t.id), "leaving a thread releases its lease")
  assert(T.begin_turn(sid))
  eq(uv.cwd(), t.cwd, "begin_turn(sid) enters the session's thread worktree")
  eq(tostring(bog.active_session().id), sid, "and resumes its session")
  T.end_turn()
  local _, nscode = T.begin_turn("424242")
  eq(nscode, "not_found", "begin_turn with an unknown session fails")
  ok(not T.busy(), "a failed begin_turn leaves nothing running")

  -- ---- enqueue_prompt and POST /prompt carry the session -----------------------
  if package.config:sub(1, 1) == "/" then
    local control = require("control")
    local sdir = assert(uv.fs_mkdtemp("/tmp/bog-tops-XXXXXX"))
    local sock = sdir .. "/s"
    assert(control.start{ socket = sock })
    local jobs = {}
    local h_ = bog.events.on("serve:prompt", function(_, ev) jobs[#jobs + 1] = ev end, { desc = "test" })
    control.enqueue_prompt("hi", "test", { sid = 7 })
    eq(jobs[1] and jobs[1].sid, "7", "enqueue_prompt puts the sid on the job")
    eq(jobs[1] and jobs[1].source, "test", "and the source")
    control.enqueue_prompt("hi", "test")
    eq(jobs[2] and jobs[2].sid, nil, "no sid: the active session")
    local r = require("proc").run("curl -sS --max-time 5 --unix-socket " .. q(sock)
      .. " -H 'content-type: application/json' -X POST -d '{\"text\":\"x\",\"sid\":\"12\"}' http://localhost/prompt", 8)
    ok(r.out:find('"accepted":true', 1, true) ~= nil, "POST /prompt with a sid is accepted [" .. r.out .. "]")
    eq(jobs[3] and jobs[3].sid, "12", "POST /prompt passes the sid on")
    r = require("proc").run("curl -sS --max-time 5 --unix-socket " .. q(sock)
      .. " -H 'content-type: application/json' -X POST -d '{\"text\":\"x\",\"sid\":[1]}' http://localhost/prompt", 8)
    ok(r.out:find("must be a session id", 1, true) ~= nil, "a malformed sid is refused")
    if bog.events.off then pcall(bog.events.off, h_) end
    control.stop(); uv.run("nowait")
  end

  -- ---- a removed worktree cannot be bound -----------------------------------------
  T.unbind()
  git.worktree_remove(repo, t.cwd)
  local _, gone = T.bind(t.id)
  eq(gone, "conflict", "a thread whose worktree is gone cannot be bound")
  ts.mark_removed(t.cwd)
  local listed = false
  for _, row in ipairs(T.list()) do if row.id == t.id then listed = true end end
  ok(not listed, "removed threads are left out of list")
end, debug.traceback)
uv.chdir(original)
if not result_ok then failed = failed + 1; io.write("FAIL: error: ", tostring(err), "\n") end

io.write(string.format("threadops: %d passed, %d failed\n", passed, failed))
os.exit(failed == 0 and 0 or 1)
