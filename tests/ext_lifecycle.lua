-- tests/ext_lifecycle.lua -- extension lifecycle (lua/ext.lua, BBONE-185).
--
-- Before this, an extension's init registered tools, event handlers and
-- routes with no owner, so nothing could take them back: unloading or
-- reloading one left its handlers firing. Checks:
--   * what an init registers (tool, event handler, route, mode, flag, a late
--     ctx.own disposer) is recorded against it, and unload removes all of it
--   * a registration that replaced an existing one is restored on unload
--   * reload re-registers exactly once; 100 reloads leak nothing
--   * a reload whose new code raises keeps the previous version live
--   * an init that raises half way leaves nothing behind
--   * `boggart --safe` / BOGGART_SAFE=1 loads no extensions, no overlay
--     modules and no lua/events files, and doctor says safe mode is on
--   * doctor names a stale overlay (copied from a built-in that has changed)
--     with its path, and `boggart init` records the base it copied from
-- Run: BOGGART_TEST_BIN=$PWD/build/boggart boggart --eval tests/ext_lifecycle.lua
local fails = 0
local function ck(ok, msg) if not ok then fails = fails + 1; io.write("  FAIL: ", msg, "\n") end end
local function eq(a, b, msg) ck(a == b, string.format("%s (got %s, want %s)", msg, tostring(a), tostring(b))) end

local ext = require("ext")
local tools = require("tools")
local events = require("events")
local control = require("control")
local modes = require("modes")

local root = os.tmpname(); os.remove(root)
sys.mkdir_p(root)
local function write(path, s) local o = assert(io.open(path, "wb")); o:write(s); o:close() end

local function count_handlers(pattern)
  local n = 0
  for _, h in ipairs(events.list()) do if h.pattern == pattern then n = n + 1 end end
  return n
end
local function count_routes(pat)
  local n = 0
  for _, r in ipairs(control.routes) do if r.pattern == "^" .. pat .. "$" then n = n + 1 end end
  return n
end

-- An extension that registers one of everything, replaces a tool that was
-- already there, and owns a disposer for something registered "later".
local GOOD = [[
return {
  version = "%s",
  init = function(bog, ctx)
    bog.tools.register("lc_tool", { description = "lifecycle probe %s", run = function() return "%s" end })
    bog.tools.register("lc_existing", { description = "replaced", run = function() return "ext" end })
    bog.events.on("lc:ping", function() rawset(_G, "LC_PINGS", (rawget(_G, "LC_PINGS") or 0) + 1) end,
                  { desc = "lifecycle probe" })
    require("control").route("GET", "/lc%%-probe", function() return 200, "ok" end, "probe")
    bog.modes.register("lcmode", { help = "probe", run = function() return 0 end })
    bog.flags.declare{ name = "lc-flag", help = "probe" }
    ctx.own(function() rawset(_G, "LC_DISPOSED", (rawget(_G, "LC_DISPOSED") or 0) + 1) end, "late")
    rawset(_G, "LC_GEN", ctx.generation)
  end,
}
]]
local path = root .. "/lc_ext.lua"
write(path, GOOD:format("1", "v1", "v1"))

local prior = { description = "core", run = function() return "core" end }
tools.register("lc_existing", prior)
local h0, r0 = count_handlers("lc:ping"), count_routes("/lc%-probe")

local recs = ext.load(bog, { mode = "eval", env = function(k) if k == "BOGGART_EXTENSIONS" then return path end end })
eq(recs[1] and recs[1].ok, true, "the probe extension loads [" .. tostring(recs[1] and recs[1].error) .. "]")
ck(tools.registry.lc_tool ~= nil, "its tool is registered")
eq(count_handlers("lc:ping"), h0 + 1, "its event handler is registered once")
eq(count_routes("/lc%-probe"), r0 + 1, "its route is registered once")
ck(modes.get("lcmode") ~= nil and modes.flags.declared()["lc-flag"] ~= nil, "its mode and flag are registered")
eq(tools.registry.lc_existing.run(), "ext", "it replaced the existing tool")
local kinds = {}
for _, it in ipairs(ext.owned(path) or {}) do kinds[it.kind] = (kinds[it.kind] or 0) + 1 end
eq(string.format("%d %d %d %d %d %d", kinds.tool or 0, kinds.event or 0, kinds.route or 0,
     kinds.mode or 0, kinds.flag or 0, kinds.own or 0), "2 1 1 1 1 1",
   "ownership: 2 tools, 1 handler, 1 route, 1 mode, 1 flag, 1 disposer")
ck((ext.summary(path) or ""):find("2 tools, 1 event handler, 1 route", 1, true), "summary for doctor: " .. tostring(ext.summary(path)))
rawset(_G, "LC_PINGS", 0)
events.emit("lc:ping")
eq(rawget(_G, "LC_PINGS"), 1, "the handler fires while loaded")

-- unload: everything goes, the replaced tool comes back, the disposer runs
local ok, err = ext.unload(path, bog)
eq(ok, true, "unload succeeds [" .. tostring(err) .. "]")
eq(tools.registry.lc_tool, nil, "unload removes its tool")
eq(tools.registry.lc_existing, prior, "unload restores the tool it replaced")
eq(count_handlers("lc:ping"), h0, "unload removes its event handler")
eq(count_routes("/lc%-probe"), r0, "unload removes its route")
ck(modes.get("lcmode") == nil and modes.flags.declared()["lc-flag"] == nil, "unload removes its mode and flag")
eq(rawget(_G, "LC_DISPOSED"), 1, "unload runs the disposer it owned")
rawset(_G, "LC_PINGS", 0)
events.emit("lc:ping")
eq(rawget(_G, "LC_PINGS"), 0, "no leaked handler fires after unload")
eq(ext.unload(path, bog), false, "unloading twice is refused, not a crash")

-- reload x100: one of each, every time
ext.load(bog, { mode = "eval", env = function(k) if k == "BOGGART_EXTENSIONS" then return path end end })
local ntools = 0
for _ in pairs(tools.registry) do ntools = ntools + 1 end
local nhandlers, nroutes = #events.list(), #control.routes
for _ = 1, 100 do
  local rok, rerr = ext.reload(path, bog)
  if not rok then ck(false, "reload failed: " .. tostring(rerr)); break end
end
local ntools2 = 0
for _ in pairs(tools.registry) do ntools2 = ntools2 + 1 end
eq(ntools2, ntools, "100 reloads leak no tools")
eq(#events.list(), nhandlers, "100 reloads leak no event handlers")
eq(#control.routes, nroutes, "100 reloads leak no routes")
eq(count_handlers("lc:ping"), h0 + 1, "after reloads the handler is registered exactly once")
rawset(_G, "LC_PINGS", 0)
events.emit("lc:ping")
eq(rawget(_G, "LC_PINGS"), 1, "and fires exactly once")
ck((rawget(_G, "LC_GEN") or 0) > 1, "each load is a new generation")

-- a reload that picks up an edit
write(path, GOOD:format("2", "v2", "v2"))
ok = ext.reload(path, bog)
eq(ok and tools.registry.lc_tool.run(), "v2", "reload picks up the edited file")

-- a broken edit: the previous version stays live
write(path, "return { init = function(bog) bog.tools.register('lc_half', {run=function() end}); error('broken on purpose') end }")
ok, err = ext.reload(path, bog)
eq(ok, false, "a reload whose init raises reports failure")
ck(tostring(err):find("kept the previous version", 1, true), "and says the old one was kept: " .. tostring(err))
eq(tools.registry.lc_tool and tools.registry.lc_tool.run(), "v2", "the previous version's tool is still live")
eq(tools.registry.lc_half, nil, "the failed init's partial registration was taken back")
eq(count_handlers("lc:ping"), h0 + 1, "the previous version's handler is live once")
ext.unload(path, bog)
eq(count_handlers("lc:ping"), h0, "the retained version unloads cleanly too")
eq(tools.registry.lc_existing, prior, "and restores the replaced tool")
tools.registry.lc_existing = nil

-- ---- safe mode and stale overlays, on the real binary --------------------------
local bin = os.getenv("BOGGART_TEST_BIN")
if not (bin and bin ~= "" and package.config:sub(1, 1) == "/") then
  io.write("ext_lifecycle: end-to-end part skipped (needs BOGGART_TEST_BIN and a POSIX shell)\n")
else
  local cwd = io.popen("pwd"):read("l")
  local n = 0
  local function home()
    n = n + 1
    local h = root .. "/h" .. n
    sys.mkdir_p(h .. "/lua/ext"); sys.mkdir_p(h .. "/lua/events")
    sys.chmod(h, 0x1C0)
    return h
  end
  local function run(h, envs, args)
    local p = io.popen(string.format("cd %q && env -u BOGGART_EXTENSIONS -u BOGGART_NO_EXTENSIONS -u BOGGART_SAFE BOGGART_HOME=%q %s %q %s 2>&1; echo \"EXIT=$?\"",
      cwd, h, envs or "", bin, args), "r")
    local out = p:read("a"); p:close()
    return out, tonumber(out:match("EXIT=(%d+)%s*$"))
  end
  local probe = root .. "/probe.lua"
  write(probe, [[
io.write("SAFE=", tostring(bog.safe_mode), "\n")
io.write("EXT=", tostring(rawget(_G, "LC_EXT_LOADED")), "\n")
io.write("OVERLAY=", tostring(rawget(_G, "LC_OVERLAY_LOADED")), "\n")
io.write("EVENTS=", tostring(rawget(_G, "LC_EVENTS_FILE")), "\n")
pcall(require, "lc_overlay_mod")
io.write("OVERLAY=", tostring(rawget(_G, "LC_OVERLAY_LOADED")), "\n")
return 0
]])
  local h = home()
  write(h .. "/lua/lc_ext_mod.lua", "rawset(_G, 'LC_EXT_LOADED', true); return function() end")
  write(h .. "/lua/lc_overlay_mod.lua", "rawset(_G, 'LC_OVERLAY_LOADED', true); return {}")
  write(h .. "/lua/events/lc.lua", "rawset(_G, 'LC_EVENTS_FILE', true)")

  local out, code = run(h, "BOGGART_EXTENSIONS=lc_ext_mod", "--eval " .. probe)
  eq(code, 0, "normal run exits 0 [" .. out .. "]")
  ck(out:find("EXT=true\n", 1, true) and out:find("EVENTS=true\n", 1, true)
     and out:find("OVERLAY=true\n", 1, true), "without safe mode the extension, events file and overlay load [" .. out .. "]")

  out, code = run(h, "BOGGART_EXTENSIONS=lc_ext_mod", "--eval " .. probe .. " --safe")
  eq(code, 0, "--safe run exits 0 [" .. out .. "]")
  ck(out:find("SAFE=true\n", 1, true), "--safe sets bog.safe_mode [" .. out .. "]")
  ck(out:find("EXT=nil\n", 1, true), "--safe loads no extensions [" .. out .. "]")
  ck(out:find("EVENTS=nil\n", 1, true), "--safe loads no lua/events files [" .. out .. "]")
  ck(not out:find("OVERLAY=true", 1, true), "--safe does not put the overlay on the module path [" .. out .. "]")

  out = run(h, "BOGGART_SAFE=1 BOGGART_EXTENSIONS=lc_ext_mod", "--eval " .. probe)
  ck(out:find("SAFE=true\n", 1, true) and out:find("EXT=nil\n", 1, true), "BOGGART_SAFE=1 does the same [" .. out .. "]")

  out = run(h, "", "doctor --safe")
  ck(out:find("safe mode%s+ON"), "doctor reports safe mode [" .. out .. "]")
  ck(out:find("disabled by safe mode", 1, true), "doctor's extensions section says why none loaded")
  -- before the verb too: it was taken for a prompt reading "doctor" (the
  -- endpoint is a closed port, in case it is one again)
  out, code = run(h, "ANTHROPIC_BASE_URL=http://127.0.0.1:9", "--safe doctor")
  ck(out:find("safe mode%s+ON"), "--safe before the verb runs the verb in safe mode [" .. out .. "]")
  out, code = run(h, "ANTHROPIC_BASE_URL=http://127.0.0.1:9", "--safe test --help")
  -- without extensions both times: a build with some lists their commands too
  local plain = run(h, "BOGGART_SAFE=1", "test --help")
  ck(code == 0 and out == plain, "--safe test --help is test's own help [" .. out .. "]")
  out = run(h, "", "doctor")
  ck(not out:find("safe mode%s+ON"), "doctor does not report safe mode when it is off")

  -- stale overlay: a copy recorded against a built-in that has since changed
  h = home()
  local json_src = boggart.embedded("json")
  local b64_src = boggart.embedded("b64")
  write(h .. "/lua/json.lua", json_src .. "\n-- edited\n")
  write(h .. "/lua/b64.lua", b64_src .. "\n-- edited\n")
  local hc = require("hash_c")
  -- grapheme: a copy of an older built-in that nobody edited
  local old = "return { OLD_COPY = true }\n"
  write(h .. "/lua/grapheme.lua", old)
  write(h .. "/lua/.overlay-base.json", require("json").encode({ modules = {
    json = { sha256 = string.rep("0", 64), core = "0.0.1-old" },
    b64 = { sha256 = hc.sha256(b64_src), core = tostring(bog.version) },
    grapheme = { sha256 = hc.sha256(old), core = "0.0.1-old" },
  } }))
  out = run(h, "", "doctor")
  ck(out:find("stale overlay " .. h .. "/lua/json.lua", 1, true), "doctor flags the stale overlay with its path [" .. out .. "]")
  ck(out:find("from core 0.0.1-old", 1, true), "and the core it was copied from")
  ck(not out:find("stale overlay " .. h .. "/lua/b64.lua", 1, true), "an overlay of an unchanged built-in is not stale")
  ck(not out:find("grapheme", 1, true), "nor is an old copy nobody edited, which is not used")
  write(probe, "io.write('OLD=', tostring(require('grapheme').OLD_COPY), '\\n') return 0")
  out = run(h, "", "--eval " .. probe)
  ck(out:find("OLD=nil", 1, true), "after an upgrade an unedited copy does not hold back the built-in [" .. out .. "]")
  write(h .. "/lua/grapheme.lua", old .. "-- edited\n")
  out = run(h, "", "--eval " .. probe)
  ck(out:find("OLD=true", 1, true), "edited, it is used [" .. out .. "]")

  -- init records its base; a fresh init has nothing stale
  h = home()
  out, code = run(h, "", "init")
  eq(code, 0, "init exits 0")
  local base = require("lifecycle").read_overlay_base(h .. "/lua")
  ck(base and base.modules.json and base.modules.json.sha256 == hc.sha256(json_src),
     "init records each module's built-in hash in " .. require("lifecycle").OVERLAY_BASE)
  out = run(h, "", "doctor")
  ck(not out:find("stale overlay", 1, true), "a fresh init has no stale overlays [" .. out:sub(1, 400) .. "]")
  ck(not out:find("overridden by files", 1, true), "and overrides nothing")

  -- init changes nothing until a copy is edited: a built-in skill keeps its
  -- tools, and a start says nothing, in safe mode too
  write(probe, [[
local S = require("skills")
io.write("SELFMOD=", tostring(S.is_builtin("selfmod")), " ", tostring(bog.tools.registry.skill__selfmod__word_count ~= nil), "\n")
return 0
]])
  for _, args in ipairs{ "", " --safe" } do
    out = run(h, "", "--eval " .. probe .. args)
    ck(out:find("^SELFMOD=true true\nEXIT=0"), "after init a start" .. args .. " is as before it [" .. out .. "]")
  end
  -- an edited module is the one everything gets, the global `json` too
  write(h .. "/lua/json.lua", (boggart.embedded("json"):gsub("return json%s*$", "json.EDITED = true\nreturn json\n")))
  write(probe, "io.write('JSON=', tostring(json.EDITED), ' ', tostring(require('json').EDITED), '\\n') return 0")
  out = run(h, "", "--eval " .. probe)
  ck(out:find("JSON=true true", 1, true), "an edited copy is used from the start [" .. out .. "]")
  write(h .. "/lua/json.lua", boggart.embedded("json"))
  write(probe, [[
local S = require("skills")
io.write("SELFMOD=", tostring(S.is_builtin("selfmod")), " ", tostring(bog.tools.registry.skill__selfmod__word_count ~= nil), "\n")
return 0
]])
  local skill = h .. "/lua/skills/selfmod.lua"
  local text = boggart.embedded("skills/selfmod")
  write(skill, text .. "\n-- edited\n")
  out = run(h, "", "--eval " .. probe)
  ck(out:find("SELFMOD=false false\n", 1, true) and out:find("only allowed in a builtin skill", 1, true),
     "an edited copy is not a built-in skill, so its run functions are refused [" .. out .. "]")
  out = run(h, "", "--eval " .. probe .. " --safe")
  ck(out:find("^SELFMOD=true true\nEXIT=0"), "safe mode uses the built-in one [" .. out .. "]")

  -- the modules README names as fixed, and the data file: init leaves them out,
  -- and doctor says that one put there has no effect
  local fixed = { "boot", "ext", "models.json", "strict", "work" }
  for _, name in ipairs(boggart.embedded_names()) do
    if not require("lifecycle").fixed(name) then ck(sys.stat(h .. "/lua/" .. name .. ".lua") == "file", "init wrote " .. name) end
  end
  for _, name in ipairs(fixed) do
    ck(require("lifecycle").fixed(name) and not sys.stat(h .. "/lua/" .. name .. ".lua"), "init did not write " .. name)
  end
  out = run(h, "", "doctor")
  ck(not out:find("has no effect", 1, true), "doctor has nothing to say of them")
  write(h .. "/lua/boot.lua", "error('never run')")
  write(h .. "/lua/work.lua", boggart.embedded("work"))
  out, code = run(h, "", "doctor")
  ck(out:find("has no effect", 1, true) and out:find(h .. "/lua/boot.lua", 1, true) and out:find(h .. "/lua/work.lua", 1, true),
     "doctor names an override that is never read [" .. out:sub(1, 400) .. "]")
  out = run(h, "", "--reset boot")
  ck(not sys.stat(h .. "/lua/boot.lua"), "and --reset drops it")
end

if fails == 0 then
  io.write("ok  ext_lifecycle: owned registrations, unload/reload, safe mode, stale overlays\n")
else
  io.write(string.format("FAIL ext_lifecycle: %d check(s) failed\n", fails))
  os.exit(1)
end
