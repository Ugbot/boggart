-- tests/goal_nav.lua -- one selection over a goal, shared by every surface
-- (BSWARM-15).
--
-- A goal with two workers, each asking a question, is navigated from three
-- surfaces at once: the REPL's /goal nav, the bmux goals pane (lua/bmux/
-- tuigoals.lua, its real key and mouse handling, drawn into a stand-in
-- terminal) and the controller Studio's Goals tab uses (bmux.goalpane,
-- surface "studio"). The two panes talk to a live control server over HTTP
-- (GET/POST /goals/:id/nav), as they do against a serve.
--
--   #2952  a move on any surface is the selection every other surface shows
--   #2953  jump goes to the input a worker needs; back returns to that
--          worker's review evidence, from whichever surface presses it
--   #2954  a click and a key set the same shared key; no pane keeps a
--          cursor of its own that could drift
-- Run: boggart --eval tests/goal_nav.lua
if package.config:sub(1, 1) == "\\" then return 0 end
bog.userdir = os.tmpname() .. "_boggart_goal_nav"
sys.mkdir_p(bog.userdir)
if bog.db then bog.db:close() end
bog.db = nil
bog.store.open()

local json = require("json")
local proc = require("proc")
local G = require("goal")
local GS = require("goalstore")
local N = require("goalnav")
local K = require("threadkids")

local fails = 0
local function ck(ok, msg) if not ok then fails = fails + 1; io.write("  FAIL: ", msg, "\n") end; return ok end
local function eq(a, b, msg) return ck(a == b, string.format("%s (got %s, want %s)", msg, tostring(a), tostring(b))) end

-- ---- a goal with two workers ---------------------------------------------------
local agent = 2000
local function spawn(name, outcome)
  local kid = K.prepare{ task = name .. " task", name = name }
  agent = agent + 1
  K.started(kid, { id = agent })
  if outcome then K.finished(agent, outcome) end
  return kid.thread_id
end
local w1, w2
G.run{ task = "ship the release", persist = true, max_turns = 2, session = { id = 7 },
  runner = function(_, sink)
    w1 = spawn("builder", "ok")
    w2 = spawn("tester", "ok")
    sink("done " .. G.SENTINEL)
  end }
-- a spawn's name and task are model text: the row, the approvals' label and
-- the children list get neither its control bytes nor all of it (BMUX-287)
do
  local ts = require("threadstore")
  local parent = ts.create({ title = "p", state = "idle" })
  local real = K.parent_thread_for
  K.parent_thread_for = function() return parent.id end
  local kid = K.prepare{ name = "ev\27[2J\27]0;x\7il\n" .. ("n"):rep(500), task = "do\27[31m it\7 now\nmore" }
  local blank = K.prepare{ name = "\27[0m", task = "t" }
  K.parent_thread_for = real
  local row = ts.get(kid.thread_id)
  ck(not (kid.name .. row.title):find("%c"), "no control bytes in a spawn's name or title: " .. string.format("%q", row.title))
  ck(kid.name:find("^evil n") and #kid.name <= 60, "the name is kept, cut to 60: " .. kid.name)
  ck(row.title:find("do it now", 1, true), "and the task's first line")
  eq(blank.name, "agent", "a name with nothing printable in it is no name")
end
local gid = GS.list()[1] and GS.list()[1].id
ck(gid and w1 and w2, "a stored goal with two workers")
local Q = require("questions")
Q.pending["q_one"] = { id = "q_one", thread_id = w1, prompt = "which channel?" }
Q.pending["q_two"] = { id = "q_two", thread_id = w2, prompt = "deploy now?" }

local st = N.state(gid)
local keys = {}
for i, r in ipairs(st.rows) do keys[i] = r.key end
eq(table.concat(keys, " "), table.concat({ "goal", "worker:" .. w1, "attention:question:q_one", "evidence:" .. w1,
  "worker:" .. w2, "attention:question:q_two", "evidence:" .. w2 }, " "), "the goal's rows, in drawing order")
eq(st.selected, "goal", "nothing selected yet: the goal row")

-- ---- the HTTP surface the panes use ---------------------------------------------
local S = require("control")
local server = assert(S.start{ host = "127.0.0.1", port = 0 })
local base = "http://127.0.0.1:" .. server:port()
local auth = "-H 'Authorization: Bearer " .. S.client_token() .. "'"
local function http(method, path, body)
  local data = body and (" -H 'content-type: application/json' --data-binary '" .. json.encode(body) .. "'") or ""
  local r = proc.run("curl -sS --max-time 5 " .. auth .. " -X " .. method .. data
    .. " -w '\\n%{http_code}' '" .. base .. path .. "'", 10)
  local text, code = (r.out or ""):match("^(.*)\n(%d+)$")
  local okj, dec = pcall(json.decode, text or "")
  return tonumber(code), okj and dec or text
end
-- a threadclient stand-in over that HTTP: the same calls, answered at once
local function client()
  local function cb(f, code, body)
    if code ~= 200 then f({ message = type(body) == "table" and body.error or tostring(body), status = code }, nil, code)
    else f(nil, body, code) end
  end
  return {
    goals = function(_, f) cb(f, http("GET", "/goals")) end,
    goal_nav = function(_, id, f) cb(f, http("GET", "/goals/" .. id .. "/nav")) end,
    goal_nav_op = function(_, id, op, f) cb(f, http("POST", "/goals/" .. id .. "/nav", op)) end,
    close = function() end,
  }
end

-- the bmux pane, in a stand-in app, drawn into a stand-in terminal
local app = { opts = {}, dirty = false }
local bmux = require("bmux.tuigoals").new(app)
bmux.pane.client = client()
bmux.mode = "goals"
bmux.pane:load_goals()
eq(#bmux.pane.goals, 1, "bmux lists the stored goal")
bmux:input({ type = "key", key = "enter" })
eq(bmux.view, "nav", "Enter opens it")
local screen = {}
local tc = { clear = function() screen = {} end,
  puts = function(_, y, text) screen[y] = (screen[y] or "") .. text end }
local function draw() bmux:draw(tc, 200, 20) end
local function marked()
  draw()
  for y, text in pairs(screen) do if text:sub(1, 1) == ">" then return y, text end end
end

-- Studio's Goals tab drives this same controller with surface "studio"
local studio = require("bmux.goalpane").new{ client = client(), surface = "studio" }
studio:open(gid)

local function all_agree(want, msg)
  local shared = N.state(gid).selected
  eq(shared, want, msg .. ": the shared selection")
  bmux.pane:refresh(); studio:refresh()
  eq(bmux.pane.nav and bmux.pane.nav.selected, want, msg .. ": bmux shows it")
  eq(studio.nav and studio.nav.selected, want, msg .. ": studio shows it")
  local repl = GS.command("nav " .. gid)
  ck(repl:find("selected " .. want, 1, true), msg .. ": /goal nav shows it")
end

-- #2952: a move anywhere is the selection everywhere
local out = GS.command("nav " .. gid .. " next")
ck(out:find(">  " .. w1, 1, true), "/goal nav next marks the first worker:\n" .. out)
all_agree("worker:" .. w1, "after the REPL moved")
bmux:input({ type = "key", char = "j" })
all_agree("attention:question:q_one", "after a key in bmux")
studio:key("j")
all_agree("evidence:" .. w1, "after a key in studio")
local y, text = marked()
ck(text and text:find("review:", 1, true), "bmux draws the shared selection on the evidence row: " .. tostring(text))

-- #2954: a click and a key set the same key, and the click hits what was drawn
draw()
local wy
for yy, t in pairs(screen) do if t:find(w2 .. "  ", 1, true) and t:find("tester", 1, true) then wy = yy end end
ck(wy, "bmux drew the second worker")
bmux:input({ type = "mouse", button = 0, mx = 3, my = wy })
all_agree("worker:" .. w2, "after a click in bmux")
eq(select(1, marked()), wy, "the click's row is the row bmux marks")
bmux:input({ type = "mouse", button = 3, mx = 3, my = 1 })
eq(N.state(gid).selected, "worker:" .. w2, "a mouse release selects nothing")
studio:click(1)
all_agree("goal", "after a click in studio")
studio:key("j")
all_agree("worker:" .. w1, "the same move by key from there")
eq(bmux.pane.nav.revision, N.state(gid).revision, "bmux holds the server's revision, not a cursor of its own")

-- #2953: jump to the input needed, back to its review evidence
studio:key("a")
all_agree("attention:question:q_one", "studio jumps to the first ask")
eq(N.state(gid).return_to, "evidence:" .. w1, "and remembers the first worker's evidence")
bmux:input({ type = "key", char = "a" })
all_agree("attention:question:q_two", "bmux jumps on to the next ask")
eq(N.state(gid).return_to, "evidence:" .. w2, "the return point follows the worker that asked")
out = GS.command("nav " .. gid .. " back")
ck(out:find("selected evidence:" .. w2, 1, true), "/goal nav back lands on that worker's evidence:\n" .. out)
all_agree("evidence:" .. w2, "after back")
eq(N.state(gid).return_to, nil, "back is used up")
local code, body = http("POST", "/goals/" .. gid .. "/nav", { op = "back" })
eq(code, 409, "back with nowhere to go is refused")
ck(type(body) == "table" and tostring(body.error):find("nothing to go back to", 1, true), "and says why")

-- an answered ask leaves the rows; the selection falls back rather than dangle
studio:key("a")
Q.pending["q_one"] = nil
Q.pending["q_two"] = nil
all_agree("goal", "the ask it was on was answered")
code = http("POST", "/goals/" .. gid .. "/nav", { op = "jump" })
eq(code, 409, "jump with nothing to answer is refused")
code = http("POST", "/goals/" .. gid .. "/nav", { op = "select", key = "worker:t_nope" })
eq(code, 409, "selecting a row the goal does not have is refused")
code = http("GET", "/goals/t_nosuchgoal/nav")
eq(code, 404, "an unknown goal is 404")
code = http("POST", "/goals/t_nosuchgoal/nav", { op = "move", delta = 1 })
eq(code, 404, "and so is moving in one")

-- the selection is the goal's, so it outlives the process that set it
bmux.pane:key("j")
local before = N.state(gid).selected
bog.db:close(); bog.db = nil; bog.store.open()
eq(N.state(gid).selected, before, "the shared selection is stored with the goal")
eq(GS.status_of(gid), "met", "and moving it is not a goal transition")

S.stop()
if fails == 0 then
  io.write("ok  goal_nav: one selection over a goal across the REPL, bmux and studio\n")
else
  io.write(string.format("FAIL goal_nav: %d check(s) failed\n", fails))
  os.exit(1)
end
