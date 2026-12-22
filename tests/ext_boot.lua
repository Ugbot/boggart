-- tests/ext_boot.lua -- boot-time extension loading (lua/ext.lua).
--
-- Before lua/ext.lua nothing loaded code at boot, so an extension had to patch
-- lua/boot.lua. This checks the four sources and their rules end to end, on
-- the real binary with a private BOGGART_HOME each:
--   * a module named in BOGGART_EXTENSIONS is required once (named twice), its
--     init gets bog after wiring and before the mode is dispatched
--   * <home>/lua/ext/*.lua loads, and doctor lists it with its source
--   * a raising module is recorded ok=false, one line on stderr, boot goes on
--   * BOGGART_NO_EXTENSIONS loads nothing
--   * config.json "extensions" loads
--   * a build default (-DBOGGART_DEFAULT_EXTENSIONS) is listed as "default"
-- Needs BOGGART_TEST_BIN (set by CMake) and a POSIX shell, and says so when
-- it skips.
-- Run: BOGGART_TEST_BIN=$PWD/build/boggart boggart --eval tests/ext_boot.lua
local fails = 0
local function ck(ok, msg) if not ok then fails = fails + 1; io.write("  FAIL: ", msg, "\n") end end
local function eq(a, b, msg) ck(a == b, string.format("%s (got %s, want %s)", msg, tostring(a), tostring(b))) end

local ext = require("ext")

-- ---- sources: order, dedupe, opt-out, eval narrowing (in process) ---------------
do
  local env = { BOGGART_EXTENSIONS = "env_a, cfg_a ;env_b" }
  local function getenv(k) return env[k] end
  local list = ext.sources{ mode = "repl", env = getenv, default = "def_a,def_b",
                            config = { extensions = { "cfg_a", "def_a" } }, userdir = "/nonexistent" }
  local got = {}
  for _, e in ipairs(list) do got[#got + 1] = e.name .. ":" .. e.source end
  eq(table.concat(got, " "), "def_a:default def_b:default cfg_a:config env_a:env env_b:env",
     "sources come default, config, env in order; a name loads once, from its first source")

  local evl = ext.sources{ mode = "eval", env = getenv, default = "def_a",
                           config = { extensions = { "cfg_a" } } }
  got = {}
  for _, e in ipairs(evl) do got[#got + 1] = e.name end
  eq(table.concat(got, " "), "env_a cfg_a env_b", "eval loads only what BOGGART_EXTENSIONS names")

  env.BOGGART_NO_EXTENSIONS = "1"
  eq(#ext.sources{ mode = "repl", env = getenv, default = "def_a" }, 0, "BOGGART_NO_EXTENSIONS loads nothing")
  env.BOGGART_NO_EXTENSIONS = nil
  eq(#ext.sources{ mode = "worker", env = getenv, default = "def_a" }, 0, "a worker thread loads nothing")

  -- A build default is a source of its own, and doctor names it.
  local d = ext.sources{ mode = "repl", env = function() end, default = "ext_fixture", config = {} }
  eq(d[1] and (d[1].name .. ":" .. d[1].source), "ext_fixture:default",
     "-DBOGGART_DEFAULT_EXTENSIONS=ext_fixture is listed with source 'default'")
  eq(type(boggart.default_extensions), "string", "C exports boggart.default_extensions")

  -- BOGGART_DEFAULT_EXTENSIONS, even empty, replaces the baked list, so a
  -- suite can test the bare core inside a build that ships defaults.
  local saved = boggart.default_extensions
  boggart.default_extensions = "baked_a"
  local function envd(v) return function(k) if k == "BOGGART_DEFAULT_EXTENSIONS" then return v end end end
  local b = ext.sources{ mode = "repl", env = envd(nil), config = {} }
  eq(b[1] and b[1].name, "baked_a", "the baked list loads when the env var is unset")
  eq(#ext.sources{ mode = "repl", env = envd(""), config = {} }, 0, "an empty BOGGART_DEFAULT_EXTENSIONS loads no defaults")
  local o = ext.sources{ mode = "repl", env = envd("other_a"), config = {} }
  eq(o[1] and (o[1].name .. ":" .. o[1].source), "other_a:default", "BOGGART_DEFAULT_EXTENSIONS replaces the baked list")
  boggart.default_extensions = saved
end

-- ---- end to end --------------------------------------------------------------
local bin = os.getenv("BOGGART_TEST_BIN")
if not (bin and bin ~= "" and package.config:sub(1, 1) == "/") then
  io.write("ext_boot: end-to-end part skipped (needs BOGGART_TEST_BIN and a POSIX shell)\n")
else
  local cwd = io.popen("pwd"):read("l")
  local fx = cwd .. "/tests/fixtures/ext"
  local root = os.tmpname(); os.remove(root)
  local n = 0
  local function home()
    n = n + 1
    local h = root .. "/h" .. n
    sys.mkdir_p(h .. "/lua/ext")
    sys.chmod(h, 0x1C0)
    return h
  end
  local function copy(src, dst)
    local f = assert(io.open(src, "rb")); local s = f:read("a"); f:close()
    local o = assert(io.open(dst, "wb")); o:write(s); o:close()
  end
  local function write(path, s) local o = assert(io.open(path, "wb")); o:write(s); o:close() end
  local function run(h, envs, args)
    local p = io.popen(string.format("cd %q && env -u BOGGART_EXTENSIONS -u BOGGART_NO_EXTENSIONS BOGGART_DEFAULT_EXTENSIONS= BOGGART_HOME=%q %s %q %s 2>&1; echo \"EXIT=$?\"",
      cwd, h, envs or "", bin, args), "r")
    local out = p:read("a"); p:close()
    return out, tonumber(out:match("EXIT=(%d+)%s*$"))
  end

  -- An eval script that reports what the env extension saw.
  local probe_script = root .. "/probe.lua"
  sys.mkdir_p(root)
  write(probe_script, [[
local recs = {}
for _, e in ipairs(bog.extensions or {}) do
  recs[#recs + 1] = e.name .. ":" .. e.source .. ":" .. tostring(e.ok)
end
io.write("RECS=", table.concat(recs, " "), "\n")
io.write("LOADS=", tostring(rawget(_G, "EXT_PROBE_LOADS")), "\n")
io.write("INITS=", tostring(rawget(_G, "EXT_PROBE_INITS")), "\n")
io.write("INITMODE=", tostring(rawget(_G, "EXT_PROBE_MODE")), "\n")
io.write("TOOLS=", tostring(rawget(_G, "EXT_PROBE_HAS_TOOLS")), "\n")
return 0
]])

  -- env, named twice (module form and again): required once, init before dispatch
  local h = home()
  copy(fx .. "/probe_ext.lua", h .. "/lua/probe_ext.lua")
  local out, code = run(h, "BOGGART_EXTENSIONS=probe_ext,probe_ext", "--eval " .. probe_script)
  eq(code, 0, "eval with an env extension exits 0 [" .. out .. "]")
  ck(out:find("RECS=probe_ext:env:true\n", 1, true), "the env extension is recorded once, ok [" .. out .. "]")
  ck(out:find("LOADS=1\n", 1, true) and out:find("INITS=1\n", 1, true), "required and initialised once")
  ck(out:find("INITMODE=eval\n", 1, true), "init ran before the eval script was dispatched")
  ck(out:find("TOOLS=true\n", 1, true), "init ran after the harness was wired (bog.tools present)")

  -- a file path in BOGGART_EXTENSIONS loads too; eval ignores the ext dir
  h = home()
  copy(fx .. "/probe_ext.lua", h .. "/lua/ext/probe_ext.lua")
  out, code = run(h, "BOGGART_EXTENSIONS=" .. fx .. "/bad_ext.lua", "--eval " .. probe_script)
  eq(code, 0, "a raising extension does not stop boot [" .. out .. "]")
  ck(out:find("RECS=" .. fx .. "/bad_ext.lua:env:false\n", 1, true), "the raising extension is recorded ok=false")
  ck(out:find("boggart: extension " .. fx .. "/bad_ext.lua (env) failed: ", 1, true)
     and out:find("bad_ext exploded on purpose", 1, true), "its failure is one line on stderr")
  ck(out:find("LOADS=nil\n", 1, true), "a test run does not load <home>/lua/ext")

  -- opt-out
  h = home()
  copy(fx .. "/probe_ext.lua", h .. "/lua/probe_ext.lua")
  out, code = run(h, "BOGGART_NO_EXTENSIONS=1 BOGGART_EXTENSIONS=probe_ext", "--eval " .. probe_script)
  ck(out:find("RECS=\n", 1, true) and out:find("LOADS=nil\n", 1, true), "BOGGART_NO_EXTENSIONS loads nothing [" .. out .. "]")

  -- doctor: none, then the ext dir, then config.json
  h = home()
  out = run(h, "", "doctor")
  ck(out:find("\nextensions\n  none\n", 1, true), "doctor says 'extensions: none' on a bare home [" .. out .. "]")
  copy(fx .. "/hello.lua", h .. "/lua/ext/hello.lua")
  out = run(h, "", "doctor")
  ck(out:find("ext.hello%s+loaded %(dir, [^\n]*/lua/ext/hello%.lua%)"), "doctor lists lua/ext/hello.lua as loaded from dir [" .. out .. "]")
  ck(out:find("mode%s+hello  say hello"), "doctor lists the mode it registered")
  copy(fx .. "/bad_ext.lua", h .. "/lua/bad_ext.lua")
  write(h .. "/config.json", '{"extensions": ["bad_ext"]}')
  out = run(h, "", "doctor")
  ck(out:find("bad_ext%s+FAILED %(config%): [^\n]*bad_ext exploded"), "config.json extensions load; a failure shows in doctor [" .. out .. "]")
  write(h .. "/config.json", '{"extensions": [')
  out = run(h, "", "doctor")
  ck(out:find("config.json is not a JSON object", 1, true), "a broken config.json is reported, not fatal")
end

if fails == 0 then
  io.write("ok  ext_boot: extensions load from default, config, env and <home>/lua/ext\n")
else
  io.write(string.format("FAIL ext_boot: %d check(s) failed\n", fails))
  os.exit(1)
end
