-- principal_standing.lua -- suspend, expiry and an agent's keys (lua/principals.lua,
-- lua/principalcli.lua).
--   1. a principal is suspended, resumed, and given an end; this machine's own
--      person cannot be shut out;
--   2. a key is an agent's, goes to a new 0600 file and is shown nowhere; what is
--      done with it is done as the agent; it ends by itself, or with the agent;
--   3. every place that checks a principal refuses one that is suspended or
--      expired, and takes it again when it is resumed: serve's tokens and
--      invitations, a stream already open, the access rule, team secrets, tool
--      calls, code-mode runs, model requests, starting an agent, handoffs, the hub,
--      approvals, Slack, and trust in a signer;
--   4. an agent's key answers no approval.
if package.config:sub(1, 1) == "\\" then return 0 end
local json = require("json")
local proc = require("proc")
local uv = require("uv")
local fails, count = 0, 0
local function ck(c, msg) count = count + 1; if not c then fails = fails + 1; io.write("  FAIL: ", msg, "\n") end; return c end
local function eq(a, b, msg) return ck(a == b, string.format("%s (got %s, want %s)", msg, tostring(a), tostring(b))) end
local function shq(s) return "'" .. tostring(s):gsub("'", "'\\''") .. "'" end
local function has(s, w) return tostring(s):find(w, 1, true) ~= nil end

local root = assert(uv.fs_mkdtemp(sys.tmpdir() .. "/standing-XXXXXX"))
bog.userdir = root .. "/home"
sys.mkdir_p(bog.userdir)
if bog.db then bog.db:close() end
bog.db = nil
bog.store.open()
bog.store.kv_set("config.principal", "human:owner")

local P = require("principals")
local A = require("access")
local C = require("control")
local S = require("servetokens")
eq(P.local_id(), "human:owner", "the owner")

-- ---- 1. standing -------------------------------------------------------------------
P.agent("ci"); P.put({ id = "human:ana" })
eq(P.refused("agent:ci"), nil, "a principal may act")
eq(P.refused("human:nobody-recorded"), nil, "one nobody recorded is not refused")
ck(P.suspend("agent:ci"), "suspended")
ck(has(P.refused("agent:ci"), "agent:ci is suspended"), "and refused, by name")
ck(P.resume("agent:ci") and P.refused("agent:ci") == nil, "resumed")
P.expire("agent:ci", os.time() - 5)
ck(has(P.refused("agent:ci"), "expired at 20"), "past its end: " .. tostring(P.refused("agent:ci")))
P.expire("agent:ci", os.time() + 3600)
eq(P.refused("agent:ci"), nil, "before its end it may act")
P.expire("agent:ci", nil)
eq(P.get("agent:ci").expires_at, nil, "no end")
ck(P.suspend("human:owner") == nil and P.expire("human:owner", 1) == nil, "this machine's person is not shut out of it")
ck(P.suspend("agent:unknown") == nil, "one nobody recorded cannot be suspended")

-- ---- 2. a key ------------------------------------------------------------------------
local cli = require("access").main
local keyfile = root .. "/ci.key"
local out, code = cli({ "principal", "key", "agent:ci" })
ck(code == 2 and has(out, "--out"), "a key goes to a file: " .. out)
out, code = cli({ "principal", "key", "agent:ci", "--out", keyfile, "--scope", "write", "--ttl", "30d" })
eq(code, 0, "a key for the agent: " .. out)
local f = assert(io.open(keyfile)); local key = f:read("l"); f:close()
ck(key and #key >= 32 and not has(out, key), "the key is in the file and not in what is printed")
eq(uv.fs_stat(keyfile).mode & 511, 384, "the file is 0600")
ck(select(2, cli({ "principal", "key", "agent:ci", "--out", keyfile })) == 1, "a file that exists is left alone")
eq(#S.list(), 1, "and no key is made for it")
ck(select(2, cli({ "principal", "key", "human:ana", "--out", root .. "/no" })) == 1 and not sys.stat(root .. "/no"), "a key is an agent's")
local tid = S.list()[1].id
eq(S.list()[1].principal, "agent:ci", "the key is listed as the agent's")
ck(S.list()[1].expires_at > os.time() + 29 * 86400, "with its end")
do
  local r = proc.run("grep -rlF " .. shq(key) .. " " .. shq(bog.userdir), 30)
  eq(r.out, "", "the key is in no file of the home")
end
out, code = cli({ "principal", "list" })
ck(code == 0 and has(out, "agent:ci") and has(out, "human:owner answers for it"), "the list: " .. out)
local M = require("principalcli")
eq(os.date("!%Y-%m-%dT%H:%M:%S", M.moment("2031-02-28")), "2031-02-28T00:00:00", "a date is its first moment in UTC")
eq(M.moment("2031-02-31"), nil, "no such date")
-- an agent does not lift its own suspension
uv.os_setenv(require("tools").AGENT_SHELL_ENV, "1")
P.suspend("agent:ci")
ck(select(2, cli({ "principal", "resume", "agent:ci" })) == 1 and P.refused("agent:ci"), "refused to a shell an agent drives")
uv.os_unsetenv(require("tools").AGENT_SHELL_ENV)
ck(select(2, cli({ "principal", "resume", "agent:ci" })) == 0 and not P.refused("agent:ci"), "a person resumes it")

-- ---- 3. the places --------------------------------------------------------------------
local server = assert(C.start{ host = "127.0.0.1", port = 0 })
local base = "http://127.0.0.1:" .. server:port()
local function req(method, path, body, bearer)
  local r = proc.run("curl -sS --max-time 10 -X " .. method .. " -H " .. shq("Authorization: Bearer " .. (bearer or C.client_token()))
    .. (body and " -H 'content-type: application/json' -d " .. shq(json.encode(body)) or "")
    .. " -w '\\n%{http_code}' " .. shq(base .. path), 20)
  local text, c = (r.out or ""):match("^(.*)\n(%d+)%s*$")
  local okj, v = pcall(json.decode, text or "")
  return tonumber(c), okj and v or text
end
-- place(what, fn): fn() is true for one that may act, false or nil for one refused
local function place(what, who, fn)
  ck(fn() == true, what .. ": " .. who .. " is taken")
  P.suspend(who)
  ck(not fn(), what .. ": refused while suspended")
  P.resume(who); P.expire(who, os.time() - 1)
  ck(not fn(), what .. ": refused once expired")
  P.expire(who, nil)
  ck(fn() == true, what .. ": taken again")
end
local ci = "agent:ci"
P.put({ id = "human:bo" })

place("a serve token", ci, function() return (req("GET", "/handoffs", nil, key)) == 200 end)
do
  local code = require("teamhub").invite({ principal = "human:bo", teams = { "ops" } }).code
  place("an invitation", "human:bo", function() return S.verify(code) ~= nil end)
end
do -- a stream opened before
  local log = root .. "/events"
  local pid = assert(proc.run("curl -sSN -H " .. shq("Authorization: Bearer " .. key) .. " " .. shq(base .. "/events")
    .. " > " .. shq(log) .. " 2>&1 & echo $!", 10)).out:match("%d+")
  local function settle(cond)
    local by = uv.hrtime() + 20e9
    while not cond() and uv.hrtime() < by do proc.run("sleep 0.05", 5) end
    return cond()
  end
  ck(settle(function() return #server:open_tokens() == 1 end), "a stream is open on the key")
  eq(server:open_tokens()[1], tid, "and known by its token's id")
  proc.run("sleep 2.5", 10)
  eq(#server:open_tokens(), 1, "it stays open while the agent may act")
  P.suspend(ci)
  ck(settle(function() return #server:open_tokens() == 0 end), "it ends when the agent is suspended")
  ck(settle(function() return not uv.kill(math.tointeger(tonumber(pid)), 0) end), "for the client too")
  P.resume(ci)
end
A.join(ci, "ops")
place("the access rule, its own", ci, function() return (A.visible(ci, { owner = ci })) end)
place("the access rule, its team's", ci, function() return (A.visible(ci, { teams = { "ops" } })) end)
local TS = require("teamsecrets")
if TS.available() then
  assert(TS.set("OPS_TOKEN", "ops", "tok-" .. os.time()))
  place("a team secret", ci, function() return TS.may_use("OPS_TOKEN", ci) and TS.spawn_teams(ci) == "ops" end)
  if TS.can_travel() then
    local box = assert(TS.box_key("human:owner"))
    place("team secrets on a sync", ci, function() return #TS.sealed_for(ci, box) == 1 and TS.box_key(ci) ~= nil end)
  end
end

local invoke = require("invoke")
bog.perm.state().mode, bog.perm.state().headless = "auto", "allow"
local sid = bog.store.thread_create{ title = "ci at work", principal = ci }
eq(P.of_session(sid), ci, "a session of the agent's")
local function as_agent(fn) -- a turn of the agent's
  local was = bog.current_agent
  bog.current_agent = sid
  local r = table.pack(pcall(fn))
  bog.current_agent = was
  if not r[1] then error(r[2], 0) end
  return table.unpack(r, 2, r.n)
end
place("a tool call", ci, function()
  local v, e = as_agent(function() return invoke.call(nil, "sys.stat", { values = { ".", n = 1 } }) end)
  if v == nil then ck(has(e and e.message, ci), "the refusal says who: " .. json.encode(e)) end
  return v ~= nil and v[1] == "dir"
end)
place("starting an agent", ci, function() return (pcall(bog.store.thread_create, { title = "again", principal = ci })) end)
place("starting an agent by name", ci, function() return (pcall(bog.store.thread_create, { spec = { agent = "ci" } })) end)
place("a model request", ci, function()
  local _, why = as_agent(function() return require("credentials").resolve({ provider = "anthropic" }) end)
  return why == nil
end)
place("a model request from a worker", ci, function()
  local _, why = require("credentials").resolve({ provider = "anthropic", principal = ci })
  return why == nil
end)

local H = require("handoff")
place("a handoff to it", ci, function() return H.create({ to = ci, title = "take this" }) ~= nil end)
place("a handoff from it", ci, function() return H.create({ from = ci, title = "take this" }) ~= nil end)
place("taking a handoff", ci, function()
  local h = H.create({ title = "for anyone" })
  return H.accept(h.id, ci) ~= nil
end)

local hub = require("teamhub")
place("pushing to the hub", ci, function() return hub.accept(ci, {}, root .. "/team") ~= nil end)
place("an invitation to the hub", "human:bo", function() return hub.invite({ principal = "human:bo" }) ~= nil end)
place("joining the hub", "human:bo", function()
  local _, rec = S.invite({ principal = "human:bo", teams = {} }, 60)
  return hub.join(rec.id) ~= nil
end)
do
  local shared = hub.share({ session_id = sid, by = ci })
  place("a session it shared", ci, function() return hub.events(shared.share, 0) ~= nil end)
end
do -- the hub's owner says so over HTTP
  local c, r = req("POST", "/team/principals", { id = "human:bo", suspended = true })
  ck(c == 201 and has(r.refused, "suspended"), "POST /team/principals suspends: " .. json.encode(r))
  c, r = req("GET", "/team/principals")
  local bo
  for _, p in ipairs(r.principals) do if p.id == "human:bo" then bo = p end end
  ck(bo and has(bo.refused, "suspended"), "and the registry says it")
  c, r = req("POST", "/team/principals", { id = "human:bo", suspended = false, expires_at = os.time() + 60 })
  ck(c == 201 and r.refused == nil and r.expires_at, "resumed, with an end")
  c, r = req("POST", "/team/principals", { id = "human:bo", expires_at = json.null })
  ck(c == 201 and r.expires_at == nil, "and without one")
  eq((req("POST", "/team/principals", { id = "human:owner", suspended = true })), 400, "not its own owner")
end

local function ask(n) -- an ask that waits
  local rec = bog.perm.request("write", { path = "/x" .. n, content = "" }, bog.perm.state())
  bog.perm.track(rec)
  return rec.request_id
end
local AP = require("approvals")
do
  local n = 0
  place("answering an approval", "human:ana", function()
    n = n + 1
    local id = ask(n)
    local r, code = AP.decide(id, "deny", { principal = "human:ana" })
    if not r then eq(code, "forbidden", "refused as forbidden"); AP.decide(id, "deny") end
    return r ~= nil
  end)
  -- ---- 4. not with an agent's key
  local id = ask("agent")
  local c, r = req("POST", "/approvals/" .. id, { decision = "allow" }, key)
  eq(c, 403, "an agent's key answers no approval: " .. json.encode(r))
  ck(bog.perm.pending[id] and bog.perm.pending[id].decision == nil, "it still waits")
  eq((req("POST", "/approvals/" .. id, { decision = "deny" })), 200, "a person answers it")
end

local SL = require("slack")
SL.transport = function() return { ok = true, ts = "9" } end
SL.enqueue = function() return "job" end
P.bind("slack", "T:U1", "human:ana")
local function said(did) return tostring(did):match("^queued") ~= nil end
local ts = 100
local function mention()
  ts = ts + 1
  return said(SL.on_event("T", { type = "app_mention", user = "U1", channel = "C", ts = tostring(ts), text = "<@B> hello" }, "B"))
end
place("a person in Slack", "human:ana", mention)
place("the Slack bot", SL.bot_principal("T", "B"), mention)
place("a Slack button", "human:ana", function()
  return SL.on_action({ type = "block_actions", team = { id = "T" }, user = { id = "U1" }, channel = { id = "C" },
    message = { ts = "1" }, actions = { { action_id = "boggart_accept", value = "ho_0" } } }) == "handoff accept"
end)

local K = "04" .. ("ab"):rep(64)
assert(require("skillpack").trust("human:ana", K))
place("a signer", "human:ana", function()
  return (require("packtrust").tier({ id = "x", signature = { principal = "human:ana", key = K } })) == "crew"
end)

-- code mode: a run started with the key is the agent's, to the end
do
  local function rpc(method, params, bearer)
    local c, r = require("sched").drive(function()
      return req("POST", "/mcp/code", { jsonrpc = "2.0", id = 1, method = method, params = params }, bearer)
    end)
    return c, type(r) == "table" and r.result and r.result.structuredContent or r
  end
  local program = "return (tools.call('list', {path='.'}))"
  local c, r = rpc("tools/call", { name = "exec", arguments = { program = program, intent = "look", wait_ms = 8000 } }, key)
  ck(c == 200 and r.status == "done" and has(json.encode(r), "entries"), "a run with the key: " .. json.encode(r))
  program = "for _ = 1, 1e6 do tools.call('list', {path='.'}) end return 'went on'"
  c, r = rpc("tools/call", { name = "exec", arguments = { program = program, intent = "wait", wait_ms = 0 } }, key)
  local id = r.run_id
  ck(id ~= nil, "a run that waits: " .. json.encode(r))
  P.suspend(ci)
  local by, last = uv.hrtime() + 30e9, nil
  repeat
    last = select(2, require("sched").drive(function() proc.run("sleep 0.05", 5); return req("GET", "/runs/" .. id) end))
    last = type(last) == "table" and last.run or last
  until type(last) ~= "table" or (last.status and last.status ~= "running") or uv.hrtime() > by
  ck(type(last) == "table" and last.status == "failed" and has(json.encode(last), "is suspended"),
    "its next call is refused once the agent is suspended: " .. json.encode(last):sub(1, 400))
  P.resume(ci)
end

-- a session started with the key is the agent's, not the owner's
do
  local c, r = req("POST", "/prompt", { text = "hello", sid = "new" }, key)
  ck(c == 200 and r.session_id, "a prompt with the key: " .. json.encode(r))
  eq(P.of_session(r.session_id), ci, "is the agent's session")
end

S.rm(tid)
eq((req("GET", "/handoffs", nil, key)), 401, "a key that was ended")
C.stop()
sys.rmtree(root)
io.write(string.format("principal_standing: %d checks, %d failed\n", count, fails))
os.exit(fails == 0 and 0 or 1)
