-- retry_after.lua -- a 429/529 waits as long as the server's Retry-After asks
-- (BSWARM-78), capped, rather than retrying on our own short backoff and
-- earning another 429.
--
--   * http.begin's req:info() reports the Retry-After a response carried;
--   * api's retry delay is max(backoff, Retry-After), capped;
--   * end to end: a stand-in model that answers 429 with Retry-After: 2 and
--     then a reply makes stream_async wait at least 2 s before the retry.
-- Skipped without python3 (the stand-in server).
local passed, failed = 0, 0
local function ok(c, n) if c then passed = passed + 1 else failed = failed + 1; io.write("FAIL: ", n, "\n") end end
local p = io.popen("command -v python3")
local py = p and p:read("l")
if p then p:close() end
if not py or py == "" then io.write("retry_after: skipped (no python3)\n"); os.exit(77) end

bog.store.open()
local uv = require("uv")
local json = require("json")
local sched = require("sched")
bog.sched = bog.sched or sched
local api = bog.api

-- ---- the delay rule (no network) ------------------------------------------------
do
  local d = api._retry_delay(1, nil)
  ok(d <= api.RETRY.base_ms * 1.25 + 1, "no Retry-After: the plain backoff (" .. d .. " ms)")
  d = api._retry_delay(1, 2)
  ok(d >= 2000, "Retry-After: 2 waits at least 2 s (" .. d .. " ms)")
  d = api._retry_delay(1, 3600)
  ok(d == api.RETRY.retry_after_max_ms, "a Retry-After of an hour is capped (" .. d .. " ms)")
  d = api._retry_delay(4, 1)
  ok(d >= 1000 and d >= api.RETRY.base_ms * 8 * 0.75, "a longer own backoff still wins (" .. d .. " ms)")
end

local dir = assert(uv.fs_mkdtemp((os.getenv("TMPDIR") or "/tmp"):gsub("/+$", "") .. "/bog-retry-after-XXXXXX"))
local function q(s) return "'" .. s:gsub("'", "'\\''") .. "'" end
local nserver = 0
local function server(script)
  nserver = nserver + 1
  local log = dir .. "/requests" .. nserver .. ".jsonl"
  local f = assert(io.open(dir .. "/script.json", "w"))
  f:write(json.encode(script)); f:close()
  local srv = io.popen(string.format("python3 %s %s 30 %s",
    q(uv.cwd() .. "/tests/fixtures/http/messages_server.py"), q(log),
    q(dir .. "/script.json")), "r")
  local port = tonumber(srv:read("l"))
  assert(port, "stand-in model started")
  return srv, port, log
end
local function quit(srv, port)
  pcall(http.request, { url = "http://127.0.0.1:" .. port .. "/quit", timeout = 2 })
  srv:close()
end

-- ---- C: req:info() carries the header ------------------------------------------------
do
  local srv, port = server({ { status = 429, retry_after = "2", message = "slow down" } })
  local info, st, code
  sched.drive(function()
    local req = http.begin{ url = "http://127.0.0.1:" .. port .. "/v1/messages", method = "POST", body = "{}" }
    while true do
      coroutine.yield("io", req)
      req:take()
      st, code = req:status()
      if st ~= "running" then break end
    end
    info = req:info()
    req:close()
  end)
  quit(srv, port)
  ok(st == "done" and code == 429, "the stand-in answered 429 (" .. tostring(st) .. " " .. tostring(code) .. ")")
  ok(info and info.retry_after == 2, "req:info().retry_after = 2 (" .. tostring(info and info.retry_after) .. ")")
end

-- ---- end to end: the retry waits for the server's ask -----------------------------
do
  local srv, port, log = server({ { status = 429, retry_after = "2", message = "slow down" }, { text = "after the wait" } })
  local real_base = api.RETRY.base_ms
  api.RETRY.base_ms = 10   -- so any wait near 2 s can only have come from Retry-After
  local t0 = uv.hrtime()
  local okc, msg = pcall(sched.drive, function()
    return api.stream_async({ model = "m", max_tokens = 10, stream = true,
                              messages = { { role = "user", content = "hi" } } }, nil, nil,
      { url = "http://127.0.0.1:" .. port, wire = "anthropic", model = "m" })
  end)
  local secs = (uv.hrtime() - t0) / 1e9
  api.RETRY.base_ms = real_base
  quit(srv, port)
  local n = 0
  for _ in io.lines(log) do n = n + 1 end
  ok(okc, "the request succeeded after the retry (" .. tostring(msg) .. ")")
  ok(n == 2, "exactly one retry was made (" .. n .. " requests)")
  ok(secs >= 2.0, string.format("the retry waited for Retry-After: %.2f s", secs))
  ok(secs < 10, string.format("...and not much longer: %.2f s", secs))
end

os.remove(dir .. "/script.json")
for i = 1, nserver do
  os.remove(dir .. "/requests" .. i .. ".jsonl"); os.remove(dir .. "/requests" .. i .. ".jsonl.paths")
  os.remove(dir .. "/requests" .. i .. ".jsonl.auth")
end
uv.fs_rmdir(dir)

io.write(string.format("retry_after: %d passed, %d failed\n", passed, failed))
if failed > 0 then os.exit(1) end
