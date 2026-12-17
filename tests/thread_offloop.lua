-- thread_offloop.lua -- BMUX-237 (rest): the thread route handlers that need
-- git answer from a background actor, so the serve loop keeps serving while
-- git runs, with the same HTTP contract and a deadline on the answer.
--   * a deferred reply (src/lserve.c "defer"): the route keeps req.reply and
--     answers later; the client sees an ordinary response
--   * with every git call slowed down, GET /threads/:id/diff, commits, a
--     commit's diff, a turn's diff, a file, POST /threads, POST commit, POST
--     revert and DELETE answer as before while a 20 ms timer on the loop
--     keeps ticking
--   * none of them calls the synchronous C git capability from the handler
--     (BOGGART_GIT_PROBE)
--   * past BOGGART_ROUTE_TIMEOUT_S the answer is 504 {code = "timeout"}
-- An in-process serve on a unix socket; curl runs as a child the loop
-- watches, so the test can drive the loop and the scheduler while it waits.
-- Skips (77) when git or curl is missing; POSIX only.
local uv = require("uv")
if package.config:sub(1, 1) ~= "/" then io.write("thread_offloop: POSIX only, skipping\n"); os.exit(77) end
local F = dofile("tests/thread_fixture.lua")("thread_offloop")
local ok, eq, sh, q, write = F.ok, F.eq, F.sh, F.q, F.write
if not F.have("curl") then io.write("thread_offloop: curl not on PATH, skipping\n"); os.exit(77) end
local ts = require("threadstore")
local T = require("threadops")
local json = require("json")
local sched = (bog and bog.sched) or require("sched")

local sdir = assert(uv.fs_mkdtemp("/tmp/bog-ol-XXXXXX"))
local sock = sdir .. "/s"
local probe = F.real .. "/git-probe.log"
local control_up = false
local children = {}
local function teardown()
  if control_up then pcall(function() require("control").stop() end); pcall(uv.run, "nowait") end
  for _, h in ipairs(children) do pcall(uv.process_kill, h, "sigkill") end
  sh("rm -rf " .. q(sdir))
end

local function drive(limit_ms, until_fn)
  uv.update_time()
  local t0 = uv.now()
  while not until_fn() and uv.now() - t0 < limit_ms do
    if sched.count() > 0 then sched.step(true) else uv.run("once") end
    uv.update_time()
  end
  return until_fn()
end

-- request(method, path, body) -> status, decoded body: curl as a child
-- process; the loop and the scheduler are driven while it runs
local function request(method, path, body, limit_ms)
  local out = F.real .. "/curl-" .. tostring(uv.hrtime()) .. ".out"
  local args = { "-sS", "--max-time", "60", "--unix-socket", sock, "-X", method, "-o", out,
    "-w", "%{http_code}" }
  if body ~= nil then
    args[#args + 1] = "-H"; args[#args + 1] = "content-type: application/json"
    args[#args + 1] = "--data-binary"; args[#args + 1] = json.encode(body)
  end
  args[#args + 1] = "http://localhost" .. path
  local pipe = uv.new_pipe(false)
  local code_text, done = "", false
  local h = uv.spawn("curl", { args = args, stdio = { nil, pipe, nil } }, function()
    done = true
  end)
  assert(h, "curl did not start")
  children[#children + 1] = h
  uv.read_start(pipe, function(_, data) if data then code_text = code_text .. data end end)
  drive(limit_ms or 60000, function() return done end)
  pcall(uv.read_stop, pipe); pcall(uv.close, pipe)
  drive(200, function() return false end)
  local text = F.read(out) or ""
  os.remove(out)
  local okj, dec = pcall(json.decode, text)
  return tonumber(code_text), okj and dec or text
end

-- timed(fn) -> fn's results, elapsed ms, ticks, longest gap: a 20 ms timer on
-- the loop counts its own turns while fn runs
local function timed(fn)
  local ticks, max_gap = 0, 0
  uv.update_time()
  local last = uv.now()
  local ticker = uv.new_timer()
  uv.timer_start(ticker, 20, 20, function()
    uv.update_time()
    local now = uv.now()
    if now - last > max_gap then max_gap = now - last end
    last, ticks = now, ticks + 1
  end)
  local t0 = uv.now()
  local r = table.pack(fn())
  uv.update_time()
  local ms = uv.now() - t0
  uv.timer_stop(ticker); uv.close(ticker)
  return r, ms, ticks, max_gap
end

local function probe_lines(route)
  local n, all = 0, {}
  for line in (F.read(probe) or ""):gmatch("[^\n]+") do
    local r = line:match("^(.-)\t")
    if r == route then n = n + 1; all[#all + 1] = line end
  end
  return n, table.concat(all, " | ")
end

local function wait_op(id, op)
  local res
  drive(60000, function()
    local s, b = request("GET", "/threads/" .. id .. "/ops/" .. op)
    if s == 200 and type(b) == "table" and b.op and b.op.state ~= "running" then res = b.op; return true end
    return false
  end)
  return res
end

local result_ok, result_err = xpcall(function()
  local repo, G = F.new_repo("ol")
  os.remove(probe)
  uv.os_setenv("BOGGART_GIT_PROBE", probe)
  local control = require("control")
  assert(control.start{ socket = sock })
  control_up = true
  local api = require("threadapi")

  -- slow git: every git call (proc children and the C capability alike)
  -- sleeps first, so a handler that waited on git would stall the loop
  local realgit = (sh("command -v git"))
  local bindir = F.real .. "/slowbin"
  sys.mkdir_p(bindir)
  write(bindir .. "/git", "#!/bin/sh\nsleep \"${SLOWGIT_S:-0.05}\"\nexec " .. q(realgit) .. " \"$@\"\n")
  sh("chmod +x " .. q(bindir .. "/git"))
  local oldpath = os.getenv("PATH")
  uv.os_setenv("PATH", bindir .. ":" .. oldpath)

  -- ---- POST /threads: 201 as before, the worktree made off the loop ---------------
  uv.os_setenv("SLOWGIT_S", "0.05")
  local r = timed(function() return request("POST", "/threads", { repo = repo, title = "off the loop", base = "main" }) end)
  local s, b = r[1], r[2]
  eq(s, 201, "POST /threads answers 201 (deferred reply)")
  local id = type(b) == "table" and b.thread and b.thread.id
  ok(type(id) == "string", "... with the thread")
  local row = id and ts.get(id)
  ok(row and sys.stat(row.cwd) == "dir", "... and its worktree")
  eq((probe_lines("POST /threads")), 0, "POST /threads made no synchronous git call on the loop ["
    .. select(2, probe_lines("POST /threads")) .. "]")

  F.commit_in(row, "c1.txt", "committed\n", "c1")
  write(row.cwd .. "/u.txt", "uncommitted\n")
  local sha = (sh("git -C " .. q(row.cwd) .. " rev-parse HEAD"))
  assert(T.checkpoint_turn(ts.get(id)))

  -- ---- the read routes: same answers, the loop turning meanwhile ----------------
  uv.os_setenv("SLOWGIT_S", "0.15")
  local cases = {
    { "GET", "/threads/" .. id .. "/diff", "GET /threads/([^/]+)/diff", function(bb)
      return type(bb.files) == "table" and #bb.files == 2 end },
    { "GET", "/threads/" .. id .. "/diff?mode=uncommitted", "GET /threads/([^/]+)/diff", function(bb)
      return type(bb.files) == "table" and #bb.files == 1 and bb.files[1].path == "u.txt" end },
    { "GET", "/threads/" .. id .. "/commits", "GET /threads/([^/]+)/commits", function(bb)
      return type(bb.commits) == "table" and #bb.commits == 1 and bb.commits[1].sha == sha end },
    { "GET", "/threads/" .. id .. "/commits/" .. sha .. "/diff", "GET /threads/([^/]+)/commits/(%x+)/diff",
      function(bb) return bb.sha == sha and #bb.files == 1 end },
    { "GET", "/threads/" .. id .. "/turns/1/diff", "GET /threads/([^/]+)/turns/(%d+)/diff", function(bb)
      return type(bb.files) == "table" and #bb.files == 2 end },
    { "GET", "/threads/" .. id .. "/files/u.txt", "GET /threads/([^/]+)/files/(.+)", function(bb)
      return type(bb.patch) == "string" and bb.patch:find("uncommitted", 1, true) ~= nil end },
  }
  for _, c in ipairs(cases) do
    local rr, ms, ticks, gap = timed(function() return request(c[1], c[2]) end)
    local st, bb = rr[1], rr[2]
    eq(st, 200, c[1] .. " " .. c[2] .. " answers 200")
    ok(type(bb) == "table" and c[4](bb), "... with the same body [" .. (type(bb) == "table" and json.encode(bb):sub(1, 200) or tostring(bb)) .. "]")
    io.write(string.format("thread_offloop: %s %s took %d ms; %d ticks, longest gap %d ms\n", c[1], c[2], ms, ticks, gap))
    -- a handler holding the loop makes one gap as long as the request; off
    -- the loop the longest gap is one scheduler turn (relative bound: a
    -- loaded machine stretches every turn, BMUX-280)
    ok(ms > 300 and ticks >= 5 and gap * 3 < ms, string.format("... the loop kept turning: %d ticks, longest gap %d of %d ms",
      ticks, gap, ms))
    eq((probe_lines(c[3])), 0, "... no synchronous git in the handler [" .. select(2, probe_lines(c[3])) .. "]")
  end
  -- an unknown thread is still a plain 404
  local s404 = request("GET", "/threads/t_nope/diff")
  eq(s404, 404, "an unknown thread answers 404")

  -- ---- POST commit: the guards read git off the loop; 202 {op} as before ---------
  uv.os_setenv("SLOWGIT_S", "0.05")
  s, b = request("POST", "/threads/" .. id .. "/commit", { message = "from the route", confirm = true })
  eq(s, 202, "POST commit answers 202")
  local op = type(b) == "table" and b.op and wait_op(id, b.op.id)
  eq(op and op.state, "done", "... the commit op finishes (" .. tostring(op and op.error) .. ")")
  eq((probe_lines("POST /threads/([^/]+)/commit")), 0, "... no synchronous git in the handler ["
    .. select(2, probe_lines("POST /threads/([^/]+)/commit")) .. "]")
  s, b = request("POST", "/threads/" .. id .. "/commit", { message = "nothing", confirm = true })
  ok(s == 202 or s == 409, "a second commit with nothing to commit answers as before (" .. tostring(s) .. ")")
  if s == 202 then
    op = wait_op(id, b.op.id)
    eq(op and op.state, "failed", "... and fails (nothing to commit)")
  end

  -- ---- POST revert and DELETE: the checks and the removal off the loop -----------
  uv.os_setenv("SLOWGIT_S", "0.05")
  s, b = request("POST", "/threads/" .. id .. "/revert", { turn = 1 })
  eq(s, 428, "POST revert without confirm is 428 as before")
  s, b = request("POST", "/threads/" .. id .. "/revert", { turn = 1, confirm = true, force = true, files_only = true })
  eq(s, 202, "POST revert answers 202 (" .. (type(b) == "table" and tostring(b.error) or tostring(b)) .. ")")
  op = type(b) == "table" and b.op and wait_op(id, b.op.id)
  eq(op and op.state, "done", "... the revert op finishes (" .. tostring(op and op.error) .. ")")
  eq((probe_lines("POST /threads/([^/]+)/revert")), 0, "... no synchronous git in the handler ["
    .. select(2, probe_lines("POST /threads/([^/]+)/revert")) .. "]")
  local D = assert(ts.create_worktree{ repo = repo, title = "to delete", base = "main" })
  write(D.cwd .. "/scratch.txt", "x\n")
  s, b = request("DELETE", "/threads/" .. D.id)
  eq(s, 409, "DELETE of a dirty thread is 409 as before")
  eq(type(b) == "table" and b.code, "dirty", "... code dirty")
  eq(sys.stat(D.cwd), "dir", "... nothing removed")
  s, b = request("DELETE", "/threads/" .. D.id .. "?discard=1")
  eq(s, 200, "DELETE ?discard=1 answers 200")
  eq(type(b) == "table" and b.checkpoint, "refs/boggart/" .. D.id .. "/final", "... with the final checkpoint")
  eq(sys.stat(D.cwd), nil, "... the worktree is gone")
  eq((probe_lines("DELETE /threads/([^/]+)")), 0, "... no synchronous git in the handler ["
    .. select(2, probe_lines("DELETE /threads/([^/]+)")) .. "]")

  -- ---- the deadline: a route whose git runs past it answers 504 ----------------
  local saved = api.ROUTE_DEADLINE_S
  api.ROUTE_DEADLINE_S = 0.3
  uv.os_setenv("SLOWGIT_S", "0.5")
  s, b = request("GET", "/threads/" .. id .. "/diff")
  eq(s, 504, "past the deadline the answer is 504")
  eq(type(b) == "table" and b.code, "timeout", "... code timeout")
  api.ROUTE_DEADLINE_S = saved
  uv.os_setenv("SLOWGIT_S", "0")
  -- the late work's answer goes nowhere and breaks nothing: the next request is fine
  drive(3000, function() return false end)
  s = request("GET", "/threads/" .. id .. "/diff?format=stat")
  eq(s, 200, "after a timeout the route answers again")

  uv.os_setenv("PATH", oldpath)
  uv.os_unsetenv("SLOWGIT_S")
  uv.os_unsetenv("BOGGART_GIT_PROBE")
end, debug.traceback)

teardown()
F.finish(result_ok, result_err)
