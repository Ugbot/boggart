-- access.lua -- teams and the access rule (BTEAM-70; lua/access.lua):
-- visible iff the principal owns it or its teams meet the principal's.
--
-- Two principals, three teams: ana is in eng and ops, bo in ops and design.
-- Skills, tools and team artifacts sit in each team, plus one of ana's that
-- is in no team. At every check point -- the skill loader, the tool list
-- offered to a model, dispatch by name, the MCP team set and what the file
-- binding serves -- each sees exactly its intersection, and a tool outside
-- it can neither be offered nor called.
if package.config:sub(1, 1) == "\\" then return 0 end

local fails, count = 0, 0
local function ck(c, msg) count = count + 1; if not c then fails = fails + 1; io.write("  FAIL: ", msg, "\n") end; return c end
local function eq(a, b, msg) return ck(a == b, string.format("%s (got %s, want %s)", msg, tostring(a), tostring(b))) end

local base = os.tmpname() .. "_boggart_access"
bog.userdir = base .. "/home"
sys.mkdir_p(bog.userdir)
if bog.db then bog.db:close() end
bog.db = nil
bog.store.open()

local A = require("access")
local M = require("moot")
local S = require("skills")
local T = bog.tools

-- ---- the rule on its own -------------------------------------------------------------
ck(A.join("human:ana", "eng") and A.join("human:ana", "ops"), "ana joins eng and ops")
ck(A.join("human:bo", "ops") and A.join("human:bo", "design"), "bo joins ops and design")
eq(table.concat(A.teams("human:ana"), ","), "eng,ops", "ana's teams")
eq(table.concat(A.teams("human:bo"), ","), "design,ops", "bo's teams")
eq(table.concat(A.members("ops"), ","), "human:ana,human:bo", "ops has both")
ck(not A.join("human:ana", "_private"), "a team name cannot take the binding's reserved folder")

ck(A.visible("human:ana", {}), "something with no owner and no teams is not governed")
ck(A.visible("human:ana", { owner = "human:ana" }), "an owner sees their own artifact")
ck(not A.visible("human:bo", { owner = "human:ana" }), "no teams: nobody else does")
ck(A.visible("human:bo", { owner = "human:ana", teams = { "ops" } }), "a shared team")
ck(not A.visible("human:bo", { owner = "human:ana", teams = { "eng" } }), "no shared team")
ck(A.visible("human:bo", { teams = "eng, design" }), "any one shared team is enough")
ck(not A.visible("human:bo", { teams = { "nobody-joined-this" } }), "a team no one here is in")

-- ---- the artifacts --------------------------------------------------------------------
M.root_override = base .. "/repo/.boggart/team"
local function share(id, scope, from)
  ck(M.write({ kind = "skill", id = id, scope = scope, body = { instructions = id .. " says hi", tools = { "t_" .. id } } },
             { principal = from }), "share " .. id)
end
share("eng", "eng", "human:ana")
share("ops", "ops", "human:bo")
share("design", "design", "human:bo")
share("mine", M.PRIVATE, "human:ana")

local function tool(name, access)
  T.register(name, { description = name, input_schema = { type = "object", properties = {} },
                     effect = "read", access = access, run = function() return name .. " ran" end })
end
tool("t_eng", { teams = { "eng" } })
tool("t_ops", { teams = { "ops" } })
tool("t_design", { teams = { "design" } })
tool("t_mine", { owner = "human:ana" })
tool("t_open", nil)

local want = {
  ["human:ana"] = { eng = true, ops = true, mine = true },
  ["human:bo"] = { ops = true, design = true },
}
local ALL = { "eng", "ops", "design", "mine" }

for _, who in ipairs({ "human:ana", "human:bo" }) do
  bog.store.kv_set("config.principal", who)
  M.invalidate()
  local w = want[who]
  -- the loader
  local listed = {}
  for _, r in ipairs(S.list()) do listed[r.name] = true end
  for _, id in ipairs(ALL) do
    eq(S.load(id) ~= nil, w[id] == true, who .. " loads skill " .. id)
    eq(listed[id] == true, w[id] == true, who .. " lists skill " .. id)
  end
  local _, _, unknown = S.resolve(ALL)
  eq(#unknown, 4 - (w.mine and 3 or 2), who .. ": the skills outside are unknown to an agent")
  -- the offer
  local names = {}
  for _, n in ipairs(T.names()) do names[n] = true end
  local offered = {}
  for _, s in ipairs(T.schemas_for({ ["t_*"] = true })) do offered[s.name] = true end
  local whole = {}
  for _, s in ipairs(T.offered({})) do whole[s.name] = true end
  for _, id in ipairs(ALL) do
    eq(names["t_" .. id] == true, w[id] == true, who .. " names tool t_" .. id)
    eq(offered["t_" .. id] == true, w[id] == true, who .. " is offered t_" .. id .. " by an allow set")
    eq(whole["t_" .. id] == true, w[id] == true, who .. " is offered t_" .. id .. " with no allow set")
  end
  ck(names.t_open and offered.t_open, who .. ": an ungoverned tool is everyone's")
  -- dispatch
  for _, id in ipairs(ALL) do
    local out = tostring(T.run("t_" .. id, {}))
    if w[id] then eq(out, "t_" .. id .. " ran", who .. " calls t_" .. id)
    else ck(out:find("unknown tool", 1, true) ~= nil, who .. " cannot call t_" .. id .. " (" .. out .. ")") end
  end
  -- what the binding serves
  local served = {}
  for _, m in ipairs(M.read({ principal = who })) do served[m.id] = true end
  for _, id in ipairs(ALL) do eq(served[id] == true, w[id] == true, who .. " is served " .. id) end
end

-- MCP servers: the local principal's joined teams count, as the setting did
bog.store.kv_set("config.principal", "human:bo")
local MC = require("mcpconfig")
local mine = MC.settings().teams or {}
ck(mine.design and mine.ops and not mine.eng, "the MCP team set is bo's memberships")
ck(MC.team_visible({ design = true }, mine) and not MC.team_visible({ eng = true }, mine),
   "a design server connects for bo, an eng one does not")

-- leaving takes effect at the next check (ops's skill is bo's, so ana sees
-- it only through the team)
bog.store.kv_set("config.principal", "human:ana")
ck(A.leave("human:ana", "ops"), "ana leaves ops")
M.invalidate()
eq(S.load("ops"), nil, "after leaving ops ana no longer loads its skill")
ck(tostring(T.run("t_ops", {})):find("unknown tool", 1, true), "nor calls its tool")
bog.store.kv_set("config.principal", "human:bo")
ck(A.leave("human:bo", "design"), "bo leaves design")
M.invalidate()
ck(S.load("design") ~= nil, "bo still loads the design skill he wrote: an owner always sees his own")
ck(tostring(T.run("t_design", {})):find("unknown tool", 1, true), "but not the design tool, which is no one's")

if fails > 0 then io.write("FAIL access: ", fails, " of ", count, " check(s)\n"); os.exit(1) end
print("access: " .. count .. " checks passed")
