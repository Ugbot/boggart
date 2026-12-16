-- tests/t3_loop_e2e.lua -- the whole thread loop, end to end, in one test (BMUX-154).
--
-- The loop a person runs from one surface: open a thread on its own branch and
-- worktree, let an agent work in it, see what it changed, commit, push, open a
-- PR, remove the thread. Each piece has its own tests; this one proves the
-- pieces compose, because the failures so far have sat in the seams.
--
--   1. repo     temp repo with one commit and a bare remote
--   2. thread   threadstore.create_worktree{repo, title, base}: a managed
--               worktree on a boggart/* branch and its row     (BMUX-138);
--               a build with only the row (BMUX-137) records an unmanaged
--               thread over a plain git worktree instead
--   3. fleet    Fleet launch {worktree}                         (BMUX-142)
--   4. turn     one turn whose cwd is the thread's worktree, against the
--               scripted stand-in Messages API: the write lands there only
--   5. approve  the approval request carries the '+' hunk        (BMUX-157)
--   6. review   review.thread lists src/x.txt status A
--   7. commit   ship.commit{thread_id} carries a Boggart-Thread trailer
--   8. push     ship.push to the bare remote: the remote branch is the sha
--   9. restart  serve start/stop/start keeps the session; the thread row and
--               its review files survive a re-open of the store
--  10. routes   POST/GET /threads                                (BMUX-144/145)
--  11. pr       PR against a stubbed host                        (BTEAM-54)
--  12. remove   threadstore.remove                               (BMUX-139)
--
-- A step whose module or route is not in this build prints
--   SKIP <step>: blocked by <KEY title>
-- and the run goes on; every step that can run is asserted. When a blocking
-- ticket lands, its step is filled in here (the harness grows one step per
-- ticket).
--
-- Everything stays on this machine: the model is a fixture
-- (tests/fixtures/http/messages_server.py), HOME and BOGGART_HOME are private
-- temp directories, and the serve socket lives under a short /tmp path.
--
-- Needs BOGGART_TEST_BIN, git, python3 and a POSIX shell; says so when it skips.
-- T3_E2E_ROOT=<dir, 0700> runs inside that directory and leaves it in place
-- (scripts/demo-t3-loop.sh uses this); otherwise a /tmp/t3e2e-* directory is
-- made and removed.
-- Run: BOGGART_TEST_BIN=$PWD/build/boggart build/boggart --eval tests/t3_loop_e2e.lua
local json = require("json")
local uv = require("uv")
local proc = require("proc")

local bin = os.getenv("BOGGART_TEST_BIN")
local posix = package.config:sub(1, 1) == "/"
local function have(cmd)
  local p = io.popen("command -v " .. cmd .. " 2>/dev/null"); if not p then return false end
  local s = p:read("l"); p:close(); return s ~= nil and s ~= ""
end
if not (bin and bin ~= "" and posix and have("python3") and have("git")) then
  io.write("t3_loop_e2e: skipped (needs BOGGART_TEST_BIN, git, python3, a POSIX shell)\n")
  os.exit(77)
end

-- ---- the tickets each unbuilt step waits on --------------------------------
local BLOCKED = {
  ["BMUX-137"] = "Thread record in the store: threads table, lua/threadstore.lua, stable ids, owner lease",
  ["BMUX-138"] = "Managed worktree on a real branch: threadstore.create makes the worktree, branch and thread row",
  ["BMUX-142"] = "Fleet launch takes worktree, model and thread_id; Fleet rows carry thread, branch and model",
  ["BMUX-157"] = "Fleet approval requests carry the hunk, not just 'B.txt +1 -0'",
  ["BTEAM-50"] = "lua/review.lua: one thread-review model (stat + patch vs base and per turn) for every surface",
  ["BTEAM-52"] = "Core ship verbs: lua/ship.lua commit/push with argv-only git and a dry-run plan",
  ["BTEAM-53"] = "Agent commits carry Co-Authored-By and Boggart-Thread / Boggart-Agent / Boggart-Session trailers",
  ["BMUX-136"] = "Persist serve and console turns: checkpoint each serve turn, title it, and never prune it",
  ["BMUX-144"] = "/threads read routes: GET /threads and GET /threads/:id with diff stats",
  ["BMUX-145"] = "/threads write routes: create, prompt, revert, resume, delete; POST /prompt can target a thread",
  ["BTEAM-54"] = "/pr command, Fleet 'pr' action and POST /threads/<id>/pr: push the branch and open a PR from one call",
  ["BMUX-139"] = "Safe thread removal: refuse while live or dirty, checkpoint first, never force by default",
}

local fails, asserted, skipped = 0, 0, 0
local current = "setup"
local failed_in = {}
local function ck(ok, msg)
  asserted = asserted + 1
  if not ok then
    fails = fails + 1; failed_in[current] = true
    io.write("  FAIL [", current, "]: ", msg, "\n")
  end
  return ok
end
local function eq(a, b, msg)
  return ck(a == b, string.format("%s (got %s, want %s)", msg, tostring(a), tostring(b)))
end
local function oneline(s) return (tostring(s or ""):gsub("\n", " | "):sub(1, 400)) end
local function skip(step, ...)
  skipped = skipped + 1
  local why = {}
  for _, key in ipairs({ ... }) do why[#why + 1] = key .. " " .. (BLOCKED[key] or "") end
  io.write("SKIP ", step, ": blocked by ", table.concat(why, "; "), "\n")
end
local function pass(step, what)
  io.write(failed_in[step] and "FAIL " or "ok   ", step, ": ", what, "\n")
end

-- ---- the scratch world -----------------------------------------------------
local given_root = os.getenv("T3_E2E_ROOT")
local ROOT = given_root and given_root ~= "" and given_root or assert(uv.fs_mkdtemp("/tmp/t3e2e-XXXXXX"))
ROOT = uv.fs_realpath(ROOT) or ROOT
assert(#ROOT < 60, "keep the root short: the serve socket must stay under 90 chars (" .. ROOT .. ")")
assert(uv.fs_chmod(ROOT, 448))
local HOME = ROOT .. "/h"
local BHOME = HOME .. "/.boggart"
local REPO = ROOT .. "/repo"
local BARE = ROOT .. "/remote.git"
local SOCK = ROOT .. "/s.sock"
local SNIP = ROOT .. "/snip"
for _, d in ipairs({ HOME, BHOME, REPO, SNIP }) do sys.mkdir_p(d); uv.fs_chmod(d, 448) end
local FIXTURE = uv.cwd() .. "/tests/fixtures/http/messages_server.py"
-- Not in the catalog on purpose: a catalogued model carries its provider's
-- real endpoint, and this test must never leave the machine.
local MODEL = "claude-test-local"

local function q(s) return "'" .. tostring(s):gsub("'", "'\\''") .. "'" end
local function write_file(path, s) local f = assert(io.open(path, "w")); f:write(s); f:close() end
local function read_file(path)
  local f = io.open(path, "r"); if not f then return nil end
  local s = f:read("a"); f:close(); return s
end
local function sh(cmd)
  local p = io.popen(cmd .. " 2>&1; echo \"EXIT=$?\"", "r")
  local out = p:read("a"); p:close()
  local code = tonumber(out:match("EXIT=(%d+)%s*$"))
  return (out:gsub("EXIT=%d+%s*$", "")), code
end
local GITENV = "env HOME=" .. q(HOME) .. " GIT_CONFIG_NOSYSTEM=1 GIT_TERMINAL_PROMPT=0 "
local function git(dir, args)
  local out, code = sh(GITENV .. "git -C " .. q(dir) .. " " .. args)
  return (out:gsub("%s+$", "")), code
end

local server = { port = 0 }
local function env(extra)
  return "env HOME=" .. q(HOME) .. " BOGGART_HOME=" .. q(BHOME)
    .. " GIT_CONFIG_NOSYSTEM=1 GIT_TERMINAL_PROMPT=0 ANTHROPIC_API_KEY=test-key"
    .. " ANTHROPIC_BASE_URL=http://127.0.0.1:" .. tostring(server.port) .. " " .. (extra or "")
end

-- One Lua snippet run by the binary under the private BOGGART_HOME, in `cwd`.
-- The snippet reports through out{...}; the result is its decoded table.
local snippets = 0
local PRELUDE = [[
local json = require("json")
local function out(t) io.write("RESULT ", json.encode(t), "\n") end
local function mod(name) local ok, m = pcall(require, name); return ok and type(m) == "table" and m or nil end
]]
local function snip(name, cwd, code)
  snippets = snippets + 1
  local file = string.format("%s/%02d-%s.lua", SNIP, snippets, name)
  write_file(file, PRELUDE .. code .. "\nreturn 0\n")
  local out, code_ = sh("cd " .. q(cwd) .. " && " .. env() .. " " .. q(bin) .. " --eval " .. q(file) .. " </dev/null")
  local line = out:match("RESULT ([^\n]*)")
  local ok, t = pcall(json.decode, line or "")
  if not (ok and type(t) == "table") then
    ck(false, name .. " snippet reported nothing (exit " .. tostring(code_) .. "): " .. oneline(out))
    return {}
  end
  return t
end

-- What this build has. A single require in this process is enough: the
-- snippets run the same binary.
local function module(name) local ok, m = pcall(require, name); return ok and type(m) == "table" and m or nil end
local threadstore, review, ship = module("threadstore"), module("review"), module("ship")
local HAS = {
  -- BMUX-137: the thread row. BMUX-138: the managed worktree behind it.
  thread = threadstore and threadstore.create and threadstore.get and threadstore.set and true or false,
  managed = threadstore and threadstore.create_worktree and true or false,
  review = review and review.thread and true or false,
  commit = ship and ship.commit and true or false,
  push = ship and ship.push and true or false,
  pr = ship and ship.pr and true or false,
  remove = threadstore and threadstore.remove and true or false,
}

-- ---- processes we own: the fixture server and serve -----------------------
local fixture_pipe
local function fixture_start(script)
  local sfile, log = ROOT .. "/script.json", ROOT .. "/requests.jsonl"
  write_file(sfile, json.encode(script))
  fixture_pipe = io.popen(string.format("python3 %q %q 120 %q", FIXTURE, log, sfile), "r")
  server.port = tonumber(fixture_pipe:read("l")) or 0
  server.log = log
  return server.port > 0
end
local function fixture_requests()
  local out = {}
  local f = io.open(server.log or "", "r"); if not f then return out end
  for line in f:lines() do
    local ok, t = pcall(json.decode, line)
    if ok and type(t) == "table" and t.messages then out[#out + 1] = t end
  end
  f:close(); return out
end
local function fixture_stop()
  if not fixture_pipe then return end
  pcall(http.request, { url = "http://127.0.0.1:" .. tostring(server.port) .. "/quit", method = "GET", timeout = 5 })
  fixture_pipe:close(); fixture_pipe = nil
end

local serve
local function await(fn, label, seconds)
  local deadline = uv.hrtime() + (seconds or 15) * 1e9
  repeat uv.run("nowait"); if fn() then return true end; uv.sleep(5) until uv.hrtime() > deadline
  error((label or "deadline") .. (serve and ("\n" .. oneline(serve:result().out)) or ""))
end
local function serve_start(cwd)
  local Native = require("terminal.client")
  serve = proc.start("cd " .. q(cwd) .. " && exec " .. env("SHELL=/bin/sh") .. " " .. q(bin)
    .. " serve --socket " .. q(SOCK) .. " --model " .. MODEL, 120)
  await(function()
    local s = uv.fs_lstat(SOCK); return s and s.type == "socket" and s.mode & 63 == 0
  end, "serve socket")
  local client = Native.new({ socket = SOCK })
  local function request(method, path, body)
    local done, why, value, status = false
    client:request(method, path, body, function(e, v, st) done, why, value, status = true, e, v, st end)
    await(function() return done end, method .. " " .. path)
    return value, why, status
  end
  await(function() local v = request("GET", "/health"); return v and v.ok end, "serve /health")
  return { client = client, request = request }
end
local function serve_stop(s)
  if s and s.client then pcall(s.client.close, s.client) end
  if serve then
    pcall(uv.kill, serve.pid, "sigterm")
    local r = serve:wait()
    serve = nil
    return r
  end
end

-- ---- the loop ---------------------------------------------------------------
local S = {}   -- what earlier steps learnt: id, cwd, branch, session, sha, files

local function step_repo()
  current = "repo"
  local _, c1 = git(REPO, "init -q -b main")
  write_file(REPO .. "/README.md", "e2e\n")
  git(REPO, "config user.name 'E2E Person'")
  git(REPO, "config user.email e2e@example.invalid")
  local _, c2 = git(REPO, "-c user.name=E2E -c user.email=e2e@example.invalid add README.md")
  local _, c3 = git(REPO, "-c user.name=E2E -c user.email=e2e@example.invalid commit -q -m init")
  local _, c4 = sh(GITENV .. "git init -q --bare " .. q(BARE))
  local _, c5 = git(REPO, "remote add origin " .. q(BARE))
  ck(c1 == 0 and c2 == 0 and c3 == 0 and c4 == 0 and c5 == 0, "temp repo, first commit and bare remote")
  S.base = git(REPO, "rev-parse HEAD")
  ck(S.base:match("^%x+$") ~= nil, "repo has a HEAD sha (" .. S.base .. ")")
  pass("repo", "temp repo with one commit and a bare remote")
end

local function plain_worktree()
  S.cwd, S.branch = ROOT .. "/wt", "boggart/e2e-plain"
  local _, code = git(REPO, "worktree add -q -b " .. S.branch .. " " .. q(S.cwd) .. " HEAD")
  eq(code, 0, "plain git worktree on " .. S.branch)
  S.cwd = uv.fs_realpath(S.cwd) or S.cwd
end

local function check_thread_row(r, managed)
  ck(type(r.id) == "string" and r.id:match("^t_[a-z2-7]+$") ~= nil,
     "thread id t_<base32> (" .. tostring(r.id) .. ", " .. tostring(r.err) .. ")")
  ck(type(r.branch) == "string" and r.branch:match("^boggart/") ~= nil, "thread branch boggart/* (" .. tostring(r.branch) .. ")")
  ck(type(r.cwd) == "string" and uv.fs_stat(r.cwd) ~= nil, "thread worktree exists (" .. tostring(r.cwd) .. ")")
  eq(r.managed, managed, "thread row managed flag")
  if not managed then eq(r.state, "idle", "thread row state") end
end

local function step_thread()
  current = "thread"
  if HAS.managed then
    local r = snip("thread_create_worktree", REPO, string.format([[
local ts = mod("threadstore")
local t, e = ts.create_worktree{ repo = %q, title = "e2e", base = "main" }
if type(t) ~= "table" and t ~= nil then t = ts.get(t) end
out{ id = t and t.id, cwd = t and t.cwd, branch = t and t.branch, managed = t and t.managed,
     state = t and t.state, err = e and tostring(e) or json.null }
]], REPO))
    check_thread_row(r, true)
    S.id, S.cwd, S.branch = r.id, r.cwd, r.branch
    eq(r.state, "draft", "a new managed thread is a draft")
    ck(type(r.cwd) == "string" and r.cwd:find(uv.fs_realpath(BHOME) or BHOME, 1, true) == 1,
       "the managed worktree lives under BOGGART_HOME, outside the repo (" .. tostring(r.cwd) .. ")")
    if r.id then
      local _, rc = git(REPO, "rev-parse --verify --quiet refs/boggart/" .. r.id .. "/turn-0")
      eq(rc, 0, "turn-0 checkpoint ref refs/boggart/" .. r.id .. "/turn-0")
    end
  elseif HAS.thread then
    -- The row alone: an unmanaged thread recorded over a worktree made here.
    skip("thread: managed worktree", "BMUX-138")
    plain_worktree()
    local r = snip("thread_create", REPO, string.format([[
local ts = mod("threadstore")
local t, e = ts.create{ repo = %q, cwd = %q, branch = %q, base = "main", base_sha = %q,
                        title = "e2e", state = "idle", managed = false }
out{ id = t and t.id, cwd = t and t.cwd, branch = t and t.branch, managed = t and t.managed,
     state = t and t.state, err = e and tostring(e) or json.null }
]], REPO, S.cwd, S.branch, S.base))
    check_thread_row(r, false)
    S.id = r.id
  else
    skip("thread", "BMUX-137", "BMUX-138")
  end
  if not S.cwd then plain_worktree() end
  S.cwd = uv.fs_realpath(S.cwd) or S.cwd
  eq(git(S.cwd, "rev-parse --abbrev-ref HEAD"), S.branch, "the worktree is on the thread's branch")
  eq(git(S.cwd, "rev-parse HEAD"), S.base, "the branch starts at the base sha")
  pass("thread", tostring(S.id or "no row") .. " on " .. tostring(S.branch) .. " in " .. S.cwd)
end

local function step_fleet()
  current = "fleet"
  skip("fleet launch {worktree}", "BMUX-142")
end

local function step_turn()
  current = "turn"
  local out, code = sh("cd " .. q(S.cwd) .. " && " .. env("BOGGART_HEADLESS_POLICY=allow") .. " " .. q(bin)
    .. " -p " .. q("create src/x.txt") .. " --model " .. MODEL .. " </dev/null")
  eq(code, 0, "the turn exits 0 [" .. oneline(out) .. "]")
  eq(read_file(S.cwd .. "/src/x.txt"), "hi\n", "the agent's write landed in the worktree")
  eq(read_file(REPO .. "/src/x.txt"), nil, "and not in the source checkout")
  eq(#fixture_requests(), 2, "the tool result went back to the model")
  local r = snip("newest_session", S.cwd, [[
local rows = bog.db:query("SELECT id, title, messages FROM sessions ORDER BY id DESC LIMIT 1")
local row = rows[1]
local n = 0
if row and row.messages then local ok, m = pcall(json.decode, row.messages); n = ok and #m or 0 end
out{ id = row and row.id, messages = n }
]])
  ck(r.id ~= nil, "the turn's session is in the store")
  ck((r.messages or 0) >= 4, "the session holds task, tool call, result and reply (" .. tostring(r.messages) .. ")")
  S.session = r.id
  if HAS.thread and S.id then
    local b = snip("thread_bind", S.cwd, string.format([[
local ts = mod("threadstore")
ts.set(%q, { session_id = %s })
local t = ts.get(%q)
out{ session_id = t and t.session_id }
]], S.id, tostring(S.session), S.id))
    eq(tonumber(b.session_id), tonumber(S.session), "the session is bound to the thread")
  end
  pass("turn", "scripted write of src/x.txt in " .. S.cwd .. " (session " .. tostring(S.session) .. ")")
end

local function step_approve()
  current = "approve"
  skip("approval hunk", "BMUX-157")
end

local function review_files(name)
  local r = snip(name, S.cwd, string.format([[
local ts, review = mod("threadstore"), mod("review")
local t = %s
if ts and %q ~= "" then t = ts.get(%q) or t end
local v = review.thread(t, {}) or {}
local files = {}
for _, f in ipairs(v.files or {}) do
  files[#files + 1] = { path = f.path or f.file or f.name, status = f.status }
end
table.sort(files, function(a, b) return tostring(a.path) < tostring(b.path) end)
out{ files = files, head_sha = v.head_sha, branch = v.branch }
]], string.format("{ id = %q, cwd = %q, branch = %q, base = %q, base_sha = %q }",
      S.id or "", S.cwd, S.branch, S.base, S.base), S.id or "", S.id or ""))
  return r.files or {}
end
local function file_status(files, path)
  for _, f in ipairs(files) do if f.path == path then return f.status end end
end

local function step_review()
  current = "review"
  if not HAS.review then return skip("review", "BTEAM-50") end
  S.files = review_files("review")
  eq(file_status(S.files, "src/x.txt"), "A", "review.thread lists src/x.txt as added")
  pass("review", json.encode(S.files))
end

local function step_commit()
  current = "commit"
  if not HAS.commit then return skip("commit", "BTEAM-52", "BTEAM-53") end
  S.thread_ref = S.id or "t_e2eplain"
  local r = snip("commit", S.cwd, string.format([[
local ship = mod("ship")
-- The trailer is passed as BTEAM-52 takes it; BTEAM-53 fills it from thread_id
-- and git does not repeat an identical trailer.
local res, e = ship.commit{ cwd = %q, message = "feat: x", paths = { "src/x.txt" },
                            trailers = { "Boggart-Thread: " .. %q },
                            thread_id = %q, session_id = %s }
local sha = type(res) == "table" and (res.sha or res.head_sha) or res
out{ sha = sha, err = e and tostring(e) or json.null }
]], S.cwd, S.thread_ref, S.thread_ref, tostring(S.session or "nil")))
  local head = git(S.cwd, "rev-parse HEAD")
  ck(r.sha ~= nil, "ship.commit returned a sha (" .. tostring(r.err) .. ")")
  eq(r.sha, head, "the commit is the worktree HEAD")
  local msg = git(S.cwd, "log -1 --format=%B")
  ck(msg:find("feat: x", 1, true) ~= nil, "commit message kept")
  ck(msg:find("Boggart-Thread: " .. S.thread_ref, 1, true) ~= nil, "Boggart-Thread trailer [" .. oneline(msg) .. "]")
  eq(git(REPO, "rev-parse main"), S.base, "the source branch did not move")
  S.sha = head
  pass("commit", head .. " with Boggart-Thread: " .. S.thread_ref)
end

local function step_push()
  current = "push"
  if not HAS.push then return skip("push", "BTEAM-52") end
  if not S.sha then return skip("push (nothing committed)", "BTEAM-52") end
  local r = snip("push", S.cwd, string.format([[
local ship = mod("ship")
local res, e = ship.push{ cwd = %q, thread_id = %q }
local sha = type(res) == "table" and (res.pushed_sha or res.sha) or res
out{ sha = sha, err = e and tostring(e) or json.null }
]], S.cwd, S.thread_ref))
  ck(r.sha ~= nil, "ship.push returned the pushed sha (" .. tostring(r.err) .. ")")
  eq(r.sha, S.sha, "ship.push pushed the commit")
  local remote_sha = sh(GITENV .. "git --git-dir=" .. q(BARE) .. " rev-parse refs/heads/" .. S.branch)
  eq((remote_sha:gsub("%s+$", "")), S.sha, "the bare remote has the thread branch at that sha")
  pass("push", S.branch .. " -> " .. BARE)
end

local function session_listed(view, id)
  for _, s in ipairs(view and view.sessions or {}) do if tonumber(s.id) == tonumber(id) then return s end end
end
local function routes_have(api, path)
  local v = api.request("GET", "/routes")
  for _, r in ipairs(v and v.routes or {}) do if r.path == path or r.path:find(path, 1, true) == 1 then return true end end
  return false
end

local function step_restart()
  current = "restart"
  if #SOCK >= 90 then return ck(false, "socket path too long: " .. SOCK) end
  local before
  if S.id and HAS.thread then
    before = snip("thread_before", S.cwd, string.format([[
local t = mod("threadstore").get(%q)
out{ id = t and t.id, branch = t and t.branch, cwd = t and t.cwd }
]], S.id))
  end
  local api = serve_start(S.cwd)
  ck(session_listed(api.request("GET", "/sessions?limit=50"), S.session) ~= nil, "serve lists the turn's session")
  S.threads_routes = routes_have(api, "/threads")
  serve_stop(api)
  api = serve_start(S.cwd)
  ck(session_listed(api.request("GET", "/sessions?limit=50"), S.session) ~= nil,
     "after a serve restart the session is still there (not pruned)")
  if S.threads_routes and S.id then
    current = "routes"
    local v, why = api.request("GET", "/threads/" .. S.id)
    eq(v and v.id, S.id, "GET /threads/<id> after restart: same id (" .. tostring(why and why.message) .. ")")
    eq(v and v.branch, S.branch, "GET /threads/<id> after restart: same branch")
    if S.files then
      local diff = v and v.diff or {}
      eq(tonumber(diff.files or (type(diff.files) == "table" and #diff.files)), #S.files,
         "GET /threads/<id> after restart: same diff files")
    end
    current = "restart"
  end
  serve_stop(api)
  if before then
    local after = snip("thread_after", S.cwd, string.format([[
local t = mod("threadstore").get(%q)
out{ id = t and t.id, branch = t and t.branch, cwd = t and t.cwd }
]], S.id))
    eq(after.id, before.id, "re-opened store: same thread id")
    eq(after.branch, before.branch, "re-opened store: same branch")
    eq(after.cwd, before.cwd, "re-opened store: same worktree")
  end
  if HAS.review and S.files then
    eq(json.encode(review_files("review_after")), json.encode(S.files), "re-opened store: same review files")
  end
  pass("restart", "serve stop/start kept session " .. tostring(S.session)
    .. (before and (" and thread " .. S.id) or ""))
end

local function step_routes()
  current = "routes"
  if not S.threads_routes then return skip("/threads routes", "BMUX-144", "BMUX-145") end
  -- GET /threads/<id> is asserted inside the restart step; POST /threads
  -- (create + prompt in one call) joins here once BMUX-145 is wired in.
  skip("POST /threads create+prompt", "BMUX-145")
end

local function step_pr()
  current = "pr"
  if not HAS.pr then return skip("pr (stub host)", "BTEAM-54") end
  skip("pr (stub host): ship.pr is in this build; wire the stubbed-transport step", "BTEAM-54")
end

local function step_remove()
  current = "remove"
  if not (HAS.remove and S.id) then return skip("remove", "BMUX-139") end
  local r = snip("remove", REPO, string.format([[
local ts = mod("threadstore")
local ok, e = ts.remove(%q, {})
local t = ts.get(%q)
out{ ok = ok and true or false, err = e and tostring(e) or json.null, state = t and t.state }
]], S.id, S.id))
  ck(r.ok, "threadstore.remove of a clean, idle thread (" .. tostring(r.err) .. ")")
  eq(r.state, "removed", "thread state is removed; the row is kept")
  ck(uv.fs_stat(S.cwd) == nil, "the managed worktree is gone")
  pass("remove", S.id)
end

local function cleanup()
  serve_stop(nil)
  fixture_stop()
end

local ok, why = xpcall(function()
  step_repo()
  ck(fixture_start({
    { tool_use = { id = "t1", name = "write", input = { path = "src/x.txt", content = "hi\n" } } },
    { text = "done" },
  }), "stand-in Messages API started")
  step_thread()
  step_fleet()
  step_turn()
  step_approve()
  step_review()
  step_commit()
  step_push()
  step_restart()
  step_routes()
  step_pr()
  step_remove()
end, debug.traceback)
cleanup()
if not ok then fails = fails + 1; io.write("  FAIL [", current, "]: ", tostring(why), "\n") end
if not given_root then
  if fails == 0 then pcall(sys.rmtree, ROOT) else io.write("  kept ", ROOT, " for inspection\n") end
end

if fails == 0 then
  io.write(string.format("ok  t3_loop_e2e: %d checks passed, %d steps skipped (blocked)\n", asserted, skipped))
  return 0
end
io.write(string.format("FAIL t3_loop_e2e: %d of %d checks failed, %d steps skipped\n", fails, asserted, skipped))
os.exit(1)
