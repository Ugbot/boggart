-- echo.lua -- a sample out-of-process plugin for the ZMQ plugin contract
-- (docs/zmq-plugins.md). It returns a plugin spec; the transport is whoever
-- loads it:
--
--   local zplugin = require("zplugin")
--   local p = zplugin.connect("tcp://127.0.0.1:5591", dofile("examples/zmq-plugin/echo.lua"))
--
-- tests/zplugin.lua drives the same spec over an in-memory pair.
local spec = {
  name = "echo",
  version = "1.0.0",
  subscribe = { "chat.*" },
  seen = {},
}

spec.tools = {
  -- says it only reads. The host does not take its word: the tool asks until
  -- the person allows it (/toolpolicy allow plugin__echo__echo)
  echo = {
    description = "Return the text it was given",
    effect = "read",
    input_schema = { type = "object", properties = { text = { type = "string" } }, required = { "text" } },
    run = function(args) return args.text end,
  },
  -- streams progress, and honours a cancel between steps
  count = {
    description = "Count to n, reporting each step",
    effect = "pure",
    input_schema = { type = "object", properties = { n = { type = "integer" } } },
    run = function(args, ctx)
      local n = tonumber(args.n) or 3
      for i = 1, n do
        if ctx.cancelled() then return nil, "cancelled at " .. i end
        ctx.progress(i)
        if spec.on_step then spec.on_step(i, ctx) end
      end
      return n
    end,
  },
  -- declares a write
  note = {
    description = "Remember a note",
    effect = "write",
    run = function(args) spec.seen[#spec.seen + 1] = args.text; return "noted" end,
  },
}

function spec.on_event(topic, data) spec.last_event = { topic = topic, data = data } end

return spec
