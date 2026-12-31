-- auth_store_threads.lua -- the credential registry is asked through the
-- asking thread's own store (src/lauth.c registry()).
--
-- An agent's turn runs on a worker thread with a store connection of its own.
-- The registry kept one connection for the process, the last one bound: the
-- others asked through it while its owner used it, and after its owner had
-- closed it (a crash, once in some thousands of runs). A worker with another
-- store makes the mix-up visible every time.
local passed, failed = 0, 0
local function ok(c, n) if c then passed = passed + 1 else failed = failed + 1; io.write("FAIL: ", n, "\n") end end

local dir = dofile("tests/scratch_guard.lua").dir("auth-threads")
if not bog.db then bog.store.open() end
local function register(conn, host)
  assert(conn:run("INSERT OR REPLACE INTO providers(name,url,wire,key_slot) VALUES('acme',?,'openai','acme')", { "https://" .. host .. "/v1" }))
end
register(bog.db, "main.test")
local MAIN, OTHER = "https://main.test/v1", "https://other.test/v1"
ok(auth.slot_allowed(MAIN, "acme"), "the main store's host may have the key")
ok(not auth.slot_allowed(OTHER, "acme"), "another host may not")

-- a worker opens a store that registers the slot for another host
local w = worker.spawn([[
  bog.store.open(worker.arg)
  assert(bog.db:run("INSERT OR REPLACE INTO providers(name,url,wire,key_slot) VALUES('acme','https://other.test/v1','openai','acme')"))
  local function both() return tostring(auth.slot_allowed("https://main.test/v1", "acme")) .. " " .. tostring(auth.slot_allowed("https://other.test/v1", "acme")) end
  worker.post(both())
  worker.recv(20000)
  worker.post(both())
  return "done"
]], { arg = dir .. "/other.db" })
ok(worker.recv(w, 30000) == "false true", "the worker is answered from its own store")
ok(auth.slot_allowed(MAIN, "acme") and not auth.slot_allowed(OTHER, "acme"), "the main thread is still answered from the main store")
worker.post(w, "go on")
ok(worker.recv(w, 30000) == "false true", "and the worker from its own")
local fine, res = worker.join(w)
ok(fine and res == "done", "the worker ended (" .. tostring(res) .. ")")
collectgarbage()
for _ = 1, 200 do
  if not (auth.slot_allowed(MAIN, "acme") and not auth.slot_allowed(OTHER, "acme")) then ok(false, "after the worker closed its store"); break end
end
ok(true, "the registry still answers after the worker closed its store")

-- a worker that opened no store is held to the registry all the same
local w2 = worker.spawn([[
  assert(bog.db == nil)
  return tostring(auth.slot_allowed("https://main.test/v1", "acme")) .. " " .. tostring(auth.slot_allowed("https://other.test/v1", "acme"))
]])
local fine2, res2 = worker.join(w2)
ok(fine2 and res2 == "true false", "a worker without a store asks the main one (" .. tostring(res2) .. ")")

-- several at once, opening, asking and closing while the main thread asks
local ws = {}
for i = 1, 6 do
  ws[i] = worker.spawn([[
    local bad = 0
    for _ = 1, 5 do
      bog.store.open()
      for _ = 1, 50 do
        if not auth.slot_allowed("https://main.test/v1", "acme") or auth.slot_allowed("https://other.test/v1", "acme") then bad = bad + 1 end
      end
      bog.db:close(); bog.db = nil
      if not auth.slot_allowed("https://main.test/v1", "acme") or auth.slot_allowed("https://other.test/v1", "acme") then bad = bad + 1 end
    end
    return tostring(bad)
  ]])
end
local wrong, live = 0, true
while live do
  live = false
  for i = 1, #ws do if worker.status(ws[i]) == "running" then live = true end end
  if not auth.slot_allowed(MAIN, "acme") or auth.slot_allowed(OTHER, "acme") then wrong = wrong + 1 end
end
for i = 1, #ws do
  local good, bad = worker.join(ws[i])
  ok(good and bad == "0", "worker " .. i .. " had only right answers (" .. tostring(bad) .. ")")
end
ok(wrong == 0, "and so had the main thread")

io.write(string.format("auth_store_threads: %d passed, %d failed\n", passed, failed))
os.exit(failed == 0 and 0 or 1)
