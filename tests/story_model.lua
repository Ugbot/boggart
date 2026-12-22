-- story/model.lua -- the story model (lua/story/model.lua, lua/story/world.lua):
-- alias resolution before insert, event-sourced state as of story time,
-- facts with status / modality / withholding, knowledge for characters (t) and
-- the reader (pos), retcons, proposals (the model proposes, the author
-- decides), the interview ledger and rules/invariants checked at write time
-- (M2), and the committed JSONL mirror.
-- ctest reuses HOME per suite: start from empty st_* tables.
for _, t in ipairs{ "st_entity", "st_alias", "st_event", "st_delta", "st_fact", "st_knows", "st_promise",
                    "st_exemption", "st_proposal", "st_change", "st_seq", "st_fts",
                    "st_dimension", "st_ledger", "st_assumption", "st_rule", "st_scene", "st_beat",
                    "st_thread", "st_beat_thread", "st_chapter" } do
  bog.db:run("DROP TABLE IF EXISTS " .. t)
end
local sm, sc, sv = require("story.model"), require("story.core"), require("story.view")
local passed, failed = 0, 0
local function ok(c, n) if c then passed = passed + 1 else failed = failed + 1; io.write("FAIL: ", n, "\n") end end
local function has(s, needle, n) ok(type(s) == "string" and s:find(needle, 1, true) ~= nil, n .. " -- got: " .. tostring(s)) end
local function hasnt(s, needle, n) ok(type(s) == "string" and s:find(needle, 1, true) == nil, n .. " -- got: " .. tostring(s)) end
local function iserr(s, n) ok(type(s) == "string" and s:find("^Error:") ~= nil, n .. " -- got: " .. tostring(s)) end

local function fresh_dir(tag)
  local base = os.getenv("HOME") .. "/stm-" .. tag .. "-" .. tostring(os.time())
  local d, i = base, 0
  while sys.stat(d) do i = i + 1; d = base .. "-" .. i end
  sys.mkdir_p(d .. "/.boggart")
  return d
end
local B = fresh_dir("book")
local f = io.open(B .. "/.boggart/story.json", "w"); f:write('{"title":"Model Test"}'); f:close()
f = io.open(B .. "/notes.md", "w"); f:write("# Notes\n\nVera keeps the brass key in her coat.\nMoth owes the Guild money.\n"); f:close()
local book = require("story.book").load(B).name

-- author = typed at /story (canon); model = the tool (proposals)
local function A(a) a.book = B; a._author = true; return sc.call(a) end
local function Mdl(a) a.book = B; return sc.tool.run(a) end

-- ---- entities + aliases (resolution before insert) ------------------------------------------------
has(A{ noun = "entity", action = "add", kind = "character", name = "Vera Lind", aliases = "Vera, The Counter" },
  "entity added: vera-lind", "entity add")
has(A{ noun = "entity", action = "add", kind = "character", name = "Moth", aliases = "Pavel Sorokin" }, "added: moth", "second")
has(A{ noun = "entity", action = "add", kind = "place", name = "Titan Station" }, "added: titan-station", "a place")
has(A{ noun = "entity", action = "add", kind = "place", name = "The Archive", parent = "Titan Station" }, "added: archive", "place in place")
has(A{ noun = "entity", action = "add", kind = "item", name = "Brass Key", aliases = "the key" }, "added: brass-key", "an item")
iserr(A{ noun = "entity", action = "add", kind = "character", name = "Vera" }, "an alias of an existing character is refused")
has(A{ noun = "entity", action = "add", kind = "character", name = "Vera", distinct = true, aliases = "" }, "added: vera-2",
  "distinct=true allows two people to share a name")
local amb = A{ noun = "entity", action = "resolve", name = "vera" }
ok(amb:find("vera-2", 1, true) and amb:find("vera-lind", 1, true), "the shared name lists both people -- got " .. amb)
iserr(A{ noun = "event", action = "add", t = 1, summary = "x", deltas = "Vera status=calm" }, "an ambiguous name in a delta is refused")
has(A{ noun = "entity", action = "resolve", name = "the counter" }, "vera-lind", "aliases match case- and article-insensitively")
ok(sm.norm("Vera’s") == "vera" and sm.norm("  The  Red-Door ") == "red door", "norm: curly possessive, article, punctuation")
-- HPMOR: one Harry, three names
A{ noun = "entity", action = "add", kind = "character", name = "Harry James Potter-Evans-Verres", aliases = "Harry, Harry Potter" }
iserr(A{ noun = "entity", action = "add", kind = "character", name = "Harry Potter" }, "the three-Harrys failure cannot happen")
has(A{ noun = "entity", action = "alias", name = "harry", alias = "Mr Potter" }, "alias", "a new name goes on the one entity")

-- ---- events: state as of story time --------------------------------------------------------------------
has(A{ noun = "event", action = "add", t = 1, summary = "Vera arrives", deltas = "move vera-lind to titan-station; vera-lind status=calm; relate vera-lind moth trust +2" },
  "event added: E1", "event with deltas")
has(A{ noun = "event", action = "add", t = 2, summary = "Vera takes the key", deltas = "vera-lind acquires the key" }, "E2", "acquire by alias")
local w = A{ noun = "event", action = "add", t = 3, summary = "Moth grabs the key", deltas = "moth acquires brass-key; vera-lind status=wounded; relate vera-lind moth trust -1" }
has(w, "WARNING: brass-key is held by vera-lind", "taking an item someone holds warns")
A{ noun = "event", action = "add", t = 4, summary = "Moth dies", deltas = "end moth" }
has(A{ noun = "event", action = "add", t = 5, summary = "Moth walks", deltas = "move moth to archive" }, "WARNING: moth has ended", "a dead man moving warns")
iserr(A{ noun = "event", action = "add", t = 6, deltas = "vera-lind flies" }, "an unreadable delta is refused")
iserr(A{ noun = "event", action = "add", summary = "no time" }, "an event needs t=")
local s1 = sm.state(book, "vera-lind", 1.5)
ok(s1.place == "titan-station" and s1.fields.status == "calm" and #s1.items == 0, "state as of t=1.5")
local s2 = sm.state(book, "vera-lind", 2.5)
ok(s2.holds["brass-key"] and s2.fields.status == "calm", "as of t=2.5 Vera holds the key")
local s5 = sm.state(book, "vera-lind", 9)
ok(s5.fields.status == "wounded" and s5.relations.moth.trust == 1, "later values win, earlier ones stay in history (no lost update)")
local calm = 0
for _, h in ipairs(s5.history) do if h.field == "status" then calm = calm + 1 end end
ok(calm == 2, "both status changes are in the history")
ok(sm.state(book, "moth", 9).relations["vera-lind"].trust == 1, "relations read from both sides")
ok(sm.state(book, "moth", 4.5).ended == 4, "moth ended at t=4")
ok(sm.holder(book, "brass-key", 2.5) == "vera-lind", "holder as of t")
ok(table.concat(sm.present(book, "titan-station", 2), ",") == "vera-lind", "who is where")
local g = A{ noun = "entity", action = "get", name = "the counter", as_of = 2.5 }
has(g, "at: titan-station", "entity get: place")
has(g, "holds: brass-key", "entity get: holdings as of t")
has(g, "relations: moth (trust 2)", "entity get: relations as of t")
has(A{ noun = "entity", action = "get", name = "brass-key", as_of = 2.5 }, "held by: vera-lind", "item holder")

-- ---- facts: status, modality, withholding --------------------------------------------------------------
has(A{ noun = "fact", action = "add", body = "The brass key opens the red door.", subject = "brass-key", visibility = "secret" },
  "fact added: F1", "a secret fact")
has(A{ noun = "fact", action = "add", body = "Vera is the Guild's agent.", subject = "vera-lind", visibility = "secret", withhold_until = 10 },
  "F2", "a withheld twist")
iserr(A{ noun = "fact", action = "add", body = "The debt is paid.", modality = "claimed" }, "a claim needs a holder")
has(A{ noun = "fact", action = "add", body = "The debt is paid.", modality = "claimed", holder = "moth" }, "F3", "a claim with its claimant")
A{ noun = "fact", action = "add", body = "The station is on Titan.", subject = "titan-station", valid_from = 0, valid_to = 8 }
local ids = {}
for _, x in ipairs(sm.facts_at(book, 5, { pos = 5 })) do ids[x.id] = true end
ok(ids.F1 and not ids.F2 and ids.F4, "withheld facts stay out of a packet before their position")
ids = {}
for _, x in ipairs(sm.facts_at(book, 9, { pos = 12 })) do ids[x.id] = true end
ok(ids.F2 and not ids.F4, "after its position the twist is in; a fact past its validity is out")
has(A{ noun = "fact", action = "list", status = "canon" }, "/claimed by moth", "fact list shows the modality")

-- ---- knowledge: characters at t, the reader at pos --------------------------------------------------------
has(A{ noun = "knows", action = "add", holder = "moth", fact = "F1", t = 3, how = "told", from = "the counter" }, "knows added: K1", "Moth is told at t=3")
has(A{ noun = "knows", action = "add", holder = "reader", fact = "F1", pos = 7 }, "K2", "the reader learns at pos 7")
iserr(A{ noun = "knows", action = "add", holder = "reader", fact = "F1", t = 7 }, "the reader learns at a position, not a time")
iserr(A{ noun = "knows", action = "add", holder = "moth", fact = "F99", t = 1 }, "unknown fact")
A{ noun = "knows", action = "add", holder = "vera-lind", fact = "F3", t = 2, how = "told", from = "moth", version = "Moth says he paid the Guild in full." }
local unk = A{ noun = "knows", action = "what", holder = "moth", as_of = 2 }
has(unk, "does NOT yet know:\n  F1", "before t=3 Moth does not know the secret: the leak guard")
has(A{ noun = "knows", action = "what", holder = "moth", as_of = 3 }, "F1 The brass key opens", "from t=3 he does")
has(A{ noun = "knows", action = "what", holder = "reader", pos = 6 }, "nothing recorded", "the reader's clock is the telling")
has(A{ noun = "knows", action = "what", holder = "vera", as_of = 5 }, "could mean", "holder names resolve like everything else")
has(A{ noun = "knows", action = "what", holder = "vera-lind", as_of = 5 }, "Moth says he paid the Guild in full.  (true: The debt is paid.)",
  "a character's own version is kept beside the fact")
local who = A{ noun = "fact", action = "get", id = "f1" }
has(who, "moth since t=3 (told by vera-lind)", "who knows, since when, from whom")
has(who, "reader since pos 7", "including the reader")

-- ---- retcon ------------------------------------------------------------------------------------------------
has(A{ noun = "fact", action = "retcon", id = "F1", body = "The brass key opens the archive vault." }, "retcon: F5", "retcon makes a new fact")
local old = sm.fact(book, "F1")
ok(old.status == "retconned" and old.superseded_by == "F5", "the old fact is kept, marked and linked")
ids = {}
for _, x in ipairs(sm.facts_at(book, 9)) do ids[x.id] = true end
ok(ids.F5 and not ids.F1, "only the new one is in force")
iserr(A{ noun = "fact", action = "retcon", id = "F1", body = "again" }, "a retconned fact cannot be retconned twice")

-- ---- proposals: the model proposes, the author decides ---------------------------------------------------------
local p1 = Mdl{ noun = "fact", action = "add", body = "Moth hums when nervous.", subject = "moth", group = "ch02" }
has(p1, "Proposed Q1", "a model write is a proposal")
ok(#sm.facts_at(book, 9, { subject = "moth" }) == 0, "and canon is unchanged")
local p2 = Mdl{ noun = "event", action = "add", t = 7, summary = "Vera reaches the archive", deltas = "move vera-lind to archive", group = "ch02" }
has(p2, "Proposed Q2", "events are proposed too")
iserr(Mdl{ noun = "event", action = "add", t = 7, deltas = "move nobody to archive" }, "a proposal naming an unknown entity is refused up front")
local p3 = Mdl{ noun = "entity", action = "add", kind = "character", name = "Irina", group = "ch03",
  evidence_path = "notes.md", evidence_line = 3, quote = "Irina runs the station" }
iserr(p3, "evidence that is not in the file refuses the proposal")
has(Mdl{ noun = "entity", action = "add", kind = "character", name = "The Guild Clerk", group = "ch03",
  evidence_path = "notes.md", evidence_line = 4, quote = "Moth owes the  Guild money." }, "Proposed Q3", "evidence found (whitespace-insensitive)")
has(Mdl{ noun = "fact", action = "add", body = "x", _author = true }, "Proposed", "the model cannot claim to be the author")
iserr(Mdl{ noun = "proposal", action = "accept", all = true }, "the model cannot accept proposals")
local pl = A{ noun = "proposal", action = "list" }
has(pl, "## ch02 / event", "proposals grouped by group then kind")
has(pl, "evidence notes.md:4", "with their evidence")
has(A{ noun = "proposal", action = "accept", group = "ch02" }, "Q1: accepted -> F6", "accept a whole group")
ok(#sm.facts_at(book, 9, { subject = "moth" }) == 1 and sm.state(book, "vera-lind", 7).place == "archive", "accepted proposals are canon")
has(A{ noun = "proposal", action = "reject", ids = "Q3", reason = "not a character" }, "Q3: rejected", "reject by id")
has(A{ noun = "proposal", action = "accept", ids = "Q3" }, "already rejected", "a decided proposal stays decided")
has(A{ noun = "proposal", action = "list", status = "rejected" }, "not a character", "rejections keep their reason")

-- ---- promises, exemptions, lore search ------------------------------------------------------------------------
has(A{ noun = "promise", action = "add", kind = "chekhov", body = "The brass key", due_pos = 20 }, "P1", "a Chekhov item")
has(A{ noun = "promise", action = "list" }, "P1 [chekhov] The brass key  due by pos 20", "open promises")
A{ noun = "promise", action = "pay", id = "P1", payoff = "E9" }
has(A{ noun = "promise", action = "list", status = "paid" }, "paid by E9", "paid promises")
has(A{ noun = "exemption", action = "add", kind = "leak", target = "ch05", reason = "unreliable narrator" }, "X1", "an exemption")
has(A{ noun = "lore", query = "vault" }, "F5", "lore search finds facts (BM25)")
has(A{ noun = "lore", query = "counter" }, "vera-lind", "and entities by alias")

-- ---- M2: the interview ledger --------------------------------------------------------------------------------
local nx = A{ noun = "interview" }
has(nx, "Ask about premise (now unknown)", "the interview starts with the first unknown dimension")
local ans = Mdl{ noun = "interview", action = "answer", dimension = "premise", answer = "A counter on Titan finds a key that opens the past." }
has(ans, "Proposed Q", "the model's record of an answer is a proposal")
local aq = ans:match("Proposed (Q%d+)")
has(A{ noun = "interview", action = "next" }, "premise", "an unaccepted answer does not move the ledger")
has(A{ noun = "proposal", action = "accept", ids = aq }, aq .. ": accepted -> L1", "the author accepts it into the ledger")
has(A{ noun = "interview", action = "next" }, "Ask about tone (now unknown)", "then the next weakest dimension")
has(A{ noun = "interview", action = "answer", dimension = "tone", answer = "dry, a bit sad", state = "vague" }, "L2",
  "an author's answer goes straight into the ledger")
for _, d in ipairs{ "cast", "world", "structure", "stakes" } do
  A{ noun = "interview", action = "answer", dimension = d, answer = "settled " .. d }
end
nx = A{ noun = "interview", action = "next" }
has(nx, "Ask about tone (now vague)", "a vague dimension is the weakest once the rest are solid")
has(nx, "You said: \"dry, a bit sad\"", "and the follow-up quotes what was said")
has(A{ noun = "interview", action = "answer", dimension = "tone", answer = "maybe funny?", state = "vague" }, "L", "a second answer")
has(A{ noun = "interview", action = "status" }, "tone           vague", "a later vague answer keeps the state")
has(Mdl{ noun = "interview", action = "assume", dimension = "tone", body = "No slapstick." }, "Assumption A1", "the model says what it assumed")
has(A{ noun = "interview", action = "next" }, "I assumed: No slapstick.", "a pending assumption is asked first")
iserr(Mdl{ noun = "interview", action = "confirm", id = "A1" }, "only the author confirms an assumption")
has(A{ noun = "interview", action = "confirm", id = "A1" }, "A1 confirmed", "the author confirms it")
has(A{ noun = "interview", action = "status" }, "No slapstick.", "a confirmed assumption is in the ledger")
A{ noun = "interview", action = "assume", dimension = "world", body = "Titan has a breathable dome." }
has(A{ noun = "interview", action = "refuse", id = "A2" }, "A2 refused", "an assumption can be refused")
hasnt(A{ noun = "interview", action = "status" }, "breathable", "a refused assumption is not an answer")
for _, d in ipairs{ "premise", "cast", "world", "structure" } do A{ noun = "interview", action = "lock", dimension = d } end
A{ noun = "interview", action = "open", dimension = "stakes" }
has(A{ noun = "interview", action = "next" }, "Ask about tone", "only the unsettled dimension is left")
iserr(A{ noun = "interview", action = "answer", dimension = "premise", answer = "changed my mind" },
  "a locked dimension is never answered over")
iserr(A{ noun = "interview", action = "assume", dimension = "stakes", body = "x" }, "nothing is assumed about an open-by-design dimension")
A{ noun = "interview", action = "lock", dimension = "tone" }
has(A{ noun = "interview", action = "next" }, "nothing left to ask", "never re-asks a locked or open-by-design dimension")
has(A{ noun = "interview", action = "unlock", dimension = "premise" }, "premise solid", "unlock reopens a dimension")
has(A{ noun = "interview", action = "next" }, "Ask about premise (now solid)", "and it is asked again")
ok(#sm.ledger(book) == 8, "every answer is kept in the ledger, oldest first -- got " .. #sm.ledger(book))

-- ---- M2: rules and invariants, checked at write time --------------------------------------------------------------
has(A{ noun = "invariant", action = "add", body = "Close third person, past tense." }, "rule added: R1", "an invariant")
has(A{ noun = "rule", action = "add", body = "There are no firearms on Titan.", test = "forbid gun, pistol, rifle" }, "R2",
  "a checkable world rule")
has(A{ noun = "rule", action = "add", body = "Nobody is ever merely fine.", test = "field status in calm|wounded|dead",
  severity = "warning" }, "R3", "a warning-severity rule")
iserr(A{ noun = "rule", action = "add", body = "x", test = "maybe guns" }, "an unreadable test is refused")
has(A{ noun = "invariant", action = "list" }, "R1 [invariant] Close third person", "invariants listed")
hasnt(A{ noun = "invariant", action = "list" }, "firearms", "invariant list is invariants only")
local refused = A{ noun = "fact", action = "add", body = "Vera keeps a pistol under the counter.", subject = "vera-lind" }
iserr(refused, "an author write that breaks an error rule is refused")
has(refused, "rule R2", "and the refusal names the rule")
hasnt(A{ noun = "fact", action = "list", subject = "vera-lind" }, "pistol", "nothing was written")
has(A{ noun = "fact", action = "add", body = "Vera keeps a pistolet of brandy.", subject = "vera-lind" }, "fact added",
  "forbidden words match whole words only")
local warned = A{ noun = "event", action = "add", t = 8, summary = "Vera rests", deltas = "vera-lind status=fine" }
has(warned, "event added", "a warning rule does not refuse")
has(warned, "RULE WARNING: rule R3", "but the breach is reported at write time")
has(A{ noun = "fact", action = "add", body = "Moth once saw a rifle in a museum.", subject = "moth", force = true },
  "RULE WARNING: rule R2", "force=true lets a deliberate break through, still reported")
local prop = Mdl{ noun = "fact", action = "add", body = "Moth hides a gun.", subject = "moth" }
has(prop, "Proposed", "a model write that breaks a rule is still proposed")
has(prop, "RULE: this breaks rule R2", "with the breach reported at write time")
local qid = prop:match("Proposed (Q%d+)")
has(A{ noun = "proposal", action = "list" }, "breaks rule R2", "the breach is on the proposal the author reviews")
has(A{ noun = "proposal", action = "accept", ids = qid }, "NOT applied -- breaks rule R2", "accepting it is blocked by the rule")
has(A{ noun = "exemption", action = "add", kind = "rule", target = "R2", reason = "Moth's gun is the twist" }, "exemption",
  "the author exempts the rule")
has(A{ noun = "proposal", action = "accept", ids = qid }, "accepted", "an exempted rule lets the proposal through")
has(A{ noun = "rule", action = "check", text = "She lifted the rifle." }, "No rule broken", "an exempted rule is not reported")
has(A{ noun = "rule", action = "retire", id = "R2" }, "R2 retired", "a rule can be retired")
hasnt(A{ noun = "rule", action = "list" }, "firearms", "a retired rule is no longer in force")
A{ noun = "rule", action = "add", body = "No phones.", test = "forbid phone" }
has(A{ noun = "rule", action = "check", text = "Her phone buzzed." }, "R4 (error) No phones.: uses 'phone'", "rule check on prose")
has(Mdl{ noun = "rule", action = "add", body = "Magic costs blood." }, "Proposed", "the model's rules are proposals")
-- invariants and rules reach the drafter as plain statements; a rule's test does not
has(A{ noun = "plan", action = "set", n = 1, title = "One", unit = "line",
  beats = "- Vera counts the steps.\n- Her phone buzzes." }, "Saved .boggart/plans/ch01.md", "a plan for the packet")
local packet = A{ noun = "draft", action = "next", n = 1 }
has(packet, "## Settled for this book", "the packet carries the settled rules")
has(packet, "- Close third person, past tense.", "invariants are in every drafting packet")
has(packet, "- No phones.", "and world rules")
hasnt(packet, "forbid", "but never a rule's test")
hasnt(packet, "firearms", "nor a retired rule")
-- the forbid rules are checked on prose as it is written and rewritten
A{ noun = "plan", action = "expand", n = 1, id = "1", lines = "Vera counts the steps." }
A{ noun = "plan", action = "expand", n = 1, id = "2", lines = "Her phone buzzes." }
has(A{ noun = "draft", action = "write", n = 1, text = "Vera counted the steps." }, "Wrote", "a clean paragraph")
hasnt(A{ noun = "draft", action = "redo", n = 1, text = "Vera counted the steps twice." }, "RULE:", "a clean redo reports no rule")
has(A{ noun = "draft", action = "write", n = 1, text = "Her phone buzzed against the rail." }, "RULE: breaks rule R4",
  "a drafted paragraph that breaks a forbid rule is reported at write time")
has(A{ noun = "draft", action = "redo", n = 1, text = "The phone again, louder." }, "RULE: breaks rule R4", "and so is a redo")
hasnt(A{ noun = "draft", action = "redo", n = 1, text = "The buzzing again, louder." }, "RULE:", "a redo that drops the word is clean")
has(A{ noun = "model", action = "status" }, "2 rules, 1 invariants, 8 interview answers", "status counts the M2 rows")

-- ---- M2: answers become proposals for the model ---------------------------------------------------------------
A{ noun = "interview", action = "unlock", dimension = "cast" }
has(A{ noun = "interview", action = "answer", dimension = "cast",
       answer = "Vera Lind: a counter who wants out; Hollis Crane: a fixer who wants the brass key\nMoth - a smuggler" },
  "interview answer", "a cast answer")
local hv = A{ noun = "interview", action = "harvest", dimension = "cast" }
has(hv, "character Hollis Crane: a fixer who wants the brass key", "a named cast member becomes a proposed character")
has(hv, "fact: Hollis Crane wants the brass key.", "what they want becomes a proposed fact about them")
has(hv, "fact: Vera Lind wants out.", "a known character's want too")
hasnt(hv, "character Vera Lind", "a character already in the model is not proposed again")
hasnt(hv, "character Moth", "nor is one named by an alias")
hasnt(A{ noun = "entity", action = "resolve", name = "Hollis" }, "hollis-crane", "a harvest changes no canon")
has(A{ noun = "interview", action = "harvest", dimension = "cast" }, "already harvested", "an answer is harvested once")
has(A{ noun = "proposal", action = "accept", group = "interview" }, "accepted -> hollis-crane", "the author accepts the group")
has(A{ noun = "fact", action = "list", subject = "hollis crane" }, "Hollis Crane wants the brass key.",
  "the want lands as a fact about the new character")
A{ noun = "interview", action = "unlock", dimension = "world" }
A{ noun = "interview", action = "answer", dimension = "world", answer = "The Undercity: flooded tunnels under the dome; water is rationed" }
A{ noun = "interview", action = "answer", dimension = "world", answer = "Somewhere: maybe a moon?", state = "vague" }
local hw = A{ noun = "interview", action = "harvest", dimension = "world" }
has(hw, "place The Undercity: flooded tunnels under the dome", "a named world segment becomes a proposed place")
has(hw, "fact: Water is rationed.", "any other segment a proposed fact")
has(hw, "skipped (vague", "a vague answer is not built on")
A{ noun = "interview", action = "answer", dimension = "premise", answer = "A counter on Titan finds the door the Guild buried. She opens it." }
has(A{ noun = "interview", action = "harvest", dimension = "premise" }, "thread [plot] A counter on Titan finds the door the Guild buried",
  "the premise becomes the proposed plot thread")
A{ noun = "interview", action = "unlock", dimension = "structure" }
local lid = A{ noun = "interview", action = "answer", dimension = "structure", answer = "close third on Vera; past tense" }:match("(L%d+)")
local hs = A{ noun = "interview", action = "harvest", id = lid }
has(hs, "invariant: Close third on Vera.", "how the book is told becomes proposed invariants")
has(hs, "invariant: Past tense.", "one per segment")
has(Mdl{ noun = "interview", action = "harvest" }, "already harvested", "the model can harvest; it only ever proposes")

-- ---- M2: state rules (relations and holdings), checked at write time ------------------------------------------
has(A{ noun = "rule", action = "add", body = "Trust never goes past five either way.", test = "relation trust range -5..5" },
  "rule added", "a relation rule")
iserr(A{ noun = "rule", action = "add", body = "x", test = "relation trust range high" }, "an unreadable relation test")
local tr = A{ noun = "event", action = "add", t = 20, summary = "Vera trusts Moth completely", deltas = "relate vera-lind moth trust =9" }
iserr(tr, "a relation pushed out of range is refused")
has(tr, "trust between", "naming the pair and the value")
has(A{ noun = "event", action = "add", t = 20, summary = "Vera warms to Moth", deltas = "relate vera-lind moth trust =4" },
  "event added", "a relation inside the range is fine")
iserr(A{ noun = "event", action = "add", t = 21, summary = "More", deltas = "relate moth vera-lind trust +2" },
  "the state rule replays the world as of t (4 + 2 > 5), from either side")
A{ noun = "entity", action = "add", kind = "item", name = "Lamp" }
A{ noun = "entity", action = "add", kind = "item", name = "Rope" }
has(A{ noun = "rule", action = "add", body = "Hollis travels light: one thing at a time.", test = "holds max 1" }, "rule added", "a holdings rule")
has(A{ noun = "event", action = "add", t = 22, summary = "Hollis takes the lamp", deltas = "hollis-crane acquires lamp" }, "event added",
  "holding one thing is within the rule")
local two = A{ noun = "event", action = "add", t = 23, summary = "Hollis takes the rope", deltas = "hollis-crane acquires rope" }
iserr(two, "an acquire past the holdings limit is refused")
has(two, "hollis-crane would hold 2 things (at most 1)", "with the count")
has(A{ noun = "event", action = "add", t = 23, summary = "Hollis swaps the lamp for the rope",
       deltas = "hollis-crane loses lamp; hollis-crane acquires rope" }, "event added", "a swap in one event replays in order")
local mp = Mdl{ noun = "event", action = "add", t = 24, summary = "Hollis grabs the lamp too", deltas = "hollis-crane acquires lamp" }
has(mp, "RULE: this breaks rule", "the model's breach is reported on its proposal")
for _, r in ipairs(sm.rules(book)) do
  if r.test:match("^relation") or r.test:match("^holds") then A{ noun = "rule", action = "retire", id = r.id } end
end

-- ---- the mirror: in the book, canonical, and it survives a wiped store -------------------------------------------
ok(sys.stat(B .. "/.boggart/story/facts.jsonl") == "file", "the mirror is written into the book")
local function snapshot()
  local out = {}
  for _, m in ipairs(sm.MIRROR) do out[#out + 1] = require("story.book").read(B .. "/.boggart/story/" .. m.file .. ".jsonl") or "" end
  return table.concat(out, "\n--\n")
end
local before = snapshot()
sm.import(book, B)
sm.export(book, B)
ok(snapshot() == before, "export -> import -> export is byte-identical")
ok(not before:find('"book"', 1, true), "the mirror carries no store-only columns")
sm.drop_book(book)
bog.store.kv_del("story.mirror." .. book)
ok(sm.state(book, "vera-lind", 9).place == nil, "the store is empty")
has(A{ noun = "entity", action = "get", name = "the counter", as_of = 7 }, "at: archive", "the next read restores the model from the mirror")
ok(snapshot() == before, "and the mirror is untouched by the restore")
has(A{ noun = "interview", action = "status" }, "No slapstick.", "the interview ledger is restored from the mirror")
has(A{ noun = "rule", action = "check", text = "a phone" }, "R4", "and so are the rules")
-- a hand edit (or git pull) of the mirror wins over the store
local fl = require("story.book").read(B .. "/.boggart/story/facts.jsonl")
f = io.open(B .. "/.boggart/story/facts.jsonl", "w"); f:write((fl:gsub("Moth hums when nervous%.", "Moth whistles when nervous."))); f:close()
has(A{ noun = "fact", action = "list", subject = "moth" }, "whistles", "an edited mirror is re-imported")

-- ---- the TUI / CLI path is the author, when a person typed it ---------------------------------------------------
has(sv.command("model status book=" .. B, 100), "entities", "/story model status")
has(sv.command('fact add book=' .. B .. ' body="Titan has no sky." subject=titan-station', 100, { author = true }),
  "fact added", "/story writes are canon")
local out, code = require("story.cli").run{ "fact", "get", "id=F99", "book=" .. B }
ok(code == 1 and out:find("^Error"), "CLI exit 1 on error")
ok(not sv.agent_invoked(), "the test process is not an agent's shell")
has(require("story.cli").run{ "fact", "add", "body=The dome leaks.", "subject=titan-station", "book=" .. B },
  "fact added", "`boggart story` from a person's shell is the author")
has(sv.command('fact add book=' .. B .. ' body="x" subject=moth', 100), "Proposed",
  "a caller that does not vouch for a person gets a proposal")

-- ---- BSWARM-66: `boggart story` from the model's bash is a proposal, never an author edit ----------------------
local uv = require("uv")
-- the bash calls below are the point of the test; there is no approval UI here
local perm_state = require("perm").state()
local prior_headless = perm_state.headless
perm_state.headless = "allow"
local function q(s) return "'" .. tostring(s):gsub("'", "'\\''") .. "'" end
local marker = bog.tools.run("bash", { command = "echo \"[$BOGGART_AGENT_SHELL]\"" })
has(marker, "[1]", "the bash tool marks the shell it runs")
local function canon_moth() return A{ noun = "fact", action = "list", subject = "moth" } end
local cmd = q(uv.exepath()) .. " story fact add " .. q("body=Moth is secretly the Guild master.") .. " subject=moth book=" .. q(B)
local via = bog.tools.run("bash", { command = cmd, timeout_sec = 60 })
has(via, "Proposed", "an agent's `boggart story` write is a pending proposal")
hasnt(via, "fact added", "and not an applied edit")
hasnt(canon_moth(), "Guild master", "canon is unchanged by the agent's CLI call")
has(A{ noun = "proposal", action = "list" }, "Guild master", "the author sees it in the proposal list")
local acc = bog.tools.run("bash", { command = q(uv.exepath()) .. " story proposal accept all=true book=" .. q(B), timeout_sec = 60 })
has(acc, "only the author accepts", "an agent cannot accept proposals through the CLI")
hasnt(canon_moth(), "Guild master", "still not canon after the agent's accept attempt")
-- a wrapped agent in a bmux pane carries its id; that is an agent too
local wrapped = bog.tools.run("bash", { command = "unset BOGGART_AGENT_SHELL; BOGGART_AGENT_ID=a1 " .. q(uv.exepath())
  .. " story fact add " .. q("body=Moth can fly.") .. " subject=moth book=" .. q(B), timeout_sec = 60 })
has(wrapped, "Proposed", "a wrapped agent's `boggart story` is a proposal")
perm_state.headless = prior_headless

io.write(string.format("story_model: %d passed, %d failed\n", passed, failed))
if failed > 0 then os.exit(1) end
