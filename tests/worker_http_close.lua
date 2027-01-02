-- worker_http_close.lua -- a worker that used the network takes its connections
-- with it. Each agent of a swarm is a worker with its own pool of kept-alive
-- connections (src/lhttp.c); the pool was left behind when the worker ended, so
-- a serve held one open socket for every agent that had ever run in it.
local uv = require("uv")
local t = bog.test

-- every descriptor this process has open
local function open_files()
  local dir = uv.fs_scandir("/dev/fd")
  if not dir then return nil end
  local n = 0
  while uv.fs_scandir_next(dir) do n = n + 1 end
  return n
end
if not open_files() then
  t.pending("open connections", "no /dev/fd to count them in")
  return t.finish()
end

-- /ok answers and keeps the connection; /never takes the request and is silent
local asked, conns = 0, {}
local server = uv.new_tcp()
assert(server:bind("127.0.0.1", 0))
assert(server:listen(64, function()
  local c = uv.new_tcp()
  server:accept(c)
  conns[c] = true
  c:read_start(function(err, data)
    if err or not data then
      conns[c] = nil
      if not c:is_closing() then c:close() end
      return
    end
    asked = asked + 1
    if data:find("GET /ok", 1, true) then c:write("HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nok") end
  end)
end))
local base = ("http://localhost:%d"):format(server:getsockname().port)

-- bounds a hang; every wait below ends on what it waits for
local function until_(what, f)
  local late, tick = uv.now() + 60000, uv.new_timer()
  tick:start(5, 5, function() end)
  while not f() do
    if uv.now() > late then tick:close(); error("waited a minute for " .. what, 2) end
    uv.run("once")
  end
  tick:close()
end
local function ended(w)
  until_("the worker", function() local s = worker.status(w); return s ~= "running" and s ~= "paused" end)
  return worker.join(w)
end
-- the server's end closes when the worker's has
local function all_closed(before, what)
  until_("the connections of " .. what .. " to close", function() return next(conns) == nil end)
  uv.run("nowait")
  t.eq(open_files(), before, "no descriptor is left of " .. what)
end

local ASK = [[
  local r = http.begin{ url = worker.arg, method = "GET", timeout = 60 }
  while r:status() == "running" do http.pump(50) end
  local body = r:take()
  r:close()
  return body
]]

t.it("closes the kept-alive connection of a worker that is done", function()
  ended(worker.spawn(ASK, { arg = base .. "/ok" })) -- what the first worker opens for good
  until_("the first connection to close", function() return next(conns) == nil end)
  local before = open_files()
  for _ = 1, 5 do
    local ok, body = ended(worker.spawn(ASK, { arg = base .. "/ok" }))
    t.ok(ok and body == "ok", "the worker got its answer: " .. tostring(body))
  end
  all_closed(before, "five workers")
end)

t.it("closes a request a worker left in flight", function()
  local before, seen = open_files(), asked
  local w = worker.spawn([[
    local left = http.begin{ url = worker.arg, method = "GET", timeout = 60 }
    worker.onmessage(function() return left end)
  ]], { arg = base .. "/never" })
  until_("the request", function() return asked > seen end)
  worker.stop(w)
  t.ok((ended(w)), "it ended with its request unanswered")
  all_closed(before, "the request")
end)

t.it("closes the connection of a worker that is killed in a request", function()
  local before, seen = open_files(), asked
  local w = worker.spawn(ASK, { arg = base .. "/never" })
  until_("the request", function() return asked > seen end)
  local start = uv.hrtime()
  worker.kill(w) -- its loop around http.pump runs too little Lua for the count hook
  worker.join(w)
  t.ok((uv.hrtime() - start) / 1e9 < 30, "the kill does not wait for the request to time out")
  all_closed(before, "the killed worker")
end)

t.it("ends a request in flight when http is shut down, and starts again", function()
  local seen = asked
  local r = http.begin{ url = base .. "/never", method = "GET", timeout = 60 }
  until_("the request", function() http.pump(5); return asked > seen end)
  http.shutdown()
  t.eq((r:status()), "error", "it is an error, not a wait without end")
  r:close()
  r = http.begin{ url = base .. "/ok", method = "GET", timeout = 60 }
  until_("an answer", function() http.pump(5); return r:status() ~= "running" end)
  t.eq(r:take(), "ok", "the next request gets its answer")
  r:close()
  http.shutdown()
end)

local failures = t.finish() -- the cases run in here
server:close()
return failures
