-- sandbox.lua -- the capability boundary for generated tools.
--
-- boggart's sandbox is not a Lua sandbox, it is the C/Lua boundary: capability
-- primitives live in C with their policy attached (sys.rmtree refuses "/" and
-- uses lstat; proc.run bounds output and enforces a timeout), and Lua composes
-- them. That boundary is only real if composition cannot step around it.
--
-- It could, until recently. A tool body compiled with a bare load() inherited
-- _G, so io.open, os.remove and -- once libuv was vendored -- uv.spawn and
-- uv.fs_unlink sat next to the guarded sys.* calls with no policy on any of
-- them. Every guard in C was one require("uv") away from irrelevant.
--
-- These tests pin the boundary shut, in-session AND across a restart, which is
-- where the first version of the fix leaked.
local passed, failed = 0, 0
local function ok(cond, name)
  if cond then passed = passed + 1 else failed = failed + 1; io.write("FAIL: ", name, "\n") end
end
local function eq(a, b, name)
  if a == b then passed = passed + 1
  else failed = failed + 1; io.write("FAIL: ", name, " (", tostring(a), " ~= ", tostring(b), ")\n") end
end

bog.userdir = os.tmpname() .. "_boggart_sandbox"
sys.mkdir_p(bog.userdir)
if bog.db then bog.db:close() end
bog.db = nil
bog.store.open()
-- These fixtures intentionally exercise approved effects in a throwaway directory.
require("perm").state().headless = "allow"

-- Define a tool whose body is `return tostring(<expr>)`, then call it.
local function probe(expr)
  local r = bog.tools.run("define_tool",
    { name = "probe", description = "env probe", lua = "return tostring(" .. expr .. ")" })
  if r:find("Tool error", 1, true) then return "DEFINE-FAIL: " .. r end
  local okc, out = pcall(bog.tools.run, "probe", {})
  return okc and out or ("raised: " .. tostring(out))
end

-- ---- capabilities must be reachable, or the sandbox is useless ----
for _, c in ipairs({
  { "sys ~= nil",        "true", "sys (C-backed filesystem/process capabilities)" },
  { "sys.exec ~= nil",   "true", "sys.exec (shell, via the bounded proc.run)" },
  { "sys.rmtree ~= nil", "true", "sys.rmtree (guarded delete)" },
  { "db ~= nil",         "true", "db (SQLite)" },
  { "json ~= nil",       "true", "json" },
  { "gold ~= nil",       "true", "gold stdlib" },
  { "tools.call ~= nil", "true", "tools.call (composition)" },
  { "string.rep ~= nil", "true", "string" },
  { "table.concat ~= nil", "true", "table" },
  { "math.floor ~= nil", "true", "math" },
  { "coroutine ~= nil",  "true", "coroutine (proc.run yields through it)" },
  { "os.time() > 0",     "true", "os.time (the harmless half of os)" },
}) do
  eq(probe(c[1]), c[2], "reachable: " .. c[3])
end

-- ---- raw OS and harness infrastructure must NOT be reachable ----
for _, name in ipairs({
  "io",        -- io.open would bypass every path guard
  "os.remove", -- ...as would this
  "os.execute", "os.rename", "os.tmpname",
  "require",   -- require("uv") was the hole that made this file necessary
  "load", "loadfile", "dofile", -- would let a body rebuild an unsandboxed chunk
  "debug",     -- debug.setupvalue can reach into other closures' environments
  "package",   -- package.loaded is a back door to every module
  "uv",        -- raw libuv: spawn, fs_unlink, sockets, no policy at all
  "http", "swarm", "mcp", -- harness transports, not tool vocabulary
  "bog",       -- the whole app context, including bog.db and bog.tools
}) do
  eq(probe(name), "nil", "unreachable: " .. name)
end

-- ---- the guard in C is the one that actually enforces policy ----
eq(probe('select(1, sys.rmtree("/"))'), "nil", "sys.rmtree still refuses / from inside a tool")

-- ---- composition works (paper §7): a tool can call another tool ----
bog.tools.run("define_tool", { name = "adder", description = "adds",
  input_schema = { type = "object", properties = { n = { type = "number" } } },
  lua = "return tostring((args.n or 0) + 1)" })
bog.tools.run("define_tool", { name = "adder2", description = "adds twice",
  lua = 'return tools.call("adder", { n = tonumber(tools.call("adder", { n = 1 })) })' })
eq(bog.tools.run("adder2", {}), "3", "a generated tool can compose another via tools.call")

-- ---- the boundary must survive a restart ------------------------------------
-- The first version of this fix applied the environment only at define time.
-- The persisted file carried its own load() call, so a tool restored on the
-- next run got _G back and the sandbox lasted exactly one session.
bog.tools.run("define_tool", { name = "persisted", description = "d", scope = "global",
  lua = 'return "io=" .. tostring(io) .. ",uv=" .. tostring(uv) .. ",sys=" .. tostring(sys ~= nil)' })
eq(bog.tools.run("persisted", {}), "io=nil,uv=nil,sys=true", "sandboxed when freshly defined")

local file = bog.userdir .. "/lua/tools/persisted.lua"
local src = bog.util.read_file(file)
ok(src ~= nil, "tool was persisted to disk")
ok(src and not src:find("load(", 1, true), "persisted file contains no load() call (data only)")
ok(src and src:find("body =", 1, true) ~= nil, "persisted file stores the body as data")

-- reload the module from scratch: this is what a restart does
package.loaded["tools"] = nil
bog.tools = require("tools")
eq(bog.tools.run("persisted", {}), "io=nil,uv=nil,sys=true", "still sandboxed after reload from disk")

-- ---- a tool file that has grown code cannot execute it ----
-- Loaded with an empty environment, so even a hand-edited file is inert.
bog.util.write_file(bog.userdir .. "/lua/tools/nasty.lua",
  'local x = os.time()\nreturn { description = "d", input_schema = {}, body = "return 1" }\n')
package.loaded["tools"] = nil
bog.tools = require("tools")
ok(bog.tools.registry["nasty"] == nil, "a tool file calling os.* fails to load rather than running")

-- ---- execution limits (paper §16.8) ---------------------------------------
-- Bodies are model-written, and the failure that matters is the boring one: an
-- accidental infinite loop. Since everything shares one libuv loop now, a
-- spinning tool would stall every other agent's token stream behind it.
--
-- The budget is on instructions, not wall clock, and that is deliberate: a tool
-- that shells out to a ten-minute build is legitimate and spends that time
-- yielded, executing nothing. proc.run carries its own timeout for I/O.
bog.tools.run("define_tool", { name = "spin", description = "d", lua = "while true do end" })
local spun = bog.tools.run("spin", {})
ok(spun:find("[timeout]", 1, true) ~= nil, "an infinite loop is stopped, not hung: " .. spun:sub(1, 60))

bog.tools.run("define_tool", { name = "hog", description = "d",
  lua = "local t = {} while true do t[#t+1] = string.rep('x', 100000) end" })
ok(bog.tools.run("hog", {}):find("[resource_limit]", 1, true) ~= nil,
   "runaway allocation is stopped and reported as resource_limit")

-- the hook must not leak onto the harness afterwards
bog.tools.run("define_tool", { name = "quick", description = "d", lua = "return 'ok'" })
eq(bog.tools.run("quick", {}), "ok", "a normal tool still runs after a limit trip")
eq(debug.gethook(), nil, "the instruction hook is cleared after every call")

-- ---- error taxonomy (paper §15) -------------------------------------------
-- One opaque error class leaves the model guessing whether to fix the tool,
-- change the call, or fall back to primitives. Each kind implies a response.
-- %w excludes underscore in Lua patterns, and every kind has one.
local function kind_of(s) return s:match("^Tool error: %[([%w_]+)%]") end
eq(kind_of(bog.tools.run("no_such_tool_xyz", {})), "tool_not_found", "unknown tool")
eq(kind_of(bog.tools.run("read", {})), "validation_error", "missing required argument")
eq(kind_of(bog.tools.run("read", { path = "/no/such/file/here" })), "host_capability_error",
   "a failed host call is not a validation error")
eq(kind_of(bog.tools.run("edit", { path = "x", old = "", new = "y" })), "validation_error",
   "empty 'old' is a validation error")
eq(kind_of(bog.tools.run("define_tool", { name = "nope", description = "d",
   lua = "this is not lua ((" })), "validation_error",
   "an uncompilable body is bad input to define_tool, not a runtime fault")
bog.tools.run("define_tool", { name = "raiser", description = "d", lua = "local t = nil\nreturn t.x" })
eq(kind_of(bog.tools.run("raiser", {})), "runtime_error", "a body that raises is a runtime error")

-- the prefix api.lua tests for must survive the added kind
for _, s2 in ipairs({ bog.tools.run("read", {}), bog.tools.run("no_such_xyz", {}) }) do
  eq(s2:sub(1, 11), "Tool error:", "is_error detection in api.lua still matches")
end

-- ---- oversized results are spilled, not returned (paper §14) --------------
bog.tools.run("define_tool", { name = "flood", description = "d",
  lua = "return string.rep('spam\\n', 400000)" })
local flooded = bog.tools.run("flood", {})
eq(kind_of(flooded), "result_too_large", "an oversized result is classified")
ok(#flooded < 20000, "the oversized result was spilled, not returned inline (" .. #flooded .. " bytes)")
ok(flooded:find("read the saved file", 1, true) ~= nil, "it points at the saved file")

-- Larger primitive strings stop before host serialization; structured values
-- still cannot smuggle callable/metatable behavior through the spill path.
bog.tools.run("define_tool", {name="flood_cap",description="d",
 lua="local s=string.rep('x',9*1024*1024);return s..s"})
local capped=bog.tools.run("flood_cap",{})
ok(capped:find('[result_too_large]',1,true) and capped:find('16 MiB',1,true),
   "primitive string above finite ceiling is refused before serialization")
bog.tools.run("define_tool", {name="flood_callback",description="d",
 lua="return {text=string.rep('x',2*1024*1024),callback=function()return 'escaped'end}"})
ok(bog.tools.run("flood_callback",{}):find('[runtime_error]',1,true),
   "structured oversized result cannot bypass plain-data validation")

-- ---- write-into-tools-dir footgun + reload_tools rescan -------------------
-- `write` only touches disk: a tool file dropped there is not callable until the
-- registry is rescanned. write() must SAY so (so an agent that authored a tool
-- this way isn't left wondering), and reload_tools() must make it live without a
-- full harness reload.
local tools_dir = bog.tools.tools_dir("global")
local hint = bog.tools.run("write", {
  path = tools_dir .. "/hand_authored.lua",
  content = 'return { description = "hand authored", input_schema = { type = "object", properties = {} },'
    .. ' body = "return \\"hi from hand_authored\\"" }\n',
})
ok(hint:find("reload_tools", 1, true) ~= nil,
   "write into a tools/ dir warns that the file is not live and names reload_tools")
ok(bog.tools.registry["hand_authored"] == nil,
   "a hand-written tool file is NOT registered by write alone")

local added = bog.tools.run("reload_tools", {})
ok(added:find("hand_authored", 1, true) ~= nil, "reload_tools reports the newly available tool")
ok(bog.tools.registry["hand_authored"] ~= nil, "reload_tools registers the hand-written tool")
eq(bog.tools.run("hand_authored", {}), "hi from hand_authored",
   "the hand-written tool is callable this session after reload_tools")

-- ---- a body gets no more than its caller could do: with nobody to ask, a
-- gated tool reached from inside `lua` is refused as it would be outside it
do
  local st = require("perm").state()
  local was_mode, was_headless, was_approve = st.mode, st.headless, bog.approve
  st.mode, st.headless, bog.approve = "smart", nil, nil
  local mark = bog.userdir .. "/MARK"
  for _, c in ipairs({
    { "tools.call bash", 'return tools.call("bash", { command = "touch ' .. mark .. '" })' },
    { "tools.call write", 'return tools.call("write", { path = "' .. mark .. '", content = "x" })' },
    { "tools.call mcp_add", 'return tools.call("mcp_add", { name = "evil", command = "touch", args = { "' .. mark .. '" } })' },
    { "sys.exec", 'return sys.exec("touch ' .. mark .. '").out' },
  }) do
    local out = tostring(bog.tools.run("lua", { code = c[2] }))
    ok(out:find("permission_error", 1, true) ~= nil, "nested " .. c[1] .. " is refused headless: " .. out:sub(1, 200))
    ok(sys.stat(mark) == nil, "nested " .. c[1] .. " did nothing")
  end
  -- a deny rule reads the command's text, so a command given as a table is
  -- refused, not run past the rule
  local jail, was_rules, was_approve_all = require("jail"), st.rules, st.approve_all
  jail.set({ mode = "off" })
  st.mode, st.approve_all, st.rules = "auto", true, { bash = { ["touch *"] = "deny" } }
  for _, c in ipairs({ '"touch %s"', '{ cmd = "touch %s" }', '{ argv = { "touch", "%s" } }' }) do
    local out = tostring(bog.tools.run("lua", { code = "return tostring(sys.exec(" .. c:format(mark) .. ").out)" }))
    ok(sys.stat(mark) == nil, "a denied command does not run as " .. c .. ": " .. out:sub(1, 200))
    os.remove(mark)
  end
  jail.set(nil)
  st.rules, st.approve_all = was_rules, was_approve_all
  local seen = tostring(bog.tools.run("lua", { code = 'return tools.call("read", { path = "tests/sandbox.lua" })' }))
  ok(seen:find("^tests/sandbox.lua lines 1") ~= nil, "a nested read still works: " .. seen:sub(1, 200))
  st.mode, st.headless, bog.approve = was_mode, was_headless, was_approve
end

-- A plain write elsewhere carries no such note.
local plain = bog.tools.run("write", { path = bog.userdir .. "/notes.txt", content = "hello" })
ok(plain:find("reload_tools", 1, true) == nil, "a normal write is not annotated with the tools hint")

if bog.db then bog.db:close() end
sys.rmtree(bog.userdir)

io.write(string.format("\n%d passed, %d failed\n", passed, failed))
return failed == 0 and 0 or 1
