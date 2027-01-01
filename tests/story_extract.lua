-- story_extract.lua -- milestone M4 of the story model (BSTORY-4): one anchor
-- store (edit ids and the drafting tags reconciled), anchored extraction of
-- what the prose says after it is written, the diff against the plan and canon
-- as proposals and findings, and import of a book's existing chapters.
for _, t in ipairs{ "st_entity", "st_alias", "st_event", "st_delta", "st_fact", "st_knows", "st_promise",
                    "st_exemption", "st_proposal", "st_change", "st_seq", "st_fts",
                    "st_dimension", "st_ledger", "st_assumption", "st_rule", "st_scene", "st_beat",
                    "sty_books", "sty_files", "sty_fts", "sty_chapters", "sty_entities", "sty_mentions", "sty_payoffs" } do
  bog.db:run("DROP TABLE IF EXISTS " .. t)
end
local sc, sb, sd, sm = require("story.core"), require("story.book"), require("story.draft"), require("story.model")
local sx = require("story.extract")
local passed, failed = 0, 0
local function ok(c, n) if c then passed = passed + 1 else failed = failed + 1; io.write("FAIL: ", n, "\n") end end
local function has(s, needle, n) ok(type(s) == "string" and s:find(needle, 1, true) ~= nil, n .. " -- got: " .. tostring(s)) end
local function hasnt(s, needle, n) ok(type(s) == "string" and s:find(needle, 1, true) == nil, n .. " -- got: " .. tostring(s)) end
local function iserr(s, n) ok(type(s) == "string" and s:find("^Error:") ~= nil, n .. " -- got: " .. tostring(s)) end
local function put(path, text)
  sys.mkdir_p(path:match("^(.*)/[^/]+$"))
  local f = assert(io.open(path, "wb")); f:write(text); f:close()
end

local base = os.getenv("HOME") .. "/stx-book-" .. tostring(os.time())
local B, i = base, 0
while sys.stat(B) do i = i + 1; B = base .. "-" .. i end
local function manifest(extra)
  return '{"title":"Extract","manuscript":{"glob":["chapters/*.md"],"number":"^(%d+)","prefer":[""],"done":[""]}' .. extra .. "}"
end
put(B .. "/.boggart/story.json", manifest(""))
local book = sb.load(B).name
local function A(a) a.book = B; a._author = true; return sc.call(a) end
local function Mdl(a) a.book = B; return sc.tool.run(a) end
local function ch(n) return sb.read(B .. string.format("/chapters/%02d.md", n)) end

-- the model: extraction answers and edit rewrites, queued; every prompt kept
-- CHECKS answers the model checks (alias, canon fact, POV): "NO" when empty
local EXTRACT, REWRITES, CHECKS, prompts, checked = {}, {}, {}, {}, {}
sd.model_impl = function(system, user)
  if system ~= sx.CHECK_SYSTEM then prompts[#prompts + 1] = user end
  if system == sx.SYSTEM then return table.remove(EXTRACT, 1) or "", "end_turn" end
  if system == sx.CHECK_SYSTEM then
    checked[#checked + 1] = user
    local c = table.remove(CHECKS, 1) or "NO"
    if type(c) == "function" then c = c(user) end
    return c, "end_turn"
  end
  if user:find("## Event check", 1, true) then return 'YES: "Vera"', "end_turn" end
  return table.remove(REWRITES, 1) or "", "end_turn"
end
local function lines(t)
  local out = {}
  for _, o in ipairs(t) do out[#out + 1] = require("json").encode(o) end
  return table.concat(out, "\n")
end

-- ---- the world and the plan ------------------------------------------------------------------------------
A{ noun = "entity", action = "add", kind = "character", name = "Vera Lind", aliases = "Vera" }
A{ noun = "entity", action = "add", kind = "character", name = "Moth" }
A{ noun = "entity", action = "add", kind = "place", name = "Titan Station", aliases = "the station" }
A{ noun = "entity", action = "add", kind = "item", name = "Brass Key", aliases = "the key" }
A{ noun = "event", action = "add", t = 2, summary = "Vera pockets the key", deltas = "vera acquires brass-key" } -- E1
A{ noun = "fact", action = "add", body = "The brass key opens the red door.", subject = "brass-key", visibility = "secret" } -- F1
A{ noun = "fact", action = "add", body = "Vera is the Guild's agent.", subject = "vera-lind", visibility = "secret", withhold_until = 10 } -- F2
A{ noun = "fact", action = "add", body = "The door is green." } -- F3
A{ noun = "fact", action = "retcon", id = "F3", body = "The door is red." } -- F3 retconned -> F4
A{ noun = "knows", action = "add", holder = "vera", fact = "F1", t = 2 }
A{ noun = "scene", action = "add", chapter = 1, title = "The Hand-over", pov = "vera", place = "titan-station", cast = "moth", t = 3 }
has(A{ noun = "beat", action = "add", scene = "S1", text = "Vera hands Moth the key.", deltas = "vera loses the key; moth acquires the key" },
  "B1 [planned E2]", "beat 1 plans the hand-over")
has(A{ noun = "beat", action = "add", scene = "S1", text = "Vera tells Moth what the key opens.", learns = "moth learns F1 from vera" },
  "B2 [planned K2]", "beat 2 plans what Moth learns")
A{ noun = "scene", action = "plan", chapter = 1 }
A{ noun = "plan", action = "expand", n = 1, id = "1", lines = "Vera presses the key on Moth." }
A{ noun = "plan", action = "expand", n = 1, id = "2", lines = "She tells him about the door." }

-- ---- drafting tags land in the one anchor store ----------------------------------------------------------------
local w1 = A{ noun = "draft", action = "write", n = 1, text = "Vera pressed the brass key into Moth's palm and closed his fingers over it." }
has(w1, "Extraction: 1 paragraph(s) not read back yet (story extract run n=1).", "a write says its paragraphs wait to be read back")
A{ noun = "draft", action = "write", n = 1, text = "\"It opens the red door,\" she said. The door is green under the paint, "
  .. "and a stranger named Hollis keeps it. Vera, the Guild's agent, did not smile." }
has(ch(1), "<!-- l:1.1 B1 -->", "drafting still tags the paragraph")
local al = A{ noun = "anchor", action = "list", n = 1 }
has(al, "A1    l.3    Vera pressed the brass key", "the drafted paragraph has an anchor id")
has(al, "{plan 1.1 B1}", "and the store records its plan line and beat")
has(al, "{plan 2.1 B2}", "for every drafted paragraph")
hasnt(al, "<!--", "the tag is not part of the paragraph's text")

-- an edit rewrites A1 without the tag: the id, the line and the beat stay
REWRITES = { "Vera pressed the brass key into Moth's palm and folded his cold fingers over it." }
has(Mdl{ noun = "edit", action = "run", op = "voice", n = 1, span = "A1" }, "Pending as ED1", "an edit of a drafted paragraph")
has(A{ noun = "edit", action = "apply", id = "ED1" }, "applied to chapters/01.md; anchors A1", "applied, A1 kept")
hasnt(ch(1), "<!-- l:1.1 B1 -->", "the rewrite carries no inline tag")
local lg = A{ noun = "line", action = "get", n = 1, id = "1.1" }
has(lg, "folded his cold fingers over it.", "line get still finds the rewritten paragraph by its plan line")
has(lg, "anchor A1", "through the anchor store")
has(lg, "model beat B1 (scene S1)", "and its model beat")
has(A{ noun = "line", action = "list", n = 1 }, "1.1    B1    Vera pressed the brass key", "line list reads the store")

-- ---- extraction: proposals with evidence, the diff against plan and canon ----------------------------------------
has(A{ noun = "extract", action = "status", n = 1 }, "2 paragraph(s), 2 to read", "both paragraphs wait")
EXTRACT = { lines{
  { a = "A1", kind = "entity", type = "character", name = "Vera", quote = "Vera pressed" },
  { a = "A1", kind = "event", summary = "Vera gives Moth the key", deltas = { "vera loses brass key", "moth acquires brass key" },
    quote = "Vera pressed the brass key into Moth's palm" },
  { a = "A2", kind = "entity", type = "character", name = "Hollis", quote = "a stranger named Hollis" },
  { a = "A2", kind = "fact", body = "The door is green.", quote = "The door is green" },
  { a = "A2", kind = "fact", subject = "Hollis", body = "Hollis keeps the red door.", quote = "Hollis keeps it" },
  { a = "A2", kind = "knows", holder = "reader", fact = "Vera is the Guild's agent.", how = "read", quote = "Vera, the Guild's agent" },
  { a = "A2", kind = "event", summary = "Moth runs", deltas = { "moth moves to the station" }, quote = "he ran to the station" },
} .. "\nsome chatter that is not JSON" }
local r = A{ noun = "extract", action = "run", n = 1 }
has(prompts[#prompts], "[A1] Vera pressed the brass key", "the prompt carries the paragraphs by anchor")
has(prompts[#prompts], "Vera Lind (aka Vera) [character]", "and the names already known")
has(r, "read 2 paragraph(s); 4 proposal(s), 1 already canon, 1 dropped", "the counts: an unquoted item is dropped")
has(r, "1 unreadable line(s)", "and a line that is not JSON is counted")
has(r, "retconned-on-page:A2:F3", "the page states a retconned fact")
has(r, "reader-early:A2:F2", "the page tells the reader a withheld fact")
has(r, "plan-missing:B2:K2", "the beat's planned learning is not on the page")
hasnt(r, "plan-missing:B1", "the hand-over the beat planned is on the page")
local pl = A{ noun = "proposal", action = "list", group = "ch01" }
has(pl, "(in plan) event: Vera gives Moth the key", "an event the beat planned is marked in plan")
has(pl, "## ch01/S1 / event", "proposals are grouped by chapter and scene, then kind; group=ch01 is the chapter")
has(pl, "new character: Hollis", "a new name is proposed")
has(pl, "evidence chapters/01.md:5: \"a stranger named Hollis\"", "with its evidence")
has(pl, "fact: Hollis keeps the red door.", "a new fact is proposed")
hasnt(pl, "Moth runs", "an item whose quote is not on the page is not proposed")
hasnt(pl, "new character: Vera", "a known name is not proposed again")
local dt = A{ noun = "detect", action = "run", kind = "extraction" }
has(dt, "4 finding(s)", "the findings surface through detect")
-- A2 is told from Vera's POV (scene S1) and spells out F2, a secret she does not hold
has(dt, "pov-leak:A2:F2", "the POV stating a secret they do not know is a leak")
has(dt, "the words of the secret", "found by the hindsight rule, without a model call")
local povq
for _, u in ipairs(checked) do if u:find("## POV check", 1, true) then povq = u end end
has(povq, "told from Vera Lind's point of view at story time 3", "the POV check names the POV and the time")
has(povq, "F2: Vera is the Guild's agent.", "and attaches what they do not know")
has(dt, "chapters/01.md A2 states F3", "anchored to the paragraph")
has(A{ noun = "extract", action = "run", n = 1 }, "every paragraph has been read", "nothing changed, nothing to read")
ok(#EXTRACT == 0, "and no model call for it")

-- accepting: canon, the anchor link, the plan marked written
has(A{ noun = "proposal", action = "accept", group = "ch01" }, "accepted -> hollis", "the author accepts the chapter")
ok(sm.holder(book, "brass-key", 3) == "moth", "the hand-over is canon")
local planned = sm.q("SELECT status FROM st_event WHERE book = ? AND id = 'E2'", { book })[1]
ok(planned and planned.status == "written", "the planned event it realised is marked written -- got " .. tostring(planned and planned.status))
ok(sm.holder(book, "brass-key", 9, { planned = true }) == "moth", "the plan and canon do not count it twice")
has(A{ noun = "anchor", action = "list", n = 1 }, "[E3]", "the accepted event is linked to its paragraph")
ok(#sm.q("SELECT id FROM st_fact WHERE book = ? AND subject = 'hollis' AND status = 'canon'", { book }) == 1,
  "the fact about the new character lands after the character")
-- an edit of A1 now has to keep the event: the anchor link is what edit reads
REWRITES = { "The station was quiet.", "The station was quiet.", "The station was quiet." }
has(Mdl{ noun = "edit", action = "run", op = "voice", n = 1, span = "A1" }, "drops event E3 (Vera gives Moth the key)", "the extracted event constrains edits")

-- a paragraph changed by hand is read again; its old findings go quiet until then
put(B .. "/chapters/01.md", (ch(1):gsub("The door is green under the paint", "The door is red under the paint")))
hasnt(A{ noun = "detect", action = "run", kind = "extraction" }, "retconned-on-page", "a changed paragraph's findings wait")
has(A{ noun = "extract", action = "status", n = 1 }, "A2    changed", "status shows what changed")

-- ---- the diff against canon: a contradiction is proposed with the breach, and filed ------------------------------
put(B .. "/chapters/02.md", "# Two\n\nHollis took the brass key from the hook.\n")
EXTRACT = { lines{ { a = "A3", kind = "event", summary = "Hollis takes the key", deltas = { "hollis acquires brass key" },
                     quote = "Hollis took the brass key" } } }
local r2 = A{ noun = "extract", action = "run", n = 2 }
has(r2, "contradicts-canon:A3", "taking a key someone else holds contradicts canon")
has(r2, "no scene, so story time is the chapter number", "the report says where t came from")
has(A{ noun = "proposal", action = "list", group = "ch02" }, "contradicts canon: brass-key is held by", "the proposal carries the breach")

-- ---- import: every chapter, names known across chunks ------------------------------------------------------------
put(B .. "/chapters/03.md", "# Three\n\nHollis met Ostrow at the gate.\n\nOstrow said nothing.\n")
has(A{ noun = "extract", action = "import", dry_run = true }, "ch 3   chapters/03.md", "a dry run lists the chapters")
EXTRACT = {
  "",  -- chapter 1's hand-edited A2 comes first
  lines{ { a = "A4", kind = "entity", type = "character", name = "Hollis", quote = "Hollis met" },
         { a = "A4", kind = "entity", type = "character", name = "Ostrow", quote = "met Ostrow" } },
  lines{ { a = "A5", kind = "entity", type = "character", name = "Ostrow", quote = "Ostrow said nothing" } },
}
local im = A{ noun = "extract", action = "import", chunk = 1 }
has(im, "Imported 3 chapter(s)", "import runs over the whole book")
has(prompts[#prompts], "Ostrow [character, proposed", "the next chunk knows the name the last one proposed")
local ostrows = 0
for _ in (A{ noun = "proposal", action = "list", group = "ch03" }):gmatch("new character: Ostrow") do ostrows = ostrows + 1 end
ok(ostrows == 1, "a name is proposed once across chunks -- got " .. ostrows)
hasnt(A{ noun = "proposal", action = "list", group = "ch03" }, "new character: Hollis", "a canon name is not proposed")
ok(#EXTRACT == 0, "chapter 1's changed paragraph and chapter 3 were read")

-- ---- after a write, when the book asks for it ----------------------------------------------------------------------
put(B .. "/.boggart/story.json", manifest(',"extract":"after_write"'))
A{ noun = "plan", action = "expand", n = 1, id = "2", lines = "Moth asks who Hollis is." }
EXTRACT = { lines{ { a = "A6", kind = "entity", type = "character", name = "Hollis", quote = "Hollis" } } }
local w3 = A{ noun = "draft", action = "write", n = 1, text = "\"Who is Hollis?\" Moth asked." }
has(w3, "Extracted: read 1 paragraph(s)", "the write reads its paragraph back at once")
ok(#EXTRACT == 0, "with one extraction call")

-- ---- events covered: a finished beat that does not show its plan is a failed step -----------------------------------
-- B2 planned that Moth learns F1; neither of its paragraphs shows it
has(w3, "STEP FAILED: beat B2 does not cover 1 planned item(s)", "the write that finishes B2 says the step failed")
has(w3, "B2 plans 'moth learns F1' (K2)", "and what is missing")

A{ noun = "scene", action = "add", chapter = 7, title = "The Climb", pov = "moth", t = 8 }   -- S2
A{ noun = "beat", action = "add", scene = "S2", text = "Moth climbs to the station.", deltas = "moth moves to the station" }
A{ noun = "beat", action = "add", scene = "S2", text = "Moth rests." }
A{ noun = "scene", action = "plan", chapter = 7 }
local p7 = A{ noun = "plan", action = "show", n = 7 }
local b1 = p7:match("(%d+)%. Moth climbs")
local b2 = p7:match("(%d+)%. Moth rests")
A{ noun = "plan", action = "expand", n = 7, id = b1, lines = "Moth sits on the stair." }
A{ noun = "plan", action = "expand", n = 7, id = b2, lines = "Moth sleeps." }
EXTRACT = { "", "" }
REWRITES = { "Moth sat on the bottom stair and did not climb.", "Moth slept." }
local run7 = A{ noun = "draft", action = "run", n = 7, steps = 2 }
has(run7, "Stopped: beat B3 does not cover 1 planned item(s).", "a drafting run stops at a failed step")
ok(#REWRITES == 1, "and does not draft the next beat on a world the page never reached -- left " .. #REWRITES)

-- ---- the alias pre-sweep: BM25, then a model yes/no ----------------------------------------------------------------
local function last_anchor(n)
  local l = A{ noun = "anchor", action = "list", n = n }
  local id
  for a in l:gmatch("\n(A%d+) ") do id = a end
  return id
end
put(B .. "/chapters/04.md", "# Four\n\nCaptain Lind took the lift down to the station.\n")
local a4 = last_anchor(4)
CHECKS = { "YES" }
EXTRACT = { lines{ { a = a4, kind = "event", summary = "Lind goes down", deltas = { "Captain Lind moves to the station" },
                     quote = "took the lift down" } } }
local nck = #checked
local r4 = A{ noun = "extract", action = "run", n = 4 }
has(r4, "1 alias(es) confirmed", "an unknown name that BM25 finds is put to the model")
has(checked[nck + 1], "## Alias check", "as an alias question")
has(checked[nck + 1], "does \"Captain Lind\" refer to Vera Lind (character; also called Vera)", "about the BM25 hit")
has(prompts[#prompts], "Captain Lind = Vera Lind", "the extraction then knows the name")
local pl4 = A{ noun = "proposal", action = "list", group = "ch04" }
has(pl4, "alias: Captain Lind = Vera Lind (vera-lind)", "the alias is proposed with its evidence")
hasnt(pl4, "new character: Captain Lind", "and not proposed as a new character")
has(pl4, "Captain Lind moves to the station", "the event uses the name")
has(A{ noun = "proposal", action = "accept", group = "ch04" }, "vera-lind += Captain Lind", "accepting adds the alias")
ok(sm.state(book, "vera-lind", 4).place == "titan-station", "and the event lands on Vera")

put(B .. "/chapters/05.md", "# Five\n\nThey drank at the Brass Monkey until dawn.\n")
CHECKS = { "NO" }
EXTRACT = { "" }
nck = #checked
A{ noun = "extract", action = "run", n = 5 }
has(checked[nck + 1], "does \"Brass Monkey\" refer to Brass Key", "a BM25 hit on a different thing is asked about")
ok(#checked == nck + 1, "once: a no is remembered for the run -- got " .. (#checked - nck))
hasnt(A{ noun = "proposal", action = "list", group = "ch05" }, "alias:", "and a no proposes nothing")
local nfts = #checked
put(B .. "/chapters/05.md", "# Five\n\nThey drank at the Brass Monkey until dawn.\n\nNobody named Zebulon came.\n")
EXTRACT = { "" }
A{ noun = "extract", action = "run", n = 5 }
ok(#checked == nfts, "a name BM25 does not find costs no call -- got " .. (#checked - nfts))
ok(table.concat(sx.candidates("Nobody named Zebulon came, and Captain Lind's lamp."), "|") == "Nobody|Zebulon|Captain Lind",
  "candidates are capitalised runs: " .. table.concat(sx.candidates("Nobody named Zebulon came, and Captain Lind's lamp."), "|"))

-- ---- the canon fact check: new prose against canon facts on the same subject ---------------------------------------
put(B .. "/chapters/06.md", "# Six\n\nThe brass key was made of iron, and it opened the blue door.\n")
local a6 = last_anchor(6)
EXTRACT = { lines{
  { a = a6, kind = "fact", subject = "brass key", body = "The brass key opens the blue door.", quote = "it opened the blue door" },
  { a = a6, kind = "fact", subject = "brass key", body = "The brass key is made of iron.", quote = "made of iron" } } }
CHECKS = { 'CONTRADICTS F1: "it opened the blue door"', 'CONTRADICTS F1: "a quote that is not there"' }
nck = #checked
local r6 = A{ noun = "extract", action = "run", n = 6 }
has(checked[nck + 1], "## Canon check", "a new fact about a canon entity is checked")
has(checked[nck + 1], "F1: The brass key opens the red door.", "against the canon facts on its subject")
has(r6, "contradicts-fact:" .. a6 .. ":F1", "a contradiction the model can quote is a finding")
local c6 = 0
for _ in r6:gmatch("contradicts%-fact:") do c6 = c6 + 1 end
ok(c6 == 1, "an answer whose quote is not on the page is ignored -- got " .. c6)
has(A{ noun = "proposal", action = "list", group = "ch06" }, "contradicts canon F1: The brass key opens the red door.",
  "the proposal carries the contradiction")

-- ---- the POV-leak check by the model ------------------------------------------------------------------------------
A{ noun = "scene", action = "add", chapter = 8, title = "The Door", pov = "moth", t = 3 }
put(B .. "/chapters/08.md", "# Eight\n\nMoth went straight to the red door and fitted the key.\n")
EXTRACT = { "" }
CHECKS = { function(u)
  local id = u:match("%[(A%d+)%] Moth went")
  return id and ('LEAK F1 ' .. id .. ': "went straight to the red door"') or "NO"
end }
local r8 = A{ noun = "extract", action = "run", n = 8 }
local a8 = last_anchor(8)
has(r8, "pov-leak:" .. a8 .. ":F1", "the model's reading finds the POV acting on what he does not know")
has(r8, "moth at t=3, who does not know F1 yet", "said plainly")
has(r8, "\"went straight to the red door\"", "with the quote")
has(A{ noun = "detect", action = "run", kind = "extraction" }, "pov-leak:" .. a8 .. ":F1", "and it surfaces through detect")
put(B .. "/chapters/08.md", "# Eight\n\nMoth went straight to the red door and fitted the key.\n\nMoth hummed.\n")
EXTRACT = { "" }
nck = #checked
A{ noun = "extract", action = "run", n = 8, checks = false }
ok(#checked == nck, "checks=false makes no model check")
iserr(A{ noun = "extract", action = "run" }, "run needs a chapter")

-- ---- what somebody knows, in a model's own words ---------------------------------------------------------------------
put(B .. "/chapters/09.md", "# Nine\n\nMoth knew what the key was for. He knew the station had been sold, too.\n")
EXTRACT = { lines{
  { a = "A0", kind = "knows", holder = "Moth", fact = "F1", how = "told", quote = "Moth knew what the key was for" },
  { a = "A0", kind = "knows", holder = "Moth", fact = "Titan Station has been sold.", quote = "He knew the station had been sold" },
  { a = "A0", kind = "knows", holder = "Moth", fact = "F99", quote = "Moth knew what the key was for" } } }
CHECKS = {}
-- the anchor of the paragraph is only known once the prompt is made
local plain = sd.model_impl
sd.model_impl = function(system, user, o)
  local t, stop = plain(system, user, o)
  if system == sx.SYSTEM then t = t:gsub("A0", user:match("%[(A%d+)%] Moth knew") or "A0") end
  return t, stop
end
A{ noun = "extract", action = "run", n = 9 }
sd.model_impl = plain
has(prompts[#prompts], "## Known facts\n", "the prompt has the canon facts about who and what the paragraphs name")
has(prompts[#prompts], "F1: The brass key opens the red door.", "each with its id")
hasnt(prompts[#prompts], "The door is red.", "and none about anything else")
local p9 = A{ noun = "proposal", action = "list", group = "ch09" }
has(p9, "Moth learns F1 (The brass key opens the red door.)", "knowing a fact by its id is a learning")
has(p9, "fact: Titan Station has been sold.", "a new fact somebody knows is proposed as a fact")
has(p9, "(Titan Station has been sold.)", "and the learning with it")
hasnt(p9, "F99", "an id that is no fact is nothing")

io.write(string.format("story_extract: %d passed, %d failed\n", passed, failed))
if failed > 0 then os.exit(1) end
