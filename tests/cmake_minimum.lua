-- tests/cmake_minimum.lua -- the declared CMake minimum covers what the build
-- uses (BTEST-32).
--
-- A minimum below the newest feature in use lets an older CMake start
-- configuring, download half the dependencies and then stop on an unknown
-- keyword deep in a FetchContent call. With the minimum right, that CMake
-- stops on the first line with "CMake 3.24 or higher is required".
--
-- Checked here, over CMakeLists.txt and cmake/*.cmake (vendored projects keep
-- their own minimums):
--   * every keyword in FEATURES that appears is no newer than the minimum;
--   * cmake_minimum_required is the first command, before project(), so the
--     version check runs before anything else does.
-- Run: boggart --eval tests/cmake_minimum.lua
local passed, failed = 0, 0
local function ok(cond, name)
  if cond then passed = passed + 1
  else failed = failed + 1; io.write("FAIL: ", name, "\n") end
end

-- keyword (plain text) -> the CMake version that introduced it.
local FEATURES = {
  { "DOWNLOAD_EXTRACT_TIMESTAMP", 3, 24 },
  { "$<LINK_LIBRARY:", 3, 24 },
  { "$<LINK_GROUP:", 3, 24 },
  { "FIND_PACKAGE_ARGS", 3, 24 },
  { "OVERRIDE_FIND_PACKAGE", 3, 24 },
  { "COMPILE_WARNING_AS_ERROR", 3, 24 },
  { "$<PATH:", 3, 24 },
  { "cmake_path(", 3, 20 },
  { "block(", 3, 25 },
  { "$<LIST:", 3, 27 },
}

local function read(path)
  local f = io.open(path, "rb")
  if not f then return nil end
  local s = f:read("a")
  f:close()
  return s
end

-- Text without # comments, so a feature named in a comment does not count.
local function code_of(s)
  local out = {}
  for line in (s .. "\n"):gmatch("([^\n]*)\n") do
    out[#out + 1] = (line:gsub("#.*$", ""))
  end
  return table.concat(out, "\n")
end

local top = assert(read("CMakeLists.txt"), "run from the source root")
local files = { { "CMakeLists.txt", top } }
for _, name in ipairs(sys.listdir and sys.listdir("cmake") or {}) do
  if type(name) == "table" then name = name.name end
  if type(name) == "string" and name:match("%.cmake$") then
    files[#files + 1] = { "cmake/" .. name, read("cmake/" .. name) or "" }
  end
end
ok(#files >= 2, "cmake/*.cmake modules are scanned too")

local top_code = code_of(top)
local maj, min = top_code:match("cmake_minimum_required%s*%(%s*VERSION%s+(%d+)%.(%d+)")
maj, min = tonumber(maj), tonumber(min)
ok(maj ~= nil, "CMakeLists.txt declares cmake_minimum_required(VERSION x.y)")
maj, min = maj or 0, min or 0

for _, f in ipairs(files) do
  local code = code_of(f[2])
  for _, feat in ipairs(FEATURES) do
    if code:find(feat[1], 1, true) then
      local fits = maj > feat[2] or (maj == feat[2] and min >= feat[3])
      ok(fits, string.format("%s uses %s (CMake %d.%d) but the minimum is %d.%d",
        f[1], feat[1], feat[2], feat[3], maj, min))
    end
  end
end

-- The first command in the top-level file is the version check.
local first = top_code:match("^%s*([%w_]+)%s*%(")
ok(first == "cmake_minimum_required",
  "cmake_minimum_required is the first command, got " .. tostring(first))
local at_min = top_code:find("cmake_minimum_required", 1, true)
local at_project = top_code:find("project%s*%(")
ok(at_min and at_project and at_min < at_project, "cmake_minimum_required comes before project()")

io.write(string.format("cmake_minimum: %d passed, %d failed\n", passed, failed))
os.exit(failed == 0 and 0 or 1)
