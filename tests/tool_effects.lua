-- tool_effects.lua -- every built-in tool declares its effect, and the table in
-- docs/policy.md says what the registry says (BSWARM-27).
--
-- Smart mode gates a call by the effect its tool declares, so a built-in that
-- forgets to declare one silently asks (fail-closed, but a surprise), and a
-- doc that drifts from the registry tells people the wrong thing about what
-- runs without an ask. Both are caught here rather than in review.
local passed, failed = 0, 0
local function ok(cond, name)
  if cond then passed = passed + 1 else failed = failed + 1; io.write("FAIL: ", name, "\n") end
end
local function eq(a, b, name)
  if a == b then passed = passed + 1
  else failed = failed + 1; io.write("FAIL: ", name, " (", tostring(a), " ~= ", tostring(b), ")\n") end
end

local T = bog.tools
local perm = require "perm"

-- Tools from outside the core: an MCP server's (gated by its annotations) and
-- a skill's provided tools (gated by the skill's trust) are not built-ins.
local function builtin(name) return not name:find("^mcp__") and not name:find("^skill__") end

-- every registered built-in declares its effect
local want = {}
for name in pairs(T.registry) do
  if builtin(name) then
    local e, declared = T.declared_effect(name)
    ok(declared, name .. " declares its effect")
    want[name] = e
  end
end
-- and the audit covers the built-ins this run did not register (the swarm
-- tools outside a swarm, opt-in modules)
for name, e in pairs(T.EFFECTS) do want[name] = want[name] or e end
for name, e in pairs(want) do
  ok(perm.EFFECT_GATE[e] ~= nil, name .. "'s effect " .. tostring(e) .. " is one smart mode knows")
end

-- the doc's table
local here = debug.getinfo(1, "S").source:match("^@(.*)/tests/[^/]*$") or "."
local fh = assert(io.open(here .. "/docs/policy.md", "r"), "docs/policy.md")
local text = fh:read("a"); fh:close()
local block = text:match("<!%-%- tool%-effects:begin %-%->(.-)<!%-%- tool%-effects:end %-%->")
-- every variable the doc names is one the binary's own help documents
do
  local exe = require("uv").exepath()
  local help = ""
  for _, args in ipairs({ { exe, "--help" }, { exe, "serve", "--help" } }) do
    local r = require("proc").run({ argv = args }, 60)
    help = help .. tostring(r and r.out)
  end
  local seen = 0
  for var in text:gmatch("BOGGART_[%u_]+") do
    seen = seen + 1
    ok(help:find("%f[%w_]" .. var .. "%f[^%w_]") ~= nil, var .. ", named in docs/policy.md, is in the help")
  end
  ok(seen > 0, "docs/policy.md names variables")
  for _, head in ipairs({ "Modes and decision order", "Smart mode gates by declared effect", "Tool-name globs",
      "MCP annotations", "Non-interactive defaults", "Skill trust", "The OS jail" }) do
    ok(text:find("\n##+ " .. head:gsub("%p", "%%%0") .. "\n") ~= nil, "docs/policy.md has a section on " .. head)
  end
  for _, var in ipairs({ "BOGGART_PERM_MODE", "BOGGART_HEADLESS_POLICY", "BOGGART_SANDBOX", "BOGGART_SKILL_TRUST" }) do
    ok(text:find(var, 1, true) ~= nil, "docs/policy.md explains " .. var)
  end
end
ok(block ~= nil, "docs/policy.md has the tool-effects table")
local documented, rows = {}, 0
for line in (block or ""):gmatch("[^\n]+") do
  local effect, verdict, list = line:match("^|%s*([%w_]+)%s*|%s*(%a+)%s*|(.*)|%s*$")
  if effect and effect ~= "effect" then
    rows = rows + 1
    eq(verdict, perm.EFFECT_GATE[effect], "the doc's smart column for " .. effect)
    for name in list:gmatch("`([^`]+)`") do
      ok(documented[name] == nil, name .. " is listed once")
      documented[name] = effect
    end
  end
end
ok(rows > 0, "the table has rows")
for name, e in pairs(want) do
  eq(documented[name], e, "docs/policy.md lists " .. name .. " as " .. tostring(e))
end
for name, e in pairs(documented) do
  ok(want[name] ~= nil, "docs/policy.md lists " .. name .. ", which is a built-in")
end

io.write(string.format("tool_effects: %d passed, %d failed\n", passed, failed))
os.exit(failed == 0 and 0 or 1)
