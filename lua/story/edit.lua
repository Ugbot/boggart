-- story/edit.lua -- edit and lengthen as span operations (docs/story-model.md,
-- "5. Edit and lengthen", milestone M5).
--
--   story anchor list n= | path=                  the chapter's paragraphs and their anchors
--   story anchor link id=A3 event=E2              this paragraph is where E2 happens on the page
--   story anchor unlink id=A3 event=E2            (the author only)
--   story edit run op=expand|tighten|voice|style|fix|lengthen  n= | path=  span=A3[-A5]
--                  [brief= (lengthen: one line per new paragraph)] [finding= (fix)]
--                  [pov=] [as_of=] [model=]
--   story edit list | show id=ED2 | apply id=ED2 | discard id=ED2 (the author only) | log [n= | path=]
--   story draft redo n= | path=  span=A3[-A5] text=   the caller's own text over any anchored span
--
-- ANCHORS (story/anchor.lua, the one store). A paragraph (a run of non-blank
-- lines that is not a heading) gets an id, A1, A2, ..., kept in
-- <book>/.boggart/story/anchors.json with a hash of its text and the plan
-- line and beat it was drafted from. The ids are what the model links to (an event "happens" at A7),
-- so they must survive edits: an edit applied here keeps the ids of the
-- paragraphs it replaces, in order, and gives new ones only to what it adds;
-- a hand edit is re-aligned by longest common subsequence on the hashes, and
-- a changed paragraph sitting in the same gap keeps its id. Nothing outside
-- an edited span ever changes id.
--
-- AN EDIT is a named operation over a span of anchored paragraphs, never
-- "improve this chapter". It carries constraints from the model:
--   * keep the events this span covers (canon events linked to its anchors);
--   * keep knowledge as of this point: the POV may not learn, or hint at, a
--     secret it does not hold yet (no hindsight);
--   * the book's error rules (forbidden words) hold.
-- After the rewrite the new text is checked again, deterministically (the
-- event's people and things are still named; no new run of words from an
-- unknown secret; no forbidden word) and by asking the model, in a fresh call,
-- whether each event still happens -- with a quote that must be in the text.
-- Another fresh call checks the new prose against the canon facts about
-- whatever it names (story/canoncheck.lua), again only on quoted evidence.
-- A revision that drops a confirmed event is rejected automatically. Failures
-- go back to the model as critique, at most three tries in all; then the
-- edit is recorded as rejected and the original kept. A reply that stopped at
-- the token limit is rejected at once: asked again it stops at the same place.
--
-- LENGTHEN is planned, not "make it longer": the span stays verbatim and new
-- paragraphs, one per brief line, are written after it under the same
-- constraints. With n= and beat= the brief lines are added to that beat in
-- the chapter plan, done, so the plan stays the chapter's summary. A whole
-- chapter is lengthened by many of these: story/lengthen.lua plans them.
--
-- Nothing reaches the manuscript at `run`: it returns a reviewable diff, kept
-- pending in <book>/.boggart/story/edits.json. `apply` (the author only)
-- refuses if the span changed since the run, writes it, moves the anchors and
-- appends a record to <book>/.boggart/story/edits.jsonl.
local sb = require("story.book")
local si = require("story.index")
local ss = require("story.style")
local sm = require("story.model")
local dec = require("story.decode")
local json = require("json")
local M = {}

local function E(m) return "Error: " .. m end

-- ---- anchors: the one store (story/anchor.lua) ---------------------------------------------------------
local an = require("story.anchor")
local hash, load_store, save_store, fresh_id = an.hash, an.load, an.save, an.fresh_id
local rel, full = an.rel, an.full
M.paragraphs = an.paragraphs
M.anchored = an.anchored
M.where = an.where
M.load_store = an.load

local function resolve_path(b, a)
  if a.path then return rel(b, a.path) end
  if a.n then
    si.fresh(b)
    for _, c in ipairs(si.chapters(b)) do if c.n == tonumber(a.n) then return c.path end end
    return nil, "no chapter " .. tostring(a.n)
  end
  return nil, "needs n= or path="
end
M.resolve_path = resolve_path

local function open_model(b)
  sm.ensure_schema()
  sm.sync_in(b.name, b.root)
end

-- ---- the constraints -------------------------------------------------------------------------------------
local function words(s) return sb.word_count(s or "") end

local function names_of(book, id)
  local e = sm.entity(book, id)
  local out = { e and e.name or id }
  for _, r in ipairs(sm.q("SELECT alias FROM st_alias WHERE book = ? AND entity = ?", { book, id })) do
    out[#out + 1] = r.alias
  end
  return out
end

local function named(text, names)
  local low = " " .. text:lower():gsub("[\u{2018}\u{2019}]", "'") .. " "
  for _, n in ipairs(names) do
    local pat = n:lower():gsub("[%^%$%(%)%%%.%[%]%*%+%-%?]", "%%%0")
    if low:find("%f[%w]" .. pat .. "%f[%W]") then return true end
  end
  return false
end

-- The canon events linked to the span's anchors, each with the entities its
-- deltas name.
local function covered(b, st, span_ids)
  local seen, out = {}, {}
  for _, aid in ipairs(span_ids) do
    for _, ev in ipairs(st.links[aid] or {}) do
      if not seen[ev] then
        seen[ev] = true
        local r = sm.q("SELECT * FROM st_event WHERE book = ? AND id = ? AND status = 'canon'", { b.name, ev })[1]
        if r then
          local ents, s = {}, {}
          for _, d in ipairs(sm.q("SELECT * FROM st_delta WHERE book = ? AND event = ? ORDER BY n", { b.name, ev })) do
            for _, x in ipairs({ d.entity, d.target }) do
              if x and not s[x] and sm.entity(b.name, x) then s[x] = true; ents[#ents + 1] = x end
            end
          end
          r.entities = ents
          out[#out + 1] = r
        end
      end
    end
  end
  return out
end

-- Hindsight: a run of three content words from a secret the POV does not yet
-- hold, newly in the text. Crude on purpose -- it is fast, explainable and
-- catches the paraphrase-free leak; the model check is the subtle one.
local STOP = { the = true, a = true, an = true, ["and"] = true, ["or"] = true, of = true, to = true, ["in"] = true,
  on = true, at = true, is = true, was = true, were = true, be = true, his = true, her = true, its = true,
  their = true, that = true, this = true, with = true, ["for"] = true, by = true, as = true, it = true, he = true,
  she = true, they = true, from = true, are = true, has = true, had = true, have = true }
local function stem(w)
  if #w > 4 then
    for _, suf in ipairs({ "ing", "ed", "es", "s" }) do
      if w:sub(-#suf) == suf then return w:sub(1, -#suf - 1) end
    end
  end
  return w
end
local function content(text)
  local out = {}
  for raw in text:lower():gsub("[\u{2018}\u{2019}]", "'"):gmatch("[%a']+") do
    local w = raw:gsub("'s$", ""):gsub("'", "")
    if w ~= "" and not STOP[w] then out[#out + 1] = stem(w) end
  end
  return out
end
local function trigrams(text)
  local c, out = content(text), {}
  for i = 1, #c - 2 do out[c[i] .. " " .. c[i + 1] .. " " .. c[i + 2]] = true end
  return out
end

-- extraction's POV-leak check reads prose with the same rule
M.trigrams = trigrams

local function secrets(b, a, plan, events)
  local pov = a.pov or (plan and plan.meta.pov)
  if not pov or pov == "" then return {}, nil end
  local ent = sm.resolve1(b.name, pov)
  if not ent then return {}, nil end
  local t = tonumber(a.as_of)
  if not t then for _, ev in ipairs(events) do t = math.max(t or ev.t, ev.t) end end
  if not t then return {}, ent end
  return sm.unknown(b.name, ent.id, t), ent, t
end

-- -> list of problems (strings), notes (strings), canon-check stats; no
-- problems = the new text keeps the constraints. c.raw and c.logprobs are the
-- writer's reply, for the canon check's second look at uncertain sentences.
function M.check(b, c, before, after, call)
  local probs = {}
  if not after:match("%S") then return { "the rewrite is empty" } end
  local bw, aw = words(before), words(after)
  if c.op == "expand" and aw <= bw then
    probs[#probs + 1] = string.format("expand must lengthen the span (%d -> %d words)", bw, aw)
  elseif c.op == "tighten" and aw > bw then
    probs[#probs + 1] = string.format("tighten must not lengthen the span (%d -> %d words)", bw, aw)
  end
  -- the events: everyone an event names that the span named is still named
  local whole = c.op == "lengthen" and (before .. "\n\n" .. after) or after
  for _, ev in ipairs(c.events) do
    for _, id in ipairs(ev.entities) do
      local ns = names_of(b.name, id)
      if named(before, ns) and not named(whole, ns) then
        probs[#probs + 1] = string.format("drops event %s (%s): %s is no longer on the page", ev.id, ev.summary, ns[1])
      end
    end
  end
  -- no hindsight
  local had = trigrams(before)
  for _, f in ipairs(c.secrets) do
    for g in pairs(trigrams(f.body)) do
      if not had[g] and trigrams(after)[g] then
        probs[#probs + 1] = string.format("hindsight: %s does not know %s yet (%s)", c.pov_name or "the POV", f.id, f.body)
        break
      end
    end
  end
  -- the book's error rules
  local errs = sm.split_violations(sm.check_text(b.name, after))
  if #errs > 0 then probs[#probs + 1] = "breaks " .. sm.format_violations(errs) end
  -- the model's re-reading: does each event still happen? It must quote. (A
  -- lengthen leaves its span as it is, so what happens there still does.)
  if #probs == 0 and call and c.op ~= "lengthen" then
    for _, ev in ipairs(c.events) do
      local prompt = "## Event check\nDoes the passage below show this event happening?\nEvent: " .. ev.summary
        .. "\n\n## Passage\n" .. whole
        .. "\n\nAnswer YES: \"<a short exact quote from the passage that shows it>\" or NO: <why>."
      local okc, out, stop = pcall(call, prompt)
      out = okc and tostring(out or "") or ""
      local yes = out:match("^%s*[Yy][Ee][Ss]")
      local quote = out:match('"(.-)"')
      local norm = function(s) return (s:gsub("%s+", " "):lower()) end
      if okc and dec.cut(stop) then
        probs[#probs + 1] = string.format("event %s (%s): the re-reading did not finish (%s)", ev.id, ev.summary, dec.CUT)
      elseif not yes then
        probs[#probs + 1] = string.format("drops event %s (%s): the re-reading says %s", ev.id, ev.summary,
          okc and out:gsub("%s+", " "):sub(1, 120) or "nothing")
      elseif not quote or quote == "" or not norm(whole):find(norm(quote), 1, true) then
        probs[#probs + 1] = string.format("event %s (%s): the re-reading's evidence is not in the text", ev.id, ev.summary)
      end
    end
  end
  -- last, because it costs a call or more: does it contradict canon?
  local notes, stats
  if #probs == 0 and call then
    probs, notes, stats = require("story.canoncheck").check(b.name, { text = after, before = before, t = c.t,
      finding = c.finding, raw = c.raw, logprobs = c.logprobs }, call)
  end
  return probs, notes or {}, stats
end

-- ---- the operations ----------------------------------------------------------------------------------------
M.OPS = {
  expand = "Develop this span: dramatise what is summarised, add texture, sensory detail and interiority. "
    .. "Keep every event, line of dialogue and fact; add no new event. The result must be longer.",
  tighten = "Tighten this span: cut filler and padding and any word that does no work. Keep every event, "
    .. "image and line of dialogue. Do not add anything.",
  voice = "Bring this span back into the author's voice (the voice card below). Keep the content; do not "
    .. "smooth it toward generic prose.",
  style = "Match this span to the author's style (the voice card below): sentence rhythm, diction, person and "
    .. "tense. Keep the content.",
  fix = "Fix the finding below in this span with the smallest change that does it. Keep everything else.",
  lengthen = "Write the new paragraphs that come straight after this span, one per brief line below, in order. "
    .. "The span itself is not rewritten. Continue it in the same voice; add no event the brief does not ask for.",
}

local function op_names()
  local ns = {}
  for k in pairs(M.OPS) do ns[#ns + 1] = k end
  table.sort(ns)
  return table.concat(ns, "|")
end

local function split_paras(s)
  local out = {}
  s = s:gsub("\r", "")
  for raw in (s .. "\n\n"):gmatch("(.-)\n%s*\n") do
    local chunk = raw:gsub("^%s+", ""):gsub("%s+$", "")
    if chunk ~= "" and not chunk:match("^#") then out[#out + 1] = chunk end
  end
  return out
end

-- ---- the pending store -----------------------------------------------------------------------------------
local function pending_path(b) return b.root .. "/.boggart/story/edits.json" end
local function log_path(b) return b.root .. "/.boggart/story/edits.jsonl" end

local function load_pending(b)
  local ok, v = pcall(json.decode, sb.read(pending_path(b)) or "")
  if ok and type(v) == "table" then v.edits = v.edits or {}; v.next = v.next or 1; return v end
  return { next = 1, edits = {} }
end

local function save_pending(b, st)
  sys.mkdir_p(b.root .. "/.boggart/story")
  local f = assert(io.open(pending_path(b), "wb"))
  f:write(json.encode(st), "\n")
  f:close()
end

-- span "A3" or "A3-A5" -> the paragraphs, in file order
local function span_of(paras, spec)
  local x, y = tostring(spec or ""):upper():match("^%s*(A%d+)%s*%-?%s*(A?%d*)%s*$")
  if not x then return nil, "span= is an anchor or an anchor range, e.g. A3 or A3-A5 (story anchor list)" end
  if y == "" then y = x elseif not y:match("^A") then y = "A" .. y end
  local lo, hi
  for k, p in ipairs(paras) do
    if p.id == x then lo = k end
    if p.id == y then hi = k end
  end
  if not lo then return nil, "no anchor " .. x .. " in this chapter" end
  if not hi then return nil, "no anchor " .. y .. " in this chapter" end
  if hi < lo then return nil, "span " .. x .. "-" .. y .. " runs backwards" end
  local out = {}
  for k = lo, hi do out[#out + 1] = paras[k] end
  return out
end

M.MAX_TRIES = 3

-- Model calls one try of a lengthen takes: at most (the writing, every canon
-- fact, the second look at uncertain sentences), and as a rule.
function M.try_calls(b)
  local cc = require("story.canoncheck")
  local nf = sm.q("SELECT count(*) AS n FROM st_fact WHERE book = ? AND status = 'canon' AND COALESCE(subject, '') != ''",
    { b.name })[1].n
  if nf == 0 then return 1, 1 end
  return 1 + math.ceil(nf / cc.FACTS_PER_CALL) + cc.MAX_SPANS, 2
end

-- What stands around the span, for new paragraphs that must join up with it:
-- the paragraphs before it and after it, until there are about so many words.
M.AROUND = { before = 200, after = 120 }
local function around(paras, span)
  local lo, hi
  for k, p in ipairs(paras) do
    if p == span[1] then lo = k end
    if p == span[#span] then hi = k end
  end
  local pre, n = {}, 0
  for k = lo - 1, 1, -1 do
    if n >= M.AROUND.before then break end
    table.insert(pre, 1, paras[k].text)
    n = n + words(paras[k].text)
  end
  local post = {}
  n = 0
  for k = hi + 1, #paras do
    if n >= M.AROUND.after then break end
    post[#post + 1] = paras[k].text
    n = n + words(paras[k].text)
  end
  return (#pre > 0 and ("## Before the span (for context; do not rewrite or repeat)\n" .. table.concat(pre, "\n\n") .. "\n\n") or ""),
    (#post > 0 and ("## What follows (already written; lead into it, do not repeat it or get ahead of it)\n"
      .. table.concat(post, "\n\n") .. "\n\n") or "")
end

-- o: what story/lengthen.lua adds to a lengthen it planned: words= (about how
-- many to write), beat= (the beat the paragraphs add, for the brief),
-- new_beat= (that beat for the model, recorded on apply), tag= (kept on the
-- record), more= (asked before each try: is there room for another?)
-- -> report text, the edit's record | nil, err, "call" when the model failed
function M.run(b, a, call, o)
  o = o or {}
  local op = tostring(a.op or a.name or "")
  if not M.OPS[op] then return nil, "op must be " .. op_names() end
  local path, pe = resolve_path(b, a)
  if not path then return nil, pe end
  open_model(b)
  local paras, perr, _, st = M.anchored(b, path)
  if not paras then return nil, perr end
  local span, se = span_of(paras, a.span)
  if not span then return nil, se end
  local ids, texts = {}, {}
  for _, p in ipairs(span) do ids[#ids + 1] = p.id; texts[#texts + 1] = p.text end
  local before = table.concat(texts, "\n\n")
  local brief = {}
  if op == "lengthen" then
    for l in tostring(a.brief or a.lines or ""):gmatch("[^\n]+") do
      local x = l:gsub("^%s*[%-%*]%s*", ""):gsub("^%s+", ""):gsub("%s+$", "")
      if x ~= "" then brief[#brief + 1] = x end
    end
    if #brief == 0 then return nil, "lengthen needs brief= (one line per new paragraph)" end
  end
  if op == "fix" and not (a.finding and tostring(a.finding):match("%S")) then
    return nil, "fix needs finding= (what is wrong)"
  end
  local plan = a.n and require("story.draft").load_plan(b, tonumber(a.n)) or nil
  local events = covered(b, st, ids)
  local sec, pov, t = secrets(b, a, plan, events)
  local at = tonumber(a.as_of)
  if not at then for _, ev in ipairs(events) do at = math.max(at or ev.t, ev.t) end end
  local c = { op = op, events = events, secrets = sec, pov_name = pov and pov.name, t = at,
              finding = op == "fix" and a.finding or nil }

  -- the brief the model works from
  local S = ss.load(b)
  local St = ss.resolve(S, { set = a.set, pov = a.pov or (plan and plan.meta.pov) })
  local voice = St and ss.voice_block(St, a.pov or (plan and plan.meta.pov)) or ""
  local cons = {}
  for _, ev in ipairs(events) do cons[#cons + 1] = "- Keep on the page: " .. ev.id .. " " .. ev.summary end
  if pov then
    for _, f in ipairs(sec) do
      cons[#cons + 1] = "- " .. pov.name .. " does NOT yet know (" .. (t and ("t=" .. t) or "now") .. "): " .. f.body
        .. " -- do not state or hint at it"
    end
  end
  for _, r in ipairs(sm.rules(b.name)) do cons[#cons + 1] = "- " .. r.kind .. ": " .. r.body end
  local pre, post = "", ""
  if op == "lengthen" then pre, post = around(paras, span) end
  local base = M.OPS[op] .. "\n\n" .. (voice ~= "" and ("## Voice\n" .. voice .. "\n\n") or "")
    .. (#cons > 0 and ("## Constraints\n" .. table.concat(cons, "\n") .. "\n\n") or "")
    .. (op == "fix" and ("## Finding\n" .. a.finding .. "\n\n") or "")
    .. (o.beat and ("## The beat these paragraphs add\n" .. o.beat .. "\n\n") or "")
    .. (op == "lengthen" and ("## Brief (one paragraph each)\n- " .. table.concat(brief, "\n- ") .. "\n\n") or "")
    .. pre .. "## Span\n" .. before .. "\n\n" .. post
    .. (o.words and string.format("Write about %d words in all. ", o.words) or "")
    .. (op == "lengthen" and "Answer with the new paragraphs only, separated by blank lines."
        or "Answer with the rewritten span only, paragraphs separated by blank lines.")

  if not call then return nil, "edit run needs a model" end
  local after_paras, probs, tries, notes = nil, nil, 0, {}
  local checked, cstats
  local critique = ""
  while tries < M.MAX_TRIES and not (tries > 0 and o.more and not o.more()) do
    tries = tries + 1
    local okc, out, stop, lp = pcall(call, base .. critique, true)
    -- a server that is away says nothing about the edit: nothing is recorded
    if not okc then return nil, "the model call failed: " .. tostring(out):gsub("%s+", " "):sub(1, 200), "call" end
    if dec.cut(stop) then
      probs = { dec.CUT .. (#ids > 1 and "; take a shorter span" or op == "lengthen" and "; ask for fewer paragraphs" or "") }
      notes[#notes + 1] = string.format("try %d rejected: %s", tries, probs[1])
      break
    end
    local cand = split_paras(require("story.draft").clean_prose(out or ""))
    local got = words(table.concat(cand, "\n\n"))
    if op == "lengthen" and #cand ~= #brief then
      probs = { string.format("lengthen asked for %d paragraph(s), got %d", #brief, #cand) }
    elseif o.words and got * 2 < o.words then
      probs = { string.format("asked for about %d words, got %d: show it happening, do not sum it up", o.words, got) }
    else
      c.raw, c.logprobs = out, lp
      probs, checked, cstats = M.check(b, c, before, table.concat(cand, "\n\n"), call)
    end
    if #probs == 0 then after_paras = cand; break end
    notes[#notes + 1] = string.format("try %d rejected: %s", tries, table.concat(probs, "; "))
    critique = "\n\n## Your last attempt was rejected\n- " .. table.concat(probs, "\n- ") .. "\nTry again."
  end

  local pend = load_pending(b)
  local id = "ED" .. pend.next
  pend.next = pend.next + 1
  local rec = { id = id, op = op, path = path, span = ids, before = texts, after = after_paras or {},
                mode = op == "lengthen" and "insert" or "replace", events = {},
                status = after_paras and "pending" or "rejected", tries = tries,
                n = tonumber(a.n), beat = a.beat and tostring(a.beat) or nil, brief = op == "lengthen" and brief or nil,
                new_beat = o.new_beat, lengthen = o.tag }
  for _, ev in ipairs(events) do rec.events[#rec.events + 1] = ev.id end
  if not after_paras then rec.why = probs end
  if after_paras and checked and #checked > 0 then rec.notes = checked end
  pend.edits[#pend.edits + 1] = rec
  save_pending(b, pend)

  local label = string.format("%s %s %s", op, path, ids[1] .. (#ids > 1 and ("-" .. ids[#ids]) or ""))
  local out = { label .. (#events > 0 and ("  (keeps " .. table.concat(rec.events, ", ") .. ")") or "") }
  for _, n in ipairs(notes) do out[#out + 1] = n end
  if not after_paras then
    out[#out + 1] = string.format("%s REJECTED after %d tr%s; the original is kept.", id, tries, tries == 1 and "y" or "ies")
    return table.concat(out, "\n"), rec
  end
  if cstats and cstats.calls > 0 then
    out[#out + 1] = string.format("canon: checked against %d fact(s)%s", cstats.facts,
      cstats.spans > 0 and string.format("; %d uncertain sentence(s) checked again", cstats.spans) or "")
  end
  for _, n in ipairs(rec.notes or {}) do out[#out + 1] = "note: " .. n end
  local aw = words(table.concat(after_paras, "\n\n"))
  if op == "lengthen" then
    out[#out + 1] = string.format("@@ after %s: +%d paragraph(s), +%d words", ids[#ids], #after_paras, aw)
    for _, p in ipairs(after_paras) do out[#out + 1] = "+ " .. p end
  else
    out[#out + 1] = string.format("@@ %s: %d -> %d words", label, words(before), aw)
    for _, p in ipairs(texts) do out[#out + 1] = "- " .. p end
    for _, p in ipairs(after_paras) do out[#out + 1] = "+ " .. p end
  end
  out[#out + 1] = string.format("Pending as %s. The author applies it: /story edit apply id=%s", id, id)
  return table.concat(out, "\n"), rec
end

-- ---- apply -----------------------------------------------------------------------------------------------------
local function write_file(path, text)
  local tmp = path .. ".tmp"
  local f = assert(io.open(tmp, "wb"))
  f:write(text)
  f:close()
  os.rename(tmp, path)
end

-- The beat a planned passage adds, put in the model as `/story beat add` would.
-- -> its id | nil, why not
local function add_beat(b, nb)
  local res = require("story.world").write(b, { _author = true }, "beat", "add", nb, nb.text)
  local id = res:match("^beat added: (B%d+)")
  if id then return id end
  return nil, (res:gsub("^Error: ", ""))
end

-- `draft redo` replaces everything after a byte offset kept in the chapter's
-- plan. An edit before it moves the offset; paragraphs added after it are not
-- the last step's, so a redo of that step must not take them along.
-- An edit across it leaves nothing the offset could mean.
-- from, at: where in the old file the edit starts and ends. -> plan changed?
local function move_last(p, from, at, delta, insert)
  if not p.last_off then return false end
  if at <= p.last_off then p.last_off = p.last_off + delta; return delta ~= 0 end
  if insert or from < p.last_off then p.last_id, p.last_off, p.meta.last = nil, nil, nil; return true end
  return false
end

function M.apply(b, id)
  local pend = load_pending(b)
  local rec
  for _, e in ipairs(pend.edits) do if e.id == tostring(id or ""):upper() then rec = e end end
  if not rec then return nil, "no edit " .. tostring(id) end
  if rec.status ~= "pending" then return nil, rec.id .. " is " .. rec.status end
  local st = load_store(b)
  local paras, lines, text = M.anchored(b, rec.path, st)
  if not paras then return nil, lines end
  local at = {}
  for k, p in ipairs(paras) do at[p.id] = k end
  local first = at[rec.span[1]]
  if not first then return nil, rec.id .. ": anchor " .. rec.span[1] .. " is gone; run the edit again" end
  for k, aid in ipairs(rec.span) do
    local p = paras[first + k - 1]
    if not p or p.id ~= aid or p.text ~= rec.before[k] then
      rec.status = "stale"
      save_pending(b, pend)
      return nil, rec.id .. ": the span changed since the run (" .. aid .. "); run the edit again"
    end
  end
  local lastp = paras[first + #rec.span - 1]
  local fileRec = st.files[rec.path]
  local new_ids = {}
  local out = {}
  local body = table.concat(rec.after, "\n\n")
  local sd = require("story.draft")
  local plan_n = rec.n
  if not plan_n then
    for _, c in ipairs(si.chapters(b)) do if c.path == rec.path then plan_n = c.n end end
  end
  local plan = plan_n and sd.load_plan(b, plan_n) or nil
  -- a passage that adds a beat: the beat goes in the model, and last in the
  -- plan (plan ids are positions, and written paragraphs are anchored to them)
  local beat_id, beat_why
  if rec.new_beat then beat_id, beat_why = add_beat(b, rec.new_beat) end
  local plan_line = rec.beat
  if beat_id then plan_line = plan and tostring(#plan.beats + 1) or nil end
  if rec.mode == "insert" then
    for k = 1, lastp.last do out[#out + 1] = lines[k] end
    out[#out + 1] = ""
    out[#out + 1] = body
    if lines[lastp.last + 1] and lines[lastp.last + 1]:match("%S") then out[#out + 1] = "" end
    for k = lastp.last + 1, #lines do out[#out + 1] = lines[k] end
    for _ = 1, #rec.after do new_ids[#new_ids + 1] = fresh_id(st) end
    local recs = {}
    for k, r in ipairs(fileRec) do
      recs[#recs + 1] = r
      if k == first + #rec.span - 1 then
        for j, nid in ipairs(new_ids) do
          recs[#recs + 1] = { id = nid, h = hash(rec.after[j]), line = plan_line or (not beat_id and r.line) or nil,
                              beat = beat_id or r.beat }
        end
      end
    end
    st.files[rec.path] = recs
  else
    for k = 1, paras[first].first - 1 do out[#out + 1] = lines[k] end
    out[#out + 1] = body
    for k = lastp.last + 1, #lines do out[#out + 1] = lines[k] end
    -- the replaced paragraphs' ids carry over in order; extra paragraphs get
    -- new ones; if the span shrank, the dropped anchors' event links move to
    -- the span's first anchor (the events were checked to still be there)
    for j = 1, #rec.after do new_ids[j] = rec.span[j] or fresh_id(st) end
    for j = #rec.after + 1, #rec.span do
      local gone = rec.span[j]
      local into = st.links[rec.span[1]] or {}
      for _, ev in ipairs(st.links[gone] or {}) do
        local dup = false
        for _, x in ipairs(into) do if x == ev then dup = true end end
        if not dup then into[#into + 1] = ev end
      end
      if #into > 0 then st.links[rec.span[1]] = into end
      st.links[gone] = nil
    end
    -- a kept id keeps its plan line and beat (the rewrite drops the inline
    -- tag; the record is where they live); an added paragraph takes the span's
    local was = {}
    for _, r in ipairs(fileRec) do was[r.id] = r end
    local recs = {}
    for k, r in ipairs(fileRec) do
      if k == first then
        for j, nid in ipairs(new_ids) do
          local o = was[nid] or r
          recs[#recs + 1] = { id = nid, h = hash(rec.after[j]), line = o.line, beat = o.beat, x = was[nid] and o.x or nil }
        end
      elseif k < first or k > first + #rec.span - 1 then
        recs[#recs + 1] = r
      end
    end
    st.files[rec.path] = recs
  end
  local new_text = table.concat(out, "\n") .. (text:sub(-1) == "\n" and "\n" or "")
  write_file(full(b, rec.path), new_text)
  save_store(b, st)
  -- a planned lengthen: the brief lines become done lines of the beat
  local planned = ""
  if beat_id then planned = "; beat " .. beat_id .. " added to " .. rec.new_beat.scene end
  if beat_why then planned = "; its beat was NOT added to the model: " .. beat_why end
  if plan then
    local changed = sd.target_of(b, plan_n, plan) == rec.path
      and move_last(plan, #table.concat(lines, "\n", 1, paras[first].first - 1),
        #table.concat(lines, "\n", 1, lastp.last), #new_text - #text, rec.mode == "insert")
    if beat_id then
      local ls = {}
      for _, l in ipairs(rec.brief or {}) do ls[#ls + 1] = { text = l, done = true } end
      plan.beats[#plan.beats + 1] = { text = rec.new_beat.text, ref = beat_id, lines = ls, notes = {} }
      changed = true
    elseif rec.mode == "insert" and rec.beat and rec.brief then
      for _, bt in ipairs(plan.beats) do
        if bt.id == rec.beat then
          for _, l in ipairs(rec.brief) do bt.lines[#bt.lines + 1] = { text = l, done = true } end
          changed = true
          planned = planned .. string.format("; plan beat %s gained %d line(s)", rec.beat, #rec.brief)
        end
      end
    end
    if changed then sd.save_plan(b, plan_n, plan) end
  end
  rec.status = "applied"
  rec.ids = new_ids
  save_pending(b, pend)
  sys.mkdir_p(b.root .. "/.boggart/story")
  local lf = assert(io.open(log_path(b), "ab"))
  lf:write(json.encode({ id = rec.id, op = rec.op, path = rec.path, span = rec.span, ids = new_ids,
    before = rec.before, after = rec.after, events = rec.events, at = os.date("!%Y-%m-%dT%H:%M:%SZ") }), "\n")
  lf:close()
  return string.format("%s (%s): applied to %s; anchors %s%s", rec.id, rec.op, rec.path, table.concat(new_ids, ","),
    planned)
end

-- ---- redo of any anchored span: the caller's own text -------------------------------------------------------
-- `draft redo` without span= replaces only the last step drafted; a paragraph
-- further back could only be changed by hand or by asking the model. With
-- span= the given text replaces those paragraphs through the same record and
-- apply as an edit, so the anchors (and the events linked to them) stay put
-- and the same deterministic checks hold. No model is asked: the text is the
-- caller's. The author's redo is applied at once (force=true lets a breach of
-- the checks through, as for the author's other writes); the model's waits,
-- like any edit, for the author's apply -- and is rejected outright when it
-- fails a check, since nothing would make it pass on apply.
-- -> report text, { id, applied, before, after } | nil, err
function M.redo_span(b, a)
  local after = split_paras(require("story.draft").clean_prose(tostring(a.text or "")))
  if #after == 0 then return nil, "redo needs text= (the paragraphs that replace the span)" end
  local path, pe = resolve_path(b, a)
  if not path then return nil, pe end
  open_model(b)
  local paras, perr, _, st = M.anchored(b, path)
  if not paras then return nil, perr end
  local span, se = span_of(paras, a.span)
  if not span then return nil, se end
  local ids, texts = {}, {}
  for _, p in ipairs(span) do ids[#ids + 1] = p.id; texts[#texts + 1] = p.text end
  local before, body = table.concat(texts, "\n\n"), table.concat(after, "\n\n")
  local plan = a.n and require("story.draft").load_plan(b, tonumber(a.n)) or nil
  local events = covered(b, st, ids)
  local sec, pov = secrets(b, a, plan, events)
  local probs = M.check(b, { op = "redo", events = events, secrets = sec, pov_name = pov and pov.name }, before, body, nil)
  local author = a._author == true
  local refused = #probs > 0 and not (author and a.force == true)
  local pend = load_pending(b)
  local id = "ED" .. pend.next
  pend.next = pend.next + 1
  local rec = { id = id, op = "redo", path = path, span = ids, before = texts, after = after, mode = "replace",
                events = {}, status = refused and "rejected" or "pending", tries = 1, n = tonumber(a.n),
                why = #probs > 0 and probs or nil, by = author and "author" or "model" }
  for _, ev in ipairs(events) do rec.events[#rec.events + 1] = ev.id end
  pend.edits[#pend.edits + 1] = rec
  save_pending(b, pend)
  local label = string.format("redo %s %s", path, ids[1] .. (#ids > 1 and ("-" .. ids[#ids]) or ""))
  local out = { string.format("@@ %s: %d -> %d words", label, words(before), words(body)) }
  for _, p in ipairs(probs) do out[#out + 1] = (refused and "refused: " or "forced past: ") .. p end
  local info = { id = id, before = before, after = body }
  if refused then
    out[#out + 1] = string.format("%s REJECTED; the original is kept.%s", id,
      author and " force=true writes it anyway." or "")
    return table.concat(out, "\n"), info
  end
  if not author then
    for _, p in ipairs(texts) do out[#out + 1] = "- " .. p end
    for _, p in ipairs(after) do out[#out + 1] = "+ " .. p end
    out[#out + 1] = string.format("Pending as %s. The author applies it: /story edit apply id=%s", id, id)
    return table.concat(out, "\n"), info
  end
  local res, err = M.apply(b, id)
  if not res then return nil, err end
  out[#out + 1] = res
  info.applied = true
  return table.concat(out, "\n"), info
end

-- An edit the author will not take: pending, stale or rejected edits are set
-- aside (kept in the store, marked discarded) so the list shows what is live.
function M.discard(b, id)
  local pend = load_pending(b)
  for _, r in ipairs(pend.edits) do
    if r.id == tostring(id or ""):upper() then
      if r.status == "applied" then return nil, r.id .. " is applied; edit the text again instead" end
      if r.status == "discarded" then return nil, r.id .. " is already discarded" end
      r.status = "discarded"
      save_pending(b, pend)
      return r.id .. ": discarded"
    end
  end
  return nil, "no edit " .. tostring(id)
end

-- every edit run so far, oldest first (the views read this)
function M.edits(b) return load_pending(b).edits end

-- ---- the nouns -----------------------------------------------------------------------------------------------
local function book_of(a)
  local b, e = sb.resolve(a.book)
  if not b then return nil, e end
  return b
end

M.CHECK_TOKENS = 3000   -- room for a check's answer, thinking included
function M.caller(a)
  -- writing: this call writes the prose, so its token log-probabilities are
  -- worth having; the checks' are not, and they get the checker's instructions
  return function(user, writing)
    local sd = require("story.draft")
    local lp
    if writing and a.logprobs ~= false and a.logprobs ~= "false" then
      lp = (a.logprobs == true or a.logprobs == "true") and true or "auto"
    end
    return sd.model_impl(writing and sd.SYSTEM or require("story.extract").CHECK_SYSTEM, user,
      { model = a.model, max_tokens = writing and 3000 or M.CHECK_TOKENS, logprobs = lp })
  end
end

local function short(s, n)
  s = s:gsub("%s+", " ")
  if #s > n then return s:sub(1, n - 3) .. "..." end
  return s
end

local function anchor_list(a)
  local b, e = book_of(a); if not b then return E(e) end
  local path, pe = resolve_path(b, a)
  if not path then return E(pe) end
  local paras, err = M.anchored(b, path)
  if not paras then return E(err) end
  local st = load_store(b)
  local out = { path .. ": " .. #paras .. " paragraph(s)" }
  for _, p in ipairs(paras) do
    local ln = st.links[p.id]
    out[#out + 1] = string.format("%-5s l.%-4d %s%s%s", p.id, p.first, short(p.text, 70),
      (ln and #ln > 0) and ("  [" .. table.concat(ln, ",") .. "]") or "",
      p.line and ("  {plan " .. p.line .. (p.beat and (" " .. p.beat) or "") .. "}") or "")
  end
  return table.concat(out, "\n")
end

local function anchor_link(a, unlink)
  local b, e = book_of(a); if not b then return E(e) end
  if unlink and not a._author then return E("only the author unlinks an event (it loosens an edit's constraints)") end
  local aid = tostring(a.id or a.anchor or ""):upper()
  local ev = tostring(a.event or ""):upper()
  if aid == "" or ev == "" then return E("needs id= (anchor) and event=") end
  local st = load_store(b)
  if not M.where(b, aid, st) then return E("no anchor " .. aid .. " (story anchor list n=)") end
  open_model(b)
  if not unlink and not sm.q("SELECT id FROM st_event WHERE book = ? AND id = ?", { b.name, ev })[1] then
    return E("no event " .. ev)
  end
  local l = st.links[aid] or {}
  local k
  for i, x in ipairs(l) do if x == ev then k = i end end
  if unlink then
    if not k then return E(ev .. " is not linked to " .. aid) end
    table.remove(l, k)
  elseif not k then
    l[#l + 1] = ev
  end
  st.links[aid] = #l > 0 and l or nil
  save_store(b, st)
  return string.format("%s %s %s", ev, unlink and "unlinked from" or "happens at", aid)
end

local function edit_run(a)
  local b, e = book_of(a); if not b then return E(e) end
  local out, err = M.run(b, a, M.caller(a))
  if not out then return E(err) end
  return out
end

local function edit_apply(a)
  if not a._author then return E("only the author applies an edit (it changes the manuscript): /story edit apply id=") end
  local b, e = book_of(a); if not b then return E(e) end
  local out, err = M.apply(b, a.id)
  if not out then return E(err) end
  return out
end

local function edit_discard(a)
  if not a._author then return E("only the author discards an edit: /story edit discard id=") end
  local b, e = book_of(a); if not b then return E(e) end
  local out, err = M.discard(b, a.id)
  if not out then return E(err) end
  return out
end

local function edit_list(a)
  local b, e = book_of(a); if not b then return E(e) end
  local pend = load_pending(b)
  if #pend.edits == 0 then return "No edits." end
  local out = {}
  for _, r in ipairs(pend.edits) do
    if not a.status or a.status == r.status then
      out[#out + 1] = string.format("%-5s %-9s %-8s %s %s", r.id, r.status, r.op, r.path,
        r.span[1] .. (#r.span > 1 and ("-" .. r.span[#r.span]) or ""))
    end
  end
  return #out > 0 and table.concat(out, "\n") or "No edits."
end

local function edit_show(a)
  local b, e = book_of(a); if not b then return E(e) end
  for _, r in ipairs(load_pending(b).edits) do
    if r.id == tostring(a.id or ""):upper() then
      local out = { string.format("%s %s %s (%s)", r.id, r.op, r.path, r.status) }
      for _, w in ipairs(r.why or {}) do out[#out + 1] = "rejected: " .. w end
      for _, w in ipairs(r.notes or {}) do out[#out + 1] = "note: " .. w end
      for _, p in ipairs(r.before) do out[#out + 1] = "- " .. p end
      for _, p in ipairs(r.after) do out[#out + 1] = "+ " .. p end
      return table.concat(out, "\n")
    end
  end
  return E("no edit " .. tostring(a.id))
end

local function edit_log(a)
  local b, e = book_of(a); if not b then return E(e) end
  local path = a.path or (a.n and resolve_path(b, a)) or nil
  local out = {}
  for line in (sb.read(log_path(b)) or ""):gmatch("[^\n]+") do
    local ok, r = pcall(json.decode, line)
    if ok and type(r) == "table" and (not path or r.path == path) then
      out[#out + 1] = string.format("%s %-8s %s %s -> %s", r.id, r.op, r.path, table.concat(r.span, ","), table.concat(r.ids, ","))
    end
  end
  return #out > 0 and table.concat(out, "\n") or "No edit has changed " .. (path or "this book") .. " yet."
end

M.ACTIONS = {
  anchor = { list = anchor_list, link = function(a) return anchor_link(a, false) end,
             unlink = function(a) return anchor_link(a, true) end },
  edit = { run = edit_run, apply = edit_apply, discard = edit_discard, list = edit_list, show = edit_show, log = edit_log },
}
M.DEFAULT = { anchor = "list", edit = "list" }
M.DESCRIPTION = "EDIT AND LENGTHEN as span operations: anchor list n= (paragraph anchors A1..; stable across edits) "
  .. "| anchor link id=A3 event=E2 (the event happens in that paragraph); "
  .. "edit run op=expand|tighten|voice|style|fix|lengthen n= span=A3[-A5] (fix: finding=; lengthen: brief= one line "
  .. "per new paragraph, beat= to record them in the plan) -> a diff that keeps the span's linked events and the POV's "
  .. "knowledge as of then (a revision that drops an event or contradicts a canon fact about what it names is "
  .. "rejected; 3 tries), pending until the author's "
  .. "edit apply id= (or edit discard id=); edit list|show|log."
M.PROPS = {
  brief = { type = "string", description = "edit run op=lengthen: one line per new paragraph" },
  finding = { type = "string", description = "edit run op=fix: the finding to fix" },
  event = { type = "string", description = "anchor link/unlink: the event id" },
  logprobs = { type = "boolean", description = "edit run: ask the wire for token log-probabilities, to check uncertain "
    .. "sentences again (default: only a local OpenAI-wire server; true: any OpenAI-wire route; false: never)" },
  beat = { type = "string", description = "edit run op=lengthen: the plan beat the new lines belong to" },
}

return M
