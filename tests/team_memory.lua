-- team_memory.lua -- memories shared with a team as moot artifacts
-- (BTEAM-30, docs/memory.md "Shared memories").
--   1. one store: `team share memory` writes the artifact; what a team folder
--      holds that is not a usable memory (a title on two lines, an id that is
--      not its title's, control bytes, a flood) is refused or bounded;
--   2. over git: ana shares, bo pulls and recalls it with its author and team,
--      cy (in another team) does not; ana's edit replaces bo's copy and leaves
--      bo's own memory of that title alone; bo's edit comes back to ana;
--      a withdrawn memory goes from recall on both;
--   3. over a hub: the same, by `team sync`.
-- Each person is a home and a team folder of their own, in boggart processes.
if package.config:sub(1, 1) == "\\" then return 0 end
local bin = os.getenv("BOGGART_TEST_BIN")
if not bin or bin == "" then io.write("team_memory: skipped (needs BOGGART_TEST_BIN)\n"); os.exit(77) end
local json, proc, util = require("json"), require("proc"), require("util")

local fails, count = 0, 0
local function ck(c, msg) count = count + 1; if not c then fails = fails + 1; io.write("  FAIL: ", msg, "\n") end; return c end
local function eq(a, b, msg) return ck(a == b, string.format("%s (got %s, want %s)", msg, tostring(a), tostring(b))) end
local function shq(s) return "'" .. tostring(s):gsub("'", "'\\''") .. "'" end
local base = os.tmpname() .. "_boggart_teammem"
sys.mkdir_p(base)

-- ---- 1. one store ------------------------------------------------------------------------
bog.userdir = base .. "/one"
sys.mkdir_p(bog.userdir)
if bog.db then bog.db:close() end
bog.db = nil
bog.store.open()
bog.store.kv_set("config.principal", "human:ana")
local moot, A, mem = require("moot"), require("access"), require("memory")
moot.root_override = base .. "/oneteam"
A.join("human:ana", "eng"); A.join("human:ana", "ops")
local function put(title, body, id, from)
  return assert(moot.write({ kind = "memory", id = id or mem.artifact_id(title), scope = "eng",
    body = { title = title, body = body } }, { principal = from or "human:bo" }))
end
mem.remember("deploy steps", "tag, then push the tag", { tier = "procedural", importance = 0.7 })
local out, code = A.main({ "share", "memory", "deploy steps", "--team", "eng" })
eq(code, 0, "ana shares a memory: " .. tostring(out))
out, code = A.main({ "share", "memory", "deploy steps" })
eq(code, 2, "a team is needed")
out, code = A.main({ "share", "memory", "deploy steps", "--team", "legal" })
eq(code, 1, "and one she is in")
out, code = A.main({ "share", "memory", "nothing", "--team", "eng" })
eq(code, 1, "and a memory that exists")
local art = moot.get("memory", mem.artifact_id("deploy steps"))
eq(art and art.body.tier, "procedural", "its tier travels"); eq(art and art.body.importance, 0.7, "and its importance")
eq(select(2, mem.recall("deploy"):gsub("tag, then push", "")), 1, "the author recalls her own once, not twice")
put("two\nlines", "x")
put("honest title", "claims another's id", mem.artifact_id("deploy steps") .. "x")
put("escape", "red \27[31malert\0 \194\155x")
moot.write({ kind = "memory", id = mem.artifact_id("huge"), scope = "eng",
  body = { title = "huge", body = string.rep("x", mem.SHARED_BODY_MAX + 1) } })
moot.invalidate()
local text = mem.recall("")
ck(not text:find("two", 1, true) and not text:find("another's id", 1, true) and not text:find("# huge", 1, true),
  "a bad title, a borrowed id and an oversized body are not recalled")
ck(text:find("red [31malert x", 1, true) or text:find("red [31malert", 1, true), "text is recalled")
ck(not text:find("[%z\27]") and not text:find("\194\155", 1, true), "without its control bytes")
-- the same memory in two of her teams is one memory
moot.write({ kind = "memory", id = mem.artifact_id("escape"), scope = "ops", body = { title = "escape", body = "plain" } },
  { principal = "human:bo" })
moot.invalidate()
eq(select(2, mem.recall("escape"):gsub("# escape", "")), 1, "shared with two of the reader's teams, recalled once")
-- taken out of one of them, it stays in the other
mem.remember("rota", "ana on mondays")
A.main({ "share", "memory", "rota", "--team", "eng" }); A.main({ "share", "memory", "rota", "--team", "ops" })
out, code = A.main({ "withdraw", "memory", "rota", "--team", "eng" })
eq(code, 0, "withdrawn from one team: " .. tostring(out))
eq(table.concat((moot.get("memory", mem.artifact_id("rota")) or { teams = {} }).teams, ","), "ops", "the other keeps it")
-- a flood does not grow everyone's prompt
mem.SHARED_MAX, mem.SHARED_INDEX = 6, 2
for i = 1, 9 do put("flood " .. i, "n" .. i) end
moot.invalidate()
local index = mem.index_text()
eq(select(2, index:gsub("shared by human:bo", "")), 2, "the index lists a bounded number")
ck(index:find("more shared by your teams", 1, true), "and says there are more")
local n = bog.db:query("SELECT COUNT(*) AS n FROM memory WHERE project LIKE 'moot:%:eng'")[1].n
eq(n, 6, "a team's copies are bounded, the newest kept")
mem.SHARED_MAX, mem.SHARED_INDEX = 500, 40
-- consolidation does not take what the team holds, nor does forget
moot.write({ kind = "memory", id = mem.artifact_id("wip"), scope = "eng",
  body = { title = "wip", body = "a working note", tier = "working" } }, { principal = "human:bo" })
moot.invalidate()
mem.recall("wip")
require("recall").sweep(os.time() + 400 * 86400)
ck(mem.recall("working note"):find("from human:bo", 1, true), "a shared working memory is not swept")
ck(mem.tools.forget.run({ title = "wip" }):find("withdraws it", 1, true), "forget says whose it is")
-- another repository's folder is another set
moot.root_override = base .. "/elsewhere"
eq(mem.recall("working note"), "", "a memory of one repository's team folder stays with it")
moot.root_override = nil

-- ---- people -------------------------------------------------------------------------------
local function env(who, team)
  sys.mkdir_p(base .. "/" .. who)
  return string.format("env -u BOGGART_SERVE_TOKEN -u BOGGART_SERVE_TOKEN_FILE -u BOGGART_TEAMS HOME=%s BOGGART_HOME=%s "
    .. "BOGGART_TEAM_DIR=%s BOGGART_PRINCIPAL=human:%s ANTHROPIC_API_KEY=test-key ANTHROPIC_BASE_URL=http://127.0.0.1:1 ",
    shq(base .. "/" .. who), shq(base .. "/" .. who), shq(team), (who:gsub("hub$", "")))
end
local function machines(teamdir)
  local function on(who, args)
    local r = proc.run(env(who, teamdir(who)) .. shq(bin) .. " " .. args .. " 2>&1", 120)
    return r.out or "", r.code
  end
  local P = {}
  function P.must(who, args) local o, c = on(who, args); eq(c, 0, who .. ": " .. args .. ": " .. o); return o end
  local nfile = 0
  function P.lua(who, src)
    nfile = nfile + 1
    local f = base .. "/p" .. nfile .. ".lua"
    assert(util.write_file(f, "local mem = require('memory')\n" .. src .. "\nreturn 0\n"))
    return P.must(who, "--eval " .. shq(f))
  end
  function P.remember(who, title, text_)
    P.lua(who, string.format("assert(mem.remember(%q, %q))", title, text_))
  end
  function P.recall(who, q) return P.lua(who, string.format("io.write(mem.recall(%q))", q)) end
  return P
end

-- the drill both bindings run: carry(from, to) moves what one wrote to the other
local function drill(P, a, b, c, carry)
  P.remember(a, "staging password", "it rotates on fridays")
  P.must(a, "team share memory 'staging password' --team eng")
  carry(a, b)
  local got = P.recall(b, "staging")
  ck(got:find("# staging password   (crew eng, from human:ana)", 1, true) and got:find("fridays", 1, true),
    "bo recalls it, with its team and author: " .. got)
  ck(P.lua(b, "io.write(mem.index_text())"):find("staging password (shared by human:ana)", 1, true),
    "and his prompt's index names it")
  if c then
    carry(a, c)
    eq(P.recall(c, "staging"), "", "cy, in another team, does not")
  end
  -- an edit replaces the copy; bo's own memory of that title is his
  P.remember(b, "staging password", "bo: ask ana")
  P.remember(a, "staging password", "it rotates on mondays")
  P.must(a, "team share memory 'staging password' --team eng")
  carry(a, b)
  got = P.recall(b, "staging")
  ck(got:find("mondays", 1, true) and not got:find("fridays", 1, true), "ana's edit replaces the copy: " .. got)
  ck(got:find("bo: ask ana", 1, true), "bo's own memory of that title is untouched")
  -- bo's edit goes back
  P.remember(b, "staging password", "it rotates on tuesdays now")
  P.must(b, "team share memory 'staging password' --team eng")
  carry(b, a)
  got = P.recall(a, "staging")
  ck(got:find("tuesdays now", 1, true) and got:find("from human:bo", 1, true), "bo's edit reaches ana: " .. got)
  ck(got:find("mondays", 1, true), "beside her own")
  -- withdrawal
  P.must(b, "team withdraw memory 'staging password'")
  carry(b, a)
  ck(not P.recall(a, "staging"):find("tuesdays", 1, true), "withdrawn, it is gone from ana's recall")
  ck(P.recall(b, "staging"):find("tuesdays", 1, true), "bo keeps his own memory")
end

local pid
local ok, err = xpcall(function()
  -- ---- 2. over git --------------------------------------------------------------------------
  local function sh(cmd)
    local r = proc.run("export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1; " .. cmd .. " 2>&1", 60)
    if r.code ~= 0 then error("setup failed: " .. cmd .. "\n" .. tostring(r.out)) end
  end
  sh("git init -q --bare " .. shq(base .. "/remote.git"))
  local function clone(who) return base .. "/" .. who .. "-repo" end
  for _, who in ipairs({ "ana", "bo", "cy" }) do
    sh("git clone -q " .. shq(base .. "/remote.git") .. " " .. shq(clone(who)))
    sh("cd " .. shq(clone(who)) .. " && git config user.name t && git config user.email t@example.com && git checkout -q -B main")
  end
  local P = machines(function(who) return clone(who) .. "/.boggart/team" end)
  P.must("ana", "team join eng"); P.must("bo", "team join eng"); P.must("cy", "team join ops")
  drill(P, "ana", "bo", "cy", function(from, to)
    sh("cd " .. shq(clone(from)) .. " && git add -A && (git diff --cached --quiet || git commit -qm team) && git push -q origin main")
    sh("cd " .. shq(clone(to)) .. " && git add -A && (git diff --cached --quiet || git commit -qm team) "
      .. "&& git pull -q --no-rebase --no-edit origin main")
  end)

  -- ---- 3. over a hub --------------------------------------------------------------------------
  local uv = require("uv")
  P = machines(function(who) return base .. "/" .. who .. "-team" end)
  P.must("anahub", "team join eng"); P.must("anahub", "team join ops")
  local log = base .. "/hub.log"
  local p = io.popen(string.format("exec %s %s serve --port 0 --model claude-test-local >%s 2>&1 </dev/null & echo $!",
    env("anahub", base .. "/anahub-team"), shq(bin), shq(log)))
  pid = tonumber(p:read("l")); p:close()
  local port
  local at = uv.hrtime() + 120e9
  repeat
    port = (util.read_file(log) or ""):match("serving on http://127%.0%.0%.1:(%d+)")
    if not port then uv.sleep(50) end
  until port or uv.hrtime() > at
  if not ck(port, "the hub came up: " .. tostring(util.read_file(log))) then return end
  for who, team in pairs({ bohub = "eng", cyhub = "ops" }) do
    local okj, inv = pcall(json.decode, P.must("anahub", "team hub invite " .. who:gsub("hub$", "") .. " --team " .. team
      .. " --json --url http://127.0.0.1:" .. port))
    P.must(who, "team join " .. shq(okj and inv.url or ""))
  end
  drill(P, "anahub", "bohub", "cyhub", function(from, to)
    if from ~= "anahub" then P.must(from, "team sync") end
    if to ~= "anahub" then P.must(to, "team sync") end
  end)
end, debug.traceback)
if not ok then fails = fails + 1; io.write("  FAIL: ", tostring(err), "\n") end
if pid then os.execute(string.format("kill -KILL %d 2>/dev/null", pid)) end
if fails > 0 then io.write("FAIL team_memory: ", fails, " of ", count, " check(s) (", base, ")\n"); os.exit(1) end
sys.rmtree(base)
print("team_memory: " .. count .. " checks passed")
