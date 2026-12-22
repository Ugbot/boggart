-- perm_providers: the extension boundary of the permission layer.
--   1. perm.add_provider answers asks for a turn that has no explicit hooks
--      (a serve job, -p, an unattended agent): it can park a write until
--      perm.resolve, refuse with a reason that reaches the tool result, or
--      let the ask expire. With no provider applying, the headless policy
--      decides as before; explicit hooks always win.
--   2. perm.gate / perm.ungate mark an extension's tool as asking and put
--      back exactly what was there.
--   3. prompt.add_frame_contributor adds text to the project frame; one that
--      raises is skipped with one log line and the frame still builds.
local perm = require("perm")
local prompt = require("prompt")
local fails = 0
local function ck(c, msg) if not c then fails = fails + 1; io.write("  FAIL: ", msg, "\n") end; return c end
local function eq(a, b, msg) return ck(a == b, string.format("%s (got %s, want %s)", msg, tostring(a), tostring(b))) end

local ws = (os.getenv("HOME") or "/tmp") .. string.format("/perm-providers-%d-%d", os.time(), math.random(1, 1e9))
sys.exec("mkdir -p '" .. ws .. "'", 10)
local function exists(p) local f = io.open(p, "r"); if f then f:close() end; return f ~= nil end
local function state()
  return { mode = "smart", approve_all = false, tool_policy = {}, rules = {}, headless = "deny", workspace = ws }
end
-- The serve runner's shape: no hooks at all (turn_opts({}, {})).
local function hookless() return perm.wrap_run(bog.tools.run, state(), {}) end

-- Run fn in a coroutine, resuming on every yield until it returns. on_yield
-- runs between resumes (to answer an ask, or just to let time pass).
local function drive(fn, on_yield, limit)
  local co = coroutine.create(fn)
  local result, yields = nil, 0
  local t0 = perm.clock()
  while true do
    local ok, a = coroutine.resume(co)
    if not ok then error(a, 0) end
    if coroutine.status(co) == "dead" then result = a; break end
    yields = yields + 1
    if on_yield then on_yield(yields, a) end
    if perm.clock() - t0 > (limit or 10) then error("drive: gave up waiting", 0) end
  end
  return result, yields
end

-- 2 ---------------------------------------------------------------------------
local smart = { mode = "smart", approve_all = false, tool_policy = {} }
eq(perm.policy_for("read", smart), "allow", "read runs in smart mode")
perm.gate("read")
eq(perm.policy_for("read", smart), "ask", "perm.gate makes it ask")
ck(perm.gated("read"), "perm.gated reports it")
perm.ungate("read")
eq(perm.policy_for("read", smart), "allow", "perm.ungate restores the previous decision")
eq(perm.GATED.read, nil, "and leaves no GATED entry behind")
-- a tool core already gates stays gated after an extension's gate/ungate
perm.gate("bash"); perm.gate("bash"); perm.ungate("bash")
eq(perm.GATED.bash, true, "ungate puts back a core gate, even after two gates")
-- conditional gate
perm.gate("read", { when = function(input) return input.path == "secret" end })
eq(perm.policy_for("read", smart, { path = "secret" }), "ask", "a conditional gate asks for its inputs")
eq(perm.policy_for("read", smart, { path = "open" }), "allow", "and not for others")
perm.ungate("read")
eq(perm.GATED_IF.read, nil, "ungate removes the condition")
eq(perm.ungate("read"), false, "ungate of an ungated tool is a no-op")

-- 3 ---------------------------------------------------------------------------
local base = prompt.project_frame()
prompt.add_frame_contributor("second", function() return "SECOND-CONTRIB" end, { order = 10 })
prompt.add_frame_contributor("first", function(ctx)
  ck(type(ctx) == "table", "a contributor gets a context")
  return "FIRST-CONTRIB"
end)
local frame = prompt.project_frame()
ck(frame and frame:find("FIRST-CONTRIB", 1, true), "a contributor's text is in the frame")
ck(frame and frame:find("FIRST-CONTRIB", 1, true) < frame:find("SECOND-CONTRIB", 1, true), "contributors run in order")
if base then ck(frame:find(base, 1, true) == 1, "core's frame comes first") end
local logged = {}
local real_stderr = io.stderr
io.stderr = { write = function(_, ...) for _, s in ipairs({ ... }) do logged[#logged + 1] = tostring(s) end end }
prompt.add_frame_contributor("broken", function() error("contributor exploded") end, { order = 5 })
local f_a = prompt.project_frame()
local f_b = prompt.project_frame()
io.stderr = real_stderr
local log = table.concat(logged)
ck(f_a and f_a:find("FIRST-CONTRIB", 1, true) and f_a:find("SECOND-CONTRIB", 1, true), "the frame builds past a raising contributor")
eq(f_a, f_b, "the frame is the same each time")
local _, lines = log:gsub("contributor exploded", "")
eq(lines, 1, "one log line for the failure, not one per turn")
ck(log:find("broken", 1, true), "the log names the contributor")
prompt.remove_frame_contributor("broken"); prompt.remove_frame_contributor("first"); prompt.remove_frame_contributor("second")
eq(prompt.project_frame(), base, "removing contributors restores core's frame")

sys.exec("rm -rf '" .. ws .. "'", 10)
if fails > 0 then io.write(fails, " failure(s)\n"); os.exit(1) end
io.write("perm_providers: ok\n")
