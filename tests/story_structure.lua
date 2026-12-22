-- story/structure.lua (story model M3): scenes and beats whose planned deltas,
-- learning and payoffs are checked against the world as of that point while
-- they are still lines; the tiered, deterministic context a scene is drafted
-- from and the inspector that says why each item is there; and prose anchors
-- from written paragraphs back to plan lines and model beats.
-- ctest reuses HOME per suite: start from empty st_* tables.
for _, t in ipairs{ "st_entity", "st_alias", "st_event", "st_delta", "st_fact", "st_knows", "st_promise",
                    "st_exemption", "st_proposal", "st_change", "st_seq", "st_fts",
                    "st_dimension", "st_ledger", "st_assumption", "st_rule", "st_scene", "st_beat",
                    "st_thread", "st_beat_thread", "st_chapter", "st_line" } do
  bog.db:run("DROP TABLE IF EXISTS " .. t)
end
local sm, sc, st, sd = require("story.model"), require("story.core"), require("story.structure"), require("story.draft")
local sbk = require("story.book")
local passed, failed = 0, 0
local function ok(c, n) if c then passed = passed + 1 else failed = failed + 1; io.write("FAIL: ", n, "\n") end end
local function has(s, needle, n) ok(type(s) == "string" and s:find(needle, 1, true) ~= nil, n .. " -- got: " .. tostring(s)) end
local function hasnt(s, needle, n) ok(type(s) == "string" and s:find(needle, 1, true) == nil, n .. " -- got: " .. tostring(s)) end
local function iserr(s, n) ok(type(s) == "string" and s:find("^Error:") ~= nil, n .. " -- got: " .. tostring(s)) end

local base = os.getenv("HOME") .. "/sts-book-" .. tostring(os.time())
local B, i = base, 0
while sys.stat(B) do i = i + 1; B = base .. "-" .. i end
sys.mkdir_p(B .. "/.boggart")
local f = io.open(B .. "/.boggart/story.json", "w"); f:write('{"title":"Structure Test"}'); f:close()
local book = sbk.load(B).name

local function A(a) a.book = B; a._author = true; return sc.call(a) end
local function Mdl(a) a.book = B; return sc.tool.run(a) end

-- ---- the world the plan is checked against ------------------------------------------------------------
A{ noun = "entity", action = "add", kind = "character", name = "Vera Lind", aliases = "Vera" }
A{ noun = "entity", action = "add", kind = "character", name = "Moth" }
A{ noun = "entity", action = "add", kind = "character", name = "Guild Master" }
A{ noun = "entity", action = "add", kind = "place", name = "Titan Station", aliases = "the station" }
A{ noun = "entity", action = "add", kind = "place", name = "The Archive" }
A{ noun = "entity", action = "add", kind = "item", name = "Brass Key", aliases = "the key" }
A{ noun = "event", action = "add", t = 1, summary = "Arrivals",
   deltas = "move vera-lind to titan-station; move moth to archive; relate vera-lind guild-master trust -3" }
A{ noun = "event", action = "add", t = 2, summary = "Vera pockets the key", deltas = "vera-lind acquires brass-key" }
A{ noun = "fact", action = "add", body = "The brass key opens the red door.", subject = "brass-key", visibility = "secret" } -- F1
A{ noun = "fact", action = "add", body = "Vera is the Guild's agent.", subject = "vera-lind", visibility = "secret", withhold_until = 10 } -- F2
A{ noun = "fact", action = "add", body = "Moth hums when nervous.", subject = "moth" } -- F3
A{ noun = "fact", action = "add", body = "Moth owes the Guild a fortune.", subject = "moth", visibility = "secret" } -- F4
A{ noun = "fact", action = "add", body = "The red door is on the lowest level." } -- F5
A{ noun = "knows", action = "add", holder = "vera", fact = "F1", t = 2 }
A{ noun = "invariant", action = "add", body = "Close third person, past tense." }
A{ noun = "rule", action = "add", body = "No phones.", test = "forbid phone" }

-- ---- scenes --------------------------------------------------------------------------------------------
local s1 = A{ noun = "scene", action = "add", chapter = 1, title = "The Red Door", summary = "Vera shows Moth the red door.",
              pov = "vera", place = "titan-station", cast = "moth", t = 3 }
has(s1, "scene added: S1", "a scene is added")
has(s1, "moth is at archive at t=3, not titan-station", "a cast member the plan has elsewhere is a warning")
iserr(A{ noun = "scene", action = "add", title = "x", pov = "vera" }, "a scene needs chapter=")
iserr(A{ noun = "scene", action = "add", chapter = 1, pov = "Nobody" }, "an unknown POV is refused")
has(A{ noun = "scene", action = "add", chapter = 1, pov = "titan-station" }, "is a place, not a character", "the POV must be a character")
local sr = st.scene(book, "S1")
ok(sr.pos == 1 and sr.t == 3 and st.cast_of(sr)[1] == "moth", "pos defaults from the chapter; t and cast stored")

-- ---- beats: planned deltas checked against the planned world ---------------------------------------------
has(A{ noun = "beat", action = "add", scene = "S1", text = "Moth arrives at the station.", deltas = "move moth to the station" },
  "beat added: B1 [planned E3]", "a beat plans a delta")
local took = A{ noun = "beat", action = "add", scene = "S1", text = "Moth takes the key.", deltas = "moth acquires the key" }
iserr(took, "taking an item someone else holds is refused at plan time")
has(took, "moth cannot acquire brass-key at t=3: vera-lind holds it", "with the reason")
hasnt(A{ noun = "scene", action = "get", id = "S1" }, "Moth takes the key", "a refused beat writes nothing")
has(A{ noun = "beat", action = "add", scene = "S1", text = "Vera hands Moth the key.", kind = "decision",
       deltas = "vera loses the key; moth acquires the key", promise = "Who sent the key?" },
  "beat added: B2", "a hand-over in one beat replays in order")
ok(sm.holder(book, "brass-key", 9) == "vera-lind", "canon is untouched by the plan")
ok(sm.holder(book, "brass-key", 9, { planned = true }) == "moth", "the planned world has moved the key")
iserr(A{ noun = "beat", action = "add", scene = "S1", text = "Vera takes it back.", deltas = "vera loses the key" },
  "losing an item already handed over is refused")
-- planned learning against knowledge
has(A{ noun = "beat", action = "add", scene = "S1", text = "Vera tells Moth what the key opens.", learns = "moth learns F1 from vera" },
  "planned K2", "telling a fact the teller knows is planned")
local leak = A{ noun = "beat", action = "add", scene = "S1", text = "Vera confides in Moth.", learns = "moth learns F2 from vera" }
iserr(leak, "telling a fact the teller does not know is refused")
has(leak, "vera-lind cannot tell moth F2 at t=3: vera-lind does not know it yet", "with the reason")
ok(#sm.known(book, "moth", 9) == 0 and #sm.known(book, "moth", 9, { planned = true }) == 1, "planned learning is not canon knowledge")
-- the rules apply to a plan's words too
local ph = A{ noun = "beat", action = "add", scene = "S1", text = "Her phone rings." }
iserr(ph, "a beat that breaks an error rule is refused")
has(ph, "rule R2", "and names the rule")
has(A{ noun = "beat", action = "add", scene = "S1", text = "Moth falls from the gantry.", kind = "climax", deltas = "end moth" },
  "B4", "a death is planned")

-- a later scene sees what the earlier one planned
local s2 = A{ noun = "scene", action = "add", chapter = 2, title = "After", pov = "vera", cast = "moth", t = 4 }
iserr(s2, "a character the plan has killed cannot be in a later scene")
has(s2, "moth has ended (at t=3)", "with the reason")
has(A{ noun = "scene", action = "add", chapter = 2, title = "Alone", pov = "vera", place = "archive", t = 4 }, "S2", "scene 2")
local walk = A{ noun = "beat", action = "add", scene = "S2", text = "Moth walks in.", deltas = "move moth to archive" }
has(walk, "'move moth archive': moth has ended (at t=3) before this scene at t=4", "a dead man walking is refused")
has(A{ noun = "beat", action = "add", scene = "S2", text = "Moth's ghost walks in.", deltas = "move moth to archive", force = true },
  "forced past: 'move moth archive'", "force=true lets a deliberate break through, and says so")
-- one person, two places at once
local twice = A{ noun = "scene", action = "add", chapter = 2, title = "Meanwhile", pov = "vera", place = "titan-station", t = 4 }
iserr(twice, "one person in two places at the same story time is refused")
has(twice, "vera-lind is already in S2 at archive at t=4", "naming the other scene")
-- a payoff before its setup
has(A{ noun = "promise", action = "list" }, "P1 [promise] Who sent the key?", "a beat's promise is registered")
has(A{ noun = "scene", action = "add", chapter = 0, title = "Prologue", pov = "vera", t = 0.5 }, "S3", "an earlier scene")
local early = A{ noun = "beat", action = "add", scene = "S3", text = "The sender is revealed.", pays = "P1" }
iserr(early, "paying a promise in a scene before its setup is refused")
has(early, "P1 is set up in B2 (pos 1), after this scene (pos 0)", "with the reason")
has(A{ noun = "beat", action = "add", scene = "S2", text = "Vera finds the sender's letter.", kind = "revelation", pays = "P1" },
  "B6", "paying it later is fine")

-- the model proposes structure; a plan-time contradiction is refused before it queues
iserr(Mdl{ noun = "beat", action = "add", scene = "S2", text = "Moth hums.", deltas = "moth status=calm" },
  "the model's contradictory beat is refused, not proposed")
local prop = Mdl{ noun = "beat", action = "add", scene = "S2", text = "Vera reads the letter twice." }
has(prop, "Proposed Q", "the model's beat is a proposal")
hasnt(A{ noun = "scene", action = "get", id = "S2" }, "reads the letter", "not in the plan until accepted")
has(A{ noun = "proposal", action = "accept", all = true }, "accepted -> B7", "the author accepts it")

-- ---- the context inspector --------------------------------------------------------------------------------
local ins = A{ noun = "context", action = "show", scene = "S1", beat = "B2" }
has(ins, "Context for S1 \"The Red Door\" -- chapter 1, pos 1, t 3, POV vera-lind, at titan-station", "inspector header")
has(ins, "tier 1 always", "tiers are listed")
has(ins, "invariant R1 -- always: an invariant", "tier 1: invariants, with the reason")
has(ins, "planned E4 -- planned in B2: cover it, invent no other change", "tier 2: the beat's planned delta")
has(ins, "promise P1 -- set up in B2", "tier 2: the promise this scene sets up")
has(ins, "state vera-lind -- the POV character", "tier 3: the POV's state")
has(ins, "fact F3 -- about moth", "tier 3: facts about the cast")
has(ins, "unknown to vera-lind -- leak guard", "tier 3: the POV's leak guard")
has(ins, "fact F2 -- about vera-lind", "a withheld twist is listed")
has(ins, "(withheld until pos 10)", "as withheld")
has(ins, "state brass-key -- named as 'the key'", "tier 4: an entity named by alias in a beat")
has(ins, "entity guild-master -- related to vera-lind", "tier 5: one hop of relations")
has(ins, "fact F5 -- matched the scene's words", "tier 6: BM25 retrieval")
local txt = A{ noun = "context", action = "show", scene = "S1", beat = "B2", text = true }
has(txt, "THIS B2 [decision] Vera hands Moth the key.", "the drafter sees the beat being written")
has(txt, "vera-lind (Vera Lind, character): at titan-station; holds brass-key", "state as the scene opens")
has(txt, "- F4 Moth owes the Guild a fortune.", "the secret the POV has not learned is in the guard")
hasnt(txt, "Guild's agent", "the withheld twist is never shown")
local secret_lines = 0
for _ in txt:gmatch("Moth owes the Guild") do secret_lines = secret_lines + 1 end
ok(secret_lines == 1, "an unknown secret appears only in the leak guard, not as a plain fact")
local again = A{ noun = "context", action = "show", scene = "S1", beat = "B2", text = true }
ok(again == txt, "selection is deterministic")
local ctx2 = st.context(book, "S2")
local first = st.context_text(ctx2):match("^[^\n]*")
ok(first == "- Close third person, past tense.", "the stable tier comes first in every scene's text (cache-friendly)")
local tight = A{ noun = "context", action = "show", scene = "S1", budget = 60 }
has(tight, "DROPPED", "an item over its tier's budget is dropped")
has(tight, "over the tier's 60-char budget", "and the inspector says why")
iserr(A{ noun = "context", action = "show", scene = "S99" }, "an unknown scene")

-- ---- plan from the model, beat-level drafting, prose anchors ---------------------------------------------------
has(A{ noun = "scene", action = "plan", chapter = 1 }, "Wrote .boggart/plans/ch01.md: 4 beats from 1 scene", "the plan file from the model")
local p = sd.load_plan(sbk.load(B), 1)
ok(p.beats[1].ref == "B1" and p.beats[2].ref == "B2" and p.beats[2].text == "Vera hands Moth the key.", "plan beats carry their model ids")
ok(sd.render(p):find("- Vera hands Moth the key. [B2]", 1, true) ~= nil, "and render them back")
has(A{ noun = "scene", action = "plan", chapter = 1 }, "Updated .boggart/plans/ch01.md: 0 beats", "re-planning adds nothing twice")
A{ noun = "plan", action = "expand", n = 1, id = "1", lines = "Moth climbs the last ladder.\nThe station hums around him." }
local packet = A{ noun = "draft", action = "next", n = 1 }
has(packet, "## This scene, from the story model", "the packet carries the scene's selected context")
has(packet, "NOW  1. Moth arrives at the station. (model beat B1)", "with the beat being written marked")
has(packet, "1 [beat] Moth arrives at the station.", "among the scene's beats")
has(packet, "does NOT yet know", "and the POV's leak guard")
hasnt(packet, "Guild's agent", "never the withheld twist")
local w1 = A{ noun = "draft", action = "write", n = 1, text = "Moth climbed the last ladder, hand over hand.\n\nThe station hummed around him like a held breath." }
has(w1, "Wrote 1 to chapters/01.md: 17 words; chapter 0 -> 17 words", "anchors are not counted as words")
local chap = sbk.read(B .. "/chapters/01.md")
has(chap, "hand over hand. <!-- l:1.1 B1 -->", "each paragraph is anchored to its plan line and model beat")
has(chap, "held breath. <!-- l:1.2 B1 -->", "the second paragraph to the second line")
hasnt(A{ noun = "chapter", action = "get", n = 1 }, "<!--", "reading the chapter does not show the anchors")
local lg = A{ noun = "line", action = "get", n = 1, id = "1.2" }
has(lg, "line 1.2: The station hums around him.", "line get: the plan line")
has(lg, "The station hummed around him like a held breath.", "and the paragraph written from it")
hasnt(lg, "<!--", "without the anchor")
has(lg, "model beat B1 (scene S1): Moth arrives at the station.", "and the model beat behind it")
has(A{ noun = "line", action = "list", n = 1 }, "1.1    B1    Moth climbed the last ladder", "line list")
-- a beat whose prose does not come back one paragraph per line is anchored to the beat
A{ noun = "plan", action = "expand", n = 1, id = "2", lines = "Vera holds out the key.\nMoth takes it." }
A{ noun = "draft", action = "write", n = 1, text = "Vera held out the key.\n\nHe looked at it.\n\nThen he took it." }
chap = sbk.read(B .. "/chapters/01.md")
has(chap, "Then he took it. <!-- l:2 B2 -->", "a mismatched count anchors to the beat, not a guessed line")
has(A{ noun = "line", action = "get", n = 1, id = "2" }, "He looked at it.", "line get by beat finds all its paragraphs")
-- redo keeps the anchors of what it replaces
A{ noun = "draft", action = "redo", n = 1, text = "Vera offered the key.\n\nHe waited.\n\nHe took it." }
chap = sbk.read(B .. "/chapters/01.md")
has(chap, "He took it. <!-- l:2 B2 -->", "redo re-anchors the new prose")
hasnt(chap, "Then he took it.", "and the old prose is gone")
ok(sbk.word_count(chap) == sbk.word_count(sbk.strip_anchors(chap)), "word_count ignores anchors")

-- ---- st_line: the plan's paragraph lines as model rows -----------------------------------------------------
local L1 = st.lines(book, 1)
ok(#L1 == 4, "every plan line of chapter 1 is a row -- got " .. #L1)
ok(L1[1].id == "1.1" and L1[1].beat == "B1" and L1[1].body == "Moth climbs the last ladder." and tonumber(L1[1].done) == 1,
  "a row carries its plan id, model beat, text and done")
ok(L1[1].anchors:match("^A%d+$") and L1[2].anchors:match("^A%d+$") and L1[1].anchors ~= L1[2].anchors,
  "a line written one paragraph per line points at its own paragraph -- got " .. tostring(L1[1].anchors) .. "/" .. tostring(L1[2].anchors))
local _, commas = L1[3].anchors:gsub(",", "")
ok(L1[3].beat == "B2" and commas == 2 and L1[4].anchors == L1[3].anchors,
  "a beat anchored as a whole gives each of its lines all three paragraphs -- got " .. tostring(L1[3].anchors))
ok(#st.lines(book, nil, "B2") == 2, "the lines of a model beat")
ok(sys.stat(B .. "/.boggart/story/lines.jsonl") == "file", "line rows are mirrored into the book")
A{ noun = "plan", action = "expand", n = 1, id = "3", lines = "Moth turns the key over." }
local L3 = st.lines(book, 1)
ok(#L3 == 5 and L3[5].id == "3.1" and tonumber(L3[5].done) == 0 and L3[5].anchors == "", "expanding a beat adds an unwritten row")
local ll = A{ noun = "line", action = "list", n = 1 }
has(ll, "Plan lines:", "line list shows the plan's lines")
has(ll, "3.1    B3    todo Moth turns the key over.", "with what is still to write")
has(ll, "4 of 5 lines done", "and a tally")
hasnt(ll, "warning:", "a plan and a chapter that agree raise nothing")
has(A{ noun = "line", action = "get", n = 1, id = "1.2" }, "done; written as A", "line get says how a line was written")
has(A{ noun = "scene", action = "get", id = "S1" }, "1.1    B1    done Moth climbs the last ladder.", "scene get shows each beat's lines")
-- a hand edit to the plan is picked up on the next read, and a line ticked
-- off with no prose behind it is called out
local pf = sd.plan_path(sbk.load(B), 1)
local ptxt = sbk.read(pf)
local fh0 = io.open(pf, "w"); fh0:write((ptxt:gsub("%- %[ %] Moth turns the key over%.", "- [x] Moth turns the key over."))); fh0:close()
ll = A{ noun = "line", action = "list", n = 1 }
has(ll, "5 of 5 lines done", "the hand-edited plan is read back into the rows")
has(ll, "warning: line 3.1 is marked done but no paragraph is anchored to it", "a done line with no prose is a warning")
fh0 = io.open(pf, "w"); fh0:write(ptxt); fh0:close()

-- ---- threads: the lines of the story that beats advance ---------------------------------------------------
has(A{ noun = "thread", action = "add", title = "The red door", kind = "mystery", body = "What is behind it?" },
  "thread added: T1", "a thread is added")
has(A{ noun = "thread", action = "add", title = "Vera and the Guild", kind = "arc" }, "T2", "a second thread")
iserr(A{ noun = "thread", action = "add", title = "the red door" }, "the same thread twice is refused")
iserr(A{ noun = "thread", action = "add", title = "x", kind = "saga" }, "an unknown thread kind is refused")
has(Mdl{ noun = "thread", action = "add", title = "Moth's debt", kind = "subplot" }, "Proposed", "the model's thread is a proposal")
local s_below = A{ noun = "scene", action = "add", chapter = 3, title = "Below", pov = "vera", place = "archive", t = 5 }:match("scene added: (S%d+)")
ok(s_below ~= nil, "a scene for threads")
has(A{ noun = "beat", action = "add", scene = s_below, text = "Vera finds a second door below the first.", threads = "T1, T2",
       promise = "Where does the second door go?" }, "advances T1, advances T2", "a beat advances two threads")
iserr(A{ noun = "beat", action = "add", scene = s_below, text = "x", threads = "T9" }, "an unknown thread is refused")
local tg = A{ noun = "thread", action = "get", id = "T1" }
has(tg, "T1 [mystery, open] The red door  -- 1 beat, last B", "thread get: its state and last beat")
has(tg, "Vera finds a second door below the first.", "and its beats in order")
has(tg, "Where does the second door go?", "and the promises set up on it")
has(A{ noun = "thread", action = "list" }, "T2 [arc, open] Vera and the Guild", "thread list")
has(A{ noun = "thread", action = "close", id = "T2", pos = 3 }, "T2 closed at pos 3", "the author closes a thread where it resolves")
iserr(A{ noun = "thread", action = "close", id = "T2" }, "a closed thread cannot close again")
local s_later = A{ noun = "scene", action = "add", chapter = 4, title = "Later", pov = "vera", place = "archive", t = 6 }:match("scene added: (S%d+)")
ok(s_later ~= nil, "a later scene")
local late = A{ noun = "beat", action = "add", scene = s_later, text = "The Guild calls again.", threads = "T2" }
iserr(late, "a beat on a thread closed before its scene is refused at plan time")
has(late, "T2 \"Vera and the Guild\" is closed at pos 3, before this scene (pos 4)", "with the reason")
iserr(A{ noun = "thread", action = "close", id = "T1", pos = 1 }, "a thread cannot close before a beat that advances it")

-- ---- threads: whose line, what stands in the way, and what each beat does to it -----------------------------
local arc = A{ noun = "thread", action = "add", title = "Moth finds his nerve", kind = "arc", owner = "Moth",
               conflict = "He owes the Guild and fears Vera", stakes = "His place on the station" }
local TA = arc:match("thread added: (T%d+)")
ok(TA ~= nil, "an arc with an owner, conflict and stakes -- got " .. tostring(arc))
has(A{ noun = "thread", action = "add", title = "x2", owner = "titan-station" }, "is a place, not a character",
  "a thread's owner must be a character")
iserr(A{ noun = "thread", action = "add", title = "x3", owner = "Nobody At All" }, "an unknown owner is refused")
local ag = A{ noun = "thread", action = "get", id = TA }
has(ag, "owner: moth", "thread get: the owner")
has(ag, "conflict: He owes the Guild and fears Vera", "the conflict")
has(ag, "stakes: His place on the station", "and the stakes")
has(A{ noun = "beat", action = "add", scene = s_below, text = "Moth refuses to go below.", threads = TA .. ":establishes" },
  "establishes " .. TA, "a beat establishes the arc")
iserr(A{ noun = "beat", action = "add", scene = s_below, text = "x", threads = TA .. ":wobbles" }, "an unknown effect is refused")
local re = A{ noun = "beat", action = "add", scene = s_later, text = "Moth starts over.", threads = TA .. ":establishes" }
iserr(re, "establishing a thread already under way is refused at plan time")
has(re, "is already under way", "with the reason")
has(A{ noun = "beat", action = "add", scene = s_later, text = "The Guild calls in Moth's debt.", threads = TA .. ":complicates" },
  "complicates " .. TA, "a later beat complicates it")
local early = A{ noun = "beat", action = "add", scene = s_below, text = "Moth is suddenly brave.", threads = TA .. ":resolves" }
iserr(early, "resolving a thread before a beat that still advances it is refused")
has(early, "advances it later", "with the reason")
has(A{ noun = "beat", action = "add", scene = s_later, text = "Moth goes below alone.", threads = TA .. ":resolves" },
  "resolves " .. TA, "the arc resolves")
local s_after = A{ noun = "scene", action = "add", chapter = 5, title = "After", pov = "vera", place = "archive", t = 7 }:match("scene added: (S%d+)")
local dangling = A{ noun = "beat", action = "add", scene = s_after, text = "Moth is afraid again.", threads = TA }
iserr(dangling, "a beat after the thread's resolving beat is refused at plan time")
has(dangling, "is resolved by", "with the reason")
local ag2 = A{ noun = "thread", action = "get", id = TA }
has(ag2, "[beat] establishes: Moth refuses to go below.", "thread get: each beat's effect")
has(ag2, "complicates: The Guild calls in Moth's debt.", "in order")

-- ---- the mirror carries the structure ------------------------------------------------------------------------
ok(sys.stat(B .. "/.boggart/story/scenes.jsonl") == "file" and sys.stat(B .. "/.boggart/story/beats.jsonl") == "file",
  "scenes and beats are mirrored into the book")
sm.drop_book(book)
bog.store.kv_del("story.mirror." .. book)
local back = A{ noun = "scene", action = "get", id = "S1" }
has(back, "B2 [decision] Vera hands Moth the key.", "a wiped store is restored from the mirror")
has(back, "planned K2: moth learns F1 from vera-lind", "with the planned learning")
has(A{ noun = "thread", action = "get", id = "T1" }, "Vera finds a second door", "threads and their beats are restored too")
local ag3 = A{ noun = "thread", action = "get", id = TA }
has(ag3, "owner: moth", "a thread's owner is restored from the mirror")
has(ag3, "complicates: The Guild calls in Moth's debt.", "and each beat's effect")
iserr(A{ noun = "beat", action = "add", scene = "S2", text = "Moth again.", deltas = "move moth to archive" },
  "plan-time checks work on the restored model")

-- ---- a beat's importance scales the room it gets on the page ------------------------------------------------------
local s_imp = A{ noun = "scene", action = "add", chapter = 6, title = "Weights", pov = "vera", place = "archive", t = 9 }:match("scene added: (S%d+)")
local b_big = A{ noun = "beat", action = "add", scene = s_imp, text = "Vera opens the red door at last.", importance = 5 }:match("beat added: (B%d+)")
local b_small = A{ noun = "beat", action = "add", scene = s_imp, text = "Vera walks back.", importance = 1 }:match("beat added: (B%d+)")
local b_mid = A{ noun = "beat", action = "add", scene = s_imp, text = "Vera waits." }:match("beat added: (B%d+)")
ok(b_big and b_small and b_mid, "three beats of different weight")
local bk = sbk.load(B)
local pw = sd.parse("---\nchapter: 6\npov: vera\ntarget: chapters/06.md\n---\n"
  .. "- Vera opens the red door at last. [" .. b_big .. "]\n- Vera walks back. [" .. b_small .. "]\n"
  .. "- Vera waits. [" .. b_mid .. "]\n- A beat the model does not know.\n")
local function outline_of(k, opts)
  return sd.packet(bk, 6, pw, { kind = "outline", beat = pw.beats[k] }, opts)
end
has(outline_of(1), "into 8-12 paragraph lines", "a turning point (importance 5) is given the most lines")
has(outline_of(1), "This is a turning point (importance 5 of 5)", "and told so")
has(outline_of(2), "into 1-2 paragraph lines", "a minor beat (importance 1) the fewest")
has(outline_of(2), "keep it brief", "and told to keep it brief")
has(outline_of(3), "into 4-8 paragraph lines", "the default importance keeps the default range")
hasnt(outline_of(3), "importance 3", "and adds no note")
has(outline_of(4), "into 4-8 paragraph lines", "a plan beat not tied to the model keeps the default")
has(outline_of(1, { paragraphs = "3-3" }), "into 3-3 paragraph lines", "an explicit paragraphs= still wins")
pw.beats[1].lines = { { id = "1.1", text = "She turns the key." }, { id = "1.2", text = "The door gives." } }
has(sd.packet(bk, 6, pw, { kind = "write", beat = pw.beats[1], lines = pw.beats[1].lines, line = pw.beats[1].lines[1] }),
  "give it the most room in the chapter", "the write of a key beat says it too")

-- ---- drafting one planned event at a time; the packet stable first --------------------------------------------
A{ noun = "entity", action = "add", kind = "character", name = "Iris Vale", aliases = "Iris" }
A{ noun = "entity", action = "add", kind = "place", name = "Lower Deck" }
A{ noun = "entity", action = "add", kind = "item", name = "Silver Lamp", aliases = "the lamp" }
A{ noun = "event", action = "add", t = 25, summary = "Iris goes down", deltas = "move iris-vale to lower-deck" }
local f_oil = A{ noun = "fact", action = "add", body = "The silver lamp burns without oil.", subject = "silver-lamp" }:match("(F%d+)")
local s_lamp = A{ noun = "scene", action = "add", chapter = 9, title = "The Lamp", pov = "iris", place = "lower-deck", t = 30 }:match("scene added: (S%d+)")
local b_lamp = A{ noun = "beat", action = "add", scene = s_lamp, text = "Iris takes the lamp and sees what it is.",
  deltas = "iris-vale acquires silver-lamp", learns = "iris-vale learns " .. tostring(f_oil) }
local e_lamp, k_lamp = b_lamp:match("planned (E%d+)"), b_lamp:match("planned (K%d+)")
b_lamp = b_lamp:match("beat added: (B%d+)")
ok(f_oil and s_lamp and b_lamp and e_lamp and k_lamp, "a beat that plans an event and a learning -- got " .. tostring(b_lamp))
A{ noun = "beat", action = "add", scene = s_lamp, text = "Iris climbs back up." }
A{ noun = "scene", action = "plan", chapter = 9 }
-- a character sheet, so the beat tier has a block of its own (the cast)
sys.mkdir_p(B .. "/characters")
local fhc = io.open(B .. "/characters/iris.md", "w"); fhc:write("# Iris Vale\n\nIris keeps a ledger of small doubts.\n"); fhc:close()
local bk9 = sbk.load(B)
local items = sd.planned_items(bk9, { ref = b_lamp })
ok(#items == 2 and items[1].id == e_lamp and items[2].id == k_lamp, "a beat's planned items, event first")
has(items[1].text, "acquire iris-vale silver-lamp", "an event with its deltas")
-- the outline is asked to say where each planned item happens
local ol = A{ noun = "draft", action = "next", n = 9 }
has(ol, "This beat plans these changes", "the outline names what the beat plans")
has(ol, "[" .. e_lamp .. "] Iris takes the lamp", "each planned item by id")
has(ol, "Start the line where each one happens with its id in brackets", "and asks for the tags")
A{ noun = "plan", action = "expand", n = 9, id = "1", lines = "Iris finds the lamp on its hook.\n[" .. e_lamp
  .. "] Iris lifts the lamp down.\nThe glass is warm.\n[" .. k_lamp .. "] Iris sees the wick burn with no oil.\nShe keeps her doubt to herself." }
local p9 = sd.load_plan(bk9, 9)
local t1 = sd.next_task(p9)
ok(t1.kind == "write" and t1.item == e_lamp and #t1.lines == 3 and t1.id == "1.1",
  "a beat showing two planned items is drafted one item at a time: the lead-in, the event, its aftermath -- got "
  .. tostring(t1.item) .. " " .. #(t1.lines or {}))
local P1, _, L1 = sd.packet(bk9, 9, p9, t1)
has(P1, "This part shows " .. e_lamp, "the step names its event")
has(P1, "(" .. k_lamp .. " comes in the next part: do not get to it)", "and holds back the next one")
has(P1, "Iris lifts the lamp down.  (this is where " .. e_lamp .. " happens:", "the brief line says where it happens")
hasnt(P1:match("## Task\n.*$"), "Iris sees the wick", "a later item's lines are not in this step's brief")
-- stable first: book, chapter, scene, beat, then what changes every step
local order = { "## Settled for this book", "## Chapter\n", "## This scene, from the story model", "## Cast",
                "## Where the chapter stands", "## Task" }
local last = 0
for _, h in ipairs(order) do
  local at = P1:find(h, 1, true)
  ok(at and at > last, "packet block in stable-first order: " .. h:gsub("\n", ""))
  last = at or last
end
ok(#L1.cuts >= 2 and L1.stable == L1.cuts[#L1.cuts] and P1:sub(L1.stable - 1, L1.stable) == "\n\n",
  "the layout marks where each stable tier ends")
local scene_end = P1:find("\n\n## ", P1:find("## This scene", 1, true), true) + 1
local has_cut = false
for _, c in ipairs(L1.cuts) do if c == scene_end then has_cut = true end end
ok(has_cut, "a cut at the end of the scene tier")
has(table.concat(select(2, sd.packet(bk9, 9, p9, t1)), ", "), "stable prefix " .. L1.stable .. " of " .. #P1, "the report gives the stable prefix")
-- the blocks for a caching wire are the packet, split at the cuts
local uc = sd.user_content(P1, L1.cuts, true)
local joined, marks = {}, 0
for _, blk in ipairs(uc) do joined[#joined + 1] = blk.text; if blk.cache_control then marks = marks + 1 end end
ok(table.concat(joined) == P1 and marks == #uc - 1 and marks >= 2 and marks <= 3,
  "cache breakpoints at the tier ends, joined back byte for byte -- got " .. marks)
ok(sd.user_content(P1, L1.cuts, false) == P1, "a wire without cache_control gets the plain packet")
-- write the first event's part; the next step is the learning
local w9 = A{ noun = "draft", action = "write", n = 9, id = "1.1",
  text = "The lamp hung on its hook.\n\nIris lifted it down.\n\nThe glass was warm under her palm." }
has(w9, "Wrote 1.1 to chapters/09.md", "the event's part is written")
has(w9, "Next: write 1.4", "and the next step is the next item's lines")
has(sbk.read(B .. "/chapters/09.md"), "Iris lifted it down. <!-- l:1.2 " .. b_lamp .. " -->", "each paragraph anchored to its line")
p9 = sd.load_plan(bk9, 9)
local t2 = sd.next_task(p9)
ok(t2.item == k_lamp and #t2.lines == 2 and t2.lines[1].id == "1.4", "the second step is the learning and what trails it")
local P2, _, L2 = sd.packet(bk9, 9, p9, t2)
ok(L2.stable > 0 and P2:sub(1, L1.stable) == P1:sub(1, L1.stable),
  "two steps of one beat share the whole stable prefix byte for byte")
hasnt(P2, "comes in the next part", "the last item holds nothing back")
-- the next beat of the same scene shares everything up to the scene's end
local p9b = sd.parse(sd.render(p9))
for _, l in ipairs(p9b.beats[1].lines) do l.done = true end
p9b.beats[2].lines = { { id = "2.1", text = "Iris climbs the ladder.", done = false } }
local P3, _, L3 = sd.packet(bk9, 9, p9b, sd.next_task(p9b))
ok(P3:sub(1, scene_end) == P1:sub(1, scene_end), "the next beat of the scene keeps the prefix to the scene's end")
ok(L3.cuts[#L3.cuts - 1] == scene_end, "and marks it as a cache point")
-- draft run passes the cache points with the packet; a write in one step
local seen = {}
local prev_impl = sd.model_impl
sd.model_impl = function(system, user, o)
  seen[#seen + 1] = { user = user, cuts = o.cuts }
  return "Iris watched the wick burn on nothing.\n\nShe said nothing of it.", "end_turn"
end
local r9 = A{ noun = "draft", action = "run", n = 9, steps = 1 }
sd.model_impl = prev_impl
has(r9, "Wrote 1.4", "draft run writes the learning's part")
ok(#seen == 1 and seen[1].cuts and seen[1].cuts[#seen[1].cuts] == L2.stable and seen[1].user == P2,
  "draft run sends the packet with its cache points")
has(r9, "Beat 1 complete.", "and the beat is complete after its last item")

-- ---- chapters: a card per chapter, and where it stands ------------------------------------------------------
has(A{ noun = "chapter", action = "card", n = 7, title = "The Vault", card = "Vera opens the vault and finds it empty." },
  "chapter card: chapter 7 [card] \"The Vault\"", "a chapter card is made, status card")
ok(st.chapter(book, 7) and st.chapter(book, 7).card == "Vera opens the vault and finds it empty.", "the card is stored")
has(A{ noun = "chapter", action = "card", n = 7, status = "outlined" }, "has no scenes or plan to be outlined",
  "a chapter with nothing planned cannot be outlined")
has(A{ noun = "chapter", action = "card", n = 7, status = "finished" }, "is not a chapter status", "an unknown status is refused")
has(A{ noun = "chapter", action = "card", n = 7, card = "one\ntwo" }, "a card is one line", "a card is one line")
iserr(A{ noun = "chapter", action = "card", title = "x" }, "a card needs n=")
local s_vault = A{ noun = "scene", action = "add", chapter = 7, title = "Vault", pov = "vera", place = "archive", t = 12 }:match("scene added: (S%d+)")
ok(s_vault ~= nil, "a scene for the vault chapter")
A{ noun = "beat", action = "add", scene = s_vault, text = "Vera swings the vault door open." }
local planned7 = A{ noun = "scene", action = "plan", chapter = 7 }
has(planned7, "chapter 7 is outlined", "planning a carded chapter outlines it")
ok(st.chapter(book, 7).status == "outlined", "the row says outlined")
local p7 = sd.load_plan(sbk.load(B), 7)
ok(p7 and p7.meta.title == "The Vault", "the plan takes the chapter's title from its card, not its first scene")
ok(p7 and p7.preamble[1] == "Card: Vera opens the vault and finds it empty.", "and the card line")
has(A{ noun = "chapter", action = "card", n = 7, status = "drafted" }, "no prose in chapters/07.md",
  "a chapter is not drafted until there is a draft")
local fh = io.open(B .. "/chapters/07.md", "w"); fh:write("# The Vault\n\nThe door swung open on nothing.\n"); fh:close()
has(A{ noun = "chapter", action = "card", n = 7, status = "done" }, "chapter 7 [done]", "with prose it can be signed off")
ok(st.chapter(book, 7).title == "The Vault", "a status change keeps the title")
has(A{ noun = "scene", action = "add", chapter = 7, title = "Late", pov = "vera", place = "archive", t = 13 },
  "chapter 7 is done; reopen it first", "a done chapter refuses a new scene at plan time")
has(A{ noun = "scene", action = "add", chapter = 7, title = "Late", pov = "vera", place = "archive", t = 13, force = true },
  "scene added", "force=true lets a deliberate one through")
has(Mdl{ noun = "chapter", action = "card", n = 8, title = "Aftermath", card = "Moth counts the cost." }, "Proposed",
  "the model's chapter card is a proposal")
ok(st.chapter(book, 8) == nil, "and is not applied until the author accepts it")
local cards = A{ noun = "chapter", action = "cards" }
has(cards, "7  [done    ] The Vault: Vera opens the vault and finds it empty.  -- 2 scenes", "chapter cards lists each row")
has(cards, "1 chapter: 1 done", "with a tally by status")
has(A{ noun = "chapter", action = "get", n = 1 }, "held breath", "the book's own chapter get still reads the prose")
ok(sys.stat(B .. "/.boggart/story/chapters.jsonl") == "file", "chapter rows are mirrored into the book")
sm.drop_book(book)
bog.store.kv_del("story.mirror." .. book)
has(A{ noun = "chapter", action = "cards" }, "7  [done    ] The Vault", "and restored from the mirror")
ok(#st.lines(book, 1) == 5, "line rows are restored from the mirror too -- got " .. #st.lines(book, 1))

io.write(string.format("story_structure: %d passed, %d failed\n", passed, failed))
if failed > 0 then os.exit(1) end
