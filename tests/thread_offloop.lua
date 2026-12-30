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
--   * an op route (revert, commit) holds the thread while its guards run off
--     the loop: a prompt, a DELETE or another op meanwhile is 409 busy, and a
--     refused op releases the hold
--   * past BOGGART_ROUTE_TIMEOUT_S the answer is 504 {code = "timeout", route}
--   * POST reject's handler runs no git; a trigger firing into a new thread
--     makes its worktree off the loop (the fire route answers at once); a
--     multi-repo turn end checkpoints the other repositories off the loop,
--     and a revert meanwhile waits for them instead of skipping them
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
  -- return the answer that ended the wait: asked again, a state that flickers says no
  while true do
    local got = until_fn()
    if got or uv.now() - t0 >= limit_ms then return got end
    if sched.count() > 0 then sched.step(true) else uv.run("once") end
    uv.update_time()
  end
end

-- start_request(method, path, body) -> wait(limit_ms) -> status, decoded
-- body: curl as a child process; wait drives the loop and the scheduler
-- until it answers. request() starts one and waits for it.
local function start_request(method, path, body)
  local out = F.real .. "/curl-" .. tostring(uv.hrtime()) .. ".out"
  local args = { "-sS", "--max-time", "60", "--unix-socket", sock, "-X", method, "-o", out,
    "-w", "%{http_code}" }
  if body ~= nil then
    args[#args + 1] = "-H"; args[#args + 1] = "content-type: application/json"
    args[#args + 1] = "--data-binary"; args[#args + 1] = json.encode(body)
  end
  args[#args + 1] = "http://localhost" .. path
  local pipe = uv.new_pipe(false)
  local code_text, exited, eof = "", false, false
  -- over when curl has gone and what it printed is all read, in either order
  local function done() return exited and eof end
  local h = uv.spawn("curl", { args = args, stdio = { nil, pipe, nil } }, function() exited = true end)
  assert(h, "curl did not start")
  children[#children + 1] = h
  uv.read_start(pipe, function(_, data)
    if data then code_text = code_text .. data else eof = true end
  end)
  return function(limit_ms)
    drive(limit_ms or 60000, done)
    pcall(uv.read_stop, pipe); pcall(uv.close, pipe)
    local text = F.read(out) or ""
    os.remove(out)
    local okj, dec = pcall(json.decode, text)
    return tonumber(code_text), okj and dec or text
  end, done
end
local function request(method, path, body, limit_ms)
  return (start_request(method, path, body))(limit_ms)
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

  -- ---- dirty and diff are one snapshot (BMUX-230) ----------------------------------
  -- the thread changes right after a refresh's first git step: that refresh may
  -- see the change or not, but not in one of the two answers only
  do
    local snap = assert(ts.create_worktree{ repo = repo, title = "snapshot", base = "main" })
    local bin1, armed = F.real .. "/racebin", F.real .. "/race-armed"
    sys.mkdir_p(bin1)
    local real1, path1 = (sh("command -v git")), os.getenv("PATH")
    write(bin1 .. "/git", "#!/bin/sh\n" .. q(real1) .. " \"$@\"\nrc=$?\nif [ -f " .. q(armed) .. " ]; then rm -f "
      .. q(armed) .. "; echo x > " .. q(snap.cwd .. "/r1.txt") .. "; echo x > " .. q(snap.cwd .. "/r2.txt") .. "; fi\nexit $rc\n")
    sh("chmod +x " .. q(bin1 .. "/git"))
    uv.os_setenv("PATH", bin1 .. ":" .. path1)
    -- one refresh, then one read: a read answers from the last refresh (and
    -- starts another, which would hide a split answer from a second read)
    local function refreshed()
      api.refresh_dirty(snap.id)
      ok(drive(60000, function() return sched.count() == 0 end), "the refresh ended")
      local _, tb = request("GET", "/threads/" .. snap.id)
      local t = type(tb) == "table" and tb.thread or {}
      drive(60000, function() return sched.count() == 0 end)
      return t
    end
    drive(60000, function() return sched.count() == 0 end)
    write(armed, "")
    local t1 = refreshed()
    eq(sys.stat(armed), nil, "the files changed during the refresh")
    eq(t1.dirty_files, t1.diff.files, "dirty and diff count one snapshot")
    eq(t1.dirty, t1.diff.files > 0, "... and agree on whether there is a change")
    -- a commit is in the diff and leaves the tree clean
    F.commit_in(snap, "r3.txt", "x\n", "all of it")
    t1 = refreshed()
    eq(t1.dirty, false, "a committed thread is clean"); eq(t1.dirty_files, 0, "... with no dirty files")
    eq(t1.diff.files, 3, "... and its diff has what it committed")
    -- uncommitted work inside a submodule: DELETE refuses it as dirty (git
    -- status shows it), so the thread says so too
    local sub = snap.cwd .. "/sub"
    local GS = "git -C " .. q(sub) .. " -c user.name=t -c user.email=t@example.invalid -c commit.gpgsign=false "
    sh("git init -q " .. q(sub)); write(sub .. "/s.txt", "one\n")
    sh(GS .. "add -A"); sh(GS .. "commit -q -m sub")
    F.commit_in(snap, "r4.txt", "x\n", "with a submodule")
    eq(refreshed().dirty, false, "a clean submodule is not a change")
    write(sub .. "/s.txt", "two\n")
    t1 = refreshed()
    eq(t1.dirty, true, "an edit inside a submodule is uncommitted work"); eq(t1.dirty_files, 1, "... of one path")
    os.remove(sub .. "/s.txt"); sh(GS .. "checkout -q -- s.txt"); write(sub .. "/new.txt", "new\n")
    eq(refreshed().dirty, true, "so is a new file inside it")
    sh(GS .. "add -A"); sh(GS .. "commit -q -m more"); write(sub .. "/s.txt", "three\n")
    eq(refreshed().dirty_files, 1, "a submodule that moved and is edited counts once")
    uv.os_setenv("PATH", path1)
  end

  -- ---- who answers a prompt's asks, by route (BMUX-230) ------------------------------
  do
    local seen
    local h_ = bog.events.on("serve:prompt", function(_, ev) seen = ev end, { desc = "test" })
    local function approvals_of(body, path)
      local t = assert(ts.create_worktree{ repo = repo, title = "asks", base = "main" })
      local sid = bog.store.sess_create("asks", "m")
      ts.set(t.id, { session_id = sid })
      if body.sid then body.sid = sid end
      if body.thread then body.thread = t.id end
      seen = nil
      eq((request("POST", path or "/prompt", body)), 202, "a prompt is accepted")
      eq(seen and seen.thread_id, t.id, "... as the thread's turn")
      return seen and seen.approvals
    end
    eq(approvals_of({ text = "x", thread = true }), "park", "POST /prompt {thread} parks its asks")
    eq(approvals_of({ text = "x", sid = true }), "headless", "POST /prompt {sid} answers them by policy")
    eq(approvals_of({ text = "x", sid = true, approvals = "park" }), "park", "... unless it says park")
    bog.events.off(h_)
  end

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

  -- ---- many slow diffs: a running op is never dropped, and there is a cap (BMUX-267)
  do
    uv.os_setenv("SLOWGIT_S", "1")
    local running, refused, waits = {}, 0, {}
    for i = 1, 25 do waits[i] = start_request("POST", "/threads/" .. id .. "/diff", { format = "stat" }) end
    for _, w in ipairs(waits) do
      local st, bb = w()
      if st == 202 then running[#running + 1] = bb.op.id
      else
        refused = refused + 1
        eq(st, 429, "past the cap a diff is refused"); eq(type(bb) == "table" and bb.code, "busy_diffs", "... by code")
      end
    end
    ok(refused > 0, "25 slow diffs reach the cap (" .. #running .. " started)")
    for _, oid in ipairs(running) do
      local fin
      drive(120000, function()
        local st, bb = request("GET", "/threads/" .. id .. "/ops/" .. oid)
        eq(st, 200, "a started diff op is found while it runs and after")
        fin = st ~= 200 or bb.op.state ~= "running"
        return fin
      end)
    end
    uv.os_setenv("SLOWGIT_S", "0")
    -- kept results are bounded: the oldest finished ones go first
    local last
    for _ = 1, api.DIFF_OPS_KEPT + 1 do
      local st, bb = request("POST", "/threads/" .. id .. "/diff", { format = "stat" })
      eq(st, 202, "a diff once the others ended"); last = bb.op.id
      wait_op(id, last)
    end
    eq((request("GET", "/threads/" .. id .. "/ops/" .. running[1])), 404, "the oldest finished result is dropped")
    eq((request("GET", "/threads/" .. id .. "/ops/" .. last)), 200, "the newest is kept")
  end

  -- ---- GET /usage over a large store keeps the loop turning (BMUX-305) ------------
  do
    local N = 60000
    assert(bog.db:exec("BEGIN IMMEDIATE"))
    local now = os.time()
    for i = 1, N do
      bog.db:run("INSERT INTO records(ts,run_id,agent_id,parent_id,kind,payload) VALUES(?,?,?,?,?,?)",
        { now - i // 10, 1, i % 50, 0, "span:turn", '{"model":"m' .. (i % 7) .. '","provider":"local","in_tokens":10,"out_tokens":1}' })
    end
    assert(bog.db:exec("COMMIT"))
    -- the summary gives the loop a turn between pages, and the route runs it
    -- where it can. Counted, not timed: a stall of the machine is not a held
    -- loop. The first pause is held until another request has been answered,
    -- which only happens when a pause does hand the loop back.
    local usage = require("usage")
    local real, pauses, answered = usage.summary, 0, false
    usage.summary = function(o)
      local pause = o.pause
      local limit = uv.hrtime() + 60e9
      o.pause = pause and function()
        pauses = pauses + 1
        repeat pause() until answered or uv.hrtime() > limit
      end
      return real(o)
    end
    local rr, ms, ticks, gap = timed(function()
      local wait = start_request("GET", "/usage?range=7d")
      drive(60000, function() return pauses > 0 end)
      eq((request("GET", "/health")), 200, "another request is answered while the summary is being read")
      eq(pauses, 1, "... before it went on")
      answered = true
      return wait(120000)
    end)
    usage.summary = real
    eq(rr[1], 200, "GET /usage over " .. N .. " records")
    local tot = type(rr[2]) == "table" and rr[2].totals or {}
    eq(tot.calls, N, "... counts every one"); eq(tot.input_tokens, 10 * N, "... and sums them")
    io.write(string.format("thread_offloop: GET /usage took %d ms; %d ticks, longest gap %d ms\n", ms, ticks, gap))
    ok(pauses >= N // usage.PAGE, "... the loop had a turn between pages (" .. pauses .. " pauses)")
    bog.db:run("DELETE FROM records WHERE kind='span:turn'", {})
  end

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

  -- ---- the thread is held while the guards run off the loop (BMUX-237) -------------
  -- An op route claims the thread before its guards yield: a prompt, a DELETE
  -- or another op sent meanwhile is 409 busy, as when the guards ran on the
  -- loop, and the op admitted afterwards is the only one.
  uv.os_setenv("SLOWGIT_S", "0")
  write(row.cwd .. "/a.txt", "turn-a\n")
  local nturn = assert(T.checkpoint_turn(ts.get(id)))
  write(row.cwd .. "/a.txt", "turn-b\n")
  assert(T.checkpoint_turn(ts.get(id)))
  local function busy(st, bb) return st == 409 and type(bb) == "table" and bb.code == "busy" end
  local function body_text(bb) return type(bb) == "table" and json.encode(bb):sub(1, 200) or tostring(bb) end
  for _, rc in ipairs({
    { "revert", "/revert", { turn = type(nturn) == "number" and nturn or 1, confirm = true, force = true, files_only = true } },
    { "commit", "/commit", { message = "held", confirm = true } },
  }) do
    if rc[1] == "commit" then write(row.cwd .. "/held.txt", "to commit\n") end
    uv.os_setenv("SLOWGIT_S", "3.0")
    local wait_op_req, op_done = start_request("POST", "/threads/" .. id .. rc[2], rc[3])
    drive(150, op_done)
    ok(not op_done(), rc[1] .. ": its guards are still running when the others arrive")
    -- git stays slow: the refusals below read no git, so they answer at once
    local ps, pb = request("POST", "/threads/" .. id .. "/prompt", { text = "sneak in" })
    ok(busy(ps, pb), "... a prompt meanwhile is 409 busy (" .. tostring(ps) .. " " .. body_text(pb) .. ")")
    -- the hold is an op a client can look up while it lasts (BMUX-310)
    local _, tb = request("GET", "/threads/" .. id)
    local held_op = type(tb) == "table" and tb.thread and tb.thread.op or {}
    if held_op ~= json.null and held_op.guard then
      local gs, gb = request("GET", "/threads/" .. id .. "/ops/" .. held_op.id)
      if not op_done() then
        eq(gs, 200, "... the guard op resolves")
        eq(type(gb) == "table" and gb.op and gb.op.guard, true, "... and says it is a guard hold")
      end
    end
    if not op_done() then
      eq(held_op ~= json.null and held_op.guard, true, "... the thread's op is marked guard while the guards run")
    end
    ok(not op_done(), "... answered while the " .. rc[1] .. "'s guards still ran")
    local ds, db = request("DELETE", "/threads/" .. id .. "?force=1&discard=1")
    ok(busy(ds, db), "... a DELETE meanwhile is 409 busy (" .. tostring(ds) .. " " .. body_text(db) .. ")")
    local cs, cb = request("POST", "/threads/" .. id .. "/push", { confirm = true })
    ok(busy(cs, cb), "... another op meanwhile is 409 busy (" .. tostring(cs) .. " " .. body_text(cb) .. ")")
    -- (on a loaded machine the guards may finish by now; the op that
    -- started then holds the thread, so these stay 409 busy either way)
    io.write("thread_offloop: ", rc[1], " guards still running after the three refusals: ",
      tostring(not op_done()), "\n")
    uv.os_setenv("SLOWGIT_S", "0")
    local rs, rb = wait_op_req(30000)
    ok(rs == 202 or rs == 409, "... the " .. rc[1] .. " answers once its guards finish (" .. tostring(rs) .. " " .. body_text(rb) .. ")")
    if rs == 202 then
      local o2 = wait_op(id, rb.op.id)
      ok(o2 and o2.state ~= "running", "... and its op ends (" .. tostring(o2 and o2.state) .. ")")
    end
    local gs, gb = request("GET", "/threads/" .. id)
    eq(gs, 200, "... the thread reads")
    ok(type(gb) == "table" and gb.thread and (gb.thread.op == nil or gb.thread.op == json.null),
      "... and nothing holds it afterwards (" .. body_text(gb and gb.thread and gb.thread.op) .. ")")
    ok(ts.get(id) and ts.get(id).state ~= "removed", "... the thread was not removed under it")
  end
  -- a refused op releases the hold: the next op is admitted
  s, b = request("POST", "/threads/" .. id .. "/revert", { turn = 999, confirm = true, force = true, files_only = true })
  ok(s ~= 202 and not busy(s, b), "a revert to a turn that never was is refused, not busy (" .. tostring(s) .. ")")
  s, b = request("POST", "/threads/" .. id .. "/commit", { message = "after refusal", confirm = true })
  ok(s == 202, "... and the hold is gone: a commit is admitted (" .. tostring(s) .. " " .. body_text(b) .. ")")
  if s == 202 then wait_op(id, b.op.id) end

  -- a cleanup's claim resolves too, for as long as it holds the thread
  do
    local release = assert(api.claim(id, "cleanup"))
    local _, tb = request("GET", "/threads/" .. id)
    eq(tb.thread.op.kind, "cleanup", "a claimed thread shows the op")
    eq((request("GET", "/threads/" .. id .. "/ops/" .. tb.thread.op.id)), 200, "... and its id resolves")
    release()
  end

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

  -- ---- POST reject: its handler runs no git; the op's git is proc children ---------
  uv.os_setenv("SLOWGIT_S", "0.05")
  write(row.cwd .. "/rej.txt", "to reject\n")
  s, b = request("POST", "/threads/" .. id .. "/reject", { paths = { "rej.txt" }, confirm = true })
  eq(s, 202, "POST reject answers 202 (" .. body_text(b) .. ")")
  op = type(b) == "table" and b.op and wait_op(id, b.op.id)
  eq(op and op.state, "done", "... the reject op finishes (" .. tostring(op and op.error) .. ")")
  eq(sys.stat(row.cwd .. "/rej.txt"), nil, "... the file is gone")
  eq((probe_lines("POST /threads/([^/]+)/reject")), 0, "... no synchronous git in the handler ["
    .. select(2, probe_lines("POST /threads/([^/]+)/reject")) .. "]")

  -- ---- a trigger into a new thread: the worktree is made off the loop ---------------
  uv.os_setenv("SLOWGIT_S", "0.2")
  s, b = request("POST", "/triggers", { name = "ol-fresh", when = { every = 86400 }, run = "trigger work off the loop",
    target = { new_thread = { repo = repo, title = "from a trigger", base = "main" } } })
  eq(s, 201, "a trigger into a new thread (" .. body_text(b) .. ")")
  local before_ids = {}
  for _, t0 in ipairs(ts.list({})) do before_ids[t0.id] = true end
  local tr, tms = timed(function() return request("POST", "/triggers/ol-fresh/fire", {}) end)
  eq(tr[1], 200, "POST /triggers/:name/fire answers")
  ok(tms < 1500, "... at once, before the worktree is made (" .. tms .. " ms)")
  eq((probe_lines("POST /triggers/([%w_%-%.]+)/fire")), 0, "... no synchronous git in the fire route ["
    .. select(2, probe_lines("POST /triggers/([%w_%-%.]+)/fire")) .. "]")
  local made
  local _, wms, wticks, wgap = timed(function()
    return drive(60000, function()
      for _, t0 in ipairs(ts.list({})) do
        if not before_ids[t0.id] and t0.title == "from a trigger" and t0.cwd and sys.stat(t0.cwd) == "dir" then made = t0 end
      end
      return made ~= nil
    end)
  end)
  ok(made ~= nil, "the trigger opened its thread")
  ok(wticks >= 5 and wgap * 3 < wms, string.format("... while the loop kept turning: %d ticks, longest gap %d of %d ms",
    wticks, wgap, wms))
  require("triggers").remove("ol-fresh")
  if made then drive(5000, function() return ts.get(made.id) and ts.get(made.id).state ~= "running" end) end

  -- ---- a multi-repo turn end: the other repositories' checkpoints off the loop ------
  uv.os_setenv("SLOWGIT_S", "0")
  local B2, GB2 = F.new_repo("ol2")
  s, b = request("POST", "/threads", { repo = repo, repos = { B2 }, title = "two repos off the loop", base = "main" })
  eq(s, 201, "a multi-repo thread (" .. body_text(b) .. ")")
  local mt = type(b) == "table" and b.thread or {}
  local lib = mt.repos and mt.repos[2] or {}
  write(mt.cwd .. "/m1.txt", "app\n"); write(lib.cwd .. "/l1.txt", "lib\n")
  uv.os_setenv("SLOWGIT_S", "0.3")
  local cp, cb_ms, pending_after
  local ev_repos
  local sub = bog.events.on("thread:checkpoint_repos", function(_, d) if d.thread_id == mt.id then ev_repos = d.repos end end)
  local cbt = uv.new_timer()
  uv.timer_start(cbt, 0, 0, function()
    uv.update_time(); local t0 = uv.now()
    cp = T.checkpoint_turn(ts.get(mt.id))
    uv.update_time(); cb_ms = uv.now() - t0
    pending_after = T.extra_checkpoints_pending(mt.id)
  end)
  drive(30000, function() return cp ~= nil end)
  uv.close(cbt)
  ok(cp and cp.n == 1, "the turn is checkpointed in the first repository on the spot")
  eq(pending_after, 1, "... the other repository's checkpoint is still running off the loop")
  local lref = "refs/boggart/" .. tostring(mt.id) .. "/turn-1"
  -- a revert meanwhile waits for it (with a deadline) rather than skip lib
  s, b = request("POST", "/threads/" .. tostring(mt.id) .. "/revert", { turn = 1, confirm = true, force = true, files_only = true })
  eq(s, 202, "a revert to that turn is admitted (" .. body_text(b) .. ")")
  op = type(b) == "table" and b.op and wait_op(mt.id, b.op.id)
  eq(op and op.state, "done", "... and finishes (" .. tostring(op and op.error) .. ")")
  eq(op and op.result and type(op.result.skipped) == "table" and #op.result.skipped, 0,
    "... having waited for lib's checkpoint: nothing skipped (" .. body_text(op and op.result) .. ")")
  drive(30000, function() return T.extra_checkpoints_pending(mt.id) == 0 and ev_repos ~= nil end)
  eq(select(2, sh(GB2 .. "rev-parse --verify -q " .. lref)), 0, "lib has turn 1's checkpoint")
  ok(type(ev_repos) == "table" and ev_repos[1] and ev_repos[1].name == "ol2" and ev_repos[1].sha,
    "thread:checkpoint_repos reports it (" .. body_text(ev_repos) .. ")")
  bog.events.off(sub)
  uv.os_setenv("SLOWGIT_S", "0")
  assert(ts.remove(mt.id, { force = true, discard = true }))

  -- ---- the deadline: a route whose git runs past it answers 504 ----------------
  local saved = api.ROUTE_DEADLINE_S
  api.ROUTE_DEADLINE_S = 0.3
  uv.os_setenv("SLOWGIT_S", "0.5")
  s, b = request("GET", "/threads/" .. id .. "/diff")
  eq(s, 504, "past the deadline the answer is 504")
  eq(type(b) == "table" and b.code, "timeout", "... code timeout")
  eq(type(b) == "table" and b.route, "diff", "... naming the route's op, which may still complete")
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
