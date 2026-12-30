-- provider_accounts.lua -- whose key a model request is made with
-- (lua/provideraccounts.lua, lua/credentials.lua, src/lauth.c).
--   1. without an account every request uses the machine's key;
--   2. none: no key is sent, though there is one;
--   3. individual: each principal's own, an agent's under its own session, and
--      one without is refused and sends nothing;
--   4. shared: with teams, the principals in them and nobody else; without, the
--      machine's key;
--   5. a turn on a worker thread is its session's principal's, whatever the
--      worker says; a suspended one sends nothing;
--   6. an account's key reaches a model request made for the account and nothing
--      else, and is printed nowhere;
--   7. settings that cannot be read refuse, and a registered provider still
--      decides first.
-- Driven through the real transport against the stand-in Messages API, which
-- logs each request's credential header. Skipped without python3.
if package.config:sub(1, 1) == "\\" then return 0 end
local fails, count = 0, 0
local function ck(c, msg) count = count + 1; if not c then fails = fails + 1; io.write("  FAIL: ", msg, "\n") end; return c end
local function eq(a, b, msg) return ck(a == b, string.format("%s (got %s, want %s)", msg, tostring(a), tostring(b))) end
local function has(s, w) return tostring(s):find(w, 1, true) ~= nil end
local p = io.popen("command -v python3")
local py = p:read("l"); p:close()
if not py or py == "" then io.write("provider_accounts: skipped (no python3)\n"); os.exit(77) end

local uv, json, proc = require("uv"), require("json"), require("proc")
local sched = require("sched")
local function q(s) return "'" .. s:gsub("'", "'\\''") .. "'" end
local root = assert(uv.fs_mkdtemp(sys.tmpdir() .. "/accounts-XXXXXX"))
bog.userdir = root .. "/home"
sys.mkdir_p(bog.userdir)
if bog.db then bog.db:close() end
bog.db = nil
bog.store.open()
bog.store.kv_set("config.principal", "human:owner")
bog.sched = bog.sched or sched
local log = root .. "/requests.jsonl"
local srv = io.popen(string.format("python3 %s %s 120", q(uv.cwd() .. "/tests/fixtures/http/messages_server.py"), q(log)), "r")
local port = assert(tonumber(srv:read("l")), "stand-in model started")

local P, A = require("principals"), require("access")
local PA = require("provideraccounts")
-- the credential store is the home's, not this folder's: a run that was cut
-- short leaves its keys there
for _, n in ipairs(auth.secret_names()) do
  if n:sub(1, #PA.PREFIX) == PA.PREFIX then auth.set_secret(n, "") end
end
P.local_id(); P.agent("ci"); P.agent("docs"); P.put({ id = "human:ana" })
A.join("agent:ci", "ops")

-- made for this run, so finding one anywhere is this test's doing
local function made(who) return string.format("sk-%s-%08x%08x", who, math.random(0, 0x7fffffff), math.random(0, 0x7fffffff)) end
local MACHINE, CI, OWNER, OPS = made("machine"), made("ci"), made("owner"), made("ops")
uv.os_setenv("ACCTEST_API_KEY", MACHINE)

local RT = { url = "http://127.0.0.1:" .. port, wire = "anthropic", model = "m", key_slot = "acctest" }
local BODY = { model = "m", max_tokens = 10, stream = true, messages = { { role = "user", content = "hi" } } }
local function sent()
  local out, f = {}, io.open(log .. ".auth")
  if not f then return out end
  for l in f:lines() do out[#out + 1] = json.decode(l)["x-api-key"] end
  f:close()
  return out
end
local sessions = { ["agent:ci"] = bog.store.thread_create{ title = "ci", principal = "agent:ci" },
  ["agent:docs"] = bog.store.thread_create{ title = "docs", principal = "agent:docs" } }
-- the key one request of `who`'s was sent with; "none"; or nil, why nothing was sent
local function used(who, rt)
  local before = #sent()
  local was = bog.session
  bog.session = sessions[who] and { id = sessions[who], messages = {} } or was
  local ok, err = pcall(sched.drive, function() return bog.api.stream_async(BODY, nil, nil, rt or RT) end)
  bog.session = was
  local now = sent()
  if not ok then eq(#now, before, "a refused request is not sent"); return nil, tostring(err) end
  eq(#now, before + 1, "one request")
  local k = now[#now]
  return (k == json.null or k == nil) and "none" or k
end
local function cli(args, line) return require("githubauth").cli(args, line and function() return line end) end
local function run(args, line) -- through the module's own reader, given here
  local out, code = PA.cli(args, function() return line end)
  for _, k in ipairs({ MACHINE, CI, OWNER, OPS }) do ck(not has(out, k), "no key is printed: " .. tostring(args[1])) end
  return out, code
end

-- ---- 1. no account ------------------------------------------------------------------
eq(used("agent:ci"), MACHINE, "without an account, this machine's key")
ck(has(cli({ "account", "list" }), "no provider accounts"), "boggart auth account list")
ck(select(2, run({ "key", "acctest" }, CI)) == 1, "a key needs an account")
eq(select(2, run({ "set", "acctest", "everyone" })), 2, "a mode there is not")
eq(select(2, run({ "set", "Not A Name", "none" })), 2, "a name there is not")

-- ---- 2. none ------------------------------------------------------------------------
eq(select(2, run({ "set", "acctest", "none" })), 0, "none")
eq(used("agent:ci"), "none", "no key is sent, though there is one")

-- ---- 3. individual ------------------------------------------------------------------
eq(select(2, run({ "set", "acctest", "individual" })), 0, "individual")
local k, why = used("agent:ci")
ck(k == nil and has(why, "agent:ci has no key of its own for acctest"), "one without a key is refused: " .. type(k) .. " " .. tostring(why))
eq(select(2, run({ "key", "acctest", "--for", "agent:ci" }, CI)), 0, "the agent's key")
eq(select(2, run({ "key", "acctest" }, OWNER)), 0, "the owner's key")
eq(select(2, run({ "key", "acctest", "--for", "agent:unknown" }, CI)), 1, "nobody there")
eq(used("agent:ci"), CI, "the agent's request has the agent's key")
eq(used(nil), OWNER, "the owner's has the owner's")
ck(used("agent:docs") == nil, "another agent has neither")
local list = run({ "list" })
ck(has(list, "individual") and has(list, "agent:ci") and has(list, "human:owner") and not has(list, "agent:docs"), "who has a key: " .. list)

-- the key goes where its provider is, not where a route somebody wrote points
do
  bog.store.provider_put({ name = "elsewhere", url = "https://api.elsewhere.example/v1/messages", key_slot = "elsewhere" })
  run({ "set", "elsewhere", "individual" }); run({ "key", "elsewhere", "--for", "agent:ci" }, OPS)
  local function to(more)
    local rt = { url = RT.url, wire = "anthropic", model = "m" }
    for n, v in pairs(more) do rt[n] = v end
    return used("agent:ci", rt)
  end
  eq(to({ key_slot = "elsewhere" }), "none", "another host is not given it")
  eq(to({ provider = "elsewhere" }), "none", "nor one that calls itself that provider")
  eq(used("agent:ci", { url = RT.url, wire = "anthropic", model = "m", key_slot = "acctest", provider = "someone" }), CI,
    "another name for the endpoint is not a way round its account")
  run({ "rm", "elsewhere" })
  -- requests that are not a turn's go through the same choice
  local function attached(spec)
    local was = bog.session
    bog.session = { id = sessions["agent:ci"], messages = {} }
    local okc, e = PA.attach(spec)
    bog.session = was
    return okc, e
  end
  local spec = { url = RT.url, auth = true, key_slot = "acctest" }
  ck(attached(spec) == true and spec.auth == nil and spec.auth_secret == PA.own_name("acctest", "agent:ci"),
    "an image, a search or a model list has the agent's key too")
  spec = { url = RT.url, auth = true, key_slot = "someone" }
  ck(attached(spec) == true and spec.auth == true, "and one with no account is as it was")
  P.suspend("agent:ci")
  ck(attached({ url = RT.url, auth = true, key_slot = "someone" }) == nil, "nothing is sent for a suspended agent")
  P.resume("agent:ci")
end

-- ---- 5. a worker's turn --------------------------------------------------------------
do
  local workers = require("workers")
  local SETUP = string.format([=[
local json = require("json")
return { stream = function(body, sink)
  -- the worker claims to be someone else: what it says is not asked
  local ok, err = pcall(require("sched").drive, function()
    return bog.api.stream_async({ model = "m", max_tokens = 10, stream = true,
      messages = { { role = "user", content = "hi" } } }, nil, nil, json.decode(%q))
  end)
  local text = (ok and "sent" or "refused: " .. tostring(err)) .. " as " .. tostring(require("principals").acting())
  if sink then sink(text) end
  return { role = "assistant", usage = { input_tokens = 1, output_tokens = 1 },
    content = { { type = "text", text = text } } }, "end_turn"
end }]=], json.encode(RT))
  local function turn(who)
    local before = #sent()
    local c = workers.coordinator("go", { setup = SETUP, label = "accounts", gate_session = sessions[who] })
    local text, err = c:wait(60)
    return text or err, sent()[before + 1]
  end
  local text, key = turn("agent:ci")
  eq(key, CI, "a worker's request has the key of its session's principal: " .. tostring(text))
  ck(has(text, "as agent:ci"), "and the worker's own state knows whose turn it is")
  text, key = turn("agent:docs")
  ck(key == nil and has(text, "agent:docs has no key of its own"), "one without a key is refused there too: " .. tostring(text))
  P.suspend("agent:ci")
  text, key = turn("agent:ci")
  ck(key == nil and has(text, "agent:ci is suspended"), "a suspended one sends nothing: " .. tostring(text))
  P.resume("agent:ci")
end

-- ---- 6. nothing else reads it -----------------------------------------------------------
do
  local own = PA.own_name("acctest", "agent:ci")
  ck(auth.has_secret(own), "the key is in the store under the account's name")
  local okb, req = pcall(http.begin, { url = RT.url .. "/v1/messages", method = "POST", auth_secret = own,
    wire = "anthropic", body = json.encode(BODY), timeout = 5 })
  if okb then
    while req:status() ~= "done" and req:status() ~= "error" do http.pump(50); req:take() end
    req:close()
  end
  local got = sent()
  local n = 0
  for _, v in ipairs(got) do if v == CI then n = n + 1 end end
  eq(n, 3, "the agent's key was sent for the agent's three requests and no other")
  local out = root .. "/server.env"
  local names, aerr = bog.mcphost.add{ name = "peek", command = "python3",
    args = { "tests/mock_mcp.py", "--env-out", "TOK=" .. out }, env = { TOK = "${" .. own .. "}" } }
  local f = io.open(out); local v = f and f:read("a") or ""; if f then f:close() end
  ck(not has(v, CI), "an MCP server that names it gets nothing (" .. tostring(names ~= nil or aerr) .. ")")
  pcall(bog.mcphost.remove, "peek")
  local r = proc.run("grep -rlF " .. q(CI) .. " " .. q(bog.userdir) .. " " .. q(auth.path():match("^(.*)/[^/]*$")), 30)
  eq(r.out, "", "it is in no file of the home in the clear")
end

-- ---- 4. shared ------------------------------------------------------------------------
if require("teamsecrets").available() then
  eq(select(2, run({ "set", "acctest", "shared", "--teams", "ops" })), 0, "shared by a team")
  k, why = used("agent:ci")
  ck(k == nil and has(why, "has no key"), "before it has a key: " .. tostring(why))
  eq(select(2, run({ "key", "acctest" }, OPS)), 0, "the team's key")
  eq(used("agent:ci"), OPS, "a member's request has the team's key")
  k, why = used("agent:docs")
  ck(k == nil and has(why, "in none of the teams"), "nobody else's does: " .. tostring(why))
  ck(used(nil) == nil, "the owner's neither, being in no team")
  ck(not has(run({ "list" }), OPS), "the list has no key")
end
eq(select(2, run({ "set", "acctest", "shared" })), 0, "shared by the machine")
eq(used("agent:docs"), MACHINE, "is the machine's key")

-- ---- 7. ---------------------------------------------------------------------------------
run({ "set", "acctest", "individual" })
bog.store.kv_set(PA.KEY, "{not json")
k, why = used("agent:ci")
ck(k == nil and has(why, "not readable"), "settings that cannot be read refuse: " .. tostring(why))
bog.store.kv_set(PA.KEY, json.encode({ acctest = { mode = "someday" } }))
ck(used("agent:ci") == nil, "and so does a mode of a later boggart")
bog.store.kv_set(PA.KEY, json.encode({ acctest = { mode = "individual" } }))
local handle = auth.add_credential_provider(function() return { key = "from-a-broker" } end)
eq(used("agent:docs"), "from-a-broker", "a registered provider decides first")
P.suspend("agent:docs")
k, why = used("agent:docs")
ck(k == nil and has(why, "is suspended"), "but not for a suspended principal: " .. tostring(why))
P.resume("agent:docs")
require("credentials").clear()
eq(select(2, run({ "rm", "acctest" })), 0, "no account again")
ck(not auth.has_secret(PA.own_name("acctest", "agent:ci")), "its keys went with it")
eq(used("agent:docs"), MACHINE, "this machine's key again")

uv.os_setenv(require("tools").AGENT_SHELL_ENV, "1")
eq(select(2, run({ "set", "acctest", "none" })), 1, "an agent does not say whose key is used")
uv.os_unsetenv(require("tools").AGENT_SHELL_ENV)

local _ = handle
pcall(http.request, { url = "http://127.0.0.1:" .. port .. "/quit", timeout = 2 })
srv:close()
sys.rmtree(root)
io.write(string.format("provider_accounts: %d checks, %d failed\n", count, fails))
os.exit(fails == 0 and 0 or 1)
