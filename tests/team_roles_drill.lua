-- team_roles_drill.lua -- the acceptance drill for shared roles (BTEAM-77;
-- docs/team.md, "Team quickstart"): two machines, two teams, one shared role,
-- one private skill, and each side sees exactly its intersection.
--   1. ana's machine is in eng and ops. She writes skills for both and one of
--      her own, makes the role `reviewer` and shares it with eng;
--   2. bo's machine gets only an invitation into eng. It names no principal of
--      its own, so it has the OS account's until the join says who bo is;
--   3. after a sync bo has the eng role and skill and nothing else: not the
--      ops role or skill, not ana's private skill, listed, loaded or on disk;
--      a session in the role is offered the role's tools and skills only;
--   4. bo and ana both edit the shared skill without seeing the other's edit.
--      Bo's syncs back beside ana's: her file is untouched, both machines read
--      the same winner and report the other as a conflict;
--   5. leaving the hub gives bo's machine its own name back.
-- Both machines are `boggart` processes with homes of their own; the hub is a
-- `boggart serve` on ana's. With BOGGART_DRILL_SECOND="HOST PATH", bo's machine
-- is HOST, reached by ssh, where PATH is a boggart of the same version; the
-- hub's port is carried there by ssh too.
if package.config:sub(1, 1) == "\\" then return 0 end
local bin = os.getenv("BOGGART_TEST_BIN")
if not bin or bin == "" then io.write("team_roles_drill: skipped (needs BOGGART_TEST_BIN)\n"); os.exit(77) end
local json = require("json")
local proc = require("proc")
local uv = require("uv")
local util = require("util")

local fails, count = 0, 0
local function ck(c, msg) count = count + 1; if not c then fails = fails + 1; io.write("  FAIL: ", msg, "\n") end; return c end
local function eq(a, b, msg) return ck(a == b, string.format("%s (got %s, want %s)", msg, tostring(a), tostring(b))) end
local function shq(s) return "'" .. tostring(s):gsub("'", "'\\''") .. "'" end

local base = os.tmpname() .. "_boggart_rolesdrill"
local second, second_bin = (os.getenv("BOGGART_DRILL_SECOND") or ""):match("^(%S+)%s+(%S+)$")
local function away(who) return second ~= nil and who ~= "ana" end
-- a shell command on that person's machine
local function sh(who, cmd)
  if away(who) then cmd = "ssh -o BatchMode=yes " .. shq(second) .. " " .. shq(cmd) end
  return proc.run(cmd .. " 2>&1", 120)
end
-- the same file there
local function put(who, path)
  if away(who) then
    sh(who, "mkdir -p " .. shq(base))
    local r = proc.run("scp -q -o BatchMode=yes " .. shq(path) .. " " .. shq(second .. ":" .. path) .. " 2>&1", 120)
    eq(r.code, 0, "copied to " .. who .. "'s machine: " .. tostring(r.out))
  end
  return shq(path)
end
local function env(who)
  if away(who) then sh(who, "mkdir -p " .. shq(base .. "/" .. who)) else sys.mkdir_p(base .. "/" .. who) end
  -- USER is the account's name, not the member's: they often differ
  return string.format("env -u BOGGART_SERVE_TOKEN -u BOGGART_SERVE_TOKEN_FILE -u BOGGART_PRINCIPAL -u BOGGART_TEAMS "
    .. "USER=%s HOME=%s BOGGART_HOME=%s BOGGART_TEAM_DIR=%s ANTHROPIC_API_KEY=test-key "
    .. "ANTHROPIC_BASE_URL=http://127.0.0.1:1 ", who == "ana" and "ana" or "dev7",
    shq(base .. "/" .. who), shq(base .. "/" .. who), shq(base .. "/" .. who .. "-team"))
end
local function on(who, args)
  local r = sh(who, env(who) .. shq(away(who) and second_bin or bin) .. " " .. args)
  return r.out or "", r.code
end
local function must(who, args)
  local out, code = on(who, args)
  eq(code, 0, who .. ": boggart " .. args .. ": " .. out)
  return out
end
local function decoded(out) local ok, v = pcall(json.decode, out); return ok and type(v) == "table" and v or {} end
local function body(who, name, text)
  local p = base .. "/" .. name .. ".json"
  assert(util.write_file(p, json.encode({ description = name, instructions = text, tools = { "read" } })))
  return put(who, p)
end
local function artifacts(who)
  local names, by = {}, {}
  for _, a in ipairs(decoded(must(who, "team artifacts --json")).artifacts or {}) do
    names[#names + 1] = a.kind .. "/" .. a.id; by[a.kind .. "/" .. a.id] = a
  end
  table.sort(names)
  return table.concat(names, " "), by
end

local pid, tunnel
local function alive() return pid and os.execute(string.format("kill -0 %d 2>/dev/null", pid)) == true end

local function drill()
  sys.mkdir_p(base)
  -- ---- 1. ana's machine ------------------------------------------------------------
  must("ana", "team join eng"); must("ana", "team join ops")
  must("ana", "team share skill checklist --team eng --file " .. body("ana", "checklist", "read the diff twice"))
  must("ana", "team share skill runbook --team ops --file " .. body("ana", "runbook", "restart the pager"))
  must("ana", "team share skill diary --file " .. body("ana", "diary", "ana's own notes"))
  must("ana", "role create reviewer skill:checklist skill:diary tool:list")
  must("ana", "team share role reviewer --team eng")
  must("ana", "role create oncall skill:runbook")
  must("ana", "team share role oncall --team ops")
  eq((artifacts("ana")), "role/oncall role/reviewer skill/checklist skill/diary skill/runbook", "ana sees all of hers")

  local log = base .. "/hub.log"
  local p = io.popen(string.format("exec %s %s serve --port 0 --model claude-test-local >%s 2>&1 </dev/null & echo $!",
    env("ana"), shq(bin), shq(log)))
  pid = tonumber(p:read("l")); p:close()
  local port
  local at = uv.hrtime() + 120e9
  repeat
    port = (util.read_file(log) or ""):match("serving on http://127%.0%.0%.1:(%d+)")
    if not port then uv.sleep(50) end
  until port or uv.hrtime() > at
  if not ck(port, "ana's serve came up: " .. tostring(util.read_file(log))) then return end
  if second then
    local spec = string.format("127.0.0.1:%s:127.0.0.1:%s", port, port)
    tunnel = proc.start({ argv = { "ssh", "-N", "-o", "BatchMode=yes", "-o", "ExitOnForwardFailure=yes", "-R", spec, second } })
    local until_ = uv.hrtime() + 60e9
    repeat
      uv.sleep(200)
      local up = sh("bo", "nc -z 127.0.0.1 " .. port).code == 0
    until up or uv.hrtime() > until_
  end
  local link = decoded(must("ana", "team hub invite bo --team eng --json --url http://127.0.0.1:" .. port)).url
  if not ck(type(link) == "string", "an invite link") then return end

  -- ---- 2. bo's machine: the link and nothing else -----------------------------------
  local out = must("bo", "team join " .. shq(link))
  ck(out:find("human:bo", 1, true), "bo joins: " .. out)
  local mine = decoded(must("bo", "team mine --json"))
  eq(mine.principal, "human:bo", "the machine acts as who the invitation is for")
  eq(table.concat(type(mine.teams) == "table" and mine.teams or {}, ","), "eng", "in eng only")
  must("bo", "team sync")

  -- ---- 3. exactly the intersection --------------------------------------------------
  eq((artifacts("bo")), "role/reviewer skill/checklist", "bo sees the eng role and skill, nothing else")
  local files = sh("bo", "cd " .. shq(base .. "/bo-team") .. " && find . -type f").out or ""
  ck(not files:find("ops/", 1, true) and not files:find("_private", 1, true), "nothing else reached the disk: " .. files)
  local roles = decoded(must("bo", "role list --json"))
  eq(#roles, 1, "one role"); eq((roles[1] or {}).name, "reviewer", "reviewer")
  local _, rcode = on("bo", "role show oncall")
  eq(rcode, 1, "the ops role is no role there")
  local probe = base .. "/probe.lua"
  assert(util.write_file(probe, [[
local SK, R = require("skills"), require("roles")
local sess = {}
local role = assert(R.use(sess, "reviewer"))
local _, allow = R.resolve(role)
local offer = {}
for t in pairs(allow) do offer[#offer + 1] = t end
table.sort(offer)
io.write("PROBE", require("json").encode({ checklist = (SK.load("checklist") or {}).instructions,
  diary = SK.load("diary") ~= nil, runbook = SK.load("runbook") ~= nil,
  oncall = R.use({}, "oncall") ~= nil, role = sess.role, offer = table.concat(offer, ",") }), "\n")
return 0
]]))
  local got = decoded(must("bo", "--eval " .. put("bo", probe)):match("PROBE(%b{})") or "")
  eq(got.checklist, "read the diff twice", "the role's skill loads")
  eq(got.diary, false, "ana's private skill does not, though the role names it")
  eq(got.runbook, false, "nor the ops skill")
  eq(got.oncall, false, "nor can a session be the ops role")
  eq(got.role, "reviewer", "a session runs as reviewer")
  eq(got.offer, "list,read", "offered the role's tool and its skill's, no more")
  local again = decoded(must("bo", "team sync --json"))
  ck(again.pulled == 0 and again.pushed == 0, "a second sync moves nothing")

  -- ---- 4. two edits, neither lost ---------------------------------------------------
  local before = {}
  must("ana", "team share skill checklist --team eng --file " .. body("ana", "checklist", "ana: and run the tests"))
  local dir = base .. "/ana-team/eng/skill/checklist"
  for _, f in ipairs(sys.listdir(dir) or {}) do before[f] = util.read_file(dir .. "/" .. f) end
  must("bo", "team share skill checklist --team eng --file " .. body("bo", "checklist", "bo: read the tests first"))
  local r = decoded(must("bo", "team sync --json"))
  eq(r.pushed, 1, "bo's edit goes up"); eq(r.pulled, 1, "ana's comes down")
  local kept, total = true, 0
  for f, was in pairs(before) do total = total + 1; kept = kept and util.read_file(dir .. "/" .. f) == was end
  ck(total == 2 and kept, "every version ana had is as she left it")
  eq(#(sys.listdir(dir) or {}), 3, "with bo's beside them")
  local _, a = artifacts("ana")
  local _, b = artifacts("bo")
  a, b = a["skill/checklist"] or {}, b["skill/checklist"] or {}
  eq(a.version, b.version, "both machines read the same version")
  -- which one wins is the later clock's business; the other is never dropped
  local other = (a.conflicts or {})[1]
  eq(#(a.conflicts or {}), 1, "and the other is reported beside it")
  eq((b.conflicts or {})[1], other, "on both")
  local authors = {}
  for _, ref in ipairs({ tostring(a.version), tostring(other) }) do
    authors[#authors + 1] = tostring(decoded(util.read_file(dir .. "/" .. ref .. ".json") or "").from)
  end
  table.sort(authors)
  eq(table.concat(authors, " "), "human:ana human:bo", "one is ana's and one is bo's")
  must("bo", "team share skill checklist --team eng --file " .. body("bo", "checklist", "tests first, then run them"))
  must("bo", "team move skill checklist --team eng")
  must("bo", "team sync")
  _, a = artifacts("ana")
  eq(#((a["skill/checklist"] or {}).conflicts or {}), 0, "bo's merge settles it on ana's machine")

  -- ---- 5. leaving gives the machine its own name back ---------------------------------
  must("bo", "team hub leave")
  eq(decoded(must("bo", "team mine --json")).principal, "human:dev7", "bo's machine is the account's again")
  eq((artifacts("bo")), "", "and sees nothing of eng")
  -- a machine that says who it is keeps that, and is told what it means
  link = decoded(must("ana", "team hub invite cy --team eng --json --url http://127.0.0.1:" .. port)).url
  local zed = env("cy"):gsub(" USER=", " BOGGART_PRINCIPAL=human:zed USER=", 1)
  local r2 = sh("cy", zed .. shq(away("cy") and second_bin or bin) .. " team join " .. shq(tostring(link)))
  ck(r2.code == 0 and r2.out:find("acts as human:zed", 1, true), "a configured principal is kept: " .. tostring(r2.out))
end

local ok, err = xpcall(drill, debug.traceback)
if not ok then fails = fails + 1; io.write("  FAIL: ", tostring(err), "\n") end
if tunnel then tunnel:kill("sigterm") end
if pid then
  os.execute(string.format("kill -KILL %d 2>/dev/null", pid))
  local at = uv.hrtime() + 60e9
  while alive() and uv.hrtime() < at do uv.sleep(50) end
end
if fails > 0 then io.write("FAIL team_roles_drill: ", fails, " of ", count, " check(s) (", base, ")\n"); os.exit(1) end
if second then
  local p = base .. "/clean.lua"
  assert(util.write_file(p, "sys.rmtree(" .. string.format("%q", base) .. ")"))
  on("bo", "--eval " .. put("bo", p))
end
sys.rmtree(base)
print("team_roles_drill: " .. count .. " checks passed" .. (second and " with bo's machine on " .. second or ""))
