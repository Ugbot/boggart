-- tests/codemode_pack.lua -- packs/codemode and the client registrations
-- (BBONE-116: BBONE-164, BBONE-165, BBONE-166).
--
-- Checks:
--   * pack:codemode, found on BOGGART_PACK_PATH in this tree, loads as an
--     extension at its manifest's version; the loader activates its skill and
--     its entry registers `boggart codemode`
--   * packs/VERSIONS has the pack's files under its version
--   * config snippets for claude, codex and json name the binary and
--     `mcp --code-mode`; a path with quotes and spaces stays one word / one
--     string; an unknown client or a bad server name is refused
--   * the Claude Code plugin: plugin.json and the marketplace parse and point
--     at each other, .mcp.json starts the launcher with --code-mode, the skill
--     has its front matter
--   * end to end (POSIX): `boggart codemode config codex` and `check` through
--     the real binary; the plugin's launcher finds boggart through
--     BOGGART_BIN and serves the four code-mode tools, and with no boggart it
--     exits 127 saying how to install one
local json = require("json")
local fails = 0
local function ck(ok, msg) if not ok then fails = fails + 1; io.write("  FAIL: ", msg, "\n") end end
local function eq(a, b, msg) ck(a == b, string.format("%s (got %s, want %s)", msg, tostring(a), tostring(b))) end
local function slurp(p)
  local f = io.open(p, "rb"); if not f then return nil end
  local s = f:read("a"); f:close(); return s
end

local cwd = io.popen("pwd"):read("l")
local packs = cwd .. "/packs"
local ext = require("ext")
local loader = require("extensions.loader")

-- ---- the pack ----------------------------------------------------------------
local manifest = assert(loader.read_manifest(packs .. "/codemode"))
local env = function(k)
  if k == "BOGGART_EXTENSIONS" then return "pack:codemode" end
  if k == "BOGGART_PACK_PATH" then return packs end
end
local rec = ext.load(bog, { mode = "eval", quiet = true, env = env })[1]
eq(rec and rec.ok, true, "pack:codemode loads [" .. tostring(rec and rec.error) .. "]")
eq(rec and rec.version, manifest.version, "at its manifest's version")
eq(loader.active().codemode, manifest.version, "the loader activated the pack's declared parts")
-- A home that has this version refuses other files under the same number, so
-- a changed pack needs a new one. Only an older home shows that; packs/VERSIONS
-- shows it here.
local installed = assert(loader.install(packs .. "/codemode"))
local line = ("codemode %s %s"):format(installed.version, installed.hash)
ck(("\n" .. (slurp("packs/VERSIONS") or "")):find("\n" .. line .. "\n", 1, true),
   "packs/VERSIONS has these files under another version or not at all: give packs/codemode a new version and add\n    " .. line)
local _, allow, unknown = require("skills").resolve({ "codemode" })
ck(not (unknown and #unknown > 0), "the codemode skill resolves")
ck(allow and (allow.lua or (type(allow[1]) == "string" and table.concat(allow, ","):find("lua", 1, true))),
   "and grants the lua tool")
ck(bog.modes.get("codemode") ~= nil, "the entry registered `boggart codemode`")

-- ---- snippets ----------------------------------------------------------------
local C = dofile(packs .. "/codemode/clients.lua")
local odd = "/opt/my tools/it's \"here\"/boggart"
do
  local s = assert(C.snippet("codex", odd))
  ck(s:find("[mcp_servers.boggart-code]", 1, true), "codex: a server table")
  ck(s:find('command = "/opt/my tools/it\'s \\"here\\"/boggart"', 1, true), "codex: the path is one escaped TOML string [" .. s .. "]")
  ck(s:find('args = ["mcp", "--code-mode", "--pane"]', 1, true), "codex: args are mcp --code-mode --pane")
  ck(s:find('env_vars = ["BOGGART_SOCKET", "BOGGART_PANE_ID", "BOGGART_PANE_TOKEN"', 1, true),
     "codex: the pane's variables are passed on [" .. s .. "]")
  ck(s:find("tool_timeout_sec = 60", 1, true), "codex: a per-call limit longer than exec's 30 s hold")
end
do
  local s = assert(C.snippet("claude", odd))
  ck(s:find("-- '/opt/my tools/it'\\''s \"here\"/boggart' mcp --code-mode", 1, true),
     "claude: the add command quotes the path as one shell word [" .. s .. "]")
  s = assert(C.snippet("claude", "/usr/local/bin/boggart", "bc"))
  ck(s:find("claude mcp add -s user bc -- /usr/local/bin/boggart mcp --code-mode", 1, true), "claude: the add command [" .. s .. "]")
  local j = json.decode(s:match("\n(%{.*%})%s*$"))
  eq(j.mcpServers.bc.command, "/usr/local/bin/boggart", "claude: the .mcp.json form names the binary")
end
do
  local j = json.decode(assert(C.snippet("json", odd)))
  eq(j.mcpServers["boggart-code"].command, odd, "json: the path round-trips")
  eq(table.concat(j.mcpServers["boggart-code"].args, " "), "mcp --code-mode --pane", "json: args")
end
local s, err = C.snippet("vim", "/b")
ck(s == nil and tostring(err):find("unknown client 'vim'", 1, true), "an unknown client is refused: " .. tostring(err))
s, err = C.snippet("codex", "/b", "a b]")
ck(s == nil and tostring(err):find("server name", 1, true), "a server name that would break the TOML key is refused")

-- ---- the Claude Code plugin --------------------------------------------------
local plugin = cwd .. "/editors/claude-code"
local pj = json.decode(assert(slurp(plugin .. "/.claude-plugin/plugin.json"), "plugin.json"))
eq(pj.name, "boggart", "plugin.json names the plugin")
local mk = json.decode(assert(slurp(cwd .. "/.claude-plugin/marketplace.json"), "marketplace.json"))
local entry
for _, p in ipairs(mk.plugins or {}) do if p.name == pj.name then entry = p end end
eq(entry and entry.source, "./editors/claude-code", "the marketplace lists the plugin at its directory")
local mcp = json.decode(assert(slurp(plugin .. "/.mcp.json"), ".mcp.json")).mcpServers["boggart-code"]
eq(mcp and mcp.command, "${CLAUDE_PLUGIN_ROOT}/bin/boggart-mcp", ".mcp.json starts the plugin's launcher")
eq(mcp and table.concat(mcp.args, " "), "--code-mode", "in code mode")
local skill = slurp(plugin .. "/skills/code-mode/SKILL.md") or ""
ck(skill:match("^%-%-%-\nname: code%-mode\ndescription: [^\n]+\n%-%-%-\n"), "the skill has name and description front matter")
for _, t in ipairs({ "exec", "wait", "cancel", "end_task", "next_cursor" }) do
  ck(skill:find(t, 1, true), "the skill teaches " .. t)
end

-- ---- end to end ----------------------------------------------------------------
local bin = os.getenv("BOGGART_TEST_BIN")
if not (bin and bin ~= "" and package.config:sub(1, 1) == "/") then
  io.write("codemode_pack: end-to-end part skipped (needs BOGGART_TEST_BIN and a POSIX shell)\n")
else
  local function sh(cmd)
    local p = io.popen(cmd .. " 2>&1; echo \"EXIT=$?\"", "r")
    local out = p:read("a"); p:close()
    return out, tonumber(out:match("EXIT=(%d+)%s*$"))
  end
  local penv = string.format("env -u BOGGART_NO_EXTENSIONS -u BOGGART_SAFE BOGGART_PACK_PATH=%q BOGGART_EXTENSIONS=pack:codemode", packs)
  local out, code = sh(string.format("cd %q && %s %q codemode config codex", cwd, penv, bin))
  eq(code, 0, "`boggart codemode config codex` exits 0 [" .. out .. "]")
  ck(out:find("[mcp_servers.boggart-code]", 1, true), "and prints the server table")
  out, code = sh(string.format("cd %q && %s %q codemode config nope", cwd, penv, bin))
  eq(code, 2, "an unknown client is a usage error")
  out, code = sh(string.format("cd %q && %s %q codemode check --bin %q", cwd, penv, bin, bin))
  eq(code, 0, "`boggart codemode check` passes against this binary [" .. out .. "]")
  ck(out:find("ok%s+exec%s+status done"), "and ran a program through exec")
  out, code = sh(string.format("cd %q && %s %q codemode check --bin /nonexistent/boggart", cwd, penv, bin))
  eq(code, 1, "check fails when the binary is not there")
  ck(out:find("FAIL initialize", 1, true), "and names the step [" .. out .. "]")

  -- The launcher, as Claude Code runs it: stdin is the client.
  local req = os.tmpname()
  local f = assert(io.open(req, "wb"))
  f:write(json.encode({ jsonrpc = "2.0", id = 1, method = "initialize", params = { protocolVersion = "2025-06-18" } }), "\n")
  f:write(json.encode({ jsonrpc = "2.0", id = 2, method = "tools/list", params = {} }), "\n")
  f:close()
  local p = io.popen(string.format("cd %q && BOGGART_BIN=%q %q --code-mode < %q 2>/dev/null",
    cwd, bin, plugin .. "/bin/boggart-mcp", req), "r")
  local names = {}
  for line in p:read("a"):gmatch("[^\n]+") do
    local okd, m = pcall(json.decode, line)
    if okd and type(m) == "table" and m.id == 2 then
      for _, t in ipairs(m.result.tools) do names[#names + 1] = t.name end
    end
  end
  p:close()
  table.sort(names)
  eq(table.concat(names, ","), "cancel,end_task,exec,show_required_actions,wait", "the plugin launcher serves the code-mode tools")
  os.remove(req)

  -- In a pane of a serve it asks for that serve's code mode, of a boggart
  -- that has it.
  for _, c in ipairs({ { "[--code-mode] [--pane [--spare]]", "mcp --code-mode --pane --spare" },
                       { "[--code-mode] [--pane]", "mcp --code-mode --pane" }, { "[--code-mode]", "mcp --code-mode" } }) do
    local stub = os.tmpname()
    f = assert(io.open(stub, "wb"))
    f:write("#!/bin/sh\n[ \"$2\" = --help ] && { echo '", c[1], "' >&2; exit 0; }\necho \"$*\"\n"); f:close()
    sh(string.format("chmod 700 %q", stub))
    out = sh(string.format("BOGGART_PANE_TOKEN=x BOGGART_BIN=%q /bin/sh %q --code-mode < /dev/null", stub, plugin .. "/bin/boggart-mcp"))
    eq(out:match("^([^\n]*)"), c[2], "the launcher in a pane, for a boggart whose help says " .. c[1])
    out = sh(string.format("env -u BOGGART_PANE_TOKEN BOGGART_BIN=%q /bin/sh %q --code-mode < /dev/null", stub, plugin .. "/bin/boggart-mcp"))
    eq(out:match("^([^\n]*)"), "mcp --code-mode", "and outside one")
    os.remove(stub)
  end

  -- No boggart anywhere it looks: a clear reason and 127, not a hang.
  local empty = os.tmpname(); os.remove(empty); sys.mkdir_p(empty)
  local installed = false
  for _, c in ipairs({ "/opt/homebrew/bin/boggart", "/usr/local/bin/boggart", "/usr/bin/boggart", "/bin/boggart" }) do
    if sys.stat(c) then installed = true end
  end
  if installed then
    io.write("  skip: a system-wide boggart exists, so the not-found path cannot be reached\n")
  else
    out, code = sh(string.format("env -u BOGGART_BIN HOME=%q BOGGART_PREFIX=%q PATH=/usr/bin:/bin /bin/sh %q --code-mode < /dev/null",
      empty, empty, plugin .. "/bin/boggart-mcp"))
    eq(code, 127, "the launcher exits 127 when boggart is not found [" .. out .. "]")
    ck(out:find("boggart-mcp: boggart is not installed", 1, true) and out:find("BOGGART_BIN", 1, true),
       "and says where it looked and how to point it at a binary")
  end
  out, code = sh(string.format("BOGGART_BIN=%q /bin/sh %q < /dev/null", empty, plugin .. "/bin/boggart-mcp"))
  eq(code, 127, "BOGGART_BIN naming a directory is refused")
  sys.rmtree(empty)
end

if fails == 0 then
  io.write("ok  codemode_pack: pack loads, client snippets, plugin layout, launcher\n")
else
  io.write(string.format("FAIL codemode_pack: %d check(s) failed\n", fails))
  os.exit(1)
end
