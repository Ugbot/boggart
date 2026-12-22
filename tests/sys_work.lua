-- sys_work.lua -- blocking work on libuv's threadpool (BSWARM-49, BSWARM-72;
-- src/lwork.c, lua/work.lua): an actor that hashes or reads a large file
-- yields while the pool does it, so a 10 ms timer keeps firing; the results
-- equal the inline path's, errors included; outside an actor (here, the top
-- level, a coroutine the actor made itself, a work.atomic section) the work
-- runs inline and never yields.
local passed, failed = 0, 0
local function ok(c, n) if c then passed = passed + 1 else failed = failed + 1; io.write("FAIL: ", n, "\n") end end
local uv = require("uv")
local sched = require("sched")
local util = require("util")
local work = require("work")

ok(type(sys.work) == "function", "sys.work exists")
if type(sys.work) ~= "function" then
  io.write(string.format("sys_work: %d passed, %d failed\n", passed, failed)); os.exit(1)
end

local dir = os.getenv("HOME") .. "/sw-" .. tostring(os.time())
sys.mkdir_p(dir)
local big = dir .. "/big.bin"
do
  local block = {}
  for i = 1, 16384 do block[i] = string.format("%063d\n", i) end
  local mib = table.concat(block)                      -- 1 MiB
  local f = assert(io.open(big, "wb"))
  for i = 1, 64 do f:write(string.char(65 + i % 26), mib:sub(2)) end
  f:close()
end
local function slurp(p) local f = assert(io.open(p, "rb")); local d = f:read("a"); f:close(); return d end
local expect = slurp(big)
ok(#expect == 64 * 1024 * 1024, "a 64 MiB fixture")
local expect_sha = require("hash_c").sha256(expect)

-- Run fn as a scheduler actor while a 10 ms timer counts its ticks.
local function on_actor(fn)
  local ticks, res = 0, nil
  local t = uv.new_timer()
  uv.timer_start(t, 10, 10, function() ticks = ticks + 1 end)
  local id = "sys_work:" .. tostring({})
  local t0 = uv.hrtime()
  sched.add(id, coroutine.create(function() res = table.pack(fn()) end))
  sched.run({ should_stop = function() return not sched.alive(id) end })
  local ms = (uv.hrtime() - t0) / 1e6
  uv.timer_stop(t); uv.close(t)
  return res, ticks, ms
end

-- the top level is not an actor: inline, same answer
ok(not work.offloop_ok(), "the top level never yields for work")
ok(sys.work("sha256_file", big) == expect_sha, "sha256_file inline equals hash_c.sha256 of the bytes")

-- sha256 of 64 MiB on an actor: same digest, and the loop kept turning. Four
-- rounds, because one takes ~25 ms with hardware SHA, too short for five
-- 10 ms ticks; inline, the timer could not fire at all.
local ROUNDS = 4
local r, ticks, ms = on_actor(function()
  local same = true
  for _ = 1, ROUNDS do same = same and sys.work("sha256_file", big) == expect_sha end
  return same
end)
ok(r and r[1] == true, "sha256_file on an actor equals the sync digest")
ok(ticks >= 5, string.format("the 10 ms timer fired %d times in %d hashes of 64 MiB (%.0f ms)", ticks, ROUNDS, ms))
io.write(string.format("  hash: %d ticks in %.0f ms\n", ticks, ms))
ok(ticks >= 1, "the loop turned at least once while the pool hashed")

-- util.read_file on an actor goes to the pool, and returns the same bytes
r, ticks, ms = on_actor(function()
  local same = true
  -- twice the rounds: each read's 64 MiB string is made and compared on
  -- the loop thread, which no timer can interrupt
  for _ = 1, 2 * ROUNDS do same = same and util.read_file(big) == expect end
  return same
end)
ok(r and r[1] == true, "util.read_file on an actor returns the same 64 MiB")
ok(ticks >= 5, string.format("the timer fired %d times during %d reads (%.0f ms)", ticks, 2 * ROUNDS, ms))
io.write(string.format("  read: %d ticks in %.0f ms\n", ticks, ms))
ok(ticks >= 1, "the loop turned at least once during the read")
ok(util.read_file(big) == expect, "util.read_file inline is unchanged")

-- util.write_file on an actor
local out = dir .. "/out.bin"
r = on_actor(function() return util.write_file(out, expect) end)
ok(r and r[1] == true, "util.write_file on an actor returns true")
ok(slurp(out) == expect, "and wrote the same bytes")

-- the size policy: on an actor, a file of util.ASYNC_MIN_BYTES or more goes
-- to the pool and a smaller one is read or written inline, never yielding --
-- the pool round trip costs more than the read, and the many small config
-- reads stay free of other actors running in the middle of them
do
  local real_run, pooled = work.run, {}
  work.run = function(kind, ...) pooled[#pooled + 1] = kind; return real_run(kind, ...) end
  local small, edge = dir .. "/small.txt", dir .. "/edge.bin"
  local edge_bytes = string.rep("e", util.ASYNC_MIN_BYTES)
  r = on_actor(function()
    ok(work.offloop_ok(), "the actor's own coroutine may go off the loop")
    util.write_file(small, "tiny\n")
    local got = util.read_file(small)
    local small_pooled = #pooled
    local wrote = util.write_file(edge, edge_bytes)
    local back = util.read_file(edge)
    return got, small_pooled, wrote, back == edge_bytes
  end)
  work.run = real_run
  ok(r and r[1] == "tiny\n", "a small file round-trips on an actor")
  ok(r and r[2] == 0, "a small read and write stay inline -- pool calls " .. tostring(r and r[2]))
  ok(r and r[3] == true and r[4] == true, "a file of exactly ASYNC_MIN_BYTES round-trips")
  ok(#pooled == 2 and pooled[1] == "write_file" and pooled[2] == "read_file",
    "and both of its calls went to the pool -- " .. table.concat(pooled, ","))
end

-- errors have io.open's shape on either path
local missing = dir .. "/nope.txt"
local _, ioerr = io.open(missing, "rb")
local d1, e1 = sys.work("read_file", missing)
ok(d1 == nil and e1 == ioerr, "missing file inline: io.open's message -- got " .. tostring(e1))
r = on_actor(function() return sys.work("read_file", missing) end)
ok(r and r[1] == nil and r[2] == ioerr, "missing file on an actor: the same message -- got " .. tostring(r and r[2]))
r = on_actor(function() return sys.work("sha256_file", missing) end)
ok(r and r[1] == nil and r[2] == ioerr, "sha256_file of a missing file: nil, the same message")
local okk, kerr = pcall(sys.work, "frobnicate", big)
ok(not okk and tostring(kerr):find("unknown work kind", 1, true), "an unknown kind is an error -- got " .. tostring(kerr))
r = on_actor(function() return pcall(sys.work, "frobnicate", big) end)
ok(r and r[1] == false and tostring(r[2]):find("unknown work kind", 1, true), "on an actor too")

-- json_decode_file: pool read, decode on the loop thread
local jf = dir .. "/doc.json"
util.write_file(jf, '{"a":[1,2,3],"b":"x"}')
r = on_actor(function() return sys.work("json_decode_file", jf) end)
ok(r and type(r[1]) == "table" and r[1].b == "x" and r[1].a[3] == 3, "json_decode_file decodes")
util.write_file(jf, "{not json")
local jv, jerr = sys.work("json_decode_file", jf)
ok(jv == nil and tostring(jerr):find("json", 1, true), "a bad document is nil, err")

-- an empty file and an empty write
local empty = dir .. "/empty"
r = on_actor(function() return sys.work("write_file", empty, ""), sys.work("read_file", empty) end)
ok(r and r[1] == true and r[2] == "", "empty write and read")

-- no yields where the resumer would not understand them
r = on_actor(function()
  local inner = coroutine.wrap(function() coroutine.yield(util.read_file(big)) end)
  local got = inner()
  return got == expect, work.offloop_ok()
end)
ok(r and r[1] == true, "a coroutine the actor made reads inline (no io yield leaks to its maker)")
ok(r and r[2] == true, "the actor itself may go off the loop")
r = on_actor(function() return work.atomic(function() return work.offloop_ok(), util.read_file(big) == expect end) end)
ok(r and r[1] == false and r[2] == true, "work.atomic: no off-loop yields inside")

-- a job dropped while queued is freed by its completion, not by its userdata
for _ = 1, 4 do require("work_c").start("sha256_file", big) end
collectgarbage(); collectgarbage()
local tdone = false
local t = uv.new_timer()
uv.timer_start(t, 300, 0, function() tdone = true end)
while not tdone do uv.run("once") end
uv.close(t)
ok(true, "dropped jobs finish and free without the Lua side")

sys.rmtree(dir)
io.write(string.format("sys_work: %d passed, %d failed\n", passed, failed))
if failed > 0 then os.exit(1) end
