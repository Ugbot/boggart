-- session_checkpoint.lua -- per-turn checkpoints for a plain (thread-less)
-- session and the `history` tool (lua/gittools.lua, BPROJ-24/25), against a
-- real throwaway repo:
--
--   * with the turn:end hook installed, each turn end of the active session
--     writes refs/boggart/sessions/<sid>/turn-<n>, one per turn; a no-op turn
--     reuses the previous commit; another session's turn (a spawned agent's)
--     writes nothing; BOGGART_AUTO_CHECKPOINT-style disable is honoured
--   * `restore` to a turn's sha puts the tree back, as for a thread's turn
--   * `history` lists them newest first with the files each turn changed,
--     filters by path and session, and stays within its limit
--   * a non-git directory checkpoints to the file store instead
--
-- Skips (77) when git is not on PATH.
local uv = require("uv")

local passed, failed = 0, 0
local function ok(cond, name)
  if cond then passed = passed + 1 else failed = failed + 1; io.write("FAIL: ", name, "\n") end
end
local function eq(a, b, name)
  if a == b then passed = passed + 1
  else failed = failed + 1; io.write("FAIL: ", name, " (", tostring(a), " ~= ", tostring(b), ")\n") end
end

local function q(s) return "'" .. tostring(s):gsub("'", "'\\''") .. "'" end
local function sh(cmd)
  local p = io.popen(cmd .. " 2>&1; echo \"::$?\"")
  local out = p:read("a"); p:close()
  local body, code = out:match("^(.-)::(%d+)%s*$")
  return ((body or out):gsub("%s+$", "")), tonumber(code)
end
local function write(path, s) local f = assert(io.open(path, "w")); f:write(s); f:close() end
local function read(path)
  local f = io.open(path, "r"); if not f then return nil end
  local s = f:read("a"); f:close(); return s
end

if select(2, sh("git --version")) ~= 0 then
  io.write("session_checkpoint: git not on PATH, skipping\n")
  os.exit(77)
end

local original = assert(uv.cwd())
local tmp = os.tmpname()
os.remove(tmp)
assert(sys.mkdir_p(tmp .. "_d"))
local real = assert(uv.fs_realpath(tmp .. "_d"))

local repo = real .. "/repo"
assert(sys.mkdir_p(repo))
local G = "git -C " .. q(repo) .. " "
assert(select(2, sh("git init -q -b main " .. q(repo))) == 0)
sh(G .. "config user.name t"); sh(G .. "config user.email t@example.invalid")
sh(G .. "config commit.gpgsign false")
write(repo .. "/a.txt", "one\n")
sh(G .. "add -A"); sh(G .. "commit -q -m init")

local GT = require("gittools")
local tools = require("tools")
local S = { id = 4242, messages = {} }
local saved_active = bog.active_session
bog.active_session = function() return S end

local function refs(sid)
  local out = sh(G .. "for-each-ref --format='%(refname)' refs/boggart/sessions/" .. sid .. "/")
  local r = {}
  for l in out:gmatch("[^\n]+") do r[#r + 1] = l end
  table.sort(r)
  return r
end
local function sha_of(ref) return (sh(G .. "rev-parse " .. q(ref))) end

local seen = {}
local hseen = bog.events.on("session:checkpoint", function(_, d) seen[#seen + 1] = d end)

local result_ok, err = xpcall(function()
  uv.chdir(repo)
  local h = GT.install_auto_checkpoint()
  ok(h ~= nil, "the turn:end hook installs")
  ok(GT.install_auto_checkpoint() ~= nil, "installing twice is fine")

  -- turn 1: edits a.txt, adds new.txt (untracked must be captured)
  write(repo .. "/a.txt", "two\n")
  write(repo .. "/new.txt", "fresh\n")
  bog.events.emit("turn:end", { session = S.id, stop = "end_turn" })
  eq(#refs(4242), 1, "one checkpoint after the first turn (not two: reinstall replaced the hook)")
  eq(#seen, 1, "session:checkpoint emitted once")
  eq(seen[1] and seen[1].turn, 1, "it is turn 1")
  local t1 = sha_of("refs/boggart/sessions/4242/turn-1")
  eq(seen[1] and seen[1].sha, t1, "event carries the ref's sha")

  -- turn 2: changes nothing -> reuses turn 1's commit
  bog.events.emit("turn:end", { session = S.id, stop = "end_turn" })
  eq(#refs(4242), 2, "a no-op turn still records its turn")
  eq(sha_of("refs/boggart/sessions/4242/turn-2"), t1, "a no-op turn reuses the previous commit")
  ok(seen[2] and seen[2].reused == true, "and says so")

  -- a spawned agent's turn (another session) is not checkpointed
  bog.events.emit("turn:end", { session = 999, stop = "end_turn" })
  eq(#refs(999), 0, "another session's turn writes no ref")
  eq(#refs(4242), 2, "nor one for the active session")

  -- turn 3: edits b.txt only
  write(repo .. "/b.txt", "bee\n")
  bog.events.emit("turn:end", { session = S.id, stop = "end_turn" })
  eq(#refs(4242), 3, "one checkpoint per turn: three turns, three refs")
  local t3 = sha_of("refs/boggart/sessions/4242/turn-3")
  ok(t3 ~= t1, "a changing turn makes a new commit")

  -- the user's tree, index and branches are untouched
  local st = sh(G .. "status --porcelain")
  ok(st:find("?? new.txt", 1, true) and st:find(" M a.txt", 1, true), "status unchanged by checkpoints")
  local br = sh(G .. "branch -a")
  ok(not br:find("boggart"), "checkpoint refs do not show as branches")

  -- history: newest first, with each turn's own files
  local rows = assert(GT.history({ session = 4242 }))
  eq(#rows, 3, "history lists the session's three turns")
  eq(rows[1].turn, 3, "newest first")
  eq(table.concat(rows[1].files, ","), "b.txt", "turn 3 changed only b.txt")
  eq(#rows[2].files, 0, "the no-op turn changed nothing")
  eq(table.concat(rows[3].files, ","), "a.txt,new.txt", "turn 1 lists what was uncommitted against HEAD")

  local byp = assert(GT.history({ path = "a.txt" }))
  eq(#byp, 1, "path filter keeps only checkpoints that changed a.txt")
  eq(byp[1].turn, 1, "and that is turn 1")
  eq(#assert(GT.history({ limit = 2 })), 2, "limit bounds the entries")
  eq(#assert(GT.history({ session = "nobody" })), 0, "an unknown session has no history")

  local out = tools.run("history", { path = "b.txt" })
  ok(out:find(t3:sub(1, 12), 1, true) and out:find("session 4242 turn 3", 1, true) and out:find("b.txt"),
    "the history tool shows sha, series, turn and files")
  ok(tools.run("history", { path = "nothing-here.txt" }):find("no checkpoint changed"),
    "the history tool says when a path was never changed")

  -- restore to turn 1 works like a thread turn's restore
  write(repo .. "/a.txt", "ruined\n")
  -- the body directly: restore is destructive, and the gate is not under test
  local r = tools.registry.restore.run({ sha = t1 })
  ok(r:find("restored"), "restore accepts a session turn's sha")
  eq(read(repo .. "/a.txt"), "two\n", "a.txt is back to turn 1's content")

  -- the keep bound prunes the oldest refs
  local keep = GT.SESSION_KEEP
  GT.SESSION_KEEP = 2
  write(repo .. "/c.txt", "see\n")
  bog.events.emit("turn:end", { session = S.id, stop = "end_turn" })
  GT.SESSION_KEEP = keep
  local rs = refs(4242)
  eq(#rs, 2, "SESSION_KEEP bounds the refs kept")
  eq(rs[#rs], "refs/boggart/sessions/4242/turn-4", "the newest turn is kept, numbering continues")

  -- off switch
  local env_get = os.getenv
  os.getenv = function(k) if k == "BOGGART_AUTO_CHECKPOINT" then return "0" end return env_get(k) end
  local cp, why = GT.on_turn_end({ session = S.id })
  os.getenv = env_get
  ok(cp == nil and why == "disabled", "BOGGART_AUTO_CHECKPOINT=0 turns it off")

  -- a folder with no repo goes to the file store (lua/snapshot.lua, BPROJ-26;
  -- tests/snapshot_files.lua covers it), not to git and not to nothing
  local plain = real .. "/plain"
  assert(sys.mkdir_p(plain))
  uv.chdir(plain)
  local saved_userdir = bog.userdir
  bog.userdir = real .. "/data"
  local c2 = GT.on_turn_end({ session = S.id })
  bog.userdir = saved_userdir
  ok(c2 and c2.n == 1 and #refs(4242) == 2, "a non-git folder checkpoints to the file store, not the repo")
end, debug.traceback)

uv.chdir(original)
bog.active_session = saved_active
bog.events.off(hseen)
if bog.__auto_checkpoint then bog.events.off(bog.__auto_checkpoint); bog.__auto_checkpoint = nil end
sh("rm -rf " .. q(real))
if not result_ok then io.write("FAIL: ", tostring(err), "\n"); failed = failed + 1 end

io.write(string.format("session_checkpoint: %d passed, %d failed\n", passed, failed))
if failed > 0 then os.exit(1) end
