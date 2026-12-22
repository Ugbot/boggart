-- testrun/adapters/common.lua -- trust levels and helpers the adapters share
-- (see testrun/adapters/init.lua for the adapter contract).
local dsl = require("testrun.dsl")

local M = {}

-- Trust levels, strongest first. A step's trust is the weakest that applies:
-- the adapter's, and the command's own ("shell" for a string cmd, "inferred"
-- for a manifest Boggart guessed).
M.TRUST = { parsed = 4, exit_only = 3, shell = 2, inferred = 1 }

function M.weakest(a, b)
  if a == nil then return b end
  if b == nil then return a end
  local ra, rb = M.TRUST[a], M.TRUST[b]
  assert(ra and rb, "testrun.adapters: unknown trust level")
  return ra <= rb and a or b
end

-- Expand a list of strings with the token grammar.
function M.expand_all(list, vars)
  local out = {}
  for i, s in ipairs(list or {}) do out[i] = dsl.expand(tostring(s), vars or {}) end
  return out
end

-- An empty result with counts, for an adapter to fill.
function M.result(trust)
  return { status = "ok", trust = trust, tests = {}, counts = { pass = 0, fail = 0, skip = 0, error = 0 } }
end

function M.add(res, rec)
  res.tests[#res.tests + 1] = rec
  res.counts[rec.status] = (res.counts[rec.status] or 0) + 1
  return rec
end

function M.fail(res, status, reason)
  res.status, res.reason = status, reason
  return res
end

-- How a refusal names an arg: args count from 1; a cmd flag is named by its
-- argv position (the program is 1), since the list checked is argv[2..].
function M.arg_label(where, i)
  if where == "cmd" then return "cmd argument", i + 1 end
  return "argument", i
end

-- Why one arg is refused by `rules`, or nil. `rules` maps an exact arg, or a
-- prefix ending in '=' (the option alone or with =value) or '*' (any arg
-- starting with it), to the reason.
function M.refusal(a, rules)
  local pats = {}
  for pat in pairs(rules) do pats[#pats + 1] = pat end
  table.sort(pats)   -- the same arg gives the same message in every process
  a = tostring(a)
  for _, pat in ipairs(pats) do
    local hit
    if pat:sub(-1) == "*" then hit = a:sub(1, #pat - 1) == pat:sub(1, -2)
    elseif pat:sub(-1) == "=" then hit = a == pat:sub(1, -2) or a:sub(1, #pat) == pat
    else hit = a == pat end
    if hit then return rules[pat] end
  end
  return nil
end

-- The refusal message for arg i of a list.
function M.refused(adapter, where, i, a, why)
  local label, n = M.arg_label(where, i)
  return string.format("%s: %s %d '%s' is refused: %s", adapter, label, n, tostring(a), why)
end

-- Check args against a refusal list (see M.refusal). `where` names the list
-- in the message ("cmd" or "args", default "args"). Returns true or nil, err.
function M.refuse_args(adapter, args, rules, where)
  for i, a in ipairs(args or {}) do
    local why = M.refusal(a, rules)
    if why then return nil, M.refused(adapter, where, i, a, why) end
  end
  return true
end

-- The base argv for a parsing adapter: the suite's cmd as an argv list, or the
-- default. A shell string cannot take forced flags after it.
function M.base_argv(adapter, suite, vars, default)
  if suite.argv then
    if suite.trust == "shell" then
      return nil, string.format("%s: cmd must be an argv list, not a shell string, so its flags can be forced", adapter)
    end
    return M.expand_all(suite.argv, vars)
  end
  local t = {}
  for i, v in ipairs(default) do t[i] = v end
  return t
end

-- The flags a suite's cmd carries after its program: argv[2..]. A refused
-- flag is refused wherever it is written, in cmd or in args.
function M.cmd_flags(argv)
  local t = {}
  for i = 2, #(argv or {}) do t[#t + 1] = argv[i] end
  return t
end

-- Run check(list, where) over the cmd's flags and then over args; the first
-- refusal wins. `check` returns true or nil, err.
function M.check_cmd_and_args(argv, args, check)
  local ok, err = check(M.cmd_flags(argv), "cmd")
  if not ok then return nil, err end
  return check(args, "args")
end

-- The program's name without its directory or a Windows .exe suffix.
function M.program_name(argv)
  local p = tostring((argv or {})[1] or "")
  p = p:match("([^/\\]+)$") or p
  return (p:gsub("%.[eE][xX][eE]$", ""))
end

-- Names in a child env that match a Lua pattern, sorted.
function M.env_matching(env, pat)
  local t = {}
  for k in pairs(env or {}) do
    if type(k) == "string" and k:match(pat) then t[#t + 1] = k end
  end
  table.sort(t)
  return t
end

-- A downgrade note an adapter's argv() returns as its third value when it
-- cannot vouch for what the command will do: the step's trust drops to
-- `trust` and `reasons` say why (they reach the step's trust_reasons).
function M.downgrade(note, trust, reason)
  note = note or { trust = trust, reasons = {} }
  note.trust = M.weakest(note.trust, trust)
  note.reasons[#note.reasons + 1] = reason
  return note
end

-- An id seen twice means the tool ran a test more than once (a rerun plugin,
-- a repeat option): one attempt per test is the contract, so that is an error.
function M.check_unique(res, tool)
  local seen = {}
  for _, r in ipairs(res.tests) do
    if seen[r.id] then
      return M.fail(res, "error", string.format("%s: test '%s' appears more than once in the report (rerun?)", tool, r.id))
    end
    seen[r.id] = true
  end
  return res
end

-- ---- narrowing a suite to named tests (tracker prove) ------------------------

-- True when argv already carries one of the selection flags in `flags`
-- (exact, or attached as --flag=value). A suite that selects its own tests
-- keeps that selection: adding a second filter could widen it past what the
-- suite declared (ctest and go keep only the last -R / -run).
function M.selects(argv, flags)
  for _, a in ipairs(argv or {}) do
    for _, f in ipairs(flags) do
      if a == f or a:sub(1, #f + 1) == f .. "=" then return true end
    end
  end
  return false
end

-- A string matched literally inside a POSIX-ish regex (CMake's, Go's RE2).
function M.regex_quote(s)
  return (tostring(s):gsub("[%^%$%(%)%.%[%]%*%+%?|\\{}]", "\\%0"))
end

-- The last '::' segment of a test id (pytest file::Class::test, a go or
-- nextest binary::name), with any parametrisation ([...]) cut off.
function M.leaf(id)
  local leaf = tostring(id):match("([^:]+)$") or tostring(id)
  return (leaf:gsub("%[.*$", ""))
end

return M
