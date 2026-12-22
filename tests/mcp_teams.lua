-- mcp_teams.lua -- per-team MCP configuration (BTEAM-72, lua/mcpconfig.lua).
--
-- A server tagged with teams (an overlay spec's `teams`, or a "teams" key on
-- a Claude-format entry) is visible iff the principal's teams meet its own;
-- an untagged server is everyone's. The principal's teams are the `teams`
-- setting. All in a fixture HOME.
--
--   collect     a server only for team A is "team-hidden" for a principal
--               only in team B, and does not hold its name (an untagged
--               server of that name further down still connects)
--   connect     load() connects B's server and not A's; neither A's server
--               nor its tools are offered; ensure() cannot reach it
--   export      `boggart export --role` writes B's server and not A's, even
--               when A's would otherwise travel with an unset ${VAR}, and
--               never writes the teams key
local json = require("json")

local fails, passes = 0, 0
local function ck(c, m) if c then passes = passes + 1 else fails = fails + 1; io.write("FAIL: ", m, "\n") end end
local function eq(a, b, m) ck(a == b, m .. " (" .. tostring(a) .. " ~= " .. tostring(b) .. ")") end
if package.config:sub(1, 1) ~= "/" then io.write("mcp_teams: skipped (POSIX only)\n"); os.exit(0) end

local function write(path, s)
  sys.mkdir_p(path:match("^(.*)/[^/]*$"))
  local f = assert(io.open(path, "wb")); f:write(s); f:close()
end
local function read(path)
  local f = io.open(path, "rb"); if not f then return nil end
  local d = f:read("a"); f:close(); return d
end

local REAL_HOME = os.getenv("HOME")
ck(REAL_HOME and not REAL_HOME:match("^/Users/[^/]+$") and not REAL_HOME:match("^/home/[^/]+$"), "a test HOME")
sys.rmtree(REAL_HOME .. "/runs")
local HOME = REAL_HOME .. "/runs/" .. tostring(sys.pid())
sys.mkdir_p(HOME)
local SRC = io.popen("pwd"):read("l")

if bog.db then bog.db:close() end
bog.db = nil
bog.store.open()

local C = require("mcpconfig")

-- ---- the rule -------------------------------------------------------------------------
eq(C.team_set(nil), nil, "no teams")
eq(C.team_set(" , "), nil, "a blank list names none")
ck(C.team_set("a, b").b and C.team_set({ "x" }).x, "a comma list and an array")
ck(C.team_visible(nil, nil), "an untagged artifact is everyone's")
ck(C.team_visible({ a = true }, { a = true, b = true }), "a shared team sees it")
ck(not C.team_visible({ a = true }, { b = true }), "no shared team does not")
ck(not C.team_visible({ a = true }, nil), "no teams at all does not")

-- the setting
bog.store.kv_set("config.teams", "beta, gamma")
local st = C.settings()
ck(st.teams and st.teams.beta and st.teams.gamma and not st.teams.alpha, "config teams -> the principal's set")

-- ---- collect ----------------------------------------------------------------------------
local ROOT = HOME .. "/proj"
sys.mkdir_p(ROOT .. "/.git")
local function mock(era) return { command = "python3", args = { SRC .. "/tests/mock_mcp.py", "--era", era } } end
write(HOME .. "/.claude.json", json.encode({ mcpServers = {
  shared = { type = "stdio", command = "shared-mcp", teams = { "alpha", "beta" } },
  alphaonly = { type = "stdio", command = "alpha-mcp", teams = "alpha" },
  alphavar = { type = "stdio", command = "alpha-mcp", args = { "${MCPT_UNSET_VAR}" }, teams = { "alpha" } },
  dup = { type = "stdio", command = "dup-from-claude" },
} }))
local OVERLAY = {
  { name = "srvA", command = mock("v1").command, args = mock("v1").args, teams = { "alpha" } },
  { name = "srvB", command = mock("v1").command, args = mock("v1").args, teams = { "beta" } },
  { name = "plain", command = mock("v2").command, args = mock("v2").args },
  { name = "dup", command = "dup-from-overlay", teams = { "alpha" } },
}
local SETTINGS = { import = true, exclude = {}, timeout_s = 5, teams = C.team_set("beta") }
local entries, by_name = C.collect({ overlay = OVERLAY, home = HOME, root = ROOT, settings = SETTINGS })
local first = {}
for _, e in ipairs(entries) do
  if e.name and not first[e.name .. "|" .. e.source] then first[e.name .. "|" .. e.source] = e end
end
local function state(name, source) local e = first[name .. "|" .. source]; return e and e.state end
eq(state("srvA", "overlay"), "team-hidden", "a server for alpha is hidden from beta")
ck(by_name.srvA == nil, "and is not under its name")
ck(tostring(first["srvA|overlay"].reason):find("alpha", 1, true), "the reason names its teams")
eq(state("srvB", "overlay"), "ready", "a server for beta is beta's")
eq(state("plain", "overlay"), "ready", "an untagged server is everyone's")
eq(state("shared", "claude"), "ready", "a server for alpha and beta is beta's")
eq(state("alphaonly", "claude"), "team-hidden", "an imported entry's teams key counts too")
eq(state("alphavar", "claude"), "team-hidden", "hidden before its unset variable is looked at")
eq(state("dup", "overlay"), "team-hidden", "a hidden overlay server ...")
eq(by_name.dup and by_name.dup.source, "claude", "... leaves its name to the next one the principal may use")

local nobody = C.collect({ overlay = OVERLAY, home = HOME, root = ROOT,
  settings = { import = true, exclude = {}, timeout_s = 5 } })
local nb = {}
for _, e in ipairs(nobody) do if e.source == "overlay" then nb[e.name] = e.state end end
eq(nb.srvB, "team-hidden", "a principal in no team sees no tagged server")
eq(nb.plain, "ready", "but still the untagged ones")

-- ---- connect and offer --------------------------------------------------------------------
do
  bog.mcphost.status = {}
  package.loaded.mcp_servers = OVERLAY
  bog.store.kv_set("config.mcp.import", "off")
  bog.store.kv_set("config.teams", "beta")
  local okl, lerr = pcall(bog.mcphost.load, { root = ROOT, lazy = false })
  ck(okl, "load() returns (" .. tostring(lerr) .. ")")
  local diag = {}
  for _, r in ipairs(bog.mcphost.servers()) do diag[#diag + 1] = r.name .. "=" .. tostring(r.state) .. ":" .. tostring(r.reason) end
  ck(bog.mcphost.conns.srvB ~= nil, "beta's server connects (" .. table.concat(diag, "; ") .. ")")
  ck(bog.mcphost.conns.srvA == nil, "alpha's server does not")
  local a_tools, b_tools = 0, 0
  for _, t in ipairs(bog.tools.offered() or {}) do
    if t.name:find("^mcp__srvA__") then a_tools = a_tools + 1 end
    if t.name:find("^mcp__srvB__") then b_tools = b_tools + 1 end
  end
  eq(a_tools, 0, "none of alpha's tools are offered")
  ck(b_tools > 0, "beta's are")
  local rows = {}
  for _, r in ipairs(bog.mcphost.servers()) do rows[r.name] = r end
  eq(rows.srvA and rows.srvA.state, "team-hidden", "listing says why alpha's is off")
  local n, e = bog.mcphost.ensure("srvA", { root = ROOT })
  ck(n == nil and not bog.mcphost.conns.srvA, "ensure() cannot connect it (" .. tostring(e) .. ")")
  for _, name in ipairs({ "srvA", "srvB", "plain" }) do pcall(bog.mcphost.drop, name) end
  package.loaded.mcp_servers = nil
  bog.store.kv_del("config.mcp.import")
end

-- ---- export ---------------------------------------------------------------------------------
do
  local P = require("portable")
  local S = require("skills")
  assert(S.save("teams_porter", { description = "Uses three servers", instructions = "Use them.",
    tools = { "read", "mcp__srvA__*", "mcp__srvB__*", "mcp__alphavar__*" } }, "test"))
  local OUT = HOME .. "/out"
  local rep, err = P.export({ role = "teamsrole", spec = { skills = { "teams_porter" } }, dir = OUT,
    mcp = { overlay = OVERLAY, home = HOME, root = ROOT, settings = SETTINGS } })
  ck(rep ~= nil, "export ran (" .. tostring(err) .. ")")
  rep = rep or { servers = {}, missing = {} }
  eq(table.concat(rep.servers, ","), "srvB", "only beta's server is exported")
  local doc = json.decode(read(OUT .. "/.mcp.json") or "{}")
  local servers = doc.mcpServers or {}
  ck(servers.srvA == nil and servers.alphavar == nil, "alpha's servers are not in .mcp.json")
  ck(servers.srvB ~= nil and servers.srvB.teams == nil, "beta's is, without a teams key")
  local missing = table.concat(rep.missing, ",")
  ck(missing:find("mcp:srvA", 1, true) and missing:find("mcp:alphavar", 1, true),
     "the hidden ones are reported missing (" .. missing .. ")")
end

bog.store.kv_del("config.teams")
io.write(string.format("mcp_teams: %d passed, %d failed\n", passes, fails))
os.exit(fails == 0 and 0 or 1)
