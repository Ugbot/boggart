-- mcp_config_import.lua -- importing MCP servers from Claude Code's config
-- (BPROJ-11 #6072/#6073) and named secrets in env/headers (BMUX-224 #6272).
--
-- Everything is a fixture under a private HOME: a ~/.claude.json with
-- user-scope and project-scope servers, an installed (and a disabled) plugin,
-- the overlay passed in directly. Never the real user's files.
--
--   precedence  overlay > project .mcp.json > ~/.claude.json project scope >
--               ~/.claude.json user scope > plugins; the loser is "shadowed"
--   expansion   ${VAR}, ${VAR:-default}, ${CLAUDE_PLUGIN_ROOT}; an unset one
--               skips the server and names the variable
--   sanitising  names to [A-Za-z0-9_-], control bytes dropped everywhere
--   sse         imported as the legacy SSE transport (BSWARM-79)
--   exclude     mcp.exclude; import=off reads only the overlay
--   llm-station a copy in Claude's config is skipped (boggart starts its own)
--   secrets     a stored secret stays ${NAME} in the spec (src/lmcp.c fills
--               it in), is refused in args, and is in no listing
--   down        an http server on a closed port, a mute http listener and a
--               mute stdio server are marked down within the deadline and
--               load() returns
--   scripted    `boggart tracker` connects none of them
local json = require("json")

local fails, passes = 0, 0
local function ck(c, m) if c then passes = passes + 1 else fails = fails + 1; io.write("FAIL: ", m, "\n") end end
local function eq(a, b, m) ck(a == b, m .. " (" .. tostring(a) .. " ~= " .. tostring(b) .. ")") end

local posix = package.config:sub(1, 1) == "/"
if not posix then io.write("mcp_config_import: skipped (POSIX only)\n"); os.exit(0) end

local function now() return require("uv").hrtime() / 1e9 end
local function write(path, s)
  sys.mkdir_p(path:match("^(.*)/[^/]*$"))
  local f = assert(io.open(path, "wb")); f:write(s); f:close()
end
local function sh(cmd)
  local p = io.popen(cmd .. " 2>&1"); local out = p:read("a"); p:close(); return out
end

local HOME = os.getenv("HOME")
ck(HOME and HOME ~= "" and not HOME:match("^/Users/[^/]+$") and not HOME:match("^/home/[^/]+$"),
  "running under a test HOME, not a real one: " .. tostring(HOME))
local SRC = sh("pwd"):gsub("%s+$", "")
-- A fresh fixture tree per run: the test HOME (and its store) outlives a run,
-- and a marker or an approval left by the last one must not pass this one.
local REAL_HOME = HOME
sys.rmtree(REAL_HOME .. "/runs")
HOME = REAL_HOME .. "/runs/" .. tostring(sys.pid())
sys.mkdir_p(HOME)

if bog.db then bog.db:close() end
bog.db = nil
bog.store.open()

local C = require("mcpconfig")

-- ---- fixtures ------------------------------------------------------------------
local ROOT = HOME .. "/proj"
sys.mkdir_p(ROOT .. "/.git")
local PLUG = HOME .. "/.claude/plugins/cache/mk/goodplug/1.0"
local DPLUG = HOME .. "/.claude/plugins/cache/mk/offplug/1.0"

write(HOME .. "/.claude.json", json.encode({
  mcpServers = {
    dup = { type = "stdio", command = "from-claude-user" },
    ["user srv\1:x"] = { type = "stdio", command = "echo", args = { "${HOME}/a", "${MCPI_UNSET:-fallback}" } },
    needsvar = { type = "stdio", command = "echo", args = { "${MCPI_DEFINITELY_UNSET}" } },
    old = { type = "sse", url = "http://127.0.0.1:1/sse" },
    weird = { type = "websocket", url = "ws://x" },
    ["llm-station"] = { command = "/opt/bin/llm-station", args = { "mcp" } },
    web = { type = "http", url = "https://user:pw@example.invalid/mcp?token=abc",
            headers = { Authorization = "Bearer ${MCPI_TOKEN}", ["X-Plain"] = "v" } },
    leaky = { type = "stdio", command = "echo", args = { "${MCPI_TOKEN}" } },
    envsecret = { type = "stdio", command = "echo", env = { TOKEN = "${MCPI_TOKEN}", PLAIN = "p" } },
    excluded_one = { command = "echo" },
  },
  projects = {
    [ROOT] = { mcpServers = { dup = { command = "from-claude-project" },
                              projonly = { command = "echo", args = { "p" } } } },
    ["/elsewhere"] = { mcpServers = { notmine = { command = "echo" } } },
  },
}))
write(ROOT .. "/.mcp.json", json.encode({ mcpServers = { dup = { command = "from-dot-mcp" } } }))
write(HOME .. "/.claude/plugins/installed_plugins.json", json.encode({
  version = 2,
  plugins = {
    ["goodplug@mk"] = { { scope = "user", installPath = PLUG, version = "1.0" } },
    ["offplug@mk"] = { { scope = "user", installPath = DPLUG, version = "1.0" } },
    ["otherproj@mk"] = { { scope = "project", projectPath = "/elsewhere", installPath = DPLUG } },
  },
}))
write(HOME .. "/.claude/settings.json", json.encode({ enabledPlugins = { ["goodplug@mk"] = true, ["offplug@mk"] = false } }))
write(PLUG .. "/.mcp.json", json.encode({ mcpServers = {
  tool = { command = "${CLAUDE_PLUGIN_ROOT}/bin/server", args = { "--root", "${CLAUDE_PLUGIN_ROOT}" } },
  dup = { command = "from-plugin" },
} }))
write(DPLUG .. "/.mcp.json", json.encode({ mcpServers = { nope = { command = "echo" } } }))

ck(auth and auth.set_secret, "the credential store has named secrets")
assert(auth.set_secret("MCPI_TOKEN", "s3cr3t-value"))
ck(auth.has_secret("MCPI_TOKEN"), "has_secret sees it")
ck(not auth.has_secret("MCPI_OTHER"), "has_secret does not invent one")
local names = auth.secret_names()
eq(#names, 1, "one secret name listed")
eq(names[1], "MCPI_TOKEN", "the name, not the value")
ck(select(2, auth.set_secret("bad name", "x")) ~= nil, "a bad secret name is refused")
ck(select(2, auth.set_secret("MCPI_NL", "a\nb")) ~= nil, "a value with a line break is refused")

-- the approval review names every ${NAME} the spec reads, the URL query and
-- header values included, and says which are stored secrets; never a value
do
  local rv = C.review({ url = "https://x.example/mcp?k=${MCPI_ENVVAR}&z=${MCPI_TOKEN}",
    headers = { Authorization = "Bearer ${MCPI_TOKEN}", ["X-Other"] = "${MCPI_DEF:-d}" } })
  ck(rv and rv:find("url: https://x.example/mcp", 1, true), "review: the URL without its query [" .. tostring(rv) .. "]")
  ck(rv and rv:find("headers: Authorization, X-Other", 1, true), "review: header names")
  ck(rv and rv:find("MCPI_ENVVAR (environment)", 1, true), "review: a variable read only in the URL query is named")
  ck(rv and rv:find("MCPI_TOKEN (stored secret)", 1, true), "review: a stored secret is named as one")
  ck(rv and rv:find("MCPI_DEF (environment)", 1, true), "review: a ${NAME:-default} reference is named")
  ck(rv and not rv:find("s3cr3t", 1, true), "review: no secret value")
  local rv2 = C.review({ command = "${CLAUDE_PLUGIN_ROOT}/bin/x", args = { "--k", "${MCPI_ARG}" }, env = { A = "${MCPI_TOKEN}" } })
  ck(rv2 and rv2:find("reads: CLAUDE_PLUGIN_ROOT (plugin dir), MCPI_ARG (environment), MCPI_TOKEN (stored secret)", 1, true),
    "review: command, args and env references in order [" .. tostring(rv2) .. "]")
  ck(not C.review({ command = "echo" }):find("reads:", 1, true), "review: no references, no reads line")
end

local overlay = { { name = "dup", command = "from-overlay" }, { name = "ovonly", command = "echo" }, "junk" }
local settings = { import = true, exclude = { excluded_one = true }, timeout_s = 5 }

-- ---- precedence ------------------------------------------------------------------
local entries, by = C.collect({ root = ROOT, overlay = overlay, settings = settings, home = HOME })
local function find(name, source)
  for _, e in ipairs(entries) do if e.name == name and (not source or e.source == source) then return e end end
end
eq(by.dup and by.dup.source, "overlay", "the overlay wins a name")
eq(by.dup.spec.command, "from-overlay", "the overlay spec is used as written")
eq(find("dup", "project").state, "shadowed", ".mcp.json's dup is shadowed")
eq(find("dup", "claude-project").state, "shadowed", "~/.claude.json project dup is shadowed")
eq(find("dup", "claude").state, "shadowed", "~/.claude.json user dup is shadowed")
eq(find("plugin_goodplug_dup").state, "ready", "a plugin's server has its own prefixed name")
eq(by.projonly and by.projonly.source, "claude-project", "project scope of ~/.claude.json is read for this root")
ck(not by.notmine, "another root's project servers are not read")
ck(not by.plugin_offplug_nope, "a plugin disabled in settings.json is not read")
ck(not find("nope"), "a project-scoped plugin for another root is not read")
local junk = false
for _, e in ipairs(entries) do if e.source == "overlay" and e.state == "skipped" then junk = true end end
ck(junk, "a malformed overlay entry is skipped, not fatal")

-- ---- expansion -------------------------------------------------------------------
local us = by.user_srv_x
ck(us ~= nil, "a name with a space, a control byte and a colon is sanitised to user_srv_x")
if us then
  eq(us.spec.args[1], REAL_HOME .. "/a", "${HOME} expands (from the environment)")
  eq(us.spec.args[2], "fallback", "${VAR:-default} takes the default when unset")
  ck(not us.raw_name:find("%c"), "the raw name loses its control byte")
end
local pt = by.plugin_goodplug_tool
eq(pt and pt.spec.command, PLUG .. "/bin/server", "${CLAUDE_PLUGIN_ROOT} expands in command")
eq(pt and pt.spec.args[2], PLUG, "${CLAUDE_PLUGIN_ROOT} expands in args")
local nv = find("needsvar")
eq(nv.state, "skipped", "an unset ${VAR} with no default skips the server")
ck(nv.reason and nv.reason:find("MCPI_DEFINITELY_UNSET", 1, true), "the reason names the variable")

-- ---- transports ------------------------------------------------------------------
local old = find("old")
eq(old.state, "ready", "an sse server is imported, not skipped")
eq(old.spec and old.spec.transport, "sse", "as the legacy SSE transport")
eq(old.spec and old.spec.url, "http://127.0.0.1:1/sse", "with its url")
eq(find("weird").state, "skipped", "an unknown transport is skipped")
local st = find("llm-station")
eq(st.state, "skipped", "Claude's llm-station is skipped")
ck(st.reason:find("boggart itself", 1, true), "because boggart starts its own")
eq(find("excluded_one").state, "excluded", "mcp.exclude keeps a server out")

-- ---- secrets ---------------------------------------------------------------------
local web = by.web
eq(web and web.spec.transport, "http", "http translated")
local hdr = table.concat(web.spec.headers, "|")
ck(hdr:find("Authorization: Bearer ${MCPI_TOKEN}", 1, true), "a stored secret stays a reference for C: " .. hdr)
ck(not hdr:find("s3cr3t", 1, true), "the secret value is not in the Lua spec")
eq(find("leaky").state, "skipped", "a secret in args is refused (it would show in ps)")
eq(by.envsecret.spec.env.TOKEN, "${MCPI_TOKEN}", "a secret in env stays a reference")
local d = C.describe(web)
ck(not d:find("token=", 1, true) and not d:find("pw@", 1, true), "describe drops the query and userinfo: " .. d)

-- ---- import=off ------------------------------------------------------------------
local off = C.collect({ root = ROOT, overlay = overlay, settings = { import = false, exclude = {}, timeout_s = 5 }, home = HOME })
local srcs = {}
for _, e in ipairs(off) do srcs[e.source] = true end
ck(srcs.overlay and not srcs.claude and not srcs.project and not srcs["plugin goodplug"],
  "import=off reads only the overlay")

-- settings from kv (`boggart config set`)
bog.store.kv_set("config.mcp.import", "off")
bog.store.kv_set("config.mcp.exclude", "a, b")
bog.store.kv_set("config.mcp.connect_timeout_s", "2")
local s2 = C.settings()
ck(s2.import == false and s2.exclude.a and s2.exclude.b and s2.timeout_s == 2, "settings read from kv")
bog.store.kv_del("config.mcp.import"); bog.store.kv_del("config.mcp.exclude")
bog.store.kv_del("config.mcp.connect_timeout_s")
local tc = require("threadconfig")
ck(tc.set_user("mcp.import", "off"), "boggart config set mcp.import off is accepted")
ck(not tc.set_user("mcp.import", "maybe"), "mcp.import takes on|off")
tc.set_user("mcp.import", nil)

-- ---- secrets reach the child, and no listing ---------------------------------------
do
  local out = HOME .. "/envdump"
  local names2, err = bog.mcphost.add({ name = "envcheck", command = "sh",
    args = { "-c", "printf '%s|%s' \"$TOKEN\" \"$PLAIN\" > " .. out .. "; exec python3 " .. SRC .. "/tests/mock_mcp.py" },
    env = { TOKEN = "${MCPI_TOKEN}", PLAIN = "plain-${NOT_A_SECRET}" }, timeout_s = 10 })
  ck(names2 ~= nil, "a stdio server with a secret in env connects (" .. tostring(err) .. ")")
  local f = io.open(out, "rb"); local got = f and f:read("a"); if f then f:close() end
  eq(got, "s3cr3t-value|plain-${NOT_A_SECRET}", "C substituted the stored secret into the child's env only")
  bog.mcphost.drop("envcheck")
  ck(not bog.mcphost.conns.envcheck and not bog.tools.registry["mcp__envcheck__echo"], "drop unregisters")
end

-- ---- a down server is marked down within the deadline ------------------------------
do
  -- a closed port: bind, read the port, close
  local okb, port = pcall(function()
    return tonumber(sh("python3 -c \"import socket;s=socket.socket();s.bind(('127.0.0.1',0));print(s.getsockname()[1])\""))
  end)
  -- a mute listener: accepts and never answers, gone after 8 s
  local pfile = HOME .. "/mute.port"
  os.execute(string.format("python3 -c \"import socket,time;s=socket.socket();s.bind(('127.0.0.1',0));s.listen(8);"
    .. "open('%s','w').write(str(s.getsockname()[1]));time.sleep(8)\" >/dev/null 2>&1 &", pfile))
  local mport
  for _ = 1, 50 do
    local f = io.open(pfile, "r")
    if f then mport = tonumber(f:read("a")); f:close() end
    if mport then break end
    os.execute("sleep 0.1")
  end
  ck(okb and port and mport, "fixture ports")
  local logs = {}
  local real_log = bog.log
  bog.log = function(s) logs[#logs + 1] = s end
  local t0 = now()
  bog.mcphost.status = {}
  -- load() with import off reads only the overlay; drive it with our own
  -- overlay through the package cache, the way mcp_servers is loaded
  package.loaded.mcp_servers = {
    { name = "closed", transport = "http", url = "http://127.0.0.1:" .. tostring(port) .. "/mcp" },
    { name = "mute", transport = "http", url = "http://127.0.0.1:" .. tostring(mport) .. "/mcp" },
    { name = "mutestdio", command = "sleep", args = { "30" } },
  }
  bog.store.kv_set("config.mcp.import", "off")
  bog.store.kv_set("config.mcp.connect_timeout_s", "1")
  local okl, lerr = pcall(bog.mcphost.load, { root = ROOT })
  local took = now() - t0
  bog.log = real_log
  bog.store.kv_del("config.mcp.import"); bog.store.kv_del("config.mcp.connect_timeout_s")
  package.loaded.mcp_servers = nil
  ck(okl, "load() returns (" .. tostring(lerr) .. ")")
  local rows = {}
  for _, r in ipairs(bog.mcphost.servers()) do rows[r.name] = r end
  eq(rows.closed and rows.closed.state, "down", "a closed port is marked down")
  eq(rows.mute and rows.mute.state, "down", "a mute http listener is marked down")
  eq(rows.mutestdio and rows.mutestdio.state, "down", "a mute stdio server is marked down")
  -- three servers, each within timeout (1 s) + 1 s
  ck(took < 3 * 2.0, string.format("all three down within their deadlines (%.2f s)", took))
  local saw = 0
  for _, l in ipairs(logs) do if l:find("is down", 1, true) then saw = saw + 1 end end
  eq(saw, 3, "each down server logs one line")
end

-- ---- ensure connects one server, by name ---------------------------------------------
do
  bog.mcphost.status = {}
  package.loaded.mcp_servers = {
    { name = "mockA", command = "python3", args = { SRC .. "/tests/mock_mcp.py" } },
    { name = "mockB", command = "python3", args = { SRC .. "/tests/mock_mcp.py" } },
  }
  bog.store.kv_set("config.mcp.import", "off")
  local n, e = bog.mcphost.ensure("mockA")
  ck(n and #n == 2, "ensure connects the named server (" .. tostring(e) .. ")")
  ck(bog.mcphost.conns.mockA and not bog.mcphost.conns.mockB, "and only that one")
  local n2, e2 = bog.mcphost.ensure("nosuch")
  ck(n2 == nil and tostring(e2):find("no MCP server named", 1, true), "ensure of an unknown name says so")
  local r, re = bog.mcphost.reconnect("mockA")
  ck(r and #r == 2, "reconnect drops and connects again (" .. tostring(re) .. ")")
  bog.mcphost.drop("mockA")
  bog.store.kv_del("config.mcp.import")
  package.loaded.mcp_servers = nil
end

-- ---- listings never carry a value --------------------------------------------------
do
  bog.mcphost.status = {}
  local logs = {}
  local real_log = bog.log
  bog.log = function(s) logs[#logs + 1] = s end
  -- web needs the network; keep it to listing by marking everything but web excluded
  local entries3 = C.collect({ root = ROOT, overlay = {}, settings = settings, home = HOME })
  for _, e in ipairs(entries3) do
    if e.state ~= "ready" and e.name then bog.mcphost.status[e.name] = { name = e.name, source = e.source,
      state = e.state, reason = e.reason, where = C.describe(e) } end
    if e.name == "web" then bog.mcphost.status.web = { name = "web", source = e.source, state = "down",
      reason = "x", where = C.describe(e) } end
  end
  bog.log = real_log
  local blob = json.encode(bog.mcphost.servers())
  ck(not blob:find("s3cr3t", 1, true), "GET /mcp/servers rows carry no secret")
  ck(not blob:find("token=abc", 1, true) and not blob:find("Bearer", 1, true), "no URL query and no header values")
  ck(not blob:find("%c"), "no control bytes in the rows")
  local lines = table.concat(logs, "\n")
  ck(not lines:find("s3cr3t", 1, true), "no secret in the log")
end

-- ---- scripted modes connect nothing at boot -----------------------------------------
local BIN = os.getenv("BOGGART_TEST_BIN")
if BIN and BIN ~= "" then
  local H2 = HOME .. "/h2"
  sys.mkdir_p(H2)
  local marker = H2 .. "/spawned"
  write(H2 .. "/.claude.json", json.encode({ mcpServers = {
    spy = { command = "sh", args = { "-c", "touch " .. marker .. "; exec python3 " .. SRC .. "/tests/mock_mcp.py" } },
  } }))
  local env = string.format("env -u BOGGART_HOME -u CLAUDE_CONFIG_DIR HOME=%q ", H2)
  sh("cd " .. ROOT .. " && " .. env .. BIN .. " tracker list </dev/null")
  ck(sys.stat(marker) == nil, "boggart tracker spawned no imported server")
  local out = sh("cd " .. ROOT .. " && " .. env .. BIN .. " mcp servers --json </dev/null")
  local okj, doc = pcall(json.decode, out)
  ck(okj and type(doc) == "table" and doc.servers, "boggart mcp servers --json parses: " .. out:sub(1, 200))
  local spy
  for _, r in ipairs(okj and doc.servers or {}) do if r.name == "spy" then spy = r end end
  eq(spy and spy.source, "claude", "it lists the imported server with its source")
  ck(sys.stat(marker) == nil, "listing spawned nothing")
  out = sh("cd " .. ROOT .. " && " .. env .. BIN .. " mcp servers --probe </dev/null")
  ck(out:find("spy", 1, true) and out:find("connected 2 tools", 1, true), "--probe connects it: " .. out:sub(1, 300))
  ck(sys.stat(marker) ~= nil, "--probe did spawn it")
  -- secret set reads stdin; the value never comes back
  out = sh("cd " .. ROOT .. " && printf 'v4lue\\n' | " .. env .. BIN .. " mcp secret set CLI_TOK")
  ck(out:find("stored secret CLI_TOK", 1, true), "mcp secret set: " .. out)
  out = sh(env .. BIN .. " mcp secret list </dev/null")
  ck(out:find("CLI_TOK", 1, true) and not out:find("v4lue", 1, true), "mcp secret list shows names only")
else
  io.write("mcp_config_import: binary half skipped (BOGGART_TEST_BIN unset)\n")
end

auth.set_secret("MCPI_TOKEN", "")
ck(not auth.has_secret("MCPI_TOKEN"), "an empty value clears a secret")

if fails == 0 then
  io.write(string.format("ok  mcp_config_import: %d checks\n", passes))
else
  io.write(string.format("FAIL mcp_config_import: %d of %d checks failed\n", fails, fails + passes))
  os.exit(1)
end
