-- testrun/adapters/cargo.lua -- plain `cargo test`: the exit code only.
--
--   cargo test <args>                      (cmd default: cargo test)
--
-- libtest's machine output (--format json) needs -Z unstable-options, a
-- nightly-only flag, so stable cargo test gives nothing per test that can be
-- believed: the result is one record named after the suite, 0 pass, 77 skip,
-- anything else fail, stamped exit_only. A profile with require_trust =
-- "parsed" therefore cannot count it; use the nextest adapter for per-test
-- records.
local common = require("testrun.adapters.common")

local M = { name = "cargo", trust = "exit_only", env_allow = { "CARGO_HOME", "RUSTUP_HOME", "CARGO_TARGET_DIR",
  "RUSTUP_TOOLCHAIN", "RUSTFLAGS" }, env_home = { RUSTUP_HOME = ".rustup" } }

function M.argv(suite, ctx)
  local vars = ctx and ctx.vars or {}
  local argv = suite.argv and common.expand_all(suite.argv, vars) or { "cargo", "test" }
  for _, a in ipairs(common.expand_all(suite.args, vars)) do argv[#argv + 1] = a end
  return argv
end

function M.parse(_, code, suite)
  local res = common.result(M.trust)
  local status = code == 0 and "pass" or code == 77 and "skip" or "fail"
  common.add(res, { id = suite and suite.name or "cargo", status = status })
  return res
end

return M
