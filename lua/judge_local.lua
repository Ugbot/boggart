-- judge_local.lua -- the jev rung served by a model on your own machine: no
-- key, no network beyond the loopback (docs/local-judge.md).
--
-- The ladder asks typed questions and reads numbers back (lua/judge.lua):
-- noul, choice, score. Any OpenAI-compatible chat server that reports token
-- log-probabilities (llama.cpp's server, vLLM, LM Studio and friends) can
-- answer those shapes: each question becomes a one-token constrained prompt
-- whose options are single-character labels, and the label probabilities in
-- the first token's top_logprobs ARE the distribution. Nothing is parsed out
-- of prose, so a model that rambles abstains instead of guessing.
--
--   config.judge.local_url    base URL, e.g. http://127.0.0.1:8080/v1
--                             (BOGGART_JUDGE_LOCAL_URL wins over it)
--   config.judge.local_model  model name sent on the wire (default "local";
--                             BOGGART_JUDGE_LOCAL_MODEL wins over it)
--   config.judge.local_wire   "logprobs" (default) or "systemone"
--                             (BOGGART_JUDGE_LOCAL_WIRE wins over it; a URL
--                             ending in /systemone implies systemone)
--
-- The systemone wire is for a local server that speaks System One itself
-- (POST {state, questions} -> {answers}): the request and the reply go through
-- the same C codec as the hosted backend (src/ltypesafe.c), so a local
-- System One server answers with exactly the hosted shape. No key is sent:
-- the request carries no auth at all, which is what keeps a TypeSafe key from
-- ever leaving for a loopback server that did not ask for one.
--
-- The answer shape is the hosted one (src/ltypesafe.c decode): choice ->
-- { choice, confidence, probabilities, ranked }, score -> { score (0-based),
-- confidence, legend, probabilities, ranked }, noul -> { noul }. judge.lua
-- treats both backends the same from there on.
--
-- Never raises: failures are nil + { kind, message } with kind one of
-- unavailable | validation | transport | http | parse.
local M = {}

local json = require("json")

M.TIMEOUT = 20
M.TOP_LOGPROBS = 20
M.DEFAULT_MODEL = "local"

local CHOICE_LABELS = "ABCDEFGHIJKLMNOPQRSTUVWXYZ"

local function err(kind, message, status)
  return setmetatable({ kind = kind, message = message, status = status },
                      { __tostring = function(e) return e.message end })
end

local function kv_get(k)
  local st = type(bog) == "table" and bog.store
  if not (st and st.kv_get) then return nil end
  local ok, v = pcall(st.kv_get, k)
  return ok and v or nil
end

local function nonempty(v) return type(v) == "string" and v ~= "" and v or nil end

function M.url()
  return nonempty(os.getenv("BOGGART_JUDGE_LOCAL_URL")) or nonempty(kv_get("config.judge.local_url"))
end

function M.model()
  return nonempty(os.getenv("BOGGART_JUDGE_LOCAL_MODEL")) or nonempty(kv_get("config.judge.local_model"))
    or M.DEFAULT_MODEL
end

M.WIRES = { logprobs = true, systemone = true }

function M.wire()
  local w = nonempty(os.getenv("BOGGART_JUDGE_LOCAL_WIRE")) or nonempty(kv_get("config.judge.local_wire"))
  if w and M.WIRES[w] then return w end
  local url = M.url()
  if url and url:gsub("/+$", ""):find("/systemone$") then return "systemone" end
  return "logprobs"
end

-- "Configured" rather than "reachable": probing the server on every decision
-- would cost a round trip per question, and an unreachable server already
-- fails fast and falls through like any other jev error.
function M.available() return M.url() ~= nil end

function M.endpoint(base, wire)
  base = (base or M.url() or ""):gsub("/+$", "")
  if (wire or M.wire()) == "systemone" then
    if base:find("/systemone$") then return base end
    return base .. "/systemone"
  end
  if base:find("/chat/completions$") then return base end
  return base .. "/chat/completions"
end

-- ---- prompts ---------------------------------------------------------------
-- Options are sorted so the same question always gets the same labels: a
-- local model's position bias is then at least stable, and calibration
-- (lua/ladder.lua calibrate) measures the same thing it will face.
local function sorted_keys(t)
  local ks = {}
  for k in pairs(t) do ks[#ks + 1] = k end
  table.sort(ks)
  return ks
end

-- build(question) -> { prompt, labels = { label -> key } } | nil, err.
-- `question` is the wire form judge.lua sends: { type, instructions, criteria }.
function M.build(q)
  local kind = q.type or q.kind
  local lines, labels = {}, {}
  if kind == "noul" then
    lines[#lines + 1] = "STATEMENT: " .. tostring(q.instructions)
    local c = type(q.criteria) == "table" and q.criteria or nil
    if c and c["true"] then lines[#lines + 1] = "Y means: " .. tostring(c["true"]) end
    if c and c["false"] then lines[#lines + 1] = "N means: " .. tostring(c["false"]) end
    lines[#lines + 1] = "Is the statement true of the STATE? Answer with the single letter Y or N."
    labels.Y, labels.N = true, false
  elseif kind == "choice" then
    local opts = q.criteria or q.options
    if type(opts) ~= "table" then return nil, err("validation", "choice needs options") end
    local names = sorted_keys(opts)
    if #names > #CHOICE_LABELS then
      return nil, err("validation", "the local judge takes at most " .. #CHOICE_LABELS .. " options")
    end
    lines[#lines + 1] = "QUESTION: " .. tostring(q.instructions)
    lines[#lines + 1] = "OPTIONS:"
    for i, name in ipairs(names) do
      local label = CHOICE_LABELS:sub(i, i)
      labels[label] = name
      local d = opts[name]
      lines[#lines + 1] = label .. ") " .. name .. ((d ~= nil and d ~= name) and (": " .. tostring(d)) or "")
    end
    lines[#lines + 1] = "Answer with the single letter of the best option."
  elseif kind == "score" then
    local lv = q.criteria or q.levels
    if type(lv) ~= "table" or #lv < 2 or #lv > 10 then
      return nil, err("validation", "score needs 2..10 levels")
    end
    lines[#lines + 1] = "QUESTION: " .. tostring(q.instructions)
    lines[#lines + 1] = "LEVELS (worst to best):"
    for i, d in ipairs(lv) do
      local label = tostring(i - 1)
      labels[label] = i - 1
      lines[#lines + 1] = label .. ") " .. tostring(d)
    end
    lines[#lines + 1] = "Answer with the single digit of the level that fits best."
  else
    return nil, err("validation", "unknown question type: " .. tostring(kind))
  end
  return { prompt = table.concat(lines, "\n"), labels = labels, kind = kind }
end

M.SYSTEM = "You are a judge. Read the STATE, then answer the question about it with exactly one "
  .. "character from the allowed labels. No other text."

local function state_text(spec)
  if spec.state_json then return spec.state_json end
  if type(spec.state) == "string" then return spec.state end
  local ok, s = pcall(json.encode, spec.state)
  return ok and s or tostring(spec.state)
end

function M.request_body(spec, built)
  return json.encode{
    model = spec.model and spec.model ~= "" and spec.model or M.model(),
    messages = {
      { role = "system", content = M.SYSTEM },
      { role = "user", content = "STATE:\n" .. state_text(spec) .. "\n\n" .. built.prompt },
    },
    max_tokens = 1, temperature = 0,
    logprobs = true, top_logprobs = M.TOP_LOGPROBS,
  }
end

-- ---- reading the distribution ---------------------------------------------
local function norm_token(tok, kind)
  tok = tostring(tok or ""):gsub("^[%s\226\150\129\196\160]+", ""):gsub("%s+$", "")
  -- "A)", "A." and "a" all mean A; digits are case-free anyway
  tok = tok:gsub("[%)%.:]$", "")
  if kind ~= "score" then tok = tok:upper() end
  return tok
end

-- The first generated token's alternatives: OpenAI shape
-- choices[1].logprobs.content[1].top_logprobs, plus the token itself.
local function first_token_alts(obj)
  local c = type(obj) == "table" and type(obj.choices) == "table" and obj.choices[1]
  local lp = type(c) == "table" and c.logprobs
  local first = type(lp) == "table" and type(lp.content) == "table" and lp.content[1]
  if type(first) ~= "table" then return nil end
  local alts = {}
  if type(first.top_logprobs) == "table" then
    for _, a in ipairs(first.top_logprobs) do alts[#alts + 1] = a end
  end
  if #alts == 0 and first.token then alts[1] = { token = first.token, logprob = first.logprob } end
  return alts
end

-- decode(raw_json, built) -> answer | nil, err. Exposed for tests.
function M.decode(obj, built)
  local alts = first_token_alts(obj)
  if not alts then return nil, err("parse", "local judge: no logprobs in the reply (does the server support logprobs?)") end
  local mass, total = {}, 0
  for _, a in ipairs(alts) do
    local key = built.labels[norm_token(a.token, built.kind)]
    local lp = tonumber(a.logprob)
    if key ~= nil and lp then
      local p = math.exp(lp)
      -- a label can arrive as several tokens (" A", "A", "a"): their mass adds
      mass[key] = (mass[key] or 0) + p
      total = total + p
    end
  end
  if total <= 0 then return nil, err("parse", "local judge: no allowed label among the top tokens") end
  -- Coverage is how much of the model's first-token mass fell on a legal
  -- label at all. A model half-minded to write prose is less sure than its
  -- renormalised label split suggests, so confidence is scaled by it.
  local coverage = math.min(1, total)
  local probs, ranked = {}, {}
  for key, p in pairs(mass) do probs[key] = p / total end
  if built.kind == "noul" then
    return { type = "noul", noul = probs[true] or 0, coverage = coverage }
  end
  for key, p in pairs(probs) do ranked[#ranked + 1] = { key = key, p = p } end
  table.sort(ranked, function(x, y)
    if x.p ~= y.p then return x.p > y.p end
    return tostring(x.key) < tostring(y.key)
  end)
  local top = ranked[1]
  local confidence = top.p * coverage
  if built.kind == "choice" then
    local r = {}
    for i, e in ipairs(ranked) do r[i] = { option = e.key, p = e.p } end
    for _, name in pairs(built.labels) do probs[name] = probs[name] or 0 end
    return { type = "choice", choice = top.key, confidence = confidence, probabilities = probs,
             ranked = r, coverage = coverage }
  end
  local r, legend = {}, {}
  for i, e in ipairs(ranked) do r[i] = { level = e.key, p = e.p } end
  for _, lvl in pairs(built.labels) do probs[lvl] = probs[lvl] or 0 end
  for i, d in ipairs(built.levels or {}) do legend[i - 1] = d end
  return { type = "score", score = top.key, confidence = confidence, probabilities = probs,
           ranked = r, legend = legend, coverage = coverage }
end

-- ---- transport --------------------------------------------------------------
-- The same wait as lua/typesafe.lua: yield the request handle under the
-- scheduler so a slow local model never blocks the loop; pump off a coroutine.
local function wait(req)
  local raw = {}
  while true do
    if coroutine.isyieldable() then coroutine.yield("io", req)
    else http.pump(50) end
    local chunk = req:take()
    if chunk ~= "" then raw[#raw + 1] = chunk end
    local st, extra = req:status()
    if st == "done" then return extra, table.concat(raw)
    elseif st == "error" then return nil, extra end
  end
end

-- post(url, body, timeout) -> status, raw | nil, err. Replaceable in tests.
function M.post(url, body, timeout)
  if not (http and http.begin) then return nil, err("transport", "http unavailable") end
  local okb, req = pcall(http.begin, {
    url = url, method = "POST",
    headers = { "content-type: application/json", "accept: application/json" },
    body = body, timeout = timeout or M.TIMEOUT,
  })
  if not okb then return nil, err("transport", tostring(req)) end
  local status, raw = wait(req)
  req:close()
  if not status then return nil, err("transport", "local judge: " .. tostring(raw)) end
  return status, raw
end

-- ---- the call ---------------------------------------------------------------
-- ask{ state= | state_json=, questions = { id = wire question }, model=?, timeout=? }
--   -> answers, meta | nil, err   (the shape bog.typesafe.ask returns)
-- One request per question: a one-token answer is the whole point, and a
-- local server batches concurrent requests better than one long prompt.
-- One request for every question, as the hosted service takes them: the
-- server sees the same body TypeSafe would, and the C codec checks the reply
-- (answer types, probabilities) before the ladder reads a number from it.
local function ask_systemone(spec, endpoint)
  local ts = rawget(_G, "typesafe")
  if not ts then return nil, err("unavailable", "local judge: the System One codec is not built in") end
  local body, e = ts.encode{ state = spec.state, state_json = spec.state_json,
    model = spec.model and spec.model ~= "" and spec.model or M.model(), questions = spec.questions }
  if not body then return nil, err("validation", "local judge: " .. tostring(e)) end
  local status, raw = M.post(endpoint, body, spec.timeout)
  if not status then return nil, raw end
  local answers, meta = ts.decode(raw, status)
  if not answers then
    local m = meta
    return nil, err(type(m) == "table" and m.kind or "parse", "local judge: " .. tostring(m), status)
  end
  meta = type(meta) == "table" and meta or {}
  meta.backend, meta.wire, meta.url = "local", "systemone", endpoint
  meta.model = meta.model or spec.model or M.model()
  return answers, meta
end

function M.ask(spec)
  if type(spec) ~= "table" or type(spec.questions) ~= "table" then
    return nil, err("validation", "ask{} needs questions")
  end
  local url = M.url()
  if not url then return nil, err("unavailable", "no local judge configured (/judge local <url>)") end
  local wire = M.wire()
  local endpoint = M.endpoint(url, wire)
  if wire == "systemone" then return ask_systemone(spec, endpoint) end
  local answers = {}
  for _, id in ipairs(sorted_keys(spec.questions)) do
    local q = spec.questions[id]
    local built, e = M.build(q)
    if not built then return nil, e end
    built.levels = (built.kind == "score") and (q.criteria or q.levels) or nil
    local status, raw = M.post(endpoint, M.request_body(spec, built), spec.timeout)
    if not status then return nil, raw end
    if status < 200 or status >= 300 then
      return nil, err("http", string.format("local judge: HTTP %d", status), status)
    end
    local okj, obj = pcall(json.decode, raw)
    if not okj or type(obj) ~= "table" then return nil, err("parse", "local judge: reply is not JSON", status) end
    local a, de = M.decode(obj, built)
    if not a then return nil, de end
    answers[id] = a
  end
  return answers, { backend = "local", wire = "logprobs", model = spec.model or M.model(), url = endpoint }
end

return M
