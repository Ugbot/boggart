-- tests/thread_terminal.lua -- a terminal per thread (BMUX-203), over HTTP
-- against an in-process serve on a private unix socket.
--
-- #6229: POST /threads/:id/terminals opens a server terminal whose shell cwd
--        is the thread's worktree (pwd read back from the screen), and
--        GET /threads/:id lists the terminal id.
-- #6230: archiving the thread closes its idle terminals and keeps a busy one,
--        which closes by itself once its command ends (BMUX-290); a thread
--        that ends another way (landed) closes its idle ones. A closed
--        terminal is not in the thread's list.
-- Plus: the workspace boundary (a managed worktree that now resolves outside
-- $BOGGART_HOME/worktrees is refused), no client cwd, an ended thread gets
-- no terminal, the pane context reaches the shell, and every pty is closed.
local F = dofile("tests/thread_fixture.lua")("thread_terminal")
local uv = require("uv")
local ok, eq, sh, q = F.ok, F.eq, F.sh, F.q
if not F.have("curl") then io.write("thread_terminal: curl not on PATH, skipping\n"); os.exit(77) end
local ts = require("threadstore")
local T = require("threadops")
local json = require("json")
local proc = require("proc")
local sched = (bog and bog.sched) or require("sched")

local sdir = dofile("tests/scratch_guard.lua").dir("tt")
local sock = sdir .. "/s"
local control_up = false
local function teardown()
  if control_up then pcall(function() require("control").stop() end); pcall(uv.run, "nowait") end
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

local function http(method, path, body)
  local data = body ~= nil and (" -H 'content-type: application/json' --data-binary "
    .. q(type(body) == "string" and body or json.encode(body))) or ""
  local r = proc.run("curl -sS --max-time 10 --unix-socket " .. q(sock) .. " -X " .. method .. data
    .. " -w '\\n%{http_code}' " .. q("http://localhost" .. path), 15)
  local text, code = tostring(r.out or ""):match("^(.*)\n(%d%d%d)%s*$")
  local okj, dec = pcall(json.decode, text or "")
  return tonumber(code), okj and dec or text
end

local function screen(id)
  local s, page = http("GET", "/terminals/" .. id .. "/screen")
  if s ~= 200 or type(page) ~= "table" then return "" end
  local out = {}
  for _, row in ipairs(page.screen) do
    for _, cell in ipairs(row.cells) do out[#out + 1] = cell.text end
    out[#out + 1] = "\n"
  end
  return table.concat(out)
end
local function send(id, text)
  return (http("POST", "/terminals/" .. id .. "/input", { generation = 1, text = text }))
end
local function shows(id, needle, ms)
  return drive(ms or 15000, function() return screen(id):find(needle, 1, true) ~= nil end)
end

local result_ok, result_err = xpcall(function()
  local repo = F.new_repo("tt")
  local A = assert(ts.create_worktree{ repo = repo, title = "with a terminal", base = "main" })
  local real = assert(uv.fs_realpath(A.cwd))
  local control = require("control")
  assert(control.start{ socket = sock, auto_cleanup = false })
  control_up = true

  -- ---- #6229: a terminal in the thread's worktree ------------------------------------
  local s, b = http("POST", "/threads/" .. A.id .. "/terminals", { cols = 900, rows = 12 })
  eq(s, 201, "POST /threads/:id/terminals creates a terminal")
  local t1 = type(b) == "table" and b.terminal or {}
  ok(type(t1.id) == "string" and t1.id:match("^term%-") ~= nil, "... a server terminal id")
  eq(t1.cwd, real, "... whose cwd is the worktree's real path")
  eq(send(t1.id, "pwd -P; echo PANE=${BOGGART_PANE_ID:+set} THREAD=$BOGGART_THREAD_ID\n"), 200, "input reaches it")
  ok(shows(t1.id, real), "pwd read back from the screen is the worktree")
  ok(shows(t1.id, "PANE=set THREAD=" .. A.id), "the shell has the pane context and its thread id")
  local s2, g = http("GET", "/threads/" .. A.id)
  eq(s2, 200, "GET /threads/:id")
  local listed = type(g) == "table" and g.thread and g.thread.terminals or {}
  eq(#listed, 1, "GET /threads/:id lists one terminal")
  eq(listed[1] and listed[1].id, t1.id, "... the one just opened")
  eq(listed[1] and listed[1].busy, false, "... idle at its prompt")
  local s3, l = http("GET", "/threads?view=all")
  local in_list
  for _, th in ipairs(type(l) == "table" and l.threads or {}) do
    if th.id == A.id then in_list = th.terminals and th.terminals[1] and th.terminals[1].id end
  end
  eq(s3 == 200 and in_list, t1.id, "the thread list carries the terminal too")
  local s4, gt = http("GET", "/threads/" .. A.id .. "/terminals")
  eq(s4 == 200 and gt.terminals and gt.terminals[1] and gt.terminals[1].id, t1.id, "GET /threads/:id/terminals")

  -- ---- refusals ------------------------------------------------------------------
  eq((http("POST", "/threads/" .. A.id .. "/terminals", { cwd = "/" })), 400, "a client cwd is refused")
  eq((http("POST", "/threads/" .. A.id .. "/terminals", { cols = 0 })), 400, "bad geometry is refused")
  eq((http("POST", "/threads/t_nosuchthread/terminals", {})), 404, "an unknown thread is 404")
  eq((http("POST", "/threads/..%2f..%2fetc/terminals", {})), 400, "a traversal id is refused")
  -- a managed worktree that now resolves outside the worktrees root
  local B = assert(ts.create_worktree{ repo = repo, title = "moved away", base = "main" })
  local away = B.cwd .. ".away"
  assert(os.rename(B.cwd, away))
  local outside = sdir .. "/outside"; assert(sys.mkdir_p(outside))
  assert(uv.fs_symlink(outside, B.cwd))
  local sb, bb = http("POST", "/threads/" .. B.id .. "/terminals", {})
  eq(sb, 403, "a worktree outside $BOGGART_HOME/worktrees is refused (" .. json.encode(bb) .. ")")
  assert(os.remove(B.cwd)); assert(os.rename(away, B.cwd))
  eq(#(select(2, http("GET", "/threads/" .. B.id)).thread.terminals), 0, "... and opened nothing")

  -- ---- #6230: archive closes the idle terminals, keeps a busy one ------------------
  local _, b2 = http("POST", "/threads/" .. A.id .. "/terminals", {})
  local t2 = b2.terminal
  -- the marker is not in the typed text, so its echo cannot pass for a shell that is past its startup files
  send(t2.id, "printf 'BU%s\\n' SY; sleep 60\n")
  ok(shows(t2.id, "BUSY"), "the second terminal runs a command")
  ok(drive(5000, function()
    local _, gg = http("GET", "/threads/" .. A.id .. "/terminals")
    for _, t in ipairs(gg.terminals or {}) do if t.id == t2.id then return t.busy == true end end
  end), "... and is listed busy")
  local sa, ba = http("PATCH", "/threads/" .. A.id, { archived = true })
  eq(sa, 200, "archive the thread")
  eq(ba.terminals_closed and ba.terminals_closed[1], t1.id, "... closes the idle terminal")
  eq(ba.terminals_kept and ba.terminals_kept[1], t2.id, "... and keeps the busy one")
  local _, st1 = http("GET", "/terminals/" .. t1.id)
  eq(st1.closed, true, "the idle terminal is closed")
  ok(drive(5000, function() return not uv.kill(t1.pid, 0) end), "... and its shell is gone")
  local _, st2 = http("GET", "/terminals/" .. t2.id)
  eq(st2.closed, false, "the busy terminal is still open")
  eq((http("POST", "/threads/" .. A.id .. "/terminals", {})), 409, "an archived thread gets no new terminal")
  local function ids_of(tid)
    local _, gg = http("GET", "/threads/" .. tid .. "/terminals")
    local out = {}
    for _, t in ipairs(type(gg) == "table" and gg.terminals or {}) do out[#out + 1] = t.id end
    return table.concat(out, " ")
  end
  eq(ids_of(A.id), t2.id, "the closed terminal is not listed, the busy one is")
  -- the command finishes: nothing happens to the thread, and it closes
  send(t2.id, "\3")
  ok(drive(30000, function() local _, x = http("GET", "/terminals/" .. t2.id); return x.closed == true end),
    "the kept terminal closes once its command ends")
  ok(drive(30000, function() return not uv.kill(t2.pid, 0) end), "... and its shell is gone")
  eq(ids_of(A.id), "", "... and the thread lists no terminal")

  -- a thread that ends another way (landed) closes its idle terminals
  local _, bl = http("POST", "/threads/" .. B.id .. "/terminals", {})
  local t4 = bl.terminal
  ok(drive(30000, function()
    local _, gg = http("GET", "/threads/" .. B.id .. "/terminals")
    return gg.terminals and gg.terminals[1] and gg.terminals[1].busy == false
  end), "a terminal on B is idle")
  local row = assert(ts.set(B.id, { state = "landed" }))
  bog.events.emit("thread:updated", { thread = T.public(row) })
  ok(drive(30000, function() local _, x = http("GET", "/terminals/" .. t4.id); return x.closed == true end),
    "a thread that ended by another path closes its idle terminals")
  assert(ts.set(B.id, { state = "idle" }))

  -- ---- stop closes every pty --------------------------------------------------------
  local _, b3 = http("POST", "/threads/" .. B.id .. "/terminals", {})
  local pid3 = b3.terminal and b3.terminal.pid
  ok(pid3 and uv.kill(pid3, 0), "a terminal on B is alive")
  control.stop(); control_up = false; uv.run("nowait")
  ok(drive(5000, function() return not uv.kill(pid3, 0) end), "serve stop closes the thread's terminal")
end, debug.traceback)
teardown()
F.finish(result_ok, result_err)
