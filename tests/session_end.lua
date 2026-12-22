-- tests/session_end.lua -- session-end finishers (lua/sessionend.lua, BBONE-193).
--
-- Work due when a conversation is over (an extension flushing pending graph
-- promotions, say) had nowhere to hang: nothing ran at session end. Checks:
--   * a registered finisher runs once per session; a second finish is a no-op
--   * a raising finisher is reported and does not stop the next one
--   * finishers may yield (do I/O) even when finish is called off any actor
--   * session:end is emitted after the finishers
--   * reopen (resume, unarchive) lets the session end again
--   * a serve thread archived/removed/landed ends its session, as an actor
--   * end to end: a -p run's session reaches an extension's finisher once,
--     with reason "headless" (needs BOGGART_TEST_BIN, python3, POSIX shell)
-- Run: BOGGART_TEST_BIN=$PWD/boggart boggart --eval tests/session_end.lua
local json = require("json")
local fails = 0
local function ck(ok, msg) if not ok then fails = fails + 1; io.write("  FAIL: ", msg, "\n") end end
local function eq(a, b, msg) ck(a == b, string.format("%s (got %s, want %s)", msg, tostring(a), tostring(b))) end

local se = require("sessionend")
local SCHED = bog.sched or require("sched")

-- ---- finish: once, isolation, yielding, event order ------------------------------
do
  local calls, order = {}, {}
  se.register("t_flush", function(id, reason)
    calls[#calls + 1] = tostring(id) .. ":" .. reason
    order[#order + 1] = "finisher"
    -- a finisher doing I/O yields to the scheduler; proc.sleep does exactly
    -- that, and falls back to blocking only when it cannot yield
    order[#order + 1] = coroutine.isyieldable() and "yieldable" or "not-yieldable"
    require("proc").sleep(0.005)
    return "flushed"
  end)
  se.register("t_boom", function() error("boom") end)
  local h = bog.events.on("session:end", function(_, d) order[#order + 1] = "event:" .. tostring(d.id) end)

  local r = se.finish(101, "headless")
  eq(#calls, 1, "the finisher ran")
  eq(calls[1], "101:headless", "it got the session id and the reason")
  eq(r and r.t_flush, "flushed", "its result is returned by name")
  ck(r and type(r.t_boom) == "table" and tostring(r.t_boom.error):find("boom", 1, true),
     "a raising finisher is reported, not propagated")
  eq(table.concat(order, ","), "finisher,yieldable,event:101",
     "a finisher can yield even off an actor, and session:end follows the finishers")

  local again, why = se.finish(101, "tui")
  eq(again, nil, "a second finish of the same session does nothing")
  eq(why, "already ended", "and says why")
  eq(#calls, 1, "the finisher still ran once")

  eq(select(2, se.finish(nil, "repl")), "no session", "a session with no row has nothing to end")

  se.reopen(101)
  se.finish(101, "repl")
  eq(#calls, 2, "a reopened session ends again")

  bog.events.off(h)
  se.unregister("t_boom")
  se.unregister("t_flush")
end

-- ---- serve threads: closing a thread ends its session ----------------------------
do
  local real_ts = package.loaded.threadstore
  package.loaded.threadstore = { get = function(tid)
    return ({ th_a = { id = "th_a", session_id = 201 }, th_b = { id = "th_b", session_id = 202 },
              th_c = { id = "th_c", session_id = 203 } })[tid]
  end }
  local got = {}
  se.register("t_thread", function(id, reason) got[#got + 1] = tostring(id) .. ":" .. reason end)
  se.install()
  se.install() -- idempotent: one subscription, not two

  bog.events.emit("thread:archived", { thread_id = "th_a" })
  bog.events.emit("thread:removed", { thread_id = "th_b" })
  bog.events.emit("thread:landed", { thread_id = "th_c" })
  bog.events.emit("thread:updated", { thread = { id = "th_a" } })
  eq(#got, 0, "finishers do not run inside the event handler")
  SCHED.run{ should_stop = function() return #got >= 3 end }
  table.sort(got)
  eq(table.concat(got, ","), "201:thread_archived,202:thread_removed,203:thread_landed",
     "archive, remove and land each end the thread's session once")

  bog.events.emit("thread:archived", { thread_id = "th_a" })
  SCHED.run{ should_stop = function() return true end }
  eq(#got, 3, "archiving an already ended session does nothing")

  bog.events.emit("thread:unarchived", { thread_id = "th_a" })
  bog.events.emit("thread:archived", { thread_id = "th_a" })
  SCHED.run{ should_stop = function() return #got >= 4 end }
  eq(got[4], "201:thread_archived", "an unarchived thread's session ends again on the next archive")

  se.unregister("t_thread")
  package.loaded.threadstore = real_ts
end

-- ---- end to end: a -p run calls an extension's finisher once ---------------------
local bin = os.getenv("BOGGART_TEST_BIN")
local posix = package.config:sub(1, 1) == "/"
local function has_python()
  local p = io.popen("command -v python3 2>/dev/null"); if not p then return false end
  local s = p:read("l"); p:close(); return s ~= nil and s ~= ""
end
if bin and bin ~= "" and posix and has_python() then
  local root = os.tmpname(); os.remove(root)
  local home = root .. "/home"
  sys.mkdir_p(home .. "/lua/ext"); sys.mkdir_p(root .. "/work")
  local marker = root .. "/ended.txt"
  local f = assert(io.open(home .. "/lua/ext/flushprobe.lua", "w"))
  f:write(string.format([[
return function(bog)
  require("sessionend").register("flushprobe", function(id, reason)
    local f = assert(io.open(%q, "a")); f:write(tostring(id), " ", reason, "\n"); f:close()
  end)
end
]], marker)); f:close()
  local sfile = root .. "/script.json"
  f = assert(io.open(sfile, "w")); f:write(json.encode({ { text = "done" } })); f:close()
  local cwd = io.popen("pwd"):read("l")
  local srv = io.popen(string.format("python3 %q %q 60 %q",
    cwd .. "/tests/fixtures/http/messages_server.py", root .. "/requests.jsonl", sfile), "r")
  local port = tonumber(srv:read("l"))
  ck(port ~= nil, "stand-in server started")
  local p = io.popen(string.format(
    "cd %q && env BOGGART_HOME=%q ANTHROPIC_API_KEY=test-key ANTHROPIC_BASE_URL=http://127.0.0.1:%d "
    .. "%q -p %q --model claude-test-local </dev/null 2>&1; echo \"EXIT=$?\"",
    root .. "/work", home, port or 0, bin, "say done"), "r")
  local out = p:read("a"); p:close()
  pcall(http.request, { url = "http://127.0.0.1:" .. tostring(port) .. "/quit", method = "GET", timeout = 5 })
  srv:close()
  eq(tonumber(out:match("EXIT=(%d+)%s*$")), 0, "the -p run exits 0 [" .. out:gsub("\n", " | "):sub(1, 300) .. "]")
  local m = io.open(marker, "r")
  local lines = {}
  if m then for l in m:lines() do lines[#lines + 1] = l end; m:close() end
  eq(#lines, 1, "the extension's finisher ran once")
  ck(lines[1] and lines[1]:match("^%d+ headless$"), "with the run's session id and reason headless: " .. tostring(lines[1]))
else
  io.write("  skip: end-to-end -p run (needs BOGGART_TEST_BIN, python3, a POSIX shell)\n")
end

if fails > 0 then
  io.write(string.format("session_end: %d failure(s)\n", fails))
  os.exit(1)
end
print("session_end: once per session, isolation, yielding, event, reopen, serve threads and -p run pass")
