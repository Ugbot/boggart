-- mcp_reconnect.lua -- an MCP server that goes away comes back, and a server
-- that changes its tool list is re-read (BPROJ-13). Drives tests/mock_mcp.py:
--
--   death      --die-after 1: the second call dies mid-flight and is reported
--              ("reconnecting"), not retried; the third reconnects and runs;
--              the tool list is the same names, no duplicates
--   found dead a connection already dead when a call starts reconnects and
--              the call goes through (nothing was sent, so nothing can repeat)
--   backoff    a reconnect that fails waits 1, then 5, then 30 s
--   changed    notifications/tools/list_changed registers "extra" and drops
--              "add" within one poll
--   http       a Streamable HTTP server restarted on the same port recovers
--   events     mcp:down / mcp:up / mcp:tools_changed reach a handler
--   size       a message over 16 MB is dropped with an error that says so
local json = require("json")
local proc = require("proc")

local passed, failed = 0, 0
local function ok(cond, name)
  if cond then passed = passed + 1 else failed = failed + 1; io.write("FAIL: ", name, "\n") end
end
local function eq(a, b, name)
  if a == b then passed = passed + 1
  else failed = failed + 1; io.write("FAIL: ", name, " (", tostring(a), " ~= ", tostring(b), ")\n") end
end

bog.userdir = os.tmpname() .. "_boggart_mcp_reconnect"
sys.mkdir_p(bog.userdir)
if bog.db then bog.db:close() end
bog.db = nil
bog.store.open()

local H = bog.mcphost
local seen = {}
local hnd = bog.events.on("mcp:*", function(name, data) seen[#seen + 1] = { name = name, data = data } end)
local function saw(name, server)
  for _, e in ipairs(seen) do
    if e.name == name and (not server or (e.data or {}).server == server) then return e end
  end
  return nil
end

local function registered(server)
  local n, prefix = 0, "mcp__" .. server .. "__"
  for k in pairs(bog.tools.registry) do if k:sub(1, #prefix) == prefix then n = n + 1 end end
  return n
end

local function run(name, args)
  local t = bog.tools.registry[name]
  if not t then return "(no tool " .. name .. ")" end
  return t.run(args or {})
end

-- ---- death mid-call, then a reconnect ----
do
  local names, err = H.add{ name = "d", command = "python3", args = { "tests/mock_mcp.py", "--die-after", "1" } }
  ok(names ~= nil, "die-after mock connects (" .. tostring(err) .. ")")
  eq(registered("d"), 2, "two tools registered")
  eq(run("mcp__d__echo", { text = "one" }), "echo: one", "first call answers")

  local second = run("mcp__d__echo", { text = "two" })
  ok(tostring(second):find("reconnecting", 1, true) ~= nil,
     "a call the server died during says reconnecting: " .. tostring(second))
  ok(tostring(second):find("^Tool error:") ~= nil, "and is a tool error")
  ok(H.conns.d == nil, "the dead connection is dropped")
  ok(H.down.d ~= nil, "the server is marked down")
  ok(saw("mcp:down", "d") ~= nil, "mcp:down fired")
  eq(registered("d"), 2, "its tools stay registered while it is down")
  local listed = false
  for _, r in ipairs(H.servers()) do
    if r.name == "d" then listed = (r.state == "reconnecting") end
  end
  ok(listed, "servers() shows it reconnecting")

  eq(run("mcp__d__echo", { text = "three" }), "echo: three", "the next call reconnects and answers")
  ok(H.conns.d ~= nil and H.down.d == nil, "connected again, no longer down")
  ok(saw("mcp:up", "d") ~= nil, "mcp:up fired")
  eq(registered("d"), 2, "no duplicate tools after the reconnect")
  eq(#H.tools.d, 2, "the server's tool list has the same two names")
end

-- ---- a connection found dead before the call goes out ----
do
  seen = {}
  H.conns.d:close()
  eq(run("mcp__d__add", { a = 2, b = 3 }), "5", "a call on a closed connection reconnects and runs")
  ok(saw("mcp:down", "d") and saw("mcp:up", "d"), "down, then up")
end

-- ---- backoff after a failed reconnect ----
do
  local clock = 1000
  local real_now = H.now
  H.now = function() return clock end
  local good = H.specs.d
  H.mark_down("d", "test")
  H.specs.d = { name = "d", command = "/nonexistent/mcp-server-for-test" }
  local r1 = run("mcp__d__echo", { text = "x" })
  ok(r1:find("could not connect", 1, true) ~= nil, "a failed reconnect is a tool error: " .. r1)
  eq(H.down.d.attempts, 1, "one attempt counted")
  eq(H.down.d.next_at, clock + 1, "the next waits 1 s")
  local r2 = run("mcp__d__echo", { text = "x" })
  ok(r2:find("next attempt in 1s", 1, true) ~= nil, "inside the backoff no attempt is made: " .. r2)
  eq(H.down.d.attempts, 1, "still one attempt")
  clock = clock + 1
  run("mcp__d__echo", { text = "x" })
  eq(H.down.d.next_at, clock + 5, "the second failure waits 5 s")
  clock = clock + 5
  run("mcp__d__echo", { text = "x" })
  eq(H.down.d.next_at, clock + 30, "the third waits 30 s")
  clock = clock + 30
  run("mcp__d__echo", { text = "x" })
  eq(H.down.d.next_at, clock + 30, "and 30 s stays the ceiling")
  clock = clock + 30
  H.specs.d = good
  eq(run("mcp__d__echo", { text = "back" }), "echo: back", "once the server can start again, it does")
  ok(H.down.d == nil, "and the backoff is cleared")
  H.now = real_now
  H.drop("d")
end

-- ---- tools/list_changed ----
do
  seen = {}
  local names, err = H.add{ name = "lc", command = "python3",
    args = { "tests/mock_mcp.py", "--list-changed-after", "1" } }
  ok(names ~= nil, "list-changed mock connects (" .. tostring(err) .. ")")
  ok(bog.tools.registry["mcp__lc__add"] ~= nil and bog.tools.registry["mcp__lc__extra"] == nil,
     "before: add, no extra")
  eq(run("mcp__lc__echo", { text = "hi" }), "echo: hi", "the call that triggers the change answers")
  -- the notification follows the response down the pipe; give the loop a
  -- moment to read it, then one poll must be enough
  for _ = 1, 5 do mcp.pump(20) end
  H.poll()
  ok(bog.tools.registry["mcp__lc__extra"] ~= nil, "list_changed registers the new tool within one poll")
  ok(bog.tools.registry["mcp__lc__add"] == nil, "and unregisters the one the server dropped")
  eq(run("mcp__lc__extra"), "extra ran", "the new tool is callable")
  local ev = saw("mcp:tools_changed", "lc")
  ok(ev ~= nil, "mcp:tools_changed fired")
  if ev then
    eq((ev.data.added or {})[1], "mcp__lc__extra", "it names the added tool")
    eq((ev.data.removed or {})[1], "mcp__lc__add", "and the removed one")
  end
  -- a quiet poll changes nothing and fires nothing
  seen = {}
  H.poll()
  ok(saw("mcp:tools_changed") == nil, "a poll with no notification re-lists nothing")
  H.drop("lc")
end

-- ---- a server that dies on its very first call ----
do
  seen = {}
  local names = H.add{ name = "px", command = "python3", args = { "tests/mock_mcp.py", "--die-after", "0" } }
  ok(names ~= nil, "die-after 0 mock connects")
  -- the first call kills it
  local r = run("mcp__px__echo", { text = "x" })
  ok(r:find("reconnecting", 1, true) ~= nil, "a server dying on its first call says reconnecting")
  H.drop("px")
end

-- ---- a message with no end in sight ----
-- echo sends the text back, so the answer is over the limit; what is kept of
-- it is not. (tests/mcp_sse.lua has the third transport.)
local HUGE = ("x"):rep(17 << 20)
do
  local names = H.add{ name = "big", command = "python3", args = { "tests/mock_mcp.py" } }
  ok(names ~= nil, "a server for the size limit connects")
  local r = tostring(run("mcp__big__echo", { text = HUGE }))
  ok(#r < 1000 and r:find("over 16 MB", 1, true) ~= nil, "a 17 MB line is refused, by its size: " .. r:sub(1, 300))
  eq(run("mcp__big__echo", { text = "small" }), "echo: small", "the next call reconnects")
  H.drop("big")
end

-- ---- an HTTP server restarted on the same port ----
local procs = {}
do
  local n = 0
  local function serve(port)
    n = n + 1
    local pf = bog.userdir .. "/port" .. n .. ".txt"
    local argv = { "python3", "tests/mock_mcp.py", "--era", "v1", "--http", "--portfile", pf }
    if port then argv[#argv + 1] = "--port"; argv[#argv + 1] = tostring(port) end
    local h = proc.start{ argv = argv, timeout_s = 120 }
    procs[#procs + 1] = h
    local deadline = os.time() + 20
    while os.time() < deadline do
      local fh = io.open(pf, "r")
      if fh then
        local body = fh:read("a") or ""
        fh:close()
        local p = body:match("^(%d+)\n")
        if p then return tonumber(p), h end
      end
      mcp.pump(50)
    end
    return nil, h
  end

  local port, h1 = serve(nil)
  ok(port ~= nil, "http mock bound a port")
  if port then
    local names, err = H.add{ name = "hr", transport = "http", url = "http://127.0.0.1:" .. port .. "/mcp" }
    ok(names ~= nil, "http server connects (" .. tostring(err) .. ")")
    eq(run("mcp__hr__echo", { text = "a" }), "echo: a", "http call answers")
    local r = tostring(run("mcp__hr__echo", { text = HUGE }))
    ok(#r < 1000 and r:find("over 16 MB", 1, true) ~= nil, "a 17 MB body is refused, by its size: " .. r:sub(1, 300))
    eq(run("mcp__hr__echo", { text = "a" }), "echo: a", "and the connection goes on")
    h1:kill("sigkill")
    local deadline = os.time() + 10
    while h1:poll() ~= "done" and os.time() < deadline do mcp.pump(50) end
    local down = run("mcp__hr__echo", { text = "b" })
    ok(down:find("reconnecting", 1, true) ~= nil, "a call to the stopped server says reconnecting: " .. down)
    local port2 = serve(port)
    eq(port2, port, "the server restarts on the same port")
    eq(run("mcp__hr__echo", { text = "c" }), "echo: c", "the restarted server recovers on the next call")
    eq(registered("hr"), 2, "no duplicate tools after the http reconnect")
    H.drop("hr")
  end
end

bog.events.off(hnd)
for name in pairs(H.conns) do H.drop(name) end
for _, h in ipairs(procs) do pcall(function() h:kill("sigkill") end) end
if bog.db then bog.db:close() end
sys.rmtree(bog.userdir)

io.write(string.format("\n%d passed, %d failed\n", passed, failed))
return failed == 0 and 0 or 1
