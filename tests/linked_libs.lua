-- linked_libs.lua -- the program starts on a Mac that has only macOS: every
-- library it loads at start is the system's (CMakeLists.txt builds the others
-- in). curl once found Homebrew's libssh2 for itself, and a binary built here
-- did not start anywhere else. Skipped off macOS and without the tools.
local t = bog.test
local bin = require("uv").exepath()
local sanitizer = os.getenv("BOGGART_TEST_SANITIZER") -- its runtime is the compiler's
local p = io.popen("uname -s; xcrun -f otool 2>/dev/null")
local os_name, tool = p:read("l"), p:read("l")
p:close()
if os_name ~= "Darwin" or not tool then
  t.pending("linked libraries", os_name ~= "Darwin" and "not macOS" or "no otool")
  return t.finish()
end

t.it("loads only the system's libraries", function()
  local out = io.popen(("'%s' -L '%s'"):format(tool, bin))
  local n = 0
  for line in out:lines() do
    local lib = line:match("^%s+(%S+)")
    if lib then
      n = n + 1
      t.ok(lib:find("^/usr/lib/") or lib:find("^/System/")
        or (sanitizer and lib:find("^@rpath/libclang_rt%.")), lib .. " is the system's")
    end
  end
  out:close()
  t.ok(n > 0, "otool listed what the binary loads")
end)

return t.finish()
