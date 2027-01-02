-- api.lua -- Anthropic Messages API client and the agent turn loop.
--
-- One transport: stream_async -- non-blocking (http.begin + yield("io", req)),
-- driven by the cooperative scheduler. EVERY turn is a scheduler coroutine on
-- the unified libuv loop -- REPL, one-shot, headless, cTUI and swarm alike --
-- so a turn never blocks the loop and nothing ever blocks user input. (The old
-- blocking stream_once + http.request path was retired once curl moved onto uv;
-- see docs/async.md.)
-- The turn loop is parameterized over a session object + opts, so the default
-- agent (bog.session) and swarm agents (own session, own tools/system) run the
-- identical loop.
local json = require("json")
local events = require("events")
local util = require("util")
local window = require("window")
local images = require("images")
local servertools = require("servertools")
local credentials = require("credentials")
local M = {}

local cached_headers = nil
-- A local server's self-reported settings (/props), by base_url. Warmed once per
-- endpoint from the turn path and read cheaply everywhere else; cleared with the
-- rest of the auth cache when the endpoint changes.
local props_cache = {}

-- Where to send the request.
--
-- ANTHROPIC_BASE_URL is the same variable the official SDKs honour, so
-- anything that already speaks the Messages API works without further
-- configuration -- a proxy, a gateway, or a local engine. DwarfStar (ds4) is
-- the interesting case: `ds4-server` exposes /v1/messages directly, so
--
--   ANTHROPIC_BASE_URL=http://127.0.0.1:8000 ./boggart "..."
--
-- runs the whole harness against a model on this machine, which is also how
-- you exercise the agent loop with no network and no per-token cost.
-- base_url and model are configuration and live in the C-side credential store
-- (src/lauth.c) alongside the key, which Lua cannot read. auth.base_url()
-- already applies the environment-wins precedence.
-- Which wire protocol the endpoint speaks. Both a local ds4-server (Anthropic
-- Messages) and a local llama.cpp (OpenAI chat-completions) resolve to the
-- "local" provider, so the address alone can't tell them apart -- this is an
-- explicit setting (auth.wire / `/auth wire` / ANTHROPIC_WIRE), defaulting to
-- Anthropic so nothing existing changes.
local function wire()
  local ok, w = pcall(auth.wire)
  return (ok and w) or "anthropic"
end
M.wire = wire

-- The URL a request goes to. Both arguments default to the configured endpoint
-- and wire, so every existing caller is unchanged; a ROUTE (lua/route.lua)
-- passes its own so one turn can talk to a different server than the next.
local function endpoint(base, w)
  base = base or auth.base_url()
  w = w or wire()
  if w == "openai" then
    -- OpenAI-compatible: POST <base>/v1/chat/completions. Accept a bare origin,
    -- a base already ending in /v1, or the full path, so the user doesn't have
    -- to remember the exact suffix.
    if not base or base == "" then base = "https://api.openai.com" end
    base = base:gsub("/+$", "")
    if base:match("/chat/completions$") then return base end
    if base:match("/v1$") then return base .. "/chat/completions" end
    return base .. "/v1/chat/completions"
  end
  if w == "responses" then
    -- OpenAI's modern Responses API: POST <base>/v1/responses.
    if not base or base == "" then base = "https://api.openai.com" end
    base = base:gsub("/+$", "")
    if base:match("/responses$") then return base end
    if base:match("/v1$") then return base .. "/responses" end
    return base .. "/v1/responses"
  end
  if not base or base == "" then return "https://api.anthropic.com/v1/messages" end
  base = base:gsub("/+$", "")
  -- Accept either a bare origin or a full messages URL, so callers do not have
  -- to remember which one this wants.
  if base:match("/v1/messages$") then return base end
  return base .. "/v1/messages"
end
M.endpoint = endpoint

-- What model this run is actually talking to, resolved exactly the way a real
-- request resolves it, so nothing that displays it can drift from what is sent:
--   * the model is sess.model -- the field the request body carries (see
--     stream() below); auth.model() is only the persisted default that seeds a
--     new session, so it is the fallback, not the answer.
--   * the endpoint is the one run_on resolves for that session: a catalogued
--     model goes to its own provider, a preset to its url, anything else to the
--     configured endpoint (route.resolve).
--   * the provider and local/remote verdict come from that endpoint:
--     auth.provider(url) derives "local" (an address or a port, i.e. your own
--     server) from a named vendor ("deepseek", "anthropic").
-- One source of truth for the status bar, the /model command and doctor.
-- sess: the session asked about; the current one by default.
function M.status(sess)
  sess = sess or (bog and bog.session)
  local r = require("route").resolve(sess and (sess.route or sess.model))
  local ep = endpoint(r.url, r.wire)
  local host = ep:match("^%a[%w+.-]*://([^/]+)") or ep
  local at = auth.provider(r.url)
  return {
    model    = (sess and sess.model) or auth.model() or "?",
    provider = (at ~= "local" and r.provider) or at,
    is_local = (at == "local"),
    endpoint = ep,
    host     = host,
    has_key  = auth.has_key(r.key_slot or at),
  }
end

-- ---- failure classification -------------------------------------------------
--
-- Three kinds of thing go wrong here and they want opposite treatment:
--
--   configuration  no credentials, unreachable endpoint, unknown model. Not a
--                  bug, and a stack traceback is actively unhelpful -- the user
--                  needs to be told what to set. Never retried.
--   transient      429, 5xx, a dropped connection. Retried with backoff before
--                  the user ever hears about it.
--   request        400s we caused. Surfaced with the server's own explanation,
--                  which is usually specific and useful.
--
-- Errors are tables with __tostring so every existing `tostring(err)` site
-- renders the human message, while callers that want to branch can look at
-- .kind. `fatal` marks the ones where retrying or continuing is pointless --
-- the swarm scheduler stops on those rather than failing every agent in turn
-- with the same message.
M.ERR = {
  auth        = "auth",
  endpoint    = "endpoint",
  model       = "model",
  bad_request = "bad_request",
  rate_limit  = "rate_limit",
  overloaded  = "overloaded",
  server      = "server",
  stream      = "stream",
  -- a request that cannot be made to fit the model's context window
  context_window = "context_window",
  -- a model:request hook refused the request before it was sent
  vetoed      = "vetoed",
}

local ERRMT = {
  __tostring = function(e)
    if e.hint and e.hint ~= "" then return e.message .. "\n\n" .. e.hint end
    return e.message
  end,
}

local function fail(kind, message, opts)
  opts = opts or {}
  error(setmetatable({
    boggart_error = true, kind = kind, message = message,
    hint = opts.hint, retryable = opts.retryable or false,
    fatal = opts.fatal or false, status = opts.status,
    window = opts.window, prompt = opts.prompt,
  }, ERRMT), 0)
end
M.fail = fail

function M.is_error(e) return type(e) == "table" and e.boggart_error == true end

-- Drop the cached auth headers. Needed after /auth changes a credential, or a
-- key set mid-session would not take effect until restart.
function M.forget_auth() cached_headers = nil; props_cache = {} end

-- Turn an HTTP status into one of the kinds above, with the server's body as
-- the detail (it usually says exactly what is wrong).
local classify_status_kind
local function classify_status(status, body)
  -- The status rides on the error so a GUI can quote it in a one-line headline
  -- (M.summarize) without parsing the English message for a number.
  local kind, message, opts = classify_status_kind(status, body)
  opts.status = status
  return kind, message, opts
end

function classify_status_kind(status, body)
  body = tostring(body or "")
  local detail = body:sub(1, 400):gsub("%s+$", "")
  if status == 401 or status == 403 then
    return M.ERR.auth, "The API rejected our credentials (HTTP " .. status .. ").", {
      fatal = true,
      -- Provider-agnostic recovery: `/auth key <k>` works in the REPL and the
      -- cTUI alike and takes effect immediately (no restart). The env var only
      -- helps the default Anthropic endpoint.
      hint = "Fix it with `/auth key <your-key>` (or `/auth show` to inspect).\n" ..
             "For the default Anthropic endpoint you can also set ANTHROPIC_API_KEY.\n" ..
             "Detail: " .. detail,
    }
  elseif status == 404 then
    return M.ERR.model, "The endpoint returned 404 for " .. M.endpoint() .. ".", {
      fatal = true,
      hint = "Usually a wrong model name or base URL.\n" ..
             "Check --model, and that ANTHROPIC_BASE_URL points at a server\n" ..
             "exposing /v1/messages.\nDetail: " .. detail,
    }
  elseif status == 429 then
    return M.ERR.rate_limit, "Rate limited (HTTP 429).", { retryable = true, hint = detail }
  elseif status == 529 or status == 503 then
    return M.ERR.overloaded, "The API is overloaded (HTTP " .. status .. ").",
           { retryable = true, hint = detail }
  elseif status >= 500 then
    return M.ERR.server, "Server error (HTTP " .. status .. ").",
           { retryable = true, hint = detail }
  end
  local limit, prompt = M.context_refusal(body)
  return M.ERR.bad_request, "The API rejected the request (HTTP " .. status .. ").",
         { hint = detail, window = limit, prompt = prompt }
end

-- The window (and the prompt size, when it is given) stated by a provider that
-- refused a request for being too long, or nil for any other refusal:
--   Anthropic   prompt is too long: 230000 tokens > 200000 maximum
--   Anthropic   input length and `max_tokens` exceed context limit: 188240 + 21333 > 200000
--   OpenAI      maximum context length is 128000 tokens. However, your messages
--               resulted in 130000 tokens / you requested 140000 tokens (130000 in the messages, ...)
--   llama.cpp   the request exceeds the available context size, with n_prompt_tokens and
--               n_ctx beside the message, or "(230000 tokens) ... (200000 tokens)" in it
function M.context_refusal(body)
  body = tostring(body or "")
  local function num(x) x = tonumber(x); return x and x > 0 and math.floor(x) or nil end
  local prompt, limit = body:match("prompt is too long: (%d+) tokens > (%d+) maximum")
  if not limit then
    prompt, limit = body:match("exceed context limit: (%d+) %+ %d+ > (%d+)")
  end
  if not limit then
    limit = body:match("maximum context length is (%d+)")
    prompt = limit and (body:match("%((%d+) in the messages") or body:match("resulted in (%d+) tokens")
      or body:match("requested (%d+) tokens"))
  end
  if not limit and body:find("available context size", 1, true) then
    limit = body:match('"n_ctx"%s*:%s*(%d+)') or body:match("available context size %((%d+)")
    prompt = body:match('"n_prompt_tokens"%s*:%s*(%d+)') or body:match("request %((%d+) tokens%)")
  end
  limit = num(limit)
  if not limit then return nil end
  return limit, num(prompt)
end

-- A transport failure: no HTTP status at all. "Couldn't connect" against a
-- configured base URL is nearly always a local server that is not running, so
-- say that rather than reporting a generic network error.
local function transport_error(detail)
  detail = tostring(detail or "unknown")
  -- auth.base_url(), not just the environment variable. The variable was the
  -- only way to set an endpoint when this was written; the studio's settings
  -- and welcome screens store one through auth instead, and auth.base_url()
  -- already applies the environment-wins precedence. Reading only the variable
  -- meant anyone who configured a local model through the GUI got the generic
  -- "network error" instead of the branch below, which tells them their own
  -- server is not answering -- the one message that would have helped.
  local ok, base = pcall(auth.base_url)
  base = ok and base or os.getenv("ANTHROPIC_BASE_URL")
  if base == "" then base = nil end
  local from_env = os.getenv("ANTHROPIC_BASE_URL") ~= nil
  local connect = detail:lower():find("connect", 1, true) ~= nil
  if base and connect then
    return M.ERR.endpoint, "Cannot reach " .. endpoint() .. " (" .. detail .. ").", {
      fatal = true,
      hint = (from_env and "ANTHROPIC_BASE_URL is set, so this is your own endpoint.\n"
                        or "A custom endpoint is configured, so this is your own server.\n")
        .. "Check the server is running and the port is right:\n"
        .. "  curl -s " .. (base:gsub("/+$", "")) .. "/v1/models\n"
        .. (from_env and "Unset ANTHROPIC_BASE_URL to use the Anthropic API instead."
                      or "Clear it with `/auth url` to use the Anthropic API instead."),
    }
  end
  -- No base URL configured: this is the real network, so it may well be a blip.
  return M.ERR.endpoint, "Network error talking to the API (" .. detail .. ").",
         { retryable = not connect, hint = connect
             and "Check your network connection." or nil }
end

M.classify_status = classify_status
M.transport_error = transport_error

-- A failure as two parts: one line someone who has never read a provider's API
-- docs can act on, and the rest -- status line, request id, the raw body, the
-- CLI hint -- for whoever is going to fix it. tostring(err) stays the whole
-- thing for the CLI and logs; a GUI shows the headline and keeps the detail
-- behind a toggle, because raw provider JSON in the face of someone who cannot
-- act on it reads as the application breaking.
--
-- Only the HTTP kinds get new wording. An endpoint, stream or context-window
-- message is already written for a person (it names the address, or says what
-- broke off), so it is its own headline and the hint is the detail.
local HEADLINE = {
  auth        = "API key rejected",
  model       = "Model or endpoint not found",
  bad_request = "The provider refused the request",
  rate_limit  = "Rate limited by the provider -- try again shortly",
  overloaded  = "The provider is overloaded -- try again shortly",
  server      = "The provider had a server error -- not your configuration",
}

function M.summarize(err)
  if not M.is_error(err) then
    local s = tostring(err)
    local first, rest = s:match("^([^\n]*)\n+(.+)$")
    if first and first ~= "" then return first, rest end
    return s, nil
  end
  local head = HEADLINE[err.kind]
  if head then
    if err.status then head = head .. " (HTTP " .. tostring(err.status) .. ")" end
    return head .. ".", tostring(err)
  end
  local hint = err.hint and err.hint ~= "" and err.hint or nil
  return err.message, hint
end

-- Retry policy. Deliberately short and few: a coding agent waiting two minutes
-- on a wedged endpoint is worse than being told promptly. retry_after_max_ms
-- caps how long a server's Retry-After can hold us: a provider asking for an
-- hour is better reported than obeyed.
M.RETRY = { attempts = 4, base_ms = 500, max_ms = 8000, retry_after_max_ms = 60000 }

-- Wait without stalling everyone else. On the sync path a plain sleep is
-- correct. Under the scheduler we arm a uv timer and yield "proc" until it
-- fires, so other agents keep running through the backoff.
local function backoff_wait(ms, async)
  local uv = require("uv")
  if not async or not coroutine.isyieldable() then uv.sleep(ms); return end
  local t = uv.new_timer()
  local done = false
  uv.timer_start(t, ms, 0, function() done = true end)
  while not done do coroutine.yield("proc", t) end
  pcall(uv.close, t)
end

-- `retry_after` is the server's Retry-After in seconds, if it sent one. Retrying
-- sooner than a 429/529 asked only earns another 429, so the wait is the larger
-- of our backoff and the server's ask, capped by RETRY.retry_after_max_ms.
local function retry_delay(attempt, retry_after)
  local ms = math.min(M.RETRY.max_ms, M.RETRY.base_ms * (2 ^ (attempt - 1)))
  -- Jitter so several swarm agents rate-limited at once do not retry in lockstep.
  ms = math.floor(ms * (0.75 + math.random() * 0.5))
  if type(retry_after) == "number" and retry_after > 0 then
    ms = math.max(ms, math.min(M.RETRY.retry_after_max_ms, math.floor(retry_after * 1000)))
  end
  return ms
end
M._retry_delay = retry_delay

-- The content-type/version pair a wire wants. No credential: that is attached
-- in C (see boggart_auth_header_for), and the key never enters this state.
local function base_headers(w)
  return (w == "openai" or w == "responses")
    and { "content-type: application/json" }
    or { "anthropic-version: 2023-06-01", "content-type: application/json" }
end

-- Is this destination one that legitimately needs no credential? A server on
-- this machine generally does not, and failing a working local setup for the
-- wrong reason is worse than sending a request that might 401.
local function is_local_url(url)
  if type(url) ~= "string" then return false end
  return url:match("^https?://127%.0%.0%.1") ~= nil
      or url:match("^https?://localhost") ~= nil
      or url:match("^https?://%[::1%]") ~= nil
      or url:match("^https?://0%.0%.0%.0") ~= nil
end

-- Headers for a request, and the credential PRE-FLIGHT that goes with them.
--
-- `rt` is the resolved route, or nil for the configured endpoint. The
-- distinction matters twice: a routed request needs its own wire (so the cache
-- cannot be shared), and it needs the key for ITS provider -- asking
-- auth.has_key() about the globally configured one would be the wrong question
-- entirely once a fleet spans two providers.
--
-- This function is also where "you have not set a key yet" is caught. An
-- earlier version of the routing change returned early for any routed request
-- and skipped the whole check, so a fresh install stopped saying "No API
-- credentials found" and instead sent a doomed request and printed a raw 401
-- with the provider's JSON in it. That is the difference between configuration
-- advice and an error message, so the check runs on every path.
local function auth_headers(rt)
  if rt then
    local w = rt.wire or wire()
    local h = base_headers(w)
    local slot = rt.key_slot
    if slot and auth.has_key(slot) then return h end
    if not slot and auth.has_key() then return h end
    if is_local_url(rt.url) then return h end
    if not rt.url and auth.base_url() then return h end
    -- Nothing to authenticate with, and somewhere that will want one. Name the
    -- provider and the exact command, because "no credentials" without saying
    -- which of a dozen providers is unhelpful now that there is a catalog.
    local who = rt.provider or rt.name or "this endpoint"
    local envname
    local okc, cat = pcall(require, "catalog")
    if okc and rt.provider then
      local p = cat.provider(rt.provider)
      envname = p and p.env
    end
    fail(M.ERR.auth, "No credentials for " .. tostring(who) .. ".", {
      fatal = true,
      hint = "Set one and boggart will remember it:\n"
        .. "  /auth key <key> " .. tostring(who) .. "\n"
        .. (envname and ("  export " .. envname .. "=...\n") or "")
        .. "\n`boggart models` lists every provider and which ones have a key.",
    })
  end
  if cached_headers then return cached_headers end
  -- OpenAI-compatible servers reject/ignore the anthropic-version header; send
  -- only content-type. A local llama.cpp wants no credential at all, which the
  -- base_url branch below already handles.
  local w = wire()
  local h = base_headers(w)
  -- Note what is NOT here: the key. auth.has_key() answers the only question
  -- this code has, and lhttp.c attaches the header itself from the C-side
  -- store when a request sets `auth = true`. The secret never enters the Lua
  -- state, so it cannot leak through a table the model can read, a log line,
  -- or a generated tool.
  if auth.has_key() then
    -- Nothing to add here: the request itself carries `auth = true` and
    -- lhttp.c appends the header. This branch exists only to say "we do have
    -- a credential, do not fall through to the CLI".
  elseif auth.base_url() then
    -- A self-hosted endpoint generally wants no credential at all. Falling
    -- through to the `ant` CLI here would fail for the wrong reason and hide
    -- what is actually a working local setup.
    cached_headers = h
    return h
  else
    -- No `2>/dev/null`: that is sh redirection syntax, and cmd.exe would hand
    -- it to `ant` as a literal argument. But sys.exec folds stderr into r.out,
    -- so we cannot just trim the whole buffer either -- a warning line would
    -- end up concatenated into the token. Pick the last line that actually
    -- looks like a credential (one run of token characters, no spaces), which
    -- is robust whether or not the tool writes anything to stderr.
    local r = sys.exec("ant auth print-credentials --access-token", 20)
    local tok = ""
    for line in ((r.out or "") .. "\n"):gmatch("(.-)\r?\n") do
      local cand = line:match("^%s*([%w%-%._~%+/=]+)%s*$")
      if cand and #cand >= 16 then tok = cand end
    end
    if r.code == 0 and tok ~= "" then
      h[#h + 1] = "authorization: Bearer " .. tok
      h[#h + 1] = "anthropic-beta: oauth-2025-04-20"
    else
      -- Configuration, not a fault. Say what to do, and mention every route
      -- including the local one -- a user who has ds4 running mostly wants to
      -- be told that pointing at it is an option.
      fail(M.ERR.auth, "No API credentials found.", {
        fatal = true,
        hint = "Set one of these once and boggart will remember it:\n"
          .. "  /auth key sk-...                 store an Anthropic API key\n"
          .. "  /auth url http://127.0.0.1:8000  store a local Anthropic endpoint (e.g. ds4-server)\n"
          .. "  /auth url http://127.0.0.1:8080 + /auth wire openai   a local OpenAI server (llama.cpp)\n"
          .. "\nOr for this shell only:\n"
          .. "  export ANTHROPIC_API_KEY=sk-...\n"
          .. "  export ANTHROPIC_BASE_URL=http://127.0.0.1:8000\n"
          .. "  ant auth login                   sign in with the Anthropic CLI\n"
          .. "\nStored settings live in " .. ((auth and auth.path and auth.path()) or "the auth file")
          .. " (chmod 0600; keys sealed with AES-256-GCM, master key kept apart -- see `boggart doctor`).",
      })
    end
  end
  cached_headers = h
  return h
end

-- Flatten a message's content to text (compaction size + summary extraction).
local function msg_text(m)
  if type(m.content) == "string" then return m.content end
  local parts = {}
  for _, b in ipairs(m.content) do
    if b.type == "text" then parts[#parts + 1] = b.text or ""
    elseif b.type == "tool_use" then parts[#parts + 1] = "[tool_use " .. (b.name or "?") .. "]"
    elseif b.type == "tool_result" then parts[#parts + 1] = tostring(b.content or "")
    elseif servertools.is_server_block(b) then parts[#parts + 1] = servertools.as_text(b) end
  end
  return table.concat(parts, "\n")
end
M.msg_text = msg_text

-- ---- shared SSE decoder ----------------------------------------------------
-- Accumulates streamed content blocks and the stop_reason; on_text (optional)
-- receives text deltas live. feed(chunk) is chunk-boundary safe; finish()
-- returns (assistant_message, stop_reason, stream_err).
--
-- A stream says when it is over: message_stop, [DONE], response.completed. One
-- that began and stopped without that was cut off (a dropped connection, a
-- proxy that gave up), and where the length of the body is the connection's,
-- the transport cannot tell. All three decoders report it as a stream error,
-- so it is retried like one, and half a reply, or a tool call with half its
-- arguments, is never taken for a whole one.
local CUT = "the reply was cut off before it finished"

local function new_decoder(on_text, on_think)
  local blocks, tool_json = {}, {}
  local stop_reason, stream_err, buf = nil, nil, ""
  -- Token usage, so the UI can show what a conversation is costing and how
  -- close it is to the context window. message_start carries the input count,
  -- message_delta the final output count.
  local usage = { input_tokens = 0, output_tokens = 0,
                  cache_read_input_tokens = 0, cache_creation_input_tokens = 0 }
  -- Whether the server reported any usage at all: a stream with none (some
  -- local servers behind this wire) is "not reported", not zero tokens.
  local reported = false
  local began, ended = false, false
  local function take_usage(u)
    if type(u) ~= "table" then return end
    for k in pairs(usage) do
      if type(u[k]) == "number" then usage[k] = u[k]; reported = true end
    end
  end

  local function handle(evt)
    local t = evt.type
    if type(t) == "string" then began = true end
    if t == "message_start" then
      take_usage(evt.message and evt.message.usage)
    elseif t == "content_block_start" then
      local b = {}
      for k, v in pairs(evt.content_block or {}) do b[k] = v end
      blocks[evt.index + 1] = b
    elseif t == "content_block_delta" then
      local idx = evt.index + 1
      local b = blocks[idx]; if not b then b = {}; blocks[idx] = b end
      local d = evt.delta or {}
      if d.type == "text_delta" then
        b.text = (b.text or "") .. (d.text or "")
        if on_text then on_text(d.text or "") end
      elseif d.type == "input_json_delta" then
        tool_json[idx] = (tool_json[idx] or "") .. (d.partial_json or "")
      elseif d.type == "thinking_delta" then
        b.thinking = (b.thinking or "") .. (d.thinking or "")
        if on_think then on_think(d.thinking or "") end   -- live extended-thinking

      elseif d.type == "signature_delta" then
        b.signature = (b.signature or "") .. (d.signature or "")
      end
    elseif t == "content_block_stop" then
      local idx = evt.index + 1
      local b = blocks[idx]
      if b and (b.type == "tool_use" or b.type == "server_tool_use") then
        -- A server call's input streams the same way, and may also arrive
        -- whole in content_block_start (then no delta comes).
        local js = tool_json[idx]
        if js and js ~= "" then
          local ok, parsed = pcall(json.decode, js)
          b.input = (ok and type(parsed) == "table") and parsed or {}
        elseif type(b.input) ~= "table" then
          b.input = {}
        end
      end
      -- Server-side calls and results (web search on the model's servers) run
      -- nowhere here, so this is the only place a front end hears of them:
      -- shown with the reply text, in the order they came.
      if on_text and b and servertools.is_server_block(b) then
        local shown = servertools.render(b)
        if shown then on_text(shown) end
      end
    elseif t == "message_delta" then
      if evt.delta and evt.delta.stop_reason then stop_reason = evt.delta.stop_reason end
      if type(stop_reason) == "string" then ended = true end
      take_usage(evt.usage)
    elseif t == "message_stop" then
      ended = true
    elseif t == "error" then
      stream_err = "api stream error: " .. (evt.error and evt.error.message or "unknown")
    end
  end

  local function feed(chunk)
    buf = buf .. chunk
    while true do
      local nl = buf:find("\n", 1, true)
      if not nl then break end
      local line = buf:sub(1, nl - 1):gsub("\r$", "")
      buf = buf:sub(nl + 1)
      if line:sub(1, 6) == "data: " then
        local data = line:sub(7)
        if data ~= "" and data ~= "[DONE]" then
          local ok, evt = pcall(json.decode, data)
          if ok and type(evt) == "table" then handle(evt) end
        end
      end
    end
  end

  local function finish()
    local maxidx = 0
    for k in pairs(blocks) do if k > maxidx then maxidx = k end end
    local content = {}
    for i = 1, maxidx do if blocks[i] then content[#content + 1] = blocks[i] end end
    if #content == 0 then content[1] = { type = "text", text = "" } end
    if began and not ended then stream_err = stream_err or CUT end
    -- usage rides on the message but is not part of the wire format we send
    -- back, so api.run_on strips it before the message joins the transcript.
    -- nil when the server reported none.
    return { role = "assistant", content = content, usage = reported and usage or nil },
           stop_reason, stream_err
  end

  return { feed = feed, finish = finish }
end

-- ---- OpenAI wire adapter ---------------------------------------------------
-- boggart's transcript is Anthropic content-blocks everywhere. To talk to a
-- local OpenAI-compatible server (llama.cpp / vLLM / LM Studio) we translate
-- ONLY at the wire boundary: encode the request body on the way out, decode the
-- SSE on the way back into the same block shape the Anthropic decoder produces.
-- The agent loop, tools, marks and transcript never learn a second format.

-- Anthropic content is a string or a list of blocks; pull the plain text out.
local function text_of(content)
  if type(content) == "string" then return content end
  if type(content) ~= "table" then return "" end
  local parts = {}
  for _, b in ipairs(content) do
    if type(b) == "string" then parts[#parts + 1] = b
    elseif type(b) == "table" and b.type == "text" and b.text then parts[#parts + 1] = b.text end
  end
  return table.concat(parts)
end

-- Anthropic accepts loose JSON-schema type names in tool definitions; OpenAI
-- servers (llama.cpp's grammar converter especially) validate strictly and 400
-- on anything non-standard. Normalise every `type` in a tool's schema to the
-- canonical JSON-schema name, deep-copying so the shared tool definitions the
-- Anthropic path uses are never mutated.
local SCHEMA_TYPE = {
  bool = "boolean", boolean = "boolean",
  int = "integer", integer = "integer", long = "integer",
  float = "number", double = "number", number = "number", num = "number",
  str = "string", string = "string", text = "string",
  dict = "object", object = "object", map = "object",
  list = "array", array = "array",
  null = "null", ["nil"] = "null", none = "null",
}
local function norm_schema(s)
  if type(s) ~= "table" then return s end
  local out = {}
  for k, v in pairs(s) do
    if k == "type" and type(v) == "string" then
      out[k] = SCHEMA_TYPE[v:lower()] or v
    elseif k == "type" and type(v) == "table" then
      local t = {}
      for i, x in ipairs(v) do t[i] = (type(x) == "string" and (SCHEMA_TYPE[x:lower()] or x)) or x end
      out[k] = t
    elseif type(v) == "table" then
      out[k] = norm_schema(v)
    else
      out[k] = v
    end
  end
  -- An array with no `items` is legal JSON-schema and Anthropic tolerates it,
  -- but strict OpenAI templates choke: gpt-oss's Jinja does `{% if
  -- param_spec.type == "array" %}{% if param_spec['items'] %}`, and a missing
  -- `items` makes minja throw "Function is not a bool value" -> HTTP 500 on the
  -- whole request. Supply a permissive default so every array is renderable.
  if out.type == "array" and type(out.items) ~= "table" then
    out.items = { type = "string" }
  end
  return out
end

-- ---- Anthropic tool-schema sanitiser ---------------------------------------
-- Anthropic validates every tool's input_schema against JSON Schema draft
-- 2020-12 and 400s the WHOLE request if any ONE is invalid -- and an MCP server
-- (or a model-authored tool) readily emits schemas that are not: a draft-07
-- `$schema` URI, draft-04 boolean `exclusiveMinimum/Maximum`, a property whose
-- value is a bare type string instead of a schema object, a top level that is
-- not an object. The OpenAI/responses wires already dodge this via norm_schema
-- on `parameters`; the Anthropic wire sent `input_schema` verbatim. So one bad
-- tool out of a hundred sank every turn. Normalise to a valid object schema.
--
-- Recursion is limited to keywords whose value is actually a schema (or a list/
-- map of schemas), so ordinary data -- enum values, `required`, examples -- is
-- copied through untouched rather than mistaken for a nested schema.
local ANTHROPIC_SCHEMA_KW  = { items = true, additionalProperties = true,
  ["not"] = true, propertyNames = true, contains = true,
  ["if"] = true, ["then"] = true, ["else"] = true }
local ANTHROPIC_SCHEMA_LIST = { anyOf = true, oneOf = true, allOf = true, prefixItems = true }
local ANTHROPIC_SCHEMA_MAP  = { properties = true, patternProperties = true,
  ["$defs"] = true, definitions = true, dependentSchemas = true }

local function sanitize_schema(s, depth)
  depth = (depth or 0) + 1
  if type(s) ~= "table" then return nil end   -- caller decides how to replace a non-schema
  if depth > 24 then return { type = "object" } end
  local out = {}
  for k, v in pairs(s) do
    if k == "$schema" then
      -- drop: a $schema URI naming another draft is itself a rejection.
    elseif k == "exclusiveMinimum" or k == "exclusiveMaximum" then
      if type(v) == "number" then out[k] = v end -- draft-04 boolean form is dropped
    elseif k == "type" then
      if type(v) == "string" then out[k] = SCHEMA_TYPE[v:lower()] or v
      elseif type(v) == "table" then
        local t = {}
        for i, x in ipairs(v) do t[i] = (type(x) == "string" and (SCHEMA_TYPE[x:lower()] or x)) or x end
        out[k] = t
      else out[k] = v end
    elseif ANTHROPIC_SCHEMA_KW[k] then
      if type(v) == "table" then out[k] = sanitize_schema(v, depth) or { type = "object" }
      else out[k] = v end -- additionalProperties = true/false stays as-is
    elseif ANTHROPIC_SCHEMA_LIST[k] and type(v) == "table" then
      local list = {}
      for i, sub in ipairs(v) do list[i] = sanitize_schema(sub, depth) or { type = "object" } end
      out[k] = list
    elseif (k == "definitions" or ANTHROPIC_SCHEMA_MAP[k]) and type(v) == "table" then
      local m = {}
      for pk, pv in pairs(v) do
        local ps = sanitize_schema(pv, depth)
        if ps == nil then -- a bare "string" shorthand where a schema object is required
          ps = { type = (type(pv) == "string" and (SCHEMA_TYPE[pv:lower()] or "string")) or "string" }
        end
        m[pk] = ps
      end
      out[k == "definitions" and "$defs" or k] = m -- migrate draft-07 definitions
    else
      out[k] = v
    end
  end
  if out.type == "array" and type(out.items) ~= "table" then out.items = { type = "string" } end
  return out
end

-- The tool input_schema Anthropic requires: a valid 2020-12 OBJECT schema.
-- Returns the schema and whether anything material had to be repaired (so the
-- caller can name the offending tool in a log line).
local function sanitize_tool_schema(s)
  local suspect = (type(s) ~= "table") or (s.type ~= nil and s.type ~= "object")
    or s["$schema"] ~= nil
  local out = sanitize_schema(s) or {}
  if out.type ~= "object" then out.type = "object" end
  if type(out.properties) ~= "table" then out.properties = {} end
  return out, suspect
end

-- The assistant-message fields an OpenAI-compatible server reads a prior
-- turn's reasoning from. `reasoning_content` is what the reasoning families'
-- chat templates read (Qwen, DeepSeek, GLM: llama.cpp, SGLang, vLLM's older
-- name); `reasoning` is vLLM's newer name and the routers' (Hugging Face,
-- OpenRouter), which pair it with structured `reasoning_details`.
local REASONING_FIELDS = { reasoning_content = true, reasoning = true }

-- Reasoning to echo on one assistant message: the text, the field to send it
-- in, and any reasoning_details (verbatim). Only UNSIGNED thinking blocks are
-- echoed: a signed one is Anthropic-protocol reasoning, meaningful only to the
-- model that signed it (the Anthropic wire returns it unchanged). A block with
-- no recorded field (a legacy transcript, another unsigned wire) goes back as
-- `reasoning_content`, the field the chat templates read -- unless it carried
-- reasoning_details and no text field, in which case only the details go.
local function openai_reasoning_of(content)
  local parts, details, field = {}, {}, nil
  for _, b in ipairs(content) do
    if type(b) == "table" and b.type == "thinking"
       and (b.signature == nil or b.signature == "") then
      if type(b.thinking) == "string" and b.thinking ~= "" then parts[#parts + 1] = b.thinking end
      if not field and REASONING_FIELDS[b.reasoning_field] then field = b.reasoning_field end
      if type(b.reasoning_details) == "table" then
        for _, d in ipairs(b.reasoning_details) do details[#details + 1] = d end
      end
    end
  end
  local text = table.concat(parts)
  if text ~= "" and not field and #details == 0 then field = "reasoning_content" end
  return text, field, details
end

-- opts.reasoning_echo == false withholds the reasoning fields (a route that
-- rejects unknown message fields; see route.reasoning_echo in lua/catalog.lua).
local function to_openai_body(body, opts)
  local echo = not (opts and opts.reasoning_echo == false)
  local msgs = {}
  local systext = text_of(body.system)
  if systext ~= "" then msgs[#msgs + 1] = { role = "system", content = systext } end

  for _, m in ipairs(body.messages or {}) do
    if type(m.content) == "string" then
      msgs[#msgs + 1] = { role = m.role, content = m.content }
    else
      local textparts, tool_calls, tool_results = {}, {}, {}
      -- images (BBENCH-29): the message's own, and those a tool returned,
      -- which a tool message cannot carry and so follow as a user message
      local imageparts, tool_images = {}, {}
      for _, b in ipairs(m.content or {}) do
        if b.type == "text" then
          textparts[#textparts + 1] = b.text or ""
        elseif b.type == "image" then
          imageparts[#imageparts + 1] = { type = "image_url", image_url = { url = images.data_url(b) } }
        elseif b.type == "tool_use" then
          tool_calls[#tool_calls + 1] = {
            id = b.id, type = "function",
            ["function"] = { name = b.name, arguments = json.encode(b.input or {}) },
          }
        elseif b.type == "tool_result" then
          -- Each tool result is its own message keyed by the call id -- the
          -- OpenAI shape for "here is what that function returned".
          tool_results[#tool_results + 1] = {
            role = "tool", tool_call_id = b.tool_use_id, content = text_of(b.content),
          }
          for _, img in ipairs(images.images_in(b.content)) do
            tool_images[#tool_images + 1] = { type = "image_url", image_url = { url = images.data_url(img) } }
          end
        end
        -- `thinking` blocks ride on the assistant message itself (below).
      end
      if m.role == "assistant" then
        local msg = { role = "assistant", content = table.concat(textparts) }
        if #tool_calls > 0 then msg.tool_calls = tool_calls end
        -- The model's own earlier reasoning goes back to it, in the field it
        -- arrived in: dropping it makes a reasoning model re-derive its plan on
        -- every call of a tool loop.
        if echo then
          local rtext, rfield, rdetails = openai_reasoning_of(m.content)
          if rfield and rtext ~= "" then msg[rfield] = rtext end
          if #rdetails > 0 then msg.reasoning_details = rdetails end
        end
        msgs[#msgs + 1] = msg
      else
        -- A user turn's tool_results answer the previous assistant's tool_calls,
        -- so they must come first, then any actual user text.
        for _, tr in ipairs(tool_results) do msgs[#msgs + 1] = tr end
        if #tool_images > 0 then
          table.insert(tool_images, 1, { type = "text", text = "The image(s) the tool call(s) above returned:" })
          msgs[#msgs + 1] = { role = "user", content = tool_images }
        end
        local t = table.concat(textparts)
        if #imageparts > 0 then
          if t ~= "" then table.insert(imageparts, 1, { type = "text", text = t }) end
          msgs[#msgs + 1] = { role = "user", content = imageparts }
        elseif t ~= "" then msgs[#msgs + 1] = { role = "user", content = t } end
      end
    end
  end

  local out = {
    model = body.model, max_tokens = body.max_tokens,
    messages = msgs, stream = body.stream and true or false,
  }
  if body.stream then out.stream_options = { include_usage = true } end
  if body.temperature then out.temperature = body.temperature end
  -- Sampler extras (llama.cpp's min_p, DRY, XTC, logit_bias, ...): only this
  -- wire forwards them, and only when a caller asked (the story module's
  -- per-book decode settings). Every other wire drops the field.
  if type(body.sampler) == "table" then
    for k, v in pairs(body.sampler) do if out[k] == nil then out[k] = v end end
  end
  -- OpenAI reasoning_effort tops out at "high"; clamp the Anthropic-only xhigh/max.
  if body.reasoning_effort then
    local e = body.reasoning_effort
    out.reasoning_effort = (e == "xhigh" or e == "max") and "high" or e
  end
  if body.tools and #body.tools > 0 then
    local tools = {}
    for _, t in ipairs(body.tools) do
      tools[#tools + 1] = { type = "function", ["function"] = {
        name = t.name, description = t.description,
        parameters = norm_schema(t.input_schema) or { type = "object" },
      } }
    end
    out.tools = tools
    -- Router-forced tool (lua/toolroute.lua): neutral {name=} -> this wire's shape.
    if type(body.tool_choice) == "table" and body.tool_choice.name then
      out.tool_choice = { type = "function", ["function"] = { name = body.tool_choice.name } }
    end
  end
  return out
end

-- Fold one streamed reasoning_details fragment into the accumulated list.
-- Routers stream a detail in pieces sharing an `index` (text deltas, then a
-- signature); pieces of the same index and type are one detail, their string
-- fields concatenated. Identity fields are kept from the first piece. Anything
-- without an index is its own detail.
local DETAIL_ID = { type = true, id = true, format = true, index = true }
local function merge_detail(acc, d)
  if type(d) ~= "table" or d == json.null then return end
  local into
  if d.index ~= nil then
    for i = #acc, 1, -1 do
      if acc[i].index == d.index and acc[i].type == d.type then into = acc[i]; break end
    end
  end
  if not into then
    local copy = {}
    for k, v in pairs(d) do copy[k] = v end
    acc[#acc + 1] = copy
    return
  end
  for k, v in pairs(d) do
    if DETAIL_ID[k] then
      if into[k] == nil then into[k] = v end
    elseif type(v) == "string" and type(into[k]) == "string" then
      into[k] = into[k] .. v
    elseif v ~= json.null or into[k] == nil then
      into[k] = v
    end
  end
end

-- Readable reasoning text carried only inside reasoning_details (a router that
-- sends no plain-text field): the text or summary of each fragment.
local function detail_text(d)
  if type(d) ~= "table" then return "" end
  if type(d.text) == "string" then return d.text end
  if type(d.summary) == "string" then return d.summary end
  return ""
end

-- Decode an OpenAI chat-completions SSE stream into the same (assistant_message,
-- stop_reason, stream_err) the Anthropic decoder returns. delta.content -> text;
-- reasoning -> a thinking block, from delta.reasoning_content (llama.cpp,
-- SGLang, DeepInfra) or delta.reasoning (vLLM, the HF router, OpenRouter), with
-- delta.reasoning_details accumulated alongside; the block records which field
-- the text came in (`reasoning_field`) so to_openai_body can send it back
-- there. delta.tool_calls -> tool_use blocks (name + JSON args arrive in
-- fragments, accumulated by index). A server that ignores stream=true and
-- answers with one chat.completion object is decoded the same way.
-- want_logprobs keeps the content tokens' log-probabilities on the message as
-- `logprobs` = { {token, logprob, bytes} }. Only for a caller that asked: some
-- servers send them unasked, and the turn loop must not carry them into the
-- transcript.
local function new_openai_decoder(on_text, on_think, want_logprobs)
  local text, thinking, tool_acc = "", "", {}
  local logprobs = nil
  local reasoning_field, details = nil, {}
  local stop_reason, stream_err, buf = nil, nil, ""
  local saw_data, whole = false, {}
  local began, ended = false, false   -- see the Anthropic decoder
  local usage = { input_tokens = 0, output_tokens = 0,
                  cache_read_input_tokens = 0, cache_creation_input_tokens = 0 }
  local reported = false   -- see the Anthropic decoder: none reported is not zero
  local FINISH = { stop = "end_turn", length = "max_tokens",
                   tool_calls = "tool_use", content_filter = "end_turn" }

  local function handle(evt)
    if type(evt) ~= "table" then return end
    if type(evt.usage) == "table" and evt.usage ~= json.null then
      reported = true
      -- OpenAI reports cached (and, on ds4's OpenAI shape, written) tokens as a
      -- SUBSET of prompt_tokens. Split into the disjoint fresh/read/write buckets
      -- Anthropic already uses, so pricing (input @1x + read @0.1x + write @1.25x)
      -- never double-counts. Standard OpenAI omits cache_write_tokens -> 0.
      local d = evt.usage.prompt_tokens_details
      local cached = (type(d) == "table" and type(d.cached_tokens) == "number" and d.cached_tokens) or 0
      local written = (type(d) == "table" and type(d.cache_write_tokens) == "number" and d.cache_write_tokens) or 0
      usage.cache_read_input_tokens = cached
      usage.cache_creation_input_tokens = written
      if type(evt.usage.prompt_tokens) == "number" then
        usage.input_tokens = math.max(0, evt.usage.prompt_tokens - cached - written)
      end
      if type(evt.usage.completion_tokens) == "number" then usage.output_tokens = evt.usage.completion_tokens end
      -- Reasoning tokens are a SUBSET of completion_tokens (already counted
      -- in output_tokens); recorded separately so a report can say how much
      -- of the output was thinking.
      local cd = evt.usage.completion_tokens_details
      if type(cd) == "table" and type(cd.reasoning_tokens) == "number" then
        usage.reasoning_tokens = cd.reasoning_tokens
      end
    end
    if evt.error then
      stream_err = "api stream error: " .. (type(evt.error) == "table" and evt.error.message or tostring(evt.error))
      return
    end
    local ch = type(evt.choices) == "table" and evt.choices[1]
    if type(ch) ~= "table" then return end
    began = true
    -- A whole (non-streamed) message carries complete values: its details are
    -- taken verbatim rather than merged as fragments.
    local whole_msg = type(ch.delta) ~= "table" and type(ch.message) == "table"
    local d = (type(ch.delta) == "table" and ch.delta) or (whole_msg and ch.message) or {}
    if type(d.content) == "string" and d.content ~= "" then
      text = text .. d.content
      if on_text then on_text(d.content) end
    end
    local lp = want_logprobs and type(ch.logprobs) == "table" and ch.logprobs.content
    if type(lp) == "table" then
      logprobs = logprobs or {}
      for _, t in ipairs(lp) do
        if type(t) == "table" and type(t.token) == "string" and type(t.logprob) == "number" then
          logprobs[#logprobs + 1] = { token = t.token, logprob = t.logprob,
                                      bytes = type(t.bytes) == "table" and t.bytes or nil }
        end
      end
    end
    -- One delta's reasoning text, from whichever field this server uses. Some
    -- servers send both names with the same text; take one, never both.
    local piece, field = nil, nil
    if type(d.reasoning_content) == "string" and d.reasoning_content ~= "" then
      piece, field = d.reasoning_content, "reasoning_content"
    elseif type(d.reasoning) == "string" and d.reasoning ~= "" then
      piece, field = d.reasoning, "reasoning"
    end
    if type(d.reasoning_details) == "table" and d.reasoning_details ~= json.null then
      local from_details = {}
      for _, rd in ipairs(d.reasoning_details) do
        if whole_msg then details[#details + 1] = rd else merge_detail(details, rd) end
        from_details[#from_details + 1] = detail_text(rd)
      end
      if not piece then
        local t = table.concat(from_details)
        if t ~= "" then piece = t end
      end
    end
    if piece then
      if field and not reasoning_field then reasoning_field = field end
      thinking = thinking .. piece
      if on_think then on_think(piece) end   -- live: reasoning models stream this first
    end
    if type(d.tool_calls) == "table" then
      for k, tc in ipairs(d.tool_calls) do
        -- `index` is required in a stream; a whole message omits it, so fall
        -- back to the call's position.
        local i = (tonumber(tc.index) or (k - 1)) + 1
        local acc = tool_acc[i]
        if not acc then acc = { id = nil, name = "", args = "" }; tool_acc[i] = acc end
        if tc.id then acc.id = tc.id end
        local fn = tc["function"]
        if fn then
          if fn.name then acc.name = acc.name .. fn.name end
          if fn.arguments then acc.args = acc.args .. fn.arguments end
        end
      end
    end
    if ch.finish_reason then stop_reason = FINISH[ch.finish_reason] or "end_turn" end
    if type(ch.finish_reason) == "string" then ended = true end
  end

  local function feed(chunk)
    if not saw_data then whole[#whole + 1] = chunk end
    buf = buf .. chunk
    while true do
      local nl = buf:find("\n", 1, true)
      if not nl then break end
      local line = buf:sub(1, nl - 1):gsub("\r$", "")
      buf = buf:sub(nl + 1)
      if line:sub(1, 6) == "data: " then
        saw_data = true; whole = {}
        local data = line:sub(7)
        if data == "[DONE]" then ended = true
        elseif data ~= "" then
          local ok, evt = pcall(json.decode, data)
          if ok then handle(evt) end
        end
      end
    end
  end

  local function finish()
    -- No SSE frame at all: the body may be one chat.completion object.
    if not saw_data and #whole > 0 then
      local ok, evt = pcall(json.decode, table.concat(whole))
      if ok and type(evt) == "table" and type(evt.choices) == "table" then handle(evt); ended = true end
      whole = {}
    end
    if began and not ended then stream_err = stream_err or CUT end
    local content = {}
    if thinking ~= "" or #details > 0 then
      local blk = { type = "thinking", thinking = thinking, reasoning_field = reasoning_field }
      if #details > 0 then blk.reasoning_details = details end
      content[#content + 1] = blk
    end
    if text ~= "" then content[#content + 1] = { type = "text", text = text } end
    local maxi = 0; for i in pairs(tool_acc) do if i > maxi then maxi = i end end
    local had_tool = false
    for i = 1, maxi do
      local acc = tool_acc[i]
      if acc and acc.name ~= "" then
        local ok, parsed = pcall(json.decode, acc.args ~= "" and acc.args or "{}")
        content[#content + 1] = {
          type = "tool_use", id = acc.id or ("call_" .. i), name = acc.name,
          input = (ok and type(parsed) == "table") and parsed or {},
        }
        had_tool = true
      end
    end
    if #content == 0 then content[1] = { type = "text", text = "" } end
    -- If the model emitted tool calls, the Anthropic-side stop_reason MUST be
    -- tool_use or run_tool_round never fires -- force it regardless of what
    -- finish_reason the server sent (some send "stop" alongside tool_calls).
    -- A reply cut at the limit keeps that fact as `cut` (stripped, like
    -- usage, before the message joins the transcript).
    local cut = stop_reason == "max_tokens" or nil
    if had_tool then stop_reason = "tool_use" end
    if not stop_reason then stop_reason = "end_turn" end
    return { role = "assistant", content = content, usage = reported and usage or nil, cut = cut,
             logprobs = logprobs },
           stop_reason, stream_err
  end

  return { feed = feed, finish = finish }
end
M._openai_decoder = new_openai_decoder -- test hook (tests/openai_reasoning.lua)

-- ---- OpenAI Responses API adapter ------------------------------------------
-- The modern OpenAI API (POST /v1/responses). Differs from chat-completions:
-- the system prompt is top-level `instructions`; the transcript is `input`, an
-- array of role messages PLUS `function_call` / `function_call_output` items;
-- tools are FLAT ({type,name,description,parameters}); reasoning effort is
-- `reasoning.effort`; the cap is `max_output_tokens`; and the stream is a TYPED
-- event stream (response.output_text.delta, response.function_call_arguments.
-- delta, response.completed, ...). We translate to/from the same Anthropic block
-- shape as the other wires, so the agent loop is unchanged.
-- Whether `model` reasons on the Responses wire (the o-series, gpt-5 and
-- gpt-oss families): only those accept include=["reasoning.encrypted_content"].
local function responses_reasons(model)
  local id = tostring(model or ""):lower():match("([^/]*)$")
  return id:match("^o%d") ~= nil or id:match("^gpt%-5") ~= nil or id:match("^gpt%-oss") ~= nil
end

-- The model's own reasoning items, to go back to it: with store=false the
-- server keeps nothing between requests, so the encrypted reasoning it handed
-- out is the only way the next request continues the same chain of thought
-- (and keeps the cached prefix) instead of re-deriving the plan after every
-- tool call. Only items from this same model: another model cannot decrypt
-- them (a compaction or a per-call route may send this transcript elsewhere).
local function responses_reasoning_of(content, model)
  local items = {}
  for _, b in ipairs(content) do
    if b.type == "thinking" and type(b.responses_reasoning) == "table"
       and (b.responses_model == nil or b.responses_model == model) then
      for _, it in ipairs(b.responses_reasoning) do
        if type(it) == "table" and type(it.encrypted_content) == "string" then
          items[#items + 1] = { type = "reasoning", id = it.id,
            encrypted_content = it.encrypted_content,
            summary = type(it.summary) == "table" and it.summary or {} }
        end
      end
    end
  end
  return items
end

local function to_responses_body(body, opts)
  local input = {}
  local echo = not (opts and opts.reasoning_echo == false)
  local replayed = false
  for _, m in ipairs(body.messages or {}) do
    if type(m.content) == "string" then
      input[#input + 1] = { role = m.role, content = m.content }
    else
      local textparts, calls, outputs = {}, {}, {}
      local imageparts, tool_images = {}, {}
      for _, b in ipairs(m.content or {}) do
        if b.type == "text" then
          textparts[#textparts + 1] = b.text or ""
        elseif b.type == "image" then
          imageparts[#imageparts + 1] = { type = "input_image", image_url = images.data_url(b) }
        elseif b.type == "tool_use" then
          calls[#calls + 1] = { type = "function_call", call_id = b.id,
            name = b.name, arguments = json.encode(b.input or {}) }
        elseif b.type == "tool_result" then
          outputs[#outputs + 1] = { type = "function_call_output",
            call_id = b.tool_use_id, output = text_of(b.content) }
          for _, img in ipairs(images.images_in(b.content)) do
            tool_images[#tool_images + 1] = { type = "input_image", image_url = images.data_url(img) }
          end
        end
        -- `thinking` blocks go back only as this wire's own reasoning items
        -- (responses_reasoning_of, below). A chat-completions block's text or
        -- reasoning_details is not one, so it is dropped: a session that
        -- switches wire loses nothing it could send.
      end
      -- A reasoning item goes first, as it came out: the server wants the
      -- item it produced it with (the message or the function call) after it.
      if echo and m.role == "assistant" then
        for _, it in ipairs(responses_reasoning_of(m.content or {}, body.model)) do
          input[#input + 1] = it; replayed = true
        end
      end
      -- Order within a turn: the message text, then this turn's function calls,
      -- then (next turn) their outputs. Cross-turn order is preserved by walking
      -- messages in order, so a call always precedes its output.
      local t = table.concat(textparts)
      if #imageparts > 0 and m.role == "user" then
        if t ~= "" then table.insert(imageparts, 1, { type = "input_text", text = t }) end
        input[#input + 1] = { role = "user", content = imageparts }
      elseif t ~= "" then input[#input + 1] = { role = m.role, content = t } end
      for _, c in ipairs(calls) do input[#input + 1] = c end
      for _, o in ipairs(outputs) do input[#input + 1] = o end
      if #tool_images > 0 then
        table.insert(tool_images, 1, { type = "input_text", text = "The image(s) the tool call(s) above returned:" })
        input[#input + 1] = { role = "user", content = tool_images }
      end
    end
  end

  local out = {
    model = body.model, input = input,
    max_output_tokens = body.max_tokens,
    stream = body.stream and true or false, store = false,
  }
  -- store=false keeps nothing server-side (no previous_response_id to chain
  -- on), so ask for the reasoning back, encrypted, to send with the next
  -- request. A model that does not reason refuses the include, hence the
  -- family check; route.reasoning_echo = false withholds it altogether.
  if echo and (replayed or body.reasoning_effort or responses_reasons(body.model)) then
    out.include = { "reasoning.encrypted_content" }
  end
  -- OpenAI routes a request to a cache shard by prefix hash; requests sharing
  -- prompt_cache_key land together, so a session's turns keep hitting the
  -- cache instead of being scattered across machines that never saw the prefix.
  if opts and opts.cache_key then out.prompt_cache_key = opts.cache_key end
  local instructions = text_of(body.system)
  if instructions ~= "" then out.instructions = instructions end
  if body.reasoning_effort then
    local e = body.reasoning_effort
    out.reasoning = { effort = (e == "xhigh" or e == "max") and "high" or e }
  end
  if body.temperature then out.temperature = body.temperature end
  if body.tools and #body.tools > 0 then
    local tools = {}
    for _, t in ipairs(body.tools) do
      tools[#tools + 1] = { type = "function", name = t.name,
        description = t.description, parameters = norm_schema(t.input_schema) or { type = "object" } }
    end
    out.tools = tools
    if type(body.tool_choice) == "table" and body.tool_choice.name then
      out.tool_choice = { type = "function", name = body.tool_choice.name }
    end
  end
  return out
end

-- Decode the Responses typed SSE stream into (assistant_message, stop_reason,
-- stream_err). Each frame is `event: <type>` + `data: {json}`; we read the type
-- from the data object (it carries its own `type`), so only `data:` lines matter.
local function new_responses_decoder(on_text, on_think)
  local text, thinking, tool_acc, order = "", "", {}, {}
  local reasoning = {}   -- the reasoning items, kept whole to send back
  local stop_reason, stream_err, buf = nil, nil, ""
  local usage = { input_tokens = 0, output_tokens = 0,
                  cache_read_input_tokens = 0, cache_creation_input_tokens = 0 }
  local reported = false
  local began, ended = false, false   -- see the Anthropic decoder

  local function handle(evt)
    local t = evt.type
    if type(t) == "string" then began = true end
    if t == "response.output_text.delta" then
      text = text .. (evt.delta or ""); if on_text then on_text(evt.delta or "") end
    elseif t == "response.reasoning_summary_text.delta" or t == "response.reasoning_text.delta" then
      thinking = thinking .. (evt.delta or "")
      if on_think then on_think(evt.delta or "") end   -- live reasoning summary
    elseif t == "response.output_item.added" then
      local it = evt.item
      if type(it) == "table" and it.type == "function_call" then
        local id = it.id or ("item" .. (#order + 1))
        if not tool_acc[id] then order[#order + 1] = id end
        tool_acc[id] = { id = it.call_id, name = it.name or "", args = "" }
      end
    elseif t == "response.function_call_arguments.delta" then
      local acc = tool_acc[evt.item_id]
      if acc then acc.args = acc.args .. (evt.delta or "") end
    elseif t == "response.output_item.done" then
      local it = evt.item
      if type(it) == "table" and it.type == "reasoning" then
        -- Without encrypted_content (a server that ignored the include) the
        -- item is only an id that store=false never kept: nothing to send.
        if type(it.encrypted_content) == "string" and it.encrypted_content ~= "" then
          reasoning[#reasoning + 1] = { id = it.id, encrypted_content = it.encrypted_content,
            summary = type(it.summary) == "table" and it.summary or {} }
        end
      elseif type(it) == "table" and it.type == "function_call" then
        local acc = tool_acc[it.id or evt.item_id]
        if acc then
          acc.id = it.call_id or acc.id
          if it.name and it.name ~= "" then acc.name = it.name end
          if it.arguments and acc.args == "" then acc.args = it.arguments end
        end
      end
    elseif t == "response.completed" or t == "response.incomplete" then
      ended = true
      -- An incomplete response that ran out of output tokens is a reply cut
      -- at the limit; any other reason (a content filter) ends the turn.
      if t == "response.incomplete" then
        local why = evt.response and evt.response.incomplete_details
        why = type(why) == "table" and why.reason or nil
        stop_reason = (why == "max_output_tokens") and "max_tokens" or "end_turn"
      end
      local u = evt.response and evt.response.usage
      if type(u) == "table" then
        reported = true
        -- Responses reports cached tokens as a SUBSET of input_tokens; split into
        -- disjoint fresh/read/write buckets (see the chat decoder note).
        local d = u.input_tokens_details
        local cached = (type(d) == "table" and type(d.cached_tokens) == "number" and d.cached_tokens) or 0
        local written = (type(d) == "table" and type(d.cache_write_tokens) == "number" and d.cache_write_tokens) or 0
        usage.cache_read_input_tokens = cached
        usage.cache_creation_input_tokens = written
        if type(u.input_tokens) == "number" then
          usage.input_tokens = math.max(0, u.input_tokens - cached - written)
        end
        if type(u.output_tokens) == "number" then usage.output_tokens = u.output_tokens end
        local od = u.output_tokens_details   -- a subset of output_tokens, as on chat
        if type(od) == "table" and type(od.reasoning_tokens) == "number" then
          usage.reasoning_tokens = od.reasoning_tokens
        end
      end
    elseif t == "response.failed" or t == "response.error" or t == "error" then
      local msg = (evt.response and evt.response.error and evt.response.error.message)
        or evt.message or "unknown"
      stream_err = "api stream error: " .. tostring(msg)
    end
  end

  local function feed(chunk)
    buf = buf .. chunk
    while true do
      local nl = buf:find("\n", 1, true)
      if not nl then break end
      local line = buf:sub(1, nl - 1):gsub("\r$", "")
      buf = buf:sub(nl + 1)
      if line:sub(1, 6) == "data: " then
        local data = line:sub(7)
        if data == "[DONE]" then ended = true
        elseif data ~= "" then
          local ok, evt = pcall(json.decode, data)
          if ok and type(evt) == "table" then handle(evt) end
        end
      end
    end
  end

  local function finish()
    if began and not ended then stream_err = stream_err or CUT end
    local content = {}
    if thinking ~= "" or #reasoning > 0 then
      local blk = { type = "thinking", thinking = thinking }
      if #reasoning > 0 then blk.responses_reasoning = reasoning end
      content[#content + 1] = blk
    end
    if text ~= "" then content[#content + 1] = { type = "text", text = text } end
    local had_tool = false
    for _, id in ipairs(order) do
      local acc = tool_acc[id]
      if acc and acc.name ~= "" then
        local ok, parsed = pcall(json.decode, acc.args ~= "" and acc.args or "{}")
        content[#content + 1] = { type = "tool_use", id = acc.id or ("call_" .. id),
          name = acc.name, input = (ok and type(parsed) == "table") and parsed or {} }
        had_tool = true
      end
    end
    if #content == 0 then content[1] = { type = "text", text = "" } end
    local cut = stop_reason == "max_tokens" or nil
    if had_tool then stop_reason = "tool_use" elseif not stop_reason then stop_reason = "end_turn" end
    return { role = "assistant", content = content, usage = reported and usage or nil, cut = cut },
           stop_reason, stream_err
  end

  return { feed = feed, finish = finish }
end

-- boggart's effort levels -> Anthropic's output_config.effort. Anthropic accepts
-- low|medium|high|xhigh|max (there is no "minimal"); "high" is the default.
local ANTHROPIC_EFFORT = {
  minimal = "low", low = "low", medium = "medium", high = "high",
  xhigh = "xhigh", max = "max",
}

-- The Anthropic body is mostly the internal body sent as-is (the transcript is
-- already Anthropic-shaped), with three corrections, each of which Anthropic
-- 400s on otherwise (verified against docs.claude.com):
--   * reasoning_effort is an OpenAI-only field. On a Claude model, reasoning
--     depth is controlled by `output_config: {effort: ...}` (adaptive thinking).
--     We translate it and never send `reasoning_effort`. We do NOT send
--     `thinking: {type:"enabled", budget_tokens}` -- that extended-thinking form
--     returns a 400 on the 4.7+/5 family (claude-sonnet-5 et al.).
--   * a `thinking` block WITHOUT a signature is rejected ("thinking.signature:
--     Field required"). Those come from a DIFFERENT model/wire -- gpt-oss / qwen
--     store their reasoning as a thinking block with no Anthropic signature -- so
--     a transcript built on the local model and continued on Sonnet carries them.
--     A real Anthropic thinking block carries a signature and is KEPT.
local _warned_schema = {} -- tool names already reported as repaired, to log each once

-- Claude models that return a 400 for a forced tool_choice ({type="tool"} or
-- {type="any"}): Opus 5.5, Sonnet 5.5, Fable 5.1/5.2, Mythos 5.1/5.2. Matched by
-- id prefix so dated or suffixed ids of the same model match too.
M.NO_FORCED_TOOL = { "^claude%-opus%-5%-5", "^claude%-sonnet%-5%-5", "^claude%-fable%-5%-[12]",
                     "^claude%-mythos%-5%-[12]" }
function M.rejects_forced_tool(model)
  if type(model) ~= "string" then return false end
  for _, p in ipairs(M.NO_FORCED_TOOL) do if model:match(p) then return true end end
  return false
end

-- Does this destination honour Anthropic's cache_control? `flag` is the route's
-- answer from the catalog (a provider's cache_control column, or a spelled-out
-- route): true or false decides. With no answer, only a real Claude model gets
-- it: an arbitrary anthropic-wire server may reject the field or ignore it, and
-- a provider is flagged only once a cache_read has been seen from it.
local function wants_cache_control(model, flag)
  if flag ~= nil then return flag == true end
  return type(model) == "string" and model:match("^claude%-") ~= nil
end
M._wants_cache_control = wants_cache_control

local function to_anthropic_body(body, opts)
  local out = {}
  for k, v in pairs(body) do out[k] = v end
  out.sampler = nil -- OpenAI-wire extras (see to_openai_body); Anthropic rejects unknown fields

  -- Every tool's input_schema must be valid draft-2020-12 or Anthropic 400s the
  -- WHOLE request; MCP servers and model-authored tools readily emit ones that
  -- are not. Normalise each (see sanitize_tool_schema), preserving any other
  -- per-tool fields (e.g. a cache_control breakpoint), and name any offender in
  -- the log once so a bad tool is findable rather than just fatal.
  -- Server-side web search (/websearch anthropic): a Claude model gets the
  -- server tool in place of boggart's web_search, and the search runs on its
  -- servers. Any other model keeps the client tool, which says it cannot search.
  local server_search = opts and opts.server_search
    and type(out.model) == "string" and out.model:match("^claude%-") ~= nil
  local declared = false
  if type(out.tools) == "table" then
    local st, repaired = {}, {}
    for i, t in ipairs(out.tools) do
      if server_search and t.name == "web_search" and t.type == nil then
        st[i] = servertools.search_tool()
        declared = true
        goto next_tool
      end
      if t.type ~= nil and t.input_schema == nil then
        -- already a server tool definition: it has no schema to repair
        st[i] = t
        declared = declared or t.name == "web_search"
        goto next_tool
      end
      local schema, suspect = sanitize_tool_schema(t.input_schema)
      local nt = {}
      for k, v in pairs(t) do nt[k] = v end
      nt.input_schema = schema
      st[i] = nt
      if suspect and t.name and not _warned_schema[t.name] then
        _warned_schema[t.name] = true
        repaired[#repaired + 1] = t.name
      end
      ::next_tool::
    end
    out.tools = st
    if #repaired > 0 and bog and bog.log then
      bog.log("anthropic: normalised invalid tool schema(s) to draft-2020-12: "
        .. table.concat(repaired, ", "))
    end
  end

  -- Router-forced tool (lua/toolroute.lua): neutral {name=} -> Anthropic's shape,
  -- and never without tools to force. Models that refuse forced tool use (a 400
  -- for type "tool"/"any", see M.rejects_forced_tool) get no tool_choice at all:
  -- the default is auto, and the caller's ignored-force retry still applies.
  if out.tool_choice ~= nil then
    local tc = out.tool_choice
    local can = type(tc) == "table" and tc.name and type(out.tools) == "table" and #out.tools > 0
    out.tool_choice = (can and not M.rejects_forced_tool(out.model)) and { type = "tool", name = tc.name } or nil
  end

  local eff = out.reasoning_effort
  out.reasoning_effort = nil
  -- output_config.effort is a Claude feature; only send it to a Claude model, and
  -- not to a Haiku before 5.5 (not in the effort-supported set) or an arbitrary
  -- anthropic-wire endpoint (a local ds4/deepseek server would reject the field).
  if eff and type(out.model) == "string" and out.model:match("^claude%-")
     and (not out.model:find("haiku", 1, true) or out.model:find("haiku%-5")) then
    out.output_config = { effort = ANTHROPIC_EFFORT[eff] or eff }
  end

  -- Automatic prompt caching. Top-level ephemeral caching makes Anthropic
  -- advance a breakpoint to the last cacheable message each turn, so the growing
  -- prefix (tools + system + history) is cached and each turn reads the prior
  -- turn's cache (~0.1x input) instead of re-paying for the whole transcript. It
  -- coexists with the head breakpoint on the DISCIPLINE block (prompt.lua).
  -- Claude models, plus any provider the catalog flags (wants_cache_control);
  -- the OpenAI wire never sees it (its builder flattens system blocks to a
  -- string).
  if wants_cache_control(out.model, opts and opts.cache_control) then
    out.cache_control = { type = "ephemeral" }
  end

  -- Server-tool blocks go back exactly as they came, but only beside the tool
  -- that made them: without it (search switched off or to another provider, a
  -- model without server tools) they become text, so nothing found is lost.
  local src = body.messages or {}
  if not declared then src = servertools.flatten(src) end
  local msgs = {}
  for i, m in ipairs(src) do
    if type(m.content) ~= "table" then
      msgs[i] = m
    else
      local kept, dropped = {}, false
      for _, blk in ipairs(m.content) do
        if type(blk) == "table" and blk.type == "thinking"
           and (blk.signature == nil or blk.signature == "") then
          dropped = true
        else
          kept[#kept + 1] = blk
        end
      end
      if not dropped then
        msgs[i] = m
      else
        -- Never leave an assistant turn with empty content (Anthropic 400s on it).
        if #kept == 0 then kept[1] = { type = "text", text = "..." } end
        local mm = {}; for k, v in pairs(m) do mm[k] = v end
        mm.content = kept
        msgs[i] = mm
      end
    end
  end
  out.messages = msgs
  return out
end

-- ---- the transport (always runs inside a scheduler coroutine) --------------
-- Text deltas to a display callback never end mid-character: a local server
-- can split a multibyte character across two deltas, and a renderer handed
-- half of one shows U+FFFD (or worse, a scrub replaces it). Hold back an
-- incomplete UTF-8 tail until the next delta completes it (src/ljson.c
-- utf8_safe_len, after ds4's utf8_stream_safe_len). -> wrapped fn, flush()
local function utf8_carry(fn)
  local c = require("json").c
  if not fn or not (c and c.utf8_safe_len) then return fn, function() end end
  local pending = ""
  local function feed(t)
    if t == nil or t == "" then return fn(t) end
    local s = pending .. t
    local n = c.utf8_safe_len(s)
    pending = s:sub(n + 1)
    if n > 0 then fn(s:sub(1, n)) end
  end
  local function flush() if pending ~= "" then local p = pending; pending = ""; fn(p) end end
  return feed, flush
end
M._utf8_carry = utf8_carry

-- How long a model request may take. A model stream is not bounded in total: a
-- slow local model, or a long reasoning phase, can stream for many minutes and
-- every token proves it is alive. What ends a request is silence: no byte for
-- `idle` seconds, which also bounds the wait for the first byte (prompt
-- processing on a large context). BOGGART_REQUEST_TIMEOUT (total seconds, 0 =
-- none), BOGGART_IDLE_TIMEOUT and BOGGART_CONNECT_TIMEOUT override.
M.REQUEST_TIMEOUTS = { total = 0, idle = 600, connect = 30 }
local function env_seconds(name, default)
  local v = os.getenv(name)
  if v == nil or v == "" then return default end
  local n = math.tointeger(tonumber(v))
  if not n or n < 0 then
    bog.log(string.format("%s=%q is not a whole number of seconds; using %d", name, v, default))
    return default
  end
  return n
end
function M.request_timeouts()
  local d = M.REQUEST_TIMEOUTS
  return { total = env_seconds("BOGGART_REQUEST_TIMEOUT", d.total),
           idle = env_seconds("BOGGART_IDLE_TIMEOUT", d.idle),
           connect = env_seconds("BOGGART_CONNECT_TIMEOUT", d.connect) }
end

-- The provider a call went to, for usage grouping (BMUX-212): the route's own
-- provider, "local" for a loopback endpoint, else the one its url belongs to
-- (the configured endpoint's when it has none).
local function call_provider(route)
  if type(route) == "table" then
    if type(route.provider) == "string" and route.provider ~= "" then return route.provider end
    local host = type(route.url) == "string" and route.url:match("^%a[%w+.-]*://%[?([^/:%]]+)")
    if host == "127.0.0.1" or host == "localhost" or host == "::1" then return "local" end
  end
  return auth.provider(type(route) == "table" and type(route.url) == "string" and route.url or nil)
end
M._call_provider = call_provider

-- The credential a provider chose for this request (lua/credentials.lua), or
-- nil to let C pick one as before. Asked on every attempt, not once per call,
-- so a provider handing out short-lived tokens can hand a fresh one to a retry.
local function provider_credential(rt, w, url, model)
  if not credentials.active() then return nil end
  local cred, err = credentials.resolve({
    provider = call_provider(rt), model = model, url = url, wire = w,
    key_slot = rt and rt.key_slot or nil, session = events.session_id(),
  })
  if err then fail(M.ERR.auth, err, { fatal = true }) end
  return cred
end

local function stream_async_once(body, on_text, w, on_think, rt, model, want_logprobs)
  local flush_text, flush_think
  on_text, flush_text = utf8_carry(on_text)
  on_think, flush_think = utf8_carry(on_think)
  local dec = (w == "responses" and new_responses_decoder(on_text, on_think))
    or (w == "openai" and new_openai_decoder(on_text, on_think, want_logprobs))
    or new_decoder(on_text, on_think)
  local raw = {}
  local url = endpoint(rt and rt.url, w)
  local cred = provider_credential(rt, w, url, model)
  -- With a provider's credential the pre-flight below has nothing to check
  -- (and must not fall back to the `ant` CLI's token): only the wire headers.
  local hdrs = cred and base_headers(w) or auth_headers(rt)
  -- A provider's own headers, from the catalog (OpenRouter's attribution pair,
  -- for instance). Appended rather than merged: these are additional, and a
  -- provider that needed to REPLACE content-type would be a different problem.
  if rt and type(rt.headers) == "table" then
    local extra = {}
    for _, h in ipairs(hdrs) do extra[#extra + 1] = h end
    for k, v in pairs(rt.headers) do
      extra[#extra + 1] = tostring(k) .. ": " .. tostring(v)
    end
    hdrs = extra
  end
  local tmo = M.request_timeouts()
  local req = http.begin{
    url = url, method = "POST",
    headers = hdrs, auth = not cred,
    -- A provider's choice, attached in C. A sealed secret goes by name, so
    -- its value is read in C and never enters this state.
    auth_key = cred and cred.key or nil,
    auth_secret = cred and cred.secret or nil,
    auth_account = cred and cred.account or nil,
    -- These three tell C which credential to use and how to shape it. The key
    -- itself never comes back here: `key_slot` names a slot, and C refuses the
    -- pair unless the providers table registers that slot for this host. See
    -- boggart_auth_header_for in src/lauth.c.
    wire = rt and rt.wire or nil,
    key_slot = cred and cred.slot or rt and rt.key_slot or nil,
    auth_style = rt and rt.auth or nil,
    body = body, timeout = tmo.total, idle_timeout = tmo.idle,
    connect_timeout = tmo.connect,
  }
  local status, err
  while true do
    coroutine.yield("io", req) -- scheduler pumps curl_multi and resumes us
    local chunk = req:take()
    if chunk ~= "" then
      raw[#raw + 1] = chunk; dec.feed(chunk)
      -- a streaming reply is alive, however long it runs (lua/watchdog.lua)
      if bog and bog.sched and bog.sched.progress then bog.sched.progress() end
    end
    local st, extra = req:status()
    if st == "done" then status = extra; break
    elseif st == "error" then err = extra; break end
  end
  -- Read before close: the handle's response metadata goes with it.
  local info = req.info and req:info() or nil
  local retry_after = info and info.retry_after or nil
  req:close()
  dec.feed("\n")
  local msg, stop, serr = dec.finish()
  -- accepted, then dropped before the first event
  if status == 200 and not err and not serr and #raw == 0 then serr = CUT end
  flush_text(); flush_think()
  return msg, stop, serr, status, err, table.concat(raw), retry_after
end

-- Same policy as the sync path. The backoff yields rather than sleeping, so a
-- rate-limited agent does not stop the others from working.
--
-- A retry starts the reply again, so text already given to on_text comes a
-- second time. rt.no_replay is for a caller that passes the text on and cannot
-- take it back: once any has been handed over, the error is raised instead.
local function stream_async(body_tbl, on_text, on_think, rt)
  local handed = false
  if rt and rt.no_replay then
    local function noting(fn)
      return fn and function(t) if t ~= nil and t ~= "" then handed = true end; return fn(t) end
    end
    on_text, on_think = noting(on_text), noting(on_think)
  end
  -- Belt-and-suspenders: the primary fix scrubs content at ingest, but a
  -- session resumed from the store that was written *before* that fix could
  -- still carry invalid bytes. Scrubbing the fully-encoded body once here
  -- guarantees the outbound request is always valid UTF-8 no matter its
  -- provenance. It is a no-op (a single O(n) scan, no allocation) whenever the
  -- body is already valid, which after the ingest scrub is the normal case.
  local w = (rt and rt.wire) or wire()
  local tbl = M._body_for_wire(w, body_tbl, rt)
  local body = util.to_valid_utf8(json.encode(tbl))
  local model = (type(tbl) == "table" and tbl.model) or (rt and rt.model) or nil
  local provider = call_provider(rt)
  -- model:request: a fail-closed gate before anything is sent. A budget or
  -- policy extension answers false (or {deny=true, reason=}) to stop the
  -- request; a handler that errors or overruns its budget also stops it,
  -- because a cost cap that silently fails open is not a cap. Asked once per
  -- call, not per retry: a retry is the same request, already allowed.
  if events.any("model:request") then
    local veto = events.ask("model:request", {
      session = events.session_id(), model = model, provider = provider,
      route = rt and rt.name or nil, url = rt and rt.url or nil, wire = w,
      est_input_tokens = math.ceil(#body / 4),
    }, { fail_closed = true, false_denies = true })
    if veto == "deny" or (type(veto) == "table" and veto.deny) then
      local why = type(veto) == "table" and veto.reason or "refused by a model:request hook"
      fail(M.ERR.vetoed, tostring(why), { fatal = true })
    end
  end
  for attempt = 1, M.RETRY.attempts do
    local msg, stop, serr, status, terr, raw, retry_after = stream_async_once(body, on_text, w, on_think, rt, model,
      type(tbl) == "table" and tbl.logprobs == true)
    if status == 200 and not serr then
      -- model:usage: one per response that came back, retries included, so a
      -- ledger sees exactly what the provider will bill. Fields are nil (not 0)
      -- when the endpoint reported no usage.
      if events.any("model:usage") then
        local u = msg and msg.usage
        events.emit("model:usage", {
          session = events.session_id(), model = model, provider = provider,
          route = rt and rt.name or nil, attempt = attempt, stop = stop,
          input_tokens = u and u.input_tokens or nil,
          output_tokens = u and u.output_tokens or nil,
          cache_read_input_tokens = u and u.cache_read_input_tokens or nil,
          cache_creation_input_tokens = u and u.cache_creation_input_tokens or nil,
        })
      end
      -- encrypted reasoning is only good for the model that wrote it
      for _, b in ipairs(msg.content or {}) do
        if b.responses_reasoning then b.responses_model = tbl.model end
      end
      return msg, stop
    end
    if status == 401 or status == 403 then cached_headers = nil end

    local kind, message, opts
    if terr then kind, message, opts = transport_error(terr)
    elseif serr then kind, message, opts = M.ERR.stream, serr, { retryable = true }
    else kind, message, opts = classify_status(status, raw) end

    if not opts.retryable or attempt == M.RETRY.attempts or handed then
      fail(kind, message, opts)
    end
    local delay = retry_delay(attempt, retry_after)
    bog.log(string.format("%s -- retrying in %dms (%d/%d)",
      message, delay, attempt, M.RETRY.attempts - 1))
    backoff_wait(delay, true)
  end
end
M.stream_async = stream_async

-- Test hook: the exact wire-specific body a request would send, so the
-- per-wire transforms (effort mapping, thinking-block cleanup, field renames)
-- are checkable offline without a live endpoint. See tests/wire.lua. `rt` is
-- the route: its reasoning_echo = false withholds the OpenAI and Responses wires' reasoning
-- fields (tests/openai_reasoning.lua).
function M._body_for_wire(w, body, rt)
  -- a provider without images gets a placeholder for each (BBENCH-29); the
  -- transcript keeps them
  if not images.takes_images(w, body.model, rt) then
    local nb = {}
    for k, v in pairs(body) do nb[k] = v end
    nb.messages = images.strip(body.messages)
    body = nb
  end
  -- Server-side web search blocks are Anthropic's alone: the other wires get
  -- them as text. rt.server_search (a test, or a route that knows) overrides
  -- the user's /websearch provider.
  local server_search = rt and rt.server_search
  if server_search == nil then server_search = M.server_search() end
  if w == "responses" or w == "openai" then
    local nb = {}
    for k, v in pairs(body) do nb[k] = v end
    nb.messages = servertools.flatten(body.messages)
    body = nb
  end
  return (w == "responses" and to_responses_body(body, { cache_key = M.prompt_cache_key(body),
                                                        reasoning_echo = rt and rt.reasoning_echo }))
    or (w == "openai" and to_openai_body(body, { reasoning_echo = rt and rt.reasoning_echo }))
    or to_anthropic_body(body, { cache_control = rt and rt.cache_control, server_search = server_search })
end

-- Is the user's web search provider the model's own server-side search?
function M.server_search()
  local ok, on = pcall(function() return require("web").search_config().provider == "anthropic" end)
  return ok and on or false
end

-- The Responses wire's prompt_cache_key: one per (session, system prompt,
-- toolset). The session keeps two conversations from contending for one shard;
-- the system and tool digests change the key when the cached prefix itself
-- changes, since a stale key would pin turns to a shard holding a prefix they
-- no longer share. `session` defaults to the one bound to this coroutine.
function M.prompt_cache_key(body, session)
  local sha = require("hash_c").sha256
  if session == nil then session = events.session_id() end
  local names = {}
  for _, t in ipairs(type(body.tools) == "table" and body.tools or {}) do
    names[#names + 1] = tostring(t.name) .. "\0" .. tostring(t.description or "")
  end
  table.sort(names)
  local parts = { tostring(session or ""), sha(text_of(body.system)), sha(table.concat(names, "\1")) }
  return "bog-" .. sha(table.concat(parts, "\0")):sub(1, 40)
end

-- ---- accounting ------------------------------------------------------------
-- Every model call -- a turn's round or a compaction summary -- writes one
-- span:turn record and adds its tokens to sess.usage, through these two.

-- The span:turn record for one call: model, TTFB, tokens, tool calls,
-- think-vs-output, stop. Token fields are left out (not zero) when the
-- endpoint reported no usage, and usage_reported=false says so. `cut` keeps a
-- reply that hit the reply limit visible even when the stop is tool_use.
-- `extra` adds fields (compaction=true for a summary call).

local function record_call(tel, tctx, model, msg, stop, ttfb_ms, extra)
  if not tel then return end
  local tc, think_c, text_c = 0, 0, 0
  for _, b in ipairs(msg.content or {}) do
    if b.type == "tool_use" then tc = tc + 1
    elseif b.type == "thinking" then think_c = think_c + #(b.thinking or "")
    elseif b.type == "text" then text_c = text_c + #(b.text or "") end
  end
  local u = msg.usage
  local d = {
    model = model, ttfb_ms = ttfb_ms,
    in_tokens = u and (u.input_tokens or 0) or nil,
    out_tokens = u and (u.output_tokens or 0) or nil,
    cache_read = u and (u.cache_read_input_tokens or 0) or nil,
    cache_write = u and (u.cache_creation_input_tokens or 0) or nil,
    reasoning_tokens = u and u.reasoning_tokens or nil,
    cut = (msg.cut or stop == "max_tokens") and true or nil,
    tool_calls = tc, think_chars = think_c, text_chars = text_c, stop = stop,
  }
  if not u then d.usage_reported = false end
  for k, v in pairs(extra or {}) do d[k] = v end
  tel.turn(tctx, d)
  -- The same call as an OTLP chat span under the turn's span, and its tokens
  -- summed onto the turn (lua/otlp.lua). Only when export is on.
  local parent = tctx and tctx.otlp
  if parent then
    local otlp = require("otlp")
    local usage = {
      ["gen_ai.usage.input_tokens"] = d.in_tokens, ["gen_ai.usage.output_tokens"] = d.out_tokens,
      ["gen_ai.usage.cache_read.input_tokens"] = d.cache_read,
      ["gen_ai.usage.cache_creation.input_tokens"] = d.cache_write,
      ["gen_ai.usage.reasoning_tokens"] = d.reasoning_tokens,
    }
    local span = otlp.start{ name = "chat " .. tostring(model), parent = parent, kind = "client",
      start_ns = tctx.call_start_ns, attrs = {
        ["gen_ai.operation.name"] = "chat", ["gen_ai.request.model"] = model and tostring(model) or nil,
        ["gen_ai.provider.name"] = d.provider and tostring(d.provider) or nil,
        ["gen_ai.response.finish_reasons"] = stop and { tostring(stop) } or nil,
        ["boggart.ttfb_ms"] = ttfb_ms, ["boggart.tool_calls"] = tc,
        ["boggart.usage_reported"] = u ~= nil, ["boggart.cut"] = d.cut,
        ["boggart.compaction"] = d.compaction } }
    otlp.finish(span, usage)
    otlp.add(parent, usage)
    otlp.add(parent, { ["boggart.rounds"] = 1 })
  end
end

-- Add one call's usage to sess.usage. Returns the table, or nil when the
-- call reported none (counted in sess.usage.unreported instead).
local function add_usage(sess, msg, stop)
  sess.usage = sess.usage or { input = 0, output = 0, cached = 0, cache_write = 0, turns = 0 }
  local su = sess.usage
  if msg.cut or stop == "max_tokens" then su.cuts = (su.cuts or 0) + 1 end
  local u = msg.usage
  if not u then
    su.unreported = (su.unreported or 0) + 1
    return nil
  end
  su.input  = (su.input or 0) + (u.input_tokens or 0)
  su.output = (su.output or 0) + (u.output_tokens or 0)
  su.cached = (su.cached or 0) + (u.cache_read_input_tokens or 0)
  su.cache_write = (su.cache_write or 0) + (u.cache_creation_input_tokens or 0)
  if u.reasoning_tokens then su.reasoning = (su.reasoning or 0) + u.reasoning_tokens end
  return u
end

-- ---- compaction ------------------------------------------------------------
local COMPACT_PROMPT = [[
Internal boggart context-compaction request. This is not a user request.
Write a durable task-state summary of the conversation so far, preserving only
what matters to continue the work: the user's goals and preferences, files
inspected or edited, commands run and key results, decisions and rejected
approaches, known bugs, and pending next steps. Do not invent facts, do not
include raw file contents, and do not call tools. Output only the summary.
]]

-- The first message of a compacted conversation is built from these. The
-- request marker is also how the next compaction finds the original request
-- again (M.compaction_request).
local COMPACT_PREAMBLE = "[Earlier conversation compacted. Durable summary follows.]"
local COMPACT_REQUEST = "[The request being worked on:]"
-- The summary's reply limit, at most: a durable summary is a page or two.
-- Lowered further by the session's / route's reply limit and the room the
-- summary request leaves in the summary route's window.
M.COMPACT_REPLY = 4096
-- The summary call's reasoning effort when the session has one set:
-- summarising is bookkeeping, and on a reasoning model every reasoning token
-- comes out of the summary's short reply limit -- at a high effort the whole
-- limit can go on thinking and the summary come back empty. A session with
-- no effort sends none (the endpoint's default, as for its turns), and a
-- route that withholds effort (catalog effort=false) gets none.
-- sess.compact_effort overrides.
M.COMPACT_EFFORT = "low"
-- When the conversation is too big for one summary request, its largest
-- parts are cut to this many bytes in the request (the transcript itself is
-- untouched). If that is not enough it is summarised in chunks (below), and
-- only past COMPACT_MAX_CHUNKS are the oldest messages left out.
M.COMPACT_HEAD = 2000
-- The most summary requests one oversize conversation is split into (plus one
-- request to merge their summaries). Each is a model call on the summary
-- route; past this the cost of a compaction stops being bookkeeping, and the
-- oldest messages are left out instead, with a warning and a count.
M.COMPACT_MAX_CHUNKS = 8
local COMPACT_OMITTED = "[%d earlier messages left out: the conversation was larger than the "
  .. "summary model's context window.]"
local CHUNK_OPENER = "[Part %d of a conversation being compacted. The parts before it are "
  .. "summarised separately; it continues below.]"
local CHUNK_PROMPT = [[
Internal boggart context-compaction request. This is not a user request.
The conversation was too long for one request, so it is summarised in parts.
Write a durable task-state summary of THIS part only, in at most %d words:
the user's goals and preferences, files inspected or edited, commands run and
key results, decisions and rejected approaches, known bugs, pending next steps,
and any identifiers, names or values a later step may need. Do not invent
facts, do not include raw file contents, and do not call tools. Output only
the summary.
]]
local MERGE_OPENER = "[Summaries of the %d consecutive parts of a conversation, oldest first.]"

-- The conversation `msgs` with its largest parts cut to a head, biggest
-- first, until a summary request of it fits `budget` tokens alongside the
-- system prompt `sys` (what is left still shows what each step did). Returns
-- the list (the original when it fits as it is, otherwise a copy:
-- sess.messages is never edited), the number of parts cut, and whether it now
-- fits.
local function shrink_for_summary(msgs, sys, budget)
  local function est(l) return window.request_tokens(l, sys) end
  if est(msgs) <= budget then return msgs, 0, true end
  local out = {}
  for i, m in ipairs(msgs) do out[i] = m end
  local cut = 0
  local content = window.tokens_of(out)
  local fixed = est(out) - math.ceil(content * window.ESTIMATE_MARGIN)
  for _, part in ipairs(window.large_parts(out, M.COMPACT_HEAD)) do
    if math.ceil(content * window.ESTIMATE_MARGIN) + fixed <= budget then break end
    local before = window.tokens(out[part.i])
    part.cut(out, "cut to fit the summary request")
    content = content - before + window.tokens(out[part.i])
    cut = cut + 1
  end
  return out, cut, est(out) <= budget
end

-- The last resort for a conversation that fits neither one request nor
-- COMPACT_MAX_CHUNKS of them: the first message (the request, or an earlier
-- compaction's summary) is kept as text, shortened if need be, then as many
-- recent messages as fit, starting at an assistant message so no tool call is
-- separated from its result. Returns the list and the number of messages left
-- out; nil when nothing fits.
local function drop_for_summary(out, sys, budget)
  local function est(l) return window.request_tokens(l, sys) end
  local text = out[1] and msg_text(out[1]) or ""
  local share = math.floor(budget * 0.25) * 4
  if #text > share then text = window.head(text, share) .. "\n[... cut to fit the summary request ...]" end
  local function opener(dropped)
    return { role = "user", content = text .. "\n\n" .. string.format(COMPACT_OMITTED, dropped) }
  end
  local room = budget - est({ opener(#out) })
  local start, used = #out + 1, 0
  for i = #out, 2, -1 do
    used = used + math.ceil(window.tokens(out[i]) * window.ESTIMATE_MARGIN) + window.framing_of(out, i, i)
    if used > room then break end
    if out[i].role == "assistant" then start = i end
  end
  local fitted = { opener(start - 2) }
  for i = start, #out do fitted[#fitted + 1] = out[i] end
  if est(fitted) > budget then return nil end
  return fitted, start - 2
end

-- The (already shrunk) conversation `out` split into consecutive chunks, each
-- a valid request of at most `budget` tokens: the first starts with the
-- conversation's first message, every later one with a CHUNK_OPENER user
-- message. A chunk only ever ends just before an assistant message -- a tool
-- result sits in the user message right after the call, so no chunk holds a
-- call without its result or a result without its call (window.tail_start
-- has the same rule). Returns the chunks, or nil plus the count it would
-- have needed (math.huge when one step alone does not fit) when that is more
-- than `max`.
local function chunks_for_summary(out, sys, budget, max)
  local function est(l) return window.request_tokens(l, sys) end
  -- the steps: message runs that each start at an assistant message
  local steps, cur = {}, {}
  for i, m in ipairs(out) do
    if i > 1 and m.role == "assistant" and #cur > 0 then steps[#steps + 1] = cur; cur = {} end
    cur[#cur + 1] = m
  end
  if #cur > 0 then steps[#steps + 1] = cur end

  local chunks, chunk, has_step = {}, {}, false
  local function open(k)
    chunk, has_step = {}, false
    if k > 1 then chunk[1] = { role = "user", content = string.format(CHUNK_OPENER, k) } end
  end
  open(1)
  for _, step in ipairs(steps) do
    local trial = {}
    for i, m in ipairs(chunk) do trial[i] = m end
    for _, m in ipairs(step) do trial[#trial + 1] = m end
    if est(trial) <= budget then
      chunk, has_step = trial, true
    else
      if not has_step then return nil, math.huge end
      chunks[#chunks + 1] = chunk
      if #chunks >= max then return nil, #chunks + 1 end
      open(#chunks + 1)
      for _, m in ipairs(step) do chunk[#chunk + 1] = m end
      has_step = true
      if est(chunk) > budget then return nil, math.huge end
    end
  end
  if has_step then chunks[#chunks + 1] = chunk end
  return chunks
end

-- `msgs` with `prompt` as the final user turn. When the list already ends on
-- a user message (an agent turn always does: the tool results), the prompt
-- joins THAT message rather than following it, so the request never has two
-- user messages in a row. The Messages API tolerates that, but servers behind
-- the same wire that apply a strict chat template refuse it, and on the
-- OpenAI wire the tool results still come first and the prompt last either way.
local function with_prompt(msgs, prompt)
  local copy = {}
  for i = 1, #msgs - 1 do copy[i] = msgs[i] end
  local last = msgs[#msgs]
  if last and last.role == "user" and type(last.content) == "string" then
    copy[#copy + 1] = { role = "user", content = last.content .. "\n\n" .. prompt }
  elseif last and last.role == "user" and type(last.content) == "table" then
    local blocks = {}
    for i, b in ipairs(last.content) do blocks[i] = b end
    blocks[#blocks + 1] = { type = "text", text = prompt }
    copy[#copy + 1] = { role = "user", content = blocks }
  else
    copy[#copy + 1] = last
    copy[#copy + 1] = { role = "user", content = prompt }
  end
  return copy
end
local COMPACT_CONTINUES = "[Recent conversation continues below.]"

-- The user's request inside a plain-text user message: the message itself,
-- or, for the first message of an earlier compaction, the request it carried
-- (nil when it carried none -- its summary already covers it).
function M.compaction_request(text)
  -- a graph-memory outline (lua/ctxgraph/outline.lua) carries it the same way
  local outline = require("ctxgraph.outline")
  if outline.is_outline(text) then return outline.request_of(text) end
  if text:sub(1, #COMPACT_PREAMBLE) ~= COMPACT_PREAMBLE then return text end
  local at = text:find("\n" .. COMPACT_REQUEST .. "\n", 1, true)
  if at then
    local rest = text:sub(at + #COMPACT_REQUEST + 2)
    local cut = rest:find("\n\n" .. COMPACT_CONTINUES, 1, true)
    return cut and rest:sub(1, cut - 1) or rest
  end
  -- the older layout: summary, the marker, then the request
  local old = text:find(COMPACT_CONTINUES .. "\n\n", 1, true)
  return old and text:sub(old + #COMPACT_CONTINUES + 2) or nil
end

-- Context windows, by model, for models the shipped catalog (lua/models.json)
-- does not list: the catalog is where a model's window lives, so a model is in
-- one place or the other, never both (tests/catalog.lua). M.context_window has
-- the whole precedence. To compact earlier than a large window asks for, set
-- compact_at_tokens; do not state a smaller window here.
M.CONTEXT = {
  default = 200000,
  -- DeepSeek v4. 100k is what a v4 server reports for itself in /v1/models;
  -- their Anthropic-compatible endpoint does not publish a window, so this is
  -- an observation rather than a documented figure. sess.context_limit
  -- overrides it, and `boggart doctor` prints whichever is in force.
  ["deepseek-v4-flash"] = 100000,
}

-- Token pricing, USD per 1,000,000 tokens, as { match, input, output }. These
-- are ESTIMATES, for showing an approximate $ spend next to the token counts --
-- not billing-accurate, and they drift as vendors change their prices. Matched
-- by model-id substring in order (first hit wins), so "claude-opus-5" and
-- "claude-opus-4-8" both land on the opus row; `default` catches anything not
-- listed. Easy to extend: add a row, keep the list small and specific-first.
--
-- A LOCAL endpoint is your own server (see M.status().is_local), so its cost is
-- $0 -- M.cost returns nil for it, letting the UI say "local" instead of a
-- bogus price. Cache reads bill at roughly a tenth of the input rate, which
-- M.cost applies to the accumulated cached-token total.
M.PRICING = {
  { "claude-opus-5-5",   4.0, 20.0 },  -- Opus 5.5
  { "claude-opus",       5.0, 25.0 },  -- Opus 5 / Opus 4.x
  { "claude-sonnet-5",   2.0, 10.0 },  -- Sonnet 5.5 / Sonnet 5
  { "claude-sonnet",     3.0, 15.0 },  -- Sonnet 4.x
  { "claude-haiku-5-5",  0.10, 0.50 }, -- Haiku 5.5 (prompts up to 100k)
  { "claude-haiku",      1.0,  5.0 },  -- Haiku 4.5
  { "claude-fable-5-2",  8.0, 40.0 },  -- Fable 5.2
  { "claude-fable",     10.0, 50.0 },  -- Fable 5 / 5.1
  -- DeepSeek at its peak price; half that outside 01:00-04:00 and 06:00-10:00
  -- UTC on weekdays
  { "deepseek-v4-pro", 1.32, 3.96 },
  { "deepseek",      0.30,  1.20 }, -- deepseek-flash
  default = { 3.0, 15.0 },          -- unknown remote model: assume Sonnet-class
}

-- Cache-read (prompt-cache hit) input tokens bill at about a tenth of fresh
-- input on the vendors boggart talks to.
M.CACHE_READ_RATIO = 0.1
-- Cache writes cost 1.25x base input (the 5-minute TTL; the 1-hour TTL is 2x, but
-- boggart only ever 1h-caches the small, rarely-written head, so the 5m rate is
-- the right single estimate). OpenAI does not report writes -> priced as 0.
M.CACHE_WRITE_RATIO = 1.25

-- Providers that speak the Messages API.
--
-- Not an abstraction layer and deliberately not the beginning of one: DeepSeek
-- publishes an Anthropic-compatible endpoint that takes x-api-key, tools with
-- input_schema, tool_use/tool_result blocks and the same streaming events, so
-- supporting it is a base URL and two model names rather than a second client.
-- Their Responses API would have needed a real provider abstraction; this does
-- not, and writing one anyway would be inventing a seam nothing is pulling on.
--
-- What they ignore rather than reject: anthropic-version and anthropic-beta
-- headers, top_k, cache_control, and image content. boggart sends the version
-- header (ignored, harmless), no top_k and no cache_control, and to a
-- DeepSeek model each image as a text placeholder (lua/images.lua
-- takes_images), so nothing in the request is silently dropped. `thinking` blocks work; the
-- budget_tokens field inside them does not.
-- The built-in defaults. What actually gets used lives in the store, seeded
-- from this on first run -- see M.providers() below.
M.PROVIDER_DEFAULTS = {
  anthropic = {
    label = "Anthropic",
    base_url = nil,                       -- the built-in default endpoint
    models = { "claude-opus-5-5", "claude-sonnet-5-5", "claude-fable-5-2", "claude-opus-5", "claude-sonnet-5" },
    key_hint = "sk-ant-...",
  },
  deepseek = {
    label = "DeepSeek",
    base_url = "https://api.deepseek.com/anthropic",
    -- The API ids, not marketing names. `boggart models refresh deepseek` (or
    -- the REPL) pulls the live list from catalog_url once a key is stored, so
    -- these are only the seed until then.
    models = { "deepseek-chat", "deepseek-reasoner" },
    catalog_url = "https://api.deepseek.com/models",
    key_hint = "sk-...",
  },
  ["local"] = {
    label = "A local server",
    base_url = "http://127.0.0.1:8000",
    models = {},                          -- ask the server; it knows
    key_hint = "usually anything non-empty",
  },
}

-- Providers and their models, from the store.
--
-- Model names change faster than binaries do. deepseek-v4-pro did not exist
-- when this file was first written and will not be the newest thing for long,
-- and a table compiled into the executable means the answer to "what can I run"
-- is whatever was true on build day. So the list lives in SQLite, seeded from
-- the defaults above the first time it is missing, and editable afterwards --
-- by hand, by `/model`, or by the agent, which can already write to the store.
--
-- Credentials deliberately do NOT move with it. Config is not secret and wants
-- to be readable, diffable and editable; a key wants to be in a 0600 file that
-- the `sql` tool cannot read. They are different kinds of thing and they stay
-- in different places.
local providers_cache = nil

function M.providers()
  if providers_cache then return providers_cache end
  local raw = bog.store and bog.store.kv_get and bog.store.kv_get("config.providers")
  if raw then
    local ok, t = pcall(json.decode, raw)
    if ok and type(t) == "table" and next(t) then
      providers_cache = t
      return t
    end
  end
  providers_cache = M.PROVIDER_DEFAULTS
  -- Seed, so the row exists to be edited rather than having to be invented.
  if bog.store and bog.store.kv_set then
    pcall(bog.store.kv_set, "config.providers", json.encode(M.PROVIDER_DEFAULTS))
  end
  return providers_cache
end

function M.set_providers(t)
  assert(type(t) == "table", "providers must be a table")
  bog.store.kv_set("config.providers", json.encode(t))
  providers_cache = nil
  return true
end

-- Context windows, same argument: a number that was right on build day is a
-- number that silently compacts too early later. M.CONTEXT is the fallback;
-- config.context in the store overrides it per model; a session that has been
-- *shown* a bigger window (see run_on) overrides both.
function M.context_config()
  local raw = bog.store and bog.store.kv_get and bog.store.kv_get("config.context")
  if not raw then return nil end
  local ok, t = pcall(json.decode, raw)
  return ok and type(t) == "table" and t or nil
end

-- Windows providers have stated while refusing a request (M.context_refusal),
-- by endpoint host and model, in kv learned.context: { [host] = { [model] =
-- { window =, at = } } }. The same model id can have another window at another
-- provider, and a provider can raise one, so an entry counts only for the
-- endpoint that stated it and only for LEARNED_TTL_S; a wrong one costs a
-- refused request to learn again. Kept apart from config.context, which is the
-- user's own table and is never written here: a config.context entry overrides
-- a learned one.
M.LEARNED_TTL_S = 30 * 86400
function M.learned_context()
  local raw = bog.store and bog.store.kv_get and bog.store.kv_get("learned.context")
  if not raw then return {} end
  local ok, t = pcall(json.decode, raw)
  return ok and type(t) == "table" and t or {}
end

-- The host:port a route's requests go to; "default" is the built-in endpoint.
local function endpoint_host(route)
  local url = route and route.url or auth.base_url()
  if not url or url == "" then return "default" end
  return ((url:match("^%a[%w+.-]*://([^/?#]+)") or url):lower():gsub("^.*@", ""))
end

local function learn_context(route, model, limit)
  if not (model and bog.store and bog.store.kv_set) then return end
  local t, host = M.learned_context(), endpoint_host(route)
  if type(t[host]) ~= "table" then t[host] = {} end   -- an older build kept model = window here
  t[host][model] = { window = limit, at = os.time() }
  pcall(bog.store.kv_set, "learned.context", json.encode(t))
end

-- The window learned for a model at the endpoint `route` goes to. With no
-- route (a session that has not run a turn yet) the endpoint is not known, and
-- the smallest window any of them stated is the safe figure.
local function learned_window(route, model)
  if not model then return nil end
  local only, least = route and endpoint_host(route), nil
  for host, models in pairs(M.learned_context()) do
    local e = (not only or host == only) and type(models) == "table" and models[model]
    local n = type(e) == "table" and tonumber(e.window)
    if n and os.time() - (tonumber(e.at) or 0) < M.LEARNED_TTL_S and (not least or n < least) then least = n end
  end
  return least
end

-- Point boggart at a provider: endpoint and model in one action, because
-- setting one without the other is the mistake people actually make (an
-- Anthropic model name against a DeepSeek endpoint quietly gets you whatever
-- their name mapping decides, which is not an error and not what you asked
-- for).
function M.use_provider(name, model)
  local p = M.providers()[name]
  if not p then return nil, "no such provider: " .. tostring(name) end
  if p.base_url then auth.set("base_url", p.base_url) else auth.clear("base_url") end
  local pick = model or p.models[1]
  if pick then
    auth.set("model", pick)
    if bog.session then bog.session.model = pick end
  end
  M.forget_auth()
  return p, pick
end
-- When to compact is lua/window.lua's rule: at the window minus a buffer (15%,
-- at least 16k tokens). It used to be a flat 80% of the window, which on a 1M
-- window threw away 200k tokens of context that were never in danger, and on a
-- 32k window left too little headroom for the summary request itself. A
-- session's own compact_ratio still overrides it.

-- One-time probe of a LOCAL server's /props for its real context window and slot
-- count. llama.cpp (and compatible servers) publish these; a cloud endpoint has
-- no /props (or no base_url at all), so remote models never match here and keep
-- the user's own context/agent settings. BLOCKS on a GET, so it is only ever
-- called from the turn path (warm_local, below), never from a render.
local function fetch_props()
  local base = auth.base_url()
  if not base or base == "" then return nil end        -- default/cloud: no probe
  if props_cache[base] ~= nil then return props_cache[base] or nil end
  local url = base:gsub("/+$", "") .. "/props"
  local ok, status, body = pcall(http.request, { url = url, method = "GET", timeout = 2 })
  local out
  if ok and status == 200 and type(body) == "string" then
    local dok, p = pcall(json.decode, body)
    if dok and type(p) == "table" then
      local g = p.default_generation_settings
      local n = tonumber(g and g.n_ctx)
      local s = tonumber(p.total_slots)
      if n or s then out = { n_ctx = n, slots = s } end
    end
  end
  props_cache[base] = out or false     -- false = probed, not a llama.cpp endpoint
  return out
end

-- Read-only view of the cached probe (nil if remote, or not warmed yet). Never
-- touches the network -- safe from the status bar / any render path.
local function local_props()
  local base = auth.base_url()
  if not base or base == "" then return nil end
  return props_cache[base] or nil
end

-- Warm the probe once for the current endpoint. Called from run_on; cached, so
-- it costs one fast localhost GET per endpoint, never per turn.
function M.warm_local() pcall(fetch_props) end
-- A local server's real context window / slot count, or nil for remote.
function M.local_context() local p = local_props(); return p and p.n_ctx end
function M.local_slots()   local p = local_props(); return p and p.slots end

-- The catalog's context window for a model id, or nil when the model is not
-- catalogued or its row carries no window.
local function catalog_context(model)
  if not model then return nil end
  local ok, row = pcall(function() return require("catalog").model(model) end)
  local n = ok and row and tonumber(row.context) or nil
  return (n and n > 0) and math.floor(n) or nil
end

-- The context window, in tokens, for a session's requests -- or, given
-- `route`, for requests to that route's model (the compaction summary may go
-- to another model). Precedence:
--   1. the session's own setting (--context-window, a parent agent's, or a
--      window raised by a served request -- see run_on); it describes the
--      session's model, so it applies only to that model;
--   2. config.context in the store, for the model (the user's own table);
--   3. a local server's self-reported window (llama.cpp /props), when the
--      requests go to it: it says what it was started with this time;
--   4. the window the provider stated when it refused a request (learned);
--   5. the model catalog's window for the model;
--   6. M.CONTEXT, the built-in fallback table;
--   7. config.context.default, then M.CONTEXT.default.
-- The session's model is the one its turns resolved to (sess.resolved_route),
-- else sess.model.
-- Returns the window and where it came from.
function M.context_window(sess, route)
  sess = sess or bog.session
  local own = (sess.resolved_route and sess.resolved_route.model) or sess.model
  local model = (route and route.model) or own
  local cfg = M.context_config()
  local same = model == own or model == sess.model
  -- an explicit user override always wins
  if same and sess.context_limit then return sess.context_limit, "this session" end
  if cfg and cfg[model] then return cfg[model], "config.context" end
  local at = route or sess.resolved_route
  local n = M.local_context()
  if n and (not at or endpoint_host(at) == endpoint_host()) then return n, "the local server" end
  n = learned_window(at, model)
  if n then return n, "learned from the provider" end
  n = catalog_context(model)
  if n then return n, "the model catalog" end
  if M.CONTEXT[model] then return M.CONTEXT[model], "built in" end
  if cfg and cfg.default then return cfg.default, "config.context default" end
  return M.CONTEXT.default, "default, window unknown"
end

function M.context_limit(sess, route)
  return (M.context_window(sess, route))
end

-- How full the context is, in tokens, and where the number came from.
--
-- Prefer the measured size of the last request: it is the only figure that
-- accounts for the system prompt, the tool schemas and the cache, none of
-- which are in sess.messages. Before the first response there is nothing to
-- measure, so fall back to characters/4 -- crude, but it only has to be good
-- enough to catch a resumed session that is already enormous.
--
-- The measurement is one request old. Everything added since -- the reply that
-- request produced and the tool results that answered it, which in an agent
-- turn is most of the growth -- is estimated on top (last_input_n is how many
-- messages the measured request carried), with a margin because chars/4 runs
-- low, plus the framing those messages carry on the wire (window.framing_of).
-- Without it the size seen at the top of a round lags a whole round behind,
-- and one large tool result can push the next request over the window before
-- compaction ever fires.
function M.context_used(sess)
  sess = sess or bog.session
  local u = sess.usage
  local msgs = sess.messages
  if u and u.last_input and u.last_input > 0 then
    local n = u.last_input_n
    if not n then return u.last_input, "measured" end
    if n <= #msgs then
      local newer = window.tokens_of(msgs, n + 1, #msgs)
      return u.last_input + math.ceil(newer * window.ESTIMATE_MARGIN)
        + window.framing_of(msgs, n + 1, #msgs), "measured"
    end
    -- messages were removed since the measurement (undo, rewind): it no
    -- longer describes this conversation, so fall through to the estimate
  end
  return window.tokens_of(msgs), "estimated"
end

-- The longest reply a session's requests ask for, before the per-request
-- clamp: the session's own setting (--max-output, a parent agent's), then
-- the catalog's longest reply for the model being called, then 16,000. The
-- catalog figure is per model, which is the point: a model that can write
-- 64k-token replies is not held to 16k, and one that cannot is not asked for
-- more than it can give.
function M.reply_limit(sess, route)
  sess = sess or bog.session
  if tonumber(sess.max_tokens) then return math.floor(tonumber(sess.max_tokens)) end
  local cat = route and tonumber(route.max_output)
  if not cat then
    local ok, row = pcall(function()
      return require("catalog").model((route and route.model) or sess.model)
    end)
    cat = ok and row and tonumber(row.max_output) or nil
  end
  if cat and cat > 0 then return math.floor(cat) end
  return window.REPLY_DEFAULT
end

-- max_tokens for one request: the reply limit, lowered to the room the
-- prompt leaves in the window (never below window.REPLY_MIN). A provider that
-- enforces prompt + max_tokens <= window refuses the request outright
-- otherwise, and that refusal comes exactly when a long task is deepest into
-- its work. The prompt is the measured size of the last request plus an
-- estimate of what is newer (context_used); before anything is measured, the
-- whole body is estimated, since the system prompt and the tool schemas are
-- not in sess.messages and can be tens of thousands of tokens on their own.
function M.request_max_tokens(sess, route, body)
  local want = M.reply_limit(sess, route)
  return window.reply_tokens(want, M.context_limit(sess), M.request_prompt_tokens(sess, body))
end

-- The estimated prompt of the request `body` for `sess`: the measured size of
-- the last request plus an estimate of what is newer, or, before anything is
-- measured, an estimate of the whole body (system prompt and tools included).
function M.request_prompt_tokens(sess, body)
  local used, how = M.context_used(sess)
  if how ~= "measured" and body then
    local ok, s = pcall(json.encode, { system = body.system, messages = body.messages, tools = body.tools })
    if ok then used = math.ceil(#s / 4 * window.ESTIMATE_MARGIN) end
  end
  return used
end

-- A tool result over this many bytes may be shrunk to a shaped head (the
-- whole output saved to a file the model can read) when a request would
-- otherwise not fit the window. The same shape bash and MCP results get at
-- ingest (lua/tools.lua).
M.SHRINK_BYTES = 6000
M.SHRINK_LINES = 100

-- Shrink the largest tool results in sess.messages, biggest first, to their
-- shaped head until fits() says the request fits. Returns how many were
-- shrunk. The measured prompt size is forgotten once anything changes: it
-- described the messages before they were shrunk.
local function shrink_tool_results(sess, fits)
  local found = {}
  for i, m in ipairs(sess.messages) do
    if type(m.content) == "table" then
      for k, b in ipairs(m.content) do
        if type(b) == "table" and b.type == "tool_result" then
          local text = b.content
          if type(text) == "table" then
            local t = {}
            for _, x in ipairs(text) do
              if type(x) == "table" and x.type == "text" then t[#t + 1] = x.text or "" end
            end
            text = table.concat(t, "\n")
          end
          if type(text) == "string" and #text > M.SHRINK_BYTES then
            found[#found + 1] = { m = m, k = k, b = b, text = text }
          end
        end
      end
    end
  end
  table.sort(found, function(a, b) return #a.text > #b.text end)
  local n = 0
  for _, f in ipairs(found) do
    if fits() then break end
    local nb = {}
    for key, v in pairs(f.b) do nb[key] = v end
    nb.content = util.shape_result(f.text, { max_bytes = M.SHRINK_BYTES, head_lines = M.SHRINK_LINES })
    f.m.content[f.k] = nb
    n = n + 1
    if sess.usage then sess.usage.last_input, sess.usage.last_input_n = nil, nil end
  end
  return n
end

-- The messages a request sends: the session's transcript, or what
-- opts.messages_view makes of it (a thread that switched model sends a
-- handoff summary in place of the messages before the switch, BMUX-204,
-- lua/threadmodel.lua). The transcript itself is never changed by a view;
-- a view that fails or returns nothing sends the transcript.
local function request_messages(sess, opts)
  local v = opts and opts.messages_view
  if type(v) == "function" then
    local ok, list = pcall(v, sess.messages)
    if ok and type(list) == "table" then return list end
  end
  return sess.messages
end
M._request_messages = request_messages

-- Make the request `body` fit the session's context window before it is
-- sent, or refuse to send it. A request over the window is one the endpoint
-- must refuse (HTTP 400), and the turn dies there with nothing learned; a
-- benchmark run sent one at 327k tokens to a 131k window after one tool
-- result. In order:
--   1. compact (unless nothing has been added since the last compaction --
--      compacting a compacted conversation only summarises the summary);
--   2. shrink the largest tool results to their shaped head, the whole
--      output saved to a file the model can read (also when compaction
--      failed: its summary request can be refused too);
--   3. end the turn with a context_window error, naming the sizes.
-- "Fits" means room for the prompt, the reply-limit safety margin and the
-- reply floor (window.REPLY_MIN, or the reply limit when that is smaller):
-- the reply limit is lowered to the room left but never below the floor, so
-- with less room than that the floor itself would push prompt + max_tokens
-- over the window.
-- body.messages is updated in place to the session's (possibly new) list.
local function fit_window(sess, route, body, opts)
  local limit = M.context_limit(sess)
  local floor = math.min(M.reply_limit(sess, route), window.REPLY_MIN)
  local function prompt() return M.request_prompt_tokens(sess, body) end
  local function fits() return prompt() + window.reply_safety(limit) + floor <= limit end
  if fits() then return end
  local first = prompt()
  bog.log(string.format("request ~%d tokens leaves under %d tokens for the reply in the %d-token "
    .. "context window -- compacting before sending", first, floor, limit))
  local compact_err
  if not (sess._compacted_n and #sess.messages <= sess._compacted_n) then
    local ok, err = pcall(M.compact, sess, opts)
    if not ok then
      compact_err = tostring(err)
      bog.log("compaction failed: " .. compact_err)
    end
    body.messages = request_messages(sess, opts)
    if fits() then return end
  end
  local n = shrink_tool_results(sess, fits)
  body.messages = request_messages(sess, opts)
  if n > 0 then
    bog.log(string.format("shrank %d tool result(s) to their head to fit the context window", n))
  end
  if fits() then return end
  fail(M.ERR.context_window, string.format(
    "not sent: the request is about %d tokens, which with a %d-token reply does not fit the "
    .. "%d-token context window of %s, even after compacting and shrinking tool results",
    prompt(), floor, limit, tostring(body.model))
    .. (compact_err and (" (compaction failed: " .. compact_err .. ")") or ""),
    { hint = "Set a larger window if the model has one (--context-window), or start a fresh session." })
end

-- The provider refused `body` as longer than the model's window, and said what
-- the window is: `err` carries it (M.context_refusal). Remember it for the
-- model, and make the request fit it -- fit_window, told the size the provider
-- counted -- or fail there with a context_window error. The caller sends the
-- request once more.
local function learn_window(sess, route, body, opts, err)
  local model = body.model
  learn_context(route, model, err.window)
  -- A server that refuses at less than its /props said was restarted since it
  -- was asked: ask again.
  local base = auth.base_url()
  if base and props_cache[base] and endpoint_host(route) == endpoint_host() then props_cache[base] = nil; fetch_props() end
  -- A session's or the user's own larger number was wrong about this model;
  -- the session is corrected, config.context is left as the user wrote it.
  if M.context_limit(sess) > err.window then sess.context_limit = err.window end
  bog.log(string.format("the provider says the context window of %s is %d tokens; "
    .. "making the request fit and sending it once more", tostring(model), err.window))
  sess.usage = sess.usage or { input = 0, output = 0, cached = 0, cache_write = 0, turns = 0 }
  sess.usage.last_input = err.prompt or (err.window + 1)
  sess.usage.last_input_n = #sess.messages
  fit_window(sess, route, body, opts)
  body.max_tokens = M.request_max_tokens(sess, route, body)
end

-- The limits a sub-agent starts with, from the session that spawned it.
--
-- A child on the parent's model gets the parent's context window and reply
-- limit: they describe that model (or what the user said about it with
-- --context-window / --max-output), and a child without them compacts against
-- the wrong window and asks for replies of the wrong length. A child routed
-- to a DIFFERENT model gets neither -- those numbers describe another model --
-- and resolves its own from the catalog at request time. Effort is a level,
-- not a model property, so it is inherited either way. `narrow` (the spawn's
-- own max_tokens / context_limit) may lower the inherited numbers, never
-- raise them.
function M.inherit_limits(parent, child_model, narrow)
  local out = {}
  if not parent then return out end
  narrow = narrow or {}
  local pmodel = (parent.resolved_route and parent.resolved_route.model)
    or (type(parent.route) == "table" and parent.route.model) or parent.model
  local same = child_model == nil or child_model == pmodel
  local function lower(inherited, asked)
    asked = tonumber(asked) and math.floor(tonumber(asked)) or nil
    if inherited and asked then return math.min(inherited, asked) end
    return inherited or asked
  end
  out.context_limit = lower(same and tonumber(parent.context_limit) or nil, narrow.context_limit)
  out.max_tokens = lower(same and tonumber(parent.max_tokens) or nil, narrow.max_tokens)
  out.effort = parent.effort
  out.max_rounds = tonumber(parent.max_rounds) -- a property of the run too
  -- The memory tier is a property of the run, not of the model: a child of a
  -- graph-memory session compacts into its own graph too.
  out.memory = parent.memory
  return out
end

-- Fraction of the window in use, 0..1+. What the UI shows.
function M.context_fraction(sess)
  sess = sess or bog.session
  local used = M.context_used(sess)
  return used / M.context_limit(sess), used
end

-- The { input, output } price (USD per 1M tokens) of a model id, and whether it
-- is KNOWN: the catalog row's own price (models import / refresh, and an alias
-- that another machine serves), then a M.PRICING row, matched by substring.
-- Falling through to PRICING.default is a guess and reports known = false.
-- Estimate, not a quote.
local function price_for(model)
  local okc, row = pcall(function() return require("catalog").model(model) end)
  local pin, pout = okc and type(row) == "table" and tonumber(row.input_price), okc and row and tonumber(row.output_price)
  -- a catalog may say -1 for "varies"
  if pin and pout and pin >= 0 and pout >= 0 then return pin, pout, true end
  local m = tostring(model or ""):lower()
  for _, r in ipairs(M.PRICING) do
    if m:find(r[1], 1, true) then return r[2], r[3], true end
  end
  return M.PRICING.default[1], M.PRICING.default[2], false
end
M.price_for = price_for

-- The same for a model on a route: a local endpoint is free. A USD budget
-- (BSWARM-47) refuses a model whose price is not known rather than enforce a
-- ceiling against a made-up rate.
function M.price_known(model, rt)
  if call_provider(rt) == "local" then return 0, 0, true end
  return price_for(model)
end

-- Estimated USD of one call's reported usage (the msg.usage shape), priced as
-- M.cost prices a session's totals.
function M.call_cost(u, model, rt)
  if type(u) ~= "table" then return 0 end
  local pin, pout = M.price_known(model, rt)
  return ((u.input_tokens or 0) * pin
        + (u.output_tokens or 0) * pout
        + (u.cache_read_input_tokens or 0) * pin * M.CACHE_READ_RATIO
        + (u.cache_creation_input_tokens or 0) * pin * M.CACHE_WRITE_RATIO) / 1e6
end

-- Estimated USD spent so far on a session, from its accumulated token usage
-- (sess.usage.input / output / cached, as run_on records them). Returns nil for
-- a LOCAL endpoint -- your own server has no per-token cost, so the UI can show
-- "local" rather than a fake $0.00 -- and 0 when nothing has been billed yet.
-- This is an ESTIMATE off list prices (price_for): a ballpark for "what am I spending?", not
-- an invoice. Purely additive and side-effect-free, so it is safe to call from
-- the status bar every frame and never touches the request/stream path. The CLI
-- shares this file, so it can print the same figure.
function M.cost(sess)
  sess = sess or bog.session
  -- is_local is a property of the endpoint this session's requests go to
  local ok, st = pcall(M.status, sess)
  if ok and st and st.is_local then return nil end
  local u = sess and sess.usage
  if not u then return 0 end
  local pin, pout = price_for((sess and sess.model) or (st and st.model))
  return ((u.input      or 0) * pin
        + (u.output     or 0) * pout
        + (u.cached     or 0) * pin * M.CACHE_READ_RATIO
        + (u.cache_write or 0) * pin * M.CACHE_WRITE_RATIO) / 1e6
end

-- The token count at which a session compacts, and that as a fraction of its
-- window (what a status line shows as "compacts at N%").
--
-- compact_at_tokens (`boggart config set compact_at_tokens 200000`) compacts a
-- large window earlier than its size asks for, for cheaper turns; it never
-- raises the threshold, and a session's own compact_ratio overrides it.
function M.compact_threshold(sess)
  sess = sess or bog.session
  local at = window.threshold(M.context_limit(sess), sess.compact_ratio)
  local cap = not sess.compact_ratio and require("threadconfig").user("compact_at_tokens")
  return cap and math.min(at, cap) or at
end
function M.compact_fraction(sess)
  sess = sess or bog.session
  return M.compact_threshold(sess) / M.context_limit(sess)
end

-- maybe_compact(sess?, opts?) -- defaults to the single-agent session + sync.
function M.maybe_compact(sess, opts)
  sess = sess or bog.session
  -- Nothing has been added since the last compaction: compacting again could
  -- only summarise the summary. This is the backstop that makes a compaction
  -- loop impossible even when the kept tail alone is over the threshold (a
  -- tiny window, or a session whose compact_ratio says compact at once).
  if sess._compacted_n and #sess.messages <= sess._compacted_n then return false end
  local used, how
  if opts and type(opts.messages_view) == "function" then
    -- a handoff view (BMUX-204) sends less than the transcript, and the last
    -- measurement may be the old model's full request: count what is sent
    used, how = window.tokens_of(request_messages(sess, opts)), "estimated (handoff view)"
  else
    used, how = M.context_used(sess)
  end
  local limit = M.context_limit(sess)
  if used < M.compact_threshold(sess) then return false end
  bog.log(string.format("context %d/%d tokens (%s) -- compacting", used, limit, how))
  return M.compact(sess, opts)
end

-- Compact unconditionally. Separate from maybe_compact so the UI can offer it
-- before you hit the threshold, which is when you actually want it: at a
-- natural break, not in the middle of a tool chain.
function M.compact(sess, opts)
  sess = sess or bog.session
  opts = opts or {}
  -- Honour a scripted transport: compaction is a model call too, so a
  -- deterministic run (opts.stream set) must summarise through the SAME mock,
  -- never fall back to the network. Otherwise "no model call" would be a lie the
  -- moment a session crosses the compaction threshold.
  --
  -- Compaction is bookkeeping, not judgement: summarising a transcript does not
  -- need the model doing the work. The `utility` role (seeded to a cheap model,
  -- see route.compaction for when the seed applies) or a `cheap`/`fast` preset
  -- takes the summary and the conversation stays where it is -- the one place
  -- a per-call model change is worth it on every long session. With neither,
  -- the summary goes to the session's own route.
  local route = require("route").compaction(sess, opts)
  local stream_impl = opts.stream or stream_async
  local stream = function(body, sink, think_sink)
    return stream_impl(body, sink, think_sink, route)
  end
  local system = opts.system or function() return bog.prompt.system() end

  if #sess.messages == 0 then return false end
  local total = 0
  for _, m in ipairs(sess.messages) do total = total + #msg_text(m) end

  bog.log(string.format("compacting context (~%d chars)...", total))
  -- Graph memory (BOGGART_MEMORY=local or an extension's tier) collapses the
  -- old part into records and an outline of stubs instead: no model call, so
  -- no summary request to fit to a window either.
  local cg = require("ctxgraph")
  local graph = cg.enabled(sess)
  local summary, n_chunks, n_dropped
  if not graph then
    -- The summary request: the whole conversation, then the compaction prompt
    -- as the final user turn (with_prompt says how it joins the last message).
    --
    -- The request has to fit the summary route's window, with room for at
    -- least a short summary: a conversation already over the window (resumed,
    -- or grown by one huge tool result) or a utility model with a smaller
    -- window than the session's would otherwise be refused right here. The
    -- largest parts are cut first; a conversation still too big is summarised
    -- in chunks and the chunk summaries merged, so its oldest messages --
    -- usually the task itself -- reach the summary too. Only a conversation
    -- needing more than COMPACT_MAX_CHUNKS requests loses its oldest messages.
    local sys = system()
    local limit = M.context_limit(sess, route)
    local want = math.min(M.COMPACT_REPLY, M.reply_limit(sess, route))
    local prompt_cost = window.request_tokens({ { role = "user", content = COMPACT_PROMPT } })
    local budget = limit - window.reply_safety(limit) - math.min(want, window.REPLY_MIN) - prompt_cost
    local effort = sess.compact_effort or (sess.effort and M.COMPACT_EFFORT) or nil
    if route.effort == false then effort = nil end
    local model = route.model or sess.model
    local function too_small()
      fail(M.ERR.context_window, string.format(
        "cannot compact: even a shortened summary request does not fit the %d-token context "
        .. "window of %s (the system prompt alone is about %d tokens)",
        limit, tostring(route.model or sess.model), window.request_tokens({}, sys)))
    end
    -- One summary call: a model call like any other, so one span:turn record,
    -- marked as compaction, and its tokens on sess.usage. Not the
    -- conversation's measured size, though (that is reset below), and not one
    -- of its turns.
    local function summarise(msgs, reply)
      local est = window.request_tokens(msgs, sys)
      local msg, stop = stream({ model = model,
        max_tokens = window.reply_tokens(reply, limit, est),
        reasoning_effort = effort, system = sys, messages = msgs, stream = true }, nil)
      record_call(bog.telemetry, { run_id = opts.run_id or sess.id, agent_id = sess.id,
                                   parent_id = opts.parent_id or sess.parent_id },
                  model, msg, stop, nil, { compaction = true, provider = call_provider(route),
                                              task_shape = sess.task_shape })
      add_usage(sess, msg, stop)
      msg.usage, msg.cut = nil, nil
      return msg_text(msg)
    end

    if budget <= 0 then too_small() end
    local base, n_cut, fits = shrink_for_summary(sess.messages, sys, budget)
    local chunks, needed
    if not fits then
      -- The chunk prompt is longer than COMPACT_PROMPT; its requests get
      -- that much less room.
      local chunk_budget = budget - math.max(0,
        window.request_tokens({ { role = "user", content = string.format(CHUNK_PROMPT, 99999) } }) - prompt_cost)
      chunks, needed = chunks_for_summary(base, sys, chunk_budget, M.COMPACT_MAX_CHUNKS)
    end
    if fits then
      if n_cut > 0 then
        bog.log(string.format("compaction: the conversation is larger than the summary model's "
          .. "%d-token window; %d large part(s) cut in the request", limit, n_cut))
      end
      summary = summarise(with_prompt(base, COMPACT_PROMPT), want)
    elseif chunks then
      n_chunks = #chunks
      bog.log(string.format("compaction: the conversation is larger than the summary model's "
        .. "%d-token window; %d large part(s) cut, summarising it in %d chunks",
        limit, n_cut, #chunks))
      -- Every chunk summary has to fit in the one merge request, so each is
      -- asked for its share of that request's room.
      local reply = math.max(256, math.min(want, math.floor(budget / #chunks)))
      local parts = {}
      for k, chunk in ipairs(chunks) do
        local text = summarise(with_prompt(chunk, string.format(CHUNK_PROMPT, math.floor(reply * 0.7))), reply)
        parts[k] = text
      end
      -- A model can write past the length it was asked for: cut each part to
      -- its share rather than send a merge request over the window.
      local function merge_msgs(texts)
        local out = { string.format(MERGE_OPENER, #texts) }
        for k, t in ipairs(texts) do out[#out + 1] = string.format("\n## Part %d\n%s", k, t) end
        return { { role = "user", content = table.concat(out, "\n") .. "\n\n" .. COMPACT_PROMPT } }
      end
      local merge = merge_msgs(parts)
      if window.request_tokens(merge, sys) > budget + prompt_cost then
        local share = math.floor(budget * 3 / #parts)
        for k, t in ipairs(parts) do
          if #t > share then parts[k] = window.head(t, share) .. "\n[... part summary cut ...]" end
        end
        merge = merge_msgs(parts)
      end
      if window.request_tokens(merge, sys) > budget + prompt_cost then too_small() end
      summary = summarise(merge, want)
    else
      local fitted, n_left = drop_for_summary(base, sys, budget)
      if not fitted then too_small() end
      -- A counted warning: a summary that silently forgot the start of the
      -- work is the failure this whole path exists to avoid.
      n_dropped = n_left
      sess.usage = sess.usage or { input = 0, output = 0, cached = 0, cache_write = 0, turns = 0 }
      sess.usage.compact_dropped = (sess.usage.compact_dropped or 0) + n_left
      bog.log(string.format("compaction WARNING: the conversation needs %s summary requests of the "
        .. "%d-token window (at most %d); %d large part(s) cut, %d earlier message(s) left out",
        needed == math.huge and "more" or tostring(needed), limit, M.COMPACT_MAX_CHUNKS, n_cut, n_left))
      summary = summarise(with_prompt(fitted, COMPACT_PROMPT), want)
    end
  end

  -- What survives verbatim: the most recent messages, up to a token budget,
  -- starting at a message boundary that keeps every tool call with its result
  -- (window.tail_start says why an assistant message is that boundary).
  --
  -- This used to keep everything after the last plain-text user message. In
  -- an agent turn that message is the task itself -- every later user message
  -- carries tool results -- so a long task kept its whole transcript, added a
  -- summary on top, and grew past the window while "compacting".
  local msgs = sess.messages
  local keep = window.keep_budget(M.compact_threshold(sess))
  local start = window.tail_start(msgs, keep)

  -- The request being worked on survives in words even when the turn that
  -- asked for it is summarised away: the most recent plain-text user message,
  -- unless the kept tail already has one. A previous compaction's first
  -- message is plain text too; take the request out of it rather than nesting
  -- one summary inside the next.
  local task
  local tail_has_request = false
  for i = start, #msgs do
    if msgs[i].role == "user" and type(msgs[i].content) == "string" then tail_has_request = true; break end
  end
  if not tail_has_request then
    for i = start - 1, 1, -1 do
      local m = msgs[i]
      if m.role == "user" and type(m.content) == "string" then task = M.compaction_request(m.content); break end
    end
  end
  if task and #task > keep * 4 then
    task = task:sub(1, keep * 4) .. "\n[... request truncated at compaction ...]"
  end

  local first, gstats
  if graph then
    first, gstats = cg.compact(sess, msgs, start, task, { threshold = M.compact_threshold(sess) })
  else
    local parts = { COMPACT_PREAMBLE, summary }
    if task and task ~= "" then parts[#parts + 1] = "\n" .. COMPACT_REQUEST .. "\n" .. task end
    if start <= #msgs then parts[#parts + 1] = "\n" .. COMPACT_CONTINUES end
    first = table.concat(parts, "\n")
  end
  local newmsgs = { { role = "user", content = first } }
  for i = start, #msgs do newmsgs[#newmsgs + 1] = msgs[i] end
  sess.messages = newmsgs
  sess._compacted_n = #newmsgs

  -- Forget the measured size. It described the request *before* compaction,
  -- and leaving it in place would keep the threshold tripped on every
  -- subsequent turn -- compacting an already-compacted conversation in a loop
  -- until there was nothing left of it. The next response measures the truth.
  if sess.usage then
    sess.usage.last_input = nil
    sess.usage.last_input_n = nil
    sess.usage.compactions = (sess.usage.compactions or 0) + 1
  end
  local after = 0
  for _, m in ipairs(newmsgs) do after = after + #msg_text(m) end
  if opts.on_compact then opts.on_compact(summary or first) end
  -- Sizes, not text: a handler that wants the summary can read the first
  -- message, and shipping it on the event would put a few thousand tokens on
  -- the bus every time.
  events.emit("context:compacted", { session = sess.id, before = total, after = after,
    mode = graph and "graph" or "summary", outline_bytes = gstats and gstats.outline_bytes or nil,
    chunks = n_chunks, dropped = n_dropped })
  return true
end

-- ---- the turn loop ---------------------------------------------------------
-- Make a session's message list valid to send. Two ways a turn dies mid-flight
-- and leaves it un-sendable, each of which the API answers with a permanent
-- HTTP 400 (it 400s every subsequent turn too, since the broken history
-- persists to the store and to --resume):
--
--   1. Cancelled between issuing tool calls and writing their results (Ctrl-C
--      during a slow tool): a trailing assistant `tool_use` with no matching
--      `tool_result`. We fill each unanswered id with a synthetic
--      "[interrupted]" result so the conversation reads as "the tools were
--      cancelled" rather than becoming permanently unsendable.
--   2. Two `user` messages in a row (cancelled mid-stream before the assistant
--      replied, then a new prompt): the API requires alternation. We coalesce
--      adjacent user messages into one turn.
--
-- Idempotent; a no-op on already-valid history. Runs at the top of every turn
-- (so a corrupted session self-heals) and at each front end's cancel site (so
-- the *saved* transcript is clean immediately).
-- Convert any in-flight (`pending`) tool-result markers into interrupted
-- results. A tool checkpointed as "about to run" but never checkpointed with a
-- result was executing when the process died: its side effect may be half
-- applied, so it must be answered as interrupted rather than re-run.
local function finalize_pending(sess)
  local changed = false
  for _, m in ipairs(sess.messages or {}) do
    if m.role == "user" and type(m.content) == "table" then
      for _, b in ipairs(m.content) do
        if b.type == "tool_result" and b.pending then
          b.content = "[interrupted]"; b.is_error = true; b.pending = nil
          changed = true
        end
      end
    end
  end
  return changed
end
M.finalize_pending = finalize_pending

function M.repair_history(sess)
  local msgs = sess and sess.messages
  if type(msgs) ~= "table" then return false end
  local changed = finalize_pending(sess)

  -- (1) answer any dangling tool_use
  local i = 1
  while i <= #msgs do
    local m = msgs[i]
    if m.role == "assistant" and type(m.content) == "table" then
      local pending = {}
      for _, b in ipairs(m.content) do
        if b.type == "tool_use" then pending[#pending + 1] = b.id end
      end
      if #pending > 0 then
        local nxt = msgs[i + 1]
        local have = {}
        if nxt and nxt.role == "user" and type(nxt.content) == "table" then
          for _, b in ipairs(nxt.content) do
            if b.type == "tool_result" and b.tool_use_id then have[b.tool_use_id] = true end
          end
        end
        local results = {}
        for _, id in ipairs(pending) do
          if not have[id] then
            results[#results + 1] = {
              type = "tool_result", tool_use_id = id,
              content = "[interrupted]", is_error = true,
            }
          end
        end
        if #results > 0 then
          if nxt and nxt.role == "user" and type(nxt.content) == "string" then
            local text = nxt.content
            nxt.content = results
            if text ~= "" then nxt.content[#nxt.content + 1] = { type = "text", text = text } end
          elseif nxt and nxt.role == "user" and type(nxt.content) == "table" then
            for k = #results, 1, -1 do table.insert(nxt.content, 1, results[k]) end
          else
            table.insert(msgs, i + 1, { role = "user", content = results })
          end
          changed = true
        end
      end
    end
    i = i + 1
  end

  -- (2) coalesce consecutive same-role user messages into one turn
  i = 2
  while i <= #msgs do
    local prev, cur = msgs[i - 1], msgs[i]
    if prev.role == "user" and cur.role == "user" then
      local function as_blocks(c)
        if type(c) == "table" then return c end
        return (c ~= nil and c ~= "") and { { type = "text", text = c } } or {}
      end
      local merged = as_blocks(prev.content)
      for _, b in ipairs(as_blocks(cur.content)) do merged[#merged + 1] = b end
      prev.content = merged
      table.remove(msgs, i)
      changed = true
    else
      i = i + 1
    end
  end

  return changed
end

-- ---- resuming an interrupted turn, by case (BSWARM-41) ----------------------
-- A turn a shutdown or a crash cut off leaves tool calls without a real
-- answer: a `pending` intent block (the call had started) or no block at all
-- (it never started). Before the model is asked again each one is answered
-- for what it is, and none is run again:
--
--   parked     the call waits as an approval (a durable waitpoint): it runs
--              once if approved (approvals.lua replays it and puts the real
--              result here, serveloop.answer_interrupted)
--   unknown    it had started and its tool has an effect (write, bash, an
--              unknown tool): it may have half happened
--   not run    it never started, or it was a read: nothing happened
--
-- Every text starts "[interrupted]", the marker the rest of the core knows.
M.INTERRUPTED = {
  parked = "[interrupted] parked for approval %s: it runs once if approved; do not repeat it",
  unknown = "[interrupted] outcome unknown: this call was running when the turn was cut off "
    .. "and may have partly happened; check its effect before repeating it",
  not_run = "[interrupted] not executed",
}

local function effect_of(name)
  local tools = bog and bog.tools
  if tools and tools.effect_of then
    local ok, e = pcall(tools.effect_of, name)
    if ok and type(e) == "string" then return e end
  end
  return "unknown"
end

-- repair_interrupted(sess, opts) -> changed, counts{parked, unknown, not_run}
-- opts.waitpoint(name, input) -> approval id | nil: the call is parked.
function M.repair_interrupted(sess, opts)
  opts = opts or {}
  local msgs = sess and sess.messages
  local counts = { parked = 0, unknown = 0, not_run = 0 }
  if type(msgs) ~= "table" then return false, counts end
  local changed = false
  local function answer(use, started)
    local wp
    if opts.waitpoint and use.name then
      local okw, id = pcall(opts.waitpoint, use.name, use.input or {})
      if okw then wp = id end
    end
    if type(wp) == "string" or type(wp) == "number" then
      counts.parked = counts.parked + 1
      return M.INTERRUPTED.parked:format(tostring(wp))
    end
    local e = effect_of(use.name)
    if started and e ~= "read" and e ~= "pure" then
      counts.unknown = counts.unknown + 1
      return M.INTERRUPTED.unknown
    end
    counts.not_run = counts.not_run + 1
    return M.INTERRUPTED.not_run
  end
  local i = 1
  while i <= #msgs do
    local m = msgs[i]
    if m.role == "assistant" and type(m.content) == "table" then
      local uses = {}
      for _, b in ipairs(m.content) do
        if b.type == "tool_use" and b.id ~= nil then uses[#uses + 1] = b end
      end
      if #uses > 0 then
        local nxt = msgs[i + 1]
        if not (nxt and nxt.role == "user") then
          nxt = { role = "user", content = {} }
          table.insert(msgs, i + 1, nxt)
        elseif type(nxt.content) ~= "table" then
          local text = nxt.content
          nxt.content = {}
          if type(text) == "string" and text ~= "" then nxt.content[1] = { type = "text", text = text } end
        end
        local by_id = {}
        for _, b in ipairs(nxt.content) do
          if b.type == "tool_result" and b.tool_use_id ~= nil then by_id[b.tool_use_id] = b end
        end
        local missing = {}
        for _, u in ipairs(uses) do
          local r = by_id[u.id]
          if r and r.pending then
            r.content, r.is_error, r.pending = answer(u, true), true, nil
            changed = true
          elseif not r then
            missing[#missing + 1] = { type = "tool_result", tool_use_id = u.id,
              content = answer(u, false), is_error = true }
          end
        end
        -- results go before any text in the message, in call order
        for k = #missing, 1, -1 do table.insert(nxt.content, 1, missing[k]) end
        if #missing > 0 then changed = true end
      end
    end
    i = i + 1
  end
  if M.repair_history(sess) then changed = true end
  return changed, counts
end

-- Append a user turn, merging into a trailing user message rather than creating
-- two user messages in a row (which the API rejects). Used for the opening
-- prompt and for mid-turn injected input alike, so both keep role alternation.
local function append_user(sess, text)
  text = util.to_valid_utf8(text)
  -- a prompt naming a stored image (an attachment, /image) carries it as an
  -- image block (BBENCH-29)
  local content = images.resolve(text, sess)
  if type(content) == "table" then
    local last = sess.messages[#sess.messages]
    if last and last.role == "user" then
      if type(last.content) == "string" then
        last.content = last.content ~= "" and { { type = "text", text = last.content } } or {}
      elseif type(last.content) ~= "table" then last.content = {} end
      for _, b in ipairs(content) do last.content[#last.content + 1] = b end
    else
      sess.messages[#sess.messages + 1] = { role = "user", content = content }
    end
    return
  end
  local last = sess.messages[#sess.messages]
  if last and last.role == "user" then
    if type(last.content) == "string" then
      last.content = (last.content ~= "" and (last.content .. "\n\n") or "") .. text
    elseif type(last.content) == "table" then
      last.content[#last.content + 1] = { type = "text", text = text }
    else
      last.content = text
    end
  else
    sess.messages[#sess.messages + 1] = { role = "user", content = text }
  end
end
M.append_user = append_user

-- Run (or finish) the tool calls an assistant message asks for, writing each
-- result into a single following user message and CHECKPOINTING around every
-- one -- an intent marker before it runs (so a crash mid-tool is recoverable)
-- and the result after. Resumable: a tool that already has a result is not
-- re-run, so a turn interrupted after tool 2 of 5 continues at tool 3 without
-- repeating the first two (which may have had side effects). `idx` is the
-- assistant message's index in sess.messages. Returns true if it had tools.
local function run_tool_round(sess, msg, idx, run_tool, on_tool, checkpoint, tctx)
  local uses = {}
  for _, b in ipairs(msg.content) do
    if b.type == "tool_use" then uses[#uses + 1] = b end
  end
  if #uses == 0 then return false end

  local rmsg = sess.messages[idx + 1]
  if not (rmsg and rmsg.role == "user" and type(rmsg.content) == "table") then
    rmsg = { role = "user", content = {} }
    table.insert(sess.messages, idx + 1, rmsg)
  end
  local resulted = {}
  for _, b in ipairs(rmsg.content) do
    if b.type == "tool_result" and not b.pending then resulted[b.tool_use_id] = true end
  end

  for _, b in ipairs(uses) do
    if not resulted[b.id] then
      -- intent checkpoint: this tool is about to run
      local block = { type = "tool_result", tool_use_id = b.id, content = "", pending = true }
      rmsg.content[#rmsg.content + 1] = block
      checkpoint()

      if on_tool then on_tool(b.name, b.input) end
      -- One tool span (span:tool, and OTLP when on). The OTLP span is the
      -- coroutine's current one while the tool runs, so the gate's own
      -- invocation spans (lua/invoke.lua) nest under it. Name and id only:
      -- the input and result can hold anything.
      local t0 = bog.telemetry and bog.telemetry.now_ms() or nil
      local ospan = tctx and tctx.otlp and require("otlp").start{
        name = "execute_tool " .. tostring(b.name), parent = tctx.otlp, attrs = {
          ["gen_ai.operation.name"] = "execute_tool", ["gen_ai.tool.name"] = tostring(b.name),
          ["gen_ai.tool.call.id"] = b.id and tostring(b.id) or nil } } or nil
      local prev_span = ospan and require("otlp").push(ospan)
      -- Keyed by (thread, tool_use id, tool, input): a call that already ran
      -- returns its recorded result, and one that started and never recorded
      -- an outcome is not run again (lua/effects.lua).
      local ok, res = pcall(require("effects").run,
        { thread_id = sess.id, round = idx, tool_use_id = b.id, name = b.name, input = b.input },
        run_tool, b.name, b.input)
      -- cut off, not returned: the turn ends here as a killed one would,
      -- with the call's pending block and no result
      if not ok and require("effects").is_cut_off(res) then
        if ospan then require("otlp").restore(prev_span) end
        error(res, 0)
      end
      local content = ok and res or ("Tool error: " .. tostring(res))
      if type(content) ~= "string" then content = tostring(content) end
      local tool_ok = content:sub(1, 11) ~= "Tool error:"
      if ospan then
        local otlp = require("otlp")
        otlp.restore(prev_span)
        otlp.finish(ospan, nil, (not tool_ok) and (content:match("^Tool error: (%[[%w_]+%])") or "tool error") or nil)
      end
      if tctx and bog.telemetry then
        bog.telemetry.tool(tctx, { name = b.name, ok = tool_ok, ms = t0 and (bog.telemetry.now_ms() - t0) or nil })
      end
      content = util.to_valid_utf8(content)
      -- an image a tool returned (read of a png: lua/images.lua) becomes an
      -- image block next to the text (BBENCH-29)
      local resolved = images.resolve_result(content, sess)
      if events.any("tool:refused")
          and content:find("^Tool error: %[permission_error%]") then
        events.emit("tool:refused", { session = sess.id, name = b.name, reason = content })
      end
      -- result checkpoint: finalise the marker in place
      block.content = resolved
      block.is_error = (not tool_ok) or nil
      block.pending = nil
      checkpoint()
    end
  end
  return true
end

-- True (plus the assistant message's index) if the session's last exchange is
-- an unfinished tool round: the final assistant message asked for tools that
-- have no non-pending result yet -- i.e. a turn that was interrupted.
function M.incomplete_turn(sess)
  local msgs = sess and sess.messages
  if type(msgs) ~= "table" then return false end
  for i = #msgs, 1, -1 do
    local m = msgs[i]
    if m.role == "assistant" then
      if type(m.content) ~= "table" then return false end
      local ids, any = {}, false
      for _, b in ipairs(m.content) do
        if b.type == "tool_use" then ids[b.id] = true; any = true end
      end
      if not any then return false end
      local resulted = {}
      local nxt = msgs[i + 1]
      if nxt and nxt.role == "user" and type(nxt.content) == "table" then
        for _, b in ipairs(nxt.content) do
          if b.type == "tool_result" and not b.pending then resulted[b.tool_use_id] = true end
        end
      end
      for id in pairs(ids) do if not resulted[id] then return true, i end end
      return false
    end
  end
  return false
end

-- Backstop against a turn that never converges: the tool loop below is
-- `while true`, so without a cap a model can round-trip tools forever (or, on a
-- local model, burn wall-clock thinking without acting). Generous enough that a
-- normal turn (< ~20 rounds) never notices; low enough that a furnace stops.
-- Overridable per turn (opts.max_rounds) or per session (sess.max_rounds).
M.MAX_ROUNDS = 80
-- With this many rounds left the model is told, once, so that it can save what
-- it has rather than be stopped in the middle of it. A turn that was given
-- fewer than twice as many is not told.
M.WRAP_UP_ROUNDS = 5

-- run_on(sess, user_text, on_text, opts): run one user turn to completion.
-- opts: { async, system=fn, tools=fn, run_tool=fn(name,input), on_tool=fn(name,input),
--         model=, route=, effort= }
-- effort follows the same precedence as the model: this call's opts.effort,
-- then the agent's sess.effort. `none` means "send no effort setting".
-- How many times one turn resumes a server-paused reply (stop pause_turn).
M.MAX_PAUSE_RESUMES = 5

-- Agent-free main (docs/actors-and-bus.md Phase 4). A worker state's
-- `worker` table has the worker-side half (stopped, tick); the main state's
-- has only the spawner's API.
function M.on_main_thread()
  local w = rawget(_G, "worker")   -- rawget: strict mode refuses an unset global
  return not (type(w) == "table" and w.stopped ~= nil)
end

-- Main-thread turns cross to an actor. A turn run_on is asked for on the main
-- thread, from a scheduler actor (the REPL's, the cTUI's, the studio's,
-- turnevents', a loop worker's, the serve loop's), runs its model loop on a
-- worker actor through workers.session_turn: tool calls, asks and the front
-- end's hooks come back here and run in the caller's coroutine, so the turn
-- reads the same to its caller while main only does IO and UI. A model
-- handoff's request view crosses as its data (threadmodel.spec_of), and
-- specialist dispatch is decided here before the turn crosses (its specialist
-- is a child, which runs on an actor of its own). The turns that stay on main
-- are listed under main_exempt below.
-- BOGGART_ACTOR_TURNS=0 (or actor_turns = false) keeps every turn on main;
-- opts.on_main keeps one there.
M.actor_turns = os.getenv("BOGGART_ACTOR_TURNS") ~= "0"
-- Lua source run on each crossing turn's actor before its turn (a test's
-- scripted model); nil in normal use.
M.actor_setup = nil

-- transport_patched() -> true when this thread's http.begin is no longer the
-- one boot installed (a test's offline stub): a turn on an actor would make
-- its requests with the actor's own http, past the stub.
local HTTP_BEGIN = type(rawget(_G, "http")) == "table" and http.begin or nil
function M.transport_patched()
  local h = rawget(_G, "http")
  return HTTP_BEGIN ~= nil and not (type(h) == "table" and h.begin == HTTP_BEGIN)
end

-- The guard: with agent_free_main on (the default), an agent turn that would
-- still run on the main thread is refused rather than run, so a path that
-- keeps turns there fails loudly instead of quietly costing the UI loop its
-- latency. BOGGART_AGENT_FREE_MAIN=0 turns it off for a process, and so does
-- BOGGART_ACTOR_TURNS=0 (which asks for turns on main) unless the guard is
-- asked for by name. main_turns counts every turn that ran on main, exempt
-- or not; main_exempt_turns counts them by the exemption that let them.
do
  local v = os.getenv("BOGGART_AGENT_FREE_MAIN")
  if v == nil or v == "" then v = M.actor_turns and "1" or "0" end
  M.agent_free_main = v ~= "0"
end
M.main_turns = 0
M.main_exempt_turns = {}

-- in_process(opts) -> true when the turn's model is code on this thread: a
-- scripted transport (opts.stream), an http.begin stub, or a replaced
-- api.run_on (a test's stubbed turn). There is no remote round trip to move
-- off main, and an actor would bypass the code: it has its own http and its
-- own run_on. These are test and bench seams, not a user's agent.
local RUN_ON -- the real run_on, set below
function M.in_process(opts)
  return (type(opts) == "table" and opts.stream ~= nil) or M.transport_patched()
    or (RUN_ON ~= nil and M.run_on ~= RUN_ON)
end

-- main_exempt(sess, opts) -> why | nil: the turns that run on main by design,
-- so the guard lets them through.
--   "in-process transport": in_process above.
--   "learned routing": the turn is answered by a learned workflow run
--     (learning.route), not a model loop: no model call is made, and its
--     binding holds live Lua providers and the session's authority objects,
--     which have no plain form to cross with.
-- Anything else that cannot cross (a caller outside the scheduler, opts.on_main
-- on a turn with a real transport, an unknown messages_view) is refused.
function M.main_exempt(sess, opts)
  if M.in_process(opts) then return "in-process transport" end
  if (opts and opts.learning) or (type(sess) == "table" and sess.learning) then
    return "learned routing"
  end
  return nil
end

-- The specialist-dispatch step of a turn (lua/dispatch.lua, opt-in): when the
-- fresh request is "different enough" from what this agent does, a child
-- specialist answers it. -> msg, "delegated" | nil (answer it here). A
-- scripted transport means "answer here, with this mock", so it never
-- dispatches; nor does a resumed turn (user_text == nil), a delegated child
-- (dispatch.depth > 0, which would recurse) or a turn already past this step
-- (opts.no_dispatch: decided on main before the turn crossed to an actor).
local function dispatch_turn(sess, user_text, opts, sink)
  if user_text == nil or opts.stream or opts.no_dispatch then return nil end
  if not (bog.dispatch and bog.dispatch.enabled() and bog.dispatch.depth == 0) then return nil end
  local cur_skills = (sess.agent and sess.agent.skills) or sess.skills or {}
  local a = bog.dispatch.assess(user_text, cur_skills, sess)
  if not (a.delegate and #a.skills > 0) then return nil end
  sink("[dispatch] routing to a " .. tostring(a.match) .. " specialist (" .. a.reason .. ")\n")
  local text = bog.dispatch.delegate(user_text, a.skills, nil)
  -- delegation unavailable/failed: answer locally
  if not text then return nil end
  sink(text)
  local msg = { role = "assistant", content = { { type = "text", text = text } } }
  sess.messages[#sess.messages + 1] = msg
  return msg, "delegated"
end

function M.run_on(sess, user_text, on_text, opts)
  opts = opts or {}
  if M.on_main_thread() then
    -- A caller outside the scheduler (a main chunk, a plain function call):
    -- a real model call yields "io", so the turn becomes a one-shot scheduler
    -- actor (sched.drive) and crosses from there like any other.
    if not coroutine.isyieldable() and M.actor_turns and not opts.on_main
      and not M.in_process(opts) then
      local sched = (bog and bog.sched) or require("sched")
      return sched.drive(function() return M.run_on(sess, user_text, on_text, opts) end)
    end
    local why = opts.on_main and "opts.on_main" or "actor_turns is off"
    if M.actor_turns and not opts.on_main then
      -- dispatch is decided here, where the specialist can be spawned (an
      -- actor has no swarm); the rest of the turn crosses without it
      if user_text ~= nil and not opts.stream and not opts.no_dispatch then
        if bog.ensure_session then pcall(bog.ensure_session, sess) end
        local msg, stop = dispatch_turn(sess, user_text, opts, function(t)
          if on_text then on_text(t) end
          if events.any("turn:text") then events.emit("turn:text", { session = sess.id, text = t }) end
        end)
        if msg then
          if opts.checkpoint then pcall(opts.checkpoint) end
          return msg, stop
        end
        opts = setmetatable({ no_dispatch = true }, { __index = opts })
      end
      local okw, W = pcall(require, "workers")
      if okw and W.session_turn then
        local crossed, msg, stop = W.session_turn(sess, user_text, on_text, opts,
          M.actor_setup and { setup = M.actor_setup } or nil)
        if crossed then return msg, stop end
        why = msg
      end
    end
    M.main_turns = M.main_turns + 1
    local exempt = M.main_exempt(sess, opts)
    if exempt then
      M.main_exempt_turns[exempt] = (M.main_exempt_turns[exempt] or 0) + 1
    elseif M.agent_free_main then
      error("agent turn refused on the main thread (agent_free_main is on): " .. tostring(why)
        .. "; run it on an actor (workers.session_turn, workers.coordinator)", 0)
    end
  end
  -- Learn a local server's real context window / slot count once (a fast
  -- localhost GET, cached per endpoint). Off the turn's hot path but before the
  -- first request, so context_limit and the agent cap are right from turn one.
  fetch_props()
  -- The transport is overridable so a test/bench can inject a scripted model and
  -- drive the whole loop deterministically with no network (boggart had no such
  -- seam -- the "mock wire" was only "point at a local server"). A scripted
  -- stream(body, sink) returns the same (msg, stop) shape as stream_async.
  --
  -- WHICH MODEL, WHERE. Resolved once per run and carried on every request of
  -- this turn. Precedence: what this CALL asked for (opts.model / opts.route),
  -- then what this AGENT was given (sess.route / sess.model), then the
  -- configured endpoint. A spec may name a preset, so "use ds4 for this child"
  -- switches the model, the endpoint, the wire and the credential in one word.
  local route = require("route").resolve(
    opts.route or opts.model or sess.route or sess.model)
  sess.resolved_route = route   -- so a status line can say where a turn went
  -- The effort this turn asks for. A caller that passes it as a run option
  -- (workers.agents, loop) used to be ignored -- only sess.effort was read --
  -- so worker turns went out with no effort at all. `none` is the spawn tool's
  -- and /effort's "no setting": it must never reach the wire as a level.
  local effort = opts.effort
  if effort == nil or effort == "" then effort = sess.effort end
  -- Neither set one: the level saved in the preset this turn is routed to. (On
  -- any other route `effort` is the catalog's yes/no, not a level.)
  if (effort == nil or effort == "") and type(route.effort) == "string" then effort = route.effort end
  if effort == "none" or effort == "" then effort = nil end
  -- A turn is the thing that makes a conversation worth storing, so this is
  -- where the row is created (bog.new_session deliberately does not). Sessions
  -- that already have an id -- resumed ones, and every spawned agent, whose row
  -- comes from thread_create -- pass straight through.
  if bog.ensure_session then pcall(bog.ensure_session, sess) end
  -- Bind this coroutine to the session for the whole turn, so tool and
  -- permission events emitted deep in invoke/perm can say whose turn they
  -- belong to (events.session_id). Restored on every exit path.
  local prev_session = events.bind_session(sess.id)
  local session_binding <close> = setmetatable({}, { __close = function()
    events.bind_session(prev_session)
  end })
  local stream_impl = opts.stream or stream_async
  local stream = function(body, sink, think_sink)
    return stream_impl(body, sink, think_sink, route)
  end
  local system = opts.system or function() return bog.prompt.system() end
  -- A turn without agent options (thread.agent_opts) is still a turn of this
  -- project: the MCP servers it switches off are not offered, nor run below.
  local thread = require("thread")
  local tools_fn = opts.tools or function() return thread.without_hidden_mcp(bog.tools.offered(sess)) end
  -- Gate by default. If the front end did not pass its own run_tool, wrap the
  -- raw dispatcher in the permission gate rather than running tools blind -- the
  -- old default (bare bog.tools.run) let headless/one-shot/swarm turns run
  -- write/edit/bash with no policy at all. With no interactive approver the wrap
  -- resolves gated tools via perm.headless_decision (default allow, overridable).
  local run_tool = opts.run_tool
    or (bog.perm and bog.perm.wrap_run(bog.tools.run, bog.perm.state()))
    or bog.tools.run
  local on_tool = opts.on_tool or bog.log_tool
  -- Optional live-reasoning sink. Reasoning models (gpt-oss, qwen3, o-series,
  -- extended-thinking Claude) stream a long reasoning phase before the answer;
  -- a front end that passes on_think shows it live instead of sitting silent.
  local on_think = opts.on_think
  -- Durable checkpoint: persist the transcript after the assistant message and
  -- after every tool result, so a crash/cancel loses at most the tool that was
  -- in flight. Front ends pass save_session / thread_save; default is a no-op.
  local checkpoint = opts.checkpoint or function() end
  -- Budgets: bound the tool loop (rounds) and, for a spawned worker, its output
  -- tokens (≈ cost / wall-clock on a local model). Defaults are generous; a
  -- spawned agent carries a tighter token_budget from thread.new_agent.
  local max_rounds = tonumber(opts.max_rounds or sess.max_rounds) or M.MAX_ROUNDS
  local token_budget = tonumber(opts.token_budget or sess.token_budget)
  local rounds = 0
  local told = false -- that the rounds are running out
  local paused = 0 -- pause_turn resumes so far this turn
  local resume_pause = false -- this round resumes the reply the server paused
  -- Wall clock and money (lua/limits.lua): a tool is not started once the
  -- deadline has passed. The refusal is its result, so the transcript stays a
  -- valid tool_use/tool_result pair and the next round reports the stop.
  local limits = require("limits")
  do
    local dispatch = run_tool
    run_tool = function(name, input)
      if limits.expired(sess) then
        return "Tool error: [deadline] not run: this agent's wall-clock deadline has passed"
      end
      return dispatch(name, input)
    end
  end
  -- Telemetry: one turn span per model round (never per streamed delta). The
  -- whole fan-out shares run_id so KPIs group; ttfb is measured off the first
  -- non-empty delta in the sink below.
  local tel = bog.telemetry
  local tctx = { run_id = opts.run_id or sess.id, agent_id = sess.id,
                 parent_id = opts.parent_id or sess.parent_id }
  -- OTLP (lua/otlp.lua, off unless configured): one span for this user turn,
  -- the model calls and tools under it. The trace is the run's, so every
  -- agent of a fan-out shares it; a child's turn hangs under the tool span
  -- that spawned it when that is on this coroutine.
  do
    local otlp = require("otlp")
    if otlp.enabled() then
      local agent = (sess.agent and sess.agent.role) or sess.role
      tctx.otlp = otlp.start{ name = "invoke_agent " .. tostring(agent or "boggart"),
        parent = otlp.current(), trace_key = tctx.run_id, attrs = {
          ["gen_ai.operation.name"] = "invoke_agent", ["gen_ai.agent.id"] = tostring(sess.id),
          ["gen_ai.agent.name"] = agent and tostring(agent) or nil,
          ["gen_ai.request.model"] = sess.model and tostring(sess.model) or nil,
          ["boggart.run_id"] = tostring(tctx.run_id), ["boggart.thread_id"] = tostring(sess.id),
          ["boggart.parent_id"] = tctx.parent_id and tostring(tctx.parent_id) or nil,
          ["boggart.resume"] = user_text == nil } }
    end
  end
  local ttfb_t0, ttfb_ms = nil, nil

  -- Scrub to valid UTF-8 at INGEST -- the moment content joins the transcript --
  -- so ill-formed bytes never enter sess.messages or the store, and therefore
  -- cannot re-break the turn, a later turn, a --resume, or compaction. The JSON
  -- encoder passes bytes >= 0x80 through raw, so a single invalid byte here (a
  -- pasted binary, a file dropped in as text) would otherwise HTTP-400 the turn.
  if user_text ~= nil then
    -- A new prompt means the user has moved on: heal (abandon) any interrupted
    -- tool round rather than resume it, then start the new turn. Without this
    -- the API 400s here and on every turn after -- the "cancel -> 400 loop".
    append_user(sess, user_text)
    M.repair_history(sess)
  else
    -- No new prompt: this is a resume/continue. Finish an interrupted tool
    -- round in place -- in-flight tools become interrupted (not re-run), tools
    -- that never started are executed now -- so the turn picks up where the
    -- crash/cancel left it instead of discarding the work already done.
    local incomplete, idx = M.incomplete_turn(sess)
    if incomplete then
      finalize_pending(sess)
      run_tool_round(sess, sess.messages[idx], idx, run_tool, on_tool, checkpoint, tctx)
      checkpoint()
    end
  end

  events.emit("turn:start", {
    session = sess.id,
    -- A preview, not the prompt: a pasted file would otherwise ride on every
    -- turn:start. The full text is in sess.messages for anyone who needs it.
    preview = user_text and user_text:sub(1, 200) or nil,
    chars = user_text and #user_text or 0,
  })

  -- turn:end and turn:error come off a to-be-closed variable rather than a
  -- pcall wrapper around the loop. __close runs during the unwind, so the error
  -- keeps travelling to the caller untouched -- same value, same traceback,
  -- bog.try still sees a diagnosed api error as diagnosed. A pcall/rethrow
  -- would have moved the traceback to the rethrow line.
  --
  -- Caveat: if a swarm actor is dropped mid-turn (sched.kill), its coroutine is
  -- never resumed, so turn:end fires whenever that coroutine is collected, or
  -- not at all. Handlers must not assume every turn:start is paired.
  local stop_reason = nil
  local turn <close> = setmetatable({}, { __close = function(_, err)
    if tctx.otlp then
      require("otlp").finish(tctx.otlp, { ["boggart.stop"] = stop_reason and tostring(stop_reason) or nil },
        err ~= nil and tostring(type(err) == "table" and (err.kind or err.message) or err) or nil)
    end
    if err == nil then
      if sess.id ~= nil then pcall(require("effects").forget, sess.id) end
      events.emit("turn:end", { session = sess.id, stop = stop_reason })
    else
      events.emit("turn:error", {
        session = sess.id, message = tostring(err),
        kind = (type(err) == "table" and err.kind) or nil,
      })
    end
  end })

  -- Wrapped rather than replaced: turn:text is the one hot emit here
  -- (once per streamed delta), so the payload is built only when something is
  -- subscribed. events.any is a single table lookup once the name has resolved.
  local sink = function(chunk)
    if ttfb_t0 and not ttfb_ms and chunk and chunk ~= "" then
      ttfb_ms = tel and (tel.now_ms() - ttfb_t0) or nil
    end
    if on_text then on_text(chunk) end
    if events.any("turn:text") then
      events.emit("turn:text", { session = sess.id, text = chunk })
    end
  end

  -- An explicit session/turn host configuration enables automatic learned routing.
  -- Once admitted, failures and uncertain effects never retry through a model.
  local learning = opts.learning or sess.learning
  if user_text ~= nil and learning then
    local handle, selection, why = require("route").request(user_text,
      opts.context or learning.context or {}, learning)
    local snapshot = handle and handle:snapshot()
    sess.learning_run = handle
    sess.learning_selection = selection
    local result = snapshot and snapshot.result
    local text = type(result) == "string" and result
      or result ~= nil and require("json").encode(result)
      or "[learning] " .. tostring(snapshot and snapshot.status or why and why.code or "failed")
    local prefix = selection.fallback and "[learning fallback: " .. selection.reason .. "]\n" or ""
    text = prefix .. text
    sink(text)
    local msg = { role = "assistant", content = { { type = "text", text = text } } }
    sess.messages[#sess.messages + 1] = msg
    stop_reason = snapshot and snapshot.status or "denied"
    checkpoint()
    return msg, stop_reason
  end

  -- OPTIONAL auto-dispatch (dispatch_turn above)
  do
    local msg, stop = dispatch_turn(sess, user_text, opts, sink)
    if msg then stop_reason = stop; return msg, stop end
  end

  while true do
    -- Budget check at the top of each round: stop a turn that will not converge
    -- rather than let it loop or burn tokens forever. Reported as a distinct
    -- stop_reason so the exit contract (Phase 1) can treat it as a failure.
    rounds = rounds + 1
    local over_rounds = rounds > max_rounds
    local used_out = (sess.usage and sess.usage.output) or 0
    local over_tokens = token_budget and used_out >= token_budget
    if over_rounds or over_tokens then
      local why = over_rounds
        and ("hit the max of " .. max_rounds .. " tool rounds")
        or  ("used " .. used_out .. " output tokens (budget " .. token_budget .. ")")
      local note = "[budget] stopped: " .. why .. ". The turn did not converge; "
        .. "treat this as a failure, not a completion."
      if on_text then on_text("\n" .. note .. "\n") end
      local m = { role = "assistant", content = { { type = "text", text = note } } }
      sess.messages[#sess.messages + 1] = m
      stop_reason = over_rounds and "max_rounds" or "token_budget"
      return m, stop_reason
    end
    -- The same check for time and money. Past the deadline nothing more is
    -- asked of the model; over budget (this agent's or any ancestor's, which
    -- counts every descendant's spend) nothing more is bought.
    local limit_stop = (limits.expired(sess) and "deadline")
      or (limits.over_budget(sess) and "budget_usd") or nil
    if limit_stop then
      local note = limits.note(limit_stop, sess)
      if on_text then on_text("\n" .. note .. "\n") end
      local m = { role = "assistant", content = { { type = "text", text = note } } }
      sess.messages[#sess.messages + 1] = m
      stop_reason = limit_stop
      return m, stop_reason
    end

    -- Mid-turn steering: anything the user submitted while the turn was running
    -- is queued on sess.inbox and folded in here, so it rides the next request
    -- alongside the pending tool results. Merge-aware, so roles still alternate.
    -- Not while resuming a paused server turn: a user message after the paused
    -- reply would stop the server resuming it. It waits for the next round.
    if sess.inbox and #sess.inbox > 0 and not resume_pause then
      local pending = sess.inbox
      sess.inbox = {}
      for _, t in ipairs(pending) do append_user(sess, t) end
    end

    -- (compaction would rewrite the paused reply the server is to resume)
    if not resume_pause then M.maybe_compact(sess, opts) end
    -- after compaction, which would fold the notice into its summary
    local left = max_rounds - rounds + 1
    if not resume_pause and max_rounds >= 2 * M.WRAP_UP_ROUNDS then
      if left == 1 then
        append_user(sess, "[boggart] This is the last tool round of this turn: what you call now is run, and you "
          .. "do not see the result. If your work is not saved, or the task asks for a commit and there is none, "
          .. "do that now and nothing else. Otherwise end by saying what is done and what is not.")
      elseif left <= M.WRAP_UP_ROUNDS and not told then
        told = true
        append_user(sess, string.format("[boggart] %d tool rounds are left in this turn, this one included; "
          .. "then it is stopped as unfinished. Save your work first, and commit it if the task asks for a "
          .. "commit; check or polish only after that. End by saying what is done and what is not.", left))
      end
    end
    resume_pause = false

    -- MCP servers that died or changed their tool list since the last request
    -- (BPROJ-13): mark the dead down, re-list the changed, so this request
    -- offers what the servers offer now.
    if bog.mcphost and bog.mcphost.poll then
      local okp, perr = pcall(bog.mcphost.poll)
      if not okp then bog.log("mcp: poll failed: " .. tostring(perr)) end
    end

    local body = {
      -- the ROUTE's model: it may differ from sess.model when this call or this
      -- agent was pointed somewhere else
      model = route.model or sess.model,
      -- set below, once the tools are known: the clamp needs the whole prompt
      max_tokens = nil,
      system = system(),
      messages = request_messages(sess, opts),
      stream = true,
      -- Reasoning effort, when the user set one (/effort). Reasoning models
      -- (deepseek, gpt-oss, o-series) read it; others ignore it -- except the
      -- ones that REJECT it, which is why the catalog records the capability:
      -- `effort = false` on a model means the field is withheld rather than
      -- sent and 400'd. An uncatalogued model is unchanged (sent as before).
      reasoning_effort = (route.effort ~= false) and effort or nil,
    }
    -- Deferred tools ride as stubs on tool_search until the transcript loads
    -- them (lua/toolsearch.lua); a small, skill-scoped list passes through whole.
    local tools = require("toolsearch").offer(tools_fn(), sess)
    -- Tool routing (lua/toolroute.lua, every site opt-in): may narrow the offer,
    -- force one tool, or decide the next call outright. Any failure leaves the
    -- full offer exactly as it was.
    local rplan = bog.toolroute and bog.toolroute.plan(sess, tools) or nil
    if rplan then
      tools = rplan.tools or tools
      if rplan.tool_choice then body.tool_choice = { name = rplan.tool_choice } end
      if rplan.skip then
        local amsg = bog.toolroute.synth(sess, rplan.skip, rounds)
        sess.messages[#sess.messages + 1] = amsg
        checkpoint()
        run_tool_round(sess, amsg, #sess.messages, run_tool, on_tool, checkpoint, tctx)
        goto continue
      end
    end
    if #tools > 0 then body.tools = tools end
    fit_window(sess, route, body, opts)
    body.max_tokens = M.request_max_tokens(sess, route, body)

    ttfb_t0 = tel and tel.now_ms() or nil; ttfb_ms = nil
    tctx.call_start_ns = tctx.otlp and require("otlp").now_ns() or nil
    -- on_think streams the model's reasoning live (reasoning models emit a long
    -- reasoning phase before any answer -- without this the UI is silent the
    -- whole time and looks hung). ttfb counts the first *reasoning* token too, so
    -- "time to first output" reflects when the model actually started talking.
    -- Also built when only an observer wants turn:thinking (a remote console),
    -- so reasoning streams over the bus even with no front-end sink.
    local think_sink = (on_think or events.any("turn:thinking")) and function(chunk)
      if ttfb_t0 and not ttfb_ms and chunk and chunk ~= "" then
        ttfb_ms = tel and (tel.now_ms() - ttfb_t0) or nil
      end
      if on_think then on_think(chunk) end
      if chunk and chunk ~= "" and events.any("turn:thinking") then
        events.emit("turn:thinking", { session = sess.id, text = chunk })
      end
    end
    -- Under a deadline the call is abandoned when it arrives, not merely
    -- checked before the next one: a stalled or slow stream is exactly what a
    -- deadline is for.
    local function call_model()
      local okb, m, st = limits.bounded(sess.deadline_at, stream, body, sink, think_sink)
      if not okb then return nil, "deadline" end
      return m, st
    end
    local sent, msg, stop = pcall(call_model)
    if not sent then
      local err = msg
      if not (M.is_error(err) and err.window) then error(err, 0) end
      learn_window(sess, route, body, opts, err)
      msg, stop = call_model()
    end
    -- A forced tool some models then ignore (constraint suppression): ask once
    -- more with the choice withdrawn rather than accept a turn with no call.
    if msg and body.tool_choice then
      local called = false
      for _, b in ipairs(msg.content or {}) do if b.type == "tool_use" then called = true end end
      if not called and stop ~= "refusal" then
        body.tool_choice = nil
        if bog.toolroute then bog.toolroute.note_unforced(rplan) end
        msg, stop = call_model()
      end
    end
    if not msg then
      local note = limits.note("deadline", sess)
      if on_text then on_text("\n" .. note .. "\n") end
      local m = { role = "assistant", content = { { type = "text", text = note } } }
      sess.messages[#sess.messages + 1] = m
      stop_reason = "deadline"
      return m, stop_reason
    end
    if rplan and bog.toolroute then pcall(bog.toolroute.observe, rplan, msg) end
    stop_reason = stop -- what turn:end reports on the way out
    -- One turn span: model / TTFB / tokens / tool-calls / think-vs-output.
    -- Emitted before usage is scrubbed off msg, counted from the blocks the
    -- model produced this round.
    -- task_shape attributes the call to the repeated work it serves
    -- (lua/costledger.lua): calls per run of a shape is the flywheel's metric.
    record_call(tel, tctx, sess.model, msg, stop, ttfb_ms,
                { provider = call_provider(route), task_shape = sess.task_shape })
    -- Live progress counters the watchdog reads: turns taken vs tool rounds run.
    sess._turns = (sess._turns or 0) + 1
    -- Account before the message joins the transcript: `usage` and `cut` are
    -- our own annotations, and sending them back to the API on the next turn
    -- would be a wire-shape error. A call that reported no usage is counted
    -- as a turn but leaves the last measured prompt size alone: zero would
    -- read as "the conversation is empty", and the estimate of everything
    -- newer than the last measurement is the better figure.
    local u = add_usage(sess, msg, stop)
    sess.usage.turns = (sess.usage.turns or 0) + 1
    -- Into the spend ledger after every call, so a budget sees a child's
    -- spend at its own next round rather than when the child finishes.
    if u then limits.charge(sess, M.call_cost(u, route.model or sess.model, route)) end
    msg.cut = nil
    if u then
      -- The whole prompt, not just the uncached part. This is the number that
      -- says how close the conversation is to the context window, and with
      -- prompt caching on, input_tokens alone reads as near-zero on exactly
      -- the turns where the context is largest.
      sess.usage.last_input = (msg.usage.input_tokens or 0)
        + (msg.usage.cache_read_input_tokens or 0)
        + (msg.usage.cache_creation_input_tokens or 0)
      -- ...and how many messages that request carried, so context_used can
      -- add an estimate for the ones that arrive after it.
      sess.usage.last_input_n = #sess.messages

      -- A request that succeeded is proof the window is at least that big.
      --
      -- The table below is guesswork for anything but the models we know, and
      -- remote models increasingly have windows far larger than the 200k
      -- default -- in which case boggart would compact at 160k on a model that
      -- had another 800k to spare, throwing away context for nothing. The
      -- server just answered a request of this size, so the limit cannot be
      -- lower than it. Raise the assumption to fit the evidence, with headroom.
      --
      -- Only ever upwards, and only from a served request: a wrong guess makes
      -- boggart compact too eagerly, which is wasteful; guessing upwards
      -- without evidence would make it overflow, which fails the turn.
      local seen = sess.usage.last_input
      if seen > 0 and seen >= M.context_limit(sess) then
        sess.context_limit = math.floor(seen * 1.25)
        bog.log(string.format(
          "context window for %s is at least %d tokens (a request that size "
          .. "was served); assuming %d", tostring(sess.model), seen,
          sess.context_limit))
      end
      msg.usage = nil
    end
    sess.messages[#sess.messages + 1] = msg
    checkpoint() -- the assistant message (maybe carrying tool_use) is now durable

    -- Run its tools with per-result checkpointing (see run_tool_round). Every
    -- tool_result is scrubbed to valid UTF-8 and refusals are surfaced there,
    -- so this is still the single ingest point for tool output.
    local had_tools = run_tool_round(sess, msg, #sess.messages, run_tool, on_tool, checkpoint, tctx)
    if had_tools then sess._tools = (sess._tools or 0) + 1 end
    -- Graph memory: file digests for versions, and the harness's own expansion
    -- of collapsed records this round names (lua/ctxgraph/tools.lua).
    if had_tools and require("ctxgraph").enabled(sess) then
      local amsg = sess.messages[#sess.messages - 1]
      if amsg == msg then
        local okx, n = pcall(require("ctxgraph.tools").after_round, sess, msg, sess.messages[#sess.messages])
        if not okx then bog.log("graph auto-expand failed: " .. tostring(n))
        elseif n > 0 then checkpoint() end
        -- then the round itself goes into the graph, so graph_recall reaches
        -- the live tail before the next compaction (the outline is untouched)
        local okl, lerr = pcall(require("ctxgraph").ingest_live, sess)
        if not okl then bog.log("graph live ingest failed: " .. tostring(lerr)) end
      end
    end

    if had_tools then
      if stop ~= "tool_use" then return msg, stop end
    elseif stop == "refusal" then
      if on_text then on_text("\n[request refused by safety policy]\n") end
      return msg, stop
    elseif stop == "pause_turn" and paused < M.MAX_PAUSE_RESUMES then
      -- The server paused its own tool loop (a long server-side search). The
      -- reply is already in the transcript unchanged; asking again with it
      -- last resumes the turn where it stopped. No "continue" message: the
      -- trailing server call is what tells the server to resume. Capped, so a
      -- server that keeps pausing cannot hold the turn open forever.
      paused = paused + 1
      resume_pause = true
      goto continue
    else
      return msg, stop -- end_turn / max_tokens / stop_sequence
    end
    ::continue::
  end
end

-- Default single-agent entry point (unchanged behaviour): bog.session, sync.
-- The default turn. It runs through the session's agent record -- the same
-- record shape a swarm actor has -- so skills, tool filtering and prompt
-- assembly are one code path. A session with no skills gets the whole registry,
-- so this is behaviour-identical to the old direct call until skills are set.
function M.run_turn(user_text, on_text)
  local sess = bog.session
  if bog.active_session then
    local ok, s = pcall(bog.active_session)
    if ok and s then sess = s end
  end
  -- The row first, as run_one_turn does: session_agent keys the record by the
  -- session's id, so for a new conversation it used to raise (inside the
  -- pcall), and the first turn ran with neither the record's system prompt nor
  -- its tools. A record left from another conversation (before /new) names
  -- that conversation's row, so it is not reused either.
  if bog.ensure_session then pcall(bog.ensure_session, sess) end
  -- A record built under another role (or none) is rebuilt: /role takes
  -- effect on the next turn.
  local opts = sess.agent and sess.agent.id ~= nil and sess.agent.id == sess.id
    and sess.agent.role == sess.role and sess.agent.opts or nil
  -- With skill auto-routing on, the agent is rebuilt for every new turn: its
  -- skills (and so its tools and prompt) follow what this turn asks for.
  local reroute = user_text ~= nil and bog.skillrouter and bog.skillrouter.auto_enabled
    and bog.skillrouter.auto_enabled()
  if (not opts or reroute) and bog.thread and bog.thread.session_agent then
    local ok, rec = pcall(bog.thread.session_agent, sess, nil, user_text)
    if ok then opts = rec.opts
    elseif bog.thread.is_narrowed(sess) then
      error(rec, 0)   -- its role or a skill is gone: not a turn with every tool
    end
  end
  -- Checkpoint the default session to the store after each assistant message /
  -- tool result, so an interrupted turn survives to be resumed.
  opts = opts or {}
  if opts.checkpoint == nil then
    local merged = { checkpoint = function() pcall(bog.save_session) end }
    setmetatable(merged, { __index = opts })
    opts = merged
  end
  local res = table.pack(pcall(M.run_on, sess, user_text, on_text, opts))
  if bog.thread and bog.thread.session_finished then
    pcall(bog.thread.session_finished, sess, res[1] and "done" or "error")
  end
  if not res[1] then error(res[2], 0) end
  return table.unpack(res, 2, res.n)
end

-- Continue a turn that was interrupted mid-tool (no new prompt): finish the
-- unfinished tool round, then run to completion. A no-op-through-to-normal-run
-- if the session is already complete. Used by --resume and the cTUI on load.
function M.resume_turn(sess, on_text, opts)
  return M.run_on(sess, nil, on_text, opts)
end

-- Wire adapters are exposed under `_`-names for tests/wire.lua, which checks the
-- OpenAI Responses encode/decode pair without a live endpoint. They are internal;
-- nothing in the agent loop calls them by these names.
M._to_responses_body = to_responses_body
M._new_responses_decoder = new_responses_decoder
M._new_openai_decoder = new_openai_decoder
M._new_decoder = new_decoder
M._to_openai_body = to_openai_body
M._to_anthropic_body = to_anthropic_body

RUN_ON = M.run_on
return M
