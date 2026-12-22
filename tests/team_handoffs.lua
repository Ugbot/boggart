-- team_handoffs.lua -- a handoff between two machines through a team hub
-- (BTEAM-78; handoffs are lua/handoff.lua, the hub lua/teamhub.lua). The hub
-- (ana) runs in this process; bo is another boggart process with its own
-- home and team folder, talking to it over HTTP.
--   1. ana hands bo work in team eng; bo's `team sync` brings it into bo's
--      inbox as ana's. One ana kept on her machine, and one for team ops (bo
--      is not in it), do not travel;
--   2. bo accepts it on his machine; his next sync carries the answer back,
--      and on the hub it is accepted by human:bo with his note;
--   3. bo hands ana work through eng; after his sync it is in ana's inbox as
--      bo's, ana declines it, and bo's next sync shows it declined with her
--      reason;
--   4. a version that answers a handoff for someone else (cy answering bo's)
--      or claims a sender that did not write it is ignored and reported; a
--      handoff to a team the sender is not in is refused.
if package.config:sub(1, 1) == "\\" then return 0 end
local bin = os.getenv("BOGGART_TEST_BIN")
if not bin or bin == "" then io.write("team_handoffs: skipped (needs BOGGART_TEST_BIN)\n"); os.exit(77) end
local json = require("json")
local proc = require("proc")

local fails, count = 0, 0
local function ck(c, msg) count = count + 1; if not c then fails = fails + 1; io.write("  FAIL: ", msg, "\n") end; return c end
local function eq(a, b, msg) return ck(a == b, string.format("%s (got %s, want %s)", msg, tostring(a), tostring(b))) end
local function shq(s) return "'" .. tostring(s):gsub("'", "'\\''") .. "'" end
local function decode(out)
  local okj, v = pcall(json.decode, tostring(out):match("^%s*(.-)%s*$"))
  if okj and type(v) == "table" then return v end
  okj, v = pcall(json.decode, tostring(out):match("%b{}") or "")
  if okj and type(v) == "table" then return v end
  okj, v = pcall(json.decode, tostring(out):match("%b[]") or "")
  return okj and type(v) == "table" and v or {}
end

local base = os.tmpname() .. "_boggart_team_handoffs"
sys.mkdir_p(base)
bog.userdir = base .. "/hub"
sys.mkdir_p(bog.userdir)
if bog.db then bog.db:close() end
bog.db = nil
bog.store.open()
bog.store.kv_set("config.principal", "human:ana")
local moot = require("moot")
local A = require("access")
local H = require("handoff")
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

local function bo(args)
  sys.mkdir_p(base .. "/bo")
  local cmd = string.format("env -u BOGGART_SERVE_TOKEN -u BOGGART_SERVE_TOKEN_FILE BOGGART_HOME=%s "
    .. "BOGGART_TEAM_DIR=%s BOGGART_PRINCIPAL=human:bo %s team %s 2>&1",
    shq(base .. "/bo"), shq(base .. "/bo-team"), shq(bin), args)
  local r = proc.run(cmd, 60)
  return r.out or "", r.code
end

local _, inv = http(owner, "POST", "/team/invites", { principal = "bo", teams = { "eng" } })
local out, code = bo("hub join " .. shq(type(inv) == "table" and inv.url or ""))
eq(code, 0, "bo joins the hub into eng: " .. out)

-- ---- 1. ana -> bo ---------------------------------------------------------------------------
local h, why = H.create{ to = "bo", title = "finish the parser", body = "lexer done; grammar left",
  thread_id = "t_parser", refs = { branch = "parser" }, team = "eng" }
ck(h, "ana hands bo work through eng: " .. tostring(why))
h = h or {}
eq(h.team, "eng", "it records the team it travels in")
local kept = assert(H.create{ to = "bo", title = "stays here" })
local ops = assert(H.create{ to = "cy", title = "rotate the pager", team = "ops" })
eq(#moot.read({ kind = "handoff" }), 2, "the two team handoffs are artifacts in the hub's folder")

out, code = bo("sync --json")
eq(code, 0, "bo syncs: " .. out)
local res = decode(out)
eq(res.handoffs and res.handoffs.added, 1, "one handoff arrives")
out, code = bo("handoff inbox --json")
eq(code, 0, "bo reads his inbox: " .. out)
local inbox = decode(out)
eq(#inbox, 1, "it holds one handoff: " .. out)
local got = inbox[1] or {}
eq(got.id, h.id, "the eng one")
eq(got.from_principal, "human:ana", "from ana")
eq(got.to_principal, "human:bo", "to bo")
eq(got.body, "lexer done; grammar left", "with its body")
eq(got.thread_id, "t_parser", "its thread")
eq(type(got.refs) == "table" and got.refs.branch, "parser", "and its refs")
eq(got.expires_at, h.expires_at, "and the same deadline")
ck(not out:find(kept.id, 1, true) and not out:find(ops.id, 1, true), "neither the local one nor the ops one")

-- ---- 2. bo answers on his machine; the answer travels back -------------------------------------
out, code = bo("handoff accept " .. h.id .. " on it")
eq(code, 0, "bo accepts: " .. out)
eq(H.get(h.id).state, "open", "the hub has not heard yet")
out, code = bo("sync --json")
eq(code, 0, "bo syncs again: " .. out)
ck((decode(out).pushed or 0) >= 1, "his answer is pushed: " .. out)
local now = H.get(h.id)
eq(now.state, "accepted", "on the hub it is accepted")
eq(now.decided_by, "human:bo", "by bo")
eq(now.reason, "on it", "with his note")

-- ---- 3. bo -> ana, declined -----------------------------------------------------------------
out, code = bo("handoff to ana write the release notes --team eng --body 'changelog is in docs' --json")
eq(code, 0, "bo hands ana work: " .. out)
local back = decode(out)
ck(tostring(back.id):match("^ho_"), "it has an id: " .. out)
out, code = bo("handoff to ana nope --team ops")
eq(code, 1, "bo cannot use a team he is not in: " .. out)
ck(out:find("not in team ops", 1, true), "and is told why: " .. out)
out, code = bo("sync")
eq(code, 0, "bo syncs: " .. out)
local mine = H.inbox()
local found
for _, r in ipairs(mine) do if r.id == back.id then found = r end end
ck(found, "bo's handoff is in ana's inbox")
found = found or {}
eq(found.from_principal, "human:bo", "from bo")
eq(found.title, "write the release notes", "with its title")
eq(found.body, "changelog is in docs", "and body")
local d, derr = H.decline(back.id, nil, "busy until friday")
ck(d, "ana declines it: " .. tostring(derr))
out, code = bo("sync --json")
eq(code, 0, "bo syncs: " .. out)
eq(decode(out).handoffs and decode(out).handoffs.answered, 1, "one answer arrives")
out = bo("handoff show " .. back.id)
local shown = decode(out)
eq(shown.state, "declined", "on bo's machine it is declined: " .. out)
eq(shown.decided_by, "human:ana", "by ana")
eq(shown.reason, "busy until friday", "with her reason")

-- ---- 4. what a version may not say ------------------------------------------------------------
A.join("human:cy", "eng")
local h2 = assert(H.create{ to = "bo", title = "second", team = "eng" })
assert(moot.write({ kind = "handoff", id = h2.id, to = "human:bo", scope = "eng",
  body = { sender = "human:ana", title = "second", state = "accepted", decided_by = "human:cy",
           expires_at = h2.expires_at } }, { principal = "human:cy" }))
res = H.import()
local ignored = {}
for _, g in ipairs(res.ignored) do ignored[g.id] = g.error end
ck(ignored[h2.id], "cy's answer to bo's handoff is ignored")
eq(H.get(h2.id).state, "open", "and the handoff stays open")
assert(moot.write({ kind = "handoff", id = "ho_0123456789abcdef", to = "human:bo", scope = "eng",
  body = { sender = "human:ana", title = "forged", state = "open", expires_at = os.time() + 60 } },
  { principal = "human:cy" }))
res = H.import()
ignored = {}
for _, g in ipairs(res.ignored) do ignored[g.id] = g.error end
ck(ignored["ho_0123456789abcdef"], "a handoff that names a sender who did not write it is ignored")
eq(H.get("ho_0123456789abcdef"), nil, "and never enters the table")
local bad
bad, why = H.create{ to = "bo", title = "x", team = "sales" }
ck(not bad and tostring(why):find("not in team sales", 1, true), "a team the sender is not in is refused: " .. tostring(why))

S.stop()
if fails > 0 then io.write("FAIL team_handoffs: ", fails, " of ", count, " check(s)\n"); os.exit(1) end
print("team_handoffs: " .. count .. " checks passed")
