-- goal_sandbox: a goal run as tasks (lua/goaltasks.lua) is held to the sandbox of
-- the thread it belongs to: the commands of its agents, and the verify command,
-- which runs the tests and makefiles those agents have just written.
--   * in the serve's own sandbox a verify command writes in the merged tree and
--     not outside it; the goal is not met, and says that the sandbox was why
--   * in a read-only thread its agents' commands and the verify command write
--     nothing, and the threads it makes are read-only
-- Skips (77) without a sandbox, or with no folder outside the temp dirs.
local json = require("json")
local F = dofile("tests/serve_fixture.lua")("goal_sandbox")
local ck, eq = F.ck, F.eq
F.env = F.env:gsub("^env ", "env -u BOGGART_SANDBOX -u BOGGART_SANDBOX_NETWORK -u BOGGART_SANDBOX_WRITE "
  .. "-u BOGGART_SANDBOX_PORTS ", 1) .. " BOGGART_PERM_MODE=auto"

local base, nowhere = nil, "this platform has no sandbox"
if require("jail").backend() then base, nowhere = dofile("tests/jail_fixture.lua")("goal_sandbox") end
if not base then
  io.write("goal_sandbox: skipped (", tostring(nowhere), ")\n")
  sys.rmtree(F.root)
  os.exit(77)
end

local function call(id, name, input) return { tool_use = { id = id, name = name, input = input } } end
local accept = { text = "Looked at it.\n" .. json.encode({ accept = true, summary = "right", findings = json.array }) }
F.start_model({ routes = {
  { match = "Review one task's work: open", replies = { accept } },
  { match = "Review one task's work: held", replies = { accept } },
  { match = "make open.txt", replies = { call("toolu_o1", "write", { path = "open.txt", content = "open\n" }), { text = "open done" } } },
  { match = "make held.txt", replies = {
    call("toolu_h1", "bash", { command = "echo x > by-bash.txt" }),
    call("toolu_h2", "write", { path = "held.txt", content = "held\n" }), { text = "held done" } } },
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
-- a goal of one task in a thread of its own -> the goal when it is over
local function run(name, sandbox, verify)
  local s, b = F.http("POST", "/threads", { repo = F.repo, title = name, sandbox = sandbox })
  if not eq(s, 201, name .. ": a thread") then return {} end
  s, b = F.http("POST", "/goals", { thread = b.thread.id, task = name, verify = verify,
    tasks = { { name = name, task = "make " .. name .. ".txt" } } })
  if not eq(s, 202, name .. ": the goal starts: " .. F.oneline(json.encode(b))) then return {} end
  local id = b.goal_id
  local g = F.wait_for(function()
    local st, r = F.http("GET", "/goals/" .. id)
    return st == 200 and r.goal.status ~= "running" and r.goal
  end, 900) or {}
  local t = (g.tasks or {})[1] or {}
  ck(t.integrated, name .. ": its work is merged (" .. F.oneline(json.encode(g)) .. ")")
  return g, t, type(g.integration) == "table" and g.integration.verify or {}
end

local result = table.pack(xpcall(function()
  if not F.start_serve() then return end
  local g, t, v = run("open", nil, "echo in > inside.txt && cat inside.txt && echo x > " .. base .. "/escape")
  local out = tostring(v and v.output)
  if out:find("could not be applied", 1, true) then
    io.write("goal_sandbox: the OS refused to apply a sandbox here\n"); return
  end
  eq(g.status, "unmet", "a verify command that writes outside the tree does not pass")
  ck(out:find("\nin\n", 1, true) and out:find("sandbox (workspace-write", 1, true), "it wrote in the tree, and says what stopped it: " .. F.oneline(out))
  eq(sys.stat(base .. "/escape"), nil, "nothing is outside")

  g, t, v = run("held", "read-only", "test -f held.txt && echo x > verified.txt")
  out = tostring(v and v.output)
  eq(g.status, "unmet", "in a read-only thread a verify command that writes does not pass")
  ck(out:find("sandbox (read-only", 1, true), "and says why: " .. F.oneline(out))
  ck(told("toolu_h1"):find("sandbox (read-only", 1, true), "nor did its agent's bash: " .. F.oneline(told("toolu_h1")))
  for _, id in ipairs({ t and t.thread, g.integration and g.integration.thread }) do
    local s, b = F.http("GET", "/threads/" .. tostring(id))
    local own = s == 200 and b.thread.sandbox
    eq(type(own) == "table" and own.mode, "read-only", "a thread the goal made is read-only")
  end
end, debug.traceback))
sys.rmtree(base)
F.finish(table.unpack(result, 1, result.n))
