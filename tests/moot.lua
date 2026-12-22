-- moot.lua -- team artifacts and the file/git binding (BTEAM-9, BTEAM-17,
-- BTEAM-73; docs/moot.md).
--   1. the artifact: validate refuses what the spec does not allow; the HLC
--      only moves forward and is raised past what a site has read;
--   2. the binding: one file per version, never rewritten; a file whose
--      name or folder disagrees with what it says is ignored and reported;
--   3. two clones of one repository exchange artifacts through git alone:
--      A shares a skill with team eng and keeps one private; B (in eng) sees
--      the first and not the second, with A as its author; carol (in ops)
--      sees neither;
--   4. concurrent edits from both clones merge without loss: both versions
--      survive the pull, the newer is the body, the other is a conflict, and
--      an edit after the pull supersedes both;
--   5. team folders: moving a skill into eng makes it visible to eng after
--      the next pull and to no one else; moving it back makes it private.
if package.config:sub(1, 1) == "\\" then return 0 end
local json = require("json")

local fails, count = 0, 0
local function ck(c, msg) count = count + 1; if not c then fails = fails + 1; io.write("  FAIL: ", msg, "\n") end; return c end
local function eq(a, b, msg) return ck(a == b, string.format("%s (got %s, want %s)", msg, tostring(a), tostring(b))) end
local function shq(s) return "'" .. tostring(s):gsub("'", "'\\''") .. "'" end
local function sh(cmd)
  local r = sys.exec(cmd, 60)
  if r.code ~= 0 then error("setup failed: " .. cmd .. "\n" .. tostring(r.out)) end
  return (tostring(r.out):gsub("%s+$", ""))
end

local base = os.tmpname() .. "_boggart_moot"
sys.mkdir_p(base)
bog.userdir = base .. "/home"
sys.mkdir_p(bog.userdir)
if bog.db then bog.db:close() end
bog.db = nil
bog.store.open()
bog.store.kv_set("config.principal", "human:ana")

local M = require("moot")
local A = require("access")
local S = require("skills")

-- ---- 1. the artifact -----------------------------------------------------------
local good = { v = 1, kind = "skill", id = "notes", from = "human:ana", hlc = "000001700000000.000000",
               site = "a1b2", body = { instructions = "x" } }
eq(M.validate(good), nil, "a well-formed artifact")
local function with(k, v) local t = {}; for a, b in pairs(good) do t[a] = b end; t[k] = v; return t end
ck(M.validate(with("kind", "virus")) ~= nil, "an unknown kind is refused")
ck(M.validate(with("id", "../x")) ~= nil, "an id cannot climb out of its folder")
ck(M.validate(with("from", "Ana Smith")) ~= nil, "from is a normalized principal id")
ck(M.validate(with("hlc", "yesterday")) ~= nil, "a bad hlc")
ck(M.validate(with("site", "not hex")) ~= nil, "a bad site")
ck(M.validate(with("body", "text")) ~= nil, "a body is an object")
local tomb = with("body", nil); tomb.deleted = true
eq(M.validate(tomb), nil, "a tombstone has no body")
eq(M.validate(with("to", "*")), nil, "to anyone")

local h1 = M.hlc_now(5000)
local h2 = M.hlc_now(4000)
ck(h2 > h1, "a clock that goes backwards still moves the hlc forward")
M.hlc_observe("000000000099999.000007")
local h3 = M.hlc_now(6000)
ck(h3 > "000000000099999.000007", "an hlc read from another site is passed")

-- ---- 2. the binding on one checkout --------------------------------------------
local solo = base .. "/solo/.boggart/team"
local art, path = M.write({ kind = "note", id = "hello", body = { text = "hi" }, scope = "eng" }, { root = solo })
ck(art ~= nil, "a write")
ck(path and path:find("/eng/note/hello/", 1, true) ~= nil, "lands in its scope/kind/id folder")
local before = require("util").read_file(path)
local art2 = M.write({ kind = "note", id = "hello", body = { text = "hi again" }, scope = "eng" }, { root = solo })
eq(require("util").read_file(path), before, "a new version never rewrites the old file")
eq(art2.prev, M.ref(art), "and names it as prev")
local all = M.all({ root = solo })
eq(all["note/hello"].body.text, "hi again", "the newer version is the artifact")
eq(#all["note/hello"].conflicts, 0, "a superseded version is not a conflict")
-- a file that claims a team it was not put in
sys.mkdir_p(solo .. "/ops/note/hello")
local f = io.open(solo .. "/ops/note/hello/" .. M.ref(art2) .. ".json", "w")
f:write((json.encode({ v = 1, kind = "skill", id = "hello", from = "human:ana", hlc = art2.hlc,
                       site = art2.site, body = {} }))); f:close()
f = io.open(solo .. "/ops/note/hello/" .. "000000000000001.000000-ff.json", "w")
f:write(json.encode(art2)); f:close()
-- nulls written by hand are absent fields, not malformed ones
sys.mkdir_p(solo .. "/eng/note/byhand")
f = io.open(solo .. "/eng/note/byhand/000000000000005.000000-ab.json", "w")
f:write('{"v":1,"kind":"note","id":"byhand","from":"human:ana","to":null,"hlc":"000000000000005.000000",'
  .. '"site":"ab","prev":null,"merged":null,"deleted":null,"body":{"text":"x"},"sig":null}'); f:close()
M.invalidate()
local _, errors = M.all({ root = solo })
ck(M.all({ root = solo })["note/byhand"] ~= nil, "a version with null fields reads")
eq(#errors, 2, "a kind that is not its folder's, and a name that is not its hlc-site, are ignored")
eq(#(M.all({ root = solo })["note/hello"].teams), 1, "and give the artifact no team")

-- ---- 3. two clones through git ---------------------------------------------------
local bare, ra, rb = base .. "/remote.git", base .. "/a", base .. "/b"
sh("git init -q --bare " .. shq(bare))
sh("git clone -q " .. shq(bare) .. " " .. shq(ra) .. " 2>&1")
sh("cd " .. shq(ra) .. " && git config user.email a@example.com && git config user.name A"
  .. " && git commit -q --allow-empty -m init && git push -q origin HEAD 2>&1")
sh("git clone -q " .. shq(bare) .. " " .. shq(rb) .. " 2>&1")
sh("cd " .. shq(rb) .. " && git config user.email b@example.com && git config user.name B")
local function push(r) sh("cd " .. shq(r) .. " && git add -A && git commit -q -m sync && git push -q origin HEAD 2>&1") end
local function pull(r) sh("cd " .. shq(r) .. " && git pull -q --no-rebase --no-edit origin HEAD 2>&1"); M.invalidate() end
local A_ = { root = ra .. "/.boggart/team", site = "aaaa", principal = "human:ana" }
local B_ = { root = rb .. "/.boggart/team", site = "bbbb", principal = "human:bo" }
local C_ = { root = rb .. "/.boggart/team", principal = "human:carol" }

A.join("human:ana", "eng"); A.join("human:bo", "eng"); A.join("human:carol", "ops")

ck(M.write({ kind = "skill", id = "review_notes", scope = "eng",
             body = { description = "how we review", instructions = "Check the tests first.", tools = { "read" } } }, A_),
   "A shares a skill with eng")
ck(M.write({ kind = "skill", id = "scratch", body = { instructions = "mine" } }, A_), "A keeps one private")
push(ra); pull(rb)

local seen_b = {}
for _, m in ipairs(M.read(B_)) do seen_b[m.id] = m end
ck(seen_b.review_notes ~= nil, "B sees the eng skill after a pull")
eq(seen_b.review_notes and seen_b.review_notes.from, "human:ana", "attributed to its author")
eq(seen_b.scratch, nil, "B does not see A's private skill")
eq(#M.read(C_), 0, "carol, in ops only, sees nothing")
local seen_a = {}
for _, m in ipairs(M.read({ root = rb .. "/.boggart/team", principal = "human:ana" })) do seen_a[m.id] = true end
ck(seen_a.scratch and seen_a.review_notes, "ana sees both in B's clone: her own and her team's")

-- the skill loader is the same check
M.root_override = rb .. "/.boggart/team"
bog.store.kv_set("config.principal", "human:bo")
M.invalidate()
local sk, prov = S.load("review_notes")
eq(sk and sk.instructions, "Check the tests first.", "bo loads the team skill by name")
eq(prov and prov.source, "team", "from the binding")
eq(S.load("scratch"), nil, "and cannot load ana's private one")
local _, allow, unknown = S.resolve({ "review_notes", "scratch" })
ck(allow.read, "the team skill grants its tools")
eq(unknown[1], "scratch", "the private one is an unknown skill to bo")
local listed = {}
for _, r in ipairs(S.list()) do listed[r.name] = r.source end
eq(listed.review_notes, "team:eng", "listed with its team")
eq(listed.scratch, nil, "the private one is not listed")
bog.store.kv_set("config.principal", "human:carol")
eq(S.load("review_notes"), nil, "carol cannot load the eng skill")
M.root_override = nil

-- ---- 4. concurrent edits ----------------------------------------------------------
local ea = M.write({ kind = "skill", id = "review_notes", scope = "eng",
                     body = { instructions = "A: check the tests first." } }, A_)
local eb = M.write({ kind = "skill", id = "review_notes", scope = "eng",
                     body = { instructions = "B: read the diff first." } }, B_)
eq(ea.prev, eb.prev, "both edits start from the same version")
push(ra); pull(rb); push(rb); pull(ra)
local ma, mb = M.get("skill", "review_notes", A_), M.get("skill", "review_notes", B_)
eq(ma.version, mb.version, "both clones agree on the artifact")
eq(#ma.conflicts, 1, "the other edit is kept, as a conflict")
local refs = { [ma.version] = true, [ma.conflicts[1]] = true }
ck(refs[M.ref(ea)] and refs[M.ref(eb)], "neither edit is lost")
eq(ma.body.instructions, "B: read the diff first.", "the newer edit is the body")
local fix = M.write({ kind = "skill", id = "review_notes", scope = "eng", merged = ma.conflicts,
                      body = { instructions = "Read the diff, then check the tests." } }, A_)
ck(fix, "an edit after the pull")
push(ra); pull(rb)
local mf = M.get("skill", "review_notes", B_)
eq(mf.body.instructions, "Read the diff, then check the tests.", "supersedes both")
eq(#mf.conflicts, 0, "and settles the conflict")

-- ---- 5. team folders ----------------------------------------------------------------
ck(M.write({ kind = "skill", id = "deploy_steps", body = { instructions = "ship it" } }, A_), "a private skill")
push(ra); pull(rb)
eq(M.get("skill", "deploy_steps", B_), nil, "private: bo cannot see it")
local mv, mverr = M.move("skill", "deploy_steps", "eng", A_)
ck(mv, "A moves it into eng: " .. tostring(mverr))
push(ra); pull(rb)
local md = M.get("skill", "deploy_steps", B_)
ck(md ~= nil, "now bo, in eng, sees it")
eq(md and table.concat(md.teams, ","), "eng", "with eng as its team")
eq(md and md.private, false, "and no longer private")
eq(M.get("skill", "deploy_steps", C_), nil, "carol, not in eng, still does not")
ck(M.move("skill", "deploy_steps", M.PRIVATE, A_), "A takes it back")
push(ra); pull(rb)
eq(M.get("skill", "deploy_steps", B_), nil, "bo loses it after the next pull")
ck(M.get("skill", "deploy_steps", { root = B_.root, principal = "human:ana" }) ~= nil, "ana keeps it")

if fails > 0 then io.write("FAIL moot: ", fails, " of ", count, " check(s)\n"); os.exit(1) end
print("moot: " .. count .. " checks passed")
