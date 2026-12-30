-- trace.lua -- the fabric tracer (lua/trace.lua). Subscribing to the bus tails
-- the event stream, and because events.emit only mirrors when bus.has(name),
-- starting a trace is what switches the events->bus mirror ON. A custom sink
-- makes the whole thing deterministic with no terminal. Run with
-- `boggart --eval tests/trace.lua`.
local events = require("events")
local trace = require("trace")

local t = bog.test
local ok, eq = t.ok, t.eq

t.describe("the tracer", function()
  local lines
  t.before_each(function() events.clear(); lines = {} end)
  t.after_each(function() trace.stop(); events.clear() end)
  local function start() return trace.start{ pattern = "turn:*", sink = function(l) lines[#lines + 1] = l end } end
  t.it("is active once started", function()
    ok(not trace.active(), "trace starts inactive")
    local h = start()
    ok(h ~= nil, "start returns a handle")
    ok(trace.active(), "active after start")
    eq(trace.pattern(), "turn:*", "records its pattern")
  end)
  t.it("sees only the topics of its pattern, which switches the mirror on", function()
    start()
    events.emit("turn:end", { session = 3, stop = "end_turn" })
    events.emit("tool:before", { name = "bash" })   -- not matched by turn:*
    eq(#lines, 1, "only the matching topic reaches the sink")
    ok(lines[1]:find("turn:end", 1, true) ~= nil, "the line names the topic")
    ok(lines[1]:find("end_turn", 1, true) ~= nil, "the line carries a payload preview")
    eq(trace.count(), 1, "count tracks events seen")
  end)
  t.it("is silent once stopped", function()
    start()
    events.emit("turn:end", { session = 3 })
    local seen = trace.stop()
    eq(seen, 1, "stop reports the count")
    ok(not trace.active(), "inactive after stop")
    events.emit("turn:end", { session = 4 })
    eq(#lines, 1, "no more lines after stop")
  end)
  t.it("is replaced by a second start", function()
    local a = {}; trace.start{ pattern = "*", sink = function(l) a[#a + 1] = l end }
    local b = {}; trace.start{ pattern = "*", sink = function(l) b[#b + 1] = l end }  -- replaces a
    events.emit("anything:here", { v = 1 })
    eq(#a, 0, "the replaced subscription is silent")
    eq(#b, 1, "the live subscription receives the event")
  end)
  t.it("takes a list of patterns", function()
    local got = {}
    trace.start{ pattern = "turn:*, file:write", sink = function(l) got[#got + 1] = l end }
    events.emit("turn:end", {})       -- matches turn:*
    events.emit("file:write", {})     -- matches the second pattern
    events.emit("tool:before", {})    -- matches neither
    eq(#got, 2, "pattern list: both listed patterns match, the unlisted one does not")
  end)
end)
return t.finish()
