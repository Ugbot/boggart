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
local EXTRACT, REWRITES, prompts = {}, {}, {}
sd.model_impl = function(system, user)
  prompts[#prompts + 1] = user
  if system == sx.SYSTEM then return table.remove(EXTRACT, 1) or "", "end_turn" end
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
has(pl, "new character: Hollis", "a new name is proposed")
has(pl, "evidence chapters/01.md:5: \"a stranger named Hollis\"", "with its evidence")
has(pl, "fact: Hollis keeps the red door.", "a new fact is proposed")
hasnt(pl, "Moth runs", "an item whose quote is not on the page is not proposed")
hasnt(pl, "new character: Vera", "a known name is not proposed again")
local dt = A{ noun = "detect", action = "run", kind = "extraction" }
has(dt, "3 finding(s)", "the findings surface through detect")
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

iserr(A{ noun = "extract", action = "run" }, "run needs a chapter")

io.write(string.format("story_extract: %d passed, %d failed\n", passed, failed))
if failed > 0 then os.exit(1) end
