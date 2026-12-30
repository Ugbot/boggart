-- secretscan.lua -- find credentials in tool output and redact them before the
-- output reaches the model, the transcript or the evidence store.
--
-- The credential guard (perm.is_credential) stops a tool touching a file the
-- SECRETS list names, and that is all it can do: it reads paths. A key printed
-- by `env`, `cat`-ed from a file nobody listed, or returned by an MCP server
-- went straight into the conversation, and from there into the session store
-- and every provider the transcript is sent to. This module reads the content.
--
-- What it looks for, and why only this:
--   * key formats with a fixed, documented prefix (AWS access key ids, GitHub,
--     Anthropic, OpenAI, Slack, Stripe, Google API keys). A prefix makes the
--     match cheap and nearly free of false positives.
--   * PEM private key blocks, BEGIN through END.
--   * `Authorization: Bearer <token>`.
--   * an assignment whose NAME says secret (password, token, api_key, ...) and
--     whose VALUE looks random: long, mixed letters and digits, high entropy.
--     The entropy test is what keeps `max_tokens = 4096` and
--     `token = read_token_from_disk` intact; an identifier is not random.
-- A generic "any high-entropy string" rule is deliberately absent: hashes,
-- commit ids and base64 payloads are everywhere in tool output, and redacting
-- them breaks the work far more often than it protects anything.
--
-- Cost: every rule is one left-to-right gsub whose match can only start at a
-- literal prefix or a word boundary, so a scan is linear in the output with a
-- small constant (about a dozen passes). Output with no candidates comes back
-- as the same string, not a copy, so clean output is byte-for-byte unchanged.
local M = {}

-- Off switch for a user who wants raw output (e.g. debugging their own auth).
-- Defaults on: a secret that reaches a hosted model cannot be called back.
M.enabled = true

local function entropy(s)
  local counts, n = {}, #s
  for i = 1, n do local c = s:byte(i); counts[c] = (counts[c] or 0) + 1 end
  local h = 0
  for _, k in pairs(counts) do local p = k / n; h = h - p * math.log(p, 2) end
  return h
end

-- A value that is plausibly a generated secret rather than a word or a name.
local function random_looking(v, min_len)
  if #v < (min_len or 20) then return false end
  if not (v:find("%a") and v:find("%d")) then return false end
  return entropy(v) >= 3.5
end

local function marker(kind) return "[REDACTED:" .. kind .. "]" end

-- Rules run in order; each returns the new text and how many it replaced.
-- `check` (optional) sees the matched token and may decline it.
local TOKEN = "[%w%-_]+"
local RULES = {
  { kind = "anthropic_key", pat = "%f[%w]sk%-ant%-" .. TOKEN, min = 30 },
  { kind = "openai_key",    pat = "%f[%w]sk%-" .. TOKEN, min = 23,
    check = function(t) return random_looking(t:sub(4), 20) end },
  { kind = "stripe_key",    pat = "%f[%w][sr]k_live_" .. "%w+", min = 24 },
  { kind = "github_token",  pat = "%f[%w]gh[pousr]_%w+", min = 40 },
  { kind = "github_token",  pat = "%f[%w]github_pat_[%w_]+", min = 40 },
  { kind = "aws_access_key", pat = "%f[%w]A[KS]IA" .. ("[0-9A-Z]"):rep(16) .. "%f[^%w]" },
  { kind = "slack_token",   pat = "%f[%w]xox[abposr]%-[%w%-]+", min = 20 },
  { kind = "google_api_key", pat = "%f[%w]AIza[%w%-_]+", min = 39 },
}

-- Every redactor takes `hit(kind)` and calls it once per replacement it makes.
-- gsub's own count is no use here: it counts matches the callback declined.
local function apply_rule(text, rule, hit)
  return (text:gsub(rule.pat, function(t)
    if rule.min and #t < rule.min then return nil end
    if rule.check and not rule.check(t) then return nil end
    hit(rule.kind)
    return marker(rule.kind)
  end))
end

-- PEM blocks span lines, so they are cut by find rather than one pattern. A
-- BEGIN without an END (truncated output) is redacted to the end of the text:
-- half a private key is still a private key.
local function redact_pem(text, hit)
  if not text:find("-----BEGIN", 1, true) then return text end
  local out, at, n = {}, 1, 0
  while true do
    local b1, b2 = text:find("%-%-%-%-%-BEGIN [%u%d ]*PRIVATE KEY%-%-%-%-%-", at)
    if not b1 then break end
    out[#out + 1] = text:sub(at, b1 - 1)
    out[#out + 1] = marker("private_key")
    n = n + 1; hit("private_key")
    local _, e2 = text:find("%-%-%-%-%-END [%u%d ]*PRIVATE KEY%-%-%-%-%-", b2 + 1)
    at = e2 and e2 + 1 or #text + 1
  end
  if n == 0 then return text end
  out[#out + 1] = text:sub(at)
  return table.concat(out)
end

local SECRET_NAMES = { "password", "passwd", "secret", "token", "api_key", "apikey",
  "access_key", "private_key", "auth_key", "client_secret", "credential" }
local function secret_name(name)
  local l = name:lower():gsub("%-", "_")
  for _, w in ipairs(SECRET_NAMES) do if l:find(w, 1, true) then return true end end
  return false
end
M.secret_name = secret_name

-- NAME = VALUE / NAME: VALUE / "NAME": "VALUE", the shapes of .env files,
-- shell exports, YAML and JSON. The match can only begin at a word start, and
-- the name is one word, so the backtracking per start is bounded by that word.
-- The frontier set must equal the name's character set: with `-` in the name
-- but not the frontier, "a-a-a-..." would start a match at every `a` and each
-- would run to the end of the text, which is quadratic.
local ASSIGN = "%f[%w_%-]([%w_%-]+)([\"']?%s*[=:]%s*)([\"']?)([%w%+/=_%.%-]+)"
local function redact_assignments(text, hit)
  return (text:gsub(ASSIGN, function(name, sep, quote, value)
    if not secret_name(name) then return nil end
    if not random_looking(value, 16) then return nil end
    hit("secret")
    return name .. sep .. quote .. marker("secret")
  end))
end

local function redact_bearer(text, hit)
  return (text:gsub("(%f[%a][Bb]earer%s+)([%w%._~+/%-=]+)", function(prefix, tok)
    if #tok < 16 or tok:find("^%[REDACTED") then return nil end
    hit("bearer_token")
    return prefix .. marker("bearer_token")
  end))
end

-- redact(text) -> text, count, kinds
-- `kinds` is a set of the rule kinds that fired, for a notice or telemetry.
-- When nothing matched, `text` is the very string passed in.
function M.redact(text)
  if type(text) ~= "string" or text == "" or not M.enabled then return text, 0, {} end
  local total, kinds = 0, {}
  local function hit(kind) total = total + 1; kinds[kind] = true end
  local s = redact_pem(text, hit)
  for _, rule in ipairs(RULES) do s = apply_rule(s, rule, hit) end
  s = redact_bearer(s, hit)
  s = redact_assignments(s, hit)
  -- Declined matches still make gsub build a new (equal) string; hand back the
  -- caller's own string so clean output is the same object, not a copy.
  if total == 0 then return text, 0, {} end
  return s, total, kinds
end

-- redact_value(v) -> v', count
-- Strings directly, tables by copy (only when something inside changed), so a
-- structured result keeps its shape and identity when it is clean. Depth and
-- node count are capped: a result too deep to walk is returned as it was
-- rather than half-copied.
function M.redact_value(v)
  local budget = 10000
  local function walk(x, depth)
    if type(x) == "string" then
      local r, n = M.redact(x)
      return r, n
    end
    if type(x) ~= "table" or getmetatable(x) or depth > 16 then return x, 0 end
    local copy, total = nil, 0
    for k, val in pairs(x) do
      budget = budget - 1
      if budget < 0 then break end
      local r, n = walk(val, depth + 1)
      if n > 0 then
        if not copy then copy = {}; for k2, v2 in pairs(x) do copy[k2] = v2 end end
        copy[k] = r
        total = total + n
      end
    end
    return copy or x, total
  end
  return walk(v, 0)
end

return M
