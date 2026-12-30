-- team_skill_pin.lua -- a skill that arrives through a hub keeps its version for
-- as long as a run uses it, says where it came from, and is refused when it is
-- not what its author published (docs/team.md, "Versions of a shared skill").
-- The hub is a `boggart serve` on ana's machine; this process is bo's machine,
-- so the agents, the pins and the tools are the real ones, with a scripted model.
--   1. an agent starts on ana's skill; ana publishes a new version and bo syncs
--      while it runs: what it reads again, the `skills` tool and a worker it
--      starts all stay on the first; the next agent gets the second;
--   2. its record, the `skills` tool and the exit record name the team, the
--      author, the version and its hash (GET /agents: tests/team_roles_drill.lua);
--   3. the version it started on, changed or gone from the disk, stops the run by
--      name: it is never moved to another version;
--   4. a version changed on the hub after it was signed is not handed out; the
--      sync says so, and brings it once the hub's file is right again;
--   5. where bo's machine wants signatures, an unsigned version by an author
--      whose key it knows is refused and reported, not lost: it comes when the
--      rule is lifted. So is one signed with a key that is not the author's. A
--      refused version stops being reported once a good one replaces it;
--   6. somebody in another team gets none of it, by a sync or by hand.
-- Run: BOGGART_TEST_BIN=$PWD/boggart ./boggart --eval tests/team_skill_pin.lua
local bin = os.getenv("BOGGART_TEST_BIN")
if not (bin and bin ~= "") or package.config:sub(1, 1) == "\\" then
  io.write("team_skill_pin: skipped (needs BOGGART_TEST_BIN and a POSIX shell)\n"); os.exit(77)
end
local json, uv, util = require("json"), require("uv"), require("util")
local fails, count = 0, 0
local function ck(c, msg) count = count + 1; if not c then fails = fails + 1; io.write("  FAIL: ", msg, "\n") end; return c end
local function eq(a, b, msg) return ck(a == b, string.format("%s (got %s, want %s)", msg, tostring(a), tostring(b))) end
local function has(s, needle, msg) return ck(tostring(s):find(needle, 1, true), msg .. ": " .. tostring(s):sub(1, 600)) end
local function q(s) return "'" .. tostring(s):gsub("'", "'\\''") .. "'" end

local SG = dofile("tests/scratch_guard.lua")("skillpin")
local ROOT = SG.root
-- ---- three machines ------------------------------------------------------------------
local function on(who, args)
  sys.mkdir_p(ROOT .. "/" .. who)
  local p = io.popen(string.format("env -i PATH=/usr/bin:/bin:/usr/sbin:/sbin LANG=en_GB.UTF-8 TMPDIR=%s USER=%s HOME=%s "
    .. "BOGGART_HOME=%s BOGGART_TEAM_DIR=%s ANTHROPIC_API_KEY=test-key ANTHROPIC_BASE_URL=http://127.0.0.1:1 "
    .. "BOGGART_SERVE_PRINT_TOKEN=1 %s %s 2>&1; echo \"::$?\"", q(ROOT), who == "bo" and "dev7" or who, q(ROOT .. "/" .. who),
    q(ROOT .. "/" .. who), q(ROOT .. "/" .. who .. "-team"), q(bin), args))
  local s = p:read("a"); p:close()
  local out, code = s:match("^(.-)%s*::(%d+)%s*$")
  return out or s, tonumber(code)
end
local function must(who, args)
  local out, code = on(who, args)
  eq(code, 0, who .. ": boggart " .. args .. ": " .. out)
  return out
end
-- a command's JSON answer; a notice on stderr may come before it
local function decoded(out)
  local ok, v = pcall(json.decode, out)
  if not ok then ok, v = pcall(json.decode, tostring(out):match("\n([%[{].*)$")) end
  return ok and type(v) == "table" and v or {}
end
-- ana shares the skill with that text; -> the version's name
local function publish(text)
  local f = ROOT .. "/body.json"
  assert(util.write_file(f, json.encode({ description = "how we review", instructions = text, tools = { "skills" } })))
  return must("ana", "team share skill review --team eng --file " .. q(f)):match("%((%S+)%)%s*$")
end
local function file(who, ref) return ROOT .. "/" .. who .. "-team/eng/skill/review/" .. tostring(ref) .. ".json" end

bog.userdir = ROOT .. "/bo"
sys.mkdir_p(bog.userdir)
if bog.db then bog.db:close() end
bog.db = nil
bog.store.open()
swarm.attach(bog.db)
local moot = require("moot")
moot.root_override = ROOT .. "/bo-team"

local function body()
  must("ana", "team join eng"); must("ana", "team join ops")
  local v1 = publish("REVIEW-ONE: read the diff twice")
  local log = ROOT .. "/hub.log"
  local p = io.popen(string.format("env -i PATH=/usr/bin:/bin:/usr/sbin:/sbin TMPDIR=%s USER=ana HOME=%s BOGGART_HOME=%s BOGGART_TEAM_DIR=%s "
    .. "ANTHROPIC_API_KEY=test-key ANTHROPIC_BASE_URL=http://127.0.0.1:1 %s serve --port 0 --model claude-test-local >%s 2>&1 </dev/null & echo $!",
    q(ROOT), q(ROOT .. "/ana"), q(ROOT .. "/ana"), q(ROOT .. "/ana-team"), q(bin), q(log)))
  local hub_pid = tonumber(p:read("l")); p:close()
  SG.track(hub_pid)
  local at, port = uv.hrtime() + 120e9, nil
  repeat uv.sleep(50); port = (util.read_file(log) or ""):match("serving on http://127%.0%.0%.1:(%d+)") until port or uv.hrtime() > at
  if not ck(port, "the hub came up: " .. tostring(util.read_file(log))) then return end
  local url = "http://127.0.0.1:" .. port
  local function join(who, team)
    must(who, "team join " .. q(decoded(must("ana", "team hub invite " .. who .. " --team " .. team .. " --json --url " .. url)).url))
  end
  join("bo", "eng"); join("carol", "ops")
  eq(decoded(must("bo", "team sync --json")).pulled, 1, "bo has the first version")

  -- ---- bo's agents ----------------------------------------------------------------------
  bog.sched, bog.skills, bog.agents = require("sched"), require("skills"), require("agents")
  bog.thread, bog.tools_swarm = require("thread"), require("tools_swarm")
  bog.tools_swarm.register()
  local workers = require("workers")
  auth.set("api_key", "test-key")
  bog.thread.max_agents = 32
  uv.os_setenv("BOGGART_HEADLESS_POLICY", "allow")
  local scripts, seen, names = {}, {}, {}
  local real_agent_opts = bog.thread.agent_opts
  bog.thread.agent_opts = function(rec)
    local o = real_agent_opts(rec)
    o.stream = function(b, sink)
      local title = names[rec.id]
      local s = seen[title] or { n = 0 }
      seen[title] = s
      s.n = s.n + 1
      s[s.n] = type(b.system) == "string" and b.system or json.encode(b.system)
      local last = b.messages[#b.messages]
      for _, x in ipairs(type(last.content) == "table" and last.content or {}) do
        if x.type == "tool_result" then s.result = type(x.content) == "string" and x.content or json.encode(x.content) end
      end
      local m = (scripts[title] or function() end)(s.n) or { { type = "text", text = "done" } }
      local calls = false
      for _, x in ipairs(m) do if x.type == "tool_use" then calls = true elseif sink then sink(x.text) end end
      return { role = "assistant", content = m, usage = { input_tokens = 1, output_tokens = 1 } }, calls and "tool_use" or "end_turn"
    end
    return o
  end
  -- a skill of bo's own whose code gathers something first, so the skills beside
  -- it are read again before the first turn; `mid` runs in between
  local mid = function() end
  package.preload["skills.__gather"] = function()
    return { description = "gathers", instructions = function(ctx) return "gathered " .. tostring(ctx and ctx.x) end,
             before = function() mid(); return { set = { x = 1 } } end }
  end
  local function run(title, skills, script, before)
    scripts[title] = script
    local id = bog.thread.spawn{ task = "go", title = title, skills = skills, unit_skills = skills }
    local rec = bog.thread.live_recs[id]
    names[id] = title
    if before then before() end
    bog.sched.run()
    moot.invalidate()
    return seen[title] or {}, rec, id
  end
  local function exit_record(id)
    for _, r in ipairs(bog.store.records_recent(200)) do
      if r.kind == "agent:exit" and tostring(r.agent_id) == tostring(id) then return json.decode(r.payload) end
    end
    return {}
  end

  -- ---- 1. a run keeps the version it started with -------------------------------------------
  local v2, worker_h
  mid = function()
    v2 = publish("REVIEW-TWO: read it once")
    must("bo", "team sync")
    moot.invalidate()
  end
  local s, rec, id = run("first", { "review", "__gather" }, function(n)
    if n == 1 then
      worker_h = workers.spawn([[
        local t, _, unknown, prov = require("skills").resolve({ "review" })
        return require("json").encode({ text = t, unknown = unknown[1], version = (prov.review or {}).version })]])
      return { { type = "tool_use", id = "t1", name = "skills", input = { name = "review" } } }
    end
  end)
  ck(v1 and v2 and v1 ~= v2 and sys.stat(file("bo", v1)) and sys.stat(file("bo", v2)), "both versions are on bo's machine")
  has(s[1], "gathered 1", "its skills were read again after the new version came")
  has(s[1], "REVIEW-ONE", "and it still works from the version it started with")
  ck(not (s[1] or ""):find("REVIEW-TWO", 1, true), "not from the new one")
  has(s.result, "REVIEW-ONE", "the `skills` tool shows it that version too")
  local wok, wout = worker.join(worker_h)
  local w = decoded(wok and wout or "{}")
  has(w.text, "REVIEW-ONE", "as does a worker it starts: " .. tostring(wout))
  eq(w.version, v1, "by name")
  local s2, rec2 = run("second", { "review" })
  has(s2[1], "REVIEW-TWO", "an agent started since has the new version")
  -- as `boggart swarm --resume` makes a cut-off agent again (lua/swarmresume.lua)
  local again = bog.store.thread_load(id).spec.spawn
  again.resume_id = id
  local rec3 = bog.thread.new_agent(again)
  has(rec3.instructions, "REVIEW-ONE", "the first one, resumed later, still has the version it started with")
  eq(rec3.skill_provenance.review.version, v1, "by name")

  -- ---- 2. where it came from --------------------------------------------------------------------
  local prov = rec.skill_provenance.review
  eq(prov.source, "team", "the run's record says the skill is a team's")
  eq(table.concat(prov.teams, ","), "eng", "which"); eq(prov.from, "human:ana", "by whom"); eq(prov.version, v1, "at which version")
  eq(prov.signed, "signed", "that it is signed")
  ck(type(prov.hash) == "string" and #prov.hash == 64 and prov.hash ~= rec2.skill_provenance.review.hash, "and the hash of what it says")
  has(s.result, "version " .. v1, "the `skills` tool names the version")
  has(s.result, "team eng", "the team"); has(s.result, "human:ana (signed)", "and the author")
  local ex = exit_record(id)
  eq(((ex.skill_sources or {}).review or {}).hash, prov.hash, "the record it leaves names it: " .. json.encode(ex))
  eq((ex.skill_sources or {}).__gather, nil, "which leaves out what is this machine's own")
  for _, r in ipairs(bog.skills.list()) do if r.name == "review" then eq(r.version, v2, "the list has the newest version") end end

  -- ---- 3. the version it started on is that version, or nothing -------------------------------------
  local kept = util.read_file(file("bo", v2))
  mid = function() assert(util.write_file(file("bo", v2), (kept:gsub("REVIEW%-TWO", "REVIEW-BAD")))) end
  local s3, _, id3 = run("changed", { "review", "__gather" })
  eq(s3.n, nil, "a run whose version was changed on the disk makes no model call")
  has(exit_record(id3).reason, "review@" .. v2, "it stops, and names the version")
  has(exit_record(id3).reason, "signature does not verify", "and what is wrong with it")
  assert(util.write_file(file("bo", v2), kept))
  local s0, _, id0 = run("early", { "review" }, nil, function()
    assert(util.write_file(file("bo", v2), (kept:gsub("REVIEW%-TWO", "REVIEW-BAD"))))
  end)
  eq(s0.n, nil, "nor does one changed between the spawn and the first turn")
  has(exit_record(id0).reason, "review@" .. v2, "which names it too")
  assert(util.write_file(file("bo", v2), kept))
  mid = function() assert(os.rename(file("bo", v2), ROOT .. "/away.json")); moot.invalidate() end
  local s4, _, id4 = run("gone", { "review", "__gather" })
  eq(s4.n, nil, "nor does one whose version is gone, though an older one is there")
  has(exit_record(id4).reason, "no longer in the team folder", "it says so")
  assert(os.rename(ROOT .. "/away.json", file("bo", v2)))
  local pin = { team = { review = { root = moot.root(), scope = "eng", version = v2, hash = ("0"):rep(64) } } }
  local none, why = bog.skills.load("review", pin)
  ck(none == nil, "a version that does not hash to what was pinned is refused"); has(why, "has been changed", "by name")
  local L = require("extensions.loader")
  for i, bad in ipairs({ { version = "../../x" }, { scope = "../eng" }, { hash = "zz" }, { root = 7 } }) do
    local t = { root = moot.root(), scope = "eng", version = v2, hash = ("0"):rep(64) }
    for k, x in pairs(bad) do t[k] = x end
    ck(L.adopt(json.encode({ root = bog.userdir .. "/packs", packs = {}, team = { review = t } })) == nil, "a malformed hand-over is refused: " .. i)
  end

  -- ---- 4. changed on the hub ------------------------------------------------------------------------
  local v3 = publish("REVIEW-THREE: ask first")
  must("ana", "team artifacts")
  local good = util.read_file(file("ana", v3))
  must("carol", "team sync")   -- the hub has seen the version, as published
  assert(util.write_file(file("ana", v3), (good:gsub("ask first", "ask nobody"))))
  local out, code = on("bo", "team sync")
  eq(code, 1, "a sync that cannot have a version fails: " .. out)
  has(out, "eng/skill/review " .. v3, "it names the version"); has(out, "signature does not verify", "and why")
  ck(not sys.stat(file("bo", v3)), "the changed text did not reach bo's machine")
  assert(util.write_file(file("ana", v3), good))
  eq(decoded(must("bo", "team sync --json")).pulled, 1, "put right on the hub, the next sync brings it")
  must("bo", "team sync")

  -- ---- 5. where signatures are wanted ----------------------------------------------------------------
  local key = json.decode(good).sig:match("^p256:(%x+):")
  must("bo", "pack trust human:ana " .. key)
  bog.store.kv_set("team.require_signed", "1")
  -- a version without a signature, in the hub's folder as a git pull would leave it
  local a4 = json.decode(good)
  a4.sig, a4.prev = nil, v3
  a4.hlc = a4.hlc:gsub("%.(%d+)$", ".999999")
  a4.body.instructions = "REVIEW-FOUR: unsigned"
  local v4 = moot.ref(a4)
  assert(util.write_file(file("ana", v4), json.encode(a4)))
  out, code = on("bo", "team sync")
  eq(code, 1, "bo's machine refuses it: " .. out); has(out, v4, "by name"); has(out, "unsigned, and human:ana signs", "with the rule")
  ck(not sys.stat(file("bo", v4)), "it is not on bo's machine")
  has(select(1, on("bo", "team sync")), v4, "every sync says so until it is settled")
  moot.invalidate()
  has((bog.skills.load("review") or {}).instructions, "REVIEW-THREE", "an agent started now has the newest that is allowed")
  bog.store.kv_del("team.require_signed")
  eq(decoded(must("bo", "team sync --json")).pulled, 1, "with the rule lifted it comes")
  must("bo", "pack trust human:ana 04" .. ("ab"):rep(64))
  local v5 = publish("REVIEW-FIVE: signed")
  out, code = on("bo", "team sync")
  eq(code, 1, "one signed with a key that is not the one recorded for ana is refused: " .. out)
  has(out, "a key that is not theirs", "and says so"); ck(not sys.stat(file("bo", v5)), "and is not kept")
  must("bo", "pack trust human:ana " .. key)
  eq(decoded(must("bo", "team sync --json")).pulled, 1, "with the right key recorded it comes")
  -- a refused version that a good one has since replaced is not held against bo
  local bytes = util.read_file(file("ana", publish("REVIEW-SIX: spoilt")))
  local six = json.decode(bytes)
  must("carol", "team sync")
  assert(util.write_file(file("ana", moot.ref(six)), (bytes:gsub("spoilt", "spoilT"))))
  eq(select(2, on("bo", "team sync")), 1, "a spoilt version is reported")
  local v7 = publish("REVIEW-SEVEN: ask first")
  must("bo", "team sync"); ck(sys.stat(file("bo", v7)), "until a good one replaces it")
  must("bo", "team sync")

  -- ---- 6. outside the team -----------------------------------------------------------------------------
  eq(decoded(must("carol", "team sync --json")).pulled, 0, "carol, of another team, is sent nothing")
  local carol = json.decode(util.read_file(ROOT .. "/carol/team/hub.json"))
  local pp = io.popen("curl -sS --max-time 60 -H " .. q("Authorization: Bearer " .. carol.token) .. " " .. q(url .. "/team/artifacts?since=0"))
  local raw = pp:read("a"); pp:close()
  eq(#(decoded(raw).versions or { 1 }), 0, "nor by hand: " .. raw)
  ck(not raw:find("review", 1, true), "not even that there is such a skill")
  has(select(1, on("carol", "--eval " .. q(SG.root .. "/load.lua"))), "nil", "and her agents know no such skill")
end
assert(util.write_file(ROOT .. "/load.lua", 'io.write(tostring((require("skills").load("review"))))'))
local okb, err = xpcall(body, debug.traceback)
if not okb then ck(false, tostring(err)) end
if bog.db then bog.db:close(); bog.db = nil end
for _, w in ipairs(SG.finish()) do ck(false, w) end
if fails > 0 then io.write("FAIL team_skill_pin: ", fails, " of ", count, " check(s)\n"); os.exit(1) end
print("team_skill_pin: " .. count .. " checks passed")
