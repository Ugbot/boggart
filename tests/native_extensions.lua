-- tests/native_extensions.lua -- the native extension ABI (BRAIN-38).
--
-- Fixture plugins (tests/fixtures/native/*.c, built by CMakeLists.txt from
-- include/boggart_extension.h alone) arrive as BOGEXT_* paths:
--   OK      well-behaved, declares itself in-process safe
--   CRASHY  aborts on "crash", never returns from "hang", not in-process safe
--   MAJOR   ABI 99.0; its init aborts the process
--   MINOR   ABI 1.99 (newer than the host); its init aborts the process
-- Covers: ABI refusal before init, allocation ownership, cancellation,
-- in-process trust, policy before dispatch, and an isolated plugin crashing
-- or hanging without taking this process with it.
local fails = 0
local function ck(ok, msg) if not ok then fails = fails + 1; io.write("  FAIL: ", msg, "\n") end end
local function eq(a, b, msg) ck(a == b, string.format("%s (got %s, want %s)", msg, tostring(a), tostring(b))) end

local OK, CRASHY = os.getenv("BOGEXT_OK"), os.getenv("BOGEXT_CRASHY")
local MAJOR, MINOR = os.getenv("BOGEXT_MAJOR"), os.getenv("BOGEXT_MINOR")
assert(OK and CRASHY and MAJOR and MINOR, "run through ctest: BOGEXT_* fixture paths unset")

local uv = require("uv")
local native = require("extensions.native")

-- ---- the C module --------------------------------------------------------
eq(type(package.preload.extension_c), "function", "extension_c is preloaded")
local c = require("extension_c")
eq(c.ABI_VERSION, (c.ABI_MAJOR << 16) | c.ABI_MINOR, "ABI_VERSION packs major.minor")
do
  local ext, err, code = c.load(OK)
  eq(ext, nil, "in-process load without \"trusted\" is refused")
  eq(code, "untrusted", "  with code untrusted")
end

-- ---- ABI mismatch: refused before init ------------------------------------
-- Both mismatch fixtures abort() in init, so reaching the asserts below at
-- all means init never ran.
local abi_mismatch_rejected_before_init = false
do
  local e1, err1, code1 = native.open(MAJOR, { trusted = true })
  local e2, err2, code2 = native.open(MINOR, { trusted = true })
  eq(e1, nil, "major mismatch refused")
  eq(code1, "abi_mismatch", "  code abi_mismatch")
  ck(tostring(err1):find("99.0", 1, true), "  message names the plugin's ABI: " .. tostring(err1))
  eq(e2, nil, "newer minor refused")
  eq(code2, "abi_mismatch", "  code abi_mismatch")
  abi_mismatch_rejected_before_init = e1 == nil and e2 == nil
    and code1 == "abi_mismatch" and code2 == "abi_mismatch"
  local e3, _, code3 = native.open(MAJOR)
  eq(e3, nil, "isolated host refuses the mismatch too")
  eq(code3, "abi_mismatch", "  code abi_mismatch")
end
assert(abi_mismatch_rejected_before_init == true)

-- ---- in-process ------------------------------------------------------------
do
  local ext, err, code = native.open(CRASHY, { trusted = true })
  eq(ext, nil, "trusted is not enough without the plugin's INPROC_SAFE")
  eq(code, "untrusted", "  code untrusted")
end

local ext = assert(native.open(OK, { trusted = true }))
local info = ext:info()
eq(info.mode, "in_process", "trusted open runs in process")
eq(info.name, "fixture.ok", "descriptor name")
eq(info.version, "1.0.0", "descriptor version")
eq(info.inproc_safe, true, "declares in-process safe")
eq(info.abi, c.ABI_VERSION, "plugin ABI reported")
eq(ext:call("echo", "hi"), "hi", "echo")
eq(ext:call("upper", "abc"), "ABC", "upper")
local bin = "a\0b\255\0"
eq(ext:call("echo", bin), bin, "bytes with NULs round-trip")
eq(ext:call("echo", ""), "", "empty input")
do
  local out, err, code = ext:call("fail", "")
  eq(out, nil, "plugin error")
  eq(err, "fixture failure", "  carries the plugin's message")
  eq(code, "error", "  code error")
end
do
  local out, err, code = ext:call("nope", "")
  eq(code, "denied", "an undeclared op is refused before dispatch")
end
ext:call("log", "careful now")
ck((ext:logs()[1] or ""):find("warn: careful now", 1, true), "host->log lines are kept")
do
  local t0 = uv.hrtime()
  local out, err, code = ext:call("slow", "", { timeout_ms = 50 })
  local ms = (uv.hrtime() - t0) / 1e6
  eq(code, "cancelled", "a polling plugin sees host->cancelled at the deadline")
  ck(ms < 2000, "  and stops promptly (" .. ms .. " ms)")
end

-- Ownership: every output buffer is host->alloc'd and freed by the host.
local s = ext:stats()
eq(s.live, 0, "no host allocation outstanding after calls")
eq(s.allocs, s.frees, "every allocation freed")
do
  local out, err, code = ext:call("badbuf", "")
  eq(out, nil, "a buffer not from host->alloc is refused")
  eq(code, "refused", "  code refused")
  eq(ext:stats().refused, 1, "  counted, and not freed")
end
ext:call("leak", "")
eq(ext:stats().live, 1, "a plugin's unreturned allocation is visible")

-- One dlopen per path, counted: a second open shares it and pins it.
local ext2 = assert(native.open(OK, { trusted = true, allow = { "echo" } }))
eq(ext2:call("inits", ""), nil, "allow-list applies per handle")
eq(ext:call("inits", ""), "1", "second open did not re-run init")
eq(ext2:call("echo", "x"), "x", "second handle works")
ext:close()
eq(ext2:call("echo", "still"), "still", "closing one handle does not unload a pinned library")
do
  local out, err, code = ext:call("echo", "x")
  eq(code, "closed", "a closed handle refuses calls")
end
do
  local p = assert(native.open(OK, { trusted = true, policy = function(op, input)
    if input:find("secret", 1, true) then return false, "no secrets" end
    return true
  end }))
  local out, err, code = p:call("echo", "my secret")
  eq(code, "denied", "policy hook refuses before dispatch")
  eq(err, "no secrets", "  with its reason")
  eq(p:call("echo", "fine"), "fine", "  and allows the rest")
  p:close()
end
local modes = {}
for _, l in ipairs(native.loaded()) do modes[l.mode] = (modes[l.mode] or 0) + 1 end
eq(modes.in_process, 1, "loaded() shows the in-process plugin")
ext2:close()

-- ---- isolated ------------------------------------------------------------
local iso = assert(native.open(OK))
eq(iso:info().mode, "isolated", "isolated is the default")
eq(iso:info().name, "fixture.ok", "  descriptor arrives over the hello frame")
eq(iso:call("upper", "abc"), "ABC", "  calls work")
eq(iso:call("echo", bin), bin, "  bytes round-trip")
do
  local out, err, code = iso:call("badbuf", "")
  eq(code, "refused", "  ownership enforced in the host too")
  local st = iso:stats()
  eq(st.refused, 1, "  host counters over $stats")
  eq(st.live, 0, "  nothing outstanding")
end
do
  local out, err, code = iso:call("$stats", "")
  eq(code, "denied", "reserved $ ops cannot be called")
end
iso:close()

local cr = assert(native.open(CRASHY, { timeout_ms = 300 }))
eq(cr:call("echo", "a"), "a", "crashy plugin works isolated")
eq(cr:call("print", "b"), "b", "a plugin printing to stdout does not corrupt the protocol")
do
  local guarded = assert(native.open(CRASHY, { allow = { "echo" } }))
  local out, err, code = guarded:call("crash", "")
  eq(code, "denied", "allow-list refuses crash before it reaches the plugin")
  eq(guarded:call("echo", "alive"), "alive", "  host still alive")
  guarded:close()
end
do
  local out, err, code = cr:call("crash", "")
  eq(out, nil, "crash returns no output")
  eq(code, "crashed", "a crashing plugin is reported, not fatal: " .. tostring(err))
  local o2, e2, c2 = cr:call("echo", "x")
  eq(c2, "closed", "  and the dead handle refuses further calls")
end

-- A hang neither stalls the caller's scheduler nor outlives its deadline.
do
  local h = assert(native.open(CRASHY))
  local co = coroutine.create(function() return h:call("hang", "", { timeout_ms = 300 }) end)
  local ticks, res = 0, nil
  local t0 = uv.hrtime()
  while true do
    local r = table.pack(coroutine.resume(co))
    if coroutine.status(co) == "dead" then res = r; break end
    ticks = ticks + 1
    uv.run("once")
  end
  local ms = (uv.hrtime() - t0) / 1e6
  eq(res[1], true, "hang call returned")
  eq(res[4], "timeout", "a hung plugin times out: " .. tostring(res[3]))
  ck(ticks >= 1, "  the call yielded to the scheduler while waiting (" .. ticks .. " ticks)")
  ck(ms < 5000, "  within its deadline (" .. ms .. " ms)")
  eq(h:alive(), false, "  and its host was killed")
end

-- Every isolated host this suite started is gone.
eq(#native.loaded(), 0, "nothing left loaded")

if fails > 0 then
  io.write(fails, " failure(s)\n")
  os.exit(1)
end
print("native_extensions: ok")
