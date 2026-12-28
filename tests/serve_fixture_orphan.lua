-- serve_fixture_orphan.lua -- a suite on tests/serve_fixture.lua that is killed
-- (ctest does that at its TIMEOUT) leaves no `boggart serve` behind (BMUX-293).
-- Runs itself a second time as that suite, kills it once its serve is up, and
-- waits for the serve and the stand-in model to go.
if os.getenv("SERVE_FIXTURE_VICTIM") then
  local F = dofile("tests/serve_fixture.lua")("orphan")
  F.start_model(); F.start_serve()
  F.write(os.getenv("SERVE_FIXTURE_VICTIM"), string.format("%d %d %s", F.pid, F.mport, F.root))
  require("uv").sleep(600000)
  os.exit(1)
end
if package.config:sub(1, 1) ~= "/" or (os.getenv("BOGGART_TEST_BIN") or "") == "" then
  io.write("serve_fixture_orphan: skipped (needs BOGGART_TEST_BIN and a POSIX shell)\n")
  os.exit(77)
end
local uv = require("uv")
local bin = os.getenv("BOGGART_TEST_BIN")
local note = os.tmpname()
local function read() local f = io.open(note); local s = f and f:read("a") or ""; if f then f:close() end; return s end
local env = { "SERVE_FIXTURE_VICTIM=" .. note }
for k, v in pairs(uv.os_environ()) do env[#env + 1] = k .. "=" .. v end
local victim = assert(uv.spawn(bin, { args = { "--eval", "tests/serve_fixture_orphan.lua" }, env = env,
  stdio = { nil, 1, 2 } }, function() end))
local vpid = victim:get_pid()
local function await(check, label)
  local at = uv.hrtime() + 120e9 -- bounds a hang
  repeat uv.run("nowait"); if check() then return end; uv.sleep(50) until uv.hrtime() > at
  uv.kill(vpid, "sigkill"); os.remove(note)
  error(label)
end
local serve, port, root
await(function() serve, port, root = read():match("^(%d+) (%d+) (/.+)$"); return serve end, "the fixture's serve came up")
serve = tonumber(serve)
assert(uv.kill(serve, 0), "the serve runs")
uv.kill(vpid, "sigkill")
await(function() return not uv.kill(serve, 0) end, "serve " .. serve .. " outlived the killed suite")
await(function()
  return os.execute("curl -s --max-time 5 -o /dev/null http://127.0.0.1:" .. port .. "/") ~= true
end, "the stand-in model outlived the killed suite")
assert(sys.stat(root) == "dir", "the logs are kept")

sys.rmtree(root); os.remove(note)
io.write("ok  serve_fixture_orphan\n")
