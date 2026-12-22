-- swarmfeed.lua -- the per-agent record store every swarm view reads, and the
-- retirement of the curses dashboard that used to sit on top of it (BMUX-329).
--
-- The record model and its formatting helpers came out of lua/dash.lua when the
-- vendored ltui renderer was dropped; the studio's Swarm tab, worker panes and
-- Fleet read these records. `boggart swarm --tui` (and /tui in the swarm REPL)
-- now hands the coordinator to the cTUI rather than opening a dashboard of its
-- own, so that hand-off is checked here too, against a stand-in cTUI (no tty
-- under ctest).
local passed, failed = 0, 0
local function ok(cond, name)
  if cond then passed = passed + 1 else failed = failed + 1; io.write("FAIL: ", name, "\n") end
end
local function eq(a, b, name)
  if a == b then passed = passed + 1
  else failed = failed + 1; io.write("FAIL: ", name, " (", tostring(a), " ~= ", tostring(b), ")\n") end
end

-- ---- the retired modules are gone, not merely unused ----
ok(not pcall(require, "ltui"), "require('ltui') fails: the vendored tree is retired")
ok(not pcall(require, "dash"), "require('dash') fails: callers moved to swarmfeed")
eq(package.preload["ltui.lcurses"], nil, "no curses binding is preloaded")

local fok, feed = pcall(require, "swarmfeed")
ok(fok, "require('swarmfeed') succeeds: " .. (fok and "" or tostring(feed)))
if not fok then
  io.write(string.format("\n%d passed, %d failed\n", passed, failed))
  return 1
end

-- ---- clipping / padding (cell widths, never split a UTF-8 sequence) ----
eq(feed.clip("hello", 10), "hello", "clip leaves short text alone")
eq(feed.clip("hello world", 8), "hello ..", "clip marks truncation")
eq(#feed.clip("abcdefghij", 6), 6, "clip result is exactly the width")
eq(feed.clip("abc", 0), "", "clip to zero width")
ok(not feed.clip("\u{2588}\u{2588}\u{2588}\u{2588}", 5):find("\239\191\189"),
   "clip does not emit a replacement char")
eq(sys.width(feed.clip("\u{4E00}\u{4E00}\u{4E00}\u{4E00}", 5)), 4,
   "clip measures a wide glyph as two cells")
eq(#feed.pad("ab", 6), 6, "pad fills to the width")
eq(feed.pad("abcdef", 3), "abcdef", "pad never shortens")

-- ---- escape stripping: agent output carries ANSI from bog.log_tool ----
eq(feed.strip("\27[36m> bash\27[0m"), "> bash", "strip removes CSI sequences")
eq(feed.strip("a\tb"), "a  b", "strip expands tabs")
eq(feed.strip("a\r\nb"), "a\nb", "strip normalises CRLF")

-- ---- wrapping and tailing ----
eq(#feed.wrap("abcdefgh", 3), 3, "wrap splits long lines")
eq(feed.wrap("ab\ncd", 10)[2], "cd", "wrap keeps existing newlines")
eq(table.concat(feed.tail({ "a", "b", "c" }, 2), ""), "bc", "tail takes the last n")
eq(#feed.tail({ "a" }, 5), 1, "tail copes with n > #lines")
eq(#feed.lines_of("a\n\nb"), 3, "lines_of keeps empty lines")

-- ---- formatting helpers ----
eq(feed.human(512), "512", "human bytes")
eq(feed.human(2048), "2.0k", "human kilobytes")
eq(feed.mmss(0), "00:00", "mmss zero")
eq(feed.mmss(125), "02:05", "mmss minutes")
eq(feed.mmss(3661), "1:01:01", "mmss hours")

-- ---- status mapping: the scheduler's yield kinds become the displayed state ----
eq(feed.status_word{ sched = "runnable" }, "run", "runnable -> run")
eq(feed.status_word{ sched = "io" }, "io", "io -> io (waiting on http)")
eq(feed.status_word{ sched = "recv" }, "mail", "recv -> mail (waiting on mail)")
eq(feed.status_word{ sched = "blocked" }, "wait", "blocked -> wait (approval)")
eq(feed.status_word{ seen_sched = true }, "done", "gone from the scheduler -> done")
eq(feed.status_word{ db = "error" }, "err", "store error -> err")
eq(feed.status_word{}, "new", "never scheduled -> new")

local tot = feed.totals({
  { sched = "runnable", bytes = 10 }, { sched = "io", bytes = 20 },
  { sched = "recv", bytes = 0 }, { seen_sched = true, bytes = 5 }, { db = "error" },
})
eq(tot.n, 5, "totals count every agent")
eq(tot.run, 1, "totals count runnable agents")
eq(tot.io, 1, "totals count io-blocked agents")
eq(tot.mail, 1, "totals count mail-blocked agents")
eq(tot.done, 1, "totals count finished agents")
eq(tot.err, 1, "totals count failed agents")
eq(tot.bytes, 35, "totals sum output bytes")

-- ---- per-agent line buffers: feed() splits streamed chunks, emit() adds lines ----
feed.agents, feed.order = {}, {}
feed.feed(3, "hello ")
feed.feed(3, "world\nsecond ")
local a3 = feed.agents[3]
eq(#a3.lines, 1, "feed only completes a line at the newline")
eq(a3.lines[1], "hello world", "feed joins chunks")
eq(a3.partial, "second ", "feed holds the incomplete tail")
eq(a3.bytes, 19, "feed counts raw bytes")
eq(feed.activity(a3), "second ", "activity prefers the in-flight partial line")
feed.emit(3, "> bash: ls")
eq(a3.lines[3], "> bash: ls", "emit flushes the partial then appends")
eq(a3.partial, "", "emit clears the partial")
eq(feed.activity(a3), "> bash: ls", "activity falls back to the last full line")
eq(#feed.order, 1, "feed registers the agent once")
feed.feed(4, "x")
eq(#feed.order, 2, "a second agent is registered")
eq(feed.totals().n, 2, "totals default to the live records")
feed.feed(nil, "lost")
eq(#feed.order, 2, "output attributed to nobody is dropped")

local saved = feed.MAXLINES
feed.MAXLINES = 3
for i = 1, 10 do feed.emit(3, "line " .. i) end
eq(#feed.agents[3].lines, 3, "the per-agent buffer is bounded")
eq(feed.agents[3].lines[3], "line 10", "the newest line is kept")
feed.MAXLINES = saved

-- ---- observe: scheduler state now, store state at most once a second ----
local real_sched, real_store = bog.sched, bog.store
bog.sched = { actors = { { id = 3, status = "io" } } }
local polls = 0
bog.store = { thread_list = function()
  polls = polls + 1
  return { { id = 3, status = "running", parent_id = 1, model = "m1", title = "researcher" } }
end }
feed._polled = nil
feed.observe(100)
eq(feed.agents[3].sched, "io", "observe copies the scheduler state")
eq(feed.agents[3].parent, 1, "observe copies the parent from the store")
eq(feed.agents[3].model, "m1", "observe copies the model from the store")
eq(feed.agents[3].kind, "researcher", "observe derives the kind from the title")
eq(feed.agents[4].sched, nil, "an agent off the scheduler has no live state")
feed.observe(100)
eq(polls, 1, "the store is polled at most once per second")
bog.sched.actors = {}
feed.observe(101)
eq(feed.status_word(feed.agents[3]), "done", "leaving the scheduler reads as done")
eq(feed.agents[3].t_end, 101, "leaving the scheduler stamps t_end")
bog.sched, bog.store = real_sched, real_store
feed.agents, feed.order, feed._polled = {}, {}, nil

-- ---- `boggart swarm --tui` / /tui hand the coordinator to the cTUI ----
-- A stand-in cTUI records what it was given; the real one needs a terminal.
local swarmmode = require("swarmmode")
local real_tui, real_tc, real_plain = package.loaded["tui"], rawget(_G, "tc"), os.getenv("BOGGART_PLAIN")
local calls = {}
package.loaded["tui"] = {
  run = function(opts) calls[#calls + 1] = opts; return true end,
  exit_code = function() return 0 end,
}
rawset(_G, "tc", rawget(_G, "tc") or {})
local util = require("util")
local real_util_plain = util.plain
util.plain = function() return false end

local coord = { id = 77, session = { messages = {} } }
ok(swarmmode.open_tui(coord, "fan out"), "open_tui reports the cTUI ran")
eq(calls[1] and calls[1].coord, coord, "the cTUI adopts the swarm's coordinator")
eq(calls[1] and calls[1].prompt, "fan out", "the task becomes the cTUI's first turn")
eq(bog.swarm_root, coord, "the swarm root is the same coordinator afterwards")

local out = {}
local real_write = io.write
io.write = function(...) for _, s in ipairs({ ... }) do out[#out + 1] = tostring(s) end end
local quit = swarmmode.command("/tui", coord)
io.write = real_write
ok(not quit, "/tui returns to the swarm REPL afterwards")
eq(#calls, 2, "/tui opens the cTUI")
eq(calls[2] and calls[2].coord, coord, "/tui continues the same coordinator")
eq(calls[2] and calls[2].prompt, nil, "/tui starts no turn of its own")

util.plain = function() return true end
ok(not swarmmode.open_tui(coord, "x"), "--plain keeps swarm mode streaming plainly")
eq(#calls, 2, "--plain never reaches the cTUI")
util.plain = real_util_plain

local real_tui_flag, real_args = boggart.tui, boggart.args
boggart.tui, boggart.args = true, {}
ok(swarmmode.wants_tui(), "boggart.tui (the --tui flag) asks for the cTUI")
boggart.tui, boggart.args = false, { "--tui" }
ok(swarmmode.wants_tui(), "`swarm -- --tui` still asks for the cTUI")
boggart.tui, boggart.args = real_tui_flag, real_args

package.loaded["tui"] = real_tui
rawset(_G, "tc", real_tc)
ok(real_plain == os.getenv("BOGGART_PLAIN"), "environment untouched")

io.write(string.format("\n%d passed, %d failed\n", passed, failed))
return failed == 0 and 0 or 1
