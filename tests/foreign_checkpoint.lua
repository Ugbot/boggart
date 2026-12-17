-- foreign_checkpoint.lua -- per-turn checkpoints for a foreign agent working
-- in a thread's terminal (BMUX-153). A stand-in Claude Code reports its hook
-- events through the pane's notify route (lua/manualfleet.lua, the path
-- `ctl notify --provider claude` takes) from a terminal bound to a thread
-- (lua/threadterm.lua):
--
--   * each Stop is the thread's next turn: refs/boggart/<id>/turn-1, turn-2
--     and thread_turns rows with no message count (foreign)
--   * turn 2's diff lists only the file written during turn 2
--   * a revert without files_only is refused: 'files_only required (foreign
--     agent)'; with files_only it restores the files of turn 1
--   * a Stop from a terminal of no thread, and a subagent's Stop, record nothing
--
-- Skips (77) when git is not on PATH.
local uv = require("uv")
local json = require("json")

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

if select(2, sh("git --version")) ~= 0 then
  io.write("foreign_checkpoint: git not on PATH, skipping\n")
  os.exit(77)
end

local original = assert(uv.cwd())
local tmp = os.tmpname()
os.remove(tmp)
assert(sys.mkdir_p(tmp .. "_d"))
local real = assert(uv.fs_realpath(tmp .. "_d"))
bog.userdir = real .. "/home"
assert(sys.mkdir_p(bog.userdir))
if bog.db then bog.db:close() end
bog.db = nil
bog.store.open()

local repo = real .. "/repo"
assert(sys.mkdir_p(repo))
local G = "git -C " .. q(repo) .. " "
assert(select(2, sh("git init -q -b main " .. q(repo))) == 0)
sh(G .. "config user.name t"); sh(G .. "config user.email t@example.invalid")
sh(G .. "config commit.gpgsign false")
write(repo .. "/a.txt", "one\n")
sh(G .. "add -A"); sh(G .. "commit -q -m init")

local T = require("threadops")
local ts = require("threadstore")
local review = require("review")
local TT = require("threadterm")
T.set_home(real)
uv.chdir(real)

local function files_of(d)
  local out = {}
  for _, f in ipairs(d.files or {}) do out[#out + 1] = f.status .. " " .. f.path end
  table.sort(out)
  return table.concat(out, ",")
end
local function ref_ok(cwd, ref)
  local _, rc = git.run(cwd, { "rev-parse", "--verify", "-q", ref })
  return rc == 0
end

local result_ok, err = xpcall(function()
  local t = assert(T.open({ repo = repo, title = "claude in a terminal" }))
  local W = t.cwd
  -- the thread's terminal, as threadterm.open binds it
  TT._bound[t.id] = { "term-7" }

  local Fleet = require("fleet")
  local registry = Fleet.new{ prefix = "fc", max_records = 8 }
  local service = require("manualfleet").new{ registry = registry, clock = function() return 0 end }
  local pane = service:pane{ alive = function() return true end, cwd = W, terminal = { id = "term-7", generation = 1 } }
  local stray = service:pane{ alive = function() return true end, cwd = W, terminal = { id = "term-9", generation = 1 } }
  local function request(path, body, p)
    p = p or pane; body.pane = p.id; body.pane_token = p.token
    local code, text = service:handle{ authenticated = true, remote = "unix", method = "POST",
      path = "/bmux/agents/" .. path, body = json.encode(body) }
    return code, json.decode(text)
  end
  local code, reg = request("register", { provider = "claude", name = "Claude stub" })
  eq(code, 201, "the stub registers in the thread's pane")
  local stamp = 0
  local function notify(name, extra, p, r)
    stamp = stamp + 1
    r = r or reg
    local ev = { hook_event_name = name, session_id = "cc-1" }
    for k, v in pairs(extra or {}) do ev[k] = v end
    return request("notify", { agent_id = r.agent_id, event_token = r.event_token, provider = "claude",
      stamp = stamp, event = ev }, p)
  end

  eq((notify("SessionStart")), 200, "session start")
  eq((notify("UserPromptSubmit")), 200, "prompt one")
  write(W .. "/f1.txt", "first\n")
  local c1, b1 = notify("Stop")
  eq(c1, 200, "Stop one accepted")
  eq(b1 and b1.turn, 1, "Stop one is turn 1")
  eq((notify("UserPromptSubmit")), 200, "prompt two")
  write(W .. "/f2.txt", "second\n")
  eq((notify("Stop", { agent_id = "sub-1" })), 409, "a subagent's Stop is not the session's")
  local c2, b2 = notify("Stop")
  eq(c2, 200, "Stop two accepted")
  eq(b2 and b2.turn, 2, "Stop two is turn 2")

  local rows = ts.turns(t.id)
  eq(#rows, 3, "turn rows 0..2")
  for n = 1, 2 do
    ok(ref_ok(W, "refs/boggart/" .. t.id .. "/turn-" .. n), "turn-" .. n .. " ref")
    eq(rows[n + 1] and rows[n + 1].msg_count, nil, "turn " .. n .. " has no message count")
    eq(rows[n + 1] and rows[n + 1].foreign, true, "turn " .. n .. " is marked foreign")
  end
  local pub = T.turns(t.id)
  eq(pub[2] and pub[2].messages, nil, "the public turn has messages null")
  local d2 = review.turn({ cwd = W, id = t.id }, 2, { from_sha = rows[2].sha, to_sha = rows[3].sha })
  eq(files_of(d2), "A f2.txt", "turn 2's diff lists only f2")
  local d1 = review.turn({ cwd = W, id = t.id }, 1, { from_sha = rows[1].sha, to_sha = rows[2].sha })
  eq(files_of(d1), "A f1.txt", "turn 1's diff lists only f1")
  eq(T.foreign_agent(ts.get(t.id)), "claude", "the thread is marked as driven by claude")

  -- a Stop from a terminal of no thread records nothing
  local _, reg2 = request("register", { provider = "claude", name = "elsewhere" }, stray)
  stamp = 0
  notify("SessionStart", nil, stray, reg2)
  local c3, b3 = notify("Stop", nil, stray, reg2)
  eq(c3, 200, "a Stop elsewhere is still an observation")
  eq(b3 and b3.turn, nil, "but no checkpoint")
  eq(#ts.turns(t.id), 3, "the thread still has turns 0..2")

  -- revert
  local r, rc, why = T.revert(t.id, 1)
  eq(r, nil, "revert without files_only is refused")
  eq(rc, "conflict", "as a conflict")
  eq(why, "files_only required (foreign agent)", "with the reason")
  local r2, rc2, why2 = T.revert(t.id, 1, { files_only = true })
  ok(r2 ~= nil, "a files-only revert runs: " .. tostring(rc2) .. " " .. tostring(why2))
  eq(sys.stat(W .. "/f2.txt"), nil, "f2 is gone")
  eq(sys.stat(W .. "/f1.txt"), "file", "f1 stays")
  TT._bound[t.id] = nil
end, debug.traceback)
uv.chdir(original)
if not result_ok then failed = failed + 1; io.write("FAIL: error: ", tostring(err), "\n") end
io.write(string.format("foreign_checkpoint: %d passed, %d failed\n", passed, failed))
os.exit(failed == 0 and 0 or 1)
