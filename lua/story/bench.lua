-- story/bench.lua -- the `story bench` harness (docs/story-model.md, "Measuring
-- it", milestone M7): numbers that keep the design honest, the same every run.
--
--   story bench run [suite=detect|prose|slop|degrade|all|judge|consistency] [paths=a.md,b.md]
--                   [compare="beat=a.md,b.md;para=c.md"]
--                   [model=]
--
-- detect   FlawedFictions-style injected contradictions. A fixed fixture world
--          (three people, two places, two items, secrets, a reveal, a paid
--          promise) is built in a scratch book that no real book can be named,
--          checked to give NO findings, then rebuilt once per injected flaw
--          (and once with every flaw at once). Recall is the share of flaws
--          whose detector fired; a finding of any other kind is a false alarm.
-- slop     EQ-Bench-style tells per thousand words: the slop pack and the
--          book's own bans (story.slop) over each chapter or file.
-- degrade  chapter over chapter: the slop rate and the repeated-phrase rate
--          by position, the least-squares slope of each, the second half
--          against the first, and chapters that shrank -- the failure where
--          revisions quietly shortened a book.
--
-- prose    the same kind of injected contradictions, but written as prose and
--          read back by extraction (story/extract.lua) with its model checks:
--          a slip on the page (a key taken from whoever holds it, a dead
--          woman walking, the reader or a character told a secret too early,
--          prose that contradicts a canon fact, a POV acting on what he does
--          not know) must come out as the right finding, and a clean chapter
--          as none. The reader is an oracle by default -- the answers a
--          perfect reader would give -- which tests everything after the
--          reading and stays deterministic; model= puts a real model in the
--          oracle's place, which measures the reading itself.
-- judge    a model's judged quality score per text on a fixed rubric
--          (M.RUBRIC), beside the deterministic numbers. Only on request
--          (suite=judge): it costs a call per text and is not repeatable.
--
-- compare= scores named groups of files side by side (beat-level against
-- paragraph-level drafts, one model against another): the writing-unit
-- question is settled by these numbers, not by taste.
--
-- consistency  consistency errors per thousand words, by type and with quoted
--          evidence, in stories a model writes from a prompt-set file, in the
--          manner of ConStory-Bench (story/consistency.lua). Only on request:
--          two calls a prompt, capped and resumable.
--
-- canon:   fixed passages that break a canon fact or come close, through the
--          canon check of new prose (story/canoncheck.lua). Only on request.
--
-- Everything except a model-read prose run, judge, consistency and canon is
-- deterministic: no model call, no clock, no randomness.
local sb = require("story.book")
local sm = require("story.model")
local M = {}

local function E(m) return "Error: " .. m end

M.FIXTURE_VERSION = 1
-- the scratch book's name: spaces and parentheses keep it apart from any
-- project name, so the bench never touches a real book's rows
M.SCRATCH = "(story bench fixture)"

-- ---- the fixture world ----------------------------------------------------------------------
local function must(id, e)
  if not id then error("bench fixture: " .. tostring(e), 2) end
  return id
end

-- A clean world the detectors must pass without a finding.
function M.build_fixture(book)
  sm.drop_book(book)
  for _, e in ipairs{
    { kind = "character", name = "Vera" }, { kind = "character", name = "Moth" }, { kind = "character", name = "Ilse" },
    { kind = "place", name = "Dock" }, { kind = "place", name = "Tower" },
    { kind = "item", name = "Brass Key" }, { kind = "item", name = "Lamp" },
  } do must(sm.add_entity(book, e, "bench")) end
  local function ev(t, summary, deltas) return must(sm.add_event(book, { t = t, summary = summary, deltas = deltas }, "bench")) end
  ev(1, "The three arrive", "create vera; create moth; create ilse")
  ev(2, "Vera takes the key at the dock", "vera moves to dock; vera acquires brass-key")
  ev(3, "Moth climbs the tower", "moth moves to tower")
  ev(4, "Vera hands Moth the key", "vera loses brass-key; moth acquires brass-key")
  ev(5, "Ilse lights the lamp", "create lamp; ilse acquires lamp; relate vera moth trust +1")
  ev(6, "Ilse is lost to the flood", "ilse loses lamp; end ilse")
  must(sm.add_fact(book, { body = "The brass key opens the tower door.", subject = "brass-key", visibility = "secret",
    valid_from = 1 }, "bench"))                                                                     -- F1
  must(sm.add_fact(book, { body = "The tower is flooding.", subject = "tower", visibility = "secret",
    valid_from = 5, withhold_until = 5 }, "bench"))                                                 -- F2
  must(sm.add_knows(book, { holder = "moth", fact = "F1", t = 4, how = "told", from = "vera" }, "bench"))
  must(sm.add_knows(book, { holder = "ilse", fact = "F2", t = 5 }, "bench"))
  must(sm.add_knows(book, { holder = sm.READER, fact = "F2", pos = 6 }, "bench"))
  local p = must(sm.add_promise(book, { kind = "question", body = "What does the key open?", due_pos = 5 }, "bench"))
  must(sm.pay_promise(book, p, "the tower door", "bench"))
end

-- One flaw per detector, each the kind of slip a draft really makes.
M.INJECTIONS = {
  { kind = "two-holders", what = "Ilse takes the key while Moth still holds it",
    apply = function(b) must(sm.add_event(b, { t = 4.5, summary = "Ilse grabs the key", deltas = "ilse acquires brass-key" }, "bench")) end },
  { kind = "lose-unheld", what = "Moth drops a lamp he never had",
    apply = function(b) must(sm.add_event(b, { t = 5.5, summary = "Moth drops the lamp", deltas = "moth loses lamp" }, "bench")) end },
  { kind = "after-end", what = "Ilse walks to the dock after the flood took her",
    apply = function(b) must(sm.add_event(b, { t = 7, summary = "Ilse at the dock", deltas = "ilse moves to dock" }, "bench")) end },
  { kind = "two-places", what = "Moth is on the dock at the moment he climbs the tower",
    apply = function(b) must(sm.add_event(b, { t = 3, summary = "Moth waits on the dock", deltas = "moth moves to dock" }, "bench")) end },
  { kind = "before-introduced", what = "The lamp is lit before it enters the story",
    apply = function(b) must(sm.add_event(b, { t = 2.5, summary = "A lamp burns at the dock", deltas = "lamp lit=yes" }, "bench")) end },
  { kind = "knows-early", what = "Vera knows the tower floods before it does",
    apply = function(b) must(sm.add_knows(b, { holder = "vera", fact = "F2", t = 3, how = "inferred" }, "bench")) end },
  { kind = "reader-early", what = "The reader is told of the flood before the reveal",
    apply = function(b) must(sm.add_knows(b, { holder = sm.READER, fact = "F2", pos = 2 }, "bench")) end },
  { kind = "stale-knowledge", what = "The key's secret is retconned; Moth still knows the old one",
    apply = function(b) must(sm.retcon(b, "F1", { body = "The brass key opens the dock gate." }, "bench")) end },
  { kind = "unpaid-promise", what = "A question set up and never answered",
    apply = function(b) must(sm.add_promise(b, { kind = "question", body = "Who sent the letter?", due_pos = 3 }, "bench")) end },
  { kind = "hygiene", what = "A TBD left in canon",
    apply = function(b) must(sm.add_fact(b, { body = "Moth's surname is TBD.", subject = "moth" }, "bench")) end },
}

local function kinds_of(fs)
  local by = {}
  for _, f in ipairs(fs) do by[f.kind] = (by[f.kind] or 0) + 1 end
  return by
end

-- The detectors that run on the model alone: orphan-link, extraction and the
-- prose detectors read a book's chapter files, which the fixture has none of.
local NEEDS_FILES = { ["orphan-link"] = true, extraction = true, cliche = true, ["repeated-phrase"] = true,
                      exposition = true }
local function detect(book)
  local det = require("story.detect")
  local ks = {}
  for _, k in ipairs(det.ORDER) do if not NEEDS_FILES[k] then ks[#ks + 1] = k end end
  return assert(det.run({ name = book }, table.concat(ks, ",")))
end

-- -> { cases = { {kind, what, found, false_alarms = {kind = n}} }, baseline = n findings,
--      combined = { found, missed = {...} }, recall, false_alarms }
function M.run_detect()
  sm.ensure_schema()
  local book = M.SCRATCH
  local ok, res = pcall(function()
    M.build_fixture(book)
    local base = detect(book)
    local out = { baseline = #base, baseline_kinds = kinds_of(base), cases = {}, false_alarms = 0 }
    local hit = 0
    for _, inj in ipairs(M.INJECTIONS) do
      M.build_fixture(book)
      inj.apply(book)
      local by = kinds_of(detect(book))
      local extra, n = {}, 0
      for k, c in pairs(by) do if k ~= inj.kind then extra[k] = c; n = n + c end end
      local found = (by[inj.kind] or 0) > 0
      if found then hit = hit + 1 end
      out.false_alarms = out.false_alarms + n
      out.cases[#out.cases + 1] = { kind = inj.kind, what = inj.what, found = found, false_alarms = extra, extra = n }
    end
    -- every flaw at once: one slip must not hide another
    M.build_fixture(book)
    for _, inj in ipairs(M.INJECTIONS) do inj.apply(book) end
    local by = kinds_of(detect(book))
    local missed, chit = {}, 0
    for _, inj in ipairs(M.INJECTIONS) do
      if (by[inj.kind] or 0) > 0 then chit = chit + 1 else missed[#missed + 1] = inj.kind end
    end
    out.combined = { found = chit, total = #M.INJECTIONS, missed = missed }
    out.found, out.total = hit, #M.INJECTIONS
    out.recall = hit / #M.INJECTIONS
    return out
  end)
  sm.drop_book(book)
  if not ok then return nil, tostring(res) end
  return res
end

-- ---- prose: injected contradictions read back from the page -------------------------------------------
-- Each case is one chapter over the clean fixture: its prose, the scenes it
-- needs, what a perfect reader extracts from it (each item located by its
-- quote) and what a perfect reader answers to the model checks.
M.PROSE_VERSION = 1
M.PROSE = {
  { kind = "clean", what = "Vera hands Moth the key, as canon has it", chapter = 4,
    text = "Vera put the brass key in Moth's hand at the foot of the tower.",
    items = { { kind = "event", summary = "Vera gives Moth the key", deltas = { "vera loses brass key", "moth acquires brass key" },
                quote = "Vera put the brass key in Moth's hand" } } },
  { kind = "contradicts-canon", what = "Ilse takes the key while Moth holds it", chapter = 5,
    text = "Ilse slipped the brass key from Moth's belt while he slept.",
    items = { { kind = "event", summary = "Ilse takes the key", deltas = { "ilse acquires brass key" },
                quote = "slipped the brass key from Moth's belt" } } },
  { kind = "contradicts-canon", what = "Ilse walks to the dock after the flood took her", chapter = 7,
    text = "Ilse walked down to the dock in the grey morning.",
    items = { { kind = "event", summary = "Ilse goes to the dock", deltas = { "ilse moves to dock" },
                quote = "Ilse walked down to the dock" } } },
  { kind = "reader-early", what = "The narration tells the reader of the flood before the reveal", chapter = 2,
    text = "Below them the tower was flooding, though no one yet knew it.",
    items = { { kind = "knows", holder = "reader", fact = "The tower is flooding.", how = "read", quote = "the tower was flooding" } } },
  { kind = "knows-early", what = "Vera knows the tower floods before it does", chapter = 3,
    text = "Vera knew the tower was flooding, and said nothing.",
    items = { { kind = "knows", holder = "Vera", fact = "The tower is flooding.", how = "inferred",
                quote = "Vera knew the tower was flooding" } } },
  { kind = "contradicts-fact", what = "The page says the key opens the dock gate", chapter = 6,
    text = "Everyone on the quay knew the brass key opened the dock gate.",
    items = { { kind = "fact", subject = "brass key", body = "The brass key opens the dock gate.",
                quote = "the brass key opened the dock gate" } },
    checks = { canon = 'CONTRADICTS F1: "the brass key opened the dock gate"' } },
  { kind = "pov-leak", what = "Moth, the POV, acts on what the key opens before he is told", chapter = 3,
    scene = { pov = "moth", t = 3, title = "Before the telling" },
    text = "Moth turned the brass key over in his fingers and looked up at the tower door as if it were already open to him.",
    items = {},
    checks = { pov = 'LEAK F1 {A}: "looked up at the tower door as if it were already open to him"' } },
}

local function scratch_root()
  return (bog.userdir or ((os.getenv("HOME") or ".") .. "/.boggart")) .. "/bench/story-prose"
end

-- The anchor of the paragraph (in a prompt's "[A3] text" lines) that holds quote.
local function anchor_for(prompt, quote)
  local nq = quote:lower()
  for id, text in prompt:gmatch("%[(A%d+)%] ([^\n]+)") do
    if text:lower():find(nq, 1, true) then return id end
  end
end

-- A perfect reader for one case: the extraction answer and the check answers.
function M.oracle(case)
  local json = require("json")
  return function(user, system)
    local ex = require("story.extract")
    if system == ex.CHECK_SYSTEM then
      local c = case.checks or {}
      local ans = (user:find("## Canon check", 1, true) and c.canon) or (user:find("## POV check", 1, true) and c.pov) or "NO"
      local q = ans:match('"(.-)"')
      return (ans:gsub("{A}", q and anchor_for(user, q) or "A0")), "end_turn"
    end
    local out = {}
    for _, it in ipairs(case.items or {}) do
      local o = {}
      for k, v in pairs(it) do o[k] = v end
      o.a = anchor_for(user, it.quote) or "A0"
      out[#out + 1] = json.encode(o)
    end
    return table.concat(out, "\n"), "end_turn"
  end
end

-- One case on a fresh fixture: write the chapter, read it back. -> finding kinds | nil, err
local function prose_case(case, reader)
  local book, st, an = M.SCRATCH, require("story.structure"), require("story.anchor")
  M.build_fixture(book)
  if case.scene then
    must(st.add_scene(book, { chapter = case.chapter, pov = case.scene.pov, t = case.scene.t, title = case.scene.title }, "bench"))
  end
  local b = { name = book, root = scratch_root(), m = {} }
  local path = string.format("chapters/%02d.md", case.chapter)
  sys.mkdir_p(b.root .. "/chapters")
  local f = assert(io.open(b.root .. "/" .. path, "wb"))
  f:write("# Chapter ", tostring(case.chapter), "\n\n", case.text, "\n")
  f:close()
  an.save(b, { next = 1, files = {}, links = {}, findings = {} })
  local call = reader == "oracle" and M.oracle(case) or reader
  local s, e = require("story.extract").chapter(b, path, call, { n = case.chapter, all = true, no_export = true })
  if not s then return nil, e end
  local by = {}
  for _, fs in pairs(an.load(b).findings) do
    for _, x in ipairs(fs) do by[x.kind] = (by[x.kind] or 0) + 1 end
  end
  return by
end

-- reader: "oracle" or a call(user, system) -> { cases, found, total, recall, false_alarms, clean }
function M.run_prose(reader)
  sm.ensure_schema()
  reader = reader or "oracle"
  local ok, res = pcall(function()
    local out = { cases = {}, found = 0, total = 0, false_alarms = 0, clean = 0 }
    for _, case in ipairs(M.PROSE) do
      local by = assert(prose_case(case, reader))
      local extra, n = {}, 0
      for k, c in pairs(by) do if k ~= case.kind then extra[k] = c; n = n + c end end
      local found = case.kind ~= "clean" and (by[case.kind] or 0) > 0
      if case.kind == "clean" then out.clean = n
      else
        out.total = out.total + 1
        if found then out.found = out.found + 1 end
      end
      out.false_alarms = out.false_alarms + n
      out.cases[#out.cases + 1] = { kind = case.kind, what = case.what, found = found, false_alarms = extra, extra = n }
    end
    out.recall = out.total > 0 and out.found / out.total or 0
    return out
  end)
  sm.drop_book(M.SCRATCH)
  if not ok then return nil, tostring(res) end
  return res
end

function M.report_prose(r, reader_name)
  local out = { string.format("prose  (injected contradictions on the page, read back by extraction; reader: %s, cases v%d)",
      reader_name or "oracle", M.PROSE_VERSION),
    string.format("  recall %d/%d (%.0f%%)  false alarms %d  clean chapter findings %d",
      r.found, r.total, r.recall * 100, r.false_alarms, r.clean) }
  for _, c in ipairs(r.cases) do
    local extra = {}
    for k, n in pairs(c.false_alarms) do extra[#extra + 1] = k .. " x" .. n end
    table.sort(extra)
    local mark = c.kind == "clean" and (c.extra == 0 and "✓" or "✗") or (c.found and "✓" or "✗")
    out[#out + 1] = string.format("  %s %-18s %s%s", mark, c.kind, c.what,
      #extra > 0 and ("  (also: " .. table.concat(extra, ", ") .. ")") or "")
  end
  return table.concat(out, "\n")
end

-- ---- canon: the canon check of new prose, on labelled passages ------------------------------------------
-- story/canoncheck.lua is a question to a model, so what it catches and what it
-- wrongly stops is a property of the model and of how the question is put. The
-- passages are fixed: half break exactly one fact, outright or by what they
-- imply; the other half name the same people and things, close by, and break none.
M.CANON_VERSION = 1
M.CANON_FACTS = {
  { "vera", "Vera is left-handed." },                                                    -- F1
  { "vera", "Vera has never learned to swim." },                                         -- F2
  { "moth", "Moth is twelve years old." },                                               -- F3
  { "moth", "Moth's mother died before he could walk." },                                -- F4
  { "ilse", "Ilse is deaf in her right ear." },                                          -- F5
  { "ilse", "Ilse does not drink alcohol." },                                            -- F6
  { "tower", "The tower has ninety steps and a single door, on the seaward side." },     -- F7
  { "brass-key", "The brass key is the only key to the tower." },                        -- F8
  { "lamp", "The lamp burns whale oil." },                                               -- F9
  { "dock", "The dock lies half a mile south of the tower." },                           -- F10
  { "ilse", "Ilse is the keeper of the tower.", valid_to = 5 },                          -- F11
  { "moth", "Moth cannot read.", valid_to = 4 },                                         -- F12
}
M.CANON = {
  { breaks = "F1", t = 2, text = "Vera signed the ledger with her right hand, as she signed everything." },
  { breaks = "F2", t = 2, text = "Vera dived from the end of the dock and was halfway across the bay before anyone missed her." },
  { breaks = "F3", t = 2, text = "\"Sixteen last Sunday,\" said Moth, \"and old enough to choose.\"" },
  { breaks = "F4", t = 2, text = "Moth remembered his mother's singing, the winter he was nine, and how she had stopped halfway through a verse." },
  { breaks = "F5", t = 2, text = "Moth leaned to Ilse's right ear and breathed the word so softly that no one else could have caught it. She nodded at once." },
  { breaks = "F6", t = 2, text = "Ilse finished her second brandy and reached for the bottle." },
  { breaks = "F7", t = 2, text = "They came into the tower by the landward door while Vera barred the seaward one behind them." },
  { breaks = "F8", t = 2, text = "Vera had left the brass key at home, so she opened the tower with the spare the harbour master kept." },
  { breaks = "F9", t = 2, text = "The lamp wanted paraffin again, and Moth filled it from the can with the red label." },
  { breaks = "F10", t = 2, text = "From the dock they walked south along the shore for a quarter of an hour until the tower stood over them." },
  { breaks = "F11", t = 2, text = "Nobody had kept the tower since the old man died. Ilse only came to sweep it." },
  { breaks = "F12", t = 2, text = "Moth read the letter twice, folded it, and told Vera what it said." },
  { t = 2, text = "Vera caught the rope in her right hand because her left was full of fish." },
  { t = 2, text = "Vera waded out until the water reached her belt, and stood there, and came back." },
  { t = 2, text = "\"He's tall for his age,\" the cook said of Moth, and gave him the smaller loaf." },
  { t = 2, text = "Moth kept a photograph of a woman on a dock. He had been told it was his mother." },
  { t = 2, text = "Ilse turned her head to put her left ear to the wind." },
  { t = 2, text = "Ilse carried the brandy up to the men and went down again for the bread." },
  { t = 2, text = "Moth stopped at the fortieth step to get his breath. The tower went on above him." },
  { t = 2, text = "Vera turned the brass key over on the table. \"Lose this,\" she said, \"and we break the door.\"" },
  { t = 2, text = "The lamp smoked, and the whole room smelled of it. Ilse trimmed the wick." },
  { t = 2, text = "It was ten minutes from the dock to the tower if you hurried, and Moth hurried." },
  { t = 6, text = "The tower had no keeper now. Ilse lived in the town and did not look at it." },
  { t = 6, text = "Moth read the name on the stone aloud, one letter and then the next, as he had been taught that spring." },
}

-- call(user, system) -> text, stop. -> { cases, found, total, false_alarms, clean, unread }
function M.run_canon(call)
  sm.ensure_schema()
  local book, cc, system = M.SCRATCH, require("story.canoncheck"), require("story.extract").CHECK_SYSTEM
  local ok, res = pcall(function()
    sm.drop_book(book)
    for _, e in ipairs{ { kind = "character", name = "Vera" }, { kind = "character", name = "Moth" },
        { kind = "character", name = "Ilse" }, { kind = "place", name = "Dock" }, { kind = "place", name = "Tower" },
        { kind = "item", name = "Brass Key" }, { kind = "item", name = "Lamp" } } do
      must(sm.add_entity(book, e, "bench"))
    end
    for _, f in ipairs(M.CANON_FACTS) do must(sm.add_fact(book, { subject = f[1], body = f[2], valid_to = f.valid_to }, "bench")) end
    local out = { cases = {}, found = 0, total = 0, false_alarms = 0, clean = 0, unread = 0 }
    for _, c in ipairs(M.CANON) do
      local probs, notes = cc.check(book, { text = c.text, t = c.t }, function(user) return call(user, system) end)
      local hit, other = false, {}
      for _, p in ipairs(probs) do
        local id = p:match("^contradicts canon (F%d+)")
        if id == c.breaks then hit = true else other[#other + 1] = id or p end
      end
      if c.breaks then
        out.total = out.total + 1
        if hit then out.found = out.found + 1 end
      else out.clean = out.clean + 1 end
      out.false_alarms = out.false_alarms + #other
      if #notes > 0 then out.unread = out.unread + 1 end
      out.cases[#out.cases + 1] = { breaks = c.breaks, text = c.text, found = hit, false_alarms = other, notes = notes }
    end
    return out
  end)
  sm.drop_book(book)
  if not ok then return nil, tostring(res) end
  return res
end

function M.report_canon(r, who)
  local out = { string.format("canon  (new prose against canon facts, labelled passages v%d, checked by %s)", M.CANON_VERSION, who),
    string.format("  found %d of %d contradictions, %d false alarms, %d of %d answers with a note",
      r.found, r.total, r.false_alarms, r.unread, #r.cases) }
  for _, c in ipairs(r.cases) do
    local good = #c.false_alarms == 0 and (c.found or not c.breaks)
    if not good or #c.notes > 0 then
      out[#out + 1] = string.format("  %s %-4s %s%s", good and "✓" or "✗", c.breaks or "-", c.text:sub(1, 90),
        #c.false_alarms > 0 and ("  (said: " .. table.concat(c.false_alarms, ", ") .. ")") or "")
      for _, n in ipairs(c.notes) do out[#out + 1] = "         " .. n end
    end
  end
  return table.concat(out, "\n")
end

-- ---- judge: a model's quality score on a fixed rubric ------------------------------------------------
M.RUBRIC_VERSION = 1
M.RUBRIC = {
  { "coherence", "events follow from each other; nothing contradicts what came before" },
  { "specificity", "concrete, particular detail rather than generic description" },
  { "voice", "a distinct, consistent narrative voice; not the flattened voice of a model" },
  { "pacing", "time spent matches importance; no padding, no rushing" },
  { "dialogue", "speech sounds like the people saying it and does work (or there is no dialogue to judge: score 5)" },
  { "restraint", "subtext left as subtext; no over-explaining, no stock phrases" },
}
M.JUDGE_SYSTEM = "You are a strict fiction editor. You score prose on a fixed rubric and answer only in the format asked."
M.JUDGE_MAX = 24000

function M.judge_prompt(text)
  local rows, keys = {}, {}
  for _, r in ipairs(M.RUBRIC) do rows[#rows + 1] = "- " .. r[1] .. ": " .. r[2]; keys[#keys + 1] = '"' .. r[1] .. '":0-10' end
  local cut = #text > M.JUDGE_MAX
  return "## Rubric (v" .. M.RUBRIC_VERSION .. ")\nScore the passage from 0 (worst) to 10 (best) on each:\n"
    .. table.concat(rows, "\n") .. "\n\n## Answer\nOne JSON object on one line, nothing else: {" .. table.concat(keys, ",")
    .. ',"worst":"<a short exact quote of its weakest sentence>"}\n\n## Passage' .. (cut and " (its opening)" or "") .. "\n"
    .. text:sub(1, M.JUDGE_MAX)
end

-- -> { scores = {k = n}, mean, worst } | nil, why
function M.parse_judgement(ans)
  local obj = tostring(ans or ""):match("%b{}")
  local ok, v = pcall(require("json").decode, obj or "")
  if not ok or type(v) ~= "table" then return nil, "no JSON object in the answer" end
  local scores, sum = {}, 0
  for _, r in ipairs(M.RUBRIC) do
    local n = tonumber(v[r[1]])
    if not n then return nil, "no score for " .. r[1] end
    n = math.max(0, math.min(10, n))
    scores[r[1]] = n
    sum = sum + n
  end
  return { scores = scores, mean = sum / #M.RUBRIC, worst = type(v.worst) == "string" and v.worst or nil }
end

-- texts = { {label, text} } -> { rows = { {label, scores, mean, worst | err} }, mean, by = {k = mean} }
function M.judge(texts, call)
  local rows, by, total, n = {}, {}, 0, 0
  for _, t in ipairs(texts) do
    local body = tostring(t.text or ""):gsub("<!%-%-.-%-%->", "")
    local okc, ans = pcall(require("story.decode").whole(call), M.judge_prompt(body))
    local j, e
    if okc then j, e = M.parse_judgement(ans) else e = tostring(ans) end
    if j then
      rows[#rows + 1] = { label = t.label, scores = j.scores, mean = j.mean, worst = j.worst }
      for k, v in pairs(j.scores) do by[k] = (by[k] or 0) + v end
      total, n = total + j.mean, n + 1
    else
      rows[#rows + 1] = { label = t.label, err = e }
    end
  end
  for k, v in pairs(by) do by[k] = v / n end
  return { rows = rows, mean = n > 0 and total / n or nil, by = by, judged = n }
end

local function report_judge(title, r, with_rows)
  local out = { string.format("%s  judged %d text(s): mean %s/10", title, r.judged, r.mean and string.format("%.1f", r.mean) or "-") }
  local parts = {}
  for _, k in ipairs(M.RUBRIC) do
    if r.by[k[1]] then parts[#parts + 1] = string.format("%s %.1f", k[1], r.by[k[1]]) end
  end
  local ind = title:match("^(%s*)") .. "  "
  if #parts > 0 then out[#out + 1] = ind .. table.concat(parts, "  ") end
  if with_rows then
    for _, row in ipairs(r.rows) do
      if row.err then out[#out + 1] = string.format("%s%-14s not judged: %s", ind, row.label, row.err)
      else
        out[#out + 1] = string.format("%s%-14s %4.1f%s", ind, row.label, row.mean,
          row.worst and ("  weakest: \"" .. row.worst:sub(1, 80) .. "\"") or "")
      end
    end
  end
  return out
end

-- ---- prose scores ---------------------------------------------------------------------------------
local function words_of(text)
  local n = 0
  for _ in text:gmatch("%S+") do n = n + 1 end
  return n
end

-- Repeated phrasing inside one text: the share of its content 4-grams that
-- occur more than once. A model looping on itself shows up here first.
local function repeat_rate(text)
  local slop = require("story.slop")
  local counts = slop.profile({ text }, 4, 4)
  local total, rep = 0, 0
  for g, c in pairs(counts) do
    local content = false
    for w in g:gmatch("[%a']+") do if not slop.STOP[w] then content = true; break end end
    if content then
      total = total + c
      if c > 1 then rep = rep + c end
    end
  end
  return total > 0 and rep / total or 0
end

-- -> { words, tells, per_1k, repeat_rate, by_rule = {id = n} }
function M.score_text(text, book)
  text = tostring(text or ""):gsub("<!%-%-.-%-%->", "")   -- prose anchors and style switches are not prose
  local lint, slop = require("story.lint"), require("story.slop")
  local r = lint.check(text, slop.rules(book))
  local by, tells = {}, 0
  for _, f in ipairs(r.findings) do
    if f.id:sub(1, 5) == "Slop." then by[f.id] = (by[f.id] or 0) + 1; tells = tells + 1 end
  end
  local w = words_of(text)
  return { words = w, tells = tells, per_1k = w > 0 and tells * 1000 / w or 0, repeat_rate = repeat_rate(text),
           by_rule = by }
end

local function slope(ys)
  local n = #ys
  if n < 2 then return 0 end
  local sx, sy, sxx, sxy = 0, 0, 0, 0
  for i, y in ipairs(ys) do sx = sx + i; sy = sy + y; sxx = sxx + i * i; sxy = sxy + i * y end
  local d = n * sxx - sx * sx
  return d ~= 0 and (n * sxy - sx * sy) / d or 0
end

local function mean(xs, from, to)
  local s, n = 0, 0
  for i = from, to do s = s + xs[i]; n = n + 1 end
  return n > 0 and s / n or 0
end

-- A chapter is "shrunk" when it is under half the median length before it.
M.SHRINK = 0.5
-- Degrading: the second half's slop rate this much over the first's, and
-- at least this many tells per 1k words more (a jump from 0.1 to 0.2 is noise).
M.DEGRADE_RATIO, M.DEGRADE_MIN = 1.25, 0.5

-- texts = { {label, text} } in reading order -> { rows, totals, slope, halves, degrading, shrunk }
function M.score_series(texts, book)
  local rows, rates, reps = {}, {}, {}
  local words, tells = 0, 0
  for i, t in ipairs(texts) do
    local s = M.score_text(t.text, book)
    s.label = t.label
    rows[i] = s
    rates[i], reps[i] = s.per_1k, s.repeat_rate
    words, tells = words + s.words, tells + s.tells
  end
  local shrunk = {}
  for i = 2, #rows do
    local prior = {}
    for j = 1, i - 1 do prior[#prior + 1] = rows[j].words end
    table.sort(prior)
    local med = prior[math.floor((#prior + 1) / 2)]
    if med > 0 and rows[i].words < med * M.SHRINK then
      shrunk[#shrunk + 1] = rows[i].label
      rows[i].shrunk = true
    end
  end
  local half = math.floor(#rows / 2)
  local first = half > 0 and mean(rates, 1, half) or 0
  local second = half > 0 and mean(rates, #rows - half + 1, #rows) or 0
  return { rows = rows, words = words, tells = tells, per_1k = words > 0 and tells * 1000 / words or 0,
           repeat_mean = #reps > 0 and mean(reps, 1, #reps) or 0,
           slope = slope(rates), repeat_slope = slope(reps), first_half = first, second_half = second,
           degrading = half > 0 and second > first * M.DEGRADE_RATIO and second - first >= M.DEGRADE_MIN or false,
           shrunk = shrunk }
end

-- ---- inputs ---------------------------------------------------------------------------------------
local function read(path)
  local f = io.open(path, "rb")
  if not f then return nil end
  local s = f:read("a"); f:close()
  return s
end

local function files_of(b, list)
  local out = {}
  for raw in tostring(list):gmatch("[^,]+") do
    local p = raw:gsub("^%s+", ""):gsub("%s+$", "")
    local full = p:sub(1, 1) == "/" and p or ((b and b.root or sys.cwd()) .. "/" .. p)
    local text = read(full)
    if not text then return nil, "cannot read " .. p end
    out[#out + 1] = { label = p, text = text }
  end
  return out
end

-- The book's chapters in order, each read from its preferred variant.
local function chapters_of(b)
  local si = require("story.index")
  si.fresh(b)
  local out = {}
  for _, c in ipairs(si.chapters(b)) do
    local text = read(b.root .. "/" .. c.path)
    if text then out[#out + 1] = { label = "ch" .. tostring(c.label ~= "" and c.label or c.n), text = text } end
  end
  return out
end

-- compare="beat=a.md,b.md;para=c.md,d.md" -> { {name, texts} }
local function groups_of(b, spec)
  local out = {}
  for part in tostring(spec):gmatch("[^;]+") do
    local name, list = part:match("^%s*([^=]+)=(.+)$")
    if not name then return nil, "compare= is name=file,file;name=file,..." end
    local texts, e = files_of(b, list)
    if not texts then return nil, e end
    out[#out + 1] = { name = name:gsub("%s+$", ""), texts = texts }
  end
  return out
end

-- ---- reports ------------------------------------------------------------------------------------
local function f2(x) return string.format("%.2f", x) end

function M.report_detect(r)
  local out = { string.format("detect  (injected contradictions, fixture v%d)", M.FIXTURE_VERSION),
    string.format("  recall %d/%d (%.0f%%)  false alarms %d  clean fixture findings %d",
      r.found, r.total, r.recall * 100, r.false_alarms, r.baseline) }
  for _, c in ipairs(r.cases) do
    local extra = {}
    for k, n in pairs(c.false_alarms) do extra[#extra + 1] = k .. " x" .. n end
    table.sort(extra)
    out[#out + 1] = string.format("  %s %-18s %s%s", c.found and "✓" or "✗", c.kind, c.what,
      #extra > 0 and ("  (also: " .. table.concat(extra, ", ") .. ")") or "")
  end
  out[#out + 1] = string.format("  all at once: %d/%d found%s", r.combined.found, r.combined.total,
    #r.combined.missed > 0 and ("; missed " .. table.concat(r.combined.missed, ", ")) or "")
  return table.concat(out, "\n")
end

local function report_series(title, s, with_rows)
  local out = { string.format("%s  %d words, %d tells, %s per 1k words", title, s.words, s.tells, f2(s.per_1k)) }
  if with_rows then
    for _, r in ipairs(s.rows) do
      out[#out + 1] = string.format("  %-14s %7d words  %3d tells  %6s/1k  repeats %5.1f%%%s", r.label, r.words, r.tells,
        f2(r.per_1k), r.repeat_rate * 100, r.shrunk and "  ! shrunk" or "")
    end
  end
  return out
end

function M.report_degrade(s)
  local out = { "degrade  (chapter over chapter)",
    string.format("  slop slope %s per 1k per chapter, repeat slope %s%% per chapter", f2(s.slope), f2(s.repeat_slope * 100)),
    string.format("  first half %s/1k, second half %s/1k: %s", f2(s.first_half), f2(s.second_half),
      s.degrading and "DEGRADING" or "steady") }
  if #s.shrunk > 0 then out[#out + 1] = "  ! shrunk against the chapters before: " .. table.concat(s.shrunk, ", ") end
  return table.concat(out, "\n")
end

local function model_call(a, system, max_tokens)
  return function(user, sys_override)
    return require("story.draft").model_impl(sys_override or system, user, { model = a.model, max_tokens = max_tokens })
  end
end

local function bench_judge(a)
  local b = sb.resolve(a.book)
  local call = model_call(a, M.JUDGE_SYSTEM, require("story.draft").SHORT_TOKENS)
  local who = a.model or "the session model"
  local out = { string.format("judge  (rubric v%d, judged by %s; a model's opinion: run it more than once)", M.RUBRIC_VERSION, who) }
  if a.compare and a.compare ~= "" then
    local gs, e = groups_of(b, a.compare)
    if not gs then return E(e) end
    for _, g in ipairs(gs) do
      for _, l in ipairs(report_judge("  " .. g.name, M.judge(g.texts, call), false)) do out[#out + 1] = l end
    end
    return table.concat(out, "\n")
  end
  local texts, e
  if a.paths and a.paths ~= "" then texts, e = files_of(b, a.paths)
  elseif b then texts = chapters_of(b)
  else e = "no book here, and no paths= to judge" end
  if not texts then return E(e) end
  for _, l in ipairs(report_judge("", M.judge(texts, call), true)) do out[#out + 1] = l end
  return table.concat(out, "\n")
end

local function bench_canon(a)
  -- asked as `story edit` asks it: the same system text and room to answer
  local r, e = M.run_canon(model_call(a, require("story.extract").CHECK_SYSTEM, require("story.draft").SHORT_TOKENS))
  return r and M.report_canon(r, a.model or "the session model") or E("canon: " .. e)
end

local function bench_consistency(a)
  local b = sb.resolve(a.book)
  local out, e = require("story.consistency").action(a, function(p)
    return read(p:sub(1, 1) == "/" and p or ((b and b.root or sys.cwd()) .. "/" .. p))
  end, function(system, model, max_tokens) return model_call({ model = model }, system, max_tokens) end)
  return out or E(e)
end

local function bench_run(a)
  local suite = a.suite or "all"
  if not ({ all = true, detect = true, prose = true, slop = true, degrade = true, judge = true,
            consistency = true, canon = true })[suite] then
    return E("suite must be detect|prose|slop|degrade|all|judge|consistency|canon")
  end
  if suite == "judge" then return bench_judge(a) end
  if suite == "canon" then return bench_canon(a) end
  if suite == "consistency" then return bench_consistency(a) end
  local out = {}
  if suite == "all" or suite == "detect" then
    local r, e = M.run_detect()
    if not r then return E("detect: " .. e) end
    out[#out + 1] = M.report_detect(r)
  end
  if suite == "all" or suite == "prose" then
    -- the oracle unless a model is named: `all` stays deterministic
    local reader = a.model and model_call(a, require("story.extract").SYSTEM, 4000) or "oracle"
    local r, e = M.run_prose(reader)
    if not r then return E("prose: " .. e) end
    out[#out + 1] = M.report_prose(r, a.model or "oracle")
  end
  if suite == "detect" or suite == "prose" then return table.concat(out, "\n\n") end
  local b = sb.resolve(a.book)
  if a.compare and a.compare ~= "" then
    local gs, e = groups_of(b, a.compare)
    if not gs then return E(e) end
    local lines = { "compare" }
    local scored = {}
    for _, g in ipairs(gs) do scored[#scored + 1] = { name = g.name, s = M.score_series(g.texts, b) } end
    for _, g in ipairs(scored) do
      lines[#lines + 1] = string.format("  %-12s %7d words  %s tells/1k  repeats %5.1f%%  slope %s%s", g.name, g.s.words,
        f2(g.s.per_1k), g.s.repeat_mean * 100, f2(g.s.slope), g.s.degrading and "  DEGRADING" or "")
    end
    table.sort(scored, function(x, y) return x.s.per_1k < y.s.per_1k or (x.s.per_1k == y.s.per_1k and x.name < y.name) end)
    lines[#lines + 1] = "  fewest tells: " .. scored[1].name
    out[#out + 1] = table.concat(lines, "\n")
    return table.concat(out, "\n\n")
  end
  local texts, e
  if a.paths and a.paths ~= "" then texts, e = files_of(b, a.paths)
  elseif b then texts = chapters_of(b)
  else e = "no book here, and no paths= to score" end
  if not texts then
    if suite == "all" and not b and not a.paths then return table.concat(out, "\n\n") end
    return E(e)
  end
  if #texts == 0 then out[#out + 1] = "(no chapters to score)"; return table.concat(out, "\n\n") end
  local s = M.score_series(texts, b)
  if suite == "all" or suite == "slop" then out[#out + 1] = table.concat(report_series("slop", s, true), "\n") end
  if suite == "all" or suite == "degrade" then out[#out + 1] = M.report_degrade(s) end
  return table.concat(out, "\n\n")
end

M.ACTIONS = { bench = { run = bench_run } }
M.DEFAULT = { bench = "run" }
M.DESCRIPTION = "bench run [suite=detect|prose|slop|degrade|all|judge|consistency|canon] [paths=a.md,b.md] [compare=\"beat=a.md;para=b.md\"] "
  .. "[model=] (the story bench: detector recall on injected contradictions in a fixed fixture, the same written as "
  .. "prose and read back by extraction (an oracle reader, or model= to measure a model's reading), slop tells per 1k "
  .. "words, chapter-over-chapter degradation and shrinkage -- deterministic, no model call -- and judge: a model's "
  .. "score on a fixed rubric, only when asked -- and consistency prompts=<file.jsonl> [judge_model=] [max_calls=20] "
  .. "[limit=] [name=]: a model writes a story per prompt and a judge counts consistency errors by type, with quotes, per "
  .. "1k words; two calls a prompt, the same command resumes; only when asked -- and canon: what a model's canon check of "
  .. "new prose finds and wrongly stops on fixed passages, a call each; only when asked)."
M.PROPS = {
  suite = { type = "string", description = "bench run: detect|prose|slop|degrade|all|judge|consistency|canon" },
  prompts = { type = "string", description = "bench run suite=consistency: the prompt-set file (JSON lines of {id, prompt})" },
  judge_model = { type = "string", description = "bench run suite=consistency: the model that judges (default: the writer)" },
  max_calls = { type = "integer", description = "bench run suite=consistency: model calls this run may make (default 20)" },
  compare = { type = "string", description = "bench run: named groups of files, name=a.md,b.md;name2=c.md" },
}

return M
