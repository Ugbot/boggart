-- story/decode.lua -- keeping banned phrases out of generated prose, by backend.
--
-- Two tiers (docs/story-style.md, "decode"):
--   * LOCAL models (llama.cpp behind the OpenAI wire): the book's sampler
--     settings (min_p, DRY, XTC) and a logit_bias that forbids single-word
--     error-level bans go into the request itself (api.lua forwards
--     body.sampler on that wire only);
--   * EVERY backend: backtracking at sentence grain -- when an error-level ban
--     appears, cut back to the start of that sentence and ask for a
--     continuation from there that avoids it (the Antislop idea, at the grain
--     an API allows: Anthropic exposes no logit controls, reasoning models
--     reject them); then span repair -- any paragraph still breaking an
--     error-level rule is regenerated alone, with that rule's message and its
--     section of the guide, changing as little as possible.
--
-- Tics (the slop pack and the book's accepted bans: warnings, mostly
-- multi-word) cannot be forbidden outright without forbidding ordinary words,
-- so on a local model they get FTPO's idea applied at inference time instead
-- of by training: a SOFT negative bias on the one token where the model
-- commits to the tic ("a testament to" -> "testament"), see M.tic_pivots.
local lint = require("story.lint")
local M = {}

-- A reply that ran out of room (the token limit, or the model's whole context)
-- is half a reply, however finished it reads. Whatever takes a reply as text or
-- as an answer asks this first and refuses it, with this reason.
M.CUT = "the reply was cut off at the token limit"
function M.cut(stop) return stop == "max_tokens" or stop == "model_context_window_exceeded" end

-- `call` for a caller that has no use for half an answer: a cut-off reply is
-- a call that failed.
function M.whole(call)
  return function(...)
    local text, stop, extra = call(...)
    if M.cut(stop) then error(M.CUT, 0) end
    return text, stop, extra
  end
end

-- Is this route a local llama.cpp-style server we may send sampler extras to?
function M.is_local(rt)
  if not rt then return false end
  local u = tostring(rt.url or "")
  return (rt.wire == "openai" or rt.wire == nil) and (u:find("localhost", 1, true) or u:find("127.0.0.1", 1, true)
    or u:find("0.0.0.0", 1, true)) ~= nil
end

M.SAMPLER_KEYS = { "min_p", "top_n_sigma", "typical_p", "dry_multiplier", "dry_base", "dry_allowed_length",
  "dry_penalty_last_n", "xtc_probability", "xtc_threshold", "repeat_penalty", "presence_penalty", "frequency_penalty",
  "temperature" }

-- The error-level single-word bans (logit_bias can only forbid tokens/strings).
function M.hard_words(rules)
  local out = {}
  for _, r in ipairs(rules or {}) do
    if r.type == "existence" and r.level == "error" then
      for _, t in ipairs(r.tokens or {}) do
        if t:sub(1, 1) ~= "~" and not t:find("%s") and t:find("%a") then out[#out + 1] = t end
      end
    end
  end
  return out
end

-- Words too common to bias even softly: they carry ordinary prose.
M.COMMON = {}
for w in ([[about after again air all also any around away back before being below between both
  came come could down each even every eyes face felt first from get go going good got hand hands head
  help her here him his just know last left like little long look looked made make many more most much must
  never new now off old once one only other out over own right same saw see seemed still such take than
  them then thing think thought through time too turned two under until upon very want way well went
  while who why will with without word words would year years yet]]):gmatch("%a+") do M.COMMON[w] = true end

-- The tics: phrases from non-error existence rules of the slop data (the
-- built-in pack and the book's own accepted bans). Regex tokens are skipped:
-- a pattern has no single commit word. -> { {phrase, rule, book = bool} }
function M.tics(rules)
  local out, seen = {}, {}
  for _, r in ipairs(rules or {}) do
    if r.type == "existence" and r.level ~= "error" and tostring(r.id or ""):find("^Slop%.") then
      for _, t in ipairs(r.tokens or {}) do
        if t:sub(1, 1) ~= "~" and not seen[t] then
          seen[t] = true
          out[#out + 1] = { phrase = t, rule = r.id, book = r.id == "Slop.Book" }
        end
      end
    end
  end
  return out
end

-- The commit word of a tic: the rarest-looking content word (not a stop or
-- common word, no apostrophe), longest first, so "jaw tightened" biases
-- "tightened" and leaves "jaw" alone. A word the author's own exemplars use is
-- never biased: suppressing the author's vocabulary would pull the draft away
-- from the voice it is meant to keep. -> word | nil
function M.pivot(phrase, author_words)
  local stop = require("story.slop").STOP
  local best
  for w in tostring(phrase):lower():gmatch("[%a']+") do
    if not stop[w] and not M.COMMON[w] and not w:find("'", 1, true) and #w >= 4
       and not (author_words and author_words[w]) then
      if not best or #w > #best then best = w end
    end
  end
  return best
end

-- -> { {word, bias, phrase} } for the tics in `rules`, at most `max`, book
-- bans first (they are measured against this author, the pack is generic).
function M.tic_pivots(rules, strength, author_texts, max)
  local author_words
  if author_texts and #author_texts > 0 then
    author_words = {}
    for _, t in ipairs(author_texts) do
      for w in tostring(t):lower():gmatch("[%a']+") do author_words[w] = true end
    end
  end
  local ts = M.tics(rules)
  table.sort(ts, function(a, b)
    if a.book ~= b.book then return a.book end
    return a.phrase < b.phrase
  end)
  local out, seen = {}, {}
  for _, t in ipairs(ts) do
    local w = M.pivot(t.phrase, author_words)
    if w and not seen[w] then
      seen[w] = true
      -- a book's own measured tic is pushed harder than a generic pack entry
      out[#out + 1] = { word = w, bias = t.book and strength * 1.5 or strength, phrase = t.phrase }
      if #out >= (max or 200) then break end
    end
  end
  return out
end

M.TIC_BIAS = -4  -- soft: halves the odds several times over, never forbids

-- -> the `sampler` table for a request, or nil (not local / nothing set)
function M.sampler(E, rt, rules)
  if not (E and (M.is_local(rt) or (E.decode and E.decode.force))) then return nil end
  local s, any = {}, false
  for _, k in ipairs(M.SAMPLER_KEYS) do
    if E.decode[k] ~= nil then s[k] = E.decode[k]; any = true end
  end
  local bias = {}
  if E.decode.ban_words ~= false then
    for _, w in ipairs(M.hard_words(rules)) do
      bias[#bias + 1] = { w, false }
      bias[#bias + 1] = { " " .. w, false }
      local cap = w:sub(1, 1):upper() .. w:sub(2)
      bias[#bias + 1] = { " " .. cap, false }
    end
  end
  -- tics: soft bias on each commit word (decode.tic_bias = false turns it off,
  -- a number sets the strength; decode.tic_max caps how many)
  local strength = E.decode.tic_bias
  if strength ~= false then
    strength = tonumber(strength) or M.TIC_BIAS
    local texts = {}
    for _, x in ipairs(E.exemplars or {}) do if x.text then texts[#texts + 1] = x.text end end
    local hard = {}
    for _, pr in ipairs(bias) do hard[pr[1]] = true end
    for _, p in ipairs(M.tic_pivots(rules, strength, texts, E.decode.tic_max)) do
      local cap = p.word:sub(1, 1):upper() .. p.word:sub(2)
      for _, k in ipairs({ p.word, " " .. p.word, " " .. cap }) do
        if not hard[k] then bias[#bias + 1] = { k, p.bias } end
      end
    end
  end
  if #bias > 0 then s.logit_bias = bias; any = true end
  return any and s or nil
end

-- The first error-level ban in text: -> { rule, token, pos } or nil
function M.first_ban(text, rules)
  local low = text:lower()
  local best
  for _, r in ipairs(rules or {}) do
    if r.type == "existence" and r.level == "error" then
      for _, t in ipairs(r.tokens or {}) do
        local pat = lint.token_pattern(t, true)
        local a = low:find(pat)
        if a and (not best or a < best.pos) then best = { rule = r, token = t, pos = a } end
      end
    end
  end
  return best
end

-- Where the sentence holding byte `pos` starts.
local function sentence_start(text, pos)
  local i = pos
  while i > 1 do
    local c = text:sub(i - 1, i - 1)
    if c == "." or c == "!" or c == "?" or c == "\n" then break end
    i = i - 1
  end
  while text:sub(i, i):match("%s") do i = i + 1 end
  return i
end

-- Generate with backtracking. `call(user) -> text, stop`. -> text, log
function M.generate(call, user, rules, opts)
  opts = opts or {}
  local log = {}
  local text, stop = call(user)
  if M.cut(stop) then return text, log, stop end
  for attempt = 1, opts.max_backtracks or 3 do
    local hit = M.first_ban(text or "", rules)
    if not hit then break end
    local cut = sentence_start(text, hit.pos)
    local prefix = text:sub(1, cut - 1):gsub("%s+$", "")
    log[#log + 1] = string.format("backtrack %d: '%s' (%s) -- cut at byte %d", attempt, hit.token, hit.rule.id, cut)
    local avoid = "Do not use the words or phrases: " .. hit.token .. "."
    local more
    if #prefix < 40 then
      more, stop = call(user .. "\n\n" .. avoid)
      text = more
    else
      more, stop = call(user .. "\n\n## Continue from here\nThe passage so far is below. Continue it EXACTLY from its last word: "
        .. "do not repeat it, do not restart. " .. avoid .. "\n\n" .. prefix)
      more = tostring(more or ""):gsub("^%s+", "")
      text = prefix .. (prefix:match("\n$") and "" or " ") .. more
    end
    if M.cut(stop) then break end
  end
  return text, log, stop
end

-- Regenerate only the paragraphs (lines) that break an error-level rule.
-- `call(user) -> text, stop`. A paragraph whose repair failed or was cut off is
-- kept as it was. -> new text, log
function M.repair(call, text, result, guide_for, opts)
  opts = opts or {}
  local by_line = {}
  for _, f in ipairs(result.findings or {}) do
    if f.level == "error" and f.line and f.line > 0 then
      by_line[f.line] = by_line[f.line] or {}
      table.insert(by_line[f.line], f)
    end
  end
  local lines = {}
  for l in (text .. "\n"):gmatch("(.-)\n") do lines[#lines + 1] = l end
  local log = {}
  for n, fs in pairs(by_line) do
    if lines[n] and lines[n]:match("%S") then
      local msgs = {}
      for _, f in ipairs(fs) do msgs[#msgs + 1] = f.id .. ": " .. f.message end
      local guide = guide_for and guide_for(fs) or ""
      local user = "Rewrite this paragraph to fix exactly these problems, changing as little as possible "
        .. "and keeping its events, voice and length:\n- " .. table.concat(msgs, "\n- ")
        .. (guide ~= "" and ("\n\nThe relevant part of the book's style guide:\n" .. guide) or "")
        .. (opts.context and ("\n\nContext (do not rewrite):\n" .. opts.context) or "")
        .. "\n\nParagraph:\n" .. lines[n] .. "\n\nAnswer with the rewritten paragraph only."
      local okc, fixed, stop = pcall(call, user)
      if okc and M.cut(stop) then
        log[#log + 1] = string.format("line %d not repaired: %s", n, M.CUT)
      elseif okc and fixed and fixed:match("%S") then
        fixed = fixed:gsub("^%s+", ""):gsub("%s+$", ""):gsub("\n+", " ")
        log[#log + 1] = string.format("repaired line %d (%s)", n, table.concat(msgs, "; "))
        lines[n] = fixed
      end
    end
  end
  return table.concat(lines, "\n"), log
end

return M
