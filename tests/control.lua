-- control.lua -- the inbound control surface: C transport + enforcement, Lua routes.
--
-- Two halves, tested as two halves, because the split is the design:
--
--   C   (src/lserve.c)  the socket, HTTP framing, the bind rule, the token check
--   Lua (lua/control.lua) which routes exist and what they answer
--
-- The C half is here because Lua has no sockets -- no amount of rewriting the
-- harness can open a listening port -- and because two of its rules must not be
-- reachable by the Lua the agent edits: it binds loopback unless told
-- otherwise, and a non-loopback bind with no token is refused outright. Those
-- two are the tests that matter most in this file.
--
-- The round trips go through curl driven by lua/proc.lua, whose wait() turns
-- the same uv loop the listener is on -- so the request and the accept really
-- do happen concurrently, in one process, the way they will in production.
local passed, failed = 0, 0
local function ok(cond, name)
  if cond then passed = passed + 1 else failed = failed + 1; io.write("FAIL: ", name, "\n") end
end
local function eq(a, b, name)
  if a == b then passed = passed + 1
  else failed = failed + 1; io.write("FAIL: ", name, " (", tostring(a), " ~= ", tostring(b), ")\n") end
end

local json = require "json"
local proc = require "proc"
local S = require "control"
-- This fixture explicitly authorizes repeated read polling; route/token scope
-- and parser rejection are independent from the legacy doom-loop ask guard.
require("perm").state().headless="allow"

-- ---- C: entropy ----------------------------------------------------------
local t1, t2 = serve.token(24), serve.token(24)
eq(#t1, 48, "serve.token(24) is 48 hex characters")
ok(t1 ~= t2, "two tokens differ")
ok(t1:match("^%x+$") ~= nil, "the token is hex")
eq(#serve.token(4), 16, "a too-short request is clamped up, not honoured")

-- ---- C: the bind rule ----------------------------------------------------
-- The enforcement that cannot live in Lua: binding somewhere the network can
-- reach, with no token, is refused by the C that owns the socket.
local srv, why = serve.listen{ host = "0.0.0.0", handler = function() return 200, "" end }
eq(srv, nil, "a non-loopback bind with no token is refused")
ok(tostring(why):find("token"), "and it says why: " .. tostring(why))

-- ---- start on loopback ---------------------------------------------------
local started_event
local started_listener=bog.events.on("serve:started",function(_,e) started_event=e end)
local server, url = S.start{ host = "127.0.0.1", port = 0 }
ok(server ~= nil, "the control plane starts on loopback: " .. tostring(url))
if not server then
  io.write(string.format("control: %d passed, %d failed\n", passed, failed + 1))
  os.exit(1)
end
ok(started_event and started_event.token==nil,"startup evidence excludes token")
ok(S.token==nil and type(S.client_token())=="string","token retrieval is host-only explicit API")
bog.events.off(started_listener)
local port = server:port()
ok(port and port > 0, "the OS assigned a port (" .. tostring(port) .. ")")

local base = "http://127.0.0.1:" .. port
local default_auth="-H 'Authorization: Bearer "..S.client_token().."'"

-- curl through proc so the uv loop keeps turning while the request is in flight
local function GET(path, extra)
  local r = proc.run(string.format("curl -sS --max-time 5 %s '%s%s'",
    extra or default_auth, base, path), 10)
  return r.out or ""
end
local function POST(path, body, extra)
  local r = proc.run(string.format(
    "curl -sS --max-time 5 %s -X POST -H 'Content-Type: application/json' -d '%s' '%s%s'",
    extra or default_auth, body or "{}", base, path), 10)
  return r.out or ""
end

-- ---- routes --------------------------------------------------------------
local health = json.decode(GET("/health"))
eq(health.ok, true, "/health answers")
eq(health.version, boggart.version, "/health reports the running version")
ok(health.mode ~= nil, "/health reports the mode")

local routes = json.decode(GET("/routes"))
ok(type(routes.routes) == "table" and #routes.routes > 4,
   "/routes describes the control plane (" .. tostring(#(routes.routes or {})) .. " routes)")

local tools = json.decode(GET("/tools"))
ok(type(tools.tools) == "table" and #tools.tools > 5,
   "/tools lists the live registry (" .. tostring(#(tools.tools or {})) .. " tools)")

-- Session discovery uses the store's public listing API.  Exercise this over
-- the real HTTP route so a misspelled method cannot quietly look like an empty
-- store, and so the wire representation of zero rows remains a JSON array.
local sid = bog.store.sess_create("control route fixture", "test-model")
local sessions = json.decode(GET("/sessions?limit=1"))
eq(#(sessions.sessions or {}), 1, "/sessions returns a populated store")
eq(sessions.sessions and sessions.sessions[1] and sessions.sessions[1].id, sid,
   "/sessions returns the stored session")
bog.store.sess_delete(sid)
local empty_sessions = GET("/sessions?limit=1")
ok(empty_sessions:find('"sessions":[]', 1, true) ~= nil,
   "/sessions encodes zero rows as an empty JSON array")

local real_sess_list = bog.store.sess_list
bog.store.sess_list = function() error("simulated session store failure") end
local session_error = json.decode(GET("/sessions"))
local session_status=tonumber(GET("/sessions",default_auth.." -o /dev/null -w '%{http_code}'"))
eq(session_status,500,"session store failure is HTTP500")
bog.store.sess_list = real_sess_list
ok(session_error.error and session_error.error:find("simulated session store failure", 1, true),
   "/sessions exposes store failures instead of returning zero rows")

-- ---- a session's transcript, search, resume and model (BMUX-178) -----------
do
  local function post(path, body)
    local out = POST(path, body and json.encode(body), default_auth .. " -w '\\n%{http_code}'")
    local text, code = out:match("^(.*)\n(%d+)$")
    return tonumber(code), json.decode(text or "{}") or {}
  end
  local function get(path)
    local out = GET(path, default_auth .. " -w '\\n%{http_code}'")
    local text, code = out:match("^(.*)\n(%d+)$")
    return tonumber(code), json.decode(text or "{}") or {}
  end
  local TO, catalog = require("threadops"), require("catalog")
  local known = {}
  for _, m in ipairs(catalog.models{}) do known[#known + 1] = m.id end
  ok(#known >= 2, "the catalog has models to choose from")
  local S0 = bog.active_session()
  local was = { id = S0.id, title = S0.title, model = S0.model, messages = S0.messages }
  local auth_was = auth.model()
  local msgs = {}
  for i = 1, 6 do
    msgs[i] = { role = i % 2 == 1 and "user" or "assistant",
      content = { { type = "text", text = "turn " .. i .. (i == 3 and " quokkasearchword" or "") } } }
  end
  local a = bog.store.sess_create("first saved", known[1])
  bog.store.sess_save(a, "first saved", known[1], msgs)
  local b = bog.store.sess_create("second saved", known[1])
  bog.store.sess_save(b, "second saved", known[1], { msgs[1], msgs[2] })

  local code, r = get("/sessions/" .. a)
  eq(code, 200, "GET /sessions/<id> answers")
  eq(#(r.messages or {}), 6, "with every message")
  eq(r.total, 6, "and how many there are"); eq(r.more, false, "and that this is all"); eq(r.model, known[1], "and its model")
  eq((get("/sessions/999999")), 404, "an unknown session is a 404")
  code, r = get("/sessions/" .. a .. "?since=4")
  eq(#(r.messages or {}), 2, "since=4 is the two after the fourth")
  eq(r.messages and r.messages[1] and r.messages[1].content[1].text, "turn 5", "starting at the fifth")
  ok(GET("/sessions/" .. a .. "?since=6"):find('"messages":[]', 1, true), "nothing new is an empty array")
  eq((get("/sessions/" .. a .. "?since=-1")), 400, "a negative since is refused")
  eq((get("/sessions/" .. a .. "?since=x")), 400, "so is one that is no number")
  -- pages by size, and always moves on
  local big = {}
  for i = 1, 5 do big[i] = { role = "user", content = "p" .. i .. string.rep("x", i == 3 and 5000 or 600) } end
  bog.store.sess_save(b, "second saved", known[1], big)
  local seen, since, pages = {}, 0, 0
  repeat
    code, r = get("/sessions/" .. b .. "?max_bytes=1024&since=" .. since)
    for _, m in ipairs(r.messages or {}) do seen[#seen + 1] = m end
    since, pages = r.next, pages + 1
  until not r.more or pages > 10
  eq(#seen, 5, "max_bytes pages through every message"); ok(pages > 1 and pages <= 5, "in several pages: " .. pages)
  ok(seen[3] and seen[3].omitted and seen[3].bytes > 5000 and not seen[3].content, "one over the cap is named, not sent")

  code, r = get("/sessions/search?q=quokkasearchword")
  eq(#(r.sessions or {}), 1, "search finds the one with the word"); eq(r.sessions and r.sessions[1] and r.sessions[1].id, a, "by its id")
  ok(GET("/sessions/search?q=nosuchwordanywhere"):find('"sessions":[]', 1, true), "no match is an empty array")
  eq((get("/sessions/search?q=")), 400, "a search needs words")

  -- resume
  code, r = post("/sessions/" .. a .. "/resume")
  eq(code, 200, "resume answers"); eq(r.messages, 6, "with the messages it holds")
  code, r = get("/health")
  eq(r.session, a, "/health reports the resumed session"); eq(r.model, known[1], "and its model")
  eq((post("/sessions/999999/resume")), 404, "resuming an unknown session is a 404")
  S.running_job = "job"
  eq((post("/sessions/" .. b .. "/resume")), 409, "no resume while a turn runs")
  eq((post("/sessions/" .. a .. "/model", { model = known[2] })), 409, "nor a model change of the session it runs in")
  S.running_job = nil
  eq(bog.active_session().id, a, "the refused resume changed nothing")

  -- the session's model
  code, r = post("/sessions/" .. a .. "/model", { model = known[2] })
  eq(code, 200, "a session's model is set: " .. tostring(r.error)); eq(r.was, known[1], "naming the one before")
  eq(bog.active_session().model, known[2], "the active session runs on it")
  eq(select(2, get("/health")).model, known[2], "/health reports it")
  eq(bog.store.sess_load(a).model, known[2], "it is stored with the session")
  eq(#bog.store.sess_load(a).messages, 6, "whose messages stay")
  eq(auth.model(), auth_was, "the stored default is unchanged")
  eq(bog.store.sess_load(b).model, known[1], "another session keeps its model")
  eq((post("/sessions/" .. b .. "/model", { model = known[2] })), 200, "a session that is not active takes one too")
  eq(bog.store.sess_load(b).model, known[2], "and keeps it")
  eq((post("/sessions/" .. a .. "/model", { model = "no-such-model-xyz" })), 400, "an unknown model is a 400")
  eq((post("/sessions/" .. a .. "/model", {})), 400, "so is none")
  eq((post("/sessions/999999/model", { model = known[1] })), 404, "an unknown session is a 404")
  code, r = post("/prompt", { text = "in a new one", sid = "new" })
  ok(bog.store.sess_load(r.session_id).model ~= known[2], "a new session does not take the active one's own model")
  bog.store.sess_delete(r.session_id)

  -- a thread's session has the thread's model
  local dir = (os.getenv("TMPDIR") or "/tmp"):gsub("/+$", "")
  local row = require("threadstore").create({ title = "t", cwd = dir, managed = false, state = "idle", session_id = b })
  eq((post("/sessions/" .. b .. "/model", { model = known[1] })), 409, "a thread's session is changed through its thread")
  local cwd = sys.cwd()
  code, r = post("/sessions/" .. b .. "/resume")
  eq(code, 200, "a thread's session resumes: " .. tostring(r.error)); eq(r.thread, row and row.id, "as its thread")
  TO.set_home(cwd); TO.unbind(); TO.set_home(nil)
  require("threadstore").set(row.id, { state = "removed" })

  -- the default, on purpose
  code, r = post("/models/default", { model = known[2] })
  eq(code, 200, "POST /models/default answers"); eq(auth.model(), known[2], "and is the stored default")
  eq(require("threadmodel").process_model(), known[2], "which threads without a model follow")
  eq(bog.active_session().model, known[2], "the active session keeps its own")
  eq((post("/models/default", { model = "no-such-model-xyz" })), 400, "an unknown default is a 400")

  local listed = {}
  for _, x in ipairs(json.decode(GET("/routes")).routes) do listed[x.method .. " " .. x.path] = x.desc end
  for _, k in ipairs({ "GET /sessions/(%d+)", "GET /sessions/search", "POST /sessions/(%d+)/resume",
      "POST /sessions/(%d+)/model", "POST /models/default" }) do
    ok(type(listed[k]) == "string" and #listed[k] > 10, "/routes lists " .. k .. " with what it does")
  end

  if auth_was then auth.set("model", auth_was) end
  require("threadmodel").set_process_model(was.model)
  for k in pairs({ id = 1, title = 1, model = 1, messages = 1 }) do S0[k] = was[k] end
  bog.store.sess_delete(a); bog.store.sess_delete(b)
end

local perms = json.decode(GET("/permissions"))
ok(perms.mode ~= nil, "/permissions reports the mode")
ok(type(perms.modes) == "table", "/permissions offers the mode list")

-- setting the policy over the wire, including a rule table
local set = json.decode(POST("/permissions",
  '{"mode":"manual","rules":{"bash":{"git *":"allow"}}}'))
eq(set.mode, "manual", "POST /permissions changes the mode")
eq(require("perm").state().mode, "manual", "and the change is the shared state")
eq(require("perm").decide("bash", { command = "git log" }, require("perm").state()), "allow",
   "the rule posted over the wire is the rule the tool loop enforces")
require("perm").set_mode("smart")

-- ---- POST /projects/<name>/adopt (BPROJ-29) --------------------------------
do
  local proj = require "project"
  local pname = "adopt-fixture-" .. tostring(os.time())
  local dir = (os.getenv("TMPDIR") or "/tmp"):gsub("/+$", "") .. "/" .. pname
  sys.mkdir_p(dir)
  proj.create(pname, {})
  local function code(path, body)
    return tonumber(proc.run(string.format(
      "curl -sS --max-time 5 %s -o /dev/null -w '%%{http_code}' -X POST -H 'Content-Type: application/json' -d '%s' '%s%s'",
      default_auth, body or "{}", base, path), 10).out)
  end
  local r = json.decode(POST("/projects/" .. pname .. "/adopt", json.encode({ path = dir })))
  eq(r.project, pname, "adopt names the project")
  eq(#(r.roots or {}), 1, "adopt returns the updated roots")
  eq(r.roots and r.roots[1], proj.canon(dir), "the adopted root is the canonical path")
  eq(proj.roots(pname)[1], proj.canon(dir), "and it is stored on the project")
  r = json.decode(POST("/projects/" .. pname .. "/adopt", json.encode({ path = dir })))
  eq(#(r.roots or {}), 1, "adopting the same root twice keeps one")
  r = json.decode(POST("/projects/" .. pname .. "/adopt", "{}"))
  local cwd = proj.canon(sys.cwd())
  ok(r.roots and r.roots[2] == cwd, "with no path the serve's cwd is adopted: " .. tostring(r.roots and r.roots[2]))
  eq(code("/projects/no-such-project-xyz/adopt", "{}"), 404, "an unknown project is a 404")
  eq(code("/projects/" .. pname .. "/adopt", json.encode({ path = dir .. "/missing" })), 400,
     "a path that is not a directory is a 400")
  eq(code("/projects/global/adopt", "{}"), 400, "global has no roots")
  proj.delete(pname)
  pcall(sys.rmtree, dir)
end

-- ---- webhooks: the inbound trigger ---------------------------------------
local fired = nil
local h = bog.events.on("hook:deploy", function(_, d) fired = d end)
local hook = json.decode(POST("/hooks/deploy", '{"ref":"refs/heads/main"}'))
eq(hook.delivered, "hook:deploy", "a webhook is accepted")
ok(fired ~= nil, "the webhook became a boggart event")
eq(fired and fired.body and fired.body.ref, "refs/heads/main", "the payload survives the trip")
bog.events.off(h)

-- ---- errors --------------------------------------------------------------
local missing = json.decode(GET("/nope"))
ok(missing.error ~= nil, "an unknown path is a 404 with a reason")
local bad = json.decode(POST("/prompt", '{}'))
ok(bad.error ~= nil, "a prompt with no text is refused")
local queued = json.decode(POST("/prompt", '{"text":"hello"}'))
eq(queued.accepted, true, "a well-formed prompt is accepted")

-- ---- /events: topic filters, quiet control routes, replay (BTEAM-24) -----
local function frames(out)
  local fs = {}
  for block in (out or ""):gsub("\r", ""):gmatch("(.-)\n\n") do
    local f = {}
    for line in block:gmatch("[^\n]+") do
      local k, v = line:match("^(%a+): ?(.*)$")
      if k then f[k] = v end
    end
    if f.event then fs[#fs + 1] = f end
  end
  return fs
end
local function stream(query, extra, secs)
  return proc.start(string.format("curl -sS -N --max-time %s %s %s '%s/events%s'",
    secs or 3, default_auth, extra or "", base, query or ""))
end
local function settle() proc.run("sleep 0.4", 5) end
local filtered_s, plain_s = stream("?topics=serve:*"), stream("")
settle()
for _ = 1, 3 do GET("/health") end
POST("/hooks/quiet", '{"note":"HOOK_BODY_SECRET"}')
POST("/prompt", '{"text":"PROMPT_TEXT_SECRET"}')
bog.events.emit("serve:marker", { n = 1 })
bog.events.emit("other:thing", { n = 2 })
local f_out, p_out = filtered_s:wait().out or "", plain_s:wait().out or ""
local ff, pf = frames(f_out), frames(p_out)
local f_names, bad = {}, 0
for _, f in ipairs(ff) do f_names[f.event] = true; if not f.event:match("^serve:") then bad = bad + 1 end end
eq(bad, 0, "?topics=serve:* carries only serve:* frames")
ok(f_names["serve:marker"] and f_names["serve:prompt"], "and does carry them")
local control_frames, leaked, marker_id = 0, 0, nil
for _, f in ipairs(pf) do
  if f.event:match("^tool:") then
    if f.data:find('"name":"control:', 1, true) then control_frames = control_frames + 1 end
    if f.data:find("HOOK_BODY_SECRET", 1, true) or f.data:find("PROMPT_TEXT_SECRET", 1, true) then leaked = leaked + 1 end
  end
  if f.event == "serve:marker" then marker_id = f.id end
end
eq(control_frames, 0, "control-route polls put no tool:* frames on the stream")
eq(leaked, 0, "a /prompt or /hooks body never rides a tool:* frame")
ok(p_out:find("other:thing", 1, true) and p_out:find("hook:quiet", 1, true), "the unfiltered stream has everything else")
ok(marker_id and marker_id:match("^%x+%-%d+$"), "frames carry an id: " .. tostring(marker_id))

-- the same poll with route tracing asked for does show the route (and only a summary of it)
local observed
local oh = bog.events.on("tool:before", function(_, d)
  if type(d.name) == "string" and d.name:find("/hooks", 1, true) then observed = d.input end end)
POST("/hooks/quiet", '{"note":"HOOK_BODY_SECRET"}')
bog.events.off(oh)
ok(observed and observed.path == "/hooks/quiet" and observed.bytes > 0 and observed.req == nil,
  "tool:before for a route shows method, path and size, not the request")
S.trace_routes = true
local traced_s = stream("", "", 2); settle(); GET("/health")
ok((traced_s:wait().out or ""):find('"name":"control:', 1, true), "trace_routes shows control routes")
S.trace_routes = false

-- replay: everything after the id, through the same filter
bog.events.emit("replay:one", {}); bog.events.emit("replay:two", {})
local r_out = stream("?topics=replay:*", "-H 'Last-Event-ID: " .. tostring(marker_id) .. "'", 1):wait().out or ""
local rf = frames(r_out)
ok(#rf == 2 and rf[1].event == "replay:one" and rf[2].event == "replay:two", "Last-Event-ID replays missed frames, in order, filtered")
local all_out = stream("?last_event_id=" .. tostring(marker_id), "", 1):wait().out or ""
ok(all_out:find("other:thing", 1, true) and all_out:find("replay:two", 1, true)
  and not all_out:find("serve:marker", 1, true), "?last_event_id= replays from after that id")
local saved_ring = S.RING
S.RING = 3
for i = 1, 5 do bog.events.emit("fill:" .. i, {}) end
local g_out = stream("", "-H 'Last-Event-ID: " .. tostring(marker_id) .. "'", 1):wait().out or ""
local gf = frames(g_out)
ok(gf[1] and gf[1].event == "gap" and g_out:find("fill:5", 1, true) and not g_out:find("replay:one", 1, true),
  "an id older than the ring gets event: gap, then what is held")
S.RING = saved_ring
local e_out = stream("", "-H 'Last-Event-ID: 0000-1'", 1):wait().out or ""
ok(frames(e_out)[1] and frames(e_out)[1].event == "gap", "an id from another serve gets event: gap")

S.stop()

-- ---- C: the token check --------------------------------------------------
-- Checked before any route is reached, so no Lua route can forget it.
local tok = serve.token(16)
local server2 = S.start{ host = "127.0.0.1", port = 0, token = tok }
ok(server2 ~= nil, "a token-protected server starts")
base = "http://127.0.0.1:" .. server2:port()
ok(GET("/health", ""):find("unauthorized"), "a request with no token is rejected")
ok(GET("/health", "-H 'Authorization: Bearer " .. tok .. "'"):find('"ok"'),
   "a request with the right token is served")
ok(GET("/health", "-H 'Authorization: Bearer wrong'"):find("unauthorized"),
   "a request with the wrong token is rejected")
-- Actual wire status, parsed Host/Origin and header ambiguity.
local function status(path, extra)
  return tonumber(GET(path,(extra or ("-H 'Authorization: Bearer "..tok.."'")).." -o /dev/null -w '%{http_code}'"))
end
eq(status("/health",""),401,"missing authentication status")
eq(status("/cancel","-X POST"),401,"unauthenticated mutation refused")
eq(status("/health","-H 'Authorization: Bearer "..tok.."' -H 'Origin: "..base.."' -H 'Origin: "..base.."'"),400,"duplicate Origin refused")
eq(status("/health","-H 'Authorization: Bearer "..tok.."' -H 'Origin: http://evil.invalid'"),403,"wrong origin status")
eq(status("/health","-H 'Authorization: Bearer "..tok.."' -H 'Host: evil.invalid'"),403,"wrong host status")
eq(status("/health","-H 'Authorization: Bearer "..tok.."' -H 'Origin: "..base.."'"),200,"same origin configured client")
eq(status("/health","-H 'Authorization: Bearer "..tok.."' -H 'Authorization: Bearer "..tok.."'"),400,"duplicate authorization refused")

-- ---- signed webhooks (BTEAM-12) -------------------------------------------
-- RFC 4231 case 2: the HMAC primitive the signature check stands on
local H = require("hash_c")
eq(H.hmac_sha256("Jefe", "what do ya want for nothing?"),
  "5bdcc146bf60754e6a042426089575c75a003f089d2739839dec58b964ec3843", "HMAC-SHA256 matches RFC 4231")
eq(H.hmac_sha256(string.rep("\170", 131), "Test Using Larger Than Block-Size Key - Hash Key First"),
  "60e431591ee0b67f0d8a26aacbf5b77f8e0bc6213728c5140546040f0ee37f54", "a key over one block is hashed first")
ok(H.equal("abc", "abc") and not H.equal("abc", "abd") and not H.equal("abc", "ab"), "constant-time equal")

local hookdir = bog.userdir .. "/serve/hooks"
sys.mkdir_p(hookdir)
local sf = assert(io.open(hookdir .. "/gh.secret", "w")); sf:write("s3cret-hook\n"); sf:close()
local payload = '{"action":"opened","ref":"refs/heads/main","repository":{"full_name":"o/r"},"sender":{"login":"u"}}'
local bodyfile = os.tmpname()
local bf = assert(io.open(bodyfile, "w")); bf:write(payload); bf:close()
local good = "sha256=" .. H.hmac_sha256("s3cret-hook", payload)
local fired_hook, fired_gh = 0, nil
local h1 = bog.events.on("hook:gh", function() fired_hook = fired_hook + 1 end)
local h2 = bog.events.on("hook:github.*", function(n, d) fired_gh = { name = n, d = d } end)
local function hook_post(path, headers)
  local r = proc.run(string.format("curl -sS --max-time 5 -X POST --data-binary @%s %s -w '\n%%{http_code}' '%s%s'",
    bodyfile, headers, base, path), 10)
  local out = r.out or ""
  return tonumber(out:match("(%d+)%s*$")), out
end
local bearer = "-H 'Authorization: Bearer " .. tok .. "'"
eq(hook_post("/hooks/gh", bearer), 401, "a hook with a secret refuses a missing signature, bearer or not")
eq(hook_post("/hooks/gh", "-H 'X-Hub-Signature-256: sha256=" .. string.rep("0", 64) .. "'"), 401,
  "and a wrong signature")
eq(hook_post("/hooks/gh", bearer .. " -H 'X-Hub-Signature-256: " .. good .. "' -H 'X-Hub-Signature-256: " .. good .. "'"), 401,
  "and a doubled signature header")
eq(fired_hook, 0, "no event fires for a refused delivery")
eq(fired_gh, nil, "nor a github event")
local st = hook_post("/hooks/gh", "-H 'X-Hub-Signature-256: " .. good .. "' -H 'X-GitHub-Event: pull_request' -H 'X-GitHub-Delivery: d-1'")
eq(st, 200, "a correctly signed delivery needs no bearer")
eq(fired_hook, 1, "it fires hook:<name>")
eq(fired_gh and fired_gh.name, "hook:github.pull_request", "and hook:github.<event>")
local gd = fired_gh and fired_gh.d or {}
ok(gd.repository == "o/r" and gd.action == "opened" and gd.sender == "u" and gd.delivery == "d-1"
  and gd.verified == true and gd.body and gd.body.ref == "refs/heads/main", "with the parsed payload")
eq(hook_post("/hooks/other", "-H 'X-Hub-Signature-256: " .. good .. "'"), 401,
  "a signature only opens the hook whose secret made it")
eq(status("/health", "-H 'X-Hub-Signature-256: " .. good .. "'"), 401, "and opens no other route")
eq(hook_post("/hooks/plain", bearer), 200, "a hook with no secret still takes the bearer alone")
bog.events.off(h1); bog.events.off(h2)
os.remove(bodyfile); os.remove(hookdir .. "/gh.secret")
S.stop()

-- ---- C: a wildcard bind is reachable by its real names --------------------
-- 0.0.0.0 is how another machine reaches a serve; no client ever sends
-- "Host: 0.0.0.0:<port>", so any well-formed host with the listener's port is
-- accepted there. The token and the same-origin rule still apply.
local wild = S.start{ host = "0.0.0.0", port = 0, token = tok }
ok(wild ~= nil, "a token-protected wildcard server starts")
local wport = wild and wild:port() or 0
base = "http://127.0.0.1:" .. wport
local auth = "-H 'Authorization: Bearer " .. tok .. "'"
eq(status("/health", auth), 200, "a wildcard bind answers its loopback address")
eq(status("/health", auth .. " -H 'Host: node2.example:" .. wport .. "'"), 200, "and a hostname with its port")
eq(status("/health", auth .. " -H 'Host: 192.168.1.20:" .. wport .. "'"), 200, "and a LAN address with its port")
eq(status("/health", auth .. " -H 'Host: node2.example:1'"), 403, "but not another port")
eq(status("/health", auth .. " -H 'Host: bad host:" .. wport .. "'"), 403, "nor a malformed host")
eq(status("/health", ""), 401, "and a request with no token is still refused")
eq(status("/health", auth .. " -H 'Host: node2.example:" .. wport .. "' -H 'Origin: http://evil.invalid'"), 403,
  "and a foreign Origin is still refused")
S.stop()

-- One bound to a single address of this machine is reached by its name too.
local lan
for _, list in pairs(require("uv").interface_addresses() or {}) do
  for _, a in ipairs(list) do
    if a.family == "inet" and not a.internal and not a.ip:find("^169%.254%.") then lan = lan or a.ip end
  end
end
local one = lan and S.start{ host = lan, port = 0, token = tok }
if one then
  local oport = one:port()
  base = "http://" .. lan .. ":" .. oport
  eq(status("/health", auth), 200, "a serve bound to one address answers to it")
  eq(status("/health", auth .. " -H 'Host: node2.example:" .. oport .. "'"), 200, "and to the machine's name")
  eq(status("/health", auth .. " -H 'Host: node2.example:1'"), 403, "but not with another port")
  eq(status("/health", "-H 'Host: node2.example:" .. oport .. "'"), 401, "nor without the token")
  eq(status("/health", auth .. " -H 'Host: node2.example:" .. oport .. "' -H 'Origin: http://evil.invalid'"), 403,
    "nor for a foreign Origin")
  S.stop()
end
local scoped=S.start{token=tok,capabilities={"control:GET:/health","control:POST:/prompt"}}
base="http://127.0.0.1:"..scoped:port()
eq(status("/health"),200,"scoped token reads granted route")
eq(status("/sessions"),403,"scoped token cannot read ungranted route")
eq(status("/prompt","-X POST -d '{}' -H 'Authorization: Bearer "..tok.."'"),400,"scoped deferred route validates input")
local queued_job
local queue_handle=bog.events.on("serve:prompt",function(_,ev)queued_job=ev end)
local admitted=json.decode(POST("/prompt",'{"text":"scoped","policy":{"allow":["*"]}}',"-H 'Authorization: Bearer "..tok.."'"))
ok(admitted.accepted and queued_job,"scoped prompt enters actual deferred queue")
local effects=0
bog.tools.register("_control_deferred_write",{effect="write",run=function()effects=effects+1;return "written"end})
local A=require("trigger_authority")
local output=A.execute(queued_job,function()return bog.tools.run("_control_deferred_write",{})end)
eq(effects,0,"scoped queued prompt cannot manufacture write authority")
S.revoke()
A.execute(queued_job,function()return bog.tools.run("_control_deferred_write",{})end)
eq(effects,0,"post-enqueue client revocation remains restrictive")
bog.events.off(queue_handle)
S.stop()
-- Hooks and triggers from a narrow token: accepted, and the work they defer
-- carries the token's narrowed authority (docs/policy.md). Permission
-- mutation stays refused even when named in the token.
scoped=S.start{token=tok,capabilities={"control:POST:/hooks/([%w_%-%.]+)","control:POST:/triggers",
  "control:POST:/triggers/([%w_%-%.]+)/fire","control:DELETE:/triggers/([%w_%-%.]+)","control:POST:/permissions"}}
base="http://127.0.0.1:"..scoped:port()
local bearer="-H 'Authorization: Bearer "..tok.."'"
local hook_event
local hook_handle=bog.events.on("hook:narrow",function(_,ev)hook_event=ev end)
eq(status("/hooks/narrow","-X POST -d '{}' "..bearer),200,"scoped token delivers a hook it was granted")
ok(hook_event and A.bound(hook_event),"the hook event carries the client's authority")
A.execute(hook_event,function()return bog.tools.run("_control_deferred_write",{})end)
eq(effects,0,"a hook from a narrow token cannot manufacture write authority")
bog.events.off(hook_handle)
eq(status("/triggers","-X POST -d '{\"name\":\"narrow\",\"when\":{\"every\":3600},\"run\":\"narrow\"}' "..bearer),201,
  "scoped token creates a trigger it was granted")
local T=require("triggers")
ok(T.list.narrow and T.list.narrow.authority_binding and T.list.narrow.restrictions,"the trigger keeps the client binding and its restriction floor")
local fired_job
local fire_handle=bog.events.on("serve:prompt",function(_,ev)fired_job=ev end)
eq(status("/triggers/narrow/fire","-X POST -d '{}' "..bearer),200,"scoped token fires its trigger")
ok(fired_job and A.bound(fired_job),"the fired prompt carries the narrowed authority")
if fired_job then A.execute(fired_job,function()return bog.tools.run("_control_deferred_write",{})end) end
eq(effects,0,"a trigger fired by a narrow token cannot manufacture write authority")
bog.events.off(fire_handle)
eq(status("/permissions","-X POST -d '{\"mode\":\"auto\"}' "..bearer),403,"a narrow token still cannot change permissions")
eq(status("/triggers/narrow","-X DELETE "..bearer),200,"scoped token deletes its trigger")
S.stop()
local trusted=S.start{profile="trusted_local"}
base="http://127.0.0.1:"..trusted:port()
-- a handler that raises leaves no route marked as running (BMUX-310)
S.route("GET","/raises",function()error("handler boom",0)end,"test")
ok(status("/raises","")>=500,"a raising handler is a server error")
eq(S.in_route,nil,"and in_route is restored")
-- a sensitive route that yields: two requests in flight each get their own
-- response, and neither body reaches the invocation record (BMUX-295)
do
  S.route("POST","/slow%-secret/(%w+)",function(_,who)
    coroutine.yield()
    return 200,json.encode{secret="only-for-"..who},{content_type="application/json"}
  end,"test",{sensitive=true})
  local recorded={}
  local rec=bog.events.on("tool:result",function(_,ev)recorded[#recorded+1]=json.encode(ev)end)
  local function call(who)
    return coroutine.create(function()
      return S.dispatch{method="POST",path="/slow-secret/"..who,authenticated=true,body="{}"}
    end)
  end
  local a,b=call("ana"),call("bo")
  local sa,sb=coroutine.resume(a),coroutine.resume(b)
  ok(sa and sb and coroutine.status(a)=="suspended" and coroutine.status(b)=="suspended","both calls are in flight")
  local _,st1,body1=coroutine.resume(a)
  local _,st2,body2=coroutine.resume(b)
  eq(st1,200,"the first yielding call answers");eq(st2,200,"and the second")
  ok(tostring(body1):find("only-for-ana",1,true)~=nil,"the first got its own secret: "..tostring(body1))
  ok(tostring(body2):find("only-for-bo",1,true)~=nil,"the second got its own: "..tostring(body2))
  ok(not table.concat(recorded):find("only-for",1,true),"no secret in the recorded results")
  bog.events.off(rec)
end
-- a route a client calls many times a second: one record for a burst from one
-- token to one path, and none of what decides who may call it is skipped
do
  local ran,answer=0,200
  S.route("POST","/hand/(%w+)",function(_,what)ran=ran+1;return answer,'{"on":"'..what..'"}',{}end,"test",{burst_s=0.3})
  local seen={}
  local rec=bog.events.on("tool:before",function(_,ev)local a=ev.args or ev.input;if a and a.path then seen[#seen+1]=a end end)
  local function send(what,more)
    local req={method="POST",path="/hand/"..what,authenticated=true,body="{}"}
    for k,v in pairs(more or {})do req[k]=v end
    return S.dispatch(req)
  end
  for _=1,20 do local st,body=send("a");eq(st,200,"each is answered");eq(body,'{"on":"a"}',"by its handler")end
  eq(ran,20,"every one ran");eq(#seen,1,"one record for twenty");eq(seen[1].unrecorded,nil,"the first has nothing before it")
  send("b");eq(#seen,2,"another path has its own record")
  send("a",{token_id="tok_other",scope="write"});eq(#seen,3,"and so has another token")
  eq((send("a",{scope="read"})),403,"a read-only token is refused in the middle of a burst")
  eq((send("a",{authenticated=false})),401,"and so is none");eq(ran,22,"without the handler")
  require("uv").sleep(400);send("a");eq(#seen,4,"a later one is recorded again")
  eq(seen[4].unrecorded,19,"with how many came since the last record")
  require("uv").sleep(400);answer=400;send("a");send("a");eq(#seen,6,"a refused call stands for nothing but itself")
  bog.events.off(rec)
end
eq(status("/health",""),200,"explicit trusted local profile")
eq(status("/health","-H 'Origin: null'"),403,"trusted local still validates browser origin")
S.stop()

eq(S.server, nil, "stop() clears the server")

io.write(string.format("control: %d passed, %d failed\n", passed, failed))
os.exit(failed == 0 and 0 or 1)
