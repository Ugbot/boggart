-- model_hooks.lua -- the hooks a cost/key broker extension needs around every
-- model request (BBONE-80, BBONE-149):
--
--   * model:request is asked before each request; false (or {deny=true}) stops
--     it unsent, and a handler that throws stops it too (fail-closed);
--   * model:usage fires once per response with the tokens the endpoint reported;
--   * auth.add_credential_provider picks the credential for each request, ahead
--     of <PROVIDER>_API_KEY and the store; with auth.exclusive nothing else is
--     ever read; a provider's error fails the turn with its message;
--   * the backends: env, sealed store (by name, read in C) and command.
--
-- Driven through the real transport (api.stream_async / run_on) against the
-- stand-in Messages API, which logs each request's credential header.
-- Skipped without python3.
local passed, failed = 0, 0
local function ok(c, n) if c then passed = passed + 1 else failed = failed + 1; io.write("FAIL: ", n, "\n") end end
local function eq(a, b, n) ok(a == b, string.format("%s (got %s, want %s)", n, tostring(a), tostring(b))) end

local p = io.popen("command -v python3")
local py = p and p:read("l")
if p then p:close() end
if not py or py == "" then io.write("model_hooks: skipped (no python3)\n"); os.exit(77) end

bog.store.open()
local uv = require("uv")
local json = require("json")
local sched = require("sched")
bog.sched = bog.sched or sched
local api = bog.api
local events = bog.events
local credentials = require("credentials")

-- A key in the environment that the provider must win over. The request
-- names an uncatalogued key slot, so the default path reads HOOKTEST_API_KEY
-- for this local URL (the catalog registers the `anthropic` slot for the
-- vendor's host only, so ANTHROPIC_API_KEY would be withheld here anyway).
-- ANTHROPIC_API_KEY is set too, and must not appear either.
local ENVKEY = "sk-env-model-hooks-0123456789"
uv.os_setenv("HOOKTEST_API_KEY", ENVKEY)
uv.os_setenv("ANTHROPIC_API_KEY", "sk-ant-model-hooks-env")

local dir = assert(uv.fs_mkdtemp((os.getenv("TMPDIR") or "/tmp"):gsub("/+$", "") .. "/bog-model-hooks-XXXXXX"))
local function q(s) return "'" .. s:gsub("'", "'\\''") .. "'" end
local srv, port
local log = dir .. "/requests.jsonl"
do
  srv = io.popen(string.format("python3 %s %s 60", q(uv.cwd() .. "/tests/fixtures/http/messages_server.py"), q(log)), "r")
  port = tonumber(srv:read("l"))
  assert(port, "stand-in model started")
end
local function lines(path)
  local out = {}
  local f = io.open(path, "r")
  if not f then return out end
  for l in f:lines() do out[#out + 1] = l end
  f:close()
  return out
end
local function nreq() return #lines(log) end
-- json.null for an absent header becomes nil, so "not sent" reads as nil
local function last_auth()
  local l = lines(log .. ".auth")
  local t = l[#l] and json.decode(l[#l]) or {}
  for k, v in pairs(t) do if v == json.null then t[k] = nil end end
  return t
end

-- key_slot makes the default path send HOOKTEST_API_KEY, so "the provider
-- won" is a real contest, not a default.
local RT = { url = "http://127.0.0.1:" .. port, wire = "anthropic", model = "m", key_slot = "hooktest" }
local BODY = { model = "m", max_tokens = 10, stream = true, messages = { { role = "user", content = "hi" } } }
local function call()
  return pcall(sched.drive, function() return api.stream_async(BODY, nil, nil, RT) end)
end
local function reset()
  events.clear(); credentials.clear(); credentials.forget(); auth.exclusive = nil
end

-- ---- baseline: no hooks, the environment key goes out ---------------------------
do
  reset()
  local okc, err = call()
  ok(okc, "a plain request succeeds (" .. tostring(err) .. ")")
  eq(last_auth()["x-api-key"], ENVKEY, "with no provider, ANTHROPIC_API_KEY is sent")
end

-- ---- model:request veto: the request is never sent ----------------------------
do
  reset()
  local asked
  events.on("model:request", function(_, d) asked = d; return false, "cap" end)
  local before = nreq()
  local okc, err = call()
  ok(not okc, "a vetoed request fails")
  eq(type(err) == "table" and err.kind, "vetoed", "the failure is typed vetoed")
  ok(tostring(err):find("cap", 1, true), "and carries the hook's reason (" .. tostring(err) .. ")")
  eq(nreq(), before, "0 requests reached the endpoint")
  ok(asked and asked.model == "m" and asked.provider == "local"
     and type(asked.est_input_tokens) == "number" and asked.est_input_tokens > 0,
     "the hook saw model, provider and an input estimate")

  -- {deny=true, reason=} is the other spelling
  reset()
  events.on("model:request", function() return { deny = true, reason = "over budget" } end)
  okc, err = call()
  ok(not okc and tostring(err):find("over budget", 1, true), "{deny=true, reason} vetoes too")

  -- fail-closed: a handler that throws stops the request
  reset()
  events.on("model:request", function() error("ledger offline") end)
  before = nreq()
  okc, err = call()
  ok(not okc and err.kind == "vetoed", "a throwing model:request handler refuses (" .. tostring(err) .. ")")
  eq(nreq(), before, "...and nothing was sent")

  -- a handler with no opinion lets it through
  reset()
  events.on("model:request", function() end)
  okc = call()
  ok(okc, "a handler that returns nothing allows the request")
end

-- ---- the veto stops a whole turn through run_on -------------------------------
do
  reset()
  events.on("model:request", function() return false, "cap" end)
  local before = nreq()
  local sess = { id = 9101, model = "m", messages = {} }
  -- the turn's model loop runs on a worker actor (agent_free_main); the
  -- hooks registered here still decide its requests
  local main0 = api.main_turns
  local okc, err = pcall(sched.drive, function()
    return api.run_on(sess, "hello", nil, { route = RT,
      system = function() return "" end, tools = function() return {} end })
  end)
  ok(not okc, "the turn stops")
  ok(tostring(err):find("cap", 1, true), "with the veto's reason (" .. tostring(err) .. ")")
  eq(nreq(), before, "a vetoed turn sends 0 requests")
  eq(api.main_turns, main0, "the vetoed turn ran on a worker actor, not on main")
end

-- ---- model:usage: one per response, with the endpoint's counts ----------------
do
  reset()
  local got = {}
  events.on("model:usage", function(_, d) got[#got + 1] = d end)
  local okc = call()
  ok(okc, "request ok")
  okc = call()
  eq(#got, 2, "one model:usage per response")
  -- the stand-in reports input_tokens = 100, output_tokens = 1
  eq(got[1] and got[1].input_tokens, 100, "input_tokens matches the response")
  eq(got[1] and got[1].output_tokens, 1, "output_tokens matches the response")
  eq(got[1] and got[1].model, "m", "model is named")
  eq(got[1] and got[1].attempt, 1, "attempt is 1 when nothing was retried")
end

-- ---- credential providers ------------------------------------------------------
do
  reset()
  auth.add_credential_provider(function() return "k1" end, "fixed")
  auth.exclusive = true
  local okc, err = call()
  ok(okc, "a provider's key authenticates the request (" .. tostring(err) .. ")")
  eq(last_auth()["x-api-key"], "k1", "x-api-key is the provider's k1 despite *_API_KEY in the environment")

  -- the provider sees what it is choosing for
  reset()
  local seen
  auth.add_credential_provider(function(req) seen = req end)
  call()
  ok(seen and seen.model == "m" and seen.provider == "local" and seen.url:find(tostring(port), 1, true),
     "the provider is asked with model, provider and url")
  eq(last_auth()["x-api-key"], ENVKEY, "a provider with no opinion falls back to the default")

  -- exclusive with no answer: fail, never the environment
  reset()
  auth.exclusive = true
  local before = nreq()
  okc, err = call()
  ok(not okc and tostring(err):find("exclusive", 1, true), "exclusive with no provider answer fails (" .. tostring(err) .. ")")
  eq(nreq(), before, "...before anything is sent")

  -- an error from the provider fails the turn with its message
  reset()
  auth.add_credential_provider(function() error("denied") end)
  before = nreq()
  local sess = { id = 9102, model = "m", messages = {} }
  okc, err = pcall(sched.drive, function()
    return api.run_on(sess, "hello", nil, { route = RT,
      system = function() return "" end, tools = function() return {} end })
  end)
  ok(not okc and tostring(err):find("denied", 1, true), "a provider's error fails the turn with 'denied' (" .. tostring(err) .. ")")
  ok(not tostring(err):find("credentials.lua", 1, true), "without a source position in the message")
  eq(nreq(), before, "a refused credential sends nothing")

  -- nil, "reason" refuses the same way
  reset()
  auth.add_credential_provider(function() return nil, "no key for you" end)
  okc, err = call()
  ok(not okc and tostring(err):find("no key for you", 1, true), "nil, reason refuses")

  -- removal
  reset()
  local h = auth.add_credential_provider(function() return "k2" end)
  ok(auth.remove_credential_provider(h), "a provider can be removed")
  call()
  eq(last_auth()["x-api-key"], ENVKEY, "after removal the default key is used again")

  -- the OpenAI wire gets a Bearer header from the same provider
  reset()
  auth.add_credential_provider(function() return "k3" end)
  local ort = { url = RT.url .. "/v1", wire = "openai", model = "m" }
  okc, err = pcall(sched.drive, function() return api.stream_async(BODY, nil, nil, ort) end)
  ok(okc, "openai wire request ok (" .. tostring(err) .. ")")
  eq(last_auth()["authorization"], "Bearer k3", "the openai wire carries the provider's key as a Bearer")
end

-- ---- backends --------------------------------------------------------------------
do
  -- env: a named variable, keyed by provider
  reset()
  uv.os_setenv("TEAM_A_MODEL_KEY", "k-env-team-a")
  auth.add_credential_provider(credentials.env{ ["local"] = "TEAM_A_MODEL_KEY" })
  auth.exclusive = true
  ok(call(), "env backend request ok")
  eq(last_auth()["x-api-key"], "k-env-team-a", "env backend sends the named variable")

  reset()
  auth.add_credential_provider(credentials.env("NO_SUCH_MODEL_KEY_VAR"))
  local okc, err = call()
  ok(not okc and tostring(err):find("NO_SUCH_MODEL_KEY_VAR", 1, true), "an unset variable is a refusal naming it")

  -- a provider with no entry for this provider name has no opinion
  reset()
  auth.add_credential_provider(credentials.env{ deepseek = "TEAM_A_MODEL_KEY" })
  call()
  eq(last_auth()["x-api-key"], ENVKEY, "a backend with no entry for the provider defers")

  -- sealed store: referenced by name; the value is read in C
  local st = auth.storage and auth.storage() or {}
  local okset, why = auth.set_secret("MODEL_HOOKS_TEAM", "k-sealed-team")
  if okset then
    reset()
    auth.add_credential_provider(credentials.store("MODEL_HOOKS_TEAM"))
    auth.exclusive = true
    okc, err = call()
    ok(okc, "store backend request ok (" .. tostring(err) .. ")")
    eq(last_auth()["x-api-key"], "k-sealed-team", "store backend sends the sealed secret"
       .. (st.crypto and " (sealed)" or " (plaintext build)"))
    auth.set_secret("MODEL_HOOKS_TEAM", "")
  else
    ok(false, "could not set a secret in the test store: " .. tostring(why))
  end
  reset()
  auth.add_credential_provider(credentials.store("MODEL_HOOKS_MISSING"))
  okc, err = call()
  ok(not okc and tostring(err):find("MODEL_HOOKS_MISSING", 1, true), "a missing secret is a refusal naming it")

  -- command: an external reference; the last non-empty line is the key
  if package.config:sub(1, 1) == "/" then
    reset()
    auth.add_credential_provider(credentials.command("printf 'warning: noise\\nk-cmd\\n'"))
    ok(call(), "command backend request ok")
    eq(last_auth()["x-api-key"], "k-cmd", "command backend sends the command's last line")

    reset()
    auth.add_credential_provider(credentials.command("exit 3"))
    okc, err = call()
    ok(not okc and tostring(err):find("exit 3", 1, true), "a failing command refuses (" .. tostring(err) .. ")")
  end
end

-- a key with a line break would forge a second header: C refuses to attach it
do
  reset()
  auth.add_credential_provider(function() return "k\r\nx-evil: 1" end)
  call()
  local a = last_auth()
  ok(a["x-api-key"] == nil, "a key with CR/LF is not sent")
end

reset()
pcall(http.request, { url = "http://127.0.0.1:" .. port .. "/quit", timeout = 2 })
srv:close()
os.remove(log); os.remove(log .. ".paths"); os.remove(log .. ".auth")
uv.fs_rmdir(dir)

io.write(string.format("model_hooks: %d passed, %d failed\n", passed, failed))
if failed > 0 then os.exit(1) end
