-- tests/testrun_demo_session.lua -- one scripted agent session over a small
-- project, for testrun_demo_c.lua and testrun_demo_py.lua (docs/testrun.md,
-- "Demo"). The model is a script: no network.
--
-- The agent is a child with a checkout and a task of its own. It
--   1. writes boggart.tests.lua and calls test_run: pass;
--   2. edits the source, with a mistake in the edit, and says it is done:
--      its exit contract runs the declared tests in gate mode, they fail, and
--      it is sent back with the failing test's name;
--   3. repairs the edit and says it is done: the same tests pass, and it
--      completes with the run id and the verdict's digest on its record.
--
--   local session = dofile("tests/testrun_demo_session.lua")
--   os.exit(session.run{ name =, fixture =, files = {}, manifest =, source =,
--     good =, bad =, failing = "<suite>::<test>", tests = how many it has })
--   session.skip(name, why)      -- prints the reason, exits 77
--   session.has(argv, env)       -- does this command run and exit 0?
local proc, uv, json, util = require("proc"), require("uv"), require("json"), require("util")

local M = {}

function M.skip(name, why)
  io.write(name, ": skipped (", why, ")\n")
  os.exit(77)
end

function M.has(argv, env)
  local ok, r = pcall(proc.run, { argv = argv, timeout_s = 60, env = env })
  return ok and r.code == 0, ok and r.out or ""
end

-- A copy of the fixture in a git checkout of its own.
function M.project(fixture, files)
  local base = uv.fs_realpath(sys.tmpdir()) .. "/bog_trdemo_" .. tostring(uv.hrtime())
  local proj = base .. "/proj"
  assert(sys.mkdir_p(proj))
  for _, f in ipairs(files) do
    assert(util.write_file(proj .. "/" .. f, (assert(util.read_file(sys.cwd() .. "/tests/fixtures/testrun/" .. fixture .. "/" .. f)))))
  end
  local r = proc.run{ argv = { "sh", "-c", "git init -q && git add . && git -c user.name=t -c user.email=t@example.invalid"
    .. " -c commit.gpgsign=false commit -qm start" }, cwd = proj, timeout_s = 60 }
  assert(r.code == 0, "git: " .. tostring(r.out))
  return proj, base
end

function M.run(o)
  bog.store.open()
  require("testrun.tool").register()
  -- `boggart test` may be running this suite: the child here is still judged
  uv.os_unsetenv("BOGGART_RUN_MARKER")
  local passed, failed = 0, 0
  local function ok(c, n) if c then passed = passed + 1 else failed = failed + 1; io.write("FAIL: ", n, "\n") end end
  local function say(who, what) io.write(string.format("%-7s %s\n", who, (tostring(what):gsub("\n+$", ""):gsub("\n", "\n        ")))) end

  local proj, base = M.project(o.fixture, o.files)
  local perm = require("perm")
  perm.state().mode = "auto"
  perm.add_child_root(sys.cwd(), proj)

  local rec
  local function verdict()
    local id = rec.testrun and rec.testrun.run_id
    local text = id and util.read_file(base .. "/runs/" .. id .. "/verdict.json")
    return text and json.decode(text) or {}, text
  end
  local function status_of(v, test)
    for _, t in ipairs(v.tests or {}) do if t.suite .. "::" .. t.id == test then return t.status end end
  end
  local blocked
  local script = {
    { "write", { path = "boggart.tests.lua", content = o.manifest } },
    { "test_run", {} },
    { "edit", { path = o.source, old = o.good, new = o.bad } },
    "The change is in.",
    { "edit", { path = o.source, old = o.bad, new = o.good } },
    "Repaired.",
  }
  local step, results = 0, {}
  local function model(body, sink)
    local last = body.messages[#body.messages]
    for _, b in ipairs(type(last.content) == "table" and last.content or {}) do
      if b.type == "tool_result" then
        results[step] = type(b.content) == "string" and b.content or json.encode(b.content)
        say("tool", script[step][1] == "test_run" and results[step] or results[step]:match("[^\n]*"))
      end
    end
    step = step + 1
    if step == 5 then
      blocked = verdict()
      blocked.told = type(last.content) == "string" and last.content or json.encode(last.content)
      say("runner", rec.testrun and ("exit contract: " .. rec.testrun.status .. ", failing "
        .. table.concat(rec.testrun.failing or {}, ", ")) or "nothing was run")
    end
    local s = script[step] or "Nothing left to do."
    if type(s) == "string" then
      say("agent", s)
      sink(s)
      return { role = "assistant", content = { { type = "text", text = s } }, usage = { input_tokens = 1, output_tokens = 1 } }, "end_turn"
    end
    say("agent", s[1] .. " " .. (s[2].path or ""))
    return { role = "assistant", content = { { type = "tool_use", id = "call" .. step, name = s[1], input = s[2] } },
             usage = { input_tokens = 1, output_tokens = 1 } }, "tool_use"
  end

  rec = bog.thread.new_agent{ task = "change " .. o.source, workdir = proj }
  rec.task_key, rec.max_attempts = "DEMO-" .. tostring(uv.hrtime()), 2
  rec.testrun_opts = { base = base .. "/runs", evidence = false }
  rec.opts.stream, rec.opts.on_tool = model, nil
  local done, _, why = bog.thread._run(rec, "change " .. o.source)
  perm.remove_child_root(sys.cwd(), proj)

  ok(tostring(results[2]):find("status: pass (exit 0)", 1, true), "test_run on the untouched project passes: " .. tostring(results[2]))
  ok(tostring(results[2]):find("tests: " .. o.tests .. " pass", 1, true), "and ran the " .. o.tests .. " tests of this checkout: " .. tostring(results[2]))
  ok(blocked and blocked.status == "fail", "the bad change is a failed gate: " .. tostring(blocked and blocked.status))
  ok(blocked and blocked.mode == "gate", "in gate mode")
  ok(blocked and status_of(blocked, o.failing) == "fail", "verdict.json names " .. o.failing .. " as failed")
  ok(blocked and tostring(blocked.told):find(o.failing, 1, true), "and so does what the agent is told: " .. tostring(blocked and blocked.told))
  local v, text = verdict()
  ok(done == true and why == nil, "after the repair the agent completes: " .. tostring(why))
  ok(v.status == "pass" and v.run_id ~= (blocked and blocked.run_id), "on a second run, which passed: " .. tostring(v.status))
  ok(status_of(v, o.failing) == "pass", "verdict.json has " .. o.failing .. " passing")
  ok(text and require("hash_c").sha256(text) == rec.testrun.digest, "the record carries that verdict's digest")
  ok(step == 6, "in the six model calls the script holds: " .. step)
  if o.check then o.check(ok, v) end
  say("runner", "exit contract: " .. tostring(rec.testrun and rec.testrun.status) .. ", the agent is " .. (done and "done" or "held"))
  if failed == 0 then require("testrun.env").rmrun(base) end
  io.write(string.format("%s: %d passed, %d failed\n", o.name, passed, failed))
  return failed == 0 and 0 or 1
end

return M
