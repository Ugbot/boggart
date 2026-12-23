-- The extensions a build names (-DBOGGART_DEFAULT_EXTENSIONS) are the app's
-- too: the list reaches Lua, and lua/ext.lua tried each one at boot. Runs
-- inside Studio (BOGGART_STUDIO_SCRIPT, SDL's dummy driver).
local ok, err = pcall(function()
  local want = assert(os.getenv("BUILD_EXTENSIONS"), "BUILD_EXTENSIONS is not set")
  assert(bog and bog.mode == "embedded", "the harness did not boot")
  assert(boggart.default_extensions == want,
    "boggart.default_extensions is " .. tostring(boggart.default_extensions) .. ", the build's list is '" .. want .. "'")
  if os.getenv("BOGGART_DEFAULT_EXTENSIONS") or os.getenv("BOGGART_NO_EXTENSIONS") or os.getenv("BOGGART_SAFE") then return end
  local got = {}
  for _, r in ipairs(bog.extensions or {}) do got[r.name] = r end
  for name in want:gmatch("[^,]+") do
    local r = assert(got[name], name .. " was not loaded")
    assert(r.ok, name .. " failed: " .. tostring(r.error or r.err))
  end
end)
if not ok then io.stderr:write(tostring(err), "\n"); os.exit(1) end
os.exit(0)
