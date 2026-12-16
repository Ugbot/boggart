-- extra_probe.lua -- fixture for the BOGGART_EXTRA_TESTS hook (docs/extending.md).
-- Registered only when a build points BOGGART_EXTRA_TESTS at this directory.
-- When BOGGART_EXTRA_LUA_PATH also names ./lib, the helper module resolves
-- through package.path and the probe says so.
local found = package.searchpath("extra_probe_lib", package.path)
if found then
  local lib = require("extra_probe_lib")
  assert(lib.ok == true, "extra_probe_lib did not load")
  print("extra_probe_lib loaded")
end
print("ok")
os.exit(0)
