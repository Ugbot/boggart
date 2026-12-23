-- tests/ext_packs.lua -- packs: a directory of Lua with a manifest, loaded as
-- an extension (lua/ext.lua, BBONE-116 / BBONE-164).
--
-- Before this an extension was one module or one file; there was no unit that
-- carried a version, a minimum core and its own modules. There is one pack
-- format (lua/extensions/loader.lua's, BRAIN-37): an extension pack is that
-- manifest with an `entry`, and what it declares is activated by the loader.
-- Checks:
--   * "pack:<name>" is found on BOGGART_PACK_PATH, its manifest read as data,
--     its entry's init gets ctx.pack (dir, manifest, require for its own
--     modules), and the record carries the pack's version
--   * a pack directory's path loads the same way
--   * a pack that needs a newer core is refused before any of its code runs,
--     with both versions named; a manifest with code in it cannot run it
--   * a pack is unloaded and reloaded like any extension, its registrations
--     with it
--   * a pack that declares tools is installed and activated through the
--     loader (so its tools carry their pack and version), and unloading it
--     disables it again
--   * the layout before there was one (<home>/packs/<id>/pack.lua) is named
--     as such, not reported missing
--   * end to end: BOGGART_EXTENSIONS=pack:<name> loads at boot and doctor
--     lists it with its version, from a source tree or an installed version
local fails = 0
local function ck(ok, msg) if not ok then fails = fails + 1; io.write("  FAIL: ", msg, "\n") end end
local function eq(a, b, msg) ck(a == b, string.format("%s (got %s, want %s)", msg, tostring(a), tostring(b))) end

local ext = require("ext")
local tools = require("tools")

local root = os.tmpname(); os.remove(root)
local packs = root .. "/packs"
local function write(path, s) local o = assert(io.open(path, "wb")); o:write(s); o:close() end
local function pack(name, manifest, files)
  local d = packs .. "/" .. name
  sys.mkdir_p(d)
  write(d .. "/pack.lua", manifest)
  for f, body in pairs(files or {}) do write(d .. "/" .. f, body) end
  return d
end

pack("demo", [[return { format = 1, id = "demo", version = "1.2.0", host = "^1.0", core = "0.0.1",
  entry = "init", files = { "helper.lua" }, description = "a demo pack" }]], {
  ["init.lua"] = [[
return { init = function(bog, ctx)
  local helper = ctx.pack.require("helper")
  bog.tools.register("pk_demo", { description = "demo", run = function() return helper.word() end })
  rawset(_G, "PK_SEEN", { dir = ctx.pack.dir, version = ctx.pack.manifest.version })
end }
]],
  ["helper.lua"] = [[return { word = function() return "from-helper" end }]],
})
pack("future", [[return { format = 1, id = "future", version = "1.0.0", host = "^1.0", core = "999.0.0", entry = "init" }]], {
  ["init.lua"] = [[rawset(_G, "PK_FUTURE_RAN", true); return function() end]],
})
pack("sneaky", [[os.exit(7); return { format = 1, id = "sneaky", version = "1.0.0", host = "^1.0", entry = "init" }]], {
  ["init.lua"] = [[return function() end]],
})
pack("misnamed", [[return { format = 1, id = "other", version = "1.0.0", host = "^1.0", entry = "init" }]], { ["init.lua"] = "return function() end" })
-- declares a tool (activated by the loader) and has an entry of its own
pack("mixed", [[return { format = 1, id = "mixed", version = "1.0.0", host = "^1.0", entry = "init",
  tools = { pk_mixed = "mixed_tool.lua" } }]], {
  ["init.lua"] = [[return function(bog) rawset(_G, "PK_MIXED_INIT", true) end]],
  ["mixed_tool.lua"] = [[return { description = "mixed", body = "return 'mixed 1.0.0'" }]],
})

local function env_for(list)
  return function(k)
    if k == "BOGGART_EXTENSIONS" then return list end
    if k == "BOGGART_PACK_PATH" then return packs end
  end
end

-- version comparison is numeric, and ignores the build suffix
eq(ext.version_cmp("0.10.0", "0.9.1"), 1, "0.10.0 is newer than 0.9.1")
eq(ext.version_cmp("0.2.0+abc-dirty", "0.2"), 0, "a build suffix and a missing .0 do not matter")
eq(ext.version_cmp("0.2.0", "0.3.0"), -1, "0.2.0 is older than 0.3.0")

local recs = ext.load(bog, { mode = "eval", quiet = true,
  env = env_for("pack:demo,pack:future,pack:sneaky,pack:misnamed,pack:absent") })
local by = {}
for _, r in ipairs(recs) do by[r.name] = r end
eq(by["pack:demo"] and by["pack:demo"].ok, true, "pack:demo loads [" .. tostring(by["pack:demo"] and by["pack:demo"].error) .. "]")
eq(by["pack:demo"].version, "1.2.0", "its record carries the manifest's version")
eq(by["pack:demo"].pack, "demo", "and is marked as a pack")
eq(by["pack:demo"].path, packs .. "/demo", "and names its directory")
eq(tools.registry.pk_demo and tools.registry.pk_demo.run(), "from-helper", "its init used its own module through ctx.pack.require")
local seen = rawget(_G, "PK_SEEN") or {}
eq(seen.dir, packs .. "/demo", "ctx.pack.dir")
eq(seen.version, "1.2.0", "ctx.pack.manifest")

eq(by["pack:future"].ok, false, "a pack needing a newer core is refused")
ck(tostring(by["pack:future"].error):find("needs core 999.0.0 or newer; this is", 1, true),
   "and says which core it needs: " .. tostring(by["pack:future"].error))
eq(rawget(_G, "PK_FUTURE_RAN"), nil, "none of the refused pack's code ran")
eq(by["pack:sneaky"].ok, false, "a manifest that runs code is refused (it has no globals)")
eq(by["pack:misnamed"].ok, false, "a manifest whose name is not its directory's is refused")
ck(tostring(by["pack:absent"].error):find("no pack 'absent' in " .. packs, 1, true),
   "a missing pack names where it looked: " .. tostring(by["pack:absent"].error))

-- lifecycle: a pack unloads and reloads like any extension
local owned = ext.owned("pack:demo") or {}
eq(#owned, 1, "the pack owns the tool its init registered")
eq(ext.unload("pack:demo", bog), true, "the pack unloads")
eq(tools.registry.pk_demo, nil, "and its tool goes with it")
ext.load(bog, { mode = "eval", quiet = true, env = env_for("pack:demo") })
write(packs .. "/demo/helper.lua", [[return { word = function() return "edited" end }]])
eq(ext.reload("pack:demo", bog), true, "the pack reloads")
eq(tools.registry.pk_demo and tools.registry.pk_demo.run(), "edited", "a reload reads the pack's own modules again")
ext.unload("pack:demo", bog)

-- a pack that declares tools: one loader, so they are the loader's
do
  local loader = require("extensions.loader")
  local r = ext.load(bog, { mode = "eval", quiet = true, env = env_for("pack:mixed") })[1]
  eq(r and r.ok, true, "a pack declaring tools loads as an extension [" .. tostring(r and r.error) .. "]")
  eq(loader.active().mixed, "1.0.0", "its declared parts are activated by the pack loader")
  local d = tools.registry.pk_mixed
  eq(d and d.pack and d.pack.version, "1.0.0", "its tool carries the pack and version, like any pack tool")
  eq(sys.stat(bog.userdir .. "/packs/mixed/1.0.0/pack.lua"), "file", "it was installed in the one layout, <home>/packs/<id>/<version>")
  eq(rawget(_G, "PK_MIXED_INIT"), true, "and its entry ran")
  eq(ext.unload("pack:mixed", bog), true, "it unloads")
  eq(loader.active().mixed, nil, "unloading disables the pack it activated")
  eq(tools.registry.pk_mixed, nil, "and its tool goes")
end

-- the old layout is named, not reported missing
do
  local h = bog.userdir .. "/packs/legacy"
  sys.mkdir_p(h)
  write(h .. "/pack.lua", [[return { name = "legacy", version = "1.0.0" }]])
  local r = ext.load(bog, { mode = "eval", quiet = true, env = env_for("pack:legacy") })[1]
  eq(r and r.ok, false, "a pack in the old layout is refused")
  ck(tostring(r and r.error):find("old layout", 1, true), "and says it is the old layout: " .. tostring(r and r.error))
  sys.rmtree(h)
end

-- by directory path
recs = ext.load(bog, { mode = "eval", quiet = true, env = env_for(packs .. "/demo") })
eq(recs[1] and recs[1].ok, true, "a pack directory's path loads [" .. tostring(recs[1] and recs[1].error) .. "]")
eq(recs[1] and recs[1].pack, "demo", "as the pack")
ext.unload(packs .. "/demo", bog)

-- ---- end to end ----------------------------------------------------------------
local bin = os.getenv("BOGGART_TEST_BIN")
if not (bin and bin ~= "" and package.config:sub(1, 1) == "/") then
  io.write("ext_packs: end-to-end part skipped (needs BOGGART_TEST_BIN and a POSIX shell)\n")
else
  local cwd = io.popen("pwd"):read("l")
  local h = root .. "/home"
  sys.mkdir_p(h); sys.chmod(h, 0x1C0)
  local function run(envs, args)
    local p = io.popen(string.format("cd %q && env -u BOGGART_NO_EXTENSIONS -u BOGGART_SAFE BOGGART_HOME=%q %s %q %s 2>&1; echo \"EXIT=$?\"",
      cwd, h, envs, bin, args), "r")
    local out = p:read("a"); p:close()
    return out
  end
  local out = run(string.format("BOGGART_PACK_PATH=%q BOGGART_EXTENSIONS=pack:demo,pack:future", packs), "doctor")
  ck(out:find("pack:demo%s+loaded pack demo 1%.2%.0 %(env, " .. packs:gsub("%p", "%%%0") .. "/demo%): 1 tool"),
     "doctor lists the pack, its version and what it owns [" .. out .. "]")
  ck(out:find("pack:future%s+FAILED %(env%): pack future 1.0.0 needs core 999.0.0"),
     "doctor shows why an incompatible pack was refused")
  -- an installed version, <BOGGART_HOME>/packs/<id>/<version>, is found
  -- without BOGGART_PACK_PATH
  sys.mkdir_p(h .. "/packs/demo")
  os.rename(packs .. "/demo", h .. "/packs/demo/1.2.0")
  out = run("BOGGART_EXTENSIONS=pack:demo", "doctor")
  -- its entry runs with the host's authority, so it waits for a blessing (BTEAM-19)
  ck(out:find("pack:demo%s+FAILED") and out:find("bless it: boggart pack review demo", 1, true),
    "an installed, unsigned pack's entry does not run unblessed [" .. out .. "]")
  out = run("", "pack review demo")
  local token = out:match("%-%-reviewed (%x+)")
  out = run("", "pack bless demo --reviewed " .. tostring(token))
  ck(out:find("blessed demo@1.2.0", 1, true), "it is blessed from a shell, after its review [" .. out .. "]")
  out = run("BOGGART_EXTENSIONS=pack:demo", "doctor")
  ck(out:find("pack:demo%s+loaded pack demo 1%.2%.0"), "an installed pack version is found [" .. out .. "]")
end

if fails == 0 then
  io.write("ok  ext_packs: pack manifests, core compatibility, pack lifecycle\n")
else
  io.write(string.format("FAIL ext_packs: %d check(s) failed\n", fails))
  os.exit(1)
end
