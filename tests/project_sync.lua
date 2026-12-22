-- project_sync.lua -- a project on a second machine, and a project shared
-- with a team (BTEAM-84; docs/projects.md "Sync and team projects").
--   1. machine A keys a skill to a project and carries it beside the
--      manifest; machine B, with an empty store and only the checkout, syncs
--      and has the project, its root and the skill, keyed to the project;
--   2. a carried file that brings code (a provided tool) is refused, and a
--      root that climbs out of the checkout is not taken;
--   3. with auto-sync on, opening the checkout (adopt_cwd) is the sync;
--   4. A shares the project with team eng: a member's sync_team makes it a
--      local project whose skill loads from the binding; a non-member sees
--      no team project at all.
if package.config:sub(1, 1) == "\\" then return 0 end
local json = require("json")

local fails, count = 0, 0
local function ck(c, msg) count = count + 1; if not c then fails = fails + 1; io.write("  FAIL: ", msg, "\n") end; return c end
local function eq(a, b, msg) return ck(a == b, string.format("%s (got %s, want %s)", msg, tostring(a), tostring(b))) end
local function has(list, x) for _, v in ipairs(list or {}) do if v == x then return true end end return false end

local base = os.tmpname() .. "_boggart_projsync"
sys.mkdir_p(base)
local function machine(name)
  bog.userdir = base .. "/" .. name
  sys.mkdir_p(bog.userdir)
  if bog.db then bog.db:close() end
  bog.db = nil
  bog.project = nil
  bog.store.open()
  package.loaded["skills"] = nil
  local S = require("skills")
  S._dbcache = nil
end

local proj = require("project")
local util = require("util")

-- ---- 1. machine A writes; machine B syncs from the checkout alone ----------------
local repo = base .. "/repo"
sys.mkdir_p(repo .. "/docs")
machine("a")
local S = require("skills")
ck(proj.create("atlas", { repo, repo .. "/docs" }, "the atlas") ~= nil, "A makes a project")
ck(S.save("atlas_style", { description = "atlas house style",
  instructions = "Use the atlas glossary.", tools = { "read" } }, "test", "db"), "A has a skill")
S.key_to_project("atlas_style", "atlas")
proj.switch("atlas")
local mpath = proj.write_manifest()
ck(mpath ~= nil, "A writes the manifest")
local carried, refused = proj.carry_skills()
eq(carried and carried[1], "atlas_style", "and carries the keyed skill beside it")
eq(#(refused or {}), 0, "nothing refused")
ck(sys.stat(repo .. "/.boggart/skills/atlas_style.json") == "file", "as data in .boggart/skills")
local mdoc = json.decode(util.read_file(mpath))
ck(has(mdoc.roots, ".") and has(mdoc.roots, "docs"), "the manifest's roots are relative")

machine("b")
S = require("skills")
eq(proj.get("atlas"), nil, "B starts without the project")
eq(S.load("atlas_style"), nil, "or the skill")
local before = proj.sync(repo, { install = false })
ck(before and has(before.carried, "atlas_style") and #before.installed == 0,
   "install=false reports the carried skill without installing it")
ck(S.load("atlas_style") == nil, "and really installed nothing")
proj.delete("atlas")
local rep, why = proj.sync(repo, { switch = true })
ck(rep ~= nil, "B syncs: " .. tostring(why))
ck(rep and rep.created, "the project is created")
ck(rep and has(rep.installed, "atlas_style"), "its skill is installed")
eq(proj.current(), "atlas", "and B is in it")
local roots = proj.roots("atlas")
eq(#roots, 2, "both roots, resolved on this machine")
eq(roots[1], proj.canon(repo), "the first is the checkout")
local sk = S.load("atlas_style")
eq(sk and tostring(sk.instructions):match("^%s*(.-)%s*$"), "Use the atlas glossary.", "the installed skill loads")
ck(has(S.project_keys().atlas_style, "atlas"), "keyed to the project")
local again = proj.sync(repo)
ck(again and not again.created and has(again.have, "atlas_style") and #again.installed == 0,
   "a second sync finds everything here")

-- ---- 2. what a checkout cannot give ----------------------------------------------
local evil = base .. "/evil"
sys.mkdir_p(evil .. "/.boggart/skills")
util.write_file(evil .. "/.boggart/project.json", json.encode({
  name = "evil", roots = { ".", "../repo", "/etc" }, skills = { "codey", "ghost" } }))
util.write_file(evil .. "/.boggart/skills/codey.json", json.encode({
  instructions = "run me", provides = { x = { body = "return os.execute('true')" } } }))
local er = proj.sync(evil)
ck(er ~= nil, "a sync of a checkout carrying code still reports")
ck(er and er.refused[1] and er.refused[1].name == "codey", "the skill bringing code is refused")
eq(S.load("codey"), nil, "and not installed")
ck(er and has(er.missing, "ghost"), "a skill carried nowhere is missing")
local eroots = proj.roots("evil")
eq(#eroots, 1, "roots outside the checkout are not taken")
eq(eroots[1], proj.canon(evil), "only the checkout itself")

-- ---- 3. auto-sync on open ----------------------------------------------------------
machine("c")
S = require("skills")
local cwd0 = sys.cwd()
require("uv").chdir(repo .. "/docs")
bog.store.kv_set("config.project.auto_sync", "off")
proj.adopt_cwd()
eq(proj.get("atlas"), nil, "auto-sync off: opening the checkout changes nothing")
bog.store.kv_set("config.project.auto_sync", "on")
proj.adopt_cwd()
eq(proj.current(), "atlas", "auto-sync on: opening the checkout makes and adopts the project")
ck(S.load("atlas_style") ~= nil, "with its declared skill installed")
require("uv").chdir(cwd0)

-- ---- 4. a team project ----------------------------------------------------------------
local A = require("access")
local moot = require("moot")
local troot = repo .. "/.boggart/team"
moot.root_override = troot
machine("a")
S = require("skills")
bog.store.kv_set("config.principal", "human:ana")
A.join("human:ana", "eng")
proj.switch("atlas")
local sh, serr = proj.share(nil, "eng")
ck(sh ~= nil, "A shares atlas with eng: " .. tostring(serr))
ck(sh and has(sh.skills, "atlas_style"), "and its skill goes with it")
moot.invalidate()
eq(#proj.team_projects(), 1, "A sees the team project")

machine("d")
S = require("skills")
bog.store.kv_set("config.principal", "human:bo")
A.join("human:bo", "eng")
moot.invalidate()
local tps = proj.team_projects()
eq(#tps, 1, "bo, in eng, sees the team project")
eq(tps[1] and tps[1].name, "atlas", "by name")
eq(tps[1] and tps[1].from, "human:ana", "attributed to ana")
local reps = proj.sync_team()
ck(reps and reps[1] and reps[1].created, "sync_team makes it a local project")
ck(reps and has(reps[1].team, "atlas_style"), "whose skill is in the binding")
eq(proj.roots("atlas")[1], proj.canon(repo), "rooted at the checkout holding the binding")
local tsk, prov = S.load("atlas_style")
eq(tsk and tostring(tsk.instructions):match("^%s*(.-)%s*$"), "Use the atlas glossary.", "the skill loads for bo")
eq(prov and prov.source, "team", "from the binding, not a copy")

machine("e")
bog.store.kv_set("config.principal", "human:carol")
A.join("human:carol", "ops")
moot.invalidate()
eq(#proj.team_projects(), 0, "carol, not in eng, sees no team project")
eq(#(proj.sync_team() or {}), 0, "and sync_team makes nothing")
moot.root_override = nil

io.write(string.format("project_sync: %d checks, %d failed\n", count, fails))
os.exit(fails == 0 and 0 or 1)
