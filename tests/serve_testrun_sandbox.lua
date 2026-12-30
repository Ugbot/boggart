-- serve_testrun_sandbox: test_run called by a thread's own model, on a real serve with
-- the stand-in model. The turn runs on a worker and the runner in the serve's process, so
-- the thread's sandbox has to come back with the call (lua/testrun/confine.lua).
--   * a read-only thread's suite writes nothing, and the model is told whose limit it was;
--   * a thread with no network of its own: its suite cannot reach a port of this machine;
--   * so with the agent that thread spawns;
--   * a thread with none runs the same suites, which pass
local json = require("json")
if not require("jail").backend() then io.write("serve_testrun_sandbox: skipped (no jail backend)\n"); os.exit(77) end
local F = dofile("tests/serve_fixture.lua")("serve_testrun_sandbox")
local ck, eq = F.ck, F.eq
F.env = F.env:gsub("^env ", "env -u BOGGART_SANDBOX -u BOGGART_SANDBOX_NETWORK -u BOGGART_SANDBOX_WRITE "
  .. "-u BOGGART_SANDBOX_PORTS -u BOGGART_RUN_MARKER ", 1) .. " BOGGART_PERM_MODE=auto"

local function run(id, suite) return { tool_use = { id = id, name = "test_run", input = { suites = suite } } } end
F.start_model({ routes = {
  { match = "A-GO", replies = { run("toolu_a1", "write"), { text = "one" } } },
  { match = "B-GO", replies = { run("toolu_b1", "connect"),
    { tool_use = { id = "toolu_b2", name = "spawn", input = { task = "B-KID test", name = "kid" } } },
    { await_spawned = { id = "toolu_b3", timeout_s = 100 } }, { text = "two" } } },
  { match = "B-KID", replies = { run("toolu_k1", "connect"), { text = "kid done" } } },
  { match = "C-GO", replies = { run("toolu_c1", "write"), run("toolu_c2", "connect"), { text = "three" } } },
} })
local function told(id)
  for l in (F.read(F.reqlog) or ""):gmatch("[^\n]+") do
    local okj, r = pcall(json.decode, l)
    for _, m in ipairs(okj and type(r) == "table" and r.messages or {}) do
      for _, b in ipairs(type(m.content) == "table" and m.content or {}) do
        if b.type == "tool_result" and b.tool_use_id == id then
          return type(b.content) == "string" and b.content or json.encode(b.content)
        end
      end
    end
  end
  return ""
end
local function turn(title, sandbox)
  local s, b = F.http("POST", "/threads", { title = title, repo = F.repo, sandbox = sandbox })
  eq(s, 201, "opened " .. title .. " [" .. F.oneline(json.encode(b)) .. "]")
  local t = type(b) == "table" and b.thread or {}
  eq((F.http("POST", "/threads/" .. tostring(t.id) .. "/prompt", { text = title .. "-GO" })), 202, title .. ": prompt accepted")
  ck(F.wait_for(function()
    local st, r = F.http("GET", "/threads/" .. tostring(t.id))
    return st == 200 and r.thread.active_turn == json.null and (r.thread.turns or 0) >= 1
  end), title .. ": the turn ended")
  return t
end

local function body()
  -- the port is the stand-in model's: this machine's own, and up for the whole test
  F.write(F.repo .. "/boggart.tests.lua", [[
    suite "write" { adapter = "exit", cmd = "echo x > made.txt" }
    suite "connect" { adapter = "exit", cmd = "bash -c 'exec 3<>/dev/tcp/127.0.0.1/]] .. F.mport .. [['" }
  ]])
  F.sh(F.G .. "add -A"); F.sh(F.G .. "commit -q -m tests")
  if not F.start_serve() then return end
  local C = turn("C")
  if told("toolu_c1"):find("could not be applied", 1, true) then
    io.write("serve_testrun_sandbox: the OS refused to apply a sandbox here; the jailed runs skipped\n"); return
  end
  ck(told("toolu_c1"):find("status: pass", 1, true) and sys.stat(tostring(C.cwd) .. "/made.txt") == "file",
    "a thread with no limit writes in its worktree [" .. F.oneline(told("toolu_c1")) .. "]")
  local reach = require("jail").backend() == "seatbelt"        -- the serve's default is loopback, on Linux none
  ck(told("toolu_c2"):find(reach and "status: pass" or "status: fail", 1, true), "and has the serve's network [" .. F.oneline(told("toolu_c2")) .. "]")
  local A = turn("A", "read-only")
  ck(told("toolu_a1"):find("suite 'write': fail", 1, true) and sys.stat(tostring(A.cwd) .. "/made.txt") == nil,
    "a read-only thread's suite writes nothing [" .. F.oneline(told("toolu_a1")) .. "]")
  ck(told("toolu_a1"):find("sandbox (read-only", 1, true) and told("toolu_a1"):find("boggart thread mode", 1, true),
    "and its model is told whose limit that is")
  turn("B", { mode = "workspace-write", network = "deny" })
  ck(told("toolu_b1"):find("suite 'connect': fail", 1, true) and told("toolu_b1"):find("network deny", 1, true),
    "a thread with no network: its suite has none [" .. F.oneline(told("toolu_b1")) .. "]")
  ck(told("toolu_k1"):find("suite 'connect': fail", 1, true) and told("toolu_k1"):find("network deny", 1, true),
    "nor does its agent's [" .. F.oneline(told("toolu_k1")) .. "]")
end

F.finish(xpcall(body, debug.traceback))
