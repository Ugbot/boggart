-- team_secrets.lua -- secrets that belong to teams (BTEAM-75; lua/teamsecrets.lua,
-- src/lauth.c, src/lmcp.c).
--
-- ana is in ops, bo is not. A team secret for ops is set once. An MCP server
-- ana starts that names it as ${OPS_TOKEN} in its env gets the token; the same
-- server started by bo gets nothing. The value never comes back into Lua, is
-- sealed in the credential file with its team list, and is in no file under
-- the test's home or the store.
if package.config:sub(1, 1) == "\\" then return 0 end

local fails, count = 0, 0
local function ck(c, msg) count = count + 1; if not c then fails = fails + 1; io.write("  FAIL: ", msg, "\n") end; return c end
local function eq(a, b, msg) return ck(a == b, string.format("%s (got %s, want %s)", msg, tostring(a), tostring(b))) end

local base = os.tmpname() .. "_boggart_team_secrets"
bog.userdir = base .. "/home"
sys.mkdir_p(bog.userdir)
if bog.db then bog.db:close() end
bog.db = nil
bog.store.open()

local A = require("access")
local TS = require("teamsecrets")
local P = require("principals")

if not ck(TS.available(), "this build has team secrets") then os.exit(1) end

-- A value made for this run, so finding it anywhere is this test's doing.
local VALUE = "tok-team-" .. string.format("%08x%08x", math.random(0, 0x7fffffff), os.time())

ck(A.join("human:ana", "ops"), "ana joins ops")
ck(A.join("human:bo", "design"), "bo joins design")

local ok, err = TS.set("OPS_TOKEN", "ops", VALUE)
ck(ok == true, "set the ops team secret (" .. tostring(err) .. ")")
ck(TS.exists("OPS_TOKEN"), "the store holds it")
ck(not auth.has_secret("OPS_TOKEN"), "it is not a personal secret")
local listed = TS.list()
eq(#listed, 1, "one team secret listed")
eq(listed[1] and listed[1].name, "OPS_TOKEN", "by name")
eq(listed[1] and table.concat(listed[1].teams, ","), "ops", "with its team")
for _, r in ipairs(auth.team_secrets()) do
  for k, v in pairs(r) do
    ck(k == "name" or k == "teams", "the listing carries only name and teams, not " .. tostring(k))
    ck(not tostring(v):find(VALUE, 1, true), "the listing carries no value")
  end
end
ck(select(1, TS.set("BAD", "", VALUE)) == nil, "a team secret with no team is refused")
ck(select(1, auth.set_team_secret("BAD", "ops,../x", VALUE)) == nil, "a malformed team name is refused in C")

-- Start the same server as each principal and see what reached it.
local function as(principal) bog.store.kv_set(P.SETTING, principal) end
local function started_with(server)
  local out = bog.userdir .. "/" .. server .. ".env"
  os.remove(out)
  local names, aerr = bog.mcphost.add{ name = server, command = "python3",
    args = { "tests/mock_mcp.py", "--env-out", "TOK=" .. out }, env = { TOK = "${OPS_TOKEN}" } }
  ck(names ~= nil, server .. " connects (" .. tostring(aerr) .. ")")
  local f = io.open(out, "rb")
  local got = f and f:read("a") or nil
  if f then f:close() end
  os.remove(out)
  bog.mcphost.drop(server)
  return got
end

as("ana")
eq(P.acting(), "human:ana", "acting as ana")
ck(TS.may_use("OPS_TOKEN"), "ana may use it")
local got = started_with("ana_server")
ck(got == VALUE, "a member's MCP server gets its token from the team secret")

as("bo")
eq(P.acting(), "human:bo", "acting as bo")
ck(not TS.may_use("OPS_TOKEN"), "bo may not")
got = started_with("bo_server")
eq(got, "", "a non-member's server gets nothing: not the value, not the reference")

-- bo joins ops: now bo's server gets it too.
A.join("human:bo", "ops")
got = started_with("bo_server2")
ck(got == VALUE, "after joining the team, bo's server gets it")
A.leave("human:bo", "ops")

-- A personal secret of the same name wins for whoever has one.
auth.set_secret("OPS_TOKEN", "personal-" .. VALUE:sub(-6))
got = started_with("bo_personal")
eq(got, "personal-" .. VALUE:sub(-6), "a personal secret of the same name wins")
auth.set_secret("OPS_TOKEN", "")

-- At rest: sealed, team list inside the seal, nothing in the clear.
local function read(p) local f = io.open(p, "rb"); local s = f and f:read("a") or ""; if f then f:close() end; return s end
local file = read(auth.path())
if auth.storage().crypto then
  ck(file:find("tsecret.OPS_TOKEN=enc1:", 1, true), "the team secret is sealed under its own record")
  ck(not file:find("ops|", 1, true), "its team list is inside the seal")
end

-- No file under the test's home or the store holds the value.
local function scan(dir, hits)
  for _, name in ipairs(sys.listdir(dir) or {}) do
    local p = dir .. "/" .. name
    local kind = sys.stat(p)
    if kind == "dir" then scan(p, hits)
    elseif kind == "file" and read(p):find(VALUE, 1, true) then hits[#hits + 1] = p end
  end
  return hits
end
local hits = scan(bog.userdir, {})
local home = os.getenv("HOME")
if home and home ~= "" then scan(home, hits) end
local dirof = auth.path():match("^(.*)/[^/]*$")
if dirof then scan(dirof, hits) end
eq(#hits, 0, "no file holds the value in the clear" .. (hits[1] and (": " .. hits[1]) or ""))

-- The CLI lists it with its team and never its value.
local text = require("mcpcli").main({ "secret", "list" })
ck(text:find("OPS_TOKEN", 1, true) and text:find("team: ops", 1, true), "`mcp secret list` names it and its team")
ck(not text:find(VALUE, 1, true), "and not its value")

-- Between machines: sealed to a member's box key, opened straight into a
-- store (what a hub's /team/secrets and `team sync` do; tests/teamhub.lua
-- runs it over HTTP).
if TS.can_travel() then
  local anakey = assert(TS.box_key("human:ana"))
  ck(#anakey == 130 and anakey:match("^04"), "ana has a box key")
  ck(anakey ~= select(1, auth.signing_key("human:ana")), "apart from her signing key")
  local items = TS.sealed_for("human:ana", anakey)
  eq(#items, 1, "one team secret is sealed for ana")
  local it = items[1] or {}
  eq(it.name, "OPS_TOKEN", "the ops one")
  eq(it.teams, "ops", "with its teams")
  ck(type(it.blob) == "string" and not it.blob:find(VALUE, 1, true), "the blob does not carry the value in the clear")
  local hexval = VALUE:gsub(".", function(ch) return string.format("%02x", ch:byte()) end)
  ck(not it.blob:find(hexval, 1, true), "nor in hex")
  eq(#TS.sealed_for("human:bo", assert(TS.box_key("human:bo"))), 0, "nothing is sealed for bo, who is not in ops")
  local nb, nerr = auth.seal_team_secret("OPS_TOKEN", anakey, "design")
  ck(nb == nil and tostring(nerr):find("not for those teams", 1, true), "C refuses to seal for other teams: " .. tostring(nerr))
  local again = TS.sealed_for("human:ana", anakey)[1]
  ck(again and again.blob ~= it.blob, "two seals of one value differ (a fresh key each)")
  -- what opens it: only ana's key, only as the secret and teams it was sealed as
  TS.remove("OPS_TOKEN")
  ck(not TS.exists("OPS_TOKEN"), "removed before delivery")
  ck(TS.open("human:bo", it) == nil, "bo's box key does not open ana's blob")
  ck(TS.open("human:ana", { name = "OTHER", teams = "ops", blob = it.blob }) == nil, "nor under another name")
  ck(TS.open("human:ana", { name = "OPS_TOKEN", teams = "ops,design", blob = it.blob }) == nil, "nor with its teams widened")
  local flipped = it.blob:sub(1, -3) .. (it.blob:sub(-2) == "00" and "01" or "00")
  ck(TS.open("human:ana", { name = "OPS_TOKEN", teams = "ops", blob = flipped }) == nil, "nor changed on the way")
  ck(not TS.exists("OPS_TOKEN"), "none of those stored anything")
  local okd, derr = TS.open("human:ana", it)
  ck(okd == true, "ana's key opens it into the store (" .. tostring(derr) .. ")")
  eq(table.concat(TS.list()[1] and TS.list()[1].teams or {}, ","), "ops", "as a team secret for ops")
  as("ana")
  ck(started_with("ana_delivered") == VALUE, "and ana's MCP server gets the delivered value")
end

-- Removing it: a member's server then gets nothing.
ck(TS.remove("OPS_TOKEN"), "remove the team secret")
ck(not TS.exists("OPS_TOKEN"), "gone")

io.write(string.format("team_secrets: %d/%d passed\n", count - fails, count))
os.exit(fails == 0 and 0 or 1)
