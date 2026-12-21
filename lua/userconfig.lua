-- userconfig.lua -- <BOGGART_HOME>/config.json, the user's own settings file.
--
-- Read-only from boggart's side: the file is the user's to edit, so a run
-- never rewrites it (and never creates it). A missing file is an empty config;
-- a file that does not parse is reported and treated as empty, because a typo
-- in a settings file must not stop boggart from starting.
--
--   { "extensions": ["my_ext", "/abs/path/other.lua"] }
local M = {}

function M.path(userdir)
  return (userdir or (bog and bog.userdir) or ".") .. "/config.json"
end

-- read(userdir) -> table, err|nil
function M.read(userdir)
  local path = M.path(userdir)
  local f = io.open(path, "rb")
  if not f then return {}, nil end
  local s = f:read("a") or ""
  f:close()
  if s:match("^%s*$") then return {}, nil end
  local ok, t = pcall(require("json").decode, s)
  if not ok or type(t) ~= "table" then
    return {}, path .. " is not a JSON object: " .. tostring(ok and "not an object" or t):gsub("\n.*", "")
  end
  return t, nil
end

return M
