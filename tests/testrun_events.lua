-- tests/testrun_events.lua -- following a test run (docs/testrun.md, "Following a run").
--
--   * a bus subscriber gets a run of three suites in order: plan, each suite's
--     start, its tests and its end, done; one span:testrun record has the
--     verdict's counts, under the agent it ran for;
--   * a handler that changes what it is given changes no verdict;
--   * a suite that prints for twenty simulated minutes is no stalled wait for
--     the watchdog; one silent for as long is;
--   * /test shows a line a suite with its badges, in the real terminal interface too;
--   * an agent whose turn runs on a worker can call test_run.
-- Run: boggart --eval tests/testrun_events.lua (from the source root)
if sys.caps().shell_kind == "cmd" then
  io.write("testrun_events: skipped (POSIX-only cases)\n")
  os.exit(77)
end

local uv, json, util, testrun = require("uv"), require("json"), require("util"), require("testrun")
local events, live = require("events"), require("testrun.live")
bog.store.open()
swarm.attach(bog.db)
bog.sched, bog.thread = require("sched"), require("thread")
uv.os_unsetenv("BOGGART_RUN_MARKER")
live.start()

local passed, failed = 0, 0
local function ok(c, n) if c then passed = passed + 1 else failed = failed + 1; io.write("FAIL: ", n, "\n") end end

local base = uv.fs_realpath(sys.tmpdir()) .. "/bog_trev_" .. tostring(uv.hrtime())
local dir = base .. "/project"
assert(sys.mkdir_p(dir))
local function write(name, s) assert(util.write_file(dir .. "/" .. name, s)) end
local OPTS = { base = base .. "/runs", disk_floor = 0, history = false, evidence = false }
local function run(src, opts)
  local m = assert(testrun.load_source(src, { root = dir }))
  local o = {}
  for k, v in pairs(OPTS) do o[k] = v end
  for k, v in pairs(opts or {}) do o[k] = v end
  return testrun.test(assert(testrun.plan(m)), o)
end

-- "twice" fails its first run
write("twice.sh", 'if [ -f "$1/ran" ]; then echo "ok 1 - t"; else : > "$1/ran"; echo "not ok 1 - t"; echo "1..1"; exit 1; fi; echo "1..1"\n')
local THREE = [[
project "p" {}
suite "alpha" { adapter = "tap", cmd = "echo 1..2; echo ok 1 - a; echo 'ok 2 - b # SKIP'" }
suite "beta"  { adapter = "tap", cmd = "echo 1..2; echo ok 1 - a; echo not ok 2 - b; exit 1" }
suite "gamma" { adapter = "exit", cmd = { "true" } }
]]

-- ---- 1. the order, and the record ------------------------------------------------------
do
  local seen = {}
  local sub = bus.subscribe("testrun:*", function(topic, payload) seen[#seen + 1] = { topic:sub(9), json.decode(payload) } end)
  local v = run(THREE, { agent = { run_id = 77001, agent_id = 77002, parent_id = 77001 } })
  bus.unsubscribe(sub)
  local order = {}
  for i, e in ipairs(seen) do
    order[i] = e[1] .. (e[2].suite and ":" .. e[2].suite or "") .. (e[2].test and "/" .. e[2].test:sub(1, 1) or "")
    if e[2].run_id ~= v.run_id then ok(false, "event " .. i .. " names another run") end
  end
  local want = "plan suite_start:alpha test_end:alpha/a test_end:alpha/b suite_end:alpha "
    .. "suite_start:beta test_end:beta/a test_end:beta/b suite_end:beta suite_start:gamma test_end:gamma/g suite_end:gamma done"
  ok(table.concat(order, " ") == want, "the events, in order: " .. table.concat(order, " "))
  local last = seen[#seen][2]
  ok(last.status == "fail" and json.encode(last.counts) == json.encode(v.counts), "done has the verdict's status and counts")
  ok(last.sandbox == v.sandbox and last.trust == "shell", "its sandbox and the weakest trust: " .. tostring(last.trust))

  local rec
  for _, r in ipairs(bog.store.records_recent(50)) do
    if r.kind == "span:testrun" and json.decode(r.payload).run_id == v.run_id then ok(rec == nil, "one record a run"); rec = r end
  end
  ok(rec and rec.run_id == 77001 and rec.agent_id == 77002, "span:testrun is under the agent it ran for")
  local p = rec and json.decode(rec.payload) or {}
  ok(p.status == "fail" and json.encode(p.counts) == json.encode(v.counts) and p.sandbox == v.sandbox and math.type(p.ms) == "integer",
    "with the verdict's status, counts, time and sandbox: " .. tostring(rec and rec.payload))
end

-- ---- 2. handlers only watch --------------------------------------------------------------
do
  local h = events.on("testrun:*", function(_, d)
    d.status = "pass"
    if d.counts then d.counts.fail, d.counts.pass = 0, 99 end
  end)
  local v = run(THREE)
  events.off(h)
  ok(v.status == "fail" and v.counts.tests.fail == 1, "a handler that edits its events changes no verdict: " .. v.status)
end

-- ---- 3. the watchdog, by a clock that jumps -------------------------------------------------
do
  local wd, sched = require("watchdog"), bog.sched
  local real, ahead = uv.hrtime, 0
  uv.hrtime = function() return real() + ahead end
  local stalled = {}
  local h = events.on("agent:stalled", function(_, d) stalled[tostring(d.id)] = d.wait end)
  local function until_(pred)
    local t0 = real()
    sched.run{ should_stop = function() return pred() or real() - t0 > 60e9 end }
    return pred()
  end
  -- prints one test each time the next "go" file is there
  write("slow.sh", 'i=1; echo 1..20; while [ $i -le 20 ]; do while [ ! -f "$1/go$i" ]; do sleep 0.02; done; echo "ok $i"; i=$((i+1)); done\n')
  local v
  local function start(id)
    v = nil
    sched.add(id, coroutine.create(function()
      v = run('suite "slow" { adapter = "tap", cmd = { "sh", "${root}/slow.sh", "${root}" }, size = "enormous" }')
    end))
    return sched.by_id[id]
  end
  local function quiet(a) return select(2, sched.wait_of(a)) or 0 end

  local a = start("printing")
  ok(until_(function() return a.progress_at ~= nil end), "the suite's first line is progress")
  for i = 1, 20 do
    ahead = ahead + 60e9
    write("go" .. i, "")
    if not until_(function() return v ~= nil or quiet(a) < 30000 end) then ok(false, "line " .. i .. " is progress"); break end
    wd.check_waits()
  end
  ok(until_(function() return v ~= nil end) and v.status == "pass" and v.counts.tests.pass == 20, "the suite ends and passes")
  ok(stalled.printing == nil, "twenty minutes of output are no stall: " .. tostring(stalled.printing))

  for i = 1, 20 do os.remove(dir .. "/go" .. i) end
  a = start("silent")
  until_(function() return a.progress_at ~= nil end)
  ahead = ahead + 20 * 60e9
  wd.check_waits()
  ok(stalled.silent == "proc", "twenty minutes of silence are one: " .. tostring(stalled.silent))
  for i = 1, 20 do write("go" .. i, "") end
  until_(function() return v ~= nil end)
  events.off(h)
  uv.hrtime = real
end

-- ---- 4. /test ---------------------------------------------------------------------------------
local function command(line)
  local out, write_ = {}, io.write
  io.write = function(...) for _, s in ipairs({ ... }) do out[#out + 1] = tostring(s) end return io.stdout end
  local okc, err = pcall(bog.handle_command, line)
  io.write = write_
  assert(okc, err)
  return table.concat(out)
end
do
  -- while it goes on: seen from the end of the first suite
  local during
  local h = events.on("testrun:suite_start", function(_, d) if d.suite == "beta" and not during then during = live.text() end end)
  local src = THREE:gsub('"beta"  { adapter = "tap", cmd = ".-" }', '"beta" { adapter = "tap", retries = 1, cmd = { "sh", "${root}/twice.sh", "${root}" } }')
  local v = run(src)
  events.off(h)
  ok(v.status == "pass", "the run passes, with a flake: " .. v.status)
  local text = command("/test")
  local shown = text:gsub("%d+%.%d s", "N s"):gsub("verdict: %S+", "verdict: PATH")
  local want = [[
tests p  profile -  mode loop  PASS in N s  [sandbox none]
  alpha                    pass      1 pass  1 skip  N s
  beta                     pass      1 flaky  N s  attempt 2  [flaky]
  gamma                    pass      1 pass  N s
  verdict: PATH
]]
  ok(shown == want, "/test shows a line a suite:\n" .. text)
  run('suite "odd" { adapter = "tap", cmd = "echo 1..1; echo not ok 1" }')
  ok(live.text():find("odd +error +1 fail"), "a suite the verdict does not believe is shown as the verdict has it:\n" .. live.text())
  ok(during and during:find("1 of 3 done", 1, true) and during:find("beta +running"), "and the run as it goes:\n" .. tostring(during))
  ok(live.line(v.run_id, "beta"):find("^test beta pass 1 flaky"), "one suite's line: " .. tostring(live.line(v.run_id, "beta")))
end

-- ---- 5. an agent on a worker ----------------------------------------------------------------------
do
  bog.skills, bog.agents = require("skills"), require("agents")
  require("testrun.tool").register()
  auth.set("api_key", "test-key")
  require("perm").state().mode = "auto"
  write("boggart.tests.lua", 'suite "one" { adapter = "exit", cmd = { "true" } }\n')
  bog.thread.child_actors = true
  bog.thread.child_actor_setup = [=[
    local n = 0
    return { stream = function(body, sink)
      n = n + 1
      if n == 1 then
        return { role = "assistant", content = { { type = "tool_use", id = "c1", name = "test_run", input = {} } } }, "tool_use"
      end
      local text = require("json").encode(body.messages[#body.messages].content)
      sink(text)
      return { role = "assistant", content = { { type = "text", text = text } }, usage = { input_tokens = 1, output_tokens = 1 } }, "end_turn"
    end }
  ]=]
  local got
  local h = events.on("testrun:done", function(_, d) got = d end)
  local rec = bog.thread.new_agent({ task = "test it", workdir = dir }, nil)
  rec.testrun_opts = OPTS
  bog.sched.add(rec.id, coroutine.create(function() bog.thread._run(rec, "test it") end))
  bog.sched.run()
  events.off(h)
  bog.thread.child_actors, bog.thread.child_actor_setup = false, nil
  ok(tostring(rec.answer_text):find("status: pass (exit 0)", 1, true), "its test_run answers: " .. tostring(rec.answer_text))
  ok(got and got.status == "pass", "and its events are seen here")
end

-- ---- 6. the terminal interface ------------------------------------------------------------------------
local function tui()
  local terminal, proc = require("terminal"), require("proc")
  local home = base .. "/home"
  assert(sys.mkdir_p(home))
  write("boggart.tests.lua", 'suite "unit" { adapter = "tap", cmd = "echo 1..2; echo ok 1; echo ok 2" }\nsuite "lint" { adapter = "exit", cmd = { "true" } }\n')
  local g = proc.run{ argv = { "sh", "-c", "git init -q && git add boggart.tests.lua && git -c user.name=t -c user.email=t@example.invalid"
    .. " -c commit.gpgsign=false commit -qm one" }, cwd = dir, timeout_s = 60 }
  assert(g.code == 0, g.out)
  assert(util.write_file(base .. "/script.json", json.encode({ { tool_use = { id = "t1", name = "test_run", input = { jobs = 1 } } },
    { text = "both suites PASSED" } })))
  local srv = assert(io.popen(string.format("exec python3 %q %q 120 %q", sys.cwd() .. "/tests/fixtures/http/messages_server.py",
    base .. "/requests.jsonl", base .. "/script.json"), "r"))
  local port = assert(tonumber(srv:read("l")), "the stand-in model started")
  local child
  local function screen()
    local out, _, rows = {}, child:geometry()
    for y = 1, rows do
      for _, c in ipairs(child:row(y).cells) do if c.width > 0 then out[#out + 1] = c.text end end
      out[#out + 1] = "\n"
    end
    return table.concat(out)
  end
  local function await(what, label)
    local deadline = uv.hrtime() + 60e9
    repeat
      uv.run("nowait"); child:events(); child:replies()
      if screen():find(what) then return end
      uv.sleep(10)
    until uv.hrtime() > deadline
    error(label .. "\n" .. screen())
  end
  local okt, why = xpcall(function()
    child = assert(terminal.open{ cmd = uv.exepath(), args = { "--tui", "--model", "claude-test-local" }, cwd = dir, cols = 110, rows = 40, history = 0,
      env = { "HOME=" .. home, "BOGGART_HOME=" .. home .. "/.boggart", "TERM=xterm-256color", "ANTHROPIC_API_KEY=test-key",
              "ANTHROPIC_BASE_URL=http://127.0.0.1:" .. port, "PATH=" .. (os.getenv("PATH") or "/usr/bin:/bin") } })
    await("ctx", "the interface is up")
    child:write("test it\r")
    await("\u{00BB} test unit pass 2 pass", "the activity strip has the first suite's line")
    await("both suites PASSED", "the turn ends")
    child:write("/test\r")
    await("PASS in [%d.]+ s  %[sandbox %w+%]", "/test says how the run ended")
    await("  unit +pass +2 pass +[%d.]+ s", "/test shows the suite unit")
    await("  lint +pass +1 pass +[%d.]+ s", "/test shows the suite lint")
  end, debug.traceback)
  if child then
    pcall(child.write, child, "/quit\r")
    local deadline = uv.hrtime() + 5e9
    while uv.hrtime() < deadline and not child:process_state().exited do uv.run("nowait"); uv.sleep(20) end
    child:close()
  end
  proc.run{ argv = { "curl", "-s", "--max-time", "5", "http://127.0.0.1:" .. port .. "/quit" }, timeout_s = 10 }
  srv:close()
  ok(okt, "the terminal interface: " .. tostring(why))
end
if require("proc").run{ argv = { "sh", "-c", "command -v python3 && command -v git" }, timeout_s = 30 }.code == 0 then tui()
else io.write("testrun_events: the terminal case needs python3 and git, not run\n") end

require("testrun.env").rmrun(base)
io.write(string.format("testrun_events: %d passed, %d failed\n", passed, failed))
os.exit(failed == 0 and 0 or 1)
