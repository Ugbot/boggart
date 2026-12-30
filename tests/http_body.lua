-- http_body.lua -- http.request's response buffer (src/lhttp.c, BOG-7): a
-- multi-MiB body streamed in small chunks, with an on_chunk callback that
-- churns the Lua stack and the GC between appends -- the conditions under
-- which a luaL_Buffer-backed body could write through a misplaced box. The
-- body must come back byte-exact. Skipped without python3 (the test server).
local t = bog.test
local ok = t.ok
local p = io.popen("command -v python3")
local py = p and p:read("l")
if p then p:close() end
if not py or py == "" then
  t.pending("http.request", "no python3")
  return t.finish()
end

t.it("keeps a 3 MiB body byte for byte while on_chunk churns the stack", function()
  local srv = io.popen("python3 tests/fixtures/http/chunked_server.py 2>/dev/null", "r")
  local port = tonumber(srv:read("l"))
  ok(port ~= nil, "test server started")

  local chunks, junk = 0, {}
  local status, body = http.request{
    url = "http://127.0.0.1:" .. port .. "/big", method = "GET", timeout = 30,
    on_chunk = function(c)
      chunks = chunks + 1
      -- stress: deep stack use, allocation, a GC step -- all between appends
      local parts = {}
      for i = 1, 64 do parts[i] = string.rep(c:sub(1, 8), 4) end
      junk[#junk + 1] = table.concat(parts)
      if #junk > 32 then junk = {} end
      collectgarbage("step", 1)
      return select("#", table.unpack(parts))
    end,
  }
  srv:close()
  t.eq(status, 200, "status")
  ok(type(body) == "string" and #body == 48 * 1024 * 65, "the whole 3 MiB body -- got " .. tostring(body and #body))
  local intact = true
  local i = 0
  for line in body:gmatch("([^\n]*)\n") do
    if line:sub(1, 8) ~= string.format("%07d:", i) then intact = false; break end
    i = i + 1
  end
  ok(intact and i == 48 * 1024, "every line intact and in order")
  ok(chunks > 10, "it arrived in many chunks (" .. chunks .. ")")
end)

t.it("reports an on_chunk that raises", function()
  -- an on_chunk that raises aborts the transfer as an error, without a leak or crash
  local srv2 = io.popen("python3 tests/fixtures/http/chunked_server.py 2>/dev/null", "r")
  local port2 = tonumber(srv2:read("l"))
  local okc, err = pcall(http.request, { url = "http://127.0.0.1:" .. port2 .. "/big", timeout = 30,
    on_chunk = function() error("stop") end })
  srv2:close()
  ok(not okc and tostring(err):find("on_chunk callback error", 1, true), "a raising callback is a clean error")
end)
return t.finish()
