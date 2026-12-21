-- testrun/redact.lua -- scrub secret-looking values from text a verdict keeps
-- (docs/testrun.md, "Verdict"): log tails, test messages, reasons.
--
--   local redact = require("testrun.redact")
--   local lits = redact.literals(parent_env)   -- values of secret-named variables
--   local s = redact.text(s, lits)
--   local t = redact.deep(t, lits)             -- a copy with every string scrubbed
--
-- The child's environment never holds a credential (testrun.env refuses the
-- names), but a test can still print one: a fixture token, a key read from a
-- file, a value echoed from argv. Text that leaves the run dir (verdict.json,
-- the evidence row, the summary) goes through here first. Two passes:
--   1. literal values: every parent variable whose name lib/secretish calls
--      secret and whose value is at least MIN_LITERAL bytes;
--   2. shapes: provider key prefixes, cloud key ids, PEM private keys, bearer
--      tokens, and NAME=value / NAME: value where NAME looks secret.
-- Over-matching is the intended failure, as in secretish.lua. The run's own
-- files (test.log, the suite's report) are left as the tool wrote them.
local secretish = require("secretish")

local M = {}

M.MARK = "[REDACTED]"
M.MIN_LITERAL = 6
M.MAX_LITERALS = 256

-- Token shapes: { lua pattern, minimum length of the match }.
M.SHAPES = {
  { "sk%-ant%-[%w_%-]+", 12 },
  { "sk%-[%w_%-]+", 20 },
  { "github_pat_[%w_]+", 20 },
  { "gh[pousr]_[%w]+", 20 },
  { "AKIA[%u%d]+", 20 },
  { "ASIA[%u%d]+", 20 },
  { "xox[abprs]%-[%w%-]+", 12 },
  { "AIza[%w_%-]+", 30 },
  { "glpat%-[%w_%-]+", 20 },
}

-- Values of parent variables with secret-looking names, longest first, so a
-- value that contains another is replaced whole.
function M.literals(env)
  local out, seen = {}, {}
  for k, v in pairs(env or {}) do
    if type(k) == "string" and type(v) == "string" and #v >= M.MIN_LITERAL and not seen[v]
        and secretish.is_secret(k) then
      seen[v] = true
      out[#out + 1] = v
    end
  end
  table.sort(out, function(a, b) if #a ~= #b then return #a > #b end return a < b end)
  while #out > M.MAX_LITERALS do out[#out] = nil end
  return out
end

local function replace_plain(s, needle)
  local parts, at = {}, 1
  while true do
    local i, j = s:find(needle, at, true)
    if not i then break end
    parts[#parts + 1] = s:sub(at, i - 1)
    parts[#parts + 1] = M.MARK
    at = j + 1
  end
  if at == 1 then return s end
  parts[#parts + 1] = s:sub(at)
  return table.concat(parts)
end

-- text(s, literals) -> s with secrets replaced by [REDACTED].
function M.text(s, literals)
  if type(s) ~= "string" or s == "" then return s end
  for _, lit in ipairs(literals or {}) do s = replace_plain(s, lit) end
  -- PEM private keys, header to footer (or to the end when cut off).
  s = s:gsub("%-%-%-%-%-BEGIN [%u ]*PRIVATE KEY%-%-%-%-%-.-%-%-%-%-%-END [%u ]*PRIVATE KEY%-%-%-%-%-", M.MARK)
  s = s:gsub("%-%-%-%-%-BEGIN [%u ]*PRIVATE KEY%-%-%-%-%-.*$", M.MARK)
  for _, sh in ipairs(M.SHAPES) do
    local pat, min = sh[1], sh[2]
    s = s:gsub(pat, function(m) if #m >= min then return M.MARK end end)
  end
  s = s:gsub("([Bb]earer%s+)[%w%._~+/%-=]+", "%1" .. M.MARK)
  -- NAME=value, NAME: value, "NAME": "value" where NAME looks secret.
  s = s:gsub("([%a_][%w_%-]*)(\"?%s*[=:]%s*\"?)([^%s\"',;]+)", function(name, sep, val)
    if val == M.MARK or #val < 4 then return nil end
    if secretish.is_secret(name) then return name .. sep .. M.MARK end
  end)
  return s
end

-- deep(v, literals) -> a copy of v with every string value scrubbed. Keys are
-- structural and kept.
function M.deep(v, literals, depth)
  depth = depth or 0
  if type(v) == "string" then return M.text(v, literals) end
  if type(v) ~= "table" or depth > 32 or getmetatable(v) then return v end
  local out = {}
  for k, x in pairs(v) do out[k] = M.deep(x, literals, depth + 1) end
  return out
end

return M
