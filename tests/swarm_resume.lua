-- tests/swarm_resume.lua -- `boggart swarm --resume` after a real kill.
--
-- Runs the real binary against the stand-in Messages API
-- (tests/fixtures/http/messages_server.py), kills it with SIGKILL while a
-- worker's command is running, starts it again with --resume and reads the
-- requests that arrive after the restart:
--
--   * the same coordinator goes on with its transcript, and the text given
--     with -p is a new message to it, not a task for a new coordinator
--   * the unfinished worker goes on with its own transcript; the call that was
--     cut off is reported as outcome unknown and is not run a second time
--   * a worker that had finished is not run again, and its result, which the
--     cut-off await had already taken off the bus, still reaches the coordinator
--   * a worker keeps the limits it was started with
--   * with nothing to resume it says so, exits 2 and starts no run
--   * a coordinator that fails makes the run exit non-zero, as text and as JSON
--
-- Needs BOGGART_TEST_BIN (set by CMake), python3 and a POSIX shell, and says
-- so when it skips.
local json = require("json")
local uv = require("uv")

local fails, passes = 0, 0
local function ck(ok, msg)
  if ok then passes = passes + 1 else fails = fails + 1; io.write("  FAIL: ", msg, "\n") end
  return ok
end
local function eq(a, b, msg) return ck(a == b, string.format("%s (got %s, want %s)", msg, tostring(a), tostring(b))) end
local function oneline(s) return (tostring(s or ""):gsub("\n", " | "):sub(1, 600)) end

local bin = os.getenv("BOGGART_TEST_BIN")
local posix = package.config:sub(1, 1) == "/"
local function has_python()
  local p = io.popen("command -v python3 2>/dev/null"); if not p then return false end
  local s = p:read("l"); p:close(); return s ~= nil and s ~= ""
end
if not (bin and bin ~= "" and posix and has_python()) then
  io.write("swarm_resume: skipped (needs BOGGART_TEST_BIN, python3, a POSIX shell)\n")
  return 0
end

local root = os.tmpname()
os.remove(root)
sys.mkdir_p(root)
local cwd = io.popen("pwd"):read("l")
local counter = 0
-- not in the catalog: a catalogued model carries its provider's real endpoint
local MODEL = "claude-test-local"

local function write_file(path, s) local f = assert(io.open(path, "w")); f:write(s); f:close() end
local function read_file(path)
  local f = io.open(path, "r"); if not f then return nil end
  local s = f:read("a"); f:close(); return s
end

-- Wait for a condition, with a deadline far beyond what it needs.
local function wait_for(what, fn, s)
  local t0 = os.time()
  while os.time() - t0 < (s or 60) do
    local v = fn()
    if v then return v end
    uv.sleep(20)
  end
  ck(false, "timed out waiting for " .. what)
  return nil
end

local function scenario(script)
  counter = counter + 1
  local dir = root .. "/s" .. counter
  sys.mkdir_p(dir .. "/work")
  local log, sfile = dir .. "/requests.jsonl", dir .. "/script.json"
  local sc = { dir = dir, work = dir .. "/work", home = dir .. "/home", log = log }
  write_file(sfile, json.encode(type(script) == "function" and script(sc) or script))
  local srv = io.popen(string.format("python3 %q %q 200 %q",
    cwd .. "/tests/fixtures/http/messages_server.py", log, sfile), "r")
  sc.port = tonumber(srv:read("l")) or 0
  ck(sc.port ~= 0, "stand-in server started")
  -- the command line of one run
  function sc.cmd(args, env)
    return string.format("env BOGGART_HOME=%q HOME=%q ANTHROPIC_API_KEY=test-key NO_COLOR=1 "
      .. "BOGGART_HEADLESS_POLICY=allow ANTHROPIC_BASE_URL=http://127.0.0.1:%d %s %q swarm --model %s %s",
      sc.home, sc.dir, sc.port, env or "", bin, MODEL, args)
  end
  function sc.run(args, env)
    local p = io.popen(string.format("cd %q && %s </dev/null 2>%q; echo \"EXIT=$?\"",
      sc.work, sc.cmd(args, env), sc.dir .. "/stderr"), "r")
    local out = p:read("a"); p:close()
    return out, tonumber(out:match("EXIT=(%d+)%s*$")), read_file(sc.dir .. "/stderr") or ""
  end
  -- start a run and return its pid
  function sc.start(args, env)
    local pf = sc.dir .. "/pid"
    os.execute(string.format("cd %q && { sh -c 'echo $$ > %s; exec %s' >%q 2>&1 </dev/null & }",
      sc.work, pf, sc.cmd(args, env):gsub("'", "'\\''"), sc.dir .. "/first.out"))
    return wait_for("the run's pid", function() return tonumber(read_file(pf) or "") end)
  end
  function sc.kill(pid)
    uv.kill(pid, sys.caps().SIGKILL)
    wait_for("the killed run to go", function() return not pcall(function() assert(uv.kill(pid, 0) == 0) end) end)
  end
  function sc.requests()
    local f = io.open(log, "r"); if not f then return {} end
    local out = {}
    for line in f:lines() do
      local ok, t = pcall(json.decode, line)
      if ok and type(t) == "table" and t.messages then t.raw = line; out[#out + 1] = t end
    end
    f:close()
    return out
  end
  function sc.query(sql, args)
    local c = assert(db.open(sc.home .. "/boggart.db"))
    c:exec("PRAGMA busy_timeout=5000")
    local rows = c:query(sql, args)
    c:close()
    return rows or {}
  end
  function sc.stop()
    pcall(http.request, { url = "http://127.0.0.1:" .. tostring(sc.port) .. "/quit", method = "GET", timeout = 5 })
    srv:close()
  end
  return sc
end

-- The text of a request's messages, flattened.
local function flat(req)
  local out = {}
  local function add(c)
    if type(c) == "string" then out[#out + 1] = c
    elseif type(c) == "table" then
      for _, b in ipairs(c) do
        if type(b) == "table" then
          if b.text then out[#out + 1] = b.text end
          if b.type == "tool_use" then out[#out + 1] = "<" .. tostring(b.name) .. ">" .. json.encode(b.input) end
          if b.content then add(b.content) end
        end
      end
    end
  end
  for _, m in ipairs(req.messages) do add(m.content) end
  return table.concat(out, "\n")
end
local function first_text(req)
  return flat({ messages = { req.messages[1] or {} } })
end
local function tool_result(req, id)
  for _, m in ipairs(req.messages) do
    if type(m.content) == "table" then
      for _, b in ipairs(m.content) do
        if b.type == "tool_result" and b.tool_use_id == id then return flat({ messages = { { content = { b } } } }) end
      end
    end
  end
end
local function use(id, name, input) return { tool_use = { id = id, name = name, input = input } } end
local function pick(reqs, from, marker)
  local out = {}
  for i = from, #reqs do if first_text(reqs[i]):find(marker, 1, true) then out[#out + 1] = reqs[i] end end
  return out
end

-- ---- killed in the middle of a worker's command -----------------------------
do
  local sc = scenario(function(sc)
    return { routes = {
      -- the workers first: a match is looked for in the first user message
      { match = "WORKER-ONE", replies = { { text = "one finished" } } },
      { match = "WORKER-TWO", replies = {
        use("toolu_r", "read", { path = "facts.txt" }),
        -- an effect, and then a wait the kill lands in
        use("toolu_b", "bash", { command = "echo ran >> marker; while [ ! -e release ]; do sleep 0.1; done" }),
        -- after the restart: a command its own limits refuse
        use("toolu_d", "bash", { command = "echo forbidden >> forbidden" }),
        { text = "two finished" } } },
      { match = "COORD-TASK", replies = {
        use("toolu_s1", "spawn", { task = "WORKER-ONE: say so" }),
        use("toolu_s2", "spawn", { task = "WORKER-TWO: read the facts", name = "two",
          perms = { bash = { ["*"] = "allow", ["echo forbidden*"] = "deny" } } }),
        { await_spawned = { id = "toolu_a1" } },
        { await_spawned = { id = "toolu_a2" } },
        { text = "the swarm is done" } } },
    } }
  end)
  write_file(sc.work .. "/facts.txt", "the facts are here\n")
  local pid = sc.start("-p 'COORD-TASK: two workers'")
  wait_for("the second worker's command to start", function() return read_file(sc.work .. "/marker") end)
  -- the coordinator's await has taken the first worker's result off the bus
  wait_for("the first result to be taken", function()
    return #sc.query("SELECT id FROM journal WHERE payload LIKE '%one finished%' AND processed_at IS NOT NULL") == 1
  end)
  -- while it runs it is nobody else's to resume
  local live = math.tointeger(sc.query("SELECT MIN(id) AS id FROM sessions WHERE status IS NOT NULL")[1].id)
  local out, code, err = sc.run("--resume " .. live .. " -p x")
  eq(code, 2, "a swarm that is running elsewhere is not taken over")
  ck(err:find("is running in pid " .. pid, 1, true), "and it says where it runs: " .. oneline(err))
  sc.kill(pid)
  local before = #sc.requests()

  out, code, err = sc.run("--resume -p 'carry on please'")
  write_file(sc.work .. "/release", "")
  local said = oneline(out) .. " // " .. oneline(err)
  eq(code, 0, "the resumed swarm finishes [" .. said .. "]")
  ck(out:find("the swarm is done", 1, true), "and gives its answer")
  local reqs = sc.requests()

  for i = before + 1, #reqs do
    ck(first_text(reqs[i]):find("COORD-TASK", 1, true) or first_text(reqs[i]):find("WORKER-TWO", 1, true),
      "every request after the restart goes on with a saved conversation: " .. oneline(first_text(reqs[i])))
  end

  local c = pick(reqs, before + 1, "COORD-TASK")
  if ck(#c >= 1, "the coordinator is asked again, with its task") then
    local t = flat(c[1])
    ck(t:find("<spawn>", 1, true) and t:find("WORKER-TWO", 1, true), "its transcript has the workers it spawned")
    ck((tool_result(c[1], "toolu_a1") or ""):find("[interrupted] not executed", 1, true),
      "the cut-off await is reported as not run: " .. oneline(tool_result(c[1], "toolu_a1")))
    ck(t:find("carry on please", 1, true), "the text is a new message to it")
    ck(t:find("carry on please", 1, true) and not t:find("COORD%-TASK.*COORD%-TASK"), "and its task is not said twice")
    ck(t:find("cut off and has been started again", 1, true), "it is told the run was cut off")
    local last = c[#c]
    local got = tool_result(last, "toolu_a2") or ""
    ck(got:find("one finished", 1, true), "the first worker's result is not lost: " .. oneline(got))
    ck(got:find("two finished", 1, true), "the resumed worker reports to it")
  end

  local w = pick(reqs, before + 1, "WORKER-TWO")
  if ck(#w >= 1, "the unfinished worker is asked again") then
    ck((tool_result(w[1], "toolu_r") or ""):find("the facts are here", 1, true), "with what it had already read")
    ck((tool_result(w[1], "toolu_b") or ""):find("outcome unknown", 1, true),
      "its cut-off command is reported as unknown: " .. oneline(tool_result(w[1], "toolu_b")))
    ck((tool_result(w[2] or w[1], "toolu_d") or ""):find("permission_error", 1, true),
      "and it keeps the limits it was started with: " .. oneline(tool_result(w[2] or w[1], "toolu_d")))
  end
  eq(read_file(sc.work .. "/marker"), "ran\n", "the cut-off command is not run a second time")
  eq(read_file(sc.work .. "/forbidden"), nil, "a refused command did not run")
  eq(#pick(reqs, 1, "WORKER-ONE"), 1, "a worker that had finished is not run again")
  local rows = sc.query("SELECT id, parent_id, status FROM sessions WHERE status IS NOT NULL ORDER BY id")
  eq(#rows, 3, "no new coordinator or worker was made")
  eq(rows[3] and rows[3].status, "done", "the worker's row says done")

  -- it finished, so there is nothing left to go on with
  local n = #reqs
  out, code, err = sc.run("--resume -p 'and again'")
  eq(code, 2, "with nothing to resume it exits 2 [" .. oneline(out) .. " // " .. oneline(err) .. "]")
  ck(err:find("nothing to resume", 1, true), "and says so: " .. oneline(err))
  eq(#sc.requests(), n, "and asks the model nothing")
  eq(#sc.query("SELECT id FROM sessions WHERE status IS NOT NULL"), 3, "and starts no run")

  -- an id is one conversation: a worker's and an unknown one are refused
  out, code, err = sc.run("--resume " .. math.tointeger(rows[3].id) .. " -p x")
  eq(code, 2, "a worker's id is refused")
  ck(err:find("worker of swarm " .. math.tointeger(rows[1].id), 1, true), "naming its swarm: " .. oneline(err))
  out, code, err = sc.run("--resume 9999 -p x")
  eq(code, 2, "an unknown id is refused")
  ck(err:find("no such session", 1, true), "and named: " .. oneline(err))
  eq(#sc.requests(), n, "neither asks the model")

  out, code, err = sc.run("--resume " .. math.tointeger(rows[1].id))
  eq(code, 2, "a finished swarm with no new message has nothing to go on with")
  ck(err:find("has finished", 1, true), "and it says so: " .. oneline(err))
  eq(#sc.requests(), n, "asking the model nothing")

  -- it can still be given a new message, by its id
  out, code = sc.run("--resume " .. math.tointeger(rows[1].id) .. " -p 'one more thing'")
  eq(code, 0, "a finished swarm named by its id takes a new message")
  local last = sc.requests()
  last = last[#last]
  ck(first_text(last):find("COORD-TASK", 1, true) and flat(last):find("one more thing", 1, true),
    "in the same conversation")
  sc.stop()
end

-- ---- killed before the first reply: the task itself was not lost ------------
do
  local sc = scenario{ routes = { { match = "COORD-EARLY", replies = {
    { hang = true }, { text = "early answer" } } } } }
  local pid = sc.start("-p 'COORD-EARLY: go'")
  wait_for("the first request", function() return #sc.requests() >= 1 end)
  sc.kill(pid)
  local n = #sc.requests()
  local out, code, err = sc.run("--resume")
  eq(code, 0, "a swarm killed before its first reply resumes with no new text [" .. oneline(out) .. " // " .. oneline(err) .. "]")
  ck(out:find("early answer", 1, true), "and answers")
  local reqs = sc.requests()
  ck(#reqs == n + 1 and first_text(reqs[#reqs]):find("COORD-EARLY", 1, true), "with the task it was given")
  sc.stop()
end

-- ---- a worker killed before its first reply ---------------------------------
do
  local sc = scenario{ routes = {
    { match = "WORKER-SLOW", replies = { { hang = true }, { text = "slow finished" } } },
    { match = "COORD-SLOW", replies = {
      use("toolu_s1", "spawn", { task = "WORKER-SLOW: say so" }),
      { await_spawned = { id = "toolu_a1" } }, { await_spawned = { id = "toolu_a2" } },
      { text = "slow swarm done" } } } } }
  local pid = sc.start("-p 'COORD-SLOW: go'")
  wait_for("the worker's request", function() return #pick(sc.requests(), 1, "WORKER-SLOW") >= 1 end)
  wait_for("the coordinator's await", function()
    return #sc.query("SELECT id FROM sessions WHERE messages LIKE '%toolu_a1%' AND messages LIKE '%\"pending\":true%'") == 1
  end)
  sc.kill(pid)
  local out, code, err = sc.run("--resume")
  eq(code, 0, "it resumes [" .. oneline(out) .. " // " .. oneline(err) .. "]")
  local reqs = sc.requests()
  local last = pick(reqs, 1, "COORD-SLOW")
  ck((tool_result(last[#last], "toolu_a2") or ""):find("slow finished", 1, true), "and the worker does its task")
  sc.stop()
end

-- ---- a worker's own worker, and one whose limits are not known --------------
do
  local sc = scenario{ routes = {
    { match = "WORKER-LEAF", replies = { use("toolu_r", "read", { path = "facts.txt" }), { hang = true },
      { text = "leaf finished" } } },
    { match = "WORKER-MID", replies = {
      use("toolu_l", "spawn", { task = "WORKER-LEAF: read the facts" }),
      { await_spawned = { id = "toolu_m1" } }, { await_spawned = { id = "toolu_m2" } },
      { text = "mid finished" } } },
    { match = "WORKER-OLD", replies = { { hang = true }, { text = "old finished" } } },
    { match = "COORD-DEEP", replies = {
      use("toolu_s1", "spawn", { task = "WORKER-OLD: say so" }),
      use("toolu_s2", "spawn", { task = "WORKER-MID: ask a worker" }),
      { await_spawned = { id = "toolu_a1" } }, { await_spawned = { id = "toolu_a2" } },
      { text = "deep swarm done" } } } } }
  write_file(sc.work .. "/facts.txt", "the facts are here\n")
  local pid = sc.start("-p 'COORD-DEEP: go'")
  wait_for("the workers' requests", function()
    return #pick(sc.requests(), 1, "WORKER-LEAF") >= 2 and #pick(sc.requests(), 1, "WORKER-OLD") >= 1
  end)
  wait_for("both awaits", function()
    return #sc.query("SELECT id FROM sessions WHERE messages LIKE '%\"pending\":true%'") == 2
  end)
  sc.kill(pid)
  local before = #sc.requests()
  -- as a version before this one left it: no record of the spawn call
  do
    local c = assert(db.open(sc.home .. "/boggart.db"))
    c:run("UPDATE sessions SET spec='{\"skills\":[\"comms\"]}' WHERE spec LIKE '%WORKER-OLD%'")
    c:close()
  end
  local out, code, err = sc.run("--resume")
  eq(code, 1, "a worker that could not go on fails the run [" .. oneline(out) .. " // " .. oneline(err) .. "]")
  local reqs = sc.requests()
  local leaf = pick(reqs, before + 1, "WORKER-LEAF")
  if ck(#leaf == 1, "a worker's own worker goes on (" .. #leaf .. " requests)") then
    ck((tool_result(leaf[1], "toolu_r") or ""):find("the facts are here", 1, true), "with its transcript")
  end
  local mid = pick(reqs, before + 1, "WORKER-MID")
  ck(#mid >= 1 and (tool_result(mid[#mid], "toolu_m2") or ""):find("leaf finished", 1, true),
    "and answers the worker that spawned it")
  eq(#pick(reqs, before + 1, "WORKER-OLD"), 0, "a worker whose limits are not known is not run")
  local c = pick(reqs, before + 1, "COORD-DEEP")
  local got = #c > 0 and tool_result(c[#c], "toolu_a2") or ""
  ck(got:find("could not go on", 1, true) and got:find("mid finished", 1, true),
    "the coordinator is told it failed, and has the other's answer: " .. oneline(got))
  sc.stop()
end

-- ---- a coordinator that fails is a failed run -------------------------------
do
  local sc = scenario{ default = {}, routes = { { match = "COORD-FAIL", ["repeat"] = true, replies = {
    { status = 400, message = "scripted refusal" } } } } }
  local out, code, err = sc.run("-p 'COORD-FAIL: go'")
  eq(code, 1, "a coordinator that fails exits 1 [" .. oneline(out) .. " // " .. oneline(err) .. "]")
  out, code, err = sc.run("--output-format json -p 'COORD-FAIL: go'")
  eq(code, 1, "and with JSON output")
  local okj, res = pcall(json.decode, (out:gsub("EXIT=%d+%s*$", "")))
  if ck(okj and type(res) == "table", "stdout is one JSON object: " .. oneline(out)) then
    eq(res.ok, false, "which says it failed")
    eq(res.exit_code, 1, "with the exit code")
    ck(tostring(res.error):find("scripted refusal", 1, true), "and why: " .. tostring(res.error))
  end
  sc.stop()

  -- an endpoint nobody answers on
  sc.port = 9
  out, code = sc.run("-p 'COORD-FAIL: go'", "BOGGART_CONNECT_TIMEOUT=2")
  eq(code, 1, "an endpoint that cannot be reached exits 1 [" .. oneline(out) .. "]")
end

do
  local sc = scenario{ routes = {
    { match = "WORKER-J", replies = { { text = "j finished" } } },
    { match = "COORD-JSON", replies = { use("toolu_s1", "spawn", { task = "WORKER-J: go" }),
      { await_spawned = { id = "toolu_a1" } }, { text = "json answer" } } } } }
  local out, code, err = sc.run("--output-format json -p 'COORD-JSON: go'")
  eq(code, 0, "a swarm that works exits 0 with JSON output [" .. oneline(err) .. "]")
  local okj, res = pcall(json.decode, (out:gsub("EXIT=%d+%s*$", "")))
  if ck(okj and type(res) == "table", "stdout is one JSON object: " .. oneline(out)) then
    eq(res.ok, true, "ok")
    ck(tostring(res.answer):find("json answer", 1, true), "with the answer")
    eq(res.fleet and res.fleet.total, 1, "and the count of agents")
    ck(type(res.usage) == "table" and res.usage.output > 0, "and the tokens it used")
  end
  sc.stop()
end

-- a caller waiting on the result is not left waiting for a model that hangs
do
  local sc = scenario{ routes = { { match = "COORD-HANG", replies = { { hang = true } } } } }
  local out, code, err = sc.run("--output-format json --deadline 2 -p 'COORD-HANG: go'")
  eq(code, 1, "a structured run stops at its deadline [" .. oneline(err) .. "]")
  local okj, res = pcall(json.decode, (out:gsub("EXIT=%d+%s*$", "")))
  ck(okj and type(res) == "table" and (tostring(res.error):find("timed out", 1, true) or res.stop == "deadline"),
    "and says so: " .. oneline(out))
  out, code, err = sc.run("--output-format yaml -p x")
  eq(code, 2, "a format nobody knows is refused")
  sc.stop()
end

sys.rmtree(root)
io.write(string.format("swarm_resume: %d passed, %d failed\n", passes, fails))
return fails == 0 and 0 or 1
