-- serve_lifecycle.lua -- the control plane's lifecycle events (BBONE-64).
--
-- An extension that serves its own routes needs a moment before the first
-- request (serve:starting), one before teardown while its state still exists
-- (serve:stopping), and one when the client's authority is withdrawn
-- (serve:revoked). The TUI's safe point (tui:idle) is checked here too: it is
-- the only place an extension may act between turns without racing one.
local passed, failed = 0, 0
local function ok(cond, name)
  if cond then passed = passed + 1 else failed = failed + 1; io.write("FAIL: ", name, "\n") end
end

local json = require "json"
local proc = require "proc"
local S = require "control"
require("perm").state().headless = "allow"

local order = {}
local handles = {}
local function watch(name, fn)
  handles[#handles + 1] = bog.events.on(name, function(ev, data)
    order[#order + 1] = ev
    if fn then fn(data) end
  end)
end

-- A route added on serve:starting must exist for the very first request.
local starting
watch("serve:starting", function(d)
  starting = d
  d.control.route("GET", "/lifecycle/probe", function()
    return 200, json.encode({ probe = true }), { content_type = "application/json" }
  end, "test route added on serve:starting")
end)
local stopping_saw_server
watch("serve:started")
watch("serve:stopping", function(d) stopping_saw_server = S.server ~= nil and d.url ~= nil end)
watch("serve:stopped")
local revoked = 0
watch("serve:revoked", function() revoked = revoked + 1 end)

local server, url = S.start{ host = "127.0.0.1", port = 0 }
ok(server ~= nil, "control plane starts: " .. tostring(url))
if not server then os.exit(1) end
ok(starting and starting.control == S and starting.server == server and starting.url == url,
  "serve:starting carries control, server and url")
ok(order[1] == "serve:starting" and order[2] == "serve:started", "starting precedes started")

local r = proc.run(string.format("curl -sS --max-time 5 -H 'Authorization: Bearer %s' '%s/lifecycle/probe'",
  S.client_token(), url), 10)
local okj, body = pcall(json.decode, r.out or "")
ok(okj and type(body) == "table" and body.probe == true,
  "the route registered on serve:starting answers the first request: " .. tostring(r.out))

S.revoke()
S.revoke()
ok(revoked == 1, "serve:revoked fires once however often revoke is called (" .. revoked .. ")")

order = {}
S.stop()
ok(order[1] == "serve:stopping" and order[2] == "serve:stopped", "stopping precedes stopped: "
  .. table.concat(order, ","))
ok(stopping_saw_server, "serve:stopping fires while the server still exists")

-- A fresh serving session may be revoked again.
local s2 = S.start{ host = "127.0.0.1", port = 0 }
S.revoke()
ok(revoked == 2, "a new serving session emits serve:revoked again")
S.stop()

-- ---- tui:idle --------------------------------------------------------------
bog.sched = bog.sched or require("sched")
local tui = require "tui"
local idle = 0
local h = bog.events.on("tui:idle", function() idle = idle + 1 end)
ok(tui.idle_point() == true and idle == 1, "tui:idle fires at the between-turns safe point")
-- A foreground actor is a running turn: the safe point stays silent.
local co = coroutine.create(function() while true do coroutine.yield("sleep") end end)
bog.sched.add("lifecycle:turn", co)
ok(bog.sched.count_foreground() > 0, "the stand-in turn counts as foreground")
ok(tui.idle_point() == false and idle == 1, "tui:idle never fires while a turn runs")
pcall(bog.sched.kill, "lifecycle:turn")
bog.events.off(h)

for _, hd in ipairs(handles) do bog.events.off(hd) end
io.write(string.format("serve_lifecycle: %d passed, %d failed\n", passed, failed))
os.exit(failed == 0 and 0 or 1)
