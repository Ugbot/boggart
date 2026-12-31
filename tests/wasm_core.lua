-- tests/wasm_core.lua -- the step core built to WASM (boggart-core.wasm,
-- cmake/WasmCore.cmake, BBONE-192) run by the node host
-- (tools/wasm/node_host.mjs) against recorded model replies:
--
--   * turn 1 writes and reads a file through the model's tool calls and
--     persists the session to the host's bucket directory
--   * turn 2, a fresh node process and a fresh module instance, resumes that
--     session from the bucket and reads what turn 1 wrote
--   * the bucket holds the session as a SQLite database file, written by the
--     SQLite inside the module and readable by the native one
--   * file bodies are the bucket's blobs, named by the hash the module computes
--   * a call to a host-declared tool suspends the session, and a fresh process
--     given its result finishes the turn
--   * a session id the core refuses fails the host with the reason
--
-- Skips (77) when this build has no WASM core (no wasm clang or WASI sysroot;
-- BOGGART_WASM=ON makes that a configure error instead) or no node.
local json = require("json")

local core = os.getenv("BOGGART_WASM_CORE") or ""
local node = os.getenv("BOGGART_TEST_NODE") or ""
local function exists(p) local f = p ~= "" and io.open(p, "rb"); if f then f:close() end; return f and true or false end
if not exists(core) or not exists(node) then
  io.write("wasm_core: skipped (needs the WASM step core and node; core=", core == "" and "none" or core,
    ", node=", node == "" and "none" or node, ")\n")
  os.exit(77)
end

local passed, failed = 0, 0
local function ok(c, n)
  if c then passed = passed + 1 else failed = failed + 1; io.write("FAIL: ", n, "\n") end
end

local home = os.getenv("HOME") or "."
local bucket = home .. "/wasm-bucket-" .. tostring(os.time()) .. "-" .. tostring(math.random(1, 1e9))

local function host(session, prompt, replies, more)
  local cmd = string.format("%q --no-warnings tools/wasm/node_host.mjs --core %q --bucket %q --session %q --replies %q %s 2>&1",
    node, core, bucket, session, replies, more or "")
  if prompt then cmd = cmd:gsub(" 2>&1$", function() return string.format(" --prompt %q 2>&1", prompt) end) end
  local p = assert(io.popen(cmd))
  local out = p:read("a")
  local _, _, code = p:close()
  local line = out:match("(%b{})%s*$")
  local okd, res = pcall(json.decode, line or "")
  return okd and res or nil, code, out
end

local res, code, out = host("w1", "write a note", "tests/fixtures/stepcore/turn1.json")
ok(code == 0 and res, "turn 1 host exits 0: " .. out)
if res then
  ok(#res.errors == 0, "turn 1 has no errors")
  ok(res.reply == "Saved notes/today.txt.", "turn 1 reply")
  ok(res.turns == 1, "turn 1 count")
  ok(table.concat(res.host.effects, ",") == "store.get,model.call,model.call,model.call,store.put,store.put",
    "turn 1 effects: " .. table.concat(res.host.effects, ","))
end
-- The stored session, opened as the database file it is.
local function state_of(session)
  local path = bucket .. "/sessions/" .. session .. "/state.db"
  local f = io.open(path, "rb")
  if not f then return nil end
  f:close()
  local conn = assert(db.open(path))
  local st = { files = {}, messages = {} }
  for _, r in ipairs(conn:query("SELECT key, value FROM meta")) do st[r.key] = r.value end
  for _, r in ipairs(conn:query("SELECT path, sha FROM files")) do
    local bf = io.open(bucket .. "/blobs/" .. r.sha, "rb")
    if bf then st.files[r.path] = bf:read("a"); bf:close() end
  end
  for _, r in ipairs(conn:query("SELECT role, content FROM messages ORDER BY seq")) do
    st.messages[#st.messages + 1] = { role = r.role, content = json.decode(r.content) }
  end
  conn:close()
  return st
end
local st = state_of("w1")
ok(st and st.files["notes/today.txt"] == "hello from the step core", "the bucket's database names the written file's blob")
ok(io.open(bucket .. "/blobs/" .. require("hash_c").sha256("hello from the step core")) ~= nil,
  "the module and the native binary hash a file alike")
ok(st and st.version == "3" and st.turns == "1", "and the session's version and turn count")

res, code, out = host("w1", "what does it say", "tests/fixtures/stepcore/turn2.json")
ok(code == 0 and res, "turn 2 host exits 0: " .. out)
if res then
  ok(res.turns == 2, "turn 2 resumed the stored session")
  ok(res.reply == "It says hello.", "turn 2 reply")
end
st = state_of("w1")
local r2 = st and st.messages[9] and st.messages[9].content[1]
ok(r2 and r2.content == "hello from the step core", "turn 2's read saw turn 1's write")

-- suspend in one process, resume in another
local dir = "tests/fixtures/stepcore/"
res, code, out = host("w2", "run the tests", dir .. "suspend1.json", "--tools " .. dir .. "tools.json")
ok(code == 0 and res and #res.suspended == 1 and res.suspended[1].name == "run_tests" and res.host.model_calls == 1,
  "a host tool's call suspends the session: " .. out)
if res and res.suspended[1] then
  local path = bucket .. "/results.json"
  local f = assert(io.open(path, "wb"))
  f:write(json.encode({ { key = res.suspended[1].key, ok = true, value = "12 passed" } })); f:close()
  res, code, out = host("w2", nil, dir .. "suspend2.json",
    string.format("--tools %s --results %q", dir .. "tools.json", path))
  ok(code == 0 and res and res.reply == "All 12 tests passed." and res.turns == 1 and #res.suspended == 0,
    "a fresh process given the result finishes the turn: " .. out)
  st = state_of("w2")
  ok(st and #st.messages == 4 and st.messages[3].content[1].content == "12 passed"
    and st.messages[3].content[1].tool_use_id == "tu_run", "the result answers the call it was suspended on")
end

-- a base under the session: read from the host, edited, and only the change kept
local base = bucket .. "-base"
os.execute(string.format("mkdir -p %q", base .. "/src"))
do
  local f = assert(io.open(base .. "/src/greet.txt", "wb")); f:write("hello, world\n"); f:close()
end
res, code, out = host("w3", "change the greeting", dir .. "base1.json", string.format("--base %q", base))
ok(code == 0 and res and res.reply == "Changed the greeting."
  and table.concat(res.host.effects, ",") == "store.get,model.call,file.read,model.call,file.read,model.call,store.put,store.put",
  "a file of the base is read from the host: " .. out)
ok(res and type(res.files) == "table" and #res.files == 1 and res.files[1].path == "src/greet.txt" and res.files[1].size == 20
  and res.files[1].sha == require("hash_c").sha256("good morning, world\n"), "the result lists what the session changed")
st = state_of("w3")
ok(st and st.files["src/greet.txt"] == "good morning, world\n" and st.messages[3].content[1].content == "hello, world\n",
  "the edit is stored and the model saw the base's text")
-- a link in the base that leads out of it is an error the model sees
os.execute(string.format("mv %q %q && ln -s %q %q", base .. "/src/greet.txt", bucket .. "/out.txt", bucket .. "/out.txt", base .. "/src/greet.txt"))
res, code, out = host("w4", "change the greeting", dir .. "base1.json", string.format("--base %q", base))
st = state_of("w4")
ok(code == 0 and st and st.messages[3].content[1].content:find("escapes the bucket", 1, true) and #res.files == 0,
  "a link out of the base is not followed: " .. out)
os.execute(string.format("rm -rf %q", base))

res, code = host("../escape", "x", "tests/fixtures/stepcore/turn1.json")
ok(code ~= 0 and res and res.errors[1] and res.errors[1]:find("plain id", 1, true),
  "a refused session id fails the host with the reason")

os.execute(string.format("rm -rf %q", bucket))
io.write(("wasm_core: %d passed, %d failed\n"):format(passed, failed))
os.exit(failed == 0 and 0 or 1)
