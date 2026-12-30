-- mcp_call_deadline.lua -- a stdio MCP server that never answers a tool call
-- is given up on at the call's deadline (60 s) even when nothing else happens
-- in the process. The waiting turn has yielded and the scheduler sleeps in the
-- event loop with no timeout of its own, so something has to wake it: before,
-- the call was only ended by the next event of anything else, if one came.
-- Two calls, the second later, each at its own deadline. Takes over a minute.
if package.config:sub(1, 1) == "\\" then os.exit(77) end
if not os.execute("command -v python3 >/dev/null 2>&1") then
  io.write("mcp_call_deadline: skipped (needs python3)\n"); os.exit(77)
end
local uv, sched, mcp = require("uv"), require("sched"), require("mcp")
local SERVER = [[
import json, sys
for line in sys.stdin:
    m = json.loads(line)
    if "id" not in m or m.get("method") == "tools/call":
        continue
    out = {"jsonrpc": "2.0", "id": m["id"]}
    if m["method"] == "initialize":
        out["result"] = {"protocolVersion": m["params"]["protocolVersion"], "capabilities": {"tools": {}},
                         "serverInfo": {"name": "mute", "version": "1"}}
    else:
        out["error"] = {"code": -32601, "message": "no such method"}
    print(json.dumps(out), flush=True)
]]
local LIMIT, LATE = 60, 10
local function seconds() return uv.hrtime() / 1e9 end
local took, left = {}, 2
local function call(id, conn)
  sched.add(id, coroutine.create(function()
    local t0 = seconds()
    local out, why = conn:call("anything", "{}")
    took[id] = { s = seconds() - t0, out = out, why = why }
    left = left - 1
  end))
end
local first = assert(mcp.connect({ command = "python3", args = { "-c", SERVER } }))
local second = assert(mcp.connect({ command = "python3", args = { "-c", SERVER } }))
call("first", first)
-- one timer to start the second, then only the two calls; and a last resort,
-- far past both deadlines, so a call nobody wakes fails here and not in ctest
local later, stop = uv.new_timer(), uv.new_timer()
later:start(3000, 0, function() later:close(); call("second", second) end)
stop:start((LIMIT + LATE + 20) * 1000, 0, function() end)
sched.run({ should_stop = function() return left == 0 end })
while left > 0 and sched.step(true) do end
stop:close()
local failed = 0
for _, id in ipairs({ "first", "second" }) do
  local r = took[id] or { s = -1 }
  local ok = r.out == nil and tostring(r.why):find("no response (timeout)", 1, true) and r.s >= LIMIT - 1 and r.s < LIMIT + LATE
  if not ok then failed = failed + 1 end
  io.write(string.format("%s %s call: %.1f s, %s\n", ok and "ok  " or "FAIL", id, r.s, tostring(r.why or r.out)))
end
first:close(); second:close()
os.exit(failed == 0 and 0 or 1)
