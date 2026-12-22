-- codemode_noexec.lua -- a program run in code mode (`boggart mcp --code-mode`)
-- reaches no shell, starts no agent and runs no full-authority skill body,
-- whatever the permission rules allow (BBONE-119).
--
-- The rules here are as open as they go (mode auto), and each refused call is
-- first shown to go through outside code mode, so a refusal below is the
-- floor's and not perm's.
local json = require("json")
local tools = require("tools")
local invoke = require("invoke")
local perm = require("perm")
local S = require("mcpserve")

local passed, failed = 0, 0
local function ok(cond, name)
  if cond then passed = passed + 1
  else failed = failed + 1; io.write("FAIL: ", name, "\n") end
end

perm.state().mode = "auto"

-- Stand-ins: a tool that declares it runs programs, an agent starter by name,
-- and a skill body compiled with full trust (register_body's trusted path).
local ran = {}
tools.register("_runs", { description = "runs a program", effect = "exec",
  input_schema = { type = "object", properties = {} },
  run = function() ran.runs = true; return "ran" end })
tools.register("spawn", { description = "starts an agent", effect = "mediated",
  input_schema = { type = "object", properties = {} },
  run = function() ran.spawn = true; return "spawned" end })
tools.register_body("_trusted", "full-trust skill body", nil, "return 'full'", "session", true)
tools.register("_pure", { description = "computes", effect = "pure",
  input_schema = { type = "object", properties = {} },
  run = function() return "pure-ok" end })

local function in_code_mode(fn)
  return invoke.with_context(invoke.code_mode_context(), fn)
end
local function refused(r) return type(r) == "string" and r:find("code mode", 1, true) ~= nil end

-- Outside code mode every one of these runs: the rules allow them.
do
  ok(tools.run("bash", { command = "echo hi" }):find("hi", 1, true) ~= nil, "control: bash runs in auto mode")
  ok(tools.run("_runs", {}) == "ran", "control: an exec tool runs")
  ok(tools.run("spawn", {}) == "spawned", "control: spawn runs")
  ok(tools.run("_trusted", {}) == "full", "control: a full-trust skill body runs")
  -- (sys.exec waits on its process and needs a scheduler to run; its refusal
  -- below names code mode, which is the floor's word, not perm's.)
  ran = {}
end

-- Under the floor: refused before anything runs, with a typed permission error.
do
  local r = in_code_mode(function() return tools.run("bash", { command = "echo hi" }) end)
  ok(refused(r) and r:find("[permission_error]", 1, true), "bash is refused in code mode: " .. tostring(r))
  ok(refused(in_code_mode(function() return tools.run("_runs", {}) end)) and not ran.runs,
     "a tool with effect exec is refused and does not run")
  ok(refused(in_code_mode(function() return tools.run("spawn", {}) end)) and not ran.spawn,
     "spawn is refused and does not run")
  ok(refused(in_code_mode(function() return tools.run("_trusted", {}) end)),
     "a full-trust skill body is refused")
  ok(in_code_mode(function() return tools.run("_pure", {}) end) == "pure-ok", "a pure tool still runs")
  ok(in_code_mode(function() return tools.run("read", { path = "CMakeLists.txt" }) end):find("project", 1, true) ~= nil,
     "read still runs")
end

-- From inside a program: sys.exec, sys.shell, tools.call, a coroutine and a
-- nested lua run all meet the same floor.
do
  local probes = {
    ["sys.exec"] = "return sys.exec('echo hi')",
    ["sys.shell"] = "return sys.shell('echo hi')",
    ["tools.call bash"] = "return tools.call('bash', { command = 'echo hi' })",
    ["coroutine"] = [[
      local co = coroutine.create(function() return tools.call('bash', { command = 'echo hi' }) end)
      local _, r = coroutine.resume(co)
      return r ]],
    ["nested lua"] = [[return tools.call('lua', { code = "return sys.exec('echo hi')" })]],
    ["nested lua, tools.call"] = [[return tools.call('lua', { code = "return tools.call('bash', { command = 'echo hi' })" })]],
  }
  for name, code in pairs(probes) do
    local r = in_code_mode(function() return tools.run("lua", { code = code }) end)
    ok(refused(r) and not r:find("^hi"), name .. " is refused from a code-mode program: " .. tostring(r))
  end
end

-- Listings hide what the floor refuses, so a program is not offered a shell.
do
  local names = function(r)
    local s = {}
    for _, x in ipairs(r.results or {}) do s[x.name] = true end
    return s
  end
  local outside = names(require("toolindex").search("bash", { limit = 50 }, invoke.permits))
  local inside = in_code_mode(function()
    return names(require("toolindex").search("bash", { limit = 50 }, invoke.permits))
  end)
  ok(outside.bash, "bash is listed outside code mode")
  ok(not inside.bash, "bash is not listed in code mode")
end

-- End to end through the MCP code-mode server: exec runs under the floor.
do
  local ctx = S.context({ code_mode = true, config_allow = false })
  local function exec(program)
    local r = json.decode(json.encode(S.dispatch({ jsonrpc = "2.0", id = 1, method = "tools/call",
      params = { name = "exec", arguments = { program = program, intent = "probe" } } }, ctx)))
    return (r.result or {}).structuredContent or {}
  end
  -- tools.call raises a refusal as a Tool error, so the run fails with it
  local v = exec("return tools.call('bash', { command = 'echo hi' })")
  ok(v.status == "failed" and refused(v.error and v.error.message), "exec: bash is refused: "
     .. tostring(v.error and v.error.message))
  v = exec("return sys.exec('echo hi')")
  ok(v.status == "failed" and refused(v.error and v.error.message), "exec: sys.exec is refused: "
     .. tostring(v.error and v.error.message))
  v = exec("return tools.call('_pure', {})")
  ok(v.status == "done" and v.output == "pure-ok", "exec: a pure tool still runs: " .. tostring(v.output))
  require("mcpcode").shutdown(ctx)
end

io.write(string.format("codemode_noexec: %d passed, %d failed\n", passed, failed))
if failed > 0 then os.exit(1) end
