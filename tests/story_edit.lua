-- story_edit.lua -- milestone M5 of the story model (BSTORY-2): paragraph
-- anchors that survive edits, edit and lengthen as span operations with the
-- model's constraints (keep the span's events, no hindsight, the book's rules),
-- auto-rejection with a capped critique loop, the author's apply, and the
-- deterministic plot-hole detectors with remedies queued as proposals.
for _, t in ipairs{ "st_entity", "st_alias", "st_event", "st_delta", "st_fact", "st_knows", "st_promise",
                    "st_exemption", "st_proposal", "st_change", "st_seq", "st_fts",
                    "st_dimension", "st_ledger", "st_assumption", "st_rule",
                    "sty_books", "sty_files", "sty_fts", "sty_chapters", "sty_entities", "sty_mentions", "sty_payoffs" } do
  bog.db:run("DROP TABLE IF EXISTS " .. t)
end
local sc, sb, sd = require("story.core"), require("story.book"), require("story.draft")
local passed, failed = 0, 0
local function ok(c, n) if c then passed = passed + 1 else failed = failed + 1; io.write("FAIL: ", n, "\n") end end
local function has(s, needle, n) ok(type(s) == "string" and s:find(needle, 1, true) ~= nil, n .. " -- got: " .. tostring(s)) end
local function hasnt(s, needle, n) ok(type(s) == "string" and s:find(needle, 1, true) == nil, n .. " -- got: " .. tostring(s)) end
local function iserr(s, n) ok(type(s) == "string" and s:find("^Error:") ~= nil, n .. " -- got: " .. tostring(s)) end
local function fresh_dir(tag)
  local base = os.getenv("HOME") .. "/ste-" .. tag .. "-" .. tostring(os.time())
  local d, i = base, 0
  while sys.stat(d) do i = i + 1; d = base .. "-" .. i end
  sys.mkdir_p(d)
  return d
end
local function put(path, text)
  sys.mkdir_p(path:match("^(.*)/[^/]+$"))
  local f = assert(io.open(path, "wb")); f:write(text); f:close()
end

local B = fresh_dir("book")
put(B .. "/.boggart/story.json", [[{"title":"Edits","manuscript":{"glob":["chapters/*.md"],"number":"^(%d+)","prefer":[""],"done":[""]}}]])
local CH = "# One\n\nThe corridor smelled of rust and old rain.\n\n"
  .. "Vera took the brass key from the hook and put it in her coat.\n\n"
  .. "Moth watched her go, humming.\n\n"
  .. "Nobody spoke of the door.\n"
put(B .. "/chapters/01.md", CH)
put(B .. "/.boggart/plans/ch01.md", "---\nchapter: 1\npov: vera\ntarget: chapters/01.md\n---\n"
  .. "- Vera takes the key.\n  - [x] The corridor.\n  - [x] She takes the key.\n- Moth watches.\n  - [x] Moth hums.\n")
local function A(a) a.book = B; a._author = true; return sc.call(a) end
local function Mdl(a) a.book = B; return sc.tool.run(a) end
local function ch() return sb.read(B .. "/chapters/01.md") end

A{ noun = "entity", action = "add", kind = "character", name = "Vera" }
A{ noun = "entity", action = "add", kind = "character", name = "Moth" }
A{ noun = "entity", action = "add", kind = "item", name = "Brass Key", aliases = "the key" }
has(A{ noun = "event", action = "add", t = 1, summary = "Vera takes the brass key", deltas = "vera acquires brass-key" },
  "E1", "the event the span must keep")
has(A{ noun = "fact", action = "add", body = "The brass key opens the red door.", subject = "brass-key", visibility = "secret" },
  "F1", "a secret Vera does not know yet")

-- the model: a queue of replies for rewrites, and an answer for event checks
-- (CANON answers the canon check of new prose; LOGPROBS is what the wire
-- returned with a rewrite)
local REWRITES, CHECK = {}, nil
local CANON, LOGPROBS = function() return "NO" end, nil
local prompts, canon_asked, calls = {}, {}, {}
local real_model = sd.model_impl
sd.model_impl = function(system, user, opts)
  calls[#calls + 1] = { system = system, user = user, opts = opts }
  if user:find("## Canon check", 1, true) then
    canon_asked[#canon_asked + 1] = user
    return CANON(user), "end_turn"
  end
  prompts[#prompts + 1] = user
  if user:find("## Event check", 1, true) then return CHECK(user), "end_turn" end
  local text = table.remove(REWRITES, 1) or ""
  return text, "end_turn", LOGPROBS and LOGPROBS(text)
end
local function quote_check(q) return function() return 'YES: "' .. q .. '"' end end

-- ---- anchors ---------------------------------------------------------------------------------------------
local l1 = A{ noun = "anchor", action = "list", n = 1 }
has(l1, "chapters/01.md: 4 paragraph(s)", "four paragraphs, the heading is not one")
has(l1, "A2    l.5    Vera took the brass key", "anchors in order with their line")
has(A{ noun = "anchor", action = "link", id = "a2", event = "e1" }, "E1 happens at A2", "an event is linked to its paragraph")
iserr(A{ noun = "anchor", action = "link", id = "A9", event = "E1" }, "an unknown anchor is refused")
iserr(A{ noun = "anchor", action = "link", id = "A2", event = "E9" }, "an unknown event is refused")
iserr(Mdl{ noun = "anchor", action = "unlink", id = "A2", event = "E1" }, "the model cannot loosen a constraint")
-- a hand edit in place keeps the paragraph's anchor
put(B .. "/chapters/01.md", (CH:gsub("humming%.", "humming a tune.")))
local l2 = A{ noun = "anchor", action = "list", n = 1 }
has(l2, "A3    l.7    Moth watched her go, humming a tune.", "a paragraph changed by hand keeps its anchor")
has(l2, "[E1]", "and the list shows the link")

-- ---- edit run: constraints and rejection ----------------------------------------------------------------
iserr(A{ noun = "edit", action = "run", op = "polish", n = 1, span = "A2" }, "an unknown op is an error")
iserr(A{ noun = "edit", action = "run", op = "expand", n = 1, span = "12-30" }, "span= is anchors, not lines")
iserr(A{ noun = "edit", action = "run", op = "fix", n = 1, span = "A2" }, "fix needs a finding")

-- an expansion that drops Vera taking the key is rejected, three times, and nothing changes
REWRITES = { "The corridor was long and the hook was empty, and the rain kept on outside for an hour.",
             "Somebody took something from somewhere, and the rain kept on outside for a long while after.",
             "The hook swung on its nail, and the rain kept on outside for a long, long while." }
CHECK = quote_check("hook")
local r1 = Mdl{ noun = "edit", action = "run", op = "expand", n = 1, span = "A2" }
has(r1, "try 1 rejected: drops event E1 (Vera takes the brass key): Vera is no longer on the page", "a dropped event is caught")
has(r1, "ED1 REJECTED after 3 tries; the original is kept.", "the critique loop is capped at three")
has(prompts[2] or "", "## Your last attempt was rejected", "the second try carries the critique")
has(prompts[1] or "", "Keep on the page: E1 Vera takes the brass key", "the constraint is in the brief")
has(prompts[1] or "", "Vera does NOT yet know (t=1): The brass key opens the red door.", "and the POV's ignorance")
ok(ch():find("humming a tune.", 1, true) and ch():find("Vera took the brass key", 1, true), "a rejected edit changes nothing")
iserr(A{ noun = "edit", action = "apply", id = "ED1" }, "a rejected edit cannot be applied")

-- the model's re-reading says the event is gone: rejected even though the names survive
REWRITES = { "Vera looked at the brass key on its hook for a long, long time and then she left it there.",
             "Vera looked at the brass key on its hook for a long, long time and then she left it there.",
             "Vera looked at the brass key on its hook for a long, long time and then she left it there." }
CHECK = function() return "NO: she leaves the key on the hook" end
has(Mdl{ noun = "edit", action = "run", op = "expand", n = 1, span = "A2" }, "the re-reading says NO", "the model check rejects it")
-- a quote that is not in the text is not evidence
REWRITES = { "Vera took the brass key from the hook, weighed it, and put it deep in her coat pocket.",
             "Vera took the brass key from the hook, weighed it, and put it deep in her coat pocket.",
             "Vera took the brass key from the hook, weighed it, and put it deep in her coat pocket." }
CHECK = quote_check("she pocketed the key")
has(Mdl{ noun = "edit", action = "run", op = "expand", n = 1, span = "A2" }, "evidence is not in the text", "an invented quote fails")

-- hindsight: Vera may not know what the key opens at t=1
REWRITES = { "Nobody spoke of the door, though Vera knew the brass key opens the red door.",
             "Nobody spoke of the door, though Vera knew the brass key opens the red door.",
             "Nobody spoke of the door, though Vera knew the brass key opens the red door." }
has(A{ noun = "edit", action = "run", op = "voice", n = 1, span = "A4", as_of = 1 }, "hindsight: Vera does not know F1 yet",
  "a secret the POV does not hold yet is refused")
-- tighten must not lengthen; the book's error rules hold
REWRITES = { "Nobody at all, not one of them, ever spoke a single word of the door.", "Nobody spoke of the portal.",
             "Nobody spoke of the portal." }
A{ noun = "rule", action = "add", body = "No portals in this book.", test = "forbid portal", severity = "error" }
local r5 = A{ noun = "edit", action = "run", op = "tighten", n = 1, span = "A4" }
has(r5, "tighten must not lengthen the span", "tighten that adds words is rejected")
has(r5, "breaks rule R1", "a forbidden word is rejected")

-- ---- a good expansion: pending, then the author applies it ------------------------------------------------
-- one paragraph in, two back: A2 keeps its id and the second gets a new one
REWRITES = { "Vera lifted the brass key from its hook, felt the cold weight of it, and slid it into the deep pocket "
  .. "of her coat.\n\nShe did not look back at the hook." }
CHECK = quote_check("Vera lifted the brass key from its hook")
local g = Mdl{ noun = "edit", action = "run", op = "expand", n = 1, span = "A2" }
has(g, "@@ expand chapters/01.md A2", "the diff names the op and the span")
has(g, "- Vera took the brass key from the hook and put it in her coat.", "before")
has(g, "+ She did not look back at the hook.", "after")
has(g, "Pending as ED6", "kept pending")
ok(ch():find("Vera took the brass key", 1, true) ~= nil, "running an edit does not touch the manuscript")
iserr(Mdl{ noun = "edit", action = "apply", id = "ED6" }, "the model cannot apply an edit")
has(A{ noun = "edit", action = "apply", id = "ed6" }, "ED6 (expand): applied to chapters/01.md; anchors A2,A5", "applied")
has(ch(), "rust and old rain.\n\nVera lifted the brass key from its hook", "the span is replaced in place")
has(ch(), "She did not look back at the hook.\n\nMoth watched her go, humming a tune.", "the rest is untouched")
local l3 = A{ noun = "anchor", action = "list", n = 1 }
has(l3, "A1    l.3    The corridor", "A1 is unchanged")
has(l3, "A2    l.5    Vera lifted the brass key", "the replaced paragraph keeps A2 and its link")
has(l3, "[E1]", "the event link survives the edit")
has(l3, "A5    l.7    She did not look back", "the added paragraph gets a new anchor")
has(l3, "A3    l.9    Moth watched", "A3 keeps its id after the span grew")
has(l3, "A4    l.11   Nobody spoke", "A4 too")
iserr(A{ noun = "edit", action = "apply", id = "ED6" }, "an edit applies once")

-- a pending edit whose span changed by hand is stale
REWRITES = { "Moth watched her go, humming a tune, and he did not stop humming it until the stairs took her." }
local st = Mdl{ noun = "edit", action = "run", op = "expand", n = 1, span = "A3" }
has(st, "Pending as ED7", "a pending expand of A3")
put(B .. "/chapters/01.md", (ch():gsub("humming a tune%.", "humming a different tune.")))
has(A{ noun = "edit", action = "apply", id = "ED7" }, "the span changed since the run (A3)", "stale is refused")

-- ---- lengthen: planned, new paragraphs after the span, every anchor stable --------------------------------
local before_ids = {}
for id, line in (A{ noun = "anchor", action = "list", n = 1 }):gmatch("(A%d+)%s+l%.%d+%s+([^\n]+)") do before_ids[id] = line end
REWRITES = { "Moth stopped humming when her steps were gone.\n\nHe counted to nine, as he always did, and went up after her." }
CHECK = quote_check("x")
iserr(A{ noun = "edit", action = "run", op = "lengthen", n = 1, span = "A3" }, "lengthen needs a brief")
local ln = Mdl{ noun = "edit", action = "run", op = "lengthen", n = 1, span = "A3", beat = "2",
  brief = "Moth stops humming.\nMoth follows her up." }
has(ln, "@@ after A3: +2 paragraph(s)", "lengthen inserts after the span")
has(A{ noun = "edit", action = "apply", id = "ED8" }, "anchors A6,A7; plan beat 2 gained 2 line(s)", "applied, plan updated")
local l4 = A{ noun = "anchor", action = "list", n = 1 }
for id, line in pairs(before_ids) do
  local now = l4:match(id .. "%s+l%.%d+%s+([^\n]+)")
  ok(now == line, "lengthen keeps " .. id .. " on the same paragraph -- got " .. tostring(now))
end
has(l4, "A6", "the new paragraphs have anchors")
local order = {}
for id in l4:gmatch("\n(A%d+)") do order[#order + 1] = id end
ok(table.concat(order, ",") == "A1,A2,A5,A3,A6,A7,A4", "the new anchors sit right after A3 -- got " .. table.concat(order, ","))
has(ch(), "humming a different tune.\n\nMoth stopped humming when her steps were gone.\n\nHe counted to nine", "in the file")
has(sb.read(B .. "/.boggart/plans/ch01.md"), "  - [x] Moth stops humming.\n  - [x] Moth follows her up.", "the plan records them")
has(A{ noun = "edit", action = "log", n = 1 }, "ED8 lengthen chapters/01.md A3 -> A6,A7", "the log")

-- ---- redo of any anchored paragraph, not only the last step drafted (BSTORY-3) ----------------------------
-- the model's redo waits for the author, like any edit; the author's is applied at once
local mredo = Mdl{ noun = "draft", action = "redo", n = 1, span = "A4", text = "No one spoke of the door, not once." }
has(mredo, "Pending as ED9", "the model's redo of an earlier paragraph is a pending edit")
has(mredo, "- Nobody spoke of the door.", "with its diff")
has(ch(), "Nobody spoke of the door.", "and the manuscript is untouched")
iserr(Mdl{ noun = "edit", action = "discard", id = "ED9" }, "the model cannot discard an edit")
has(A{ noun = "edit", action = "discard", id = "ed9" }, "ED9: discarded", "the author discards it")
iserr(A{ noun = "edit", action = "apply", id = "ED9" }, "a discarded edit cannot be applied")
iserr(A{ noun = "edit", action = "discard", id = "ED6" }, "an applied edit cannot be discarded")
-- the same checks as an edit: a redo that drops the span's event is refused, even the author's
local rd = A{ noun = "draft", action = "redo", n = 1, span = "A2", text = "The hook was empty, and the rain kept on." }
has(rd, "refused: drops event E1", "a redo that loses the event on its paragraph is refused")
has(rd, "ED10 REJECTED; the original is kept. force=true writes it anyway.", "the author may force it")
has(ch(), "Vera lifted the brass key from its hook", "nothing changed")
has(Mdl{ noun = "draft", action = "redo", n = 1, span = "A4", text = "Nobody spoke of the portal." }, "refused: breaks rule R1",
  "the book's rules hold for a redo")
-- the author rewrites the chapter's FIRST paragraph, long after it was drafted
local ra = A{ noun = "draft", action = "redo", n = 1, span = "A1", text = "The corridor smelled of rust, rain and lamp oil." }
has(ra, "applied to chapters/01.md; anchors A1", "the author's redo of A1 is applied at once, keeping A1")
has(ch(), "# One\n\nThe corridor smelled of rust, rain and lamp oil.\n\nVera lifted the brass key", "in place in the file")
local l5 = A{ noun = "anchor", action = "list", n = 1 }
has(l5, "A1    l.3    The corridor smelled of rust, rain and lamp oil.", "A1 is on the rewritten paragraph")
has(l5, "A2    l.5    Vera lifted the brass key", "A2 has not moved")
has(l5, "[E1]", "and keeps its event")
has(sb.read(B .. "/" .. sd.PREFS) or "", "lamp oil", "the author's redo is kept as a preference")
iserr(A{ noun = "draft", action = "redo", n = 1, span = "A99", text = "x" }, "an unknown anchor is refused")
iserr(A{ noun = "draft", action = "redo", n = 1, span = "A1", text = "  " }, "empty text is refused")
local el = A{ noun = "edit", action = "list" }
has(el, "ED9   discarded redo", "the list shows the discard")
has(el, "ED12  applied   redo", "and the applied redo")

-- ---- detectors -----------------------------------------------------------------------------------------------
has(A{ noun = "detect" }, "No findings.", "a consistent model has no findings")
A{ noun = "event", action = "add", t = 2, pos = 2, summary = "Moth grabs the key", deltas = "moth acquires brass-key" }
A{ noun = "event", action = "add", t = 3, pos = 3, summary = "Vera drops the lamp TBD", deltas = "vera loses brass-key" }
A{ noun = "event", action = "add", t = 4, pos = 4, summary = "Moth dies", deltas = "end moth" }
A{ noun = "event", action = "add", t = 5, pos = 5, summary = "Moth walks", deltas = "moth status=walking" }
A{ noun = "fact", action = "add", body = "The door is sealed.", valid_from = 6 }
A{ noun = "knows", action = "add", holder = "vera", fact = "F2", t = 2 }
A{ noun = "fact", action = "add", body = "Vera is the Guild's agent.", visibility = "secret", withhold_until = 10 }
A{ noun = "knows", action = "add", holder = "reader", fact = "F3", pos = 3 }
A{ noun = "knows", action = "add", holder = "moth", fact = "F1", t = 2 }
A{ noun = "fact", action = "retcon", id = "F1", body = "The brass key opens the iron door." }
A{ noun = "promise", action = "add", body = "Who sent the letter?", kind = "question", due_pos = 3 }
local d = A{ noun = "detect", action = "run" }
has(d, "two-holders:E2", "two holders of one key")
has(d, "lose-unheld:E3", "losing what you do not hold")
has(d, "after-end:E5:moth", "a dead man walking")
has(d, "knows-early:K1", "knowing before it is true")
has(d, "reader-early:K2", "the reader told too early")
has(d, "stale-knowledge:K3", "knowledge of a retconned fact")
has(d, "unpaid-promise:P1", "an unpaid promise")
has(d, "hygiene:E3", "a TBD in canon")
has(A{ noun = "detect", action = "run", kind = "after-end" }, "1 finding(s)", "kind= runs one detector")
iserr(A{ noun = "detect", action = "run", kind = "nonsense" }, "an unknown detector is an error")
-- remediation: a proposal, never a direct write, even for the author
local fx = A{ noun = "detect", action = "fix", key = "two-holders:E2" }
has(fx, "Proposed Q1: detector: vera loses brass-key", "the remedy is a proposal")
hasnt(A{ noun = "detect" }, "No findings", "nothing changed yet")
has(A{ noun = "proposal", action = "accept", ids = "Q1" }, "accepted", "the author accepts it")
hasnt(A{ noun = "detect" }, "two-holders:E2", "and the finding is gone")
has(A{ noun = "detect", action = "fix", key = "stale-knowledge:K3" }, "moth learns F4", "stale knowledge remedy")
A{ noun = "proposal", action = "accept", ids = "Q2" }
hasnt(A{ noun = "detect" }, "stale-knowledge:K3", "fixed")
has(A{ noun = "detect", action = "fix", key = "unpaid-promise:P1" }, "keep P1 open by design", "promise remedy")
A{ noun = "proposal", action = "accept", ids = "Q3" }
hasnt(A{ noun = "detect" }, "unpaid-promise:P1", "an exemption silences it")
iserr(A{ noun = "detect", action = "fix", key = "after-end:E5:moth" }, "a judgement call has no mechanical fix")
-- an anchor that held an event and was deleted by hand
put(B .. "/chapters/01.md", (ch():gsub("Vera lifted the brass key[^\n]*\n\n", "")))
A{ noun = "anchor", action = "list", n = 1 }
has(A{ noun = "detect", action = "run", kind = "orphan-link" }, "orphan-link:A2", "a link to a paragraph that is gone")

-- ---- detectors: Chekhov items and stalled threads (on the model) --------------------------------------------
A{ noun = "entity", action = "add", kind = "item", name = "Lamp" }
A{ noun = "entity", action = "add", kind = "place", name = "Dock" }
A{ noun = "event", action = "add", t = 6, pos = 6, summary = "Vera picks up a lamp", deltas = "vera acquires lamp" }
hasnt(A{ noun = "detect", action = "run", kind = "chekhov" }, "chekhov:lamp", "an item in the latest event is not yet forgotten")
A{ noun = "event", action = "add", t = 7, pos = 7, summary = "Vera goes to the dock", deltas = "move vera to dock" }
local ck = A{ noun = "detect", action = "run", kind = "chekhov" }
has(ck, "chekhov:lamp", "an item brought in once and never used again")
has(ck, "brought in at E", "anchored to the event that brought it in")
has(A{ noun = "detect", action = "fix", key = "chekhov:lamp" }, "Lamp is a planted gun", "the remedy plants it as a promise")
local qk = A{ noun = "proposal", action = "list" }:match("(Q%d+)[^\n]*planted gun")
has(A{ noun = "proposal", action = "accept", ids = qk }, "accepted", "the author accepts the planted gun")
hasnt(A{ noun = "detect", action = "run", kind = "chekhov" }, "chekhov:lamp", "a planted gun is not reported")
has(A{ noun = "thread", action = "add", title = "Who sent the letter", kind = "mystery", pos = 1 }, "T1", "a thread")
local sids = {}
for c = 2, 4 do
  sids[c] = A{ noun = "scene", action = "add", chapter = c, title = "S" .. c, pov = "vera", t = 10 + c }:match("scene added: (S%d+)")
end
local stl = A{ noun = "detect", action = "run", kind = "stalled-thread" }
has(stl, "stalled-thread:T1", "a thread no beat has advanced for three scenes")
has(stl, "has not moved for 3 scenes (no beat since it opened)", "and how long")
A{ noun = "beat", action = "add", scene = sids[3], text = "A second letter arrives.", threads = "T1" }
hasnt(A{ noun = "detect", action = "run", kind = "stalled-thread" }, "stalled-thread:T1", "a beat on the thread moves it again")

-- ---- detectors: arcs that plateau, and the middle of the book checked harder --------------------------------
-- scenes now run pos 2..4 (chapters 2-4); more chapters put the middle at 40-60% of the span
for c = 5, 12 do
  sids[c] = A{ noun = "scene", action = "add", chapter = c, title = "S" .. c, pov = "vera", t = 10 + c }:match("scene added: (S%d+)")
end
A{ noun = "thread", action = "close", id = "T1", pos = 12 }
has(A{ noun = "thread", action = "add", title = "Vera learns to trust", kind = "arc", owner = "vera", pos = 2 }, "T2", "an arc")
A{ noun = "beat", action = "add", scene = sids[2], text = "Vera trusts nobody.", threads = "T2:establishes" }
A{ noun = "beat", action = "add", scene = sids[3], text = "Vera keeps to herself.", threads = "T2" }
A{ noun = "beat", action = "add", scene = sids[4], text = "Vera keeps to herself again.", threads = "T2" }
hasnt(A{ noun = "detect", action = "run", kind = "arc-plateau" }, "arc-plateau:T2",
  "two flat beats at the start are not yet a plateau")
A{ noun = "beat", action = "add", scene = sids[5], text = "Vera still keeps to herself.", threads = "T2" }
local pl = A{ noun = "detect", action = "run", kind = "arc-plateau" }
has(pl, "arc-plateau:T2", "an arc whose last three beats change nothing")
has(pl, "(vera) has 3 beats in a row that change nothing", "naming whose arc and how long")
has(pl, "since B", "and the beat that last turned it")
has(pl, ":complicates", "the remedy is a turn on the arc")
A{ noun = "beat", action = "add", scene = sids[6], text = "Vera lets Moth hold the key.", threads = "T2:reverses" }
hasnt(A{ noun = "detect", action = "run", kind = "arc-plateau" }, "arc-plateau:T2", "a turn ends the plateau")
-- in the middle (pos 6.4..9.6 of 2..12) two flat beats are enough
A{ noun = "beat", action = "add", scene = sids[7], text = "Vera waits.", threads = "T2" }
A{ noun = "beat", action = "add", scene = sids[8], text = "Vera waits again.", threads = "T2" }
local pm = A{ noun = "detect", action = "run", kind = "arc-plateau" }
has(pm, "arc-plateau:T2", "two flat beats in the middle of the book are a plateau")
has(pm, "2 in the middle of the book", "and it says why it fired early")
A{ noun = "beat", action = "add", scene = sids[9], text = "Vera tells Moth the truth.", threads = "T2:reveals" }
-- a thread quiet for two scenes in a row is a stall only in the middle
has(A{ noun = "thread", action = "add", title = "The second letter", kind = "mystery", pos = 9 }, "T3", "a thread late in the book")
A{ noun = "beat", action = "add", scene = sids[9], text = "A letter comes.", threads = "T3" }
A{ noun = "beat", action = "add", scene = sids[12], text = "Another letter comes.", threads = "T3" }
hasnt(A{ noun = "detect", action = "run", kind = "stalled-thread" }, "stalled-thread:T3",
  "two quiet scenes late in the book are not a stall")
has(A{ noun = "thread", action = "add", title = "The dock strike", kind = "subplot", pos = 5 }, "T4", "a thread in the middle")
A{ noun = "beat", action = "add", scene = sids[5], text = "The dockers grumble.", threads = "T4" }
A{ noun = "beat", action = "add", scene = sids[6], text = "The dockers walk out.", threads = "T4" }
A{ noun = "beat", action = "add", scene = sids[9], text = "The strike breaks.", threads = "T4" }
A{ noun = "beat", action = "add", scene = sids[12], text = "The dockers remember.", threads = "T4" }
local sg = A{ noun = "detect", action = "run", kind = "stalled-thread" }
has(sg, "stalled-thread:T4", "two quiet scenes in the middle are a stall, even though the thread comes back")
has(sg, "goes quiet for 2 scenes, from B", "naming the gap between its beats")
has(sg, "2 of them in the middle of the book", "and why two were enough")

-- ---- detectors: the prose (clichés, the book's repeated phrases, exposition) ------------------------------------
put(B .. "/chapters/02.md", "# Two\n\n"
  .. "The dead of night came down over the dock. She counted the crates by the gate.\n\n"
  .. "Moth said nothing. She counted the crates by the gate again.\n\n"
  .. "\u{201C}Time stood still,\u{201D} she said, and laughed. Later she counted the crates by the gate a third time.\n\n"
  .. "Vera had grown up on the dock. Her mother had worked the cranes, and her father had kept the ledgers "
  .. "until the Guild had taken them. She had learned to count before she could read, and she had never "
  .. "stopped counting since the night the ledgers burned.\n\n"
  .. "\"As you know, the Guild owns the dock,\" Vera said.\n")
local pr = A{ noun = "detect", action = "run", kind = "cliche,repeated-phrase,exposition" }
has(pr, "cliche:A", "a cliché in the narration")
has(pr, "\"dead of night\"", "naming the phrase")
hasnt(pr, "time-stood-still", "a cliché inside dialogue is the character's, not flagged")
has(pr, "repeated-phrase:she-counted-the-crates", "the book's own repeated run, mined across paragraphs")
local _, nrep = pr:gsub("repeated%-phrase:", "")
ok(nrep == 1, "overlapping runs over the same paragraphs are one finding -- got " .. nrep)
has(pr, "past-perfect verbs in", "a backstory dump in the past perfect")
has(pr, "\"as you know\"", "and the as-you-know speech")
local ck2 = pr:match("(cliche:A%d+:dead%-of%-night)")
A{ noun = "exemption", action = "add", target = ck2, reason = "the narrator's phrase, on purpose" }
hasnt(A{ noun = "detect", action = "run", kind = "cliche" }, "dead-of-night", "an exemption on the key silences a prose finding")

-- ---- the canon check: new prose against the facts about whoever it names --------------------------------
do
  A{ noun = "entity", action = "add", kind = "character", name = "Tomas" }
  local function fact(a) a.noun, a.action = "fact", "add"; return assert(A(a):match("fact added: (F%d+)")) end
  local HAND = fact{ body = "Tomas has one hand.", subject = "tomas" }
  local CLAIM = fact{ body = "Tomas claims he was a king.", subject = "tomas", modality = "claimed", holder = "tomas" }
  put(B .. "/chapters/02.md", "# Two\n\nTomas opened the crate.\n\nThe lamps were lit.\n\nTomas clapped both hands.\n")
  has(A{ noun = "anchor", action = "list", n = 2 }, "Tomas opened the crate.", "a second chapter")
  local ids = {}
  for id in A{ noun = "anchor", action = "list", n = 2 }:gmatch("\n(A%d+)") do ids[#ids + 1] = id end

  local function run_edit(span, extra)
    canon_asked, prompts, calls = {}, {}, {}
    local a = { noun = "edit", action = "run", op = "expand", n = 2, span = span }
    for k, v in pairs(extra or {}) do a[k] = v end
    return Mdl(a)
  end
  local BAD = "Tomas took the lid in both hands and opened the crate."
  local GOOD = "Tomas hooked the lid with his one hand and opened the crate."
  local function canon(u)
    if u:find("in both hands", 1, true) then return 'CONTRADICTS ' .. HAND .. ': "in both hands"' end
    return "NO"
  end

  CANON = canon
  REWRITES = { BAD, GOOD }
  local r = run_edit(ids[1])
  has(r, 'try 1 rejected: contradicts canon ' .. HAND .. ' (Tomas has one hand.): "in both hands"', "prose that contradicts canon is rejected")
  has(prompts[2], "contradicts canon " .. HAND .. " (Tomas has one hand.)", "and the contradiction goes back as critique")
  has(r, "+ " .. GOOD, "the next try, which keeps canon, is kept")
  has(r, "canon: checked against 1 fact(s)", "the report says what was checked")
  has(canon_asked[1], HAND .. " (tomas): Tomas has one hand.", "the check carries the facts about whom the prose names")
  hasnt(canon_asked[1], "F1 ", "and no others")
  hasnt(canon_asked[1], CLAIM, "nor what a character only claims")
  ok(calls[2].system == require("story.extract").CHECK_SYSTEM and calls[1].system == sd.SYSTEM,
    "the check is a call of its own, with the checker's instructions")

  -- a contradiction it cannot quote from the new prose is a hunch, not a rejection
  CANON = function() return 'CONTRADICTS ' .. HAND .. ': "he waved with his left and his right"' end
  REWRITES = { GOOD }
  r = run_edit(ids[1])
  has(r, "Pending as", "an unproven contradiction does not reject")
  has(r, "named " .. HAND .. " without a quote from the new prose: not counted", "but the author is told")
  -- a check that fails is reported, never counted as a pass
  CANON = function() error("the server is away") end
  REWRITES = { GOOD }
  r = run_edit(ids[1])
  has(r, "Pending as", "a check that could not run does not lose the edit")
  has(r, "note: canon check did not run:", "and says so")
  has(A{ noun = "edit", action = "show", id = r:match("Pending as (ED%d+)") }, "note: canon check did not run:", "and so does the record")
  has(A{ noun = "edit", action = "list" }, "pending", "listed as pending")

  -- words the span already had are not this edit's doing ...
  CANON = function(u) return u:find("both hands", 1, true) and 'CONTRADICTS ' .. HAND .. ': "both hands"' or "NO" end
  REWRITES = { "Tomas clapped both hands, once, and then again, louder." }
  r = run_edit(ids[3])
  has(r, "Pending as", "a standing contradiction does not block an unrelated edit")
  has(r, 'the original already contradicts ' .. HAND .. ' ("both hands")', "it is pointed out")
  -- ... unless the edit was run to fix exactly that
  REWRITES = { "Tomas clapped both hands hard.", "Tomas slapped the crate with his palm." }
  r = run_edit(ids[3], { op = "fix", finding = 'A: "both hands" contradicts ' .. HAND .. ' (Tomas has one hand.)' })
  has(r, "try 1 rejected: contradicts canon " .. HAND .. "", "a fix that leaves its contradiction in is rejected")
  has(r, "+ Tomas slapped the crate", "and one that removes it passes")

  -- prose that names nobody canon knows costs no call
  CANON = canon
  REWRITES = { "The lamps were lit, all of them, down to the end of the hall." }
  r = run_edit(ids[2])
  ok(#canon_asked == 0, "no named entity with facts, no call")
  hasnt(r, "canon: checked", "and no claim to have checked")

  -- a fact true for part of the story only counts at a time inside it
  local cc, book = require("story.canoncheck"), sb.load(B).name
  A{ noun = "fact", action = "add", body = "Tomas wears a sling.", subject = "tomas", valid_from = 5, valid_to = 9 }
  local function n_facts(t) return #(cc.facts_for(book, "Tomas\u{2014}always Tomas", t)) end
  ok(n_facts(6) == 2 and n_facts(4) == 1 and n_facts(9) == 1, "facts are taken as of the story time")
  ok(n_facts(nil) == 1, "with no story time, only what is always true")

  -- ---- uncertain sentences are checked again, where the wire gives token log-probabilities ----
  local CRATES = fact{ body = "Crates in the hold are never nailed shut." }   -- about no one in particular
  local SURE, UNSURE = "Tomas opened the crate with his one hand.", "It had been nailed shut."
  -- one token a word, the second sentence at a low probability
  LOGPROBS = function(text)
    local out, cut = {}, text:find(UNSURE, 1, true) or #text + 1
    for at, w in text:gmatch("()(%s*%S+)") do out[#out + 1] = { token = w, logprob = at >= cut - 1 and -2.5 or -0.1 } end
    return out
  end
  CANON = function(u)
    if u:find("## Canon check: one sentence", 1, true) and u:find("nailed", 1, true) then
      return 'CONTRADICTS ' .. CRATES .. ': "had been nailed shut"'
    end
    return "NO"
  end
  REWRITES = { SURE .. " " .. UNSURE, SURE .. " It had only been latched." }
  r = run_edit(ids[1])
  has(r, "try 1 rejected: contradicts canon " .. CRATES .. "", "the second look at the uncertain sentence catches what the first missed")
  has(canon_asked[2], "The writer was unsure of this sentence:\n" .. UNSURE .. "\n", "it asks about that sentence alone")
  has(canon_asked[2], CRATES .. ": Crates in the hold are never nailed shut.", "with the facts its own words match")
  ok(#canon_asked == 3, "the sure sentence, and a sure draft, get one check only -- got " .. #canon_asked)
  has(r, "Pending as", "the corrected draft is kept")
  ok(calls[1].opts.logprobs == "auto" and calls[2].opts.logprobs == nil, "only the writing call asks for log-probabilities")
  run_edit(ids[1], { logprobs = false })
  ok(calls[1].opts.logprobs == nil, "logprobs=false never asks")

  -- without them the check is the one above and no more
  LOGPROBS = nil
  REWRITES = { SURE .. " " .. UNSURE }
  r = run_edit(ids[1])
  ok(#canon_asked == 1, "no log-probabilities, one check")
  has(r, "Pending as", "and today's behaviour")

  -- reading spans: tokens that do not spell the reply say nothing about it
  ok(#cc.uncertain("One. Two.", { { token = "Three.", logprob = -9 } }) == 0, "tokens of another text are ignored")
  local u = cc.uncertain("\u{201c}Go.\u{201d} She went.\nCaf\u{e9} noir.", {
    { token = "\u{201c}Go", logprob = -0.1 }, { token = ".\u{201d}", logprob = -9 }, { token = " She went", logprob = -3 },
    { token = ".", logprob = 0 }, { token = "\n", logprob = -9 }, { token = "Caf?", bytes = { 67, 97, 102, 195 }, logprob = -2 },
    { token = "?", bytes = { 169 }, logprob = -2 }, { token = " noir.", logprob = -2 }, { token = "<|end|>", logprob = 0 } })
  ok(#u == 2 and u[1].text == "She went." and u[2].text == "Caf\u{e9} noir.",
    "sentences are cut at closing quotes and line breaks, split characters joined, least certain first")
end

-- ---- the wire: token log-probabilities from a (stand-in) local OpenAI-compatible server ----------------
do
  local json = require("json")
  local dir = fresh_dir("wire")
  local log = dir .. "/requests.jsonl"
  put(dir .. "/script.json", json.encode{ routes = {
    { match = "PLAIN", top = { { "Yes", 0.9 } }, nologprobs = true },
    { match = "REFUSE", top = { { "Yes", 0.9 } }, refuse_logprobs = true },
  }, default = { top = { { "Yes", 0.25 }, { "No", 0.2 } } } })
  local function q(s) return "'" .. s .. "'" end
  local srv = assert(io.popen(string.format("python3 %s %s 30 %s", q(sys.cwd() .. "/tests/fixtures/http/logprobs_server.py"),
    q(log), q(dir .. "/script.json")), "r"))
  local port = assert(tonumber(srv:read("l")), "stand-in server started")
  local route = { model = "m-any", url = "http://127.0.0.1:" .. port, wire = "openai" }
  local function ask(user, lp) return real_model("s", user, { model = route, max_tokens = 5, logprobs = lp }) end
  local function sent()
    local out = {}
    for l in io.lines(log) do out[#out + 1] = json.decode(l).body.logprobs == true end
    return out
  end
  local text, _, lp = ask("hello", "auto")
  ok(text == "Yes" and lp and #lp == 1 and lp[1].token == "Yes" and math.abs(lp[1].logprob - math.log(0.25)) < 1e-6,
    "a local server is asked for log-probabilities and they come back with the text")
  text, _, lp = ask("PLAIN", "auto")
  ok(text == "Yes" and lp == nil, "a server that ignores the field gives the text alone")
  text, _, lp = ask("REFUSE", "auto")
  ok(text == "Yes" and lp == nil, "a server that refuses the field is asked again without it")
  text, _, lp = ask("hello")
  ok(text == "Yes" and lp == nil, "a caller that did not ask gets none, though the server sent them")
  local s = sent()
  ok(#s == 5 and s[1] and s[2] and s[3] and not s[4] and not s[5], "the field goes out only when asked for")
  -- the answer's size is not the request's limit: a model may think first
  local function room()
    local last
    for l in io.lines(log) do last = json.decode(l).body.max_tokens end
    return last
  end
  ok(room() > 5 + sd.THINK_TOKENS and room() < 5 + sd.THINK_TOKENS + 100, "the request leaves room to think (" .. tostring(room()) .. ")")
  local short = room()
  ask(("a long story "):rep(1000))
  ok(room() > short + 9000, "and more when there is more to read (" .. tostring(room()) .. ")")
  route.model = "m-900"
  assert(require("catalog").import_json(json.encode{ models = { ["m-900"] = { label = "m", max_output = 900 } } }, "import"))
  ask("hello")
  ok(room() == 900, "but asks for no more than the model can write (" .. tostring(room()) .. ")")
  os.execute("curl -s http://127.0.0.1:" .. port .. "/quit >/dev/null")
  srv:close()
end

io.write(string.format("story_edit: %d passed, %d failed\n", passed, failed))
if failed > 0 then os.exit(1) end
