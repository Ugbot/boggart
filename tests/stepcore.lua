-- tests/stepcore.lua -- the step core (lua/stepcore.lua, BBONE-192) driven
-- natively through the same JSON-string entry points the WASM module exports
-- (host_init / host_step), with a fake host in Lua:
--
--   * a turn issues store.get, model.call per round, store.put, in that order,
--     and runs the model's write and read against the session's files
--   * a second turn of the same session hydrates from what the first stored
--   * completions for unknown effects, a failed effect, a path outside the
--     workspace, a missing file, a runaway tool loop, a bad session id and a
--     stored state for another session are each reported, not swallowed
--   * nothing in the state or the requests carries a key: the host owns those
--   * the stored state is a SQLite image (base64 on the effect), and a turn
--     that fails leaves neither the bucket nor the core's copy changed
--   * file bodies are blobs named by their hash: fetched on first read, put
--     once, shared by a fork, checked on the way in
--   * a host's base lies under the session's files: read through, never stored,
--     and the turn's result lists what the session wrote over it
--   * a call to a tool the host declared is an effect; one the host suspends
--     is persisted, survives the core, and is resumed from its results
local json = require("json")
local b64 = require("b64")
local sc = require("stepcore")

-- What a stored session holds, read back the way any SQLite reader would.
local function state_of(bucket, session)
  local body = bucket["sessions/" .. session .. "/state.db"]
  if not body then return nil end
  local conn = assert(db.deserialize(assert(b64.decode(body))))
  local st = { files = {}, messages = {} }
  for _, r in ipairs(conn:query("SELECT key, value FROM meta")) do st[r.key] = r.value end
  for _, r in ipairs(conn:query("SELECT path, sha FROM files")) do
    st.files[r.path] = b64.decode(bucket["blobs/" .. r.sha] or "")
  end
  st.waiting = {}
  for _, r in ipairs(conn:query("SELECT key, name, content FROM calls ORDER BY ix")) do
    st.waiting[#st.waiting + 1] = r
  end
  for _, r in ipairs(conn:query("SELECT role, content FROM messages ORDER BY seq")) do
    st.messages[#st.messages + 1] = { role = r.role, content = json.decode(r.content) }
  end
  conn:close()
  return st
end

local passed, failed = 0, 0
local function ok(c, n)
  if c then passed = passed + 1 else failed = failed + 1; io.write("FAIL: ", n, "\n") end
end

local function fixture(name)
  local f = assert(io.open("tests/fixtures/stepcore/" .. name, "rb"))
  local s = f:read("a"); f:close()
  return json.decode(s)
end

-- A fake host: a table for a bucket, recorded replies for the model. Returns
-- the final result, the effect kinds in order, and the model requests seen.
local function run_turn(bucket, session, prompt, replies, opts)
  opts = opts or {}
  local init = json.decode(sc.host_init(json.encode({ session = session, prompt = prompt,
    parent = opts.parent, tools = opts.tools, results = opts.results, base = opts.base and true or nil })))
  if not init.ok then return { errors = { init.error } }, {}, {} end
  local kinds, requests, ix = {}, {}, 0
  local comps = json.array
  local res
  for _ = 1, 100 do
    res = json.decode(sc.host_step(json.encode(comps)))
    if res.done then break end
    comps = {}
    for _, eff in ipairs(res.pending) do
      kinds[#kinds + 1] = eff.kind
      local c = { id = eff.id, ok = true }
      if opts.fail_kind == eff.kind then
        c.ok, c.error = false, "injected"
      elseif opts.suspend_kind == eff.kind then
        c.suspended = true
      elseif eff.kind == "tool.call" then
        opts.calls = opts.calls or {}
        opts.calls[#opts.calls + 1] = eff
        for k, v in pairs(opts.answers and opts.answers[eff.name] or { suspended = true }) do c[k] = v end
      elseif eff.kind == "file.read" then
        local body = opts.base[eff.path]
        if type(body) == "table" then for k, v in pairs(body) do c[k] = v end
        else c.value = body and b64.encode(body) end
      elseif eff.kind == "store.get" then
        c.value = bucket[eff.key]
      elseif eff.kind == "store.put" then
        bucket[eff.key] = eff.body; c.value = true
      elseif eff.kind == "model.call" then
        requests[#requests + 1] = eff.request
        ix = ix + 1
        c.value = replies[ix] or { content = { { type = "text", text = "out of replies" } }, stop_reason = "end_turn" }
      end
      comps[#comps + 1] = c
    end
  end
  return res, kinds, requests
end

-- ---- one turn: a write and a read, then persist ------------------------------
local bucket = {}
local res, kinds, reqs = run_turn(bucket, "s1", "write a note", fixture("turn1.json"))
ok(res.done == true, "turn 1 finishes")
ok(#res.errors == 0, "turn 1 has no errors: " .. json.encode(res.errors))
ok(table.concat(kinds, ",") == "store.get,model.call,model.call,model.call,store.put,store.put",
  "turn 1 effect order: " .. table.concat(kinds, ","))
ok(res.reply == "Saved notes/today.txt.", "turn 1 reply is the last assistant text")
ok(res.turns == 1, "turn count 1")
ok(#res.tool_calls == 2 and res.tool_calls[1].name == "write" and res.tool_calls[2].name == "read",
  "write then read ran")
local st = state_of(bucket, "s1")
ok(type(st) == "table" and st.files["notes/today.txt"] == "hello from the step core",
  "the written file is in the persisted state")
ok(st and st.version == "3" and st.session == "s1" and st.turns == "1", "the image carries version, session and turns")
local raw = assert(b64.decode(bucket["sessions/s1/state.db"]))
ok(raw:sub(1, 16) == "SQLite format 3\0", "the stored body is a SQLite database image")
-- the read went through ./ and still found the file: the tool_result holds it
local read_result = st and st.messages[5] and st.messages[5].content[1]
ok(read_result and read_result.type == "tool_result" and read_result.content == "hello from the step core"
  and not read_result.is_error, "read of ./notes/today.txt returned the written content")
ok(#reqs == 3 and reqs[1].tools[1].name == "read" and #reqs[1].messages == 1,
  "the first model request carries the tools and the user prompt")
ok(#reqs[3].messages == 5, "the third request carries both tool rounds")
local all = json.encode(reqs) .. raw
ok(not all:find("api_key", 1, true) and not all:find("x-api-key", 1, true), "no key field anywhere in core output")

-- ---- turn 2 hydrates from the bucket -----------------------------------------
res, kinds = run_turn(bucket, "s1", "what does it say", fixture("turn2.json"))
ok(res.done and #res.errors == 0, "turn 2 finishes cleanly: " .. json.encode(res.errors))
ok(res.turns == 2, "turn 2 continues the stored count")
ok(table.concat(kinds, ",") == "store.get,model.call,store.get,model.call,store.put",
  "turn 2 fetches the file's blob when it is read and puts back only the image: " .. table.concat(kinds, ","))
st = state_of(bucket, "s1")
ok(#st.messages == 10, "turn 2 appended to the stored transcript (" .. #st.messages .. ")")
local r2 = st.messages[9].content[1]
ok(r2.type == "tool_result" and r2.content == "hello from the step core", "turn 2 read sees turn 1's write")

-- ---- failures are reported ---------------------------------------------------
local b2 = {}
res = run_turn(b2, "s2", "x", fixture("turn1.json"), { fail_kind = "model.call" })
ok(res.done and #res.errors == 1 and res.errors[1]:find("model.call failed: injected", 1, true),
  "a failed effect ends the turn with the reason")
ok(b2["sessions/s2/state.db"] == nil, "a failed turn persists nothing")

-- a turn that fails after its first round rolls back in the core as well:
-- the next turn on the same core sees only the turns that finished
do
  local c = sc.new({ session = "s2b" })
  local function drive(prompt, replies)
    c:submit(prompt)
    local ix, comps, r = 0, {}, nil
    for _ = 1, 50 do
      r = c:step(comps)
      if r.done then break end
      comps = {}
      for _, eff in ipairs(r.pending) do
        local cpl = { id = eff.id, ok = true }
        if eff.kind == "model.call" then
          ix = ix + 1
          if replies[ix] then cpl.value = replies[ix] else cpl.ok, cpl.error = false, "gone" end
        elseif eff.kind == "store.put" then cpl.value = true end
        comps[#comps + 1] = cpl
      end
    end
    return r
  end
  local r1 = drive("write", { fixture("turn1.json")[1] })   -- a write, then the model is gone
  ok(#r1.errors == 1 and r1.errors[1]:find("gone", 1, true), "the half turn fails")
  local rows = c.state.conn:query("SELECT count(*) AS n FROM files")[1].n
  ok(rows == 0 and #c.state.messages == 0, "its write and its messages were rolled back (" .. rows .. ")")
end

res = run_turn({}, "s3", "x", {
  { stop_reason = "tool_use", content = {
    { type = "tool_use", id = "a", name = "read", input = { path = "../etc/passwd" } },
    { type = "tool_use", id = "b", name = "read", input = { path = "missing.txt" } },
    { type = "tool_use", id = "c", name = "rm", input = { path = "x" } } } },
  { stop_reason = "end_turn", content = { { type = "text", text = "ok" } } } })
ok(res.done and #res.errors == 0, "tool errors go back to the model, not to the host")
ok(#res.tool_calls == 3 and res.tool_calls[1].is_error and res.tool_calls[2].is_error and res.tool_calls[3].is_error,
  "escape, missing file and unknown tool are all tool errors")

local loop = {}
for i = 1, sc.MAX_ROUNDS + 1 do
  loop[i] = { stop_reason = "tool_use", content = { { type = "tool_use", id = "t" .. i, name = "read", input = { path = "x" } } } }
end
res = run_turn({}, "s4", "x", loop)
ok(res.done and res.errors[1] and res.errors[1]:find("exceeded", 1, true), "a runaway tool loop is stopped")

local bad = json.decode(sc.host_init(json.encode({ session = "../x", prompt = "p" })))
ok(bad.ok == false and bad.error:find("plain id", 1, true), "a session id with a path in it is refused")
bad = json.decode(sc.host_init("not json"))
ok(bad.ok == false, "a malformed config is refused")

-- another session's image, and a version 1 JSON document, are both refused
local other = {}
run_turn(other, "other", "write a note", fixture("turn1.json"))
local b5 = { ["sessions/s5/state.db"] = other["sessions/other/state.db"] }
res = run_turn(b5, "s5", "x", fixture("turn2.json"))
ok(res.done and res.errors[1] and res.errors[1]:find("not a version", 1, true), "another session's state is refused")
-- a fork names its parent: the parent's image is adopted and rebound to the child
local bf = {}
for k, v in pairs(other) do bf[k] = v end
bf["sessions/fk/state.db"] = other["sessions/other/state.db"]
res = run_turn(bf, "fk", "x", fixture("turn2.json"), { parent = "other" })
ok(res.done and #res.errors == 0, "a fork adopts its parent's image: " .. tostring(res.errors and res.errors[1]))
local fst = state_of(bf, "fk")
ok(fst and fst.session == "fk", "the adopted image now names the fork")
ok(fst and #fst.messages > #(state_of(other, "other").messages), "the fork keeps the parent's transcript and adds its turn")
-- naming a parent does not let any other session's image in
bf = { ["sessions/fk2/state.db"] = other["sessions/other/state.db"] }
res = run_turn(bf, "fk2", "x", fixture("turn2.json"), { parent = "someone-else" })
ok(res.done and res.errors[1] and res.errors[1]:find("not a version", 1, true), "an image from a session other than the named parent is refused")
bad = json.decode(sc.host_init(json.encode({ session = "s", parent = "../p", prompt = "p" })))
ok(bad.ok == false and bad.error:find("parent", 1, true), "a parent id with a path in it is refused")
b5 = { ["sessions/s5/state.db"] = b64.encode(json.encode({ version = 1, session = "s5", turns = 3 })) }
res = run_turn(b5, "s5", "x", fixture("turn2.json"))
ok(res.done and res.errors[1] and res.errors[1]:find("not a SQLite image", 1, true),
  "a stored body that is not a database is refused: " .. tostring(res.errors[1]))

-- a completion for an effect nobody is waiting on
assert(json.decode(sc.host_init(json.encode({ session = "s6", prompt = "p" }))).ok)
local r = json.decode(sc.host_step("[]"))
r = json.decode(sc.host_step(json.encode({ { id = 9999, ok = true } })))
ok(r.errors[1] and r.errors[1]:find("unknown effect", 1, true), "an unknown completion id is reported")

-- ---- file bodies are blobs ----------------------------------------------------
local hash = require("hash_c")
local function use(...)
  local content = {}
  for i, c in ipairs({ ... }) do
    content[i] = { type = "tool_use", id = c.id or ("u" .. i), name = c[1], input = c[2] or {} }
  end
  return { stop_reason = "tool_use", content = content }
end
local function say(t) return { stop_reason = "end_turn", content = { { type = "text", text = t } } } end
local function nblobs(b)
  local n = 0
  for k in pairs(b) do if k:match("^blobs/") then n = n + 1 end end
  return n
end
do
  local b = {}
  local two = use({ "write", { path = "a.txt", content = "same" } }, { "write", { path = "b.txt", content = "same" } },
    { "write", { path = "c.txt", content = "draft" } })
  res = run_turn(b, "bl", "x", { two, use({ "write", { path = "c.txt", content = "final" } }), say("ok") })
  ok(res.done and #res.errors == 0, "blob turn: " .. json.encode(res.errors))
  ok(nblobs(b) == 2, "equal files share a blob and an overwritten draft is not stored (" .. nblobs(b) .. ")")
  local key = "blobs/" .. hash.sha256("same")
  ok(b[key] and b64.decode(b[key]) == "same", "a blob is the file's bytes under their SHA-256")
  b["sessions/bl2/state.db"] = b["sessions/bl/state.db"]
  res, kinds = run_turn(b, "bl2", "x", { use({ "read", { path = "a.txt" } }), say("ok") }, { parent = "bl" })
  ok(nblobs(b) == 2 and table.concat(kinds, ",") == "store.get,model.call,store.get,model.call,store.put",
    "a fork reads its parent's blobs and copies none")
  -- a fork made from a fork that has not run yet still holds the first
  -- session's image, so a host names the whole line
  b["sessions/bl3/state.db"] = b["sessions/bl/state.db"]
  res = run_turn(b, "bl3", "x", { say("ok") }, { parent = { "never-ran", "bl" } })
  ok(res.done and #res.errors == 0, "a fork of an unrun fork adopts the grandparent's image: " .. json.encode(res.errors))

  local before = b["sessions/bl/state.db"]
  b[key] = b64.encode("tampered")
  res = run_turn(b, "bl", "x", { use({ "read", { path = "a.txt" } }), say("ok") })
  ok(res.errors[1] and res.errors[1]:find("does not match its hash", 1, true), "a blob with other bytes fails the turn")
  b[key] = nil
  res = run_turn(b, "bl", "x", { use({ "read", { path = "a.txt" } }), say("ok") })
  ok(res.errors[1] and res.errors[1]:find("is missing", 1, true), "a lost blob fails the turn, it is not 'no such file'")
  ok(b["sessions/bl/state.db"] == before, "neither changed the stored session")
end

-- ---- a base under the session's files -------------------------------------------
do
  local b, base = {}, { ["src/a.lua"] = "local x = 1\nlocal y = 1\n", ["bin"] = "\xff\xfe", ["aa"] = "aaa",
    ["gone"] = { ok = false, error = "HTTP 502" }, ["odd"] = { value = "not base64!" } }
  local function results(session, ix)
    local out = {}
    for i, c in ipairs(state_of(b, session).messages[ix].content) do out[i] = c.content end
    return out
  end
  res, kinds = run_turn(b, "ba", "x", { use({ "read", { path = "./src/a.lua" } }, { "read", { path = "none" } },
    { "read", { path = "bin" } }, { "read", { path = "gone" } },
    { "edit", { path = "src/a.lua", old = "local x = 1", new = "local x = 2" } },
    { "edit", { path = "src/a.lua", old = "= 1\n", new = "= 3\n" } }, { "read", { path = "src/a.lua" } },
    { "write", { path = "new.txt", content = "" } }), say("ok") }, { base = base })
  ok(#res.errors == 0, "a turn over a base: " .. json.encode(res.errors))
  local got = results("ba", 3)
  ok(got[1] == base["src/a.lua"] and got[2] == "no such file: none", "a file of the base is read, one it lacks is not there")
  ok(got[3]:find("not a UTF-8", 1, true) and got[4] == "cannot read gone: HTTP 502", "a binary file and a base that fails are said plainly")
  ok(got[7] == "local x = 2\nlocal y = 3\n", "an edit is made on the base's text, the next one on the result: " .. got[7])
  ok(#res.files == 2 and res.files[1].path == "new.txt" and res.files[1].size == 0 and res.files[2].path == "src/a.lua"
    and res.files[2].sha == hash.sha256(got[7]) and nblobs(b) == 2, "only what was written is stored and listed")
  res, kinds = run_turn(b, "ba", "x", { use({ "read", { path = "src/a.lua" } }), say("ok") }, { base = base })
  ok(table.concat(kinds, ",") == "store.get,model.call,store.get,model.call,store.put" and results("ba", 7)[1] == got[7],
    "a later turn reads its own copy, not the base's")
  ok(#res.files == 2, "and still lists every file of the session")

  res = run_turn(b, "be", "x", { use({ "edit", { path = "src/a.lua", old = "zzz", new = "" } },
    { "edit", { path = "src/a.lua", old = "= 1", new = "" } }, { "edit", { path = "aa", old = "aa", new = "b" } },
    { "edit", { path = "aa", old = "", new = "b" } }, { "edit", { path = "aa", old = "aaa" } },
    { "edit", { path = "../aa", old = "a", new = "b" } }, { "edit", { path = "none", old = "a", new = "b" } }), say("ok") }, { base = base })
  got = results("be", 3)
  ok(got[1] == "`old` not found in src/a.lua" and got[2]:find("more than once", 1, true) and got[3]:find("more than once", 1, true),
    "an edit whose text is absent or not unique is refused")
  ok(got[4]:find("non-empty", 1, true) and got[5]:find("`new` must", 1, true) and got[6]:find("escapes", 1, true)
    and got[7] == "no such file: none", "and one with bad input")
  ok(res.files and next(res.files) == nil, "refused edits change nothing")

  res = run_turn(b, "bo", "x", { use({ "read", { path = "odd" } }), say("ok") }, { base = base })
  ok(res.errors[1] and res.errors[1]:find("no base64", 1, true) and res.files == nil, "a host that sends no base64 fails the turn")
  res = run_turn(b, "bs", "x", { use({ "read", { path = "aa" } }), say("ok") }, { base = base, suspend_kind = "file.read" })
  ok(res.errors[1] and res.errors[1]:find("cannot be suspended", 1, true), "reading the base cannot be suspended")
  res, kinds = run_turn(b, "bn", "x", { use({ "read", { path = "aa" } }), say("ok") })
  ok(results("bn", 3)[1] == "no such file: aa" and not table.concat(kinds, ","):find("file.read", 1, true),
    "without a base the host is not asked")
end

-- A failed put of the image leaves the core on what was stored, not ahead of it.
do
  local c = sc.new({ session = "pf" })
  c:submit("p")
  local r = c:step({})
  r = c:step({ { id = r.pending[1].id, ok = true } })
  r = c:step({ { id = r.pending[1].id, ok = true, value = say("hi") } })
  ok(r.pending[1].kind == "store.put", "the turn reaches its put")
  r = c:step({ { id = r.pending[1].id, ok = false, error = "conflict" } })
  ok(r.done and #r.errors == 1 and r.errors[1]:find("conflict", 1, true) and c.state == nil and not r.reply,
    "a turn whose put failed gives no reply and drops the unsaved copy")
end

-- A version 2 image, which kept bodies in the files table, is taken over.
do
  local conn = assert(db.deserialize(""))
  assert(conn:exec([[
    CREATE TABLE meta(key TEXT PRIMARY KEY, value TEXT NOT NULL);
    CREATE TABLE messages(seq INTEGER PRIMARY KEY, role TEXT NOT NULL, content TEXT NOT NULL);
    CREATE TABLE files(path TEXT PRIMARY KEY, body TEXT NOT NULL);
    INSERT INTO meta VALUES ('version', '2'), ('session', 'old'), ('turns', '4');
    INSERT INTO files VALUES ('n.txt', 'kept');]]))
  local b = { ["sessions/old/state.db"] = b64.encode(assert(conn:serialize())) }
  conn:close()
  res = run_turn(b, "old", "x", { use({ "read", { path = "n.txt" } }), say("ok") })
  st = state_of(b, "old")
  ok(#res.errors == 0 and res.turns == 5 and st.version == "3" and st.files["n.txt"] == "kept"
    and st.messages[3].content[1].content == "kept", "a version 2 image keeps its files and turn count: " .. json.encode(res.errors))
end

-- ---- host-declared tools -------------------------------------------------------
local TOOLS = {
  { name = "run", description = "Run a command.", input_schema = { type = "object",
    properties = { cmd = { type = "string" } }, required = json.array } },
  { name = "approve", input_schema = { type = "object", properties = { what = { type = "string" } } } },
}
do -- answered at once: the call is an effect and the result goes to the model
  local o = { tools = TOOLS, answers = { run = { ok = true, value = { code = 0 } }, approve = { ok = false, error = "denied" } } }
  res, kinds, reqs = run_turn({}, "ht", "x",
    { use({ "run", { cmd = "make" } }, { "approve", { what = "ship" } }), say("done") }, o)
  ok(res.done and #res.errors == 0 and res.reply == "done" and #res.suspended == 0, "awaited host tools finish the turn")
  ok(table.concat(kinds, ",") == "store.get,model.call,tool.call,tool.call,model.call,store.put",
    "each host tool call is an effect: " .. table.concat(kinds, ","))
  ok(o.calls[1].name == "run" and o.calls[1].input.cmd == "make" and o.calls[1].tool_use_id == "u1"
    and o.calls[1].key ~= o.calls[2].key, "the effect carries the tool, its input and a key of its own")
  local names = {}
  for i, t in ipairs(reqs[1].tools) do names[i] = t.name end
  ok(table.concat(names, ",") == "read,write,edit,run,approve", "the model is shown the host's tools: " .. table.concat(names, ","))
  ok(reqs[1].tools[4].name == "run" and reqs[1].tools[4].input_schema.required == nil, "an empty required list is left out, not sent as an object")
  local r = reqs[2].messages[3].content
  ok(r[1].content == '{"code":0}' and not r[1].is_error, "a structured result reaches the model as JSON text")
  ok(r[2].content == "denied" and r[2].is_error, "a failed host tool is a tool error, not a failed turn")
  -- the same turn run again names its calls the same way, so a host that did
  -- the work before the first run was lost can answer from its record
  local o2 = { tools = TOOLS, answers = o.answers }
  run_turn({}, "ht", "x", { use({ "run", { cmd = "make" } }, { "approve", { what = "sell" } }), say("done") }, o2)
  ok(o2.calls[1].key == o.calls[1].key, "a rerun call keeps its key")
  ok(o2.calls[2].key ~= o.calls[2].key, "another call at the same place under the same id does not")
end

do -- suspended: persisted, refused a prompt, resumed in pieces by later cores
  local b = {}
  local first = use({ "write", { path = "w.txt", content = "before" } }, { "run", { cmd = "make" } },
    { "approve", { what = "ship" } })
  local o = { tools = TOOLS }
  res, kinds = run_turn(b, "su", "build it", { first }, o)
  ok(res.done and #res.errors == 0 and #res.suspended == 2 and res.reply == nil, "a suspended call ends the invocation, cleanly")
  ok(table.concat(kinds, ",") == "store.get,model.call,tool.call,tool.call,store.put,store.put",
    "both calls are made and no further model call: " .. table.concat(kinds, ","))
  local run, app = res.suspended[1], res.suspended[2]
  ok(run.name == "run" and run.input.cmd == "make" and run.key == o.calls[1].key and app.name == "approve",
    "the host is told which calls wait, under the keys it was given")
  st = state_of(b, "su")
  ok(#st.waiting == 3 and st.waiting[1].content and not st.waiting[2].content and st.turns == "0",
    "the stored session holds the answered and the unanswered calls and counts no turn")
  ok(st.files["w.txt"] == "before", "what the turn wrote before it was suspended is stored")

  local held = b["sessions/su/state.db"]
  res, kinds, reqs = run_turn(b, "su", "hello?", { say("no") }, { tools = TOOLS })
  ok(res.errors[1] and res.errors[1]:find("waits on 2 tool call", 1, true) and #reqs == 0 and b["sessions/su/state.db"] == held,
    "a waiting session refuses a prompt")
  res = run_turn(b, "su", nil, {}, { tools = TOOLS, results = { { key = "nope", ok = true } } })
  ok(res.errors[1] and res.errors[1]:find("not waiting on tool call nope", 1, true), "a result for another call is refused")

  -- fork it while it waits: the same answers serve both
  b["sessions/su2/state.db"] = held

  res, kinds, reqs = run_turn(b, "su", nil, {}, { tools = TOOLS, results = { { key = app.key, ok = false, error = "denied" } } })
  ok(res.done and #res.errors == 0 and #reqs == 0 and #res.suspended == 1 and res.suspended[1].key == run.key,
    "one of two results is kept and the session still waits on the other")
  res = run_turn(b, "su", nil, {}, { tools = TOOLS, results = json.array })
  ok(#res.errors == 0 and #res.suspended == 1, "no results asks what is still waited on")

  -- a model that fails on resume does not eat the result
  held = b["sessions/su/state.db"]
  local rest = { { key = app.key, ok = true, value = "second delivery" }, { key = run.key, ok = true, value = "12 passed" } }
  res = run_turn(b, "su", nil, {}, { tools = TOOLS, results = rest, fail_kind = "model.call" })
  ok(#res.errors == 1 and b["sessions/su/state.db"] == held, "a failed resume leaves the session waiting as it was")

  res, kinds, reqs = run_turn(b, "su", nil, { use({ "read", { path = "w.txt" } }), say("built") }, { tools = TOOLS, results = rest })
  ok(res.done and #res.errors == 0 and res.reply == "built" and res.turns == 1 and #res.suspended == 0,
    "the last result carries the turn to its end: " .. json.encode(res.errors))
  local r = reqs[1].messages[3]
  ok(#reqs[1].messages == 3 and r.role == "user" and #r.content == 3 and r.content[1].tool_use_id == "u1"
    and r.content[2].tool_use_id == "u2" and r.content[2].content == "12 passed" and not r.content[2].is_error
    and r.content[3].content == "denied" and r.content[3].is_error,
    "the results follow their calls in one message, in order, first delivery kept")
  ok(#res.tool_calls == 4, "every answered call is reported once (" .. #res.tool_calls .. ")")
  ok(#state_of(b, "su").waiting == 0, "nothing is left waiting")
  res = run_turn(b, "su", nil, {}, { tools = TOOLS, results = rest })
  ok(res.errors[1] and res.errors[1]:find("not waiting on any", 1, true), "results for a finished turn are refused")

  res = run_turn(b, "su2", nil, { say("forked") }, { tools = TOOLS, parent = "su", results = rest })
  ok(#res.errors == 0 and res.reply == "forked" and #state_of(b, "su").messages == 6 and #state_of(b, "su2").messages == 4,
    "a fork of a suspended session resumes on its own: " .. json.encode(res.errors))
end

do -- a resumed turn may suspend again, each resume with its own round budget
  local b = {}
  res = run_turn(b, "ag", "go", { use({ "run", { cmd = "0" }, id = "call_0" }) }, { tools = TOOLS })
  local seen, clean = {}, true
  for i = 1, sc.MAX_ROUNDS + 1 do
    local key = res.suspended[1] and res.suspended[1].key
    if not key or seen[key] then clean = false; break end
    seen[key] = true
    res = run_turn(b, "ag", nil, { use({ "run", { cmd = "0" }, id = "call_0" }) },
      { tools = TOOLS, results = { { key = key, ok = true, value = tostring(i) } } })
    clean = clean and #res.errors == 0
  end
  ok(clean, "a session suspends as often as it needs, with a new key each time: " .. json.encode(res.errors))
end

res = run_turn({}, "sk", "x", { say("ok") }, { suspend_kind = "store.get" })
ok(res.errors[1] and res.errors[1]:find("cannot be suspended", 1, true), "only a tool call can be suspended")

for _, case in ipairs({
  { { { name = "read", input_schema = { type = "object" } } }, "core's own", "a host tool named like a core one" },
  { { TOOLS[1], TOOLS[1] }, "twice", "a tool declared twice" },
  { { { name = "a b", input_schema = { type = "object" } } }, "needs a name", "a bad tool name" },
  { { { name = "x" } }, "input_schema", "a tool with no schema" },
  { { name = "x" }, "must be an array", "tools that are not an array" },
}) do
  bad = json.decode(sc.host_init(json.encode({ session = "s", prompt = "p", tools = case[1] })))
  ok(bad.ok == false and bad.error:find(case[2], 1, true), case[3] .. " is refused: " .. tostring(bad.error))
end
bad = json.decode(sc.host_init(json.encode({ session = "s", prompt = "p", results = json.array })))
ok(bad.ok == false and bad.error:find("not both", 1, true), "a prompt together with results is refused")

io.write(("stepcore: %d passed, %d failed\n"):format(passed, failed))
os.exit(failed == 0 and 0 or 1)
