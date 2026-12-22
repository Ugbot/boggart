-- judge_local.lua -- the local jev backend (lua/judge_local.lua), against a
-- stand-in OpenAI-compatible server on the loopback (BRAIN-48).
--
--   * the codec: labels, log-probability reading, coverage, the hosted shape;
--   * routing: with no TypeSafe key and a local URL, auto picks local, and the
--     hosted backend is never called;
--   * end to end: a ladder site (coding.verify) is answered by the stand-in;
--     an unsure, failing or absent local judge falls through as a jev error does.
-- Skipped without python3 (the stand-in server).
local passed, failed = 0, 0
local function ok(c, n) if c then passed = passed + 1 else failed = failed + 1; io.write("FAIL: ", n, "\n") end end
local function eq(a, b, n)
  if a == b then passed = passed + 1
  else failed = failed + 1; io.write("FAIL: ", n, " (", tostring(a), " ~= ", tostring(b), ")\n") end
end

local json = require("json")
local uv = require("uv")
local lj = require("judge_local")
local judge = bog.judge or require("judge")
local ladder = bog.ladder or require("ladder")
local sites = require("ladder_sites")
bog.judge = judge
sites.define()

local real_get, real_set = bog.store.kv_get, bog.store.kv_set
local kv = {}
bog.store.kv_get = function(k) return kv[k] end
bog.store.kv_set = function(k, v) kv[k] = v end

-- No TypeSafe key, and a loud hosted backend: any call to it is a failure.
local hosted_calls = 0
bog.typesafe = bog.typesafe or {}
local real_available, real_ask = bog.typesafe.available, bog.typesafe.ask
bog.typesafe.available = function() return false end
bog.typesafe.ask = function() hosted_calls = hosted_calls + 1; return nil, { kind = "auth", message = "no key" } end

-- ---- the codec (no server) ------------------------------------------------------
local function reply(top)
  local alts = {}
  for _, t in ipairs(top) do alts[#alts + 1] = { token = t[1], logprob = math.log(t[2]) } end
  return { choices = { { logprobs = { content = { { token = top[1][1], logprob = math.log(top[1][2]), top_logprobs = alts } } } } } }
end
do
  local b = assert(lj.build{ type = "choice", instructions = "which", criteria = { zeta = "last", alpha = "first" } })
  eq(b.labels.A, "alpha", "options are labelled in sorted order (A)")
  eq(b.labels.B, "zeta", "options are labelled in sorted order (B)")
  ok(b.prompt:find("A) alpha: first", 1, true), "the prompt lists label, name and description")

  local a = assert(lj.decode(reply{ { "B", 0.6 }, { " b", 0.2 }, { "A", 0.1 }, { "The", 0.1 } }, b))
  eq(a.choice, "zeta", "label B is zeta, its variants add up")
  ok(math.abs(a.probabilities.zeta - 0.8 / 0.9) < 1e-9, "probabilities renormalised over the labels")
  ok(math.abs(a.coverage - 0.9) < 1e-9, "coverage is the mass on legal labels")
  ok(math.abs(a.confidence - 0.8) < 1e-9, "confidence = top share x coverage")
  eq(a.ranked[1].option, "zeta", "ranked best first")

  local n = assert(lj.build{ type = "noul", instructions = "it is raining" })
  local na = assert(lj.decode(reply{ { "Y", 0.75 }, { "N", 0.25 } }, n))
  ok(math.abs(na.noul - 0.75) < 1e-9, "noul is P(Y) over Y+N")

  local s = assert(lj.build{ type = "score", instructions = "how good", criteria = { "bad", "ok", "good" } })
  s.levels = { "bad", "ok", "good" }
  local sa = assert(lj.decode(reply{ { "2", 0.7 }, { "1", 0.3 } }, s))
  eq(sa.score, 2, "score is the 0-based level, as the hosted wire")
  eq(sa.legend[2], "good", "legend keyed 0-based")

  local _, e = lj.decode(reply{ { "Hello", 0.9 } }, b)
  eq(e and e.kind, "parse", "no legal label: a parse error, never a guess")
  _, e = lj.decode({ choices = { { message = { content = "A" } } } }, b)
  eq(e and e.kind, "parse", "no logprobs: a parse error")
  local many = {}
  for i = 1, 27 do many["o" .. i] = "x" end
  _, e = lj.build{ type = "choice", instructions = "x", criteria = many }
  eq(e and e.kind, "validation", "more options than labels is refused")
end

-- ---- routing without a server ----------------------------------------------------
do
  kv = {}
  eq(judge.active_jev(), nil, "no key, no local url: no jev backend")
  ok(not judge.jev_available(), "...so jev is unavailable")
  judge.set_local("http://127.0.0.1:9/v1", "tiny")
  eq(judge.active_jev(), "local", "auto picks a configured local judge")
  eq(lj.model(), "tiny", "the model name is kept")
  eq(lj.endpoint(), "http://127.0.0.1:9/v1/chat/completions", "the chat completions endpoint")
  judge.set_jev_backend("hosted")
  eq(judge.active_jev(), nil, "backend hosted with no key: none")
  judge.set_jev_backend("auto")
  ok(judge.describe():find("jev=local", 1, true), "describe names the local backend")
  judge.set_local("off")
  eq(judge.active_jev(), nil, "/judge local off forgets it")
  ok(judge.set_local("ftp://x") == nil, "a non-http url is refused")
end

-- ---- a local server speaking the System One wire -------------------------------------
-- lj.post is swapped for a stand-in that answers like System One: one request
-- carrying every question, one reply with an answer per question id. The reply
-- goes through the C codec, so a malformed one is an error, not a number.
do
  kv = {}
  local posts, real_post = {}, lj.post
  local reply_with = "code_bug"
  lj.post = function(url, body, timeout)
    local req = json.decode(body)
    posts[#posts + 1] = { url = url, body = req }
    if reply_with == "garbage" then return 200, "{\"answers\": {\"f\": {\"type\": \"choice\"}}}" end
    local answers = {}
    for id, q in pairs(req.questions) do
      if q.type == "choice" then
        local probs = {}
        for name in pairs(q.criteria) do probs[name] = 0 end
        probs[reply_with] = 0.97
        local other = next(q.criteria)
        if other == reply_with then other = next(q.criteria, other) end
        probs[other] = 0.03
        answers[id] = { type = "choice", choice = reply_with, confidence = 0.97, probabilities = probs }
      elseif q.type == "noul" then
        answers[id] = { type = "noul", noul = 0.9 }
      end
    end
    return 200, json.encode{ model = "local-systemone", answers = answers }
  end

  judge.set_local("http://127.0.0.1:9/v1/systemone")
  eq(lj.wire(), "systemone", "a /systemone url implies the System One wire")
  eq(lj.endpoint(), "http://127.0.0.1:9/v1/systemone", "the url is the endpoint as given")
  judge.set_local("http://127.0.0.1:9/v1", nil, "systemone")
  eq(lj.wire(), "systemone", "the wire can be named explicitly")
  eq(lj.endpoint(), "http://127.0.0.1:9/v1/systemone", "...and the endpoint follows it")
  ok(judge.set_local("http://127.0.0.1:9/v1", nil, "grpc") == nil, "an unknown wire is refused")
  ok(judge.describe():find("systemone", 1, true), "describe names the wire")

  ladder.rand = function() return 1 end
  ladder.set_enabled("coding.verify", true)
  local a, m = judge.jev_only{ state = "x", questions = {
    f = { kind = "choice", options = sites.FAILURES, instructions = "Why did this fail" },
    g = { kind = "noul", instructions = "It is a test failure" } } }
  ok(a and a.f.choice == "code_bug" and a.g.noul == 0.9, "both questions answered in one System One call")
  eq(#posts, 1, "one request for every question")
  eq(m and m.backend, "local", "meta.backend = local")
  eq(m and m.wire, "systemone", "meta.wire = systemone")
  ok(posts[1].body.state ~= nil and posts[1].body.questions.f.type == "choice", "the body is the System One request")

  local cls, meta = sites.classify_failure("t", "[exit=1]\nassertion failed: expected 3 got 4")
  eq(cls, "code_bug", "a ladder decision answered over the System One wire, with no key")
  eq(meta and meta.tier, "jev", "...on the jev tier")

  reply_with = "garbage"
  cls = sites.classify_failure("t", "[exit=1]\nassertion failed: expected 3 got 4")
  eq(cls, nil, "a reply the codec rejects falls through")

  lj.post = real_post
  judge.set_local("off")
  eq(lj.wire(), "logprobs", "forgetting the judge forgets its wire")
end

-- ---- the stand-in server ------------------------------------------------------------
local p = io.popen("command -v python3")
local py = p and p:read("l")
if p then p:close() end
if not py or py == "" then
  io.write(string.format("judge_local: %d passed, %d failed (server part skipped: no python3)\n", passed, failed))
  bog.store.kv_get, bog.store.kv_set = real_get, real_set
  os.exit(failed > 0 and 1 or 0)
end

local dir = assert(uv.fs_mkdtemp((os.getenv("TMPDIR") or "/tmp"):gsub("/+$", "") .. "/bog-judge-local-XXXXXX"))
local function q(s) return "'" .. s:gsub("'", "'\\''") .. "'" end
local log = dir .. "/requests.jsonl"
do
  local f = assert(io.open(dir .. "/script.json", "w"))
  f:write(json.encode{
    -- coding.verify's options sorted: build_error A, code_bug B, environment C, flaky D
    routes = {
      { match = "expected 3 got 4", top = { { "B", 0.95 }, { "A", 0.03 } } },
      { match = "mystery", top = { { "B", 0.4 }, { "D", 0.35 }, { "A", 0.25 } } },
      { match = "server error", status = 500 },
    },
    default = { top = { { "A", 1.0 } } },
  })
  f:close()
end
local srv = io.popen(string.format("python3 %s %s 30 %s",
  q(uv.cwd() .. "/tests/fixtures/http/logprobs_server.py"), q(log), q(dir .. "/script.json")), "r")
local port = tonumber(srv:read("l"))
assert(port, "stand-in local judge started")
local base = "http://127.0.0.1:" .. port .. "/v1"

local function jev_row(meta)
  for _, r in ipairs(meta and meta.tried or {}) do if r.tier == "jev" then return r end end
end

local function requests()
  local out, f = {}, io.open(log, "r")
  if not f then return out end
  for line in f:lines() do out[#out + 1] = json.decode(line) end
  f:close()
  return out
end

kv = {}
judge.set_local(base, "judge-model")
ladder.rand = function() return 1 end -- no agreement samples
ladder.set_enabled("coding.verify", true)

do
  local a, m = judge.jev_only{ state = "assertion failed: expected 3 got 4",
    questions = { f = { kind = "choice", options = sites.FAILURES, instructions = "Why did this fail" } } }
  ok(a and a.f.choice == "code_bug", "jev_only answers from the local judge: " .. tostring(a and a.f.choice))
  eq(m and m.backend, "local", "meta.backend = local")
  local r = requests()
  local body = r[#r] and r[#r].body
  ok(body and body.logprobs == true and body.max_tokens == 1, "one-token request with logprobs")
  eq(body and body.model, "judge-model", "the configured model is sent")
  eq(r[#r] and r[#r].path, "/v1/chat/completions", "posted to chat/completions")
end

do
  local cls, meta = sites.classify_failure("t", "[exit=1]\nassertion failed: expected 3 got 4")
  eq(cls, "code_bug", "a ladder decision answered by the local judge")
  eq(meta and meta.tier, "jev", "...on the jev tier")
end

do
  -- 0.4 top share is far below coding.verify's 0.85: falls through to "unclassified"
  local cls, meta = sites.classify_failure("t", "[exit=1]\nmystery")
  eq(cls, nil, "an unsure local judge falls through")
  ok(jev_row(meta) and jev_row(meta).outcome == "below threshold", "...recorded as below threshold")
end

do
  local cls = sites.classify_failure("t", "[exit=1]\nserver error")
  eq(cls, nil, "an HTTP error from the local judge falls through")
end

do
  judge.set_local("http://127.0.0.1:9/v1")
  local cls, meta = sites.classify_failure("t", "[exit=1]\nassertion failed: expected 3 got 4")
  eq(cls, nil, "an unreachable local judge falls through")
  ok(jev_row(meta) and jev_row(meta).info, "...with the error kept in meta.tried")
end

eq(hosted_calls, 0, "the hosted backend was never called")

pcall(http.request, { url = "http://127.0.0.1:" .. port .. "/quit", timeout = 2 })
srv:close()
bog.typesafe.available, bog.typesafe.ask = real_available, real_ask
bog.store.kv_get, bog.store.kv_set = real_get, real_set
io.write(string.format("judge_local: %d passed, %d failed\n", passed, failed))
if failed > 0 then os.exit(1) end
