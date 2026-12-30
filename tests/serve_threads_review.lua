-- tests/serve_threads_review.lua -- review depth over the /threads API and the
-- thread CLI: `boggart serve` on TCP, a scratch repository with a bare origin,
-- the stand-in Messages API.
--
--   BMUX-242 (2)  after a serve restart `boggart thread show` lists the turns
--   BMUX-160      POST /threads/:id/reject: a file or one hunk back to the base
--                 or to turn N, with a pre-reject ref; 409 while a turn runs
--                 unless force; the CLI's `discard`; only paths the diff
--                 names are touched (no symlink escape, no .git, no ignored
--                 file, a directory is unchanged); a file under a deleted
--                 directory is put back; diff.noprefix is ignored
--   BMUX-211      POST /threads/:id/comments + /comments/send: anchored review
--                 comments sent to the agent as one prompt; the CLI's `comment`
--   BMUX-130      POST /threads/:id/diff computes the diff off the loop: a git
--                 that takes 2 s does not hold GET /routes
--
-- Needs BOGGART_TEST_BIN (set by CMake), git, python3, curl and a POSIX shell.
local json = require("json")

local fails = 0
local function ck(ok, msg) if not ok then fails = fails + 1; io.write("  FAIL: ", msg, "\n") end; return ok end
local function eq(a, b, msg) return ck(a == b, string.format("%s (got %s, want %s)", msg, tostring(a), tostring(b))) end
local function oneline(s) return (tostring(s or ""):gsub("\n", " | "):sub(1, 600)) end

local bin = os.getenv("BOGGART_TEST_BIN")
local posix = package.config:sub(1, 1) == "/"
local function has(cmd)
  local p = io.popen("command -v " .. cmd .. " 2>/dev/null"); if not p then return false end
  local s = p:read("l"); p:close(); return s ~= nil and s ~= ""
end
if not (bin and bin ~= "" and posix) then
  io.write("serve_threads_review: skipped (needs BOGGART_TEST_BIN and a POSIX shell)\n")
  os.exit(77)
end
for _, tool in ipairs({ "python3", "curl", "git" }) do
  if not has(tool) then
    io.write("FAIL serve_threads_review: " .. tool .. " is required and was not found on PATH\n")
    os.exit(1)
  end
end

local function q(s) return "'" .. tostring(s):gsub("'", "'\\''") .. "'" end
local function write_file(path, s) local f = assert(io.open(path, "w")); f:write(s); f:close() end
local function read_file(path)
  local f = io.open(path, "r"); if not f then return nil end
  local s = f:read("a"); f:close(); return s
end
local function sh(cmd) local p = io.popen(cmd .. " 2>&1"); local s = p:read("a"); p:close(); return s end
local function sleep(s) os.execute("sleep " .. s) end

local cwd = (io.popen("pwd"):read("l"))
local root = string.format("/tmp/t15-rw-%d", math.random(1, 1e8))
sys.mkdir_p(root .. "/home"); sys.mkdir_p(root .. "/bh")
os.execute(string.format("chmod 700 %q %q %q", root, root .. "/home", root .. "/bh"))
local out, reqlog = root .. "/serve.log", root .. "/requests.jsonl"
local env = string.format("env -u BOGGART_SERVE_TOKEN HOME=%q BOGGART_HOME=%q GIT_CONFIG_NOSYSTEM=1 "
  .. "GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@example.invalid GIT_COMMITTER_NAME=t "
  .. "GIT_COMMITTER_EMAIL=t@example.invalid BOGGART_HEADLESS_POLICY=deny ANTHROPIC_API_KEY=test-key",
  root .. "/home", root .. "/bh")

-- the repository and its bare origin
local origin, repo = root .. "/origin.git", root .. "/repo"
sh("git init -q --bare -b main " .. q(origin))
sh("git init -q -b main " .. q(repo))
local G = "git -C " .. q(repo) .. " -c user.name=t -c user.email=t@example.invalid -c commit.gpgsign=false "
write_file(repo .. "/a.txt", "one\n")
sh(G .. "add -A"); sh(G .. "commit -q -m init")
sh(G .. "remote add origin " .. q(origin)); sh(G .. "push -q -u origin main"); sh(G .. "remote set-head origin main")

-- what the stand-in model says, one entry per request, in order
local big, big1 = {}, {}
for i = 1, 20 do big[i] = "line " .. i; big1[i] = big[i] end
big1[2], big1[19] = "X2", "X19"
local BIG = table.concat(big, "\n") .. "\n"
local BIG1 = table.concat(big1, "\n") .. "\n"
write_file(repo .. "/big.txt", BIG)
sh(G .. "add -A"); sh(G .. "commit -q -m big"); sh(G .. "push -q origin main")
-- directories the agent may delete or swap for a symlink (reject must put
-- their files back, and never write through a link)
sys.mkdir_p(repo .. "/sub/deep"); sys.mkdir_p(repo .. "/hdir/in"); sys.mkdir_p(repo .. "/ldir")
write_file(repo .. "/sub/s.txt", "ess\n"); write_file(repo .. "/sub/deep/d.txt", "deep\n")
write_file(repo .. "/hdir/in/h.txt", "h1\nh2\nh3\n"); write_file(repo .. "/ldir/t.txt", "tee\n")
sh(G .. "add -A"); sh(G .. "commit -q -m dirs"); sh(G .. "push -q origin main")

-- what the stand-in model says, one entry per request, in order
write_file(root .. "/script.json", json.encode({
  { tool_use = { id = "toolu_1", name = "write", input = { path = "big.txt", content = BIG1 } } },
  { text = "edited big" },
  { tool_use = { id = "toolu_2", name = "write", input = { path = "b.txt", content = "bee\n" } } },
  { text = "made b" },
  { hang = true },                 -- a running turn: reject is refused unless force
  { text = "noted the comments" }, -- the comments turn
}))
local srv = io.popen(string.format("python3 %q %q 150 %q",
  cwd .. "/tests/fixtures/http/messages_server.py", reqlog, root .. "/script.json"), "r")
local mport = tonumber(srv:read("l"))
ck(mport ~= nil, "stand-in server started")
env = env .. string.format(" ANTHROPIC_BASE_URL=http://127.0.0.1:%d", mport or 0)

local pid, base, token
local function stop_serve()
  if not pid then return end
  os.execute(string.format("kill -TERM %d 2>/dev/null", pid))
  local waited = 0
  while waited < 80 and os.execute(string.format("kill -0 %d 2>/dev/null", pid)) do sleep(0.1); waited = waited + 1 end
  os.execute(string.format("kill -KILL %d 2>/dev/null", pid))
  pid = nil
end

local starts = 0
local serve_extra = ""   -- extra environment for the next serve start
local function start_serve()
  starts = starts + 1
  out = root .. "/serve" .. starts .. ".log"
  local p = io.popen(string.format("(cd %q && exec %s %s %q serve --port 0 --model claude-test-local >>%q 2>&1 </dev/null) & echo $!",
    root, env, serve_extra, bin, out), "r")
  pid = tonumber(p:read("l")); p:close()
  -- a watchdog: if this test process dies (ctest's timeout kills it before
  -- the cleanup below runs), the serve is killed too, so no serve outlives it
  if pid then
    os.execute(string.format("(while kill -0 %d 2>/dev/null && kill -0 %d 2>/dev/null; do sleep 1; done; "
      .. "kill -0 %d 2>/dev/null || kill -KILL %d 2>/dev/null) >/dev/null 2>&1 </dev/null &",
      sys.pid(), pid, sys.pid(), pid))
  end
  local waited = 0
  base, token = nil, nil
  while waited < 200 do
    local log = read_file(out) or ""
    base = log:match("serving on (http://127%.0%.0%.1:%d+)")
    token = log:match("\ntoken: (%x+)") or log:match("^token: (%x+)")
    if base and token then break end
    sleep(0.1); waited = waited + 1
  end
  return ck(base and token, "serve came up with a token banner [" .. oneline(read_file(out)) .. "]")
end

-- http(method, path, body?, opts?) -> status, decoded body (or raw text)
local function http(method, path, body, o)
  o = o or {}
  local auth = o.token == false and "" or ("-H " .. q("Authorization: Bearer " .. (o.token or token)))
  local data = body ~= nil and ("-H 'content-type: application/json' --data-binary " .. q(type(body) == "string" and body or json.encode(body))) or ""
  local raw = sh(string.format("curl -s %s --max-time 10 -X %s %s %s -w '\\n%%{http_code}' %s",
    o.as_is and "--path-as-is" or "", method, auth, data, q(base .. path)))
  local text, code = raw:match("^(.*)\n(%d%d%d)$")
  local okj, dec = pcall(json.decode, text or "")
  return tonumber(code), okj and dec or text, text
end

local function wait_for(pred, tries)
  for _ = 1, tries or 200 do
    local v = pred()
    if v then return v end
    sleep(0.1)
  end
  return nil
end

local function thread(id) local s, b = http("GET", "/threads/" .. id); return s == 200 and b.thread or nil end
local function idle(id) return wait_for(function() local t = thread(id); return t and t.active_turn == json.null and t end, 300) end

local function approve_all(id, turns_wanted)
  -- answer each parked write as it comes, until the thread is idle
  for _ = 1, 600 do
    local t = thread(id)
    if t and t.active_turn == json.null then return t end
    local st, bb = http("GET", "/threads/" .. id .. "/approvals")
    if st == 200 and bb.approvals[1] then
      http("POST", "/threads/" .. id .. "/approvals/" .. bb.approvals[1].request_id, { decision = "approve" })
    end
    sleep(0.1)
  end
end

local function files_of(d)
  local o = {}
  for _, f in ipairs(type(d) == "table" and d.files or {}) do o[#o + 1] = tostring(f.status) .. " " .. tostring(f.path) end
  table.sort(o)
  return table.concat(o, ",")
end


-- the thread CLI against the running serve: rc, stdout, stderr
local runs = 0
local function cli(args)
  runs = runs + 1
  local o, e = root .. "/cli" .. runs .. ".out", root .. "/cli" .. runs .. ".err"
  local rc = select(3, os.execute(string.format("cd %q && %s %q thread --url %s --token %s %s >%q 2>%q </dev/null",
    root, env, bin, base, token, args, o, e)))
  return rc, read_file(o) or "", read_file(e) or ""
end

local function op_result(id, b)
  local op = type(b) == "table" and type(b.op) == "table" and b.op or {}
  return wait_for(function()
    local st, ob = http("GET", "/threads/" .. id .. "/ops/" .. tostring(op.id))
    return st == 200 and ob.op.state ~= "running" and ob.op
  end, 300) or {}
end

local function git_in(dir, args) return sh("git -C " .. q(dir) .. " " .. args) end

local result_ok, err = xpcall(function()
  if not start_serve() then return end
  local s, b = http("POST", "/threads", { repo = repo, title = "review me", base = "main" })
  eq(s, 201, "open the thread")
  local A = type(b) == "table" and b.thread or {}
  local id = A.id
  for i, text in ipairs({ "edit big", "make b" }) do
    s = http("POST", "/threads/" .. id .. "/prompt", { text = text })
    eq(s, 202, "prompt " .. i .. " accepted")
    ck(approve_all(id) ~= nil, "turn " .. i .. " ends [" .. oneline(read_file(out)) .. "]")
  end
  eq(read_file(A.cwd .. "/b.txt"), "bee\n", "turn 2's write landed")

  -- ---- BMUX-242 (2): show after a restart lists the turns ---------------------------
  stop_serve()
  if not start_serve() then return end
  local rc, o, e = cli("show " .. id)
  eq(rc, 0, "thread show after a restart [" .. oneline(e) .. "]")
  local after = o:match("recent turns:\n(.*)$") or ""
  local listed = 0
  for line in after:gmatch("[^\n]+") do if line:match("^  %S") then listed = listed + 1 end end
  ck(listed >= 2, "show lists both turns under 'recent turns:' [" .. oneline(o) .. "]")
  -- a thread whose stored turn summaries are gone (turns run before they
  -- were stored, or a row written over): show falls back to the durable
  -- checkpoints and the transcript, never a bare header
  stop_serve()
  local f = root .. "/eval.lua"
  write_file(f, "local ts = require('threadstore')\nbog.store.open()\n"
    .. string.format("local r = ts.get(%q); local m = r.meta or {}; m.recent_turns = nil; ts.set(%q, { meta = m })\n", id, id)
    .. "io.write('eval-ok\\n')\n")
  local ev = sh(string.format("cd %q && %s %q --eval %q", root, env, bin, f))
  ck(ev:find("eval-ok", 1, true), "dropped the stored turn summaries [" .. oneline(ev) .. "]")
  if not start_serve() then return end
  rc, o, e = cli("show " .. id)
  eq(rc, 0, "thread show without stored summaries [" .. oneline(e) .. "]")
  ck(not o:find("recent turns:\n$") and not o:find("recent turns:\nturns:", 1, true), "no bare 'recent turns:' header [" .. oneline(o) .. "]")
  ck(o:find("\nturns:\n  turn 1 %x%x%x%x%x%x%x  > edit big\n  turn 2 %x%x%x%x%x%x%x  > make b\n"),
    "show lists turn 1 and 2 with their checkpoints and prompts [" .. oneline(o) .. "]")

  -- ---- BMUX-160: reject a file or one hunk -------------------------------------------
  local W = A.cwd
  local function index_of(path) return git_in(W, "ls-files -s -- " .. q(path)) end
  local idx_big = index_of("big.txt")
  s, b = http("POST", "/threads/" .. id .. "/reject", { paths = { "b.txt" } })
  eq(s, 428, "reject without confirm -> 428")
  eq(read_file(W .. "/b.txt"), "bee\n", "and nothing moved")
  eq((http("POST", "/threads/" .. id .. "/reject", { paths = { "../x" }, confirm = true })), 400,
    "a path with a '..' segment -> 400")
  s, b = http("POST", "/threads/" .. id .. "/reject", { paths = { "b.txt" }, confirm = true })
  eq(s, 202, "reject b.txt starts an op [" .. oneline(type(b) == "table" and json.encode(b) or b) .. "]")
  local r = op_result(id, b)
  eq(r.state, "done", "the reject op finished [" .. oneline(json.encode(r)) .. "]")
  eq(read_file(W .. "/b.txt"), nil, "b.txt (new in the thread) is gone")
  eq(read_file(W .. "/big.txt"), BIG1, "big.txt is kept")
  local res = type(r.result) == "table" and r.result or {}
  eq(res.safety_ref, "refs/boggart/" .. id .. "/pre-reject-1", "a pre-reject ref keeps the state before")
  eq(git_in(W, "show " .. q(tostring(res.safety_ref) .. ":b.txt")), "bee\n", "the pre-reject ref restores b.txt")
  s, b = http("GET", "/threads/" .. id .. "/diff?format=stat")
  eq(s == 200 and files_of(b), "M big.txt", "the thread diff is big.txt alone")

  -- the agent edits between the diff and the yes: hunk 1 is another hunk by
  -- then, and the one that was shown is not discarded in its place (BMUX-298)
  local View = require("bmux.threadview")
  local function shown(k)
    local _, d = http("GET", "/threads/" .. id .. "/diff")
    local ls, n = View.diff_lines(d), 0
    for i, l in ipairs(ls) do
      if l.kind == "hunk" then n = n + 1; if n == k then return View.hunk_expect(ls, i), l.text end end
    end
  end
  local expect1 = shown(1)
  ck(type(expect1) == "string", "the shown hunk has a digest")
  local moved = BIG1:gsub("^[^\n]*\n", "agent was here\n", 1)
  write_file(W .. "/big.txt", moved)
  local refs0 = git_in(W, "for-each-ref --format='%(refname)' refs/boggart/" .. id .. "/")
  s, b = http("POST", "/threads/" .. id .. "/reject",
    { hunks = { { path = "big.txt", hunk = 1, expect = expect1 } }, confirm = true })
  r = op_result(id, b)
  eq(r.state, "failed", "a hunk edited since it was shown is refused [" .. oneline(json.encode(r)) .. "]")
  eq(r.code, "hunk_changed", "... code hunk_changed")
  eq(read_file(W .. "/big.txt"), moved, "... and nothing moved")
  eq(git_in(W, "for-each-ref --format='%(refname)' refs/boggart/" .. id .. "/"), refs0, "... and no ref is left behind")
  eq((http("POST", "/threads/" .. id .. "/reject", { hunks = { { path = "big.txt", hunk = 1, expect = 1 } }, confirm = true })),
    400, "expect must be a string")
  write_file(W .. "/big.txt", BIG1)

  s, b = http("POST", "/threads/" .. id .. "/reject",
    { hunks = { { path = "big.txt", hunk = 1, expect = expect1 } }, confirm = true })
  r = op_result(id, b)
  eq(r.state, "done", "reject hunk 1 of big.txt [" .. oneline(json.encode(r)) .. "]")
  local want = {}
  for i = 1, 20 do want[i] = big[i] end
  want[19] = "X19"
  eq(read_file(W .. "/big.txt"), table.concat(want, "\n") .. "\n", "hunk 1 is back to the base, hunk 2 is kept")
  eq(index_of("big.txt"), idx_big, "the index is unchanged")
  eq(git_in(W, "diff --cached --name-only"), "", "nothing staged")

  s, b = http("POST", "/threads/" .. id .. "/reject", { hunks = { { path = "big.txt", hunk = 9 } }, confirm = true })
  r = op_result(id, b)
  eq(r.state, "failed", "a hunk that does not exist fails")
  eq(read_file(W .. "/big.txt"), table.concat(want, "\n") .. "\n", "and leaves the file as it was")

  s, b = http("POST", "/threads/" .. id .. "/reject", { paths = { "big.txt", "b.txt" }, to = "turn:1", confirm = true })
  r = op_result(id, b)
  eq(r.state, "done", "reject to turn:1 [" .. oneline(json.encode(r)) .. "]")
  eq(read_file(W .. "/big.txt"), BIG1, "big.txt has turn 1's content again")
  eq(read_file(W .. "/b.txt"), nil, "b.txt did not exist at turn 1")
  eq((http("POST", "/threads/" .. id .. "/reject", { paths = { "big.txt" }, to = "turn:9", confirm = true })), 404,
    "an unknown turn -> 404")

  -- the CLI: thread discard
  write_file(W .. "/c.txt", "sea\n")
  rc, o, e = cli("discard " .. id .. " c.txt")
  eq(rc, 4, "discard off a terminal without --yes is refused [" .. oneline(o .. e) .. "]")
  eq(read_file(W .. "/c.txt"), "sea\n", "and nothing moved")
  rc, o, e = cli("discard " .. id .. " c.txt --yes")
  eq(rc, 0, "discard c.txt --yes [" .. oneline(o .. e) .. "]")
  eq(read_file(W .. "/c.txt"), nil, "c.txt is gone")
  ck(o:find("deleted c.txt", 1, true), "the CLI says what it did [" .. oneline(o) .. "]")

  -- refused while a turn runs, unless force
  s = http("POST", "/threads/" .. id .. "/prompt", { text = "hang here" })
  eq(s, 202, "a turn that hangs")
  ck(wait_for(function() local t = thread(id); return t and type(t.active_turn) == "table" and t.active_turn.state == "running" end, 200),
    "it is running")
  write_file(W .. "/d.txt", "dee\n")
  s, b = http("POST", "/threads/" .. id .. "/reject", { paths = { "d.txt" }, confirm = true })
  eq(s, 409, "reject while a turn runs -> 409")
  eq(type(b) == "table" and b.code, "turn_active", "with code turn_active")
  eq(read_file(W .. "/d.txt"), "dee\n", "and nothing moved")
  s, b = http("POST", "/threads/" .. id .. "/reject", { paths = { "d.txt" }, confirm = true, force = true })
  eq(s, 202, "with force it starts")
  r = op_result(id, b)
  eq(r.state, "done", "and finishes [" .. oneline(json.encode(r)) .. "]")
  eq(read_file(W .. "/d.txt"), nil, "d.txt is gone")
  http("POST", "/threads/" .. id .. "/cancel", {})
  ck(idle(id) ~= nil, "the hanging turn is cancelled")

  -- ---- BMUX-160 path safety: reject touches only files the diff names -----------------
  -- a symlinked directory pointing out of the worktree: nothing through it is deleted
  local outside = root .. "/outside"
  sys.mkdir_p(outside)
  write_file(outside .. "/victim.txt", "keep me\n")
  sh("ln -s " .. q(outside) .. " " .. q(W .. "/lnk"))
  s, b = http("POST", "/threads/" .. id .. "/reject", { paths = { "lnk/victim.txt" }, confirm = true })
  r = op_result(id, b)
  eq(r.state, "done", "reject through a symlinked dir runs [" .. oneline(json.encode(r)) .. "]")
  local p1 = type(r.result) == "table" and type(r.result.paths) == "table" and r.result.paths[1] or {}
  eq(p1.action, "unchanged", "and reports the path unchanged")
  eq(read_file(outside .. "/victim.txt"), "keep me\n", "the file outside the worktree is still there")
  s, b = http("POST", "/threads/" .. id .. "/reject", { hunks = { { path = "lnk/victim.txt", hunk = 1 } }, confirm = true })
  r = op_result(id, b)
  eq(r.state, "failed", "a hunk through a symlinked dir fails")
  eq(read_file(outside .. "/victim.txt"), "keep me\n", "and leaves the outside file alone")
  s, b = http("POST", "/threads/" .. id .. "/reject", { paths = { "lnk" }, confirm = true })
  r = op_result(id, b)
  eq(r.state, "done", "reject the symlink itself [" .. oneline(json.encode(r)) .. "]")
  eq(sh("test -L " .. q(W .. "/lnk") .. " && echo link || echo gone"), "gone\n", "the link is removed")
  eq(read_file(outside .. "/victim.txt"), "keep me\n", "not what it pointed at")
  -- .git in any case, and anything inside it, is refused outright
  for _, bad in ipairs({ ".git", ".GIT", ".git/config", "sub/.Git/x" }) do
    eq((http("POST", "/threads/" .. id .. "/reject", { paths = { bad }, confirm = true })), 400, "path " .. bad .. " -> 400")
    eq((http("POST", "/threads/" .. id .. "/reject", { hunks = { { path = bad, hunk = 1 } }, confirm = true })), 400,
      "hunk path " .. bad .. " -> 400")
  end
  eq(git_in(W, "rev-parse --is-inside-work-tree"), "true\n", "the worktree is still a git work tree")
  -- a parent directory the agent deleted: reject puts the file back, the
  -- missing directories with it (git creates them), nested ones too
  local gone = root .. "/gone"
  sys.mkdir_p(gone)
  sh("mv " .. q(W .. "/sub") .. " " .. q(gone .. "/sub"))
  s, b = http("POST", "/threads/" .. id .. "/reject", { paths = { "sub/deep/d.txt" }, confirm = true })
  r = op_result(id, b)
  eq(r.state, "done", "reject a file under a deleted nested directory [" .. oneline(json.encode(r)) .. "]")
  p1 = type(r.result) == "table" and type(r.result.paths) == "table" and r.result.paths[1] or {}
  eq(p1.action, "restored", "and reports it restored")
  eq(read_file(W .. "/sub/deep/d.txt"), "deep\n", "sub/deep/d.txt is back")
  rc, o, e = cli("discard " .. id .. " sub/s.txt --yes")
  eq(rc, 0, "discard a file whose directory was deleted, from the CLI [" .. oneline(o .. e) .. "]")
  eq(read_file(W .. "/sub/s.txt"), "ess\n", "sub/s.txt is back")
  -- a hunk of a file under a deleted directory (the whole file is one hunk)
  sh("mv " .. q(W .. "/hdir") .. " " .. q(gone .. "/hdir"))
  s, b = http("POST", "/threads/" .. id .. "/reject", { hunks = { { path = "hdir/in/h.txt", hunk = 1 } }, confirm = true })
  r = op_result(id, b)
  eq(r.state, "done", "reject the hunk of a file under a deleted directory [" .. oneline(json.encode(r)) .. "]")
  eq(read_file(W .. "/hdir/in/h.txt"), "h1\nh2\nh3\n", "hdir/in/h.txt is back")
  -- a tracked directory swapped for a symlink to outside: the path differs
  -- (the file is gone from the tree), but its existing parent is a link, so
  -- the reject fails and writes nothing through it, for a path and a hunk
  local out2 = root .. "/outside2"
  sys.mkdir_p(out2)
  write_file(out2 .. "/t.txt", "outside tee\n")
  sh("mv " .. q(W .. "/ldir") .. " " .. q(gone .. "/ldir"))
  sh("ln -s " .. q(out2) .. " " .. q(W .. "/ldir"))
  s, b = http("POST", "/threads/" .. id .. "/reject", { paths = { "ldir/t.txt" }, confirm = true })
  r = op_result(id, b)
  eq(r.state, "failed", "reject through a symlinked parent fails [" .. oneline(json.encode(r)) .. "]")
  eq(read_file(out2 .. "/t.txt"), "outside tee\n", "and the file outside is untouched")
  s, b = http("POST", "/threads/" .. id .. "/reject", { hunks = { { path = "ldir/t.txt", hunk = 1 } }, confirm = true })
  r = op_result(id, b)
  eq(r.state, "failed", "a hunk through a symlinked parent fails")
  eq(read_file(out2 .. "/t.txt"), "outside tee\n", "and the file outside is still untouched")
  ck(sh("test -L " .. q(W .. "/ldir") .. " && echo link"):find("link", 1, true), "the link is left as it was")
  -- the link itself can be rejected; then the directory comes back
  s, b = http("POST", "/threads/" .. id .. "/reject", { paths = { "ldir", "ldir/t.txt" }, confirm = true })
  r = op_result(id, b)
  eq(r.state, "done", "reject the link, then the file under it [" .. oneline(json.encode(r)) .. "]")
  eq(read_file(W .. "/ldir/t.txt"), "tee\n", "ldir/t.txt is back in a real directory")
  eq(read_file(out2 .. "/t.txt"), "outside tee\n", "and the outside file never changed")
  eq(git_in(W, "status --porcelain -- sub hdir ldir"), "", "sub, hdir and ldir match the base again")
  -- an ignored file is not in any checkpoint, so it is never deleted
  local excl = git_in(W, "rev-parse --git-path info/exclude"):gsub("%s+$", "")
  if excl:sub(1, 1) ~= "/" then excl = W .. "/" .. excl end
  sys.mkdir_p((excl:gsub("/[^/]+$", "")))
  write_file(excl, (read_file(excl) or "") .. "keep.log\n")
  write_file(W .. "/keep.log", "ignored\n")
  s, b = http("POST", "/threads/" .. id .. "/reject", { paths = { "keep.log" }, confirm = true })
  r = op_result(id, b)
  eq(r.state, "done", "reject an ignored file runs")
  eq(read_file(W .. "/keep.log"), "ignored\n", "and the ignored file is kept")
  -- a directory is reported unchanged, not 'deleted'
  sys.mkdir_p(W .. "/newdir"); write_file(W .. "/newdir/z.txt", "zed\n")
  s, b = http("POST", "/threads/" .. id .. "/reject", { paths = { "newdir" }, confirm = true })
  r = op_result(id, b)
  p1 = type(r.result) == "table" and type(r.result.paths) == "table" and r.result.paths[1] or {}
  eq(r.state == "done" and p1.action, "unchanged", "a directory is reported unchanged")
  eq(read_file(W .. "/newdir/z.txt"), "zed\n", "and its file is kept")
  s, b = http("POST", "/threads/" .. id .. "/reject", { paths = { "newdir/z.txt" }, confirm = true })
  r = op_result(id, b)
  eq(r.state, "done", "the file in it can be rejected")
  eq(read_file(W .. "/newdir/z.txt"), nil, "and is deleted")
  -- a hunk reject works when the user's git config sets diff.noprefix
  git_in(W, "config diff.noprefix true")
  s, b = http("POST", "/threads/" .. id .. "/reject", { hunks = { { path = "big.txt", hunk = 2 } }, confirm = true })
  r = op_result(id, b)
  eq(r.state, "done", "reject a hunk with diff.noprefix=true [" .. oneline(json.encode(r)) .. "]")
  local want2 = {}
  for i = 1, 20 do want2[i] = big[i] end
  want2[2] = "X2"
  eq(read_file(W .. "/big.txt"), table.concat(want2, "\n") .. "\n", "hunk 2 is back to the base, hunk 1 is kept")
  git_in(W, "config --unset diff.noprefix")
  write_file(W .. "/big.txt", BIG1)   -- the comments below anchor on turn 1's content

  -- ---- BMUX-358: a patch written to a file as it is applies ----------------------------
  do
    local clean = root .. "/clean"
    git_in(repo, "worktree add -q --detach " .. q(clean) .. " " .. q(git_in(W, "merge-base main HEAD"):gsub("%s+$", "")))
    local function applies(what, patch)
      ck(type(patch) == "string" and patch:sub(-1) == "\n", what .. " ends its last line")
      write_file(root .. "/as-is.diff", type(patch) == "string" and patch or "")
      local said = git_in(clean, "apply --check --whitespace=nowarn " .. q(root .. "/as-is.diff") .. " && echo applies")
      ck(said:find("applies", 1, true), what .. " applies [" .. oneline(said) .. "]")
    end
    s, b = http("GET", "/threads/" .. id .. "/diff?format=patch")
    applies("GET /threads/:id/diff?format=patch", type(b) == "table" and b.patch)
    s, b = http("GET", "/threads/" .. id .. "/files/big.txt")
    applies("GET /threads/:id/files/big.txt", type(b) == "table" and b.patch)
    s, b = http("POST", "/threads/" .. id .. "/diff", {})
    r = op_result(id, b)
    applies("POST /threads/:id/diff", type(r.result) == "table" and r.result.patch)
  end

  -- ---- BMUX-211: review comments sent as one anchored prompt -------------------------
  eq((http("POST", "/threads/" .. id .. "/comments/send", {})), 409, "send with nothing pending -> 409")
  eq((http("POST", "/threads/" .. id .. "/comments", { path = "big.txt", line = 0, text = "x" })), 400, "line 0 -> 400")
  eq((http("POST", "/threads/" .. id .. "/comments", { path = "/etc/passwd", line = 1, text = "x" })), 400, "an absolute path -> 400")
  eq((http("POST", "/threads/" .. id .. "/comments", { path = "big.txt", line = 2, text = "  " })), 400, "no text -> 400")
  s, b = http("POST", "/threads/" .. id .. "/comments", { path = "big.txt", line = 19, text = "why X19?" })
  eq(s, 201, "add a comment [" .. oneline(type(b) == "table" and json.encode(b) or b) .. "]")
  s, b = http("POST", "/threads/" .. id .. "/comments", { path = "big.txt", line = 2, side = "old", text = "keep line 2" })
  eq(s, 201, "add an old-side comment")
  s, b = http("POST", "/threads/" .. id .. "/comments", { path = "a.txt", line = 1, text = "drop me" })
  local drop = type(b) == "table" and b.comment and b.comment.id
  eq((http("DELETE", "/threads/" .. id .. "/comments/" .. tostring(drop))), 200, "delete a pending comment")
  -- the CLI adds one too, and lists them
  rc, o, e = cli("comment " .. id .. " big.txt:5 " .. q("and line five"))
  eq(rc, 0, "thread comment PATH:LINE TEXT [" .. oneline(o .. e) .. "]")
  -- pending comments survive a restart (they are on the row)
  stop_serve()
  if not start_serve() then return end
  s, b = http("GET", "/threads/" .. id .. "/comments")
  local cs = type(b) == "table" and b.comments or {}
  eq(#cs, 3, "three comments pending after a restart")
  rc, o = cli("comments " .. id)
  ck(rc == 0 and o:find("big.txt:19", 1, true) and o:find("big.txt:2 (old)", 1, true) and o:find("big.txt:5", 1, true)
    and not o:find("a.txt", 1, true), "thread comments lists them [" .. oneline(o) .. "]")
  local before = #(read_file(reqlog) or "")
  rc, o, e = cli("comments " .. id .. " --send")
  eq(rc, 0, "thread comments --send runs the turn [" .. oneline(o .. e) .. "]")
  ck(o:find("noted the comments", 1, true), "and streams the reply [" .. oneline(o) .. "]")
  local sent = (read_file(reqlog) or ""):sub(before + 1)
  ck(sent:find("big.txt:19: why X19?", 1, true) and sent:find("big.txt:2 (old): keep line 2", 1, true)
    and sent:find("big.txt:5: and line five", 1, true), "the model got one prompt with every anchor [" .. oneline(sent:sub(1, 400)) .. "]")
  ck(not sent:find("drop me", 1, true), "not the deleted one")
  s, b = http("GET", "/threads/" .. id .. "/comments")
  eq(type(b) == "table" and #b.comments, 0, "sending cleared them")
  ck(idle(id) ~= nil, "the comments turn ends")

  -- ---- BMUX-130 #5598: the diff off the loop --------------------------------------
  -- a git that takes 2 s while the flag file exists; POST /threads/:id/diff
  -- runs it as proc children on a background actor, so GET /routes answers
  -- at once while the diff is still being computed
  local realgit = sh("command -v git"):gsub("%s+$", "")
  local stub, flag = root .. "/stub", root .. "/slow.flag"
  sys.mkdir_p(stub)
  write_file(stub .. "/git", "#!/bin/sh\n[ -f " .. q(flag) .. " ] && sleep 2\nexec " .. q(realgit) .. ' "$@"\n')
  os.execute("chmod 700 " .. q(stub .. "/git"))
  stop_serve()
  serve_extra = string.format("PATH=%q", stub .. ":" .. (os.getenv("PATH") or "/usr/bin:/bin"))
  if not start_serve() then return end
  write_file(W .. "/fresh.txt", "untracked only\n")
  write_file(flag, "1")
  local function ms() local p = io.popen("python3 -c 'import time; print(int(time.time()*1000))'"); local v = tonumber(p:read("l")); p:close(); return v end
  local t0 = ms()
  s, b = http("POST", "/threads/" .. id .. "/diff", { mode = "uncommitted" })
  local t1 = ms()
  eq(s, 202, "POST diff starts an op [" .. oneline(type(b) == "table" and json.encode(b) or b) .. "]")
  ck(t1 - t0 < 1500, "and answers before git does (" .. (t1 - t0) .. " ms)")
  local t2 = ms()
  local rs = http("GET", "/routes")
  local t3 = ms()
  eq(rs, 200, "GET /routes while the diff runs")
  ck(t3 - t2 < 500, "GET /routes is not held by the slow git (" .. (t3 - t2) .. " ms, want < 500)")
  local st0, ob0 = http("GET", "/threads/" .. id .. "/ops/" .. tostring(b.op and b.op.id))
  eq(st0 == 200 and ob0.op.state, "running", "the diff is still running then")
  local d = op_result(id, b)
  os.remove(flag)
  eq(d.state, "done", "the diff op finished [" .. oneline(json.encode(d)) .. "]")
  local dr = type(d.result) == "table" and d.result or {}
  ck(files_of(dr):find("A fresh.txt", 1, true), "it names the untracked file [" .. files_of(dr) .. "]")
  ck(type(dr.patch) == "string" and dr.patch:find("+untracked only", 1, true), "with its added line")
  s, b = http("GET", "/threads/" .. id .. "/diff?mode=uncommitted&format=stat")
  eq(files_of(dr), s == 200 and files_of(b), "the same files as GET /threads/:id/diff")
  serve_extra = ""

  s, b = http("GET", "/routes")
  local have = {}
  for _, rr in ipairs(type(b) == "table" and b.routes or {}) do have[rr.method .. " " .. rr.path] = true end
  for _, n in ipairs({ "POST /threads/([^/]+)/reject", "POST /threads/([^/]+)/comments", "GET /threads/([^/]+)/comments",
    "POST /threads/([^/]+)/comments/send", "DELETE /threads/([^/]+)/comments/([%w_]+)", "POST /threads/([^/]+)/diff" }) do
    ck(have[n], "/routes lists " .. n)
  end
end, debug.traceback)

stop_serve()
os.execute(string.format("curl -s --max-time 5 http://127.0.0.1:%d/quit >/dev/null 2>&1", mport or 0))
srv:close()
if not result_ok then fails = fails + 1; io.write("  FAIL: error: ", tostring(err), "\n") end

if fails == 0 then
  io.write("ok  serve_threads_review: show after restart, reject, review comments, diff off the loop\n")
  os.exit(0)
end
io.write(string.format("FAIL serve_threads_review: %d check(s) failed (logs in %s)\n", fails, root))
os.exit(1)
