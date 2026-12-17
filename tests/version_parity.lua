-- version_parity.lua -- the build identity (BMUX-169, src/bogversion.h,
-- cmake/BuildIdentity.cmake).
--
--   boggart --version             "boggart <base><suffix>", the same string
--                                 boggart.version holds inside the harness
--   boggart --version --json      {version, base, core, dirty, schema_version};
--                                 schema_version is lua/store.lua's
--   boggart-studio --version      byte-for-byte what the CLI prints (when the
--                                 Studio is built: BOGGART_STUDIO_BIN)
--   boggart.build, /health, doctor carry the same identity
--
-- Run: BOGGART_TEST_BIN=$PWD/boggart boggart --eval tests/version_parity.lua
local json = require "json"
local passed, failed = 0, 0
local function ok(c, name)
  if c then passed = passed + 1 else failed = failed + 1; io.write("FAIL: ", name, "\n") end
end
local function eq(a, b, name)
  ok(a == b, name .. " (" .. tostring(a) .. " vs " .. tostring(b) .. ")")
end

local bin = os.getenv("BOGGART_TEST_BIN")
if not bin or bin == "" then
  io.write("version_parity: skipped (needs BOGGART_TEST_BIN)\n")
  os.exit(77)
end
local function run(exe, args)
  -- stdin from /dev/null: '-- --version' is a prompt, and a prompt reads
  -- stdin, so an inherited open pipe (a gate run in the background) hangs it
  local p = assert(io.popen(string.format("%q %s </dev/null 2>&1", exe, args), "r"))
  local out = p:read("a"); p:close()
  return out
end

-- the in-process identity
local b = boggart.build
ok(type(b) == "table", "boggart.build is a table")
b = b or {}
eq(b.version, boggart.version, "boggart.build.version is boggart.version")
eq(b.base .. b.suffix, boggart.version, "version = base .. suffix")
ok(type(b.dirty) == "boolean", "build.dirty is a boolean")
eq(b.schema_version, require("store").SCHEMA_VERSION, "build.schema_version is store.SCHEMA_VERSION")
if b.core then
  ok(b.core:match("^%x+$") and #b.core >= 7, "build.core is a commit SHA (" .. b.core .. ")")
  -- The default suffix names the commit; a packager may pass its own.
  if os.getenv("BOGGART_EXPECT_DEFAULT_SUFFIX") == "1" then
    eq(b.suffix, "+" .. b.core:sub(1, 7) .. (b.dirty and "-dirty" or ""), "default suffix is +<core7>[-dirty]")
  end
end

-- the CLI flag, plain and JSON
local plain = run(bin, "--version")
eq(plain, "boggart " .. boggart.version .. "\n", "--version prints the harness version")
eq(run(bin, "-V"), plain, "-V matches --version")
local raw = run(bin, "--version --json")
local okj, doc = pcall(json.decode, raw)
ok(okj and type(doc) == "table", "--version --json is one JSON object: " .. raw)
if okj and type(doc) == "table" then
  eq(doc.version, boggart.version, "json.version")
  eq(doc.base, b.base, "json.base")
  eq(doc.core == json.null and nil or doc.core, b.core, "json.core")
  eq(doc.dirty, b.dirty, "json.dirty")
  eq(doc.schema_version, require("store").SCHEMA_VERSION, "json.schema_version = store.SCHEMA_VERSION")
end
eq(run(bin, "--json --version"), raw, "flag order does not matter")
ok(not run(bin, "-- --version"):find("^boggart " .. boggart.version:gsub("%p", "%%%0") .. "\n$"),
   "--version after -- is not the flag")

-- the Studio prints exactly what the CLI prints
local studio = os.getenv("BOGGART_STUDIO_BIN")
if studio and studio ~= "" then
  eq(run(studio, "--version"), plain, "boggart-studio --version equals boggart --version")
  eq(run(studio, "--version --json"), raw, "boggart-studio --version --json equals the CLI's")
else
  io.write("note: Studio not built; studio parity not checked\n")
end

-- the control plane and doctor report it
local control = require "control"
local route
for _, r in ipairs(control.routes or {}) do
  if r.method == "GET" and r.pattern == "^/health$" then route = r end
end
ok(route ~= nil, "control has a GET /health route")
if route then
  local okh, status, body = pcall(route.fn, { method = "GET", path = "/health", headers = {} })
  local okd, doc = pcall(json.decode, okh and body or "")
  ok(okh and status == 200 and okd and type(doc) == "table" and type(doc.build) == "table"
     and doc.build.version == boggart.version and doc.build.schema_version == b.schema_version,
     "/health carries build")
end
local text = require("lifecycle").doctor()
ok(text:find("schema", 1, true) and text:find(b.core or "(unknown", 1, true), "doctor reports the build")

io.write(string.format("version_parity: %d passed, %d failed\n", passed, failed))
os.exit(failed == 0 and 0 or 1)
