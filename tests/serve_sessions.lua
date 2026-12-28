-- tests/serve_sessions.lua -- POST /prompt aimed at a session (BMUX-177,
-- BTEAM-63), over the real `boggart serve` and the stand-in Messages API:
--
--   * {session: "new"} answers a session_id that is not the active one, and
--     serve:running and serve:done carry it
--   * {session: <older>} grows that session by 2 and leaves the active one's
--     transcript alone; a numeric string and `sid` name a session too
--   * an unknown id is 404 and a malformed one 400, with nothing queued
local json = require("json")
local F = dofile("tests/serve_fixture.lua")("serve_sessions")
local ck, eq, http, sh, q = F.ck, F.eq, F.http, F.sh, F.q

local function body()
  F.start_model({ { text = "one" }, { text = "two" }, { text = "three" }, { text = "four" } })
  if not F.start_serve() then return end
  local evf = F.root .. "/events.txt"
  os.execute(string.format("curl -s -N --max-time 200 -H %s %s >%s 2>/dev/null &",
    q("Authorization: Bearer " .. F.token), q(F.base .. "/events"), q(evf)))
  F.wait_for(function() local _, h = http("GET", "/health"); return type(h) == "table" and (h.clients or 0) > 0 end)

  -- the event of this name that belongs to job id
  local function event(name, id)
    return F.wait_for(function()
      for data in (F.read(evf) or ""):gmatch("event: " .. name .. "\ndata: ([^\n]+)\n") do
        local okj, e = pcall(json.decode, data)
        if okj and type(e.data) == "table" and e.data.id == id then return e.data end
      end
    end) or {}
  end
  local function counts()
    F.write(F.root .. "/probe.lua", [[
      local rows = bog.db:query("SELECT id, json_array_length(messages) AS n FROM sessions")
      local out = {}
      for _, r in ipairs(rows) do out[tostring(r.id)] = r.n end
      io.write("PROBE", require("json").encode(out), "\n")
      return 0
    ]])
    local raw = sh(string.format("cd %s && %s %s --eval %s", q(F.root), F.env, q(F.bin), q(F.root .. "/probe.lua")))
    local okj, t = pcall(json.decode, raw:match("PROBE(%b{})") or "")
    return ck(okj, "read the store [" .. F.oneline(raw) .. "]") and t or {}
  end

  local s, b = http("POST", "/prompt", { text = "first" })
  eq(s, 200, "a prompt with no target")
  local first = event("serve:done", b.id).session_id
  ck(math.type(first) == "integer", "serve:done names the active session (" .. tostring(first) .. ")")

  s, b = http("POST", "/prompt", { text = "start afresh", session = "new" })
  eq(s, 200, "session = new")
  local new = b.session_id
  ck(math.type(new) == "integer" and new ~= first, "a new session_id (" .. tostring(new) .. ")")
  eq(event("serve:running", b.id).session_id, new, "serve:running carries it")
  local done = event("serve:done", b.id)
  eq(done.ok, true, "the new session's turn ran")
  eq(done.session_id, new, "serve:done carries it")
  local c0 = counts()
  eq(c0[tostring(new)], 2, "the new session holds its turn")
  eq(c0[tostring(first)], 2, "and the first one only its own")

  -- the new session is the active one now; aim at the older
  s, b = http("POST", "/prompt", { text = "back to the first", session = first })
  eq(s, 200, "session = an older id")
  eq(b.session_id, first, "the reply names it")
  eq(event("serve:done", b.id).session_id, first, "serve:done too")
  local c1 = counts()
  eq(c1[tostring(first)], 4, "the older session grew by 2")
  eq(c1[tostring(new)], 2, "the session that was active is unchanged")

  s, b = http("POST", "/prompt", { text = "as a string", sid = tostring(new) })
  eq(s, 200, "sid as a numeric string")
  eq(event("serve:done", b.id).session_id, new, "runs in that session")

  for _, bad in ipairs({ { 999999, 404 }, { "999999", 404 }, { "x", 400 }, { "", 400 }, { 0, 400 }, { -1, 400 }, { 1.5, 400 }, { true, 400 } }) do
    for _, field in ipairs({ "session", "sid" }) do
      s, b = http("POST", "/prompt", { text = "nobody", [field] = bad[1] })
      eq(s, bad[2], field .. " = " .. tostring(bad[1]))
      ck(type(b) == "table" and b.accepted == nil, "and it is not accepted")
    end
  end
  eq((http("POST", "/prompt", { text = "both", session = "new", sid = first })), 400, "session and sid together")
end

F.finish(xpcall(body, debug.traceback))
