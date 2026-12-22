-- export_round_trip.lua -- `boggart export --role` (BTEAM-71), all in a
-- fixture HOME.
--
--   a role's skills export as .claude/skills/<name>/SKILL.md and import back
--   (skills.parse_markdown, and lua/claudeskills.lua from the same paths)
--   as equivalent skills: description, instructions, allow-list, invocation,
--   verify and sandboxed provided tools
--   computed instructions are rendered; a Lua-function tool is reported, not
--   written
--   AGENTS.md gets one section for the role, replaced (not repeated) by a
--   second export, and other content is kept
--   .mcp.json holds only the role's servers and no secret value: literal env,
--   header, flag and query secrets become ${VAR} references, references the
--   source already had are kept, and the variables to set are listed
local json = require("json")

local fails, passes = 0, 0
local function ck(c, m) if c then passes = passes + 1 else fails = fails + 1; io.write("FAIL: ", m, "\n") end end
local function eq(a, b, m) ck(a == b, m .. " (" .. tostring(a) .. " ~= " .. tostring(b) .. ")") end
if package.config:sub(1, 1) ~= "/" then io.write("export_round_trip: skipped (POSIX only)\n"); os.exit(0) end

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

if bog.db then bog.db:close() end
bog.db = nil
bog.store.open()

local S = require("skills")
local P = require("portable")
S.claude_opts = { home = HOME, root = HOME .. "/none" }

-- ---- the role's skills ---------------------------------------------------------------
local one = {
  description = 'Port things: carefully, "quoted" and #hashed',
  instructions = "Do the porting.\n\nThen check it twice.",
  tools = { "read", "bash", "multi_edit", "mcp__ghsrv__*" },
  invocation = "user",
  verify = "port_check",
  provides = {
    port_check = { description = "Checks a port.", body = "return 'ok: ' .. tostring(args.x)" },
  },
}
assert(S.save("porter_one", one, "test"))
assert(S.save("porter_two", { description = "Second skill", instructions = "Use the web.",
  tools = { "web_fetch", "mcp__websrv__*" } }, "test"))

local ROLE = { system = "You port things between agents.", skills = { "porter_one", "porter_two", "core", "nope_missing" } }

-- ---- MCP servers the role reaches, and one it does not ------------------------------------
local ROOT = HOME .. "/proj"
sys.mkdir_p(ROOT .. "/.git")
write(ROOT .. "/.mcp.json", json.encode({ mcpServers = {
  websrv = { type = "http", url = "https://mcp.example.test/mcp?api_key=querysecret9&v=2",
             headers = { Authorization = "Bearer ${WEB_TOKEN}", ["X-Api-Key"] = "headersecret7" } },
} }))
local OVERLAY = {
  { name = "ghsrv", command = "gh-mcp", args = { "--token", "flagsecret5", "--verbose", "--api-key=eqsecret3" },
    env = { GH_TOKEN = "ghp_literalsecret1", REGION = "${REGION:-eu}" } },
  { name = "other", command = "other-mcp", env = { OTHER_TOKEN = "othersecret" } },
}
local MCP = { overlay = OVERLAY, home = HOME, root = ROOT, settings = { import = true, exclude = {} } }

local OUT = HOME .. "/out"
write(OUT .. "/AGENTS.md", "# Project agents\n\nHand-written notes stay.\n")
local rep, err = P.export({ role = "porter", spec = ROLE, dir = OUT, mcp = MCP })
ck(rep ~= nil, "export ran (" .. tostring(err) .. ")")
rep = rep or { skills = {}, skipped = {}, missing = {}, servers = {}, vars = {} }
eq(#rep.skills, 3, "three skills written")
eq(table.concat(rep.missing, ","), "nope_missing", "the unknown skill is reported missing")

-- ---- skills round-trip -------------------------------------------------------------------
local p1 = OUT .. "/.claude/skills/porter-one/SKILL.md"
local t1 = read(p1)
ck(t1 ~= nil, "porter_one is at .claude/skills/porter-one/SKILL.md")
ck(t1 and t1:find("allowed-tools: Read, Bash, MultiEdit, mcp__ghsrv__*", 1, true),
  "allowed-tools are written with Claude's names where Claude has one: " .. tostring(t1))
ck(t1 and t1:find("disable-model-invocation: true", 1, true), "a user-only skill says so")
local back, bname = S.parse_markdown(t1 or "")
ck(back ~= nil, "the exported file parses")
if back then
  eq(bname, "porter_one", "the name comes back")
  eq(back.description, one.description, "the description (quotes, colon, hash) comes back")
  eq(back.instructions, one.instructions, "the instructions come back")
  eq(table.concat(back.tools, ","), table.concat(one.tools, ","), "the allow-list comes back")
  eq(back.invocation, "user", "the invocation comes back")
  eq(back.verify, "port_check", "verify comes back")
  local pc = back.provides and back.provides.port_check
  eq(pc and pc.body, one.provides.port_check.body, "the provided tool's body comes back")
  eq(pc and pc.description, "Checks a port.", "and its description")
end
-- import it for real and load it
local name, where = S.import(t1 or "", "porter_copy", "round trip")
ck(name == "porter_copy", "skills.import takes it (" .. tostring(where) .. ")")
local copy = S.load("porter_copy")
ck(copy and copy.description == one.description and copy.provides and copy.provides.port_check,
  "the imported copy loads with its tool")

-- core's instructions are a function: rendered at export
local core_md = read(OUT .. "/.claude/skills/core/SKILL.md") or ""
local core_text = S.load("core").instructions()
ck(core_md:find(core_text, 1, true), "computed instructions are rendered into SKILL.md")

-- boggart's own reader of .claude/skills finds the exported skills
local CS = require("claudeskills")
local found = {}
for _, e in ipairs(CS.discover({ home = HOME .. "/nohome", root = OUT })) do found[e.name] = e end
ck(found.porter_one and found.porter_two and found.core, "claudeskills discovers the export")
if found.porter_two then
  local sk = CS.compile(found.porter_two)
  ck(sk and sk.description == "Second skill" and sk.instructions:find("Use the web.", 1, true),
    "and compiles it to the same text")
  eq(sk and table.concat(sk.tools, ","), "web_fetch,mcp__websrv__*", "with the same allow-list")
end

-- ---- AGENTS.md ----------------------------------------------------------------------
local agents = read(OUT .. "/AGENTS.md") or ""
ck(agents:find("Hand-written notes stay.", 1, true), "existing AGENTS.md content is kept")
ck(agents:find("## Role: porter", 1, true) and agents:find("You port things between agents.", 1, true),
  "the role's section has its system text")
ck(agents:find("`porter-one`", 1, true), "and lists its skills")

-- ---- .mcp.json ----------------------------------------------------------------------
local mtext = read(OUT .. "/.mcp.json") or ""
local doc = json.decode(mtext ~= "" and mtext or "{}")
local servers = doc.mcpServers or {}
ck(servers.ghsrv and servers.websrv, "the role's two servers are exported")
ck(servers.other == nil, "a server the role does not use is not")
for _, secret in ipairs({ "ghp_literalsecret1", "flagsecret5", "eqsecret3", "querysecret9", "headersecret7", "othersecret" }) do
  ck(not mtext:find(secret, 1, true), ".mcp.json does not hold " .. secret)
end
local gh = servers.ghsrv or {}
eq(gh.env and gh.env.GH_TOKEN, "${GHSRV_GH_TOKEN}", "a literal env secret becomes a reference")
eq(gh.env and gh.env.REGION, "${REGION:-eu}", "a reference the source had is kept")
eq(gh.args and table.concat(gh.args, " "), "--token ${GHSRV_TOKEN} --verbose --api-key=${GHSRV_API_KEY}",
  "flag secrets become references, other args stay")
local web = servers.websrv or {}
eq(web.headers and web.headers.Authorization, "Bearer ${WEB_TOKEN}", "a referenced header is kept")
eq(web.headers and web.headers["X-Api-Key"], "${WEBSRV_X_API_KEY}", "a literal header becomes a reference")
eq(web.url, "https://mcp.example.test/mcp?api_key=${WEBSRV_API_KEY}&v=2", "a query secret becomes a reference")
local vars = table.concat(rep.vars, ",")
for _, v in ipairs({ "GHSRV_GH_TOKEN", "REGION", "WEB_TOKEN", "WEBSRV_API_KEY" }) do
  ck(vars:find(v, 1, true), "the report lists " .. v .. " to set")
end
-- the exported file is one boggart reads back
local read_back = {}
for _, e in ipairs(require("mcpconfig").collect({ overlay = {}, home = HOME, root = OUT,
    settings = { import = true, exclude = {} } })) do
  if e.source == "project" then read_back[e.name] = e end
end
ck(read_back.ghsrv and read_back.websrv, "mcpconfig reads the exported .mcp.json")
ck(read_back.ghsrv and read_back.ghsrv.state == "skipped" and tostring(read_back.ghsrv.reason):find("GHSRV_", 1, true),
  "and wants the variable set before it connects: " .. tostring(read_back.ghsrv and read_back.ghsrv.reason))

-- ---- a second export replaces the section ---------------------------------------------
ROLE.system = "Version two."
P.export({ role = "porter", spec = ROLE, dir = OUT, mcp = MCP })
local agents2 = read(OUT .. "/AGENTS.md") or ""
local count = select(2, agents2:gsub("## Role: porter", ""))
eq(count, 1, "one section after a second export")
ck(agents2:find("Version two.", 1, true) and not agents2:find("You port things between agents.", 1, true),
  "replaced with the new text")
ck(agents2:find("Hand-written notes stay.", 1, true), "still keeping the hand-written part")

-- ---- the CLI: a named role -------------------------------------------------------------
sys.mkdir_p(bog.userdir .. "/lua/agents")
write(bog.userdir .. "/lua/agents/porter_cli.lua", "return { system = 'cli role', skills = { 'porter_two' } }")
package.loaded["agents.porter_cli"] = nil
local out, code = P.main({ "--role", "porter_cli", "--dir", HOME .. "/out2" })
eq(code, 0, "boggart export --role exits 0 (" .. tostring(out) .. ")")
ck(read(HOME .. "/out2/.claude/skills/porter-two/SKILL.md") ~= nil, "and writes the role's skill")
local _, ucode = P.main({})
eq(ucode, 2, "no --role is a usage error")
local _, ecode = P.main({ "--role", "no_such_role_x" })
eq(ecode, 1, "an unknown role is an error")

S.claude_opts = nil
if fails == 0 then
  io.write(string.format("ok  export_round_trip: %d checks\n", passes))
else
  io.write(string.format("FAIL export_round_trip: %d of %d checks failed\n", fails, fails + passes))
  os.exit(1)
end
