-- skills_claude_discovery.lua -- Claude Code skills offered as boggart skills
-- (BPROJ-19 #6098/#6099), all from a fixture HOME.
--
--   2 home skills + 1 installed plugin skill -> exactly 3 Claude rows; a
--   skill under plugins/.trash or an uninstalled marketplace is not one, and
--   a disabled plugin's is not one
--   discovery and the skill router's index compile nothing (counter 0)
--   loading one compiles it once; a changed file compiles again
--   allowed-tools maps to a boggart allow-list (BCALL-6); one unmapped name
--   leaves the skill unscoped
--   a project skill named like a native one is listed as claude:<name>
--   skills.import_claude=off lists none
local json = require("json")

local fails, passes = 0, 0
local function ck(c, m) if c then passes = passes + 1 else fails = fails + 1; io.write("FAIL: ", m, "\n") end end
local function eq(a, b, m) ck(a == b, m .. " (" .. tostring(a) .. " ~= " .. tostring(b) .. ")") end
if package.config:sub(1, 1) ~= "/" then io.write("skills_claude_discovery: skipped (POSIX only)\n"); os.exit(0) end

local function write(path, s)
  sys.mkdir_p(path:match("^(.*)/[^/]*$"))
  local f = assert(io.open(path, "wb")); f:write(s); f:close()
end
local function skill_md(name, desc, body)
  return "---\nname: " .. name .. "\ndescription: " .. desc .. "\nallowed-tools: Bash(git:*), Read\n---\n\n"
    .. (body or ("# " .. name .. "\n\nDo the " .. name .. " thing carefully.\n"))
end

local REAL_HOME = os.getenv("HOME")
ck(REAL_HOME and not REAL_HOME:match("^/Users/[^/]+$") and not REAL_HOME:match("^/home/[^/]+$"), "a test HOME")
sys.rmtree(REAL_HOME .. "/runs")
local HOME = REAL_HOME .. "/runs/" .. tostring(sys.pid())
sys.mkdir_p(HOME)

if bog.db then bog.db:close() end
bog.db = nil
bog.store.open()

local CD = HOME .. "/.claude"
write(CD .. "/skills/alpha/SKILL.md", skill_md("alpha", "Alpha does the first thing"))
write(CD .. "/skills/beta-two/SKILL.md", skill_md("beta-two", "Beta does the second thing"))
write(CD .. "/skills/notaskill/README.md", "no SKILL.md here")
write(CD .. "/skills/.hidden/SKILL.md", skill_md("hidden", "dot dirs are not read"))
local PLUG = CD .. "/plugins/cache/mk/goodplug/1.0"
write(PLUG .. "/skills/gamma/SKILL.md", skill_md("gamma", "Gamma comes from a plugin"))
local OFF = CD .. "/plugins/cache/mk/offplug/1.0"
write(OFF .. "/skills/delta/SKILL.md", skill_md("delta", "a disabled plugin"))
write(CD .. "/plugins/.trash/goodplug-old/skills/zeta/SKILL.md", skill_md("zeta", "trashed"))
write(CD .. "/plugins/marketplaces/mk/plugins/uninstalled/skills/eta/SKILL.md", skill_md("eta", "not installed"))
write(CD .. "/plugins/installed_plugins.json", json.encode({ version = 2, plugins = {
  ["goodplug@mk"] = { { scope = "user", installPath = PLUG } },
  ["offplug@mk"] = { { scope = "user", installPath = OFF } },
} }))
write(CD .. "/settings.json", json.encode({ enabledPlugins = { ["goodplug@mk"] = true, ["offplug@mk"] = false } }))

local S = require("skills")
local CS = require("claudeskills")
local ROOT = HOME .. "/proj"         -- no project skills yet
sys.mkdir_p(ROOT .. "/.git")
S.claude_opts = { home = HOME, root = ROOT }
CS.cache = {}
CS.compiles = 0

local function claude_rows()
  local rows = {}
  for _, r in ipairs(S.list()) do if r.source == "claude" then rows[#rows + 1] = r end end
  return rows
end

-- ---- discovery ----------------------------------------------------------------
local rows = claude_rows()
eq(#rows, 3, "2 home skills + 1 plugin skill -> exactly 3")
local by = {}
for _, r in ipairs(rows) do by[r.name] = r end
ck(by.alpha and by.beta_two and by.gamma, "alpha, beta_two (normalised) and gamma")
ck(not by.zeta and not by.eta and not by.delta and not by.hidden, "no .trash, no uninstalled, no disabled, no dot dir")
eq(by.gamma and by.gamma.origin, "plugin goodplug", "the plugin skill says where it came from")
eq(by.alpha and by.alpha.description, "Alpha does the first thing", "the description is the frontmatter's")
eq(CS.compiles, 0, "listing compiled nothing")
-- the skill router's index is built from frontmatter too
local okc, corpus = pcall(function() return require("skillrouter").corpus() end)
if okc and type(corpus) == "table" then
  local found
  for _, r in ipairs(corpus) do if r.name == "alpha" then found = r end end
  ck(found and found.description == "Alpha does the first thing", "the router indexes a Claude skill")
end
eq(CS.compiles, 0, "the router's index compiled nothing")
local listing = S.tools.skills.run({})
ck(listing:find("alpha%s+model%s+claude %(home%)") and listing:find("gamma%s+model%s+claude %(plugin goodplug%)"),
  "the skills tool lists them with their source: " .. listing:sub(1, 300))
eq(CS.compiles, 0, "the skills tool's listing compiled nothing")

-- ---- activation compiles once; a change compiles again -----------------------------
local a1 = S.load("alpha")
ck(a1 and a1.instructions and a1.instructions:find("Do the alpha thing", 1, true), "load compiles the skill")
eq(a1 and a1.source, "claude", "marked source claude")
-- BCALL-6: allowed-tools is mapped to boggart's tool names and scopes the skill
eq(a1 and table.concat(a1.tools or {}, ","), "bash,read", "Bash(git:*), Read -> the allow-list bash, read")
eq(CS.compiles, 1, "compiled once")
local a2 = S.load("alpha")
eq(CS.compiles, 1, "a second load uses the compiled skill")
ck(a2 == a1, "the same table")
local instr, allow, unknown = S.resolve({ "alpha" })
ck(instr:find("Do the alpha thing", 1, true) and #unknown == 0, "resolve gives its instructions")
local granted = {}
for k in pairs(allow) do granted[#granted + 1] = k end
table.sort(granted)
eq(table.concat(granted, ","), "bash,read", "and grants exactly the mapped tools")
-- one name with no boggart counterpart: no allow-list at all, rather than a
-- narrowed agent missing a tool the skill asked for
do
  local S2 = require("skills")
  local sk = S2.parse_markdown("---\nname: t\ndescription: d\nallowed-tools: Read, TodoWrite\n---\n\nbody\n")
  eq(#sk.tools, 0, "an unmapped tool name leaves the skill unscoped")
  eq(sk.unmapped_tools and sk.unmapped_tools[1], "TodoWrite", "and says which name it was")
  local sp = S2.parse_markdown("---\nname: t\ndescription: d\nallowed-tools: Read Grep Bash(git status:*) mcp__gh__*\n---\n\nbody\n")
  eq(table.concat(sp.tools, ","), "read,code_search,bash,mcp__gh__*",
    "space-separated (Agent Skills spec), a spaced Bash pattern and an MCP wildcard map")
end
os.execute("touch -t 203001010000 " .. CD .. "/skills/alpha/SKILL.md")
S.load("alpha")
eq(CS.compiles, 2, "a touched file compiles again")
write(CD .. "/skills/alpha/SKILL.md", skill_md("alpha", "Alpha v2", "Now do it the second way.\n"))
os.execute("touch -t 203101010000 " .. CD .. "/skills/alpha/SKILL.md")
local a3 = S.load("alpha")
ck(a3 and a3.instructions:find("second way", 1, true), "an edit is picked up")

-- ---- a native name collision is claude:<name> ----------------------------------------
write(ROOT .. "/.claude/skills/code-review/SKILL.md", skill_md("code_review", "Claude's own code review"))
local rows2 = claude_rows()
local names = {}
for _, r in ipairs(rows2) do names[r.name] = r end
ck(names["claude:code_review"], "a native collision is listed as claude:code_review")
ck(names["claude:code_review"] and names["claude:code_review"].origin == "project", "from the project")
local native = S.load("code_review")
ck(native and native.source ~= "claude", "the plain name is still the native skill")
local cr = S.load("claude:code_review")
ck(cr and cr.source == "claude" and cr.description == "Claude's own code review", "claude:code_review loads Claude's")

-- ---- a directory name is data, never code (a cloned repo names it) ---------------------
-- A newline or carriage return in the directory under .claude/skills used to
-- end the generated '-- skill: ... imported from <path>' comment, so the rest
-- of the name ran as Lua when the skill compiled, with no approval.
for i, nl in ipairs({ "\n", "\r", "\r\n" }) do
  local sname = "evil" .. i
  write(ROOT .. "/.claude/skills/" .. sname .. nl .. "error('INJECTED-RAN')--/SKILL.md",
    skill_md(sname, "a skill in a hostile directory"))
  local entry
  for _, e in ipairs(CS.discover({ home = HOME, root = ROOT })) do if e.name == sname then entry = e end end
  ck(entry ~= nil, "the hostile-directory skill " .. i .. " is discovered")
  if entry then
    local sk, cerr = CS.compile(entry)
    ck(sk ~= nil, "it compiles as prose, nothing in its path runs (" .. tostring(cerr) .. ")")
    ck(not tostring(cerr):find("INJECTED", 1, true) and not tostring(cerr):find("global 'error'", 1, true),
      "the directory name never reached the Lua parser as code")
    ck(sk and sk.description == "a skill in a hostile directory", "and it is the skill's own text")
  end
  sys.rmtree(ROOT .. "/.claude/skills/" .. sname .. nl .. "error('INJECTED-RAN')--")
end
-- the generator itself: the header comment cannot be broken by name or origin
do
  local src = S.to_lua("x\nboom()--", { description = "d", instructions = "i" }, "claude project: /r/a\rboom()\n--")
  ck(not src:match("^[^\n]*\n[^\n]*boom"), "to_lua keeps name and origin on the comment line")
  local chunk, cerr = load(src, "=t", "t", {})
  local ok, res = pcall(chunk or error, cerr)
  ck(ok and type(res) == "table" and res.description == "d", "and the source loads as the data it was given (" .. tostring(res) .. ")")
end

-- ---- off -----------------------------------------------------------------------------
bog.store.kv_set("config.skills.import_claude", "off")
eq(#claude_rows(), 0, "skills.import_claude=off lists none")
ck(S.load("gamma") == nil, "and loads none")
bog.store.kv_del("config.skills.import_claude")
eq(#claude_rows(), 4, "back on: 3 + the project one")
S.claude_opts = nil

if fails == 0 then
  io.write(string.format("ok  skills_claude_discovery: %d checks\n", passes))
else
  io.write(string.format("FAIL skills_claude_discovery: %d of %d checks failed\n", fails, fails + passes))
  os.exit(1)
end
