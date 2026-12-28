-- tests/perm_bash_rules.lua -- how a rule written for bash is matched.
--
--   * a rule names commands, not places: a `cwd` outside the workspace is
--     judged as a write there would be
local passed, failed = 0, 0
local function eq(a, b, name)
  if a == b then passed = passed + 1
  else failed = failed + 1; io.write("FAIL: ", name, " (", tostring(a), " ~= ", tostring(b), ")\n") end
end
local perm = require("perm")
local uv = require("uv")

local function decide(input, st)
  st.tool_policy, st.tool_table = st.tool_policy or {}, false
  return perm.decide("bash", input, st)
end

-- ---- a cwd outside the workspace ------------------------------------------------------
local base = (os.getenv("BOGGART_HOME") or sys.cwd() .. "/build/testtmp") .. "/perm-bash-rules-" .. tostring(sys.pid())
sys.rmtree(base)
sys.mkdir_p(base .. "/ws/sub"); sys.mkdir_p(base .. "/other"); sys.mkdir_p(base .. "/.ssh")
base = uv.fs_realpath(base)
local ws = base .. "/ws"
uv.fs_symlink(base .. "/other", ws .. "/link")
local function at(cwd, rules, extra)
  local st = { mode = "smart", workspace = ws, rules = rules }
  for k, v in pairs(extra or {}) do st[k] = v end
  return (decide({ command = "make x", cwd = cwd }, st))
end
local M = { bash = { ["make *"] = "allow" } }
eq(at(nil, M), "allow", "the rule allows it here")
eq(at("sub", M), "allow", "and in a subdirectory")
eq(at(ws .. "/sub", M), "allow", "however that is spelt")
eq(at(base .. "/other", M), "ask", "not in a directory outside")
eq(at("../other", M), "ask", "nor by a relative path")
eq(at("link", M), "ask", "nor through a link that points out")
eq(at(base .. "/other", { bash = "allow" }), "ask", "whatever the bash rule allows")
eq(at(base .. "/other", M, { mode = "auto" }), "ask", "auto mode asks, as for a write there")
eq(at(base .. "/other", M, { approve_all = true }), "allow", "approve-all does not, as for a write there")
eq(at(base .. "/.ssh", M, { approve_all = true }), "deny", "a credentials directory is denied, as a write there is")
local W = { bash = M.bash, write = { [base .. "/other/**"] = "allow" } }
eq(at("../other", W), "allow", "a write rule for that directory allows it")
eq(at("link", W), "allow", "reached through a link as well")
eq((decide({ command = "ls", cwd = "../other" }, { mode = "smart", workspace = ws, rules = W })), "ask",
  "but the command still needs its own yes")
eq(at("link", { bash = M.bash, write = { [ws .. "/**"] = "allow" } }), "ask",
  "a rule for the workspace does not cover what a link in it points to")
eq(at("../other", { bash = M.bash, write = { [base .. "/other/**"] = "deny" } }, { approve_all = true }), "deny",
  "and a write deny refuses it")
eq(at("sub", { bash = M.bash, write = { ["**"] = "deny" } }), "allow", "inside, a write rule has no say")

-- ---- the same command somewhere else is not a repeat ------------------------------------
local st = { mode = "auto", workspace = ws }
for _, d in ipairs({ "sub", ".", "sub", "." }) do
  eq((decide({ command = "make test", cwd = d }, st)), "allow", "the same command in another directory")
end
decide({ command = "make test", cwd = "." }, st)
eq((decide({ command = "make test", cwd = "." }, st)), "ask", "the same directory over and over still asks")

sys.rmtree(base)
io.write(string.format("perm_bash_rules: %d passed, %d failed\n", passed, failed))
os.exit(failed == 0 and 0 or 1)
