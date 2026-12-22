-- tests/extra_c_module.lua -- out-of-tree C modules (BBONE-70).
--
-- Run by boggart-extra-test: boggart_core linked with a module table generated
-- from "hello=luaopen_hello" and tests/fixtures/extra_c/hello.c, which is what
-- -DBOGGART_EXTRA_SOURCES/-DBOGGART_EXTRA_MODULES produce for a packager.
-- Checks the module reaches both interpreters boggart assembles (the main
-- state through src/boggart.c, worker states through src/bogembed.c), that it
-- is preloaded rather than opened at boot, and that the default binary
-- (BOGGART_TEST_BIN) carries no extra module at all.
local fails = 0
local function ck(ok, msg) if not ok then fails = fails + 1; io.write("  FAIL: ", msg, "\n") end end
local function eq(a, b, msg) ck(a == b, string.format("%s (got %s, want %s)", msg, tostring(a), tostring(b))) end

eq(type(package.preload.hello), "function", "hello is in package.preload")
eq(package.loaded.hello, nil, "hello is not opened until required")
local ok, hello = pcall(require, "hello")
ck(ok, "require('hello') works: " .. tostring(hello))
eq(ok and hello.ping(), "pong", "require('hello').ping()")

-- Worker states are built by boggart_open_libs, the second registration path.
local w = worker.spawn([[
  local ok, m = pcall(require, "hello")
  worker.post(ok and m.ping() or ("error: " .. tostring(m)))
]])
eq(worker.recv(w, 5000), "pong", "a worker state can require hello")
worker.join(w)

local bin = os.getenv("BOGGART_TEST_BIN")
if bin and bin ~= "" then
  local probe = os.tmpname()
  local f = assert(io.open(probe, "w"))
  f:write("print(type(package.preload.hello))\n"); f:close()
  local p = io.popen(string.format("%q --eval %q 2>&1", bin, probe))
  local out = p:read("a"); p:close()
  os.remove(probe)
  eq(out:match("(%S+)%s*$"), "nil", "the default build registers no extra module")
else
  io.write("  skip: BOGGART_TEST_BIN unset, default-build check not run\n")
end

-- The default configure's table, and what it costs. A default build must carry
-- no module and next to no code for the hook: the generated file has no
-- declaration and no registration, and its compiled object is under 1 KB of
-- code and data. CMake sets these only when BOGGART_EXTRA_MODULES is empty.
local gen = os.getenv("BOGGART_EXTRA_C")
if gen and gen ~= "" then
  local f = io.open(gen, "rb")
  ck(f ~= nil, "the default module table was generated at " .. gen)
  local src = f and f:read("a") or ""
  if f then f:close() end
  ck(src:find("void boggart_open_extra_modules(lua_State *L)", 1, true) ~= nil, "it defines boggart_open_extra_modules")
  eq(select(2, src:gsub("lua_pushcfunction", "")), 0, "the default table registers nothing")
  eq(select(2, src:gsub("int [%w_]+%(lua_State %*L%);", "")), 0, "and declares no luaopen symbol")
  local obj = os.getenv("BOGGART_EXTRA_OBJ")
  local p = obj and sys.stat(obj) == "file" and io.popen(string.format("size %q 2>/dev/null", obj))
  local out = p and p:read("a") or ""
  if p then p:close() end
  -- Berkeley (Linux) and macOS `size` both put code first and data second on
  -- the last line; "others" on macOS is symbols and debug info, not image.
  local text, data = out:match("\n%s*(%d+)%s+(%d+)")
  if text then
    local bytes = tonumber(text) + tonumber(data)
    ck(bytes < 1024, string.format("the default table adds %d bytes of code and data (< 1024)", bytes))
  else
    io.write("  skip: no `size` output for ", tostring(obj), "; size check not run\n")
  end
else
  io.write("  skip: BOGGART_EXTRA_C unset (modules configured), default-table check not run\n")
end

if fails > 0 then
  io.write(string.format("extra_c_module: %d failure(s)\n", fails))
  os.exit(1)
end
print("extra_c_module: preload, require, worker state and empty default table pass")
