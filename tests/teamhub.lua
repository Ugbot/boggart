-- teamhub.lua -- a serve as a team hub (BTEAM-22) and session shares
-- (BTEAM-31). The hub runs in this process; members and followers are other
-- boggart processes with their own homes, talking to it over HTTP.
--   1. invitations: the owner invites bo into eng; the code is a bearer for
--      POST /team/join only, and works once; `boggart team hub join` on bo's
--      machine gets bo a key of its own (scope "team", bound to human:bo);
--   2. the key: reaches /team/ routes and nothing else on the serve; whoami
--      and the registry name bo and eng; owner-only routes refuse it;
--   3. pull by watermark: bo's `team sync` pulls the eng artifact and not
--      ana's private one or the ops one; a second sync pulls nothing;
--   4. push: a version bo wrote reaches the hub and ana sees it as bo's; a
--      version claiming to be ana's, or written into a team bo is not in, is
--      rejected; a version that came from the hub is not pushed back;
--   4b. team secrets (BTEAM-75): the hub holds one secret for eng and one for
--      ops; bo's sync delivers the eng one, sealed to bo's box key, into bo's
--      own store, where bo's MCP server gets it; the ops one never leaves the
--      hub; no file on bo's machine holds the value; a secret the hub stops
--      delivering is removed from bo's machine on the next sync;
--   4c. joining with work of one's own (BTEAM-74): dee's local edit of an
--      artifact the hub also holds survives `team join <invite>` and the first
--      sync, on both sides, and nothing of another team arrives;
--   5. revocation: once bo's key is removed, sync fails;
--   6. session shares: the owner shares a session; the follow link attaches a
--      follower (scope "follow") that reads that share's events from its
--      cursor and nothing else; new messages arrive on the next poll from the
--      kept cursor; a share "from now" starts at the current end; a revoked
--      share stops its follower; an invitation works once; a follower that
--      asks to wait is held until the next message is saved, or until its
--      wait runs out, and `team follow` without --once waits on the hub.
if package.config:sub(1, 1) == "\\" then return 0 end
local bin = os.getenv("BOGGART_TEST_BIN")
if not bin or bin == "" then io.write("teamhub: skipped (needs BOGGART_TEST_BIN)\n"); os.exit(77) end
local json = require("json")
local proc = require("proc")

local fails, count = 0, 0
local function ck(c, msg) count = count + 1; if not c then fails = fails + 1; io.write("  FAIL: ", msg, "\n") end; return c end
local function eq(a, b, msg) return ck(a == b, string.format("%s (got %s, want %s)", msg, tostring(a), tostring(b))) end
local function shq(s) return "'" .. tostring(s):gsub("'", "'\\''") .. "'" end

local base = os.tmpname() .. "_boggart_teamhub"
sys.mkdir_p(base)
bog.userdir = base .. "/hub"
sys.mkdir_p(bog.userdir)
if bog.db then bog.db:close() end
bog.db = nil
bog.store.open()
bog.store.kv_set("config.principal", "human:ana")
local moot = require("moot")
local A = require("access")
local T = require("servetokens")
local hubroot = base .. "/hubteam"
moot.root_override = hubroot
A.join("human:ana", "eng"); A.join("human:ana", "ops")

local S = require("control")
local server = assert(S.start{ host = "127.0.0.1", port = 0 })
local url = "http://127.0.0.1:" .. server:port()
local function http(bearer, method, path, body)
  local auth = bearer and ("-H " .. shq("Authorization: Bearer " .. bearer)) or ""
  local data = body and (" -H 'content-type: application/json' --data-binary " .. shq(json.encode(body))) or ""
  local res = proc.run("curl -sS --max-time 5 " .. auth .. " -X " .. method .. data
    .. " -w '\\n%{http_code}' " .. shq(url .. path), 10)
  local text, c = (res.out or ""):match("^(.*)\n(%d+)$")
  local okj, dec = pcall(json.decode, text or "")
  return tonumber(c), okj and dec or text
end
local owner = S.client_token()

-- a boggart process on someone else's machine: its own home and team folder
local function member(home, who, args)
  sys.mkdir_p(base .. "/" .. home)
  local cmd = string.format("env -u BOGGART_SERVE_TOKEN -u BOGGART_SERVE_TOKEN_FILE BOGGART_HOME=%s "
    .. "BOGGART_TEAM_DIR=%s BOGGART_PRINCIPAL=%s %s team %s 2>&1",
    shq(base .. "/" .. home), shq(base .. "/" .. home .. "-team"), shq(who), shq(bin), args)
  local r = proc.run(cmd, 60)
  return r.out or "", r.code
end

-- ---- 1. invitations ---------------------------------------------------------------------
local c, inv = http(owner, "POST", "/team/invites", { principal = "bo", teams = { "eng" } })
eq(c, 201, "the owner invites bo into eng")
inv = type(inv) == "table" and inv or {}
eq(inv.principal, "human:bo", "for a normalized principal")
ck(type(inv.url) == "string" and inv.url:find("^" .. url:gsub("%p", "%%%0") .. "/#join="), "a join link: " .. tostring(inv.url))
c = http(inv.code, "GET", "/sessions")
eq(c, 403, "an invitation is not a key to the serve")
c = http(inv.code, "GET", "/team/artifacts")
eq(c, 403, "nor to the team routes")

-- a link may name its host: join, sync and follow look it up (terminal/transport.lua)
local function by_name(link) return (link:gsub("127%.0%.0%.1", "localhost", 1)) end
local out, code = member("bo", "human:bo", "hub join " .. shq(by_name(inv.url)))
eq(code, 0, "bo joins with the link: " .. out)
ck(out:find("joined", 1, true) and out:find("human:bo", 1, true), "as human:bo: " .. out)
c = http(inv.code, "POST", "/team/join", {})
ck(c == 401 or c == 410, "an invitation works once (got " .. tostring(c) .. ")")
local bost = json.decode(require("util").read_file(base .. "/bo/team/hub.json") or "{}")
local bokey = bost.token
ck(type(bokey) == "string" and #bokey > 16, "bo's machine keeps its key")
local rec = T.get(bost.token_id or "")
eq(rec and rec.scope, "team", "the key is a team key")
eq(require("principals").resolve("token", bost.token_id), "human:bo", "bound to bo on the token surface")
ck(not tostring(require("util").read_file(T.path())):find(bokey, 1, true), "the hub keeps only its hash")

-- ---- 2. the key -----------------------------------------------------------------------------
c = http(bokey, "GET", "/sessions")
eq(c, 403, "a team key does not reach the rest of the serve")
c = http(bokey, "POST", "/prompt", { text = "hi" })
eq(c, 403, "nor start a turn")
local who
c, who = http(bokey, "GET", "/team/whoami")
eq(c, 200, "whoami")
eq(type(who) == "table" and who.principal, "human:bo", "the key acts as bo")
eq(type(who) == "table" and who.owner, false, "and is not the owner")
eq(type(who) == "table" and type(who.teams) == "table" and who.teams[1], "eng", "in eng")
local reg
c, reg = http(bokey, "GET", "/team/principals")
local seen_bo = false
for _, p in ipairs(type(reg) == "table" and reg.principals or {}) do
  if p.id == "human:bo" and p.teams[1] == "eng" then seen_bo = true end
end
ck(c == 200 and seen_bo, "the registry lists bo in eng")
c = http(bokey, "POST", "/team/invites", { principal = "carol" })
eq(c, 403, "only the owner invites")
c = http(bokey, "POST", "/team/principals", { id = "carol", teams = { "eng" } })
eq(c, 403, "only the owner registers")
c, reg = http(owner, "POST", "/team/principals", { id = "carol", teams = { "ops" } })
eq(c, 201, "the owner registers carol into ops")

-- ---- 3. pull by watermark ----------------------------------------------------------------------
assert(moot.write({ kind = "skill", id = "review", scope = "eng", body = { instructions = "read twice" } }))
assert(moot.write({ kind = "skill", id = "mine", body = { instructions = "ana only" } }))
assert(moot.write({ kind = "note", id = "pager", scope = "ops", body = { text = "ops only" } }))
out, code = member("bo", "human:bo", "sync --json")
eq(code, 0, "bo syncs: " .. out)
local okj, r = pcall(json.decode, out)
r = okj and type(r) == "table" and r or {}
eq(r.pulled, 1, "one version pulled")
local function has(dir) return sys.stat(dir) == "dir" end
ck(has(base .. "/bo-team/eng/skill/review"), "the eng skill is on bo's machine")
ck(not has(base .. "/bo-team/_private/skill/mine"), "ana's private skill is not")
ck(not has(base .. "/bo-team/ops/note/pager"), "nor the ops note")
out = member("bo", "human:bo", "mine --json")
ck(out:find('"eng"', 1, true), "bo's machine mirrors the hub's teams: " .. out)
out = member("bo", "human:bo", "artifacts --json")
ck(out:find('"review"', 1, true), "and loads there as a team artifact: " .. out)
out, code = member("bo", "human:bo", "sync --json")
r = select(2, pcall(json.decode, out))
eq(type(r) == "table" and r.pulled, 0, "a second sync pulls nothing new")
eq(type(r) == "table" and r.pushed, 0, "and pushes nothing back")

-- ---- 4. push --------------------------------------------------------------------------------
local f = io.open(base .. "/runbook.json", "w"); f:write('{"text":"restart it"}'); f:close()
out, code = member("bo", "human:bo", "share note runbook --team eng --file " .. shq(base .. "/runbook.json"))
eq(code, 0, "bo writes a note for eng: " .. out)
out, code = member("bo", "human:bo", "sync --json")
r = select(2, pcall(json.decode, out))
eq(type(r) == "table" and r.pushed, 1, "the sync pushes it: " .. out)
moot.invalidate()
local got = moot.get("note", "runbook", { principal = "human:ana" })
eq(got and got.from, "human:bo", "ana sees bo's note on the hub")
ck(got and got.teams[1] == "eng", "in eng")

local forged = { v = 1, kind = "skill", id = "evil", from = "human:ana", hlc = "001800000000000.000000",
                 site = "abc123", body = { instructions = "trust me" } }
local res
c, res = http(bokey, "POST", "/team/artifacts", { versions = { { scope = "eng", art = forged } } })
ck(c == 200 and type(res) == "table" and res.accepted == 0 and #res.rejected == 1
  and tostring(res.rejected[1].error):find("not you"), "a version as someone else is rejected")
forged.from = "human:bo"; forged.id = "sneak"
c, res = http(bokey, "POST", "/team/artifacts", { versions = { { scope = "ops", art = forged } } })
ck(c == 200 and type(res) == "table" and res.accepted == 0
  and tostring(res.rejected[1] and res.rejected[1].error):find("not in team"), "a team bo is not in is rejected")
c, res = http(bokey, "POST", "/team/artifacts", { versions = { { scope = "../x", art = forged } } })
ck(c == 200 and type(res) == "table" and res.accepted == 0, "a scope that is not a team name is rejected")
ck(not has(hubroot .. "/ops/skill/sneak"), "nothing was written for them")
c, res = http(bokey, "GET", "/team/artifacts?since=0")
local mark = type(res) == "table" and res.watermark or 0
ck(c == 200 and mark > 0, "a pull answers a watermark")
c, res = http(bokey, "GET", "/team/artifacts?since=" .. mark)
ck(c == 200 and type(res) == "table" and #res.versions == 0, "nothing after the watermark")
assert(moot.write({ kind = "skill", id = "review", scope = "eng", body = { instructions = "read three times" } }))
c, res = http(bokey, "GET", "/team/artifacts?since=" .. mark)
ck(c == 200 and type(res) == "table" and #res.versions == 1 and res.versions[1].art.body.instructions == "read three times",
  "a new version is after it")
-- a hub that went back to an older copy (tests/team_rollout_drill.lua does it whole)
local at = type(res) == "table" and res.at
mark = type(res) == "table" and res.watermark or 0
ck(type(at) == "string" and #at == 32, "a watermark comes with a mark of what the log has there")
c, res = http(bokey, "GET", "/team/artifacts?since=" .. mark .. "&at=" .. tostring(at))
ck(c == 200 and #res.versions == 0 and res.reset == nil and res.at == at, "shown again, it is good")
c, res = http(bokey, "GET", "/team/artifacts?since=" .. mark .. "&at=" .. ("0"):rep(32))
ck(c == 200 and res.reset == true and #res.versions > 1, "with another mark the answer starts at the beginning and says so")
c, res = http(bokey, "GET", "/team/artifacts?since=" .. (mark + 1000))
ck(c == 200 and res.reset == true and #res.versions > 1, "as it does for a watermark the log never reached, with no mark")
c, res = http(bokey, "GET", "/team/artifacts?since=" .. mark)
ck(c == 200 and res.reset == nil and #res.versions == 0, "an older member sends no mark and is served as before")

-- ---- 4b. team secrets (BTEAM-75) -------------------------------------------------------
local TS = require("teamsecrets")
if TS.can_travel() then
  local VALUE = "tok-eng-" .. string.format("%08x%08x", math.random(0, 0x7fffffff), os.time())
  local OPSV = "tok-ops-" .. string.format("%08x", math.random(0, 0x7fffffff))
  assert(TS.set("ENG_TOKEN", "eng", VALUE))
  assert(TS.set("OPS_TOKEN", "ops", OPSV))
  out, code = member("bo", "human:bo", "sync --json")
  r = select(2, pcall(json.decode, out))
  local sec = type(r) == "table" and r.secrets or {}
  eq(code, 0, "bo syncs with team secrets on the hub: " .. out)
  eq(type(sec.names) == "table" and table.concat(sec.names, ","), "ENG_TOKEN", "only the eng secret is delivered")
  ck(not out:find(VALUE, 1, true) and not out:find(OPSV, 1, true), "no value in what sync says")
  -- the wire: a blob for bo's key, and nothing for a team bo is not in
  local fake = select(1, TS.box_key("human:nobody"))
  c, res = http(bokey, "POST", "/team/secrets", { box_key = fake })
  ck(c == 200 and type(res) == "table" and #res.secrets == 1 and res.secrets[1].name == "ENG_TOKEN",
    "the route seals only what bo's teams may use")
  local wire = json.encode(res)
  ck(not wire:find(VALUE, 1, true), "the value is not on the wire")
  -- bo's machine: the secret reaches bo's MCP server, from bo's own store
  local probe = base .. "/probe.lua"
  local envout = base .. "/bo-env.out"
  local pf = io.open(probe, "w")
  pf:write(string.format([[
local out = %q
print("has_eng=" .. tostring(auth.has_team_secret("ENG_TOKEN")))
print("has_ops=" .. tostring(auth.has_team_secret("OPS_TOKEN")))
local names, err = bog.mcphost.add{ name = "bo_srv", command = "python3",
  args = { "tests/mock_mcp.py", "--env-out", "TOK=" .. out }, env = { TOK = "${ENG_TOKEN}" } }
print("added=" .. tostring(names ~= nil) .. " " .. tostring(err))
bog.mcphost.drop("bo_srv")
os.exit(0)
]], envout))
  pf:close()
  local function probe_bo()
    os.remove(envout)
    local pr = proc.run(string.format("env -u BOGGART_SERVE_TOKEN BOGGART_HOME=%s BOGGART_TEAM_DIR=%s "
      .. "BOGGART_PRINCIPAL=human:bo %s --eval %s 2>&1", shq(base .. "/bo"), shq(base .. "/bo-team"), shq(bin),
      shq(probe)), 60)
    return pr.out or "", require("util").read_file(envout)
  end
  local pout, got = probe_bo()
  ck(pout:find("has_eng=true", 1, true) and pout:find("has_ops=false", 1, true), "bo's store holds eng's secret, not ops': " .. pout)
  ck(got == VALUE, "bo's MCP server gets the token delivered by the hub (" .. tostring(pout) .. ")")
  os.remove(envout)
  local function scan(dir, needle, hits)
    for _, name in ipairs(sys.listdir(dir) or {}) do
      local p = dir .. "/" .. name
      local kind = sys.stat(p)
      if kind == "dir" then scan(p, needle, hits)
      elseif kind == "file" and (require("util").read_file(p) or ""):find(needle, 1, true) then hits[#hits + 1] = p end
    end
    return hits
  end
  local hits = scan(base .. "/bo", VALUE, scan(base .. "/bo-team", VALUE, {}))
  eq(#hits, 0, "no file on bo's machine holds the value in the clear" .. (hits[1] and (": " .. hits[1]) or ""))
  -- the hub stops delivering it: the next sync removes it from bo's machine
  assert(TS.remove("ENG_TOKEN"))
  out, code = member("bo", "human:bo", "sync --json")
  r = select(2, pcall(json.decode, out))
  eq(type(r) == "table" and r.secrets and #r.secrets.names, 0, "nothing delivered now: " .. out)
  pout = probe_bo()
  ck(pout:find("has_eng=false", 1, true), "and bo's machine no longer holds it: " .. pout)
  TS.remove("OPS_TOKEN")
else
  io.write("teamhub: team secrets on sync skipped (no ECDH in this build)\n")
end

-- ---- 4c. joining with work of one's own (BTEAM-74) -------------------------------------------
-- dee already has an eng team on her machine and her own edit of `review`,
-- the artifact the hub also holds. Joining and the first sync keep both.
do
  out, code = member("dee", "human:dee", "join eng")
  eq(code, 0, "dee has a team eng of her own: " .. out)
  local df = io.open(base .. "/dee-review.json", "w"); df:write('{"instructions":"dee: read the tests"}'); df:close()
  out, code = member("dee", "human:dee", "share skill review --team eng --file " .. shq(base .. "/dee-review.json"))
  eq(code, 0, "and her own version of review: " .. out)
  local dir = base .. "/dee-team/eng/skill/review"
  local mine = sys.listdir(dir) or {}
  eq(#mine, 1, "one version, hers")
  local before = require("util").read_file(dir .. "/" .. tostring(mine[1]))
  c, res = http(owner, "POST", "/team/invites", { principal = "dee", teams = { "eng" } })
  eq(c, 201, "she is invited into eng")
  -- the invite is all `team join` needs
  out, code = member("dee", "human:dee", "join " .. shq(type(res) == "table" and by_name(res.url) or ""))
  eq(code, 0, "team join takes the invite link: " .. out)
  ck(out:find("joined http", 1, true), "and joins the hub, not a team of that name: " .. out)
  out, code = member("dee", "human:dee", "sync --json")
  eq(code, 0, "her first sync: " .. out)
  local okd, dr = pcall(json.decode, out)
  dr = okd and type(dr) == "table" and dr or {}
  eq(dr.pushed, 1, "her edit goes up")
  ck((dr.pulled or 0) >= 2, "the team's versions come down")
  eq(require("util").read_file(dir .. "/" .. tostring(mine[1])), before, "her file is as she left it")
  ck(not has(base .. "/dee-team/ops") and not has(base .. "/dee-team/_private/skill/mine"),
    "nothing of a team she was not invited to")
  -- hers was written last, so it is the body on both sides; the hub's edit,
  -- which she had not seen, is kept beside it as a conflict
  moot.invalidate()
  local hub = moot.get("skill", "review", { principal = "human:ana" })
  eq(hub and hub.body.instructions, "dee: read the tests", "the newer edit, hers, is what review says")
  eq(hub and #hub.conflicts, 1, "and the team's is kept as a conflict")
  local here = moot.get("skill", "review", { root = base .. "/dee-team", principal = "human:ana" })
  eq(here and here.version, hub and hub.version, "her machine reads the same")
  eq(here and #here.conflicts, 1, "with the same conflict")
end

-- a version changed on the hub's disk is refused, and a script can tell
if moot.can_sign() then
  local util = require("util")
  local _, path = assert(moot.write({ kind = "note", id = "tampered", scope = "eng", body = { text = "as signed" } }))
  require("teamhub").index()   -- the hub has seen it
  local raw = util.read_file(path)
  assert(util.write_file(path, (raw:gsub("as signed", "as edited"))))
  out, code = member("bo", "human:bo", "sync --json")
  r = select(2, pcall(json.decode, out))
  ck(type(r) == "table" and r.refused and #r.refused == 1, "the refused version is in the JSON: " .. out)
  eq(code, 1, "and sync --json exits 1 for it, as sync does")
  assert(util.write_file(path, raw))
  out, code = member("bo", "human:bo", "sync --json")
  eq(code, 0, "and 0 once the file is put right: " .. out)
end

-- ---- 5. revocation -----------------------------------------------------------------------------
assert(T.rm(bost.token_id))
out, code = member("bo", "human:bo", "sync")
eq(code, 1, "a revoked key cannot sync: " .. out)

-- ---- 6. session shares (BTEAM-31) -----------------------------------------------------------------
local sid = bog.store.sess_create("parser work", "m")
local msgs = { { role = "user", content = "fix the parser" },
               { role = "assistant", content = { { type = "text", text = "looking at the lexer" } } } }
bog.store.sess_save(sid, "parser work", "m", msgs)
local share
c, share = http(owner, "POST", "/team/shares", { session_id = sid })
eq(c, 201, "the owner shares a session")
share = type(share) == "table" and share or {}
eq(share.kind, "session-share", "the invitation is a session-share document")
eq(share.cursor, 0, "from the start")
ck(type(share.url) == "string" and share.url:find("#follow=", 1, true), "with a follow link")
c = http(share.code, "GET", "/team/shares/" .. share.share .. "/events")
eq(c, 403, "the invitation itself reads nothing")

out, code = member("cy", "human:cy", "follow " .. shq(by_name(share.url)) .. " --once --json")
eq(code, 0, "cy follows with the link: " .. out)
local lines = {}
for l in out:gmatch("[^\n]+") do local okl, e = pcall(json.decode, l); if okl and type(e) == "table" then lines[#lines + 1] = e end end
eq(#lines, 2, "both messages arrive")
eq(lines[2] and lines[2].text, "looking at the lexer", "flattened to text")
c = http(share.code, "POST", "/team/follow", {})
ck(c == 401 or c == 410, "a share invitation works once (got " .. tostring(c) .. ")")

msgs[3] = { role = "user", content = "now the grammar" }
bog.store.sess_save(sid, "parser work", "m", msgs)
out, code = member("cy", "human:cy", "follow " .. shq(share.share) .. " --once --json")
eq(code, 0, "cy polls again by share id: " .. out)
lines = {}
for l in out:gmatch("[^\n]+") do local okl, e = pcall(json.decode, l); if okl and type(e) == "table" then lines[#lines + 1] = e end end
ck(#lines == 1 and lines[1].seq == 3 and lines[1].text == "now the grammar", "only the new message, from the kept cursor")

local cyst = json.decode(require("util").read_file(base .. "/cy/team/hub.json") or "{}")
local cykey = cyst.follows and cyst.follows[share.share] and cyst.follows[share.share].token
ck(type(cykey) == "string" and #cykey > 16, "cy's machine keeps its follower token")
c = http(cykey, "GET", "/team/artifacts")
eq(c, 403, "a follower's token reads no artifacts")
c = http(cykey, "GET", "/sessions")
eq(c, 403, "nor the session itself")
local other
c, other = http(owner, "POST", "/team/shares", { session_id = sid, from_now = true })
eq(c, 201, "a second share, from now")
eq(type(other) == "table" and other.cursor, 3, "its cursor is the current end")
c = http(cykey, "GET", "/team/shares/" .. other.share .. "/events")
eq(c, 403, "cy's token does not follow the other share")
c, res = http(owner, "GET", "/team/shares/" .. other.share .. "/events?cursor=0")
ck(c == 200 and type(res) == "table" and #res.events == 0 and res.cursor == 3,
  "a cursor before the share's own is raised to it")
c, res = http(owner, "GET", "/team/shares")
ck(c == 200 and type(res) == "table" and #res.shares == 2, "the owner lists both shares")

-- waiting: nothing new, so the request is held until its wait runs out
local uv = require("uv")
local t0 = uv.now()
c, res = http(owner, "GET", "/team/shares/" .. share.share .. "/events?cursor=3&wait=2")
uv.update_time()
ck(c == 200 and type(res) == "table" and #res.events == 0 and uv.now() - t0 >= 1500,
  "a wait with nothing new is held for the wait (" .. tostring(uv.now() - t0) .. " ms)")
-- and answered as soon as a message is saved
local function later(ms, fn)
  local t = uv.new_timer()
  uv.timer_start(t, ms, 0, function() pcall(uv.close, t); fn() end)
end
later(400, function() msgs[4] = { role = "assistant", content = "grammar fixed" }; bog.store.sess_save(sid, "parser work", "m", msgs) end)
t0 = uv.now()
c, res = http(owner, "GET", "/team/shares/" .. share.share .. "/events?cursor=3&wait=10")
uv.update_time()
ck(c == 200 and type(res) == "table" and #res.events == 1 and res.events[1].text == "grammar fixed",
  "a held request answers with the new message")
ck(uv.now() - t0 < 8000, "as soon as it is saved, not at the end of the wait (" .. tostring(uv.now() - t0) .. " ms)")
-- `team follow` without --once: the first answer, then a wait on the hub
later(1500, function() msgs[5] = { role = "user", content = "ship it" }; bog.store.sess_save(sid, "parser work", "m", msgs) end)
out, code = member("cy", "human:cy", "follow " .. shq(share.share) .. " --timeout 4 --json")
eq(code, 0, "cy follows for a while: " .. out)
ck(out:find("grammar fixed", 1, true) and out:find("ship it", 1, true),
  "it prints what was there and what arrived while it waited: " .. out)

-- the session is compacted: a summary in place of what cy has read, and the
-- newest messages kept. What is said after it still arrives (tests/team_compacted.lua)
msgs = { { role = "user", content = "[Earlier conversation compacted. Durable summary follows.]\nthe parser, fixed" },
  msgs[4], msgs[5] }
bog.store.sess_save(sid, "parser work", "m", msgs)
out, code = member("cy", "human:cy", "follow " .. shq(share.share) .. " --once --json")
ck(code == 0 and not out:find("parser", 1, true), "cy has read all there is: " .. out)
msgs[4] = { role = "assistant", content = "shipped" }
bog.store.sess_save(sid, "parser work", "m", msgs)
out, code = member("cy", "human:cy", "follow " .. shq(share.share) .. " --once --json")
ck(code == 0 and out:find("shipped", 1, true) and not out:find("ship it", 1, true),
  "and gets what is said after a compaction, once: " .. out)

c = http(owner, "DELETE", "/team/shares/" .. share.share)
eq(c, 200, "the owner ends the share")
out, code = member("cy", "human:cy", "follow " .. shq(share.share) .. " --once")
eq(code, 1, "its follower is stopped: " .. out)
c = http(cykey, "GET", "/team/shares/" .. share.share .. "/events")
eq(c, 401, "the follower's token was revoked with it")

S.stop()
if fails > 0 then io.write("FAIL teamhub: ", fails, " of ", count, " check(s)\n"); os.exit(1) end
print("teamhub: " .. count .. " checks passed")
