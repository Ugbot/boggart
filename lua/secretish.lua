-- secretish.lua -- which environment variable names look like credentials.
--
-- The one definition. Two places ask the question and must agree:
--   * lua/tools.lua's sandboxed os.getenv for generated tools, which returns
--     nil for these names;
--   * lua/testrun/env.lua, which refuses them when building a child's
--     environment, even when a manifest or caller allow-lists them.
-- A name is secret when it contains one of SUBSTRINGS or starts with one of
-- PREFIXES, ignoring case. Over-matching is the intended failure: a refused
-- harmless name is an error message that names it; a passed credential is a
-- leak.
local M = {}

M.SUBSTRINGS = { "KEY", "TOKEN", "SECRET", "PASSWORD", "CREDENTIAL", "AUTH" }
M.PREFIXES = { "AWS_", "ANTHROPIC_", "OPENAI_", "GH_" }

-- is_secret(name) -> boolean, matched-pattern|nil. Non-strings and absurdly
-- long names count as secret, so a caller cannot slip past the check by type.
function M.is_secret(name)
  if type(name) ~= "string" or #name > 4096 then return true, "invalid name" end
  local up = name:upper()
  for _, pre in ipairs(M.PREFIXES) do
    if up:sub(1, #pre) == pre then return true, pre .. "*" end
  end
  for _, pat in ipairs(M.SUBSTRINGS) do
    if up:find(pat, 1, true) then return true, "*" .. pat .. "*" end
  end
  return false, nil
end

return M
