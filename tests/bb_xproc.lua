-- bb_xproc.lua -- the blackboard is shared between boggart processes through
-- the local store (BSWARM-74). Several child processes race over one work
-- queue and one CAS counter: every item is taken by exactly one process, done
-- once, and no increment is lost. A claim with a TTL made by a process that
-- has since exited holds until the TTL and then expires.
-- Run: BOGGART_TEST_BIN=build/boggart build/boggart --eval tests/bb_xproc.lua
if package.config:sub(1, 1) == "\\" then
  io.write("bb_xproc: skipped (POSIX shell needed to background a child)\n")
  os.exit(77)
end
bog.store.open()
local bb = require("bb")
local claims = require("claims")

local passed, failed = 0, 0
local function ok(cond, name)
  if cond then passed = passed + 1
  else failed = failed + 1; io.write("FAIL: ", name, "\n") end
end

-- the test home persists between runs; start from an empty board
bb.get("init")
for _, t in ipairs({ "bb_facts", "bb_work", "bb_work_deps" }) do bog.db:exec("DELETE FROM " .. t) end
bog.db:exec("DELETE FROM file_claims")

local bin = os.getenv("BOGGART_TEST_BIN") or "./boggart"
local dir = sys.tmpdir() .. "/bb-xproc-" .. sys.pid()
assert(sys.mkdir_p(dir))
local function sh(cmd) return os.execute(cmd) end
local function q(s) return "'" .. tostring(s):gsub("'", "'\\''") .. "'" end
local function exists(p) local f = io.open(p, "r"); if f then f:close() end; return f ~= nil end
local function wait_for(p, what)
  for _ = 1, 1200 do
    if exists(p) then return true end
    sh("sleep 0.05")
  end
  error("timed out waiting for " .. what)
end

local function run_child(name, body)
  local script = dir .. "/" .. name .. ".lua"
  local f = assert(io.open(script, "w")); f:write(body); f:close()
  sh(q(bin) .. " --eval " .. q(script) .. " >" .. q(dir .. "/" .. name .. ".log") .. " 2>&1 &")
end

-- ---- many processes, one queue: each item taken exactly once -----------------
local ITEMS, KIDS = 120, 4
for i = 1, ITEMS do assert(bb.add_work(string.format("job-%03d", i), { n = i }, { queue = "xp" })) end

local go = dir .. "/go"
for k = 1, KIDS do
  run_child("kid" .. k, string.format([[
bog.store.open()
local bb = require("bb")
local go, out, fin, ready = %q, %q, %q, %q
local r = assert(io.open(ready, "w")); r:close()
while not io.open(go, "r") do os.execute("sleep 0.01") end
local f = assert(io.open(out, "w"))
while true do
  local it = bb.take_work({ queue = "xp", ttl = 120 })
  if not it then break end
  -- hold the item a moment, as real work would, so the takers overlap
  os.execute("sleep 0.01")
  assert(bb.update("xp.count", function(old) return (old or 0) + 1 end, 1000))
  assert(bb.done(it, sys.pid()))
  f:write(it.id, "\n")
end
f:close()
local d = assert(io.open(fin, "w")); d:write("ok"); d:close()
]], go, dir .. "/kid" .. k .. ".taken", dir .. "/kid" .. k .. ".fin", dir .. "/kid" .. k .. ".ready"))
end
-- start them together, so they really race
for k = 1, KIDS do wait_for(dir .. "/kid" .. k .. ".ready", "child " .. k .. " to start") end
local g = assert(io.open(go, "w")); g:close()
for k = 1, KIDS do wait_for(dir .. "/kid" .. k .. ".fin", "child " .. k) end

local taken, dups, total, busy = {}, 0, 0, 0
for k = 1, KIDS do
  local n = 0
  for id in io.lines(dir .. "/kid" .. k .. ".taken") do
    if taken[id] then dups = dups + 1 end
    taken[id] = true; total = total + 1; n = n + 1
  end
  if n > 0 then busy = busy + 1 end
end
ok(total == ITEMS and dups == 0, string.format("%d items taken %d times across processes, %d twice", ITEMS, total, dups))
ok(busy >= 2, "more than one process took work (" .. busy .. ")")
local done_n = 0
for _, r in ipairs(bb.work("xp")) do if r.status == "done" and type(r.result) == "number" then done_n = done_n + 1 end end
ok(done_n == ITEMS, "every item is done once, with its taker recorded: " .. done_n)
local count, ver = bb.get("xp.count")
ok(count == ITEMS and ver == ITEMS, "no CAS increment was lost across processes: " .. tostring(count) .. " v" .. tostring(ver))
local _, stale = bb.put("xp.count", 0, { expect = 1 })
ok(stale == ITEMS, "a write at a version another process overwrote is refused")

-- ---- many processes posting at once: no post is refused --------------------
-- work_add once read the board inside its transaction before writing, and in
-- WAL that upgrade fails at once with "database is locked" when another
-- process committed meanwhile, instead of waiting for the lock (BTEST-38:
-- htn_xproc lost a post under load; 6 posters lost up to 241 of 400).
local POSTS, POSTERS = 300, 4
local go2 = dir .. "/go2"
for k = 1, POSTERS do
  run_child("poster" .. k, string.format([[
bog.store.open()
local bb = require("bb")
local go, out, ready = %q, %q, %q
local r = assert(io.open(ready, "w")); r:close()
while not io.open(go, "r") do os.execute("sleep 0.01") end
local posted, why = 0, nil
for i = 1, %d do
  local okp, err = pcall(bb.add_work, nil, { i = i }, { queue = "post" .. %d })
  if okp then posted = posted + 1 else why = err end
end
-- renamed into place: the parent reads it as soon as it exists
local f = assert(io.open(out .. ".tmp", "w")); f:write(posted, " ", tostring(why)); f:close()
assert(os.rename(out .. ".tmp", out))
]], go2, dir .. "/poster" .. k .. ".out", dir .. "/poster" .. k .. ".ready", POSTS, k))
end
for k = 1, POSTERS do wait_for(dir .. "/poster" .. k .. ".ready", "poster " .. k .. " to start") end
g = assert(io.open(go2, "w")); g:close()
for k = 1, POSTERS do
  local out = dir .. "/poster" .. k .. ".out"
  wait_for(out, "poster " .. k)
  local f = io.open(out); local line = f:read("a"); f:close()
  ok(tonumber(line:match("^%d+")) == POSTS and #bb.work("post" .. k) == POSTS,
    "poster " .. k .. " posted all " .. POSTS .. " items: " .. line)
end

-- ---- a TTL claim outlives the process that made it, then expires ------------
local fin = dir .. "/claimer.fin"
run_child("claimer", string.format([[
bog.store.open()
local bb = require("bb")
assert(bb.claim("shared/report.md", "write", 30, "rewrite intro", "K"))
local d = assert(io.open(%q, "w")); d:write("ok"); d:close()
]], fin))
wait_for(fin, "claimer")
sh("sleep 0.3")  -- let the claimer process exit
local got, held = bb.claim("shared/report.md", "write", 30, nil, "P")
ok(got == nil and held and held:find("K", 1, true) and held:find("rewrite intro", 1, true),
  "another process's TTL claim holds after it exited: " .. tostring(held))
local real = claims.now
claims.now = function() return real() + 31 end
got = bb.claim("shared/report.md", "write", 30, nil, "P")
ok(got ~= nil, "past its TTL the claim expired and P takes it")
claims.now = real
bb.release(got)

sys.rmtree(dir)
io.write(string.format("bb_xproc: %d passed, %d failed\n", passed, failed))
if failed > 0 then os.exit(1) end
