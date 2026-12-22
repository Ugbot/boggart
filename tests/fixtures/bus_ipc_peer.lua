-- bus_ipc_peer.lua -- the other process in tests/bus_ipc.lua.
-- args: endpoint name
-- Joins the endpoint, answers ipc.ping with ipc.pong "<name>:<data>", works
-- the shared queue ipc.q.work (reporting each item on ipc.done), and pushes one
-- item onto ipc.q.back for the test process to pull. Exits on ipc.quit, or
-- after 30 s so a broken test never leaves it running.
local uv = require("uv")
local ep, name = boggart.args[1], boggart.args[2]
local quit = false
bus.subscribe("ipc.ping", function(_, data) bus.publish("ipc.pong", name .. ":" .. data) end)
bus.subscribe("ipc.quit", function() quit = true end)
local role = assert(bus.connect(ep, { topics = "ipc.*", queues = "ipc.q.*" }))
bus.push("ipc.q.back", name .. ":hello")
io.stderr:write("bus_ipc_peer ", name, " joined as ", role, "\n")

local deadline = uv.hrtime() + 30e9
local t = uv.new_timer()
t:start(5, 5, function()
  local item = bus.pull("ipc.q.work")
  if item then bus.publish("ipc.done", name .. ":" .. item) end
  if quit or uv.hrtime() > deadline then
    t:stop(); t:close()
    bus.disconnect()
  end
end)
uv.run("default")
return 0
