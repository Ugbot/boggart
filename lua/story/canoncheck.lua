-- story/canoncheck.lua -- new prose against the canon facts about whoever and
-- whatever it names (docs/story-model.md, "Fix plot holes"), run by
-- story/edit.lua before an edit is kept.
--
-- The question is asked in a call of its own, with the facts attached, because
-- the call that wrote the prose defends it. The answer only counts with a
-- quote that is really in the new prose: an unquoted "contradicts F3" is a
-- model's hunch, and rejecting an edit on a hunch burns the author's tries.
-- The same goes the other way: a check that did not run or gave no readable
-- answer is reported as such, never as a pass.
--
-- Where the wire returned token log-probabilities, the sentences the writer
-- was least sure of are asked about again one at a time, with the facts their
-- words match as well as those about the names (errors cluster in such spans).
-- No log-probabilities, no second look.
local sm = require("story.model")
local dec = require("story.decode")
local M = {}

M.FACTS_PER_CALL = 30
-- A sentence is uncertain when its tokens' mean surprise (-logprob, nats) is at
-- least this: an average token the model gave under one chance in three.
M.UNCERTAIN = 1.2
M.MAX_SPANS = 3        -- the least certain sentences, at most, per draft
M.MATCHED_FACTS = 6    -- facts a sentence's own words bring in, at most

-- Same text? Whitespace, case and quote style aside.
local function norm(s)
  s = tostring(s or ""):gsub("\u{2018}", "'"):gsub("\u{2019}", "'"):gsub("\u{201c}", '"'):gsub("\u{201d}", '"')
  return (s:gsub("%s+", " "):gsub("^ ", ""):gsub(" $", ""):lower())
end
M.norm = norm

-- Facts in force at t. With no t, a fact that is only true for part of the
-- story cannot be held against prose that may sit outside that part.
local function in_force(f, t)
  if f.status ~= "canon" or f.modality ~= "true" then return false end
  if not t then return not f.valid_from and not f.valid_to end
  return (not f.valid_from or f.valid_from <= t) and (not f.valid_to or f.valid_to > t)
end

-- `word` as a whole word in `low`. Bytes over 127 count as letters, so a name
-- that starts or ends with an accented letter is still found, and whole.
local function has_word(low, word)
  local at = 1
  while true do
    local i, j = low:find(word, at, true)
    if not i then return false end
    if not low:sub(i - 1, i - 1):find("[%w\128-\255]") and not low:sub(j + 1, j + 1):find("[%w\128-\255]") then return true end
    at = i + 1
  end
end

-- The canon entities a text names, by name or alias. -> { id = true }, { names }
function M.named(book, text)
  -- dashes and ellipses are punctuation, not letters
  local low = " " .. norm(text):gsub("\226\128[\128-\191]", " ") .. " "
  local ids, names = {}, {}
  for _, r in ipairs(sm.q([[SELECT a.alias AS alias, e.id AS id, e.name AS name FROM st_alias a
      JOIN st_entity e ON e.book = a.book AND e.id = a.entity
      WHERE a.book = ? AND e.status = 'canon' ORDER BY e.id, a.alias]], { book })) do
    local al = norm(r.alias)
    if al ~= "" and not ids[r.id] and has_word(low, al) then
      ids[r.id] = true
      names[#names + 1] = r.name
    end
  end
  return ids, names
end

-- -> facts (rows) about the canon entities the text names, most important first
function M.facts_for(book, text, t)
  local ids, names = M.named(book, text)
  local out = {}
  if next(ids) then
    for _, f in ipairs(sm.facts_at(book, t)) do
      if f.subject and ids[f.subject] and in_force(f, t) then out[#out + 1] = f end
    end
  end
  return out, names
end

-- "CONTRADICTS F3: "quote"" lines, or NO.
-- -> { {fact, quote} }, unproven = { fact id }, readable
local function read_answer(ans, by_id, text)
  local hits, unproven, readable = {}, {}, false
  local body = norm(text)
  for line in tostring(ans or ""):gmatch("[^\n]+") do
    local bare = line:gsub("^[%s%*%-`\"']+", "")
    local id, rest = bare:match("^[Cc][Oo][Nn][Tt][Rr][Aa][Dd][Ii][Cc][Tt][Ss]%s*:?%s*([Ff]%d+)(.*)$")
    if id then
      readable = true
      local f = by_id[id:upper()]
      rest = rest:gsub("\u{201c}", '"'):gsub("\u{201d}", '"')
      -- the longest quoted run first (a quote may hold dialogue), then the
      -- first (the answer may go on to quote the fact)
      local quote
      for _, q in ipairs({ rest:match('"(.+)"') or "", rest:match('"(.-)"') or "" }) do
        q = q:gsub("^%s+", ""):gsub("%s+$", "")
        if not quote and q:find("%w") and body:find(norm(q), 1, true) then quote = q end
      end
      if f and quote then
        hits[#hits + 1] = { fact = f, quote = quote }
      elseif f then
        unproven[#unproven + 1] = f.id
      end
    elseif bare:match("^[Nn][Oo]%f[%W]") or bare:match("^[Nn][Oo][Nn][Ee]%f[%W]") then
      readable = true
    end
  end
  return hits, unproven, readable
end

local ANSWER = "\n\nFor each fact it contradicts answer one line: CONTRADICTS F<n>: \"<a short exact quote from the "
  .. "passage>\". Something the facts do not mention is not a contradiction. If it contradicts none, answer NO."

function M.prompt(facts, passage)
  local rows = {}
  for _, f in ipairs(facts) do rows[#rows + 1] = f.id .. (f.subject and (" (" .. f.subject .. ")") or "") .. ": " .. f.body end
  return "## Canon check\nCanon holds these facts:\n" .. table.concat(rows, "\n") .. "\n\n## Passage\n" .. passage
    .. "\n\nDoes the passage contradict any of these facts?" .. ANSWER
end

function M.span_prompt(facts, sentence, passage)
  local rows = {}
  for _, f in ipairs(facts) do rows[#rows + 1] = f.id .. (f.subject and (" (" .. f.subject .. ")") or "") .. ": " .. f.body end
  return "## Canon check: one sentence\nThe writer was unsure of this sentence:\n" .. sentence
    .. "\n\nCanon holds these facts:\n" .. table.concat(rows, "\n") .. "\n\n## Passage it comes from\n" .. passage
    .. "\n\nTake the facts one at a time. State to yourself what the sentence asserts or implies about each, then decide: "
    .. "can both be true at once? Judge the sentence only; the passage is there to say who and what it means." .. ANSWER
end

-- ---- uncertain spans -------------------------------------------------------------------------------------
local function token_text(t)
  if t.bytes then
    -- a token can be part of a UTF-8 character; only its bytes say which part
    local ok, s = pcall(function()
      local cs = {}
      for i, b in ipairs(t.bytes) do cs[i] = string.char(b) end
      return table.concat(cs)
    end)
    if ok then return s end
  end
  return t.token
end

-- logprobs = { {token, logprob, bytes} } for the whole reply `raw`.
-- -> { {text, surprise} } the uncertain sentences, least certain first; {} when
-- the tokens do not spell the reply (then nothing says which words they scored)
function M.uncertain(raw, logprobs)
  if type(logprobs) ~= "table" or #logprobs == 0 then return {} end
  raw = tostring(raw or "")
  local parts, ends, pos = {}, {}, 0
  for i, t in ipairs(logprobs) do
    local s = token_text(t)
    parts[i] = s
    pos = pos + #s
    ends[i] = pos
  end
  local spelled = table.concat(parts)
  if spelled ~= raw then
    -- the end-of-turn token may be reported after the text it closes
    if spelled:sub(1, #raw) ~= raw then return {} end
  end
  local out, from, k = {}, 1, 1
  while from <= #raw do
    -- a sentence ends at . ! ? (and closing quotes) before a space, or at a line break
    local stop = #raw
    local p = from
    while p <= #raw do
      local c = raw:sub(p, p)
      if c == "\n" then stop = p; break end
      if c:find("[%.!%?]") then
        local e = p
        while true do
          if raw:sub(e + 1, e + 1):find("[%.!%?\"'%)]") then e = e + 1
          elseif raw:sub(e + 1, e + 3) == "\u{201d}" or raw:sub(e + 1, e + 3) == "\u{2019}" then e = e + 3
          else break end
        end
        if e == #raw or raw:sub(e + 1, e + 1):find("%s") then stop = e; break end
        p = e
      end
      p = p + 1
    end
    local sum, n = 0, 0
    while k <= #ends and ends[k] <= stop do
      if parts[k]:find("%w") then sum = sum - logprobs[k].logprob; n = n + 1 end
      k = k + 1
    end
    local text = raw:sub(from, stop):gsub("^%s+", ""):gsub("%s+$", "")
    if n > 0 and text:find("%w") and sum / n >= M.UNCERTAIN then out[#out + 1] = { text = text, surprise = sum / n, at = from } end
    from = stop + 1
  end
  table.sort(out, function(a, b)
    if a.surprise ~= b.surprise then return a.surprise > b.surprise end
    return a.at < b.at
  end)
  while #out > M.MAX_SPANS do table.remove(out) end
  return out
end

-- ---- the check ----------------------------------------------------------------------------------------------
-- o = { text = the new prose, before = what it replaces, t = story time,
--       finding = the finding a fix is for, raw =, logprobs = the writer's reply }
-- call(prompt) -> text, stop. -> problems (strings), notes (strings), stats
function M.check(book, o, call)
  local probs, notes, seen = {}, {}, {}
  local stats = { calls = 0, facts = 0, spans = 0 }
  local before, finding = norm(o.before), tostring(o.finding or "")

  local function ask(prompt, facts, passage, where)
    local by_id = {}
    for _, f in ipairs(facts) do by_id[f.id] = f end
    stats.calls = stats.calls + 1
    local ok, ans, stop = pcall(call, prompt)
    if not ok then
      notes[#notes + 1] = "canon check" .. where .. " did not run: " .. tostring(ans):gsub("%s+", " "):sub(1, 120)
      return
    end
    local hits, unproven, readable = read_answer(ans, by_id, passage)
    -- what a cut-off answer quoted still counts; what it had not got to is unchecked
    if dec.cut(stop) then notes[#notes + 1] = "canon check" .. where .. " did not finish: " .. dec.CUT
    elseif not readable then notes[#notes + 1] = "canon check" .. where .. " gave no readable answer" end
    for _, id in ipairs(unproven) do
      notes[#notes + 1] = "canon check" .. where .. " named " .. id .. " without a quote from the new prose: not counted"
    end
    for _, h in ipairs(hits) do
      -- words that were already there are not this edit's doing, unless this
      -- edit was run to fix exactly that
      local standing = before:find(norm(h.quote), 1, true) and not finding:find("%f[%w]" .. h.fact.id .. "%f[%W]")
      if standing then
        notes[#notes + 1] = string.format("the original already contradicts %s (\"%s\")", h.fact.id, h.quote)
      elseif not seen[h.fact.id] then
        seen[h.fact.id] = true
        probs[#probs + 1] = string.format("contradicts canon %s (%s): \"%s\"", h.fact.id, h.fact.body, h.quote)
      end
    end
  end

  local facts = M.facts_for(book, o.text, o.t)
  stats.facts = #facts
  for i = 1, #facts, M.FACTS_PER_CALL do
    local part = table.move(facts, i, math.min(i + M.FACTS_PER_CALL - 1, #facts), 1, {})
    ask(M.prompt(part, o.text), part, o.text, "")
  end
  if #probs > 0 then return probs, notes, stats end

  local whole = norm(o.text)
  for _, sp in ipairs(M.uncertain(o.raw, o.logprobs)) do
    -- cleaning (a heading, a code fence) may have dropped it from the edit
    if whole:find(norm(sp.text), 1, true) and not before:find(norm(sp.text), 1, true) then
      local list, have = {}, {}
      local function add(f)
        if f and not have[f.id] and in_force(f, o.t) and #list < M.FACTS_PER_CALL then have[f.id] = true; list[#list + 1] = f end
      end
      local n = 0
      for _, h in ipairs(sm.search(book, sp.text, "fact", "or")) do
        if n >= M.MATCHED_FACTS then break end
        n = n + 1
        add(sm.fact(book, h.id))
      end
      for _, f in ipairs(facts) do add(f) end
      if #list > 0 then
        stats.spans = stats.spans + 1
        ask(M.span_prompt(list, sp.text, o.text), list, sp.text, " of an uncertain sentence")
      end
    end
  end
  return probs, notes, stats
end

return M
