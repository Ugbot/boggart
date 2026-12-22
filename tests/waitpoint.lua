-- waitpoint: work suspended on a token survives a restart and resumes when
-- the token is answered (BSWARM-42).
--   1. suspend parks a coroutine and lists its thread as waiting; the store is
--      reopened (the coroutine is gone, as after a restart); resolve(token,
--      {ok=true}, 'tester') then a fresh wait(token) gets {ok=true}, the
--      actor is recorded and the thread goes back to its status;
--   2. a parked waiter is woken by resolve in the same process;
--   3. expires_in passes -> {expired=true}; a deadline that passed while the
--      store was closed is applied when it next opens; a settled or consumed
--      token is stale;
--   4. over HTTP: the token is listed after a serve restart, an authenticated
--      POST resolves it, an unauthenticated one is refused and changes
--      nothing, a second POST is 409 and an approval is not answered here.
if package.config:sub(1, 1) == "\\" then return 0 end
local json = require("json")
local proc = require("proc")
bog.userdir = os.tmpname() .. "_boggart_waitpoint"
sys.mkdir_p(bog.userdir)
if bog.db then bog.db:close() end
bog.db = nil
bog.store.open()
local wp = require("waitpoint")

local fails, count = 0, 0
local function ck(c, msg) count = count + 1; if not c then fails = fails + 1; io.write("  FAIL: ", msg, "\n") end; return c end
local function eq(a, b, msg) return ck(a == b, string.format("%s (got %s, want %s)", msg, tostring(a), tostring(b))) end
local function reopen() bog.db:close(); bog.db = nil; bog.store.open() end
local function status_of(sid)
  for _, row in ipairs(bog.store.thread_list(false)) do if row.id == sid then return row.status end end
end

-- ---- 1. suspend, restart, resolve, resume ------------------------------------------
local sid = bog.store.sess_create("waits for CI", "mock")
bog.store.thread_set_status(sid, "idle")
local tok
local co = coroutine.create(function()
  return wp.suspend{ kind = "ci", thread_id = sid, payload = { job = 7 }, on_token = function(t) tok = t end }
end)
local _, why = coroutine.resume(co)
eq(why, "waitpoint", "the suspended coroutine parks on the waitpoint")
ck(type(tok) == "string" and tok:match("^wp_%x+$"), "it has a token: " .. tostring(tok))
eq(status_of(sid), "waiting", "its thread is listed live, as waiting")
co = nil
reopen()
eq(wp.get(tok).state, "waiting", "after reopening the store the waitpoint is still waiting")
eq(wp.get(tok).payload.job, 7, "with its payload")
local row = wp.resolve(tok, { ok = true }, "tester")
eq(row and row.state, "resolved", "resolve answers it")
local got, wrow
local resumed = coroutine.create(function() got, wrow = wp.wait(tok) end)
coroutine.resume(resumed)
eq(coroutine.status(resumed), "dead", "a fresh wait on an answered token returns at once")
eq(got and got.ok, true, "the resumed coroutine gets {ok=true}")
eq(wrow and wrow.resolved_by, "tester", "and the actor that answered")
eq(status_of(sid), "idle", "its thread is back to the status it had")
local again, stale = wp.wait(tok)
ck(again == nil and stale == "stale waitpoint", "a consumed token is stale")
local twice, stale2 = wp.resolve(tok, { ok = false }, "late")
ck(twice == nil and stale2 == "stale waitpoint", "and cannot be answered again")

-- ---- 2. a live waiter is woken ----------------------------------------------------
local live_tok, live_got
local live = coroutine.create(function()
  live_got = wp.suspend{ kind = "review", on_token = function(t) live_tok = t end }
end)
coroutine.resume(live)
eq(coroutine.status(live), "suspended", "a live waiter is parked")
coroutine.resume(live)
eq(coroutine.status(live), "suspended", "and stays parked while nobody answers")
wp.resolve(live_tok, { approved = true }, "reviewer")
coroutine.resume(live)
eq(coroutine.status(live), "dead", "an answer wakes it on the next pass")
eq(live_got and live_got.approved, true, "with the answer")

-- ---- 3. expiry -------------------------------------------------------------------
local clock = os.time()
wp.now = function() return clock end
local exp_tok, exp_got
local expiring = coroutine.create(function()
  exp_got = wp.suspend{ kind = "timer", expires_in = 1, on_token = function(t) exp_tok = t end }
end)
coroutine.resume(expiring)
clock = clock + 2
coroutine.resume(expiring)
eq(coroutine.status(expiring), "dead", "a waitpoint past expires_in wakes its waiter")
eq(exp_got and exp_got.expired, true, "with {expired=true}")
local down_tok = wp.create{ kind = "external", expires_in = 5 }
bog.db:close(); bog.db = nil
clock = clock + 10
bog.store.open()
local down = wp.get(down_tok)
eq(down and down.state, "expired", "a deadline that passed while the store was closed is applied when it opens")
eq(down and down.resolved_by, "expiry", "by expiry")
local late, late_why = wp.resolve(down_tok, { ok = true }, "too-late")
ck(late == nil and late_why == "stale waitpoint", "an expired waitpoint cannot be answered")
wp.now = os.time
local bad, bad_why = wp.create{ kind = "nonsense" }
ck(bad == nil and tostring(bad_why):find("kind"), "an unknown kind is refused")

-- ---- 4. over HTTP -----------------------------------------------------------------
local S = require("control")
local ext_tok = wp.create{ kind = "external", payload = { system = "deploy" } }
local appr_tok = wp.create{ kind = "approval" }
local function start()
  local server = assert(S.start{ host = "127.0.0.1", port = 0 })
  return "http://127.0.0.1:" .. server:port(), "-H 'Authorization: Bearer " .. S.client_token() .. "'"
end
local function http(base, auth, method, path, body)
  local data = body and (" -H 'content-type: application/json' --data-binary '" .. json.encode(body) .. "'") or ""
  local r = proc.run("curl -sS --max-time 5 " .. auth .. " -X " .. method .. data
    .. " -w '\\n%{http_code}' '" .. base .. path .. "'", 10)
  local text, code = (r.out or ""):match("^(.*)\n(%d+)$")
  local okj, dec = pcall(json.decode, text or "")
  return tonumber(code), okj and dec or text
end
local base, auth = start()
S.stop()
reopen()
base, auth = start()
local code, b = http(base, auth, "GET", "/waitpoints")
eq(code, 200, "GET /waitpoints after a serve restart")
local listed, listed_appr = false, false
for _, it in ipairs(type(b) == "table" and b.waitpoints or {}) do
  if it.token == ext_tok then listed = it.payload and it.payload.system == "deploy" end
  if it.token == appr_tok then listed_appr = true end
end
ck(listed, "the pending token is listed, with its payload")
ck(not listed_appr, "approvals are not listed here: they have /approvals")
code = http(base, "", "POST", "/waitpoints/" .. ext_tok, { resolution = { ok = true } })
eq(code, 401, "an unauthenticated answer is refused")
eq(wp.get(ext_tok).state, "waiting", "and changes nothing")
code, b = http(base, auth, "POST", "/waitpoints/" .. ext_tok, { resolution = { ok = true, build = 42 } })
eq(code, 200, "an authenticated POST answers it")
eq(type(b) == "table" and b.resolution and b.resolution.build, 42, "with the resolution sent")
ck(type(b) == "table" and tostring(b.resolved_by):find("^serve:"), "the actor is recorded: " .. tostring(type(b) == "table" and b.resolved_by))
local res = wp.wait(ext_tok)
eq(res and res.ok, true, "the work waiting on it resumes with that answer")
code, b = http(base, auth, "POST", "/waitpoints/" .. ext_tok, { resolution = { ok = false } })
eq(code, 409, "answering it again is a conflict")
code = http(base, auth, "POST", "/waitpoints/" .. appr_tok, { resolution = { ok = true } })
eq(code, 400, "an approval is not answered through /waitpoints")
S.stop()

if fails > 0 then io.write("FAIL waitpoint: ", fails, " of ", count, " check(s)\n"); os.exit(1) end
print("waitpoint: " .. count .. " checks passed")
