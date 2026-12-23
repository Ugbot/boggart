-- waitpoint_reenter.lua -- a model turn suspends its thread on a waitpoint and
-- the answer re-enters it, across a serve restart (BSWARM-42), over the real
-- daemon (TCP, stand-in model):
--
--   A. the turn calls wait_for {kind=ci}; the turn ends and the thread is
--      listed as waiting with its token. The serve is stopped and started
--      again: the token is still listed and the thread still waiting. An
--      unauthenticated POST /waitpoints/<token> is refused and changes
--      nothing; an authenticated one answers it, and the thread gets a new
--      turn whose prompt carries the answer and who gave it, then goes idle.
--   B. the turn calls wait_for {kind=timer, expires_in}; the serve stops, the
--      deadline passes while it is down, and the next serve re-enters the
--      turn on start with "expired".
--   C. wait_for outside a thread is a tool error, not a stray waitpoint.
local json = require("json")
local F = dofile("tests/serve_fixture.lua")("waitpoint_reenter")
local q = F.q

local function thread(id)
  local s, b = F.http("GET", "/threads/" .. id)
  return s == 200 and type(b) == "table" and (b.thread or b) or {}
end
local function waitpoints_of(id)
  local s, b = F.http("GET", "/waitpoints?thread=" .. id)
  return s == 200 and type(b) == "table" and type(b.waitpoints) == "table" and b.waitpoints or {}
end
local function requests()
  local out = {}
  for l in (F.read(F.reqlog) or ""):gmatch("[^\n]+") do out[#out + 1] = l end
  return out
end
local function restart()
  F.stop_serve()
  os.rename(F.out, F.out .. "." .. tostring(os.time()) .. math.random(1000))
  return F.start_serve()
end

local function body()
  F.start_model({ routes = {
    { match = "wait for CI", replies = {
      { tool_use = { id = "toolu_w", name = "wait_for", input = { kind = "ci", reason = "CI run 7 on this branch" } } },
      { text = "Waiting for CI." },
      { text = "CI passed; carrying on." } } },
    { match = "wait for a timer", replies = {
      { tool_use = { id = "toolu_t", name = "wait_for", input = { kind = "timer", reason = "a short pause", expires_in = 3600 } } },
      { text = "Paused." },
      { text = "The pause is over." } } },
  }, default = { { text = "done" } } })
  F.env = F.env .. " BOGGART_PERM_MODE=auto"
  if not F.start_serve() then return end

  -- A: answered after a restart -------------------------------------------------
  local s, b = F.http("POST", "/threads", { repo = F.repo, title = "A" })
  F.eq(s, 201, "open A")
  local A = type(b) == "table" and b.thread and b.thread.id
  if not A then return end
  F.eq((F.http("POST", "/threads/" .. A .. "/prompt", { text = "wait for CI then finish" })), 202, "prompt A")
  local waiting = F.wait_for(function()
    local t = thread(A)
    return t.state == "waiting" and t.active_turn == json.null and t
  end, 300)
  F.ck(waiting, "A's turn ended with the thread waiting [" .. F.oneline(json.encode(thread(A))) .. "]")
  local wps = waitpoints_of(A)
  F.eq(#wps, 1, "one waitpoint is listed for A")
  local tok = wps[1] and wps[1].token
  F.eq(wps[1] and wps[1].kind, "ci", "of kind ci")
  F.eq(wps[1] and wps[1].payload and wps[1].payload.reason, "CI run 7 on this branch", "with the turn's reason")
  local nreq = #requests()

  if not restart() then return end
  F.eq(thread(A).state, "waiting", "after a restart A is still waiting")
  wps = waitpoints_of(A)
  F.eq(wps[1] and wps[1].token, tok, "and its token is still listed")
  F.eq(#requests(), nreq, "nothing re-entered A while its waitpoint is unanswered")

  local raw = F.sh(string.format("curl -s --max-time 5 -X POST -H 'content-type: application/json' "
    .. "--data-binary '{\"resolution\":{\"ok\":true}}' -w '\\n%%{http_code}' %s", q(F.base .. "/waitpoints/" .. tostring(tok))))
  F.eq(tonumber(raw:match("(%d%d%d)$")), 401, "an unauthenticated answer is refused")
  F.eq(thread(A).state, "waiting", "and changes nothing")

  s, b = F.http("POST", "/waitpoints/" .. tostring(tok), { resolution = { ok = true, build = 4242 } })
  F.eq(s, 200, "an authenticated POST answers it")
  local hit = F.wait_for(function()
    for _, l in ipairs(requests()) do
      if l:find("[waitpoint " .. tostring(tok), 1, true) then return l end
    end
  end, 300)
  F.ck(hit, "A got a new turn for the answer")
  F.ck(hit and hit:find("4242", 1, true) and hit:find("answered by serve:", 1, true)
    and hit:find("CI run 7 on this branch", 1, true), "its prompt carries the answer, who gave it and what it waited for")
  F.ck(F.wait_for(function()
    local t = thread(A)
    return t.state == "idle" and t.active_turn == json.null
  end, 300), "A is idle after the re-entered turn [" .. F.oneline(json.encode(thread(A))) .. "]")
  F.eq(#waitpoints_of(A), 0, "the waitpoint is no longer pending")
  s = F.http("POST", "/waitpoints/" .. tostring(tok), { resolution = { ok = false } })
  F.eq(s, 409, "and a second answer is stale")

  -- B: expired while no serve was up ---------------------------------------------
  s, b = F.http("POST", "/threads", { repo = F.repo, title = "B" })
  local B = type(b) == "table" and b.thread and b.thread.id
  F.ck(B, "open B")
  if not B then return end
  F.eq((F.http("POST", "/threads/" .. B .. "/prompt", { text = "wait for a timer" })), 202, "prompt B")
  F.ck(F.wait_for(function() return thread(B).state == "waiting" end, 300), "B is waiting on its timer")
  F.stop_serve()
  -- the deadline passes while no serve is up. It is moved, not waited for: a
  -- short one ran out on a loaded machine before B was ever seen waiting
  local moved = F.eval([[
bog.store.open()
bog.db:exec("UPDATE waitpoints SET expires_at=" .. (os.time() - 1) .. " WHERE kind='timer' AND state='waiting'")
local n = bog.db:query("SELECT changes() AS n")[1].n
io.write("MOVED", n, "\n")]])
  F.ck(moved:find("MOVED1", 1, true), "B's deadline passed while the serve was down [" .. F.oneline(moved) .. "]")
  os.rename(F.out, F.out .. ".b")
  if not F.start_serve() then return end
  local exp = F.wait_for(function()
    for _, l in ipairs(requests()) do
      if l:find("expired with no answer", 1, true) and l:find("a short pause", 1, true) then return l end
    end
  end, 300)
  F.ck(exp, "B was re-entered on start with its expiry")

  -- C: wait_for outside a thread -------------------------------------------------
  local out = F.eval([[
bog.store.open()
local r = bog.tools.registry.wait_for.run({ kind = "ci", reason = "x" })
io.write("OUT", tostring(r), "\n")
io.write("N", #require("waitpoint").list({ kind = "ci" }), "\n")]])
  F.ck(out:find("OUTTool error: wait_for works in a thread", 1, true), "outside a thread it is a tool error [" .. F.oneline(out) .. "]")
end

local okb, err = pcall(body)
F.finish(okb, err)
