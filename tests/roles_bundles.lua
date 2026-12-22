-- roles_bundles.lua -- role bundles over the catalog (BTEAM-69, lua/roles.lua).
--
--   membership is a bitset over an append-only catalog index: a role written
--   before the catalog grew (past a 32-bit word) decodes to the same members,
--   and old indices never move
--   a session running as a role is offered only the role's set, and a tool
--   outside it is refused at dispatch, by the agent record's own invocation
--   context and by the REPL's / -p's run_tool alike
--   a role that has gone stops the turn instead of widening to every tool
--   end to end: `boggart role create`, then `-p --role R --output-format
--   json` against a stand-in Messages API: the request carries only the
--   role's tools, a call outside it is refused, the result names the role,
--   and an unknown --role exits 2 before any request
--   `boggart export --role` reads a role bundle and writes its mcp: servers
local json = require("json")

local fails, passes = 0, 0
local function ck(c, m) if c then passes = passes + 1 else fails = fails + 1; io.write("FAIL: ", m, "\n") end end
local function eq(a, b, m) ck(a == b, m .. " (" .. tostring(a) .. " ~= " .. tostring(b) .. ")") end
local function oneline(s) return (tostring(s or ""):gsub("\n", " | "):sub(1, 300)) end

bog.userdir = os.tmpname() .. "_boggart_role_bundles"
sys.mkdir_p(bog.userdir)
if bog.db then bog.db:close() end
bog.db = nil
bog.store.open()

local R = require("roles")
local thread = require("thread")

-- ---- bitsets ------------------------------------------------------------------------
do
  local b = {}
  R.bit_set(b, 0, true); R.bit_set(b, 31, true); R.bit_set(b, 40, true)
  local hex = R.encode_bits(b)
  eq(hex, "8000000100000100", "two words, low bits first")
  local d = R.decode_bits(hex)
  ck(R.bit_test(d, 0) and R.bit_test(d, 31) and R.bit_test(d, 40), "round trip keeps the bits")
  ck(not R.bit_test(d, 1) and not R.bit_test(d, 200), "and no others")
  local other = {}; R.bit_set(other, 40, true)
  ck(R.intersects(d, other), "a shared bit intersects")
  local none = {}; R.bit_set(none, 41, true)
  ck(not R.intersects(d, none), "no shared bit, no intersection")
  R.bit_set(b, 40, false); R.bit_set(b, 31, false); R.bit_set(b, 0, false)
  eq(R.encode_bits(b), "", "cleared words are trimmed")
end

-- ---- records and a growing catalog --------------------------------------------------
local reader, err = R.create({ name = "reader", members = { "tool:read", "tool:code_search", "mcp:ghsrv" } })
ck(reader ~= nil, "create (" .. tostring(err) .. ")")
reader = reader or { members = {}, tools = {}, mcp = {}, skills = {} }
eq(table.concat(reader.tools, ","), "code_search,read", "the role's tools")
eq(table.concat(reader.mcp, ","), "ghsrv", "the role's servers")
eq(reader.version, 1, "a new role is v1")
local read_bit = R.index_of("tool:read", false)
ck(read_bit ~= nil, "tool:read has a bit")

local nope, nerr = R.create({ name = "typo", members = { "skill:no_such_skill_here" } })
ck(nope == nil and tostring(nerr):find("no skill", 1, true), "an unknown skill is refused")
ck(R.get("typo") == nil, "and leaves no empty role behind")
ck(R.create({ name = "reader" }) == nil, "a second role of one name is refused")

-- the catalog grows past the first word
for i = 1, 40 do assert(R.index_of("tool:grown_" .. i, true)) end
eq(R.index_of("tool:read", false), read_bit, "an old index does not move when the catalog grows")
local again = R.get("reader")
eq(table.concat(again.members, ","), "mcp:ghsrv,tool:code_search,tool:read", "the role decodes to the same members")
local late = R.change("reader", { "tool:grown_40" }, true)
ck(late and R.has(late, "tool:grown_40"), "a member past the first word is held")
ck(R.index_of("tool:grown_40", false) >= 32, "and its bit is in the second word")
eq(late and late.version, 2, "a change bumps the version")
late = R.change("reader", { "tool:grown_40" }, false)
eq(late and late.version, 3, "removing bumps it again")
ck(not R.has(late, "tool:grown_40"), "removed")
local same = R.change("reader", { "tool:read" }, true)
eq(same and same.version, 3, "adding a member already held changes nothing")
local listed = R.list()
eq(#listed, 1, "one role listed")

-- ---- a session running as a role ------------------------------------------------------
do
  local sess = { id = 9101, messages = {}, model = "m" }
  local r = assert(R.use(sess, "reader"))
  eq(sess.role, "reader", "the session holds the role")
  eq(r.name, "reader", "use returns the role")
  local rec = thread.session_agent(sess, nil, "hello")
  eq(rec.role, "reader", "the agent record is the role's")
  local names = {}
  for _, t in ipairs(rec.opts.tools()) do names[#names + 1] = t.name end
  table.sort(names)
  eq(table.concat(names, ","), "code_search,read", "offered: exactly the role's registered tools")
  local res = rec.opts.run_tool("bash", { command = "echo hi" })
  ck(tostring(res):find("permission_error", 1, true) ~= nil,
     "bash outside the role is refused at dispatch (" .. oneline(res) .. ")")

  -- the REPL / -p path keeps its own run_tool; the role still bounds it
  local ran = {}
  local opts = { run_tool = function(name) ran[#ran + 1] = name; return "ok" end }
  thread.adopt_session_agent(opts, sess, "hello", { mode = "auto" })
  local out = opts.run_tool("write", { path = "x", content = "y" })
  ck(tostring(out):find("not in role 'reader'", 1, true) ~= nil, "adopted run_tool refuses write (" .. oneline(out) .. ")")
  eq(opts.run_tool("read", { path = "x" }), "ok", "and runs read")
  eq(table.concat(ran, ","), "read", "only the role's tool reached the inner run_tool")

  -- /role off: back to the whole registry
  ck(R.use(sess, "off"), "/role off")
  eq(sess.role, nil, "the session has no role")
  local free = thread.session_agent(sess, nil, "hello")
  eq(free.role, nil, "a record with no role")
  ck(#free.opts.tools() > 2, "without a role, more than the role's two tools are offered")

  -- a role deleted under a session stops its turn
  assert(R.create({ name = "gone", members = { "tool:read" } }))
  assert(R.use(sess, "gone"))
  assert(R.delete("gone"))
  local okg, gerr = pcall(thread.session_agent, sess, nil, "hello")
  ck(not okg and tostring(gerr):find("no longer exists", 1, true), "a deleted role fails the turn")
  local okadopt = pcall(thread.adopt_session_agent, {}, sess, "hi", {})
  ck(not okadopt, "and the REPL/-p path does not fall back to every tool")
  sess.role = nil

  -- an empty role offers nothing (it never means "everything")
  assert(R.create({ name = "empty" }))
  assert(R.use(sess, "empty"))
  local erec = thread.session_agent(sess, nil, "hello")
  eq(#erec.opts.tools(), 0, "an empty role is offered no tools")
  sess.role = nil

  -- a role's model applies unless the caller keeps its own
  assert(R.create({ name = "modelled", model = "role-model", members = { "tool:read" } }))
  local s2 = { messages = {}, model = "mine" }
  R.use(s2, "modelled", { keep_model = true })
  eq(s2.model, "mine", "keep_model keeps the session's model")
  R.use(s2, "modelled")
  eq(s2.model, "role-model", "otherwise the role's model applies")
  ck(R.use(s2, "nope_role") == nil, "an unknown role is refused")
end

-- ---- the CLI verbs, in process ----------------------------------------------------------
do
  local out, code = R.main({ "show", "reader", "--json" })
  eq(code, 0, "role show exits 0")
  local okj, j = pcall(json.decode, out)
  ck(okj and j.name == "reader" and j.version == 3, "show --json names the role and version (" .. oneline(out) .. ")")
  out, code = R.main({ "add", "reader" })
  eq(code, 2, "add with no member is a usage error")
  out, code = R.main({ "frobnicate", "x" })
  eq(code, 2, "an unknown verb is a usage error")
  out, code = R.main({ "set", "reader", "--model", "m2" })
  eq(code, 0, "set --model")
  eq(R.get("reader").model, "m2", "the model is set")
  R.main({ "set", "reader", "--model", "" })
  eq(R.get("reader").model, nil, "an empty value clears it")
end

-- ---- export reads a role bundle -------------------------------------------------------
do
  local spec = R.as_spec("reader")
  ck(spec and spec.mcp and spec.mcp[1] == "ghsrv", "as_spec carries the role's servers")
  local dir = bog.userdir .. "/export"
  local rep, eerr = require("portable").export({ role = "reader", dir = dir, mcp = {
    overlay = { { name = "ghsrv", command = "gh-mcp" }, { name = "other", command = "other-mcp" } },
    home = bog.userdir .. "/nohome", root = bog.userdir .. "/noroot",
    settings = { import = false, exclude = {} } } })
  ck(rep ~= nil, "export of a role bundle (" .. tostring(eerr) .. ")")
  eq(rep and table.concat(rep.servers, ","), "ghsrv", "export writes the role's mcp: server and no other")
end

-- ---- team tags: a role for a team is that team's alone (BTEAM-69/70) -----------------
do
  local A = require("access")
  assert(A.join("human:ana", "eng")); assert(A.join("human:bo", "ops"))
  local r = assert(R.create({ name = "engonly", teams = "eng", members = { "tool:read" } }))
  eq(table.concat(r.teams or {}, ","), "eng", "the role carries its team")
  ck(R.visible(r, "human:ana"), "a member of eng sees the eng role")
  ck(not R.visible(r, "human:bo"), "a principal only in ops does not")
  ck(R.visible(R.get("reader"), "human:bo"), "a role with no teams stays everyone's")
  local function names(list) local t = {} for _, x in ipairs(list) do t[#t + 1] = x.name end return ","
    .. table.concat(t, ",") .. "," end
  ck(names(R.list({ principal = "human:ana" })):find(",engonly,", 1, true), "listed for ana")
  ck(not names(R.list({ principal = "human:bo" })):find(",engonly,", 1, true), "not listed for bo")
  ck(names(R.list({ all = true })):find(",engonly,", 1, true), "all lists it")
  local sess = { id = 9202, messages = {} }
  local okb, berr = R.use(sess, "engonly", { principal = "human:bo" })
  ck(not okb and tostring(berr):find("eng", 1, true), "bo cannot run as it (" .. tostring(berr) .. ")")
  eq(sess.role, nil, "and the session is left without a role")
  ck(R.use(sess, "engonly", { principal = "human:ana" }), "ana can")
  -- per turn, against whoever is acting: the local principal is in no team
  -- here, so the turn refuses rather than widening or running
  local okt, terr = pcall(thread.session_agent, sess, nil, "hi")
  ck(not okt and tostring(terr):find("teams", 1, true), "a turn by a non-member is refused (" .. tostring(terr) .. ")")
  sess.role = nil
  -- set --teams moves it; an empty value clears it back to everyone's
  local v0 = R.get("engonly").version
  local moved = assert(R.set("engonly", "teams", "ops, eng"))
  eq(table.concat(moved.teams, ","), "eng,ops", "set teams, sorted")
  eq(moved.version, v0 + 1, "a team change bumps the version")
  ck(R.visible(moved, "human:bo"), "now bo sees it")
  local cleared = assert(R.set("engonly", "teams", ""))
  eq(cleared.teams, nil, "an empty value clears the teams")
  ck(R.visible(cleared, "human:zed"), "and the role is everyone's again")
  ck(R.create({ name = "badteams", teams = "_private" }) == nil, "a reserved name is not a team")
  -- the CLI: --teams on create, and a hidden role is not there by name
  local out, code = R.main({ "create", "opsrole", "--teams", "ops", "tool:read" })
  eq(code, 0, "role create --teams [" .. oneline(out) .. "]")
  out, code = R.main({ "show", "opsrole", "--json" })
  eq(code, 1, "the local principal (in no team) cannot show an ops role [" .. oneline(out) .. "]")
  out, code = R.main({ "delete", "opsrole" })
  eq(code, 1, "nor delete it")
  ck(R.get("opsrole") ~= nil, "it is still there")
  ck(R.as_spec("opsrole") == nil, "nor export it")
  A.join(require("principals").local_id(), "ops")
  out, code = R.main({ "show", "opsrole", "--json" })
  local okj, j = pcall(json.decode, out)
  ck(code == 0 and okj and j.teams and j.teams[1] == "ops", "after joining ops it shows, with teams (" .. oneline(out) .. ")")
  A.leave(require("principals").local_id(), "ops")
end

-- ---- memory scopes as members -------------------------------------------------------
do
  local r = assert(R.create({ name = "rememberer", members = { "tool:read", "memory:proj-a" } }))
  eq(table.concat(r.memory, ","), "proj-a", "a memory scope is a member")
  ck(R.has(r, "memory:proj-a"), "held by its bit")
  local sess = { id = 9303, messages = {} }
  assert(R.use(sess, "rememberer"))
  local auth = R.memory_authorizer(sess)
  eq(auth("proj-a", "read"), true, "the role's scope may be opened")
  eq(auth("proj-b", "read"), false, "another scope may not")
  local denied = R.memory_authorizer(sess, function() return false end)
  eq(denied("proj-a", "write"), false, "the host's own check still applies inside the role")
  -- the real store: open{authorize=} refuses a scope outside the role
  local mem = require("memory")
  local okA = pcall(mem.open, { scope = "proj-a", authorize = R.memory_authorizer(sess) })
  ck(okA, "memory.open of the role's scope works")
  local h = select(2, pcall(mem.open, { scope = "proj-b", authorize = R.memory_authorizer(sess) }))
  local okq, qerr = pcall(function() return h:search("x") end)
  ck(not okq and tostring(qerr):find("memory_scope_denied", 1, true),
     "a query of a scope outside the role is denied (" .. tostring(qerr) .. ")")
  R.change("rememberer", { "memory:proj-a" }, false)
  eq(auth("proj-a", "read"), false, "a member removed mid-session is refused from then on")
  sess.role = nil
  eq(R.memory_authorizer(sess)("proj-b", "read"), true, "outside a role, no base: allowed")
end

-- ---- end to end: the binary ---------------------------------------------------------------
local bin = os.getenv("BOGGART_TEST_BIN")
local function has_python()
  local p = io.popen("command -v python3 2>/dev/null"); if not p then return false end
  local s = p:read("l"); p:close(); return s ~= nil and s ~= ""
end
if bin and bin ~= "" and package.config:sub(1, 1) == "/" and has_python() then
  local function write_file(path, s) local f = assert(io.open(path, "w")); f:write(s); f:close() end
  local function read_file(path) local f = io.open(path, "r"); if not f then return nil end
    local s = f:read("a"); f:close(); return s end
  local cwd = io.popen("pwd"):read("l")
  local dir = bog.userdir .. "/e2e"
  sys.mkdir_p(dir .. "/work")
  local home = dir .. "/home"
  local log, sfile = dir .. "/requests.jsonl", dir .. "/script.json"
  write_file(sfile, json.encode({
    { tool_use = { id = "toolu_b1", name = "bash", input = { command = "touch BASHRAN" } } },
    { text = "read only" } }))
  local srv = io.popen(string.format("python3 %q %q 60 %q",
    cwd .. "/tests/fixtures/http/messages_server.py", log, sfile), "r")
  local port = tonumber(srv:read("l")) or 0
  ck(port > 0, "stand-in server started")
  local env = string.format("env HOME=%q BOGGART_HOME=%q ANTHROPIC_API_KEY=test-key "
    .. "ANTHROPIC_BASE_URL=http://127.0.0.1:%d BOGGART_HEADLESS_POLICY=allow", home, home, port)
  local function run(args)
    local errf = dir .. "/stderr.txt"
    local p = io.popen(string.format("cd %q && %s %q %s </dev/null 2>%q; echo \"EXIT=$?\"",
      dir .. "/work", env, bin, args, errf), "r")
    local out = p:read("a"); p:close()
    local code = tonumber(out:match("EXIT=(%d+)%s*$"))
    return out:gsub("EXIT=%d+%s*$", ""), code, read_file(errf) or ""
  end

  local out, code, err = run("role create looker tool:read tool:recall")
  eq(code, 0, "boggart role create [" .. oneline(err) .. "]")
  ck(out:find("looker", 1, true) ~= nil, "it prints the role")

  out, code, err = run("-p 'look around' --role looker --output-format json --model claude-test-local")
  -- the turn ran, but bash was refused, and -p exits 3 on any refusal (BSWARM-30)
  eq(code, 3, "-p --role exits 3 with bash refused [" .. oneline(err) .. "]")
  local okj, r = pcall(json.decode, (out:match("[^\n]+") or ""))
  r = okj and type(r) == "table" and r or {}
  eq(r.role, "looker", "the JSON result names the role")
  eq(r.answer, "read only", "the turn ran")
  ck(type(r.refused) == "table" and r.refused[1] and r.refused[1].tool == "bash",
     "bash outside the role is in refused[] (" .. oneline(json.encode(r.refused or {})) .. ")")
  eq(sys.stat(dir .. "/work/BASHRAN"), nil, "and it did not run, even under policy allow")
  local reqs = {}
  for line in (read_file(log) or ""):gmatch("[^\n]+") do
    local okl, t = pcall(json.decode, line)
    if okl and type(t) == "table" and t.messages then reqs[#reqs + 1] = t end
  end
  ck(#reqs >= 1, "a request was made")
  local tnames = {}
  for _, t in ipairs(reqs[1] and reqs[1].tools or {}) do tnames[#tnames + 1] = t.name end
  table.sort(tnames)
  eq(table.concat(tnames, ","), "read,recall", "the request offered only the role's tools")

  local nreq = #reqs
  out, code, err = run("-p hi --role no_such_role --output-format json --model claude-test-local")
  eq(code, 2, "an unknown --role exits 2")
  ck(err:find("no role named", 1, true) ~= nil, "and says why on stderr [" .. oneline(err) .. "]")
  local n2 = 0
  for line in (read_file(log) or ""):gmatch("[^\n]+") do if line:find('"messages"', 1, true) then n2 = n2 + 1 end end
  eq(n2, nreq, "no request was made for it")

  pcall(http.request, { url = "http://127.0.0.1:" .. tostring(port) .. "/quit", method = "GET", timeout = 5 })
  srv:close()
else
  io.write("roles_bundles: end-to-end part skipped (needs BOGGART_TEST_BIN, python3, POSIX)\n")
end

io.write(string.format("roles_bundles: %d passed, %d failed\n", passes, fails))
os.exit(fails == 0 and 0 or 1)
