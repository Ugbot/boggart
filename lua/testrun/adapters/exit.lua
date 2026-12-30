-- testrun/adapters/exit.lua -- the exit code and nothing else.
--
-- Runs the suite's cmd (plus args) as written. The result is one record named
-- after the suite: 0 pass, 77 skip, anything else fail. Nothing inside the
-- command is seen, so the trust is exit_only (shell when cmd is a string).
local common = require("testrun.adapters.common")

local M = { name = "exit", trust = "exit_only", needs_cmd = true, env_allow = {} }

function M.argv(suite, ctx)
  if not suite.argv then return nil, "exit: the suite has no cmd" end
  if suite.verbatim then return suite.argv end      -- verify_cmd's: a command line, not a manifest's words
  local vars = ctx and ctx.vars or {}
  local argv = common.expand_all(suite.argv, vars)
  for _, a in ipairs(common.expand_all(suite.args, vars)) do argv[#argv + 1] = a end
  return argv
end

function M.parse(_, code, suite)
  local res = common.result(M.trust)
  local status = code == 0 and "pass" or code == 77 and "skip" or "fail"
  common.add(res, { id = suite and suite.name or "exit", status = status })
  return res
end

return M
