-- team_rollout_drill.lua -- a hub is upgraded, rolled back and restored from a
-- backup while two members go on using it (docs/team.md, "Running a hub":
-- upgrading, going back, restoring).
--   1. the hub runs the older program; bo and cy join, and all three share;
--   2. it is stopped and its files are copied: the backup;
--   3. the newer program starts on the same files and the same port: both
--      members sync with the keys they had, and more is shared;
--   4. rolled back in place: the older program on the files the newer one wrote.
--      Nothing is missing and both keys still work;
--   5. the backup is put back. The hub has forgotten what came after it, and
--      gives the next versions numbers the members have already seen. Each
--      member's next sync notices, sends again what it wrote, and gets what is
--      new; nothing is lost and nothing arrives twice;
--   6. the keys are those of the backup too: one taken back after it works again
--      until it is taken back again.
-- Hub and members are `boggart` processes with homes of their own. The older
-- program is BOGGART_DRILL_OLD (default: this build, so that the stops and
-- starts are still tested), the newer one is this build. The members run it.
if package.config:sub(1, 1) == "\\" then return 0 end
local bin = os.getenv("BOGGART_TEST_BIN")
if not bin or bin == "" then io.write("team_rollout_drill: skipped (needs BOGGART_TEST_BIN)\n"); os.exit(77) end
local old = os.getenv("BOGGART_DRILL_OLD")
if not old or old == "" then old = bin end
local json = require("json")
local proc = require("proc")
local uv = require("uv")
local util = require("util")

local fails, count = 0, 0
local function ck(c, msg) count = count + 1; if not c then fails = fails + 1; io.write("  FAIL: ", msg, "\n") end; return c end
local function eq(a, b, msg) return ck(a == b, string.format("%s (got %s, want %s)", msg, tostring(a), tostring(b))) end
local function shq(s) return "'" .. tostring(s):gsub("'", "'\\''") .. "'" end

local base = dofile("tests/scratch_guard.lua").dir("rollout")
local function env(who)
  sys.mkdir_p(base .. "/" .. who)
  return string.format("env -u BOGGART_SERVE_TOKEN -u BOGGART_SERVE_TOKEN_FILE -u BOGGART_TEAMS HOME=%s BOGGART_HOME=%s "
    .. "BOGGART_TEAM_DIR=%s BOGGART_PRINCIPAL=human:%s ANTHROPIC_API_KEY=test-key ANTHROPIC_BASE_URL=http://127.0.0.1:1 ",
    shq(base .. "/" .. who), shq(base .. "/" .. who), shq(base .. "/" .. who .. "/team-files"), who)
end
local function run(who, args, program)
  local r = proc.run(env(who) .. shq(program or bin) .. " " .. args .. " 2>&1", 120)
  return r.out or "", r.code
end
local function must(who, args, program)
  local out, code = run(who, args, program)
  eq(code, 0, who .. ": boggart " .. args .. ": " .. out)
  return out
end
local function until_(secs, f)
  local at = uv.hrtime() + secs * 1e9
  while uv.hrtime() < at do
    local r = f()
    if r then return r end
    uv.sleep(50)
  end
end

-- ---- the hub ---------------------------------------------------------------------------
local pid, port, starts, program = nil, nil, 0, old
local function alive() return pid and os.execute(string.format("kill -0 %d 2>/dev/null", pid)) == true end
local function start(with)
  program = with
  starts = starts + 1
  local log = base .. "/hub" .. starts .. ".log"
  local p = io.popen(string.format("exec %s %s serve --port %d --model claude-test-local >%s 2>&1 </dev/null & echo $!",
    env("ana"), shq(with), port or 0, shq(log)))
  pid = tonumber(p:read("l")); p:close()
  local got = until_(120, function() return (util.read_file(log) or ""):match("serving on http://127%.0%.0%.1:(%d+)") end)
  if not ck(got, "the hub came up with " .. with .. ": " .. tostring(util.read_file(log))) then error("no hub", 0) end
  port = tonumber(got)
end
-- as an operator stops it: asked to end, and given the time
local function stop()
  os.execute(string.format("kill -TERM %d 2>/dev/null", pid))
  ck(until_(60, function() return not alive() end), "the hub ended when it was asked to")
  pid = nil
end
local function copy(from, to)
  eq(proc.run("cp -Rp " .. shq(from) .. " " .. shq(to) .. " 2>&1", 120).code, 0, "copied " .. from)
end

local function share(who, id, text)
  local f = base .. "/" .. id .. ".json"
  assert(util.write_file(f, json.encode({ instructions = text or id })))
  must(who, "team share skill " .. id .. " --team eng --file " .. shq(f), who == "ana" and program or nil)
end
-- the skills a machine has, and how many version files
local function has(who)
  local l = proc.run("cd " .. shq(base .. "/" .. who .. "/team-files") .. " && ls eng/skill && find eng -name '*.json' | wc -l", 30).out or ""
  return (l:gsub("%s+", " "):gsub("^ ", ""):gsub(" $", ""))
end
local function sync(who)
  local out = must(who, "team sync")
  local pushed, have, pulled = out:match("pushed (%d+) %((%d+) already there%), pulled (%d+)")
  return tonumber(pushed), tonumber(pulled), tonumber(have), out
end

local function body()
  -- ---- 1. the older program --------------------------------------------------------------
  must("ana", "team join eng", old)
  share("ana", "a1")
  start(old)
  for _, who in ipairs({ "bo", "cy" }) do
    local out = must("ana", "team hub invite " .. who .. " --team eng --json --url " .. shq("http://127.0.0.1:" .. port), old)
    local link = (out:match('"url"%s*:%s*"([^"]+)"') or ""):gsub("\\/", "/")
    must(who, "team join " .. shq(link))
  end
  share("bo", "b1")
  sync("bo"); sync("cy"); sync("bo")
  eq(has("cy"), "a1 b1 2", "cy has what ana and bo shared")

  -- ---- 2. the backup -----------------------------------------------------------------------
  stop()
  copy(base .. "/ana", base .. "/backup")

  -- ---- 3. the newer program ------------------------------------------------------------------
  start(bin)
  share("ana", "a2")
  share("cy", "c1")
  eq((sync("cy")), 1, "after the upgrade cy pushes with the key they had")
  sync("bo")
  eq(has("bo"), "a1 a2 b1 c1 4", "and bo has all of it")
  share("bo", "b2")
  sync("bo"); sync("cy")
  eq(has("ana"), "a1 a2 b1 b2 c1 5", "the hub has every version")

  -- ---- 4. back to the older program, on the same files ------------------------------------------
  stop(); start(old)
  local pushed, pulled = sync("cy")
  eq(pushed .. " " .. pulled, "0 0", "rolled back in place, the hub has nothing new for cy and misses nothing")
  share("cy", "c2")
  eq((sync("cy")), 1, "and it takes a new version")
  sync("bo")
  eq(has("bo"), "a1 a2 b1 b2 c1 c2 6", "which reaches bo")

  -- ---- 5. the backup is put back ------------------------------------------------------------------
  stop()
  assert(os.rename(base .. "/ana", base .. "/ana-lost"))
  copy(base .. "/backup", base .. "/ana")
  start(bin)
  eq(has("ana"), "a1 b1 2", "the restored hub has forgotten what came after the backup")
  -- as many as it lost and more: their numbers are ones both members are past
  for i = 1, 3 do share("ana", "n" .. i) end
  local _, _, _, said = sync("cy")
  ck(said:find("older copy", 1, true), "cy is told that the hub went back: " .. said)
  sync("bo"); sync("cy"); sync("bo")
  eq(has("ana"), "a1 b1 b2 c1 c2 n1 n2 n3 8", "bo's and cy's versions are on the hub again; a2, ana's own, is not")
  eq(has("bo"), "a1 a2 b1 b2 c1 c2 n1 n2 n3 9", "bo has everything")
  eq(has("cy"), "a1 a2 b1 b2 c1 c2 n1 n2 n3 9", "cy has everything")
  pushed, pulled, _, said = sync("cy")
  eq(pushed .. " " .. pulled, "0 0", "and the next sync moves nothing: " .. said)
  ck(not said:find("older copy", 1, true), "and says nothing of the hub")

  -- ---- 6. keys ------------------------------------------------------------------------------------
  local function key_of(who)
    for _, t in ipairs(json.decode(must("ana", "serve tokens list --json"):match("[%[{].*")).tokens or {}) do
      if tostring(t.principal) == "human:" .. who then return t.id end
    end
  end
  local id = key_of("cy")
  if ck(id, "cy's key is in the list") then
    must("ana", "serve tokens rm " .. id)
    local out, code = run("cy", "team sync")
    ck(code ~= 0, "a key taken back is refused: " .. out)
    stop()
    assert(os.rename(base .. "/ana", base .. "/ana-second"))
    copy(base .. "/backup", base .. "/ana")
    start(bin)
    out, code = run("cy", "team sync")
    eq(code, 0, "the backup brings the key back: " .. out)
    must("ana", "serve tokens rm " .. id)
    out, code = run("cy", "team sync")
    ck(code ~= 0, "until it is taken back again: " .. out)
  end
end

local ok, err = xpcall(body, debug.traceback)
if not ok then fails = fails + 1; io.write("  FAIL: ", tostring(err), "\n") end
if pid then os.execute(string.format("kill -KILL %d 2>/dev/null", pid)) end
if fails > 0 then io.write("FAIL team_rollout_drill: ", fails, " of ", count, " check(s) (", base, ")\n"); os.exit(1) end
sys.rmtree(base)
print("team_rollout_drill: " .. count .. " checks passed" .. (old ~= bin and " (older program: " .. old .. ")" or ""))
