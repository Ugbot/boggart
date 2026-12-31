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
-- no model here unless a test scripts one (lua/threadmsg.lua)
local TMSG = require("threadmsg")
TMSG.chat_impl = function() error("no model in this test") end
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
  local _, ccode = T.commit(t.id, 42)
  eq(ccode, "bad_request", "a commit message must be a string")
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
  local _, nth = log:gsub("Boggart%-Thread:", "")
  eq(nth, 1, "exactly one Boggart-Thread trailer (BTEAM-53: ship resolves it too, never doubled)")
  eq(require("review").commits_for_thread(t.id, t.cwd)[1], c.sha, "review finds the commit by trailer")
  local _, ecode = T.commit(t.id, "again", { confirmed = true })
  eq(ecode, "conflict", "nothing to commit")
  eq(select(2, sh(G .. "rev-parse --verify -q refs/heads/main")), 0, "main still exists")
  eq(sh(G .. "log -1 --format=%s main"), "init", "main is untouched by the thread's commit")

  st.mode = "auto"
  do local f = assert(io.open(t.cwd .. "/c.txt", "w")); f:write("c\n"); f:close() end
  -- the co-author is the model the thread's turns run on (BTEAM-62)
  ts.set(t.id, { model = "thread-model-9" })
  ok(T.commit(t.id, "Add c") ~= nil, "auto mode commits without confirmation")
  ok(sh("git -C " .. q(t.cwd) .. " log -1 --format=%B"):find("Co-Authored-By: Boggart (thread-model-9)", 1, true),
    "the commit names the thread's model")

  -- ---- no message: the utility model writes it from the diff (BMUX-193) ----------
  do
    local R = require("route")
    local util = { name = "utility", model = "util-model-x", url = "http://127.0.0.1:1", wire = "anthropic" }
    local real_utility = R.utility
    R.utility = function() return util end
    local seen
    TMSG.chat_impl = function(system, user, route)
      seen = { system = system, user = user, route = route }
      return "\"Add the greeting file so the demo prints hello to everyone who runs it today\"\n\nThe demo had nothing to say."
    end
    do local f = assert(io.open(t.cwd .. "/hello.txt", "w")); f:write("hello world\n"); f:close() end
    local g = assert(T.commit(t.id, nil))
    ok(seen ~= nil, "#6209 the model was asked")
    eq(seen and seen.route, util, "#6209 the request went to the utility route")
    ok(seen and seen.user:find("hello.txt", 1, true) and seen.user:find("+hello world", 1, true),
      "#6209 the model saw the diff (names and patch)")
    ok(seen and seen.user:find("Add c", 1, true), "the repository's recent subjects are its style")
    eq(g.generated, "util-model-x", "the result names the model")
    local subj = sh("git -C " .. q(t.cwd) .. " log -1 --format=%s")
    ok(#subj > 0 and #subj <= 72, "#6209 the subject is 1..72 chars [" .. subj .. "]")
    ok(subj:find("^Add the greeting file") and not subj:find('"'), "#6209 the subject is the model's, quotes dropped")
    ok(sh("git -C " .. q(t.cwd) .. " log -1 --format=%b"):find("The demo had nothing to say.", 1, true),
      "the model's body is kept")
    -- the model down: the commit still happens, its subject made from the files
    TMSG.chat_impl = function() error("connection refused") end
    do local f = assert(io.open(t.cwd .. "/bye.txt", "w")); f:write("bye\n"); f:close() end
    local fb = assert(T.commit(t.id, ""))
    eq(fb.generated, "fallback", "no model: the fallback message")
    eq(sh("git -C " .. q(t.cwd) .. " log -1 --format=%s"), "Update bye.txt", "the fallback names the file")
    local _, ncode = T.commit(t.id, nil)
    eq(ncode, "conflict", "nothing to commit, with or without a message")
    -- names git would write in its own quoting: accents, a renamed file, a long one
    do local f = assert(io.open(t.cwd .. "/r\u{e9}sum\u{e9} de l'\u{e9}t\u{e9}.txt", "w")); f:write("bonjour\n"); f:close() end
    assert(select(2, sh("git -C " .. q(t.cwd) .. " mv hello.txt '\u{e7}a va.txt'")) == 0)
    eq(TMSG.fallback_commit(t.cwd), "Update \u{e7}a va.txt, r\u{e9}sum\u{e9} de l'\u{e9}t\u{e9}.txt", "names are written as they are")
    TMSG.chat_impl = function(_, user) seen = { user = user }; return "Say it in French" end
    assert(TMSG.commit_message(t.cwd))
    ok(seen.user:find("NEW FILES:\nr\u{e9}sum\u{e9} de l'\u{e9}t\u{e9}.txt", 1, true) and seen.user:find("+bonjour", 1, true),
      "the model sees a new file whose name is not ASCII")
    ok(seen.user:find("b/\u{e7}a va.txt", 1, true) and not seen.user:find("\\303", 1, true), "and no quoted names")
    eq(TMSG.subject(("\u{e9}"):rep(60)), ("\u{e9}"):rep(36), "a subject is not cut inside a letter")
    assert(T.commit(t.id, "Say it in French"))
    R.utility = real_utility
    TMSG.chat_impl = function() error("no model in this test") end
  end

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

  -- ---- every command a compound op runs is asked --------------------------------
  do local f = assert(io.open(t.cwd .. "/d.txt", "w")); f:write("d\n"); f:close() end
  perm.rules = { bash = { ["git add*"] = "deny" } }
  local _, adcode = T.commit(t.id, "Add d", { confirmed = true })
  eq(adcode, "forbidden", "a deny on git add refuses the commit (it stages with add -A)")
  perm.rules = { bash = { ["git push origin*"] = "deny" } }
  local _, podcode = T.push(t.id, { confirmed = true })
  eq(podcode, "forbidden", "a deny written as `git push origin*` refuses the push")
  perm.rules = {}
  -- BMUX-238: the pr confirm names both steps the yes covers
  st.mode = "smart"
  local _, prcode, prwhy = T.pr(t.id, { base = "main" })
  eq(prcode, "confirm_required", "pr asks in smart mode")
  ok(tostring(prwhy):find("git push -u origin " .. t.branch, 1, true)
    and tostring(prwhy):find("pr create --head " .. t.branch, 1, true),
    "the pr confirm names the push and the gh pr create step [" .. tostring(prwhy) .. "]")
  os.remove(t.cwd .. "/d.txt")

  -- ---- push never holds the loop, never prompts, and is killed on a timeout ------
  -- A remote that accepts the connection and never says a word: the real ssh
  -- connects to a listener in this process and waits for a banner that never
  -- comes, the way a wedged host behaves.
  if package.config:sub(1, 1) == "/" and select(2, sh("command -v ssh")) == 0 then
    local ship, sched = require("ship"), require("sched")
    local server = uv.new_tcp()
    assert(uv.tcp_bind(server, "127.0.0.1", 0))
    local held = {}
    assert(uv.listen(server, 16, function()
      local c = uv.new_tcp(); uv.accept(server, c); held[#held + 1] = c
    end))
    local port = uv.tcp_getsockname(server).port
    local tag = "hang-" .. tostring(math.random(1, 1e9))
    local old_ssh = os.getenv("GIT_SSH_COMMAND")
    uv.os_unsetenv("GIT_SSH_COMMAND")
    sh("git -C " .. q(t.cwd) .. " remote add slow ssh://git@127.0.0.1:" .. port .. "/" .. tag .. ".git")

    local env = ship.net_env(t.cwd)
    eq(env.GIT_TERMINAL_PROMPT, "0", "push env: no terminal credential prompt")
    ok((env.GIT_SSH_COMMAND or ""):find("BatchMode=yes", 1, true) ~= nil, "push env: ssh in BatchMode")
    ok((env.GIT_SSH_COMMAND or ""):find("ConnectTimeout=", 1, true) ~= nil, "push env: ssh connect timeout")
    uv.os_setenv("GIT_DIR", "/nonexistent")
    eq(ship.net_env(t.cwd).GIT_DIR, nil, "push env: a repo-redirecting variable is dropped")
    uv.os_unsetenv("GIT_DIR")
    -- a LOCAL git child (commit, revert's reset/clean) is scrubbed too: with
    -- GIT_DIR/GIT_WORK_TREE set in our environment, run_git still acts on dir
    -- (BMUX-237; before, only network children were scrubbed)
    local other = t.cwd .. "-other"
    sh("git init -q " .. q(other))
    uv.os_setenv("GIT_DIR", other .. "/.git"); uv.os_setenv("GIT_WORK_TREE", other)
    eq(ship.git_env().GIT_WORK_TREE, nil, "local env: GIT_WORK_TREE is dropped")
    local top = ship.run_git(t.cwd, { "rev-parse", "--show-toplevel" })
    local gdir = ship.run_git(t.cwd, { "rev-parse", "--absolute-git-dir" })
    uv.os_unsetenv("GIT_DIR"); uv.os_unsetenv("GIT_WORK_TREE")
    local want_top = sh("git -C " .. q(t.cwd) .. " rev-parse --show-toplevel")
    eq(((top or ""):gsub("%s+$", "")), want_top, "local run_git ignores GIT_WORK_TREE")
    ok(not (gdir or ""):find(other, 1, true), "local run_git ignores GIT_DIR [" .. tostring(gdir) .. "]")
    uv.os_setenv("GIT_SSH_COMMAND", "ssh -i mykey")
    eq(ship.net_env(t.cwd).GIT_SSH_COMMAND, "ssh -i mykey", "push env: the user's own ssh command is kept")
    uv.os_unsetenv("GIT_SSH_COMMAND")

    local function alive() return select(2, sh("pgrep -f " .. q("[h]" .. tag:sub(2)))) == 0 end   -- [h]: not the shell running pgrep
    -- Turn the loop and the scheduler the way serve does.
    local function drive(limit_ms, until_fn)
      uv.update_time()
      local t0 = uv.now()
      while not until_fn() and uv.now() - t0 < limit_ms do
        if sched.count() > 0 then sched.step(true) else uv.run("once") end
        uv.update_time()
      end
      return uv.now() - t0
    end

    local saved_timeout = T.PUSH_TIMEOUT
    T.PUSH_TIMEOUT = 2
    -- The loop is measured by the longest gap between ticks of a 20 ms timer:
    -- a push on the caller's stack would make one gap as long as the push.
    local ticks, last_tick, max_gap = 0, uv.now(), 0
    local ticker = uv.new_timer()
    uv.timer_start(ticker, 20, 20, function()
      uv.update_time()
      local now = uv.now()
      ticks = ticks + 1
      if now - last_tick > max_gap then max_gap = now - last_tick end
      last_tick = now
    end)

    -- inside a loop callback the waiting form would deadlock: refused
    local cb_code, cb_why
    local once = uv.new_timer()
    uv.timer_start(once, 0, 0, function()
      local _, c2, w2 = T.push(t.id, { remote = "slow", confirmed = true }); cb_code, cb_why = c2, w2
    end)
    drive(2000, function() return cb_code ~= nil end)
    uv.close(once)
    eq(cb_code, "internal", "the waiting form is refused inside a loop callback")
    ok(tostring(cb_why):find("on_done", 1, true) ~= nil, "and says to pass on_done (" .. tostring(cb_why) .. ")")

    local got
    uv.update_time()
    local t0 = uv.now()
    local pend = T.push(t.id, { remote = "slow", confirmed = true,
      on_done = function(r, c, w) got = { r = r, c = c, w = w } end })
    uv.update_time()
    -- The remote never answers, so a push run on this stack could only come
    -- back after its timeout, with on_done already called. That is the proof;
    -- a 1 s wall bound stood in for it and failed on a loaded machine (BTEST-40).
    ok(got == nil, "push with on_done returns at once (" .. (uv.now() - t0) .. " ms, on_done not yet run)")
    eq(pend and pend.pending, true, "push with on_done is pending")
    ok(T.pushing(t.id), "the push is in flight")
    local _, bcode2 = T.push(t.id, { remote = "slow", confirmed = true, on_done = function() end })
    eq(bcode2, "busy", "a second push of the same thread is refused while one runs")
    local _, bcode3 = T.commit(t.id, "meanwhile", { confirmed = true, on_done = function() end })
    eq(bcode3, "busy", "so is a commit")
    last_tick, max_gap = uv.now(), 0
    -- the remote holds every connection open: a push that is never killed
    -- never ends, so these bounds only have to sit well inside the drive
    local took = drive(60000, function() return got ~= nil end)
    ok(got ~= nil, "on_done ran")
    got = got or {}
    eq(got.c, "internal", "a hung remote fails the push")
    ok(tostring(got.w):find("timed out", 1, true) ~= nil, "and says it timed out (" .. tostring(got.w) .. ")")
    -- ls-remote (ship's default-branch question) and the push each get the timeout
    ok(took < 30000, "the push was killed near its timeout (" .. took .. " ms)")
    -- a push on the loop's stack is one gap as long as the whole push
    ok(ticks >= 5 and max_gap < math.max(1000, took / 2), string.format(
      "the loop kept turning while the push hung (%d ticks, longest gap %d ms of %d)", ticks, max_gap, took))
    ok(not T.pushing(t.id), "nothing in flight after it")
    drive(1500, function() return not alive() end)
    ok(not alive(), "the hung ssh is dead after the timeout")

    -- shutdown kills a push in flight
    T.PUSH_TIMEOUT = 60
    got = nil
    assert(T.push(t.id, { remote = "slow", confirmed = true,
      on_done = function(r, c, w) got = { r = r, c = c, w = w } end }))
    local seen_ssh = false
    drive(8000, function() seen_ssh = alive(); return seen_ssh end)
    ok(seen_ssh, "the push's ssh is running")
    ok(T.shutdown() >= 1, "shutdown signals the push")
    drive(5000, function() return got ~= nil and not alive() end)
    ok(got and got.c == "internal", "on_done hears the push was stopped")
    ok(not alive(), "shutdown killed the push's ssh")

    -- the waiting form (no on_done, main thread) is bounded by the same timeout
    T.PUSH_TIMEOUT = 2
    uv.update_time()
    local w0 = uv.now()
    local _, scode, swhy = T.push(t.id, { remote = "slow", confirmed = true })
    uv.update_time()
    eq(scode, "internal", "the waiting form fails on a hung remote too")
    ok(uv.now() - w0 < 9000 and tostring(swhy):find("timed out", 1, true) ~= nil,
      "and returns after the timeout (" .. tostring(swhy) .. ")")

    -- commit through on_done (the console's form)
    do local f = assert(io.open(t.cwd .. "/e.txt", "w")); f:write("e\n"); f:close() end
    local cgot
    local cp = T.commit(t.id, "Add e", { confirmed = true, on_done = function(r, c, w) cgot = { r = r, c = c, w = w } end })
    eq(cp and cp.pending, true, "commit with on_done is pending")
    drive(10000, function() return cgot ~= nil end)
    ok(cgot and cgot.r and #cgot.r.sha >= 40, "and lands (" .. tostring(cgot and cgot.w) .. ")")
    ok(sh("git -C " .. q(t.cwd) .. " log -1 --format=%B"):find("Boggart-Thread: " .. t.id, 1, true) ~= nil,
      "with the thread trailer")

    T.PUSH_TIMEOUT = saved_timeout
    uv.timer_stop(ticker); uv.close(ticker)
    sh("git -C " .. q(t.cwd) .. " remote remove slow")
    for _, c in ipairs(held) do pcall(uv.close, c) end
    uv.close(server)
    if old_ssh then uv.os_setenv("GIT_SSH_COMMAND", old_ssh) end
  end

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
    local sdir = dofile(original .. "/tests/scratch_guard.lua").dir("tops")
    local sock = sdir .. "/s"
    assert(control.start{ socket = sock })
    local jobs = {}
    local h_ = bog.events.on("serve:prompt", function(_, ev) jobs[#jobs + 1] = ev end, { desc = "test" })
    control.enqueue_prompt("hi", "test", { sid = 7 })
    eq(jobs[1] and jobs[1].sid, "7", "enqueue_prompt puts the sid on the job")
    eq(jobs[1] and jobs[1].source, "test", "and the source")
    control.enqueue_prompt("hi", "test")
    eq(jobs[2] and jobs[2].sid, nil, "no sid: the active session")
    local jid = control.enqueue_prompt("x", "test")
    ok(jid ~= nil and jobs[3] and jobs[3].id == jid and jobs[3].text == "x", "enqueue_prompt returns the id of the job it queued")
    for _, bad in ipairs({ "", false }) do
      local none, why = control.enqueue_prompt(bad, "test")
      ok(none == nil and type(why) == "string", "enqueue_prompt refuses " .. string.format("%q", bad))
    end
    eq(#jobs, 3, "and queues nothing for it")
    jobs[3] = nil
    -- control.cancel is what POST /cancel calls
    local was = bog.cancel
    bog.cancel = false
    control.cancel()
    eq(bog.cancel, true, "control.cancel sets bog.cancel")
    bog.cancel = false
    local c = require("proc").run("curl -sS --max-time 5 --unix-socket " .. q(sock) .. " -X POST http://localhost/cancel", 8)
    ok(c.out:find('"cancelled":true', 1, true) ~= nil, "POST /cancel answers cancelled [" .. c.out .. "]")
    eq(bog.cancel, true, "and cancels the same way")
    bog.cancel = was
    local r = require("proc").run("curl -sS --max-time 5 --unix-socket " .. q(sock)
      .. " -H 'content-type: application/json' -X POST -d '{\"text\":\"x\",\"sid\":\"" .. tostring(hs) .. "\"}' http://localhost/prompt", 8)
    ok(r.out:find('"accepted":true', 1, true) ~= nil, "POST /prompt with a sid is accepted [" .. r.out .. "]")
    eq(jobs[3] and jobs[3].sid, tostring(hs), "POST /prompt passes the sid on")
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
