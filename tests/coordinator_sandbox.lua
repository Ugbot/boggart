-- coordinator_sandbox.lua -- a turn on a worker thread is held to the sandbox
-- its owner is under.
--
-- jail.settings() reads the process's choice from module and global state: a
-- front end's jail.set, the --sandbox flags, the run mode (serve, -p and
-- --headless are jailed by default) and the running agent's own `sandbox`. A
-- worker state has none of those, and its run mode is "worker", so bash there
-- ran with no jail at all. The owner now sends what it resolved.
-- Run: boggart --eval tests/coordinator_sandbox.lua
local util = require("util")
local jail = require("jail")
if not jail.backend() then
  io.write("coordinator_sandbox: skipped (no jail backend on this platform)\n")
  os.exit(77)
end

local passed, failed = 0, 0
local function ok(c, n) if c then passed = passed + 1 else failed = failed + 1; io.write("  FAIL: ", n, "\n") end end

bog.userdir = os.tmpname() .. "_coordsb"
sys.mkdir_p(bog.userdir)
if not bog.db then bog.store.open() end
swarm.attach(bog.db)
bog.sched = require("sched")
bog.skills = require("skills")
bog.agents = require("agents")
bog.thread = require("thread")
bog.tools_swarm = require("tools_swarm")
bog.tools_swarm.register()
auth.set("api_key", "test-key")
local perm = require("perm")
perm.state().mode = "auto"

-- The child's model, on its actor: one bash call, then a report of what the
-- call returned and what the jail resolves to there.
local CHILD = [=[
local json = require("json")
local round = 0
return {
  stream = function(body, sink)
    round = round + 1
    local first = body.messages[1] and body.messages[1].content
    if type(first) == "table" then first = first[1] and first[1].text end
    local cmd = tostring(first):match("run:(.*)$")
    if round == 1 and cmd then
      return { role = "assistant", content = { { type = "tool_use", id = "c1", name = "bash",
        input = { command = cmd } } } }, "tool_use"
    end
    local seen = ""
    for _, m in ipairs(body.messages) do
      for _, b in ipairs(type(m.content) == "table" and m.content or {}) do
        if b.type == "tool_result" then
          seen = seen .. (type(b.content) == "string" and b.content or json.encode(b.content))
        end
      end
    end
    local w = rawget(_G, "worker")
    local s, why = require("jail").settings()
    local text = string.format("%s mode=%s network=%s roots=%s why=%s seen=%s",
      (type(w) == "table" and w.stopped ~= nil) and "on-actor" or "on-main",
      tostring(s and s.mode), tostring(s and s.network), s and table.concat(s.write_roots, ":") or "",
      tostring(why), seen)
    if sink then sink(text) end
    return { role = "assistant", content = { { type = "text", text = text } },
      usage = { input_tokens = 1, output_tokens = 1 } }, "end_turn"
  end,
}
]=]
bog.api.agent_free_main = true
bog.thread.child_actors = true
bog.thread.child_actor_setup = CHILD

local wd = os.tmpname() .. "_sbwt"
sys.mkdir_p(wd)
perm.add_child_root(sys.cwd(), wd)
local function child(sandbox, cmd)
  local rec = bog.thread.new_agent({ workdir = wd, sandbox = sandbox }, nil)
  if sandbox then rec.sandbox = sandbox end
  bog.sched.add(rec.id, coroutine.create(function() bog.thread._run(rec, "run:" .. cmd) end))
  bog.sched.run()
  local out = rec.answer_text or ""
  ok(out:find("on-actor", 1, true), "the turn ran on a worker actor (" .. out .. ")")
  return out
end

local saved = { mode = bog.mode, sandbox = boggart.sandbox, network = boggart.sandbox_network }
boggart.sandbox, boggart.sandbox_network = nil, nil
local explicit = os.getenv("BOGGART_SANDBOX") ~= nil

-- Can the OS apply a jail here at all?
jail.set({ mode = "read-only", network = "deny" })
local spec = assert(jail.wrap({ cmd = "true" }, wd))
local probe = require("proc").run(spec)
local can = probe.code == 0

-- ---- a front end's choice ------------------------------------------------------
if can then
  local out = child(nil, "echo x > set.txt")
  ok(sys.stat(wd .. "/set.txt") == nil, "jail.set read-only: bash on the worker writes nothing")
  ok(out:find("sandbox (read-only", 1, true), "and the refusal names the sandbox (" .. out .. ")")
end
jail.set({ mode = "workspace-write", network = "deny", write_roots = { "/opt/one", "/opt/two" } })
local out = child(nil, "true")
ok(out:find("mode=workspace-write network=deny roots=/opt/one:/opt/two", 1, true),
  "mode, network and write roots all arrive (" .. out .. ")")

-- ---- the unattended default ----------------------------------------------------
jail.set(nil)
if not explicit then
  for _, m in ipairs({ "serve", "headless", "oneshot" }) do
    bog.mode = m
    out = child(nil, "true")
    ok(out:find("mode=workspace-write", 1, true), m .. ": a worker's bash is jailed by default (" .. out .. ")")
  end
  bog.mode = "repl"
  out = child(nil, "echo x > free.txt")
  ok(out:find("mode=off", 1, true) and sys.stat(wd .. "/free.txt") == "file",
    "an interactive session's worker runs as the session does (" .. out .. ")")

  -- ---- the agent's own sandbox --------------------------------------------------
  out = child("read-only", "echo x > own.txt")
  ok(out:find("mode=read-only", 1, true), "an agent's own read-only holds on its worker (" .. out .. ")")
  if can then ok(sys.stat(wd .. "/own.txt") == nil, "and its bash writes nothing") end
end

-- ---- the thread the agent was spawned for ---------------------------------------
jail.set({ mode = "off" })
do
  local invoke = require("invoke")
  local ctx = invoke.sandbox_context(function() return { mode = "read-only", network = "deny" } end)
  out = invoke.with_context(ctx, child, nil, "echo x > thread.txt")
  ok(out:find("mode=read-only network=deny", 1, true), "a thread's own sandbox holds on its child's worker (" .. out .. ")")
  if can then ok(sys.stat(wd .. "/thread.txt") == nil, "and its bash writes nothing") end
end
jail.set(nil)

-- ---- a setting that cannot be applied is refused there too ---------------------
jail.set({ mode = "nonsense" })
out = child(nil, "echo x > bad.txt")
ok(sys.stat(wd .. "/bad.txt") == nil, "an unknown mode runs nothing on the worker (" .. out .. ")")

-- ---- the owner's permission rules, not what the file says by now ----------------
jail.set({ mode = "off" })
local rules = perm.rules
perm.rules = { bash = { ["echo denied*"] = "deny" } }
sys.mkdir_p(bog.userdir .. "/lua")
do local f = io.open(bog.userdir .. "/lua/permissions.lua", "w"); f:write("return {}"); f:close() end
out = child(nil, "echo denied > rule.txt")
ok(sys.stat(wd .. "/rule.txt") == nil and out:find("permission", 1, true),
  "a deny the owner loaded holds on a worker started later (" .. out .. ")")
perm.rules = rules

jail.set(nil)
bog.mode, boggart.sandbox, boggart.sandbox_network = saved.mode, saved.sandbox, saved.network
perm.remove_child_root(sys.cwd(), wd)
bog.api.agent_free_main = false
bog.thread.child_actors = false
bog.thread.child_actor_setup = nil
sys.rmtree(wd)
sys.rmtree(bog.userdir)
io.write(string.format("coordinator_sandbox: %d passed, %d failed%s\n", passed, failed,
  can and "" or " (the OS applied no sandbox here; only the settings were checked)"))
if failed > 0 then os.exit(1) end
