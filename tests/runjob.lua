-- runjob.lua -- a headless coding job on a managed thread (lua/runjob.lua).
--
-- Real binary, real git, a stand-in Messages API (tests/fixtures/http/
-- messages_server.py) playing a script:
--
--   * resolve_repo admits allowed roots and URL prefixes only (realpath, so a
--     ../ escape is caught; a URL with a dot segment, '%' or a symlink out of
--     its prefix is refused); a URL is cloned once into $BOGGART_HOME/repos
--   * a job writes in its own worktree on a boggart/ branch; the source
--     checkout stays clean; verify judges by exit code; PASS commits with the
--     Boggart-Thread trailer; FAIL keeps the patch and does not commit; no
--     verify command is UNVERIFIED
--   * a patch over max_patch comes back as patch_ref, readable in chunks
--     byte-identical; so does one that is not UTF-8, and one too large to
--     return whole is not returned in part
--   * cancel stops the agent child and the tool process it started
--   * two jobs on one repo get two worktrees
--   * the agent child's commands run in its parent's sandbox
--   * a kept branch gets a -2 suffix under branch_fallback; a cancel or a
--     deadline during verify kills it and commits nothing; an agent-settings
--     refusal leaves no worktree or branch
--
-- Needs BOGGART_TEST_BIN (CMake sets it), git and python3; exits 77 without.
local json = require("json")
local uv = require("uv")

local passed, failed = 0, 0
local function ok(c, name) if c then passed = passed + 1 else failed = failed + 1; io.write("FAIL: ", name, "\n") end end
local function eq(a, b, name)
  ok(a == b, string.format("%s (got %s, want %s)", name, tostring(a), tostring(b)))
end
local function q(s) return "'" .. tostring(s):gsub("'", "'\\''") .. "'" end
local function sh(cmd)
  local p = io.popen(cmd .. " 2>&1; echo \"::$?\"")
  local out = p:read("a"); p:close()
  local body, code = out:match("^(.-)::(%d+)%s*$")
  return ((body or out):gsub("%s+$", "")), tonumber(code)
end
local function read_file(p) local f = io.open(p, "rb"); if not f then return nil end local s = f:read("a"); f:close(); return s end
local function write_file(p, s) local f = assert(io.open(p, "wb")); f:write(s); f:close() end

local bin = os.getenv("BOGGART_TEST_BIN")
if not (bin and bin ~= "" and package.config:sub(1, 1) == "/") then
  io.write("runjob: skipped (needs BOGGART_TEST_BIN and a POSIX system)\n"); os.exit(77)
end
if select(2, sh("git --version")) ~= 0 or select(2, sh("python3 -c 1")) ~= 0 then
  io.write("runjob: skipped (needs git and python3)\n"); os.exit(77)
end

local cwd = uv.cwd()
local tmp = os.tmpname(); os.remove(tmp)
assert(sys.mkdir_p(tmp .. "_rj"))
local root = assert(uv.fs_realpath(tmp .. "_rj"))
bog.userdir = root .. "/home"
assert(sys.mkdir_p(bog.userdir))
if bog.db then bog.db:close() end
bog.db = nil
bog.store.open()

local runjob = require("runjob")
local review = require("review")

-- a one-commit repo under root/repos
local allowed = root .. "/repos"
local repo = allowed .. "/proj"
assert(sys.mkdir_p(repo))
local G = "git -C " .. q(repo) .. " "
assert(select(2, sh(G .. "init -q -b main")) == 0)
sh(G .. "config user.name t"); sh(G .. "config user.email t@example.invalid"); sh(G .. "config commit.gpgsign false")
write_file(repo .. "/README", "hello\n")
assert(select(2, sh(G .. "add README && " .. G .. "commit -q -m init")) == 0)
local outside = root .. "/elsewhere"
assert(sys.mkdir_p(outside))

-- ---- resolve_repo -----------------------------------------------------------
local policy = { roots = { allowed }, urls = { "file://" .. root .. "/bare/" } }
local r1 = runjob.resolve_repo(repo, policy)
ok(r1 and r1.path == repo and r1.base_default == "HEAD", "an allowed local repo resolves to its real path")
local r2, e2 = runjob.resolve_repo(outside, policy)
ok(r2 == nil and tostring(e2):find("not in the allowed roots", 1, true), "a repo outside the roots is refused")
local r3, e3 = runjob.resolve_repo(allowed .. "/../elsewhere", policy)
ok(r3 == nil and tostring(e3):find("not in the allowed roots", 1, true), "a ../ escape is refused (" .. tostring(e3) .. ")")
local r4, e4 = runjob.resolve_repo("relative/path", policy)
ok(r4 == nil and tostring(e4):find("absolute", 1, true), "a relative path is refused")
local r5, e5 = runjob.resolve_repo("https://example.invalid/x.git", policy)
ok(r5 == nil and tostring(e5):find("not in the allowed list", 1, true), "a URL outside the allow-list is refused")
local r6 = runjob.resolve_repo("--upload-pack=x", policy)
ok(r6 == nil, "an option-looking repo is refused")
-- a URL: cloned once, fetched after
assert(select(2, sh("git clone -q --bare " .. q(repo) .. " " .. q(root .. "/bare/proj.git"))) == 0)
local url = "file://" .. root .. "/bare/proj.git"
local u1, ue1 = runjob.resolve_repo(url, policy)
ok(u1 and u1.url == url and u1.path:find(bog.userdir .. "/repos/proj-", 1, true) == 1,
   "an allowed URL is cloned under BOGGART_HOME/repos (" .. tostring(u1 and u1.path or ue1) .. ")")
ok(u1 and u1.base_default == "origin/HEAD", "a clone branches from origin/HEAD")
local u2 = runjob.resolve_repo(url, policy)
ok(u2 and u1 and u2.path == u1.path, "a second job on the URL reuses the clone")

-- dot segments, percent-encoding and symlinks cannot reach outside a URL prefix
assert(sys.mkdir_p(root .. "/secret"))
assert(select(2, sh("git clone -q --bare " .. q(repo) .. " " .. q(root .. "/secret/repo.git"))) == 0)
assert(select(2, sh("ln -s " .. q(root .. "/secret/repo.git") .. " " .. q(root .. "/bare/link.git"))) == 0)
local function clones()
  local n = 0
  local h = uv.fs_scandir(bog.userdir .. "/repos")
  while h do
    local name = uv.fs_scandir_next(h)
    if not name then break end
    n = n + 1
  end
  return n
end
local before = clones()
local B = "file://" .. root .. "/bare/"
for _, bad in ipairs({
  B .. "../secret/repo.git", B .. "%2e%2e/secret/repo.git", B .. "%2E%2E/secret/repo.git",
  B .. ".%2e/secret/repo.git", B .. "%2e./secret/repo.git", B .. "./proj.git", B .. "x/../../secret/repo.git",
  B .. "/../secret/repo.git", B .. "proj.git/..", B .. "..", B .. "proj%2egit", B .. "proj.git?x=../..",
  B .. "proj.git#/../..", B .. "..\\secret\\repo.git", B .. "link.git",
}) do
  local r, e = runjob.resolve_repo(bad, policy)
  ok(r == nil and (tostring(e):find("refused", 1, true) or tostring(e):find("not in the allowed list", 1, true)),
     "refused: " .. bad .. " (" .. tostring(e) .. ")")
end
eq(clones(), before, "nothing outside the prefix was cloned")
local hp = { urls = { "https://git.example.invalid/Org/", "git@git.example.invalid:Org/" } }
for _, bad in ipairs({
  "https://git.example.invalid/Org/../other/x.git", "https://git.example.invalid/Org/%2E%2e/other/x.git",
  "https://git.example.invalid/Org/./x.git", "git@git.example.invalid:Org/../x.git",
  "git@git.example.invalid:Org/%2e%2e/x.git", "git@git.example.invalid:Org//x.git",
}) do
  local r, e = runjob.resolve_repo(bad, hp)
  ok(r == nil and tostring(e):find("refused", 1, true), "refused: " .. bad .. " (" .. tostring(e) .. ")")
end
eq(runjob.url_path_problem("https://git.example.invalid/Org/x.git"), nil, "a plain https path is fine")
eq(runjob.url_path_problem("git@git.example.invalid:Org/x.y.git"), nil, "a plain scp path is fine")
eq(runjob.url_path_problem("https://git.example.invalid/Org/.hidden/x.git"), nil, "a dot-file name is not a dot segment")

-- ---- the stand-in model -------------------------------------------------------
local counter = 0
local function server(script)
  counter = counter + 1
  local dir = root .. "/srv" .. counter
  sys.mkdir_p(dir)
  write_file(dir .. "/script.json", json.encode(script))
  local p = io.popen(string.format("python3 %q %q 120 %q", cwd .. "/tests/fixtures/http/messages_server.py",
    dir .. "/requests.jsonl", dir .. "/script.json"), "r")
  local port = tonumber(p:read("l"))
  local s = { port = port, p = p }
  function s.stop()
    pcall(http.request, { url = "http://127.0.0.1:" .. tostring(port) .. "/quit", method = "GET", timeout = 5 })
    p:close()
  end
  s.env = { ANTHROPIC_API_KEY = "test-key", ANTHROPIC_BASE_URL = "http://127.0.0.1:" .. tostring(port) }
  return s
end
local MODEL = "claude-test-local"
local WRITER = { mode = "smart", headless = "deny",
                 rules = { write = { ["*"] = "allow" }, edit = { ["*"] = "allow" }, bash = { ["*"] = "allow" } } }
-- every job its own task id (task-1, task-2, ...): runjob.run replays a
-- repeated one (tests/runjob_idempotent.lua)
local tasks = 0
local function job_opts(srv, extra)
  tasks = tasks + 1
  local o = { repo = repo, base = "HEAD", prompt = "make the change", task_id = "task-" .. tasks, env = srv.env, bin = bin,
              agent = { model = MODEL, perm_base = WRITER } }
  for k, v in pairs(extra or {}) do o[k] = v end
  return o
end
local function status_clean() return (sh(G .. "status --porcelain")) == "" end

local function two_writes(tag)
  return {
    { tool_use = { id = "w1" .. tag, name = "write", input = { path = "new.txt", content = "new file " .. tag .. "\n" } } },
    { tool_use = { id = "w2" .. tag, name = "write", input = { path = "README", content = "hello\nedited " .. tag .. "\n" } } },
    { text = "done" } }
end

-- ---- PASS: worktree, branch, verify, commit -----------------------------------
ok(status_clean(), "source repo clean before")
do
  local srv = server(two_writes("a"))
  local events = {}
  local during   -- the thread row's lease and state while the child works
  local res, err = runjob.run(job_opts(srv, { verify = { cmd = "true" }, on_event = function(ev)
    events[#events + 1] = ev.kind
    if ev.kind == "start" and not during and ev.thread_id then
      local r = require("threadstore").get(ev.thread_id)
      during = r and { state = r.state, pid = r.owner_pid, live = require("threadstore").lease_live(r.id) }
    end
  end }))
  srv.stop()
  ok(during ~= nil, "saw the thread row while the child ran")
  if during then
    eq(during.state, "running", "the row is running while the child works")
    eq(during.pid, uv.os_getpid(), "the parent holds the thread's lease while the child works")
    eq(during.live, true, "and the lease is live")
  end
  local after = res and require("threadstore").get(res.thread_id)
  eq(after and after.owner_pid, nil, "finish releases the lease")
  ok(res ~= nil, "the job ran (" .. tostring(err) .. ")")
  res = res or {}
  ok(type(res.thread_id) == "string" and res.thread_id:match("^t_"), "result names the thread")
  ok(type(res.branch) == "string" and res.branch:find("^boggart/"), "on a boggart/ branch: " .. tostring(res.branch))
  ok(res.worktree and res.worktree ~= repo and res.worktree:find(bog.userdir .. "/worktrees/", 1, true) == 1,
     "the worktree is under BOGGART_HOME/worktrees")
  eq(res.verdict, "PASS", "verify true is PASS")
  eq(res.ok, true, "ok on PASS (why: " .. tostring(res.why) .. ")")
  eq(res.verify and res.verify.exit, 0, "verify exit 0 recorded")
  eq(res.diff_stat and res.diff_stat.files, 2, "two files changed")
  ok(type(res.patch) == "string" and res.patch:find("+++ b/new.txt", 1, true), "the patch has the new file")
  ok(type(res.commit_sha) == "string" and #res.commit_sha >= 40, "a commit on PASS")
  local msg = res.commit_sha and sh("git -C " .. q(res.worktree) .. " log -1 --format=%B " .. res.commit_sha) or ""
  ok(msg:find("Boggart-Thread: " .. tostring(res.thread_id), 1, true), "the commit carries Boggart-Thread")
  ok(msg:find("Boggart-Task: task-1", 1, true), "and Boggart-Task")
  eq(res.head, res.commit_sha, "head is the commit")
  ok(type(res.commits) == "table" and res.commits[1] == res.commit_sha, "commits lists it")
  ok(res.base_sha and #res.base_sha >= 40, "base_sha recorded")
  ok(res.transcript and math.type(res.transcript.session_id) == "integer", "transcript ref is a session id")
  eq(read_file(repo .. "/new.txt"), nil, "the file is not in the source checkout")
  eq(read_file(res.worktree .. "/new.txt"), "new file a\n", "the file is in the worktree")
  ok(status_clean(), "source repo clean after")
  local kinds = table.concat(events, ",")
  ok(kinds:find("start", 1, true) == 1 and kinds:find("tool_call", 1, true) and kinds:find("end", 1, true),
     "progress events start..tool_call..end: " .. kinds)
  local row = require("threadstore").get(res.thread_id)
  ok(row and row.managed and row.state == "done" and row.session_id == res.transcript.session_id,
     "the thread row is managed, done, and names the session")
end

-- ---- FAIL keeps the patch, no commit ------------------------------------------
do
  local srv = server(two_writes("b"))
  local res = runjob.run(job_opts(srv, { verify = { cmd = "false" } })) or {}
  srv.stop()
  eq(res.verdict, "FAIL", "verify false is FAIL")
  eq(res.verify and res.verify.exit, 1, "exit 1 recorded")
  eq(res.ok, false, "not ok")
  eq(res.commit_sha, json.null, "no commit on FAIL")
  ok(type(res.patch) == "string" and res.patch:find("+++ b/new.txt", 1, true), "the patch is still returned")
end

-- ---- a follow-up job continues a thread (thread_id) ----------------------------
do
  local s1 = server(two_writes("e"))
  local r1 = runjob.run(job_opts(s1, { verify = "true" })) or {}
  s1.stop()
  ok(type(r1.commit_sha) == "string", "the first job committed")
  local s2 = server({ { tool_use = { id = "w3", name = "write", input = { path = "third.txt", content = "3\n" } } },
                      { text = "done" } })
  local r2, e2 = runjob.run(job_opts(s2, { verify = "true", thread_id = r1.thread_id }))
  s2.stop()
  ok(r2 ~= nil, "the follow-up ran (" .. tostring(e2) .. ")")
  r2 = r2 or {}
  eq(r2.thread_id, r1.thread_id, "same thread")
  eq(r2.worktree, r1.worktree, "same worktree")
  eq(r2.branch, r1.branch, "same branch")
  ok(type(r2.commit_sha) == "string" and r2.commit_sha ~= r1.commit_sha, "a second commit")
  eq(r2.commit_sha and sh("git -C " .. q(r1.worktree) .. " rev-parse " .. r2.commit_sha .. "^"), r1.commit_sha,
     "on top of the first")
  eq(read_file(r1.worktree .. "/new.txt"), "new file e\n", "the first job's work is still there")
  -- nothing new: the earlier commits are in the base diff, but there is
  -- nothing of this job's to commit
  local s3 = server({ { text = "nothing to change" } })
  local r3 = runjob.run(job_opts(s3, { verify = "true", thread_id = r1.thread_id })) or {}
  s3.stop()
  eq(r3.commit_sha, json.null, "a follow-up that changed nothing commits nothing")
  eq(r3.commit_error, nil, "and does not try to")
  local r4, e4 = runjob.start(job_opts({ env = {} }, { thread_id = "t_nosuchthread" }))
  ok(r4 == nil and tostring(e4):find("no managed thread", 1, true), "an unknown thread_id is refused: " .. tostring(e4))
end

-- ---- UNVERIFIED, and pwd is the worktree ---------------------------------------
do
  local srv = server({ { text = "nothing to do" } })
  local res = runjob.run(job_opts(srv, {})) or {}
  srv.stop()
  eq(res.verdict, "UNVERIFIED", "no verify command is UNVERIFIED")
  eq(res.ok, false, "UNVERIFIED is not ok")
  local srv2 = server({ { text = "ok" } })
  local res2 = runjob.run(job_opts(srv2, { verify = "pwd" })) or {}
  srv2.stop()
  ok(res2.verify and tostring(res2.verify.tail):find(res2.worktree or "?", 1, true),
     "verify runs in the worktree: " .. tostring(res2.verify and res2.verify.tail))
  eq(res2.diff_stat and res2.diff_stat.files, 0, "no change, no files")
  eq(res2.commit_sha, json.null, "nothing to commit on an empty change")
end

-- ---- a big patch comes back by reference --------------------------------------
do
  local big = string.rep("0123456789abcdef", 400) .. "\n"
  local srv = server({ { tool_use = { id = "wb", name = "write", input = { path = "big.txt", content = big } } },
                       { text = "done" } })
  local res = runjob.run(job_opts(srv, { verify = "true", commit = "never", max_patch = 512 })) or {}
  srv.stop()
  ok(res.patch == nil and res.patch_truncated == true and type(res.patch_ref) == "table", "an oversized patch is a patch_ref")
  local ref = res.patch_ref or {}
  local parts, off = {}, 0
  for _ = 1, 100 do
    local chunk = runjob.read_artifact(res.thread_id, ref.name, off, 1000)
    if not chunk then break end
    parts[#parts + 1] = chunk.data
    off = off + #chunk.data
    if chunk.eof then break end
  end
  local whole = table.concat(parts)
  eq(#whole, ref.bytes, "chunks add up to the advertised size")
  eq(require("hash_c").sha256(whole), ref.sha256, "and to the advertised sha256")
  local fresh = review.thread({ cwd = res.worktree, base = res.base_sha }, { max_bytes = 1e7 })
  eq(whole, fresh and fresh.patch, "byte-identical to the worktree's diff")
  eq(res.commit_sha, json.null, "commit=never does not commit")
  ok(runjob.read_artifact(res.thread_id, "../../etc/passwd") == nil, "only known artifact names are served")

  -- past the largest patch there is a reason, and no part of one
  local cap = runjob.FULL_PATCH
  runjob.FULL_PATCH = 1024
  local col = runjob.collect({ cwd = res.worktree, base = res.base_sha, id = res.thread_id }, { max_patch = 512 }) or {}
  runjob.FULL_PATCH = cap
  ok(col.patch == nil and col.patch_ref == nil and col.patch_truncated == true, "a patch over the cap is not returned cut")
  ok(tostring(col.patch_error):find("over 1024 bytes", 1, true), "and says why: " .. tostring(col.patch_error))
  ok(runjob.read_artifact(res.thread_id) == nil, "nor is the one from before served in its place")
end

-- ---- a patch that is not UTF-8 crosses JSON whole ------------------------------
-- What a client of another machine does: read the result and each chunk as JSON,
-- put the patch together, check its sha256, apply it to its own checkout.
do
  local b64 = require("b64")
  local function far(v)                    -- as the other side of a JSON connection has it
    local s = json.encode(v)
    ok(utf8.len(s), "what is sent is UTF-8")
    return json.decode(bog.util.to_valid_utf8(s))
  end
  local function fetch(res, step)
    local parts, off = {}, 0
    for _ = 1, 10000 do
      local chunk = far(assert(runjob.read_artifact(res.thread_id, res.patch_ref.name, off, step)))
      local data = chunk.data or b64.decode(chunk.data_base64)
      if #data == 0 then break end
      parts[#parts + 1] = data
      off = off + #data
      if chunk.eof then break end
    end
    return table.concat(parts)
  end
  local srv = server({ { tool_use = { id = "l1", name = "bash", input = {
      command = [[printf 'caf\351 \303\251\342\202\254\n\377\376\n' > latin.txt]] } } }, { text = "done" } })
  local res = far(runjob.run(job_opts(srv, { verify = "true", commit = "never" })) or {})
  srv.stop()
  ok(res.patch == nil and res.patch_truncated == true and type(res.patch_ref) == "table", "a patch that is not UTF-8 is a patch_ref")
  local ref = res.patch_ref or {}
  eq(ref.utf8, false, "which says so")
  local there = root .. "/there"
  sh("git clone -q " .. q(repo) .. " " .. q(there))
  for _, step in ipairs(res.patch_ref and { 1, 7, 4096 } or {}) do
    local whole = fetch(res, step)
    eq(require("hash_c").sha256(whole), ref.sha256, "in chunks of " .. step .. " it is the patch that was made")
    write_file(there .. "/../p.diff", whole)
  end
  local out, code = sh("git -C " .. q(there) .. " apply " .. q(root .. "/p.diff"))
  eq(code, 0, "and applies: " .. out)
  eq(read_file(there .. "/latin.txt"), "caf\233 \195\169\226\130\172\n\255\254\n", "byte for byte")

  -- UTF-8 that is only large still comes as text, cut between characters
  local text = ("\195\169\226\130\172"):rep(400) .. "\n"
  srv = server({ { tool_use = { id = "u1", name = "write", input = { path = "u.txt", content = text } } }, { text = "done" } })
  res = far(runjob.run(job_opts(srv, { verify = "true", commit = "never", max_patch = 512 })) or {})
  srv.stop()
  eq((res.patch_ref or {}).utf8, true, "a large patch in UTF-8 says that")
  local off, chunks, whole = 0, 0, {}
  while res.patch_ref and chunks < 10000 do
    local c = far(assert(runjob.read_artifact(res.thread_id, "patch.diff", off, 97)))
    chunks = chunks + 1
    if not c.data then ok(false, "chunk " .. chunks .. " is not text"); break end
    whole[#whole + 1] = c.data; off = off + #c.data
    if c.eof then break end
  end
  eq(require("hash_c").sha256(table.concat(whole)), (res.patch_ref or {}).sha256, "every chunk of it is text, and they add up")
end

-- ---- cancel stops the child and its tool process -------------------------------
do
  -- pgrep -f sees the shell that runs it on Linux; [/] keeps the pattern from
  -- matching its own text
  local marker = root .. "/long-" .. tostring(math.random(1e9)) .. ".sh"
  write_file(marker, "#!/bin/sh\nsleep 30\n")
  sh("chmod +x " .. q(marker))
  local srv = server({ { tool_use = { id = "b1", name = "bash", input = { command = marker } } }, { text = "never" } })
  local saw_tool = false
  local job = assert(runjob.start(job_opts(srv, { on_event = function(ev) if ev.kind == "tool_call" then saw_tool = true end end })))
  local t0 = uv.now()
  -- the waits in this block bound only a failure; 15 s ran out on a loaded
  -- machine (ctest -j beside an outside VM) with the job healthy (BTEST-40)
  while not saw_tool and uv.now() - t0 < 60000 do uv.run("once") end
  ok(saw_tool, "the agent reached the bash call")
  -- wait for the tool to start its process: a fixed pause was too short on a
  -- loaded machine, and the check below then failed with the job healthy
  local running = false
  local until_ = uv.now() + 60000
  repeat
    uv.run("nowait")
    running = select(2, sh("pgrep -f " .. q("[/]" .. marker:sub(2)))) == 0
    if not running then uv.sleep(20); uv.update_time() end
  until running or uv.now() > until_
  ok(running, "the tool process is running")
  local c0 = uv.now()
  job:cancel("cancelled by test")
  local res, why = job:wait()
  ok(res == nil and why == "cancelled by test", "a cancelled job reports the reason")
  local crow = require("threadstore").get(job.thread_id)
  eq(crow and crow.owner_pid, nil, "a cancelled job releases the lease")
  -- A cancel that missed the tool would wait out its 30 s sleep; 15 s keeps
  -- that a failure while leaving the grace window room on a loaded machine.
  ok(uv.now() - c0 < 15000, "cancel lands within the grace window (" .. (uv.now() - c0) .. " ms)")
  local gone = false
  for _ = 1, 150 do
    if select(2, sh("pgrep -f " .. q("[/]" .. marker:sub(2)))) ~= 0 then gone = true; break end
    uv.sleep(100)
  end
  ok(gone, "the tool's process is gone too")
  ok(select(2, sh("kill -0 " .. tostring(job.pid))) ~= 0, "the agent child is gone")
  srv.stop()
end

-- ---- cancel of an agent that cannot act on it ---------------------------------
-- The agent stops its own tools on TERM, each in its own process group. One that
-- never gets to it before the KILL (stopped here; starved on a loaded machine)
-- once left its tool running with nothing to end it (BTEST-40).
do
  local marker = root .. "/stuck-" .. tostring(math.random(1e9)) .. ".sh"
  write_file(marker, "#!/bin/sh\nsleep 600\n")
  sh("chmod +x " .. q(marker))
  local function tool_up() return select(2, sh("pgrep -f " .. q("[/]" .. marker:sub(2)))) == 0 end
  local srv = server({ { tool_use = { id = "b1", name = "bash", input = { command = marker } } }, { text = "never" } })
  local job = assert(runjob.start(job_opts(srv, {})))
  local until_ = uv.now() + 120000
  while not tool_up() and uv.now() < until_ do uv.run("nowait"); uv.sleep(20); uv.update_time() end
  ok(tool_up(), "the stuck agent's tool is running")
  sh("kill -STOP " .. tostring(job.pid))
  job:cancel("cancelled by test")
  local res, why = job:wait()
  ok(res == nil and why == "cancelled by test", "a stuck agent is still cancelled")
  until_ = uv.now() + 60000
  while tool_up() and uv.now() < until_ do uv.sleep(100); uv.update_time() end
  ok(not tool_up(), "its tool process went with it")
  sh("pkill -KILL -f " .. q("[/]" .. marker:sub(2)))
  srv.stop()
end

-- ---- two jobs, two worktrees -----------------------------------------------------
do
  local s1, s2 = server(two_writes("c")), server(two_writes("d"))
  local j1 = assert(runjob.start(job_opts(s1, {})))
  local seen_cwd
  local j2 = assert(runjob.start(job_opts(s2, { agent = function(row)
    seen_cwd = row.cwd
    return { model = MODEL, perm_base = { mode = "smart", headless = "deny",
             rules = { write = { [row.cwd .. "/**"] = "allow", ["*"] = "deny" } } } }
  end })))
  eq(seen_cwd, j2.worktree, "agent settings can be a function of the new thread")
  ok(j1.worktree ~= j2.worktree and j1.thread.branch ~= j2.thread.branch, "concurrent jobs get distinct worktrees and branches")
  local c1 = j1:wait(); local c2 = j2:wait()
  ok(c1 and c1.ok and c2 and c2.ok, "both agents finished")
  -- BMUX-253: a child that has exited is forgotten, so a reused pid can
  -- never keep the row running
  for _, j in ipairs({ j1, j2 }) do
    local r = require("threadstore").get(j.thread_id)
    local rj = r and type(r.meta) == "table" and r.meta.runjob or {}
    eq(rj.child_pid, nil, "a finished job's row no longer records its child's pid")
    eq(rj.child_started, nil, "... nor its start time")
  end
  eq(read_file(j1.worktree .. "/new.txt"), "new file c\n", "job 1 wrote its own worktree")
  eq(read_file(j2.worktree .. "/new.txt"), "new file d\n", "job 2 wrote its own worktree")
  s1.stop(); s2.stop()
end

-- ---- a retry when the branch is kept, and one trailer line per task id -----------
do
  sh(G .. "branch boggart/te-K1")
  local srv = server({ { text = "ok" } })
  local j0, e0 = runjob.start(job_opts(srv, { branch = "boggart/te-K1" }))
  ok(j0 == nil and tostring(e0):find("branch exists", 1, true), "an existing branch is refused by default")
  local srv2 = server(two_writes("k"))
  local res, err = runjob.run(job_opts(srv2, { branch = "boggart/te-K1", branch_fallback = true, verify = "true",
                                              task_id = "k1\nForged-By: x\r" }))
  srv.stop(); srv2.stop()
  eq(res and res.branch, "boggart/te-K1-2", "branch_fallback takes the next free name (" .. tostring(err) .. ")")
  local msg = res and res.commit_sha and sh("git -C " .. q(res.worktree) .. " log -1 --format=%B " .. res.commit_sha) or ""
  ok(msg:find("Boggart-Task: k1Forged-By: x", 1, true), "control characters are stripped from the task id")
  ok(not msg:find("\nForged-By:", 1, true), "no forged trailer line: " .. msg)
end

-- ---- a cancel during verify: verify killed, nothing committed -----------------------
do
  local srv = server(two_writes("v"))
  local tick = uv.new_timer()
  local t0
  local res, why, partial = runjob.run(job_opts(srv, { verify = { cmd = "sleep 20; true", timeout_s = 60 },
    on_job = function(job)
      tick:start(50, 50, function()
        if job.verify_proc then t0 = uv.now(); tick:stop(); job:cancel("cancelled during verify") end
      end)
    end }))
  srv.stop()
  if not tick:is_closing() then tick:close() end
  ok(t0 ~= nil, "verify started")
  ok(res == nil and why == "cancelled during verify", "a cancel during verify ends the job: " .. tostring(why))
  ok(t0 and uv.now() - t0 < 5000, "the verify command was killed (" .. tostring(t0 and uv.now() - t0) .. " ms)")
  local r = partial and partial.result or {}
  eq(r.commit_sha, json.null, "no commit after a cancel during verify")
  eq(r.verdict, "FAIL", "the verdict is not PASS")
  local head = partial and sh("git -C " .. q(partial.worktree) .. " rev-parse HEAD")
  eq(head, r.base_sha, "the branch has no new commit")
end

-- ---- a deadline bounds verify ------------------------------------------------------
do
  -- The deadline has to fall during verify, so it has to outlast the agent
  -- turn. On a loaded machine that turn can take longer than any fixed
  -- budget, and the deadline then ends the job before verify (no result).
  -- So start at 4 s and double while the deadline landed too early.
  local budget, res, why, partial, took = 4000
  repeat
    local srv = server(two_writes("d"))
    local c0 = uv.now()
    res, why, partial = runjob.run(job_opts(srv, { verify = { cmd = "sleep 300; true", timeout_s = 900 },
                                                 deadline_ms = runjob.now_ms() + budget }))
    srv.stop()
    uv.update_time(); took = uv.now() - c0
    local before_verify = partial and partial.result == nil
    if before_verify then budget = budget * 2 end
  until not before_verify or budget > 128000
  ok(res == nil and why == "timeout", "past the deadline the job is a timeout: " .. tostring(why))
  -- the verify sleeps 300 s: ending anywhere near the budget means it was cut
  -- off, and the slack leaves room for the teardown on a loaded machine
  ok(took < budget + 60000, "verify was capped at the time left (" .. took .. " ms of " .. budget .. ")")
  eq(partial and partial.result and partial.result.commit_sha, json.null, "and nothing was committed")
end

-- ---- refused up front --------------------------------------------------------------
do
  local wt0 = sh(G .. "worktree list --porcelain | grep -c '^worktree '")
  local j0, e0 = runjob.start({ repo = repo, prompt = "x", branch = "boggart/te-refused",
                                agent = function() return nil, "no profile" end })
  ok(j0 == nil and tostring(e0):find("no profile", 1, true), "an agent function's refusal stops the job")
  eq(sh(G .. "worktree list --porcelain | grep -c '^worktree '"), wt0, "and leaves no worktree behind")
  ok(select(2, sh(G .. "rev-parse --verify --quiet refs/heads/boggart/te-refused")) ~= 0, "nor the branch")
  local srv = server({ { text = "ok" } })
  local j1 = runjob.start(job_opts(srv, { branch = "boggart/te-refused" }))
  ok(j1 ~= nil, "the branch name is free for the next run")
  if j1 then j1:wait() end
  srv.stop()
  local j, e = runjob.start({ repo = repo })
  ok(j == nil and tostring(e):find("prompt", 1, true), "a job needs a prompt")
  local j2, e2 = runjob.start({ repo = outside, prompt = "x" })
  ok(j2 == nil and tostring(e2):find("not a git repository", 1, true), "a non-repo is refused: " .. tostring(e2))
end

-- ---- the sandbox: the child process has its parent's ----------------------------
-- The child is `boggart --eval`, which has no unattended default of its own.
if require("jail").backend() then
  local srv = server({ { text = "done" } }) -- somewhere to connect to
  local try = "bash -c 'exec 3<>/dev/tcp/127.0.0.1/" .. srv.port .. "'"
  for _, want in ipairs({ { "workspace-write", "no" }, { "off", "yes" } }) do
    local model = server({ { tool_use = { id = "s1", name = "bash",
      input = { command = try .. " && echo yes > reached || echo no > reached" } } }, { text = "done" } })
    require("jail").set({ mode = want[1], network = "deny" })
    local res, err = runjob.run(job_opts(model, { verify = "true" }))
    require("jail").set(nil)
    model.stop()
    local got = res and read_file(tostring(res.worktree) .. "/reached") or nil
    eq(got and got:match("%a+"), want[2], "under " .. want[1] .. "/deny the job's bash connects: "
      .. want[2] .. " (" .. tostring(err or res and res.why) .. ")")
  end
  -- given one of its own in a process that has none: its agent and its check have it
  local function reach(name) return try .. " && echo yes > " .. name .. " || echo no > " .. name end
  local model = server({ { tool_use = { id = "s1", name = "bash", input = { command = reach("reached") } } }, { text = "done" } })
  require("jail").set({ mode = "off" })
  local res, err = runjob.run(job_opts(model, { verify = reach("checked"), sandbox = { mode = "workspace-write", network = "deny" } }))
  model.stop()
  for _, f in ipairs({ "reached", "checked" }) do
    local got = res and read_file(tostring(res.worktree) .. "/" .. f) or nil
    eq(got and got:match("%a+"), "no", "a job with its own sandbox is held to it: " .. f .. " (" .. tostring(err or res and res.why) .. ")")
  end
  local none, nwhy = runjob.start(job_opts(model, { sandbox = { mode = "off" } }))
  ok(none == nil and tostring(nwhy):find("only narrows", 1, true), "a sandbox that would widen it is refused: " .. tostring(nwhy))
  require("jail").set(nil)
  srv.stop()
end

io.write(string.format("runjob: %d passed, %d failed\n", passed, failed))
if failed > 0 then os.exit(1) end
