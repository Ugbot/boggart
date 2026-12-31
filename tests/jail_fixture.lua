-- jail_fixture.lua -- a working folder for a sandbox test.
--
--   local base, why = dofile("tests/jail_fixture.lua")("exec_jail")
--
-- What a sandbox test shows is that a write OUTSIDE the workspace fails, and a
-- temp dir is outside it and writable all the same. So the folder has to be in
-- none of them. The build tree does unless it is itself under a temp dir, as it
-- is for a check that builds in /tmp; then a shared folder the system keeps for
-- everybody serves, never the user's home. -> the folder (made, by its real
-- path; the test removes it), or nil and why there is none.
-- below: the length of the longest path of a socket in it, for a test that opens
-- one: a deep build tree has no room for that (104 bytes on macOS).
return function(name, below)
  local uv, jail = require("uv"), require("jail")
  local tried = {}
  for _, dir in ipairs({ os.getenv("BOGGART_HOME") or sys.cwd(), "/Users/Shared",
                         os.getenv("XDG_RUNTIME_DIR") or "", "/run/lock" }) do
    local real = dir ~= "" and uv.fs_realpath(dir) or nil
    if dir == os.getenv("BOGGART_HOME") and not real and sys.mkdir_p(dir) then real = uv.fs_realpath(dir) end
    if real and not jail.in_temp(real) then
      local base = string.format("%s/boggart-%s-%d", real, name, sys.pid())
      if (not below or #base + below < 104) and sys.mkdir_p(base) and sys.stat(base) == "dir" then return base end
    end
    tried[#tried + 1] = dir ~= "" and dir or nil
  end
  return nil, "no folder outside the temp dirs to work in (tried " .. table.concat(tried, ", ") .. ")"
end
