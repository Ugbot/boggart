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
local json = require("json")
local sc = require("stepcore")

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
  local init = json.decode(sc.host_init(json.encode({ session = session, prompt = prompt })))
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
ok(table.concat(kinds, ",") == "store.get,model.call,model.call,model.call,store.put",
  "turn 1 effect order: " .. table.concat(kinds, ","))
ok(res.reply == "Saved notes/today.txt.", "turn 1 reply is the last assistant text")
ok(res.turns == 1, "turn count 1")
ok(#res.tool_calls == 2 and res.tool_calls[1].name == "write" and res.tool_calls[2].name == "read",
  "write then read ran")
local st = json.decode(bucket["sessions/s1/state.json"] or "null")
ok(type(st) == "table" and st.files["notes/today.txt"] == "hello from the step core",
  "the written file is in the persisted state")
-- the read went through ./ and still found the file: the tool_result holds it
local read_result = st and st.messages[5] and st.messages[5].content[1]
ok(read_result and read_result.type == "tool_result" and read_result.content == "hello from the step core"
  and not read_result.is_error, "read of ./notes/today.txt returned the written content")
ok(#reqs == 3 and reqs[1].tools[1].name == "read" and #reqs[1].messages == 1,
  "the first model request carries the tools and the user prompt")
ok(#reqs[3].messages == 5, "the third request carries both tool rounds")
local all = json.encode(reqs) .. (bucket["sessions/s1/state.json"] or "")
ok(not all:find("api_key", 1, true) and not all:find("x-api-key", 1, true), "no key field anywhere in core output")

-- ---- turn 2 hydrates from the bucket -----------------------------------------
res, kinds = run_turn(bucket, "s1", "what does it say", fixture("turn2.json"))
ok(res.done and #res.errors == 0, "turn 2 finishes cleanly: " .. json.encode(res.errors))
ok(res.turns == 2, "turn 2 continues the stored count")
st = json.decode(bucket["sessions/s1/state.json"])
ok(#st.messages == 10, "turn 2 appended to the stored transcript (" .. #st.messages .. ")")
local r2 = st.messages[9].content[1]
ok(r2.type == "tool_result" and r2.content == "hello from the step core", "turn 2 read sees turn 1's write")

-- ---- failures are reported ---------------------------------------------------
local b2 = {}
res = run_turn(b2, "s2", "x", fixture("turn1.json"), { fail_kind = "model.call" })
ok(res.done and #res.errors == 1 and res.errors[1]:find("model.call failed: injected", 1, true),
  "a failed effect ends the turn with the reason")
ok(b2["sessions/s2/state.json"] == nil, "a failed turn persists nothing")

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

local b5 = { ["sessions/s5/state.json"] = json.encode({ version = 1, session = "other", turns = 3 }) }
res = run_turn(b5, "s5", "x", fixture("turn2.json"))
ok(res.done and res.errors[1] and res.errors[1]:find("not a version", 1, true), "another session's state is refused")

-- a completion for an effect nobody is waiting on
assert(json.decode(sc.host_init(json.encode({ session = "s6", prompt = "p" }))).ok)
local r = json.decode(sc.host_step("[]"))
r = json.decode(sc.host_step(json.encode({ { id = 9999, ok = true } })))
ok(r.errors[1] and r.errors[1]:find("unknown effect", 1, true), "an unknown completion id is reported")

io.write(("stepcore: %d passed, %d failed\n"):format(passed, failed))
os.exit(failed == 0 and 0 or 1)
