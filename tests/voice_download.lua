-- voice_download.lua -- `/voice download` (lua/voice_download.lua, BVOICE-11)
-- against a local test server: the model is fetched through redirects in
-- steps that never block, lands at its path only when whole and ggml-shaped,
-- and a failed or cancelled fetch leaves nothing behind. No outside network.
-- Skipped without python3 (the test server).
local vd = require("voice_download")
local passed, failed = 0, 0
local function ok(c, what) if c then passed = passed + 1 else failed = failed + 1; io.write("FAIL: ", what, "\n") end end

local p = io.popen("command -v python3")
local py = p and p:read("l")
if p then p:close() end
if not py or py == "" then io.write("voice_download: skipped (no python3)\n"); os.exit(77) end

local srv = io.popen("python3 tests/fixtures/http/web_server.py 2>/dev/null", "r")
local port = tonumber(srv:read("l"))
ok(port ~= nil, "test server started")
local base = "http://127.0.0.1:" .. tostring(port)

local dir = os.tmpname()
os.remove(dir)
local target = dir .. "/models/ggml-test.bin"

local function exists(path) local f = io.open(path, "rb"); if f then f:close() return true end return false end
local function slurp(path) local f = io.open(path, "rb"); if not f then return nil end local s = f:read("a"); f:close(); return s end

-- Step until the job ends, the way a front end's frame would: each step
-- returns at once, and the loop is pumped between steps. The bound is wall
-- time, not a step count: pump returns as soon as curl's own short timers
-- fire, so on a loaded machine a slow local server can eat thousands of
-- steps in under a second while the transfer is still healthy.
local uv = require("uv")
local function run(job)
  local steps, saw_total, st, err = 0, false, nil, nil
  local give_up = uv.hrtime() + 60e9
  repeat
    http.pump(20)
    st, err = job:step()
    steps = steps + 1
    if job.total then saw_total = true end
  until st ~= "running" or uv.hrtime() > give_up
  return st, err, steps, saw_total
end

-- the model, through a redirect, into a directory that does not exist yet
local job, err = vd.start{ path = target, url = base .. "/model-moved" }
ok(job ~= nil, "download starts: " .. tostring(err))
ok(job:step() == "running", "start and step return at once; nothing waits on the network")
local st, serr, steps, saw_total = run(job)
ok(st == "done", "download completes: " .. tostring(st) .. " " .. tostring(serr))
ok(saw_total, "the size is known, so progress can show a percentage")
local body = slurp(target)
ok(body and #body == 4 + 3 * 1024 * 1024 and body:sub(1, 4) == "lmgg", "the whole model is at its path")
ok(not exists(target .. ".part"), "no .part file left after success")
ok(job:progress():find("100%", 1, true) ~= nil, "progress reads 100%: " .. job:progress())

-- not a model: refused, and the good model already in place is untouched
job = vd.start{ path = target, url = base .. "/page" }
st, serr = run(job)
ok(st == "error" and tostring(serr):find("not a whisper", 1, true), "an HTML page is refused: " .. tostring(serr))
ok(slurp(target) == body, "a failed download leaves the existing model alone")
ok(not exists(target .. ".part"), "the .part is removed on failure")

-- a server error is reported with its status
local other = dir .. "/models/other.bin"
job = vd.start{ path = other, url = base .. "/nope" }
st, serr = run(job)
ok(st == "error" and tostring(serr):find("404", 1, true), "HTTP 404 reported: " .. tostring(serr))
ok(not exists(other), "nothing at the path after a 404")

-- a connection that drops part-way is an error, not a short model
job = vd.start{ path = other, url = base .. "/model-short" }
st, serr = run(job)
ok(st == "error", "a truncated transfer fails: " .. tostring(serr))
ok(not exists(other) and not exists(other .. ".part"), "nothing kept from a truncated transfer")

-- cancel stops it and cleans up
job = vd.start{ path = other, url = base .. "/model" }
job:step()
job:cancel()
st, serr = job:step()
ok(st == "error" and serr == "cancelled", "cancel ends the job: " .. tostring(serr))
ok(not exists(other) and not exists(other .. ".part"), "nothing kept after cancel")

-- no path, no start
job, err = vd.start{}
ok(job == nil and err, "a missing path is an error")

os.remove(target)
os.remove(dir .. "/models")
os.remove(dir)
pcall(http.request, { url = base .. "/quit", timeout = 5 })
srv:close()

io.write(string.format("voice_download: %d passed, %d failed\n", passed, failed))
if failed > 0 then os.exit(1) end
