-- stream_idle.lua -- an agent waiting on a slow reply sleeps (src/lhttp.c,
-- lua/sched.lua). The loop may turn a few times for each piece that arrives;
-- it may not turn between them. libcurl 8.20 left the socket its resolver
-- thread wakes it on unread, so every reply still streaming held a whole core.
-- And http and https are all a URL can name. Skipped without python3.
local t = bog.test
local sched = require "sched"
local p = io.popen("command -v python3")
local py = p and p:read("l")
if p then p:close() end
if not py or py == "" then
  t.pending("a streamed reply", "no python3")
  return t.finish()
end

local PIECES = 20

-- Read one slow reply in an agent; -> its bytes, the scheduler's turns.
local function drip(host)
  local srv = io.popen("python3 tests/fixtures/http/drip_server.py 2>/dev/null", "r")
  local port = tonumber(srv:read("l"))
  local got, turns, err = 0, 0, nil
  sched.add("reader", coroutine.create(function()
    local req = http.begin{ url = ("http://%s:%d/drip?n=%d&gap=0.1"):format(host, port, PIECES),
      method = "GET", timeout = 120 }
    while true do
      coroutine.yield("io", req)
      got = got + #req:take()
      local st, why = req:status()
      if st == "done" then break elseif st == "error" then err = why; break end
    end
    req:close()
  end))
  while sched.step(true) do turns = turns + 1 end
  srv:close()
  return got, turns, err
end

for _, host in ipairs{ "127.0.0.1", "localhost" } do
  t.it("sleeps between the pieces of a reply from " .. host, function()
    local got, turns, err = drip(host)
    t.eq(err, nil, "no error")
    t.eq(got, PIECES, "the whole reply")
    t.ok(turns < PIECES * 20, ("the loop turned %d times for %d pieces"):format(turns, PIECES))
  end)
end

t.it("opens nothing but http and https", function()
  for scheme in ("dict file ftp ftps gopher gophers imap imaps ipfs ipns ldap ldaps mqtt mqtts pop3 pop3s "
      .. "rtsp scp sftp smb smbs smtp smtps telnet tftp ws wss"):gmatch("%S+") do
    local status, why = http.request{ url = scheme .. (scheme == "file" and ":///etc/hosts" or "://127.0.0.1:9/x"), timeout = 10 }
    t.ok(not status and tostring(why):lower():find("protocol"), scheme .. ": refused as a protocol -- got " .. tostring(status) .. " " .. tostring(why):sub(1, 90))
  end
end)

return t.finish()
