-- story_play.lua -- "Play this scene" (docs/story-play.md): one character is
-- the player's, a (fake) model plays the rest of the cast with choices; code
-- checks what the model claims happened against the session's own world;
-- the session saves, resumes, renders as text or a VN script, and reaches
-- canon only as a proposal the author accepts.
-- ctest reuses HOME per suite: start from empty st_* tables.
for _, t in ipairs{ "st_entity", "st_alias", "st_event", "st_delta", "st_fact", "st_knows", "st_promise",
                    "st_exemption", "st_proposal", "st_change", "st_seq", "st_fts",
                    "st_dimension", "st_ledger", "st_assumption", "st_rule", "st_scene", "st_beat" } do
  bog.db:run("DROP TABLE IF EXISTS " .. t)
end
local sm, sc, sp = require("story.model"), require("story.core"), require("story.play")
local sbk = require("story.book")
local json = require("json")
local passed, failed = 0, 0
local function ok(c, n) if c then passed = passed + 1 else failed = failed + 1; io.write("FAIL: ", n, "\n") end end
local function has(s, needle, n) ok(type(s) == "string" and s:find(needle, 1, true) ~= nil, n .. " -- got: " .. tostring(s)) end
local function hasnt(s, needle, n) ok(type(s) == "string" and s:find(needle, 1, true) == nil, n .. " -- got: " .. tostring(s)) end
local function iserr(s, n) ok(type(s) == "string" and s:find("^Error:") ~= nil, n .. " -- got: " .. tostring(s)) end

local base = os.getenv("HOME") .. "/stp-book-" .. tostring(os.time())
local B, i = base, 0
while sys.stat(B) do i = i + 1; B = base .. "-" .. i end
sys.mkdir_p(B .. "/.boggart")
local f = io.open(B .. "/.boggart/story.json", "w"); f:write('{"title":"Play Test"}'); f:close()
local book = sbk.load(B).name

local function A(a) a.book = B; a._author = true; return sc.call(a) end
local function Mdl(a) a.book = B; return sc.tool.run(a) end

-- ---- the world and the scene ---------------------------------------------------------------------------
A{ noun = "entity", action = "add", kind = "character", name = "Vera Lind", aliases = "Vera" }
A{ noun = "entity", action = "add", kind = "character", name = "Moth" }
A{ noun = "entity", action = "add", kind = "character", name = "Guild Master" }
A{ noun = "entity", action = "add", kind = "place", name = "Titan Station", aliases = "the station" }
A{ noun = "entity", action = "add", kind = "place", name = "The Archive" }
A{ noun = "entity", action = "add", kind = "item", name = "Brass Key", aliases = "the key" }
A{ noun = "event", action = "add", t = 1, summary = "Arrivals", deltas = "move vera to the station; move moth to the station" }
A{ noun = "event", action = "add", t = 2, summary = "Vera pockets the key", deltas = "vera acquires the key" }
A{ noun = "fact", action = "add", body = "Moth owes the Guild a fortune.", subject = "moth", visibility = "secret" }
has(A{ noun = "scene", action = "add", chapter = 1, title = "The Red Door", summary = "Vera shows Moth the key.",
       pov = "vera", place = "titan-station", cast = "moth", t = 3 }, "scene added: S1", "a scene to play")

-- ---- a scripted model ------------------------------------------------------------------------------------
local replies, packets = {}, {}
sp.model_impl = function(system, user)
  packets[#packets + 1] = user
  ok(system:find("Never speak or act for the player", 1, true) ~= nil, "the model is told the player's part is not its own")
  return table.remove(replies, 1) or "{}", "end_turn"
end

-- ---- start ----------------------------------------------------------------------------------------------
iserr(A{ noun = "play", action = "start", scene = "S1", as = "Guild Master" }, "a character not in the scene cannot be played")
iserr(A{ noun = "play", action = "start", scene = "S9", as = "vera" }, "an unknown scene is refused")
replies[1] = json.encode({
  narration = "The station hums. Moth leans on the rail.",
  lines = { { speaker = "Moth", text = "You said you had something." },
            { speaker = "Vera", text = "I do." },
            { speaker = "Guild Master", text = "Hand it over." } },
  choices = { "Show Moth the key", "Say nothing" }, changes = {} })
local st1 = A{ noun = "play", action = "start", scene = "S1", as = "vera" }
has(st1, "Play P1: scene S1 \"The Red Door\", you are Vera Lind.", "a session starts")
has(st1, "Moth: \"You said you had something.\"", "the model plays the rest of the cast")
has(st1, "1. Show Moth the key", "and offers choices")
has(st1, "[dropped] a line written for the player's character", "a line for the player's character is dropped")
has(st1, "[dropped] Guild Master is not in this scene", "a speaker who is not present is dropped")
hasnt(st1, "Vera Lind: \"I do.\"", "and never shown as said")
has(packets[1], "Open the scene.", "the opening asks for the scene to open")
has(packets[1], "vera-lind (Vera Lind) [PLAYER]: at titan-station; holds brass-key", "the session world is seeded from the plan")
has(packets[1], "does NOT yet know", "the drafter's leak guard comes with the context")
ok(sys.stat(B .. "/.boggart/story/play/P1.json") ~= nil, "the session is saved")

-- ---- a turn: choices, changes checked against the session's world --------------------------------------
replies[1] = json.encode({
  narration = "Vera opens her hand. Moth's eyes go to the key.",
  lines = { { speaker = "moth", text = "That's not yours to give." } },
  choices = { "Follow Moth", "Stay" },
  changes = { "moth acquires the key", "vera loses the key", "moth acquires the key",
              "move moth to The Archive", "move moth to vera", "create dragon", "nonsense here" } })
local t2 = A{ noun = "play", action = "turn", id = "P1", choice = 1 }
has(packets[2], "The player (vera-lind) does: Show Moth the key", "a choice becomes the player's action")
has(packets[2], "Moth: \"You said you had something.\"", "the model sees the session so far")
has(t2, "[refused] moth acquires the key -- moth cannot take brass-key: vera-lind holds it", "taking a held item is refused")
has(t2, "[world] vera-lind loses brass-key", "a hand-over applies in order")
has(t2, "[world] moth acquires brass-key", "so the second take succeeds")
has(t2, "[world] move moth to archive", "a move applies")
has(t2, "is a character, not a place", "moving to a non-place is refused")
has(t2, "play cannot create entities", "play does not build the world")
has(t2, "cannot read delta", "an unreadable change is refused")
ok(sm.holder(book, "brass-key", 9) == "vera-lind", "canon is untouched by play")
iserr(A{ noun = "play", action = "turn", id = "P1", choice = 7 }, "a choice that was not offered is refused")
iserr(A{ noun = "play", action = "turn", id = "P1" }, "a turn needs an action")

-- ---- resume: a fresh load renders the same session ------------------------------------------------------
package.loaded["story.play"] = nil
local sp2 = require("story.play")
sp2.model_impl = sp.model_impl
local shown = A{ noun = "play", action = "show", id = "P1" }
has(shown, "> Vera Lind: Show Moth the key", "text mode shows the player's moves")
has(shown, "1. Follow Moth", "and the open choices, after a reload")
local vn = A{ noun = "play", action = "show", id = "P1", mode = "vn" }
has(vn, "scene titan-station", "VN mode opens on the place")
has(vn, "show moth\nsay moth \"You said you had something.\"", "shows a speaker before their first line")
has(vn, "player vera-lind \"Show Moth the key\"", "marks the player's moves")
has(vn, "state \"moth acquires brass-key\"", "and the world changes")
has(vn, "menu:\n  1 \"Follow Moth\"", "and ends on the menu")

-- ---- the model may play too, and say the scene is over ---------------------------------------------------
replies[1] = json.encode({ narration = "Moth pockets the key and is gone.", choices = {}, changes = { "moth field=nervous" }, ["end"] = true })
local t3 = Mdl{ noun = "play", action = "turn", id = "P1", say = "I let him go." }
has(t3, "The scene has ended", "the model can end the scene")
iserr(A{ noun = "play", action = "turn", id = "P1", say = "Wait." }, "an ended session takes no more turns")
has(A{ noun = "play", action = "list" }, "P1  scene S1 as vera-lind  3 turns  4 changes  [ended]", "play list")
has(A{ noun = "play", action = "show", id = "P1", mode = "vn" }, "\nend", "an ended VN script ends")

-- ---- review and propose: canon only by the author's accept -------------------------------------------------
local rv = A{ noun = "play", action = "review", id = "P1" }
has(rv, "turn 2: vera-lind loses brass-key", "review lists the changes by turn")
has(rv, "turn 3: moth field=nervous", "including fields set in play")
has(rv, "Refused or dropped:", "and what was refused")
has(rv, "story play propose id=P1", "and how to offer them")
local pr = Mdl{ noun = "play", action = "propose", id = "P1" }
has(pr, "Proposed Q", "the session becomes a proposal")
ok(sm.holder(book, "brass-key", 9) == "vera-lind", "still nothing in canon")
has(A{ noun = "proposal", action = "list", group = "play-P1" }, "played scene S1 as vera-lind", "it is listed for the author")
iserr(A{ noun = "play", action = "propose", id = "P1" }, "a session is proposed once")
has(A{ noun = "proposal", action = "accept", group = "play-P1" }, "accepted", "the author accepts")
ok(sm.holder(book, "brass-key", 9) == "moth", "now canon has the key with Moth")
ok(sm.state(book, "moth", 9).place == "archive", "and Moth in the archive")

-- ---- branch: another future from turn N, replayed, not re-asked --------------------------------------------
iserr(A{ noun = "play", action = "branch", id = "P1", turn = 0 }, "a branch needs a turn that exists")
iserr(A{ noun = "play", action = "branch", id = "P1", turn = 4 }, "and not past the last one")
local asked = #packets
local br = A{ noun = "play", action = "branch", id = "P1", turn = 2 }
has(br, "Play P2: branched from P1 after turn 2", "a branch is a new session")
has(br, "1. Follow Moth", "offering the kept turn's choices again")
ok(#packets == asked, "branching replays the kept turns without a model call")
local p2 = sp2.load(sbk.load(B), "P2")
ok(#p2.turns == 2 and p2.parent == "P1" and p2.branch_turn == 2, "it keeps turns 1..2 and knows its parent")
ok(p2.world.holds["brass-key"] == "moth" and p2.world.place["moth"] == "archive", "the replayed world has turn 2's changes")
ok(p2.world.fields["moth"] == nil, "and not turn 3's")
ok(#p2.changes == 3, "only the kept turns' changes: " .. #p2.changes)
has(A{ noun = "play", action = "show", id = "P2" }, "[refused] moth acquires the key", "refusals on kept turns stay visible")
has(A{ noun = "play", action = "list" }, "P2  scene S1 as vera-lind  2 turns  3 changes  [open]  branch of P1@2", "list shows the branch")
local p1 = sp2.load(sbk.load(B), "P1")
ok(#p1.turns == 3 and p1.status == "ended", "the parent is left as it was")

-- ---- knowledge in play: "X learns F", checked, then proposed ------------------------------------------------
replies[1] = json.encode({
  narration = "Moth stops at the archive door. \"I owe them,\" he says.",
  lines = { { speaker = "moth", text = "More than I can pay." } }, choices = { "Ask how much" },
  learns = { "vera learns F1 from moth", "vera learns F1", "Guild Master learns F1", "vera learns F99",
             "moth learns F1 from Guild Master", "gibberish" } })
local t4 = A{ noun = "play", action = "turn", id = "P2", choice = 1 }
has(packets[#packets], "The player (vera-lind) does: Follow Moth", "the branch plays on from its own menu")
has(t4, "[learns] vera-lind learns F1 from moth", "a character learns a fact in play")
has(t4, "vera-lind already learned F1 in this session", "but only once")
has(t4, "guild-master is not in this scene", "only someone present learns")
has(t4, "no fact F99", "only facts that exist")
has(t4, "guild-master is not in this scene to tell it", "and only someone present tells")
has(t4, "cannot read learning", "an unreadable learning is refused")
has(A{ noun = "play", action = "show", id = "P2", mode = "vn" }, "learn \"vera-lind learns F1 from moth\"", "VN scripts carry learnings")
has(A{ noun = "play", action = "review", id = "P2" }, "turn 3: vera-lind learns F1 from moth", "review lists what was learned")
ok(#sm.known(book, "vera-lind", 9) == 0, "canon knowledge is untouched by play")
-- replaying a branch re-checks learnings too: a learning already made earlier is not learned twice
local br3 = A{ noun = "play", action = "branch", id = "P2", turn = 3 }
has(br3, "Play P3: branched from P2 after turn 3", "a branch of a branch")
local p3 = sp2.load(sbk.load(B), "P3")
ok(#p3.learns == 1 and p3.learns[1].fact == "F1" and p3.learns[1].from == "moth", "the learning is replayed")
local pr2 = Mdl{ noun = "play", action = "propose", id = "P2" }
has(pr2, "vera-lind learns F1 from moth", "the learning is proposed")
has(pr2, "moth acquires brass-key", "with the branch's own world changes")
has(A{ noun = "proposal", action = "accept", group = "play-P2" }, "accepted", "the author accepts the branch")
local kn = sm.known(book, "vera-lind", 9)
ok(#kn == 1 and kn[1].fact == "F1" and kn[1].how == "told" and kn[1].from_entity == "moth", "now canon has Vera knowing F1, told by Moth")
-- a learning already in canon is refused in a new session
local p3t = A{ noun = "play", action = "review", id = "P3" }
has(p3t, "turn 3: vera-lind learns F1 from moth", "P3 was replayed before the accept")
replies[1] = json.encode({ narration = "Again.", learns = { "vera learns F1" } })
has(A{ noun = "play", action = "turn", id = "P3", say = "Tell me again." }, "vera-lind already knows F1", "what canon now has is not learned again")
has(A{ noun = "play", action = "branch", id = "P3", turn = 3 }, "already knows F1", "a replay against newer canon refuses what is now known")

-- ---- draft: the transcript told once as manuscript prose, outside the manuscript ----------------------------
local drafted
sp.model_impl = function(system, user)
  drafted = { system = system, user = user }
  return "```\n# Scene\nVera opened her hand. The key lay there, brass and warm.\n```", "end_turn"
end
local dr = A{ noun = "play", action = "draft", id = "P1" }
has(dr, "Draft of P1 (scene S1, 11 words) saved to .boggart/story/play/P1.draft.md", "a session drafts to a file")
has(dr, "Vera opened her hand.", "the prose is shown, cleaned of fences and headings")
hasnt(dr, "# Scene", "headings are stripped")
has(drafted.system, "manuscript prose", "the model is asked for prose")
has(drafted.user, "PLAYER (Vera Lind): Show Moth the key", "the whole transcript goes in, the player's moves included")
has(drafted.user, "Moth: \"You said you had something.\"", "with the lines the cast spoke")
has(drafted.user, "[what changed] moth acquires brass-key", "and the kept world changes")
hasnt(drafted.user, "I do.", "but not lines that were dropped")
hasnt(drafted.user, "create dragon", "or changes that were refused")
has(drafted.user, "does NOT yet know", "with the scene's leak guard")
local df = io.open(B .. "/.boggart/story/play/P1.draft.md"):read("a")
has(df, "brass and warm.", "the draft file holds the prose")
ok(sp2.load(sbk.load(B), "P1").draft == ".boggart/story/play/P1.draft.md", "the session records its draft")
do -- a turn taken while the model writes the draft
  local writes = sp.model_impl
  local had = #sp2.load(sbk.load(B), "P1").turns
  sp.model_impl = function(system, user)
    local sb1 = sbk.load(B)
    local mid = sp2.load(sb1, "P1")
    mid.turns[#mid.turns + 1] = { n = #mid.turns + 1, player = "Wait.", narration = "She waits.", lines = {}, choices = {} }
    sp2.save(sb1, mid)
    return writes(system, user)
  end
  has(A{ noun = "play", action = "draft", id = "P1" }, "the last 1 turn of it is not in it", "the draft says what it missed")
  local now = sp2.load(sbk.load(B), "P1")
  ok(#now.turns == had + 1 and now.draft ~= nil, "and the turn is kept -- got " .. #now.turns .. " of " .. had + 1)
end
iserr(A{ noun = "play", action = "draft", id = "P9" }, "an unknown session cannot be drafted")
sp.model_impl = function() return "  ", "end_turn" end
iserr(A{ noun = "play", action = "draft", id = "P1" }, "an empty reply is not a draft")

-- ---- voices=each: a call per character present, told only what that character knows --------------------------
A{ noun = "entity", action = "add", kind = "character", name = "Ines", body = "The station's bookkeeper." }
A{ noun = "entity", action = "add", kind = "character", name = "Rook", body = "A smuggler." }
A{ noun = "entity", action = "add", kind = "item", name = "Ledger" }
A{ noun = "event", action = "add", t = 10, summary = "Ines has the ledger", deltas = "ines acquires ledger" }
local function fact(a) a.noun, a.action = "fact", "add"; return assert(A(a):match("fact added: (F%d+)")) end
local INES = fact{ body = "Ines forged the harbour accounts.", subject = "ines", visibility = "secret" }
local ROOK = fact{ body = "Rook sank the Marigold.", subject = "rook", visibility = "secret" }
local NOBODY = fact{ body = "The harbour master is dead.", visibility = "secret" }
local OPEN = fact{ body = "The harbour freezes in winter." }
A{ noun = "knows", action = "add", holder = "ines", fact = INES, t = 5 }
A{ noun = "knows", action = "add", holder = "rook", fact = ROOK, t = 5 }
local added = A{ noun = "scene", action = "add", chapter = 2, title = "The Count", summary = "Rook will betray them both.",
  goal = "Expose the forgery.", pov = "vera", place = "titan-station", cast = "ines,rook", t = 20 }
local SC = assert(added:match("scene added: (S%d+)"), added)

-- by_name[who] answers for that character; calls records who was asked, in order, and what they were told
local by_name, calls = {}, {}
local function scripted(system, user, opts)
  local who = user:match("^## You are ([^\n]+)")
  calls[#calls + 1] = { who = who, user = user, system = system, model = opts.model }
  local r = by_name[who]
  if type(r) == "function" then r = r() end
  return type(r) == "table" and json.encode(r) or r or "{}", "end_turn"
end
sp.model_impl = scripted
iserr(A{ noun = "play", action = "start", scene = SC, as = "vera", voices = "many" }, "voices is one or each")
by_name = {
  Ines = { action = "Ines shuts the ledger.", say = "We are closed.", choices = { "Ask to see the book" } },
  Rook = { action = "Rook laughs.", say = "Since when?", choices = { "Look at Rook" },
           changes = { "rook acquires ledger", "ines loses ledger", "vera-lind loses brass-key", "end vera-lind" },
           lines = { { speaker = "Ines", text = "I confess." } }, tells = { INES .. " to vera" } },
}
local e1 = A{ noun = "play", action = "start", scene = SC, as = "vera", voices = "each" }
local PE = assert(e1:match("Play (P%d+)"), e1)
has(e1, "Each character answers for themselves", "voices=each starts a session with a voice per character")
ok(#calls == 2 and calls[1].who == "Ines" and calls[2].who == "Rook", "one call per character present, none for the player's")
local toI, toR = calls[1].user, calls[2].user
has(toI, "The station's bookkeeper.", "an actor gets their own profile")
has(toI, INES .. ": Ines forged the harbour accounts.", "and what they know")
has(toI, "You hold: Ledger (ledger).", "and what they hold")
has(toI, "Vera Lind (vera-lind, the player's character)", "and who is with them")
hasnt(toI, "Marigold", "but not another character's secret")
hasnt(toI, "smuggler", "nor another's profile")
has(toR, ROOK .. ": Rook sank the Marigold.", "each knows their own")
hasnt(toR, "forged", "and not the other's")
for _, c in ipairs(calls) do
  has(c.user, OPEN .. ": The harbour freezes in winter. (common knowledge)", "public facts are known to all")
  hasnt(c.user, "harbour master is dead", "a secret nobody holds is in no packet, not even as something to keep quiet")
  hasnt(c.user, "betray", "the scene's plan is not told to its cast")
  hasnt(c.user, "Expose", "nor its goal")
end
has(toR, "Ines: \"We are closed.\"", "a later actor hears the earlier one this turn")
hasnt(toI, "Since when?", "and not the other way round")
has(e1, "Ines shuts the ledger. Rook laughs.", "what each did reads as the narration")
has(e1, "1. Ask to see the book\n  2. Look at Rook", "choices come from every voice")
has(e1, "[refused] ines loses ledger -- rook cannot act for ines", "an actor cannot act for another")
has(e1, "[refused] rook acquires ledger", "nor take what another holds")
has(e1, "[refused] end vera-lind", "nor end the player's character")
has(e1, "[dropped] rook spoke for Ines", "nor speak for another")
has(e1, "[refused] " .. INES .. " to vera -- rook does not know " .. INES, "nor tell what they do not know")

-- telling: the listener, and only the listener, has the fact in their next call
by_name = { Ines = { say = "I changed the figures.", tells = { INES .. " to rook", INES .. " to rook" } }, Rook = {} }
calls = {}
local e2 = A{ noun = "play", action = "turn", id = PE, choice = 1 }
has(calls[1].user, "## Just now\nVera Lind: Ask to see the book", "an actor sees what the player just did")
has(calls[1].user, "## What you have seen and heard\nInes shuts the ledger.", "and the session so far")
has(e2, "[learns] rook learns " .. INES .. " from ines", "a fact told is learned")
hasnt(e2, "[refused]", "saying it twice is only talk")
has(calls[2].user, INES .. ": Ines forged the harbour accounts.", "the listener knows it from then on")

-- one actor failing: the others play on, and the turn says who was silent
by_name = { Ines = function() error("overloaded") end, Rook = { say = "Cat got your tongue?", ["end"] = true } }
calls = {}
local e3 = A{ noun = "play", action = "turn", id = PE, say = "Well?" }
has(e3, "Rook: \"Cat got your tongue?\"", "the others answer when one fails")
has(e3, "[no answer] Ines -- ", "and the failure is on the turn")
has(e3, "Next: story play turn", "one voice cannot end the scene for all")
has(A{ noun = "play", action = "review", id = PE }, "turn 3: no answer from ines", "the review lists it too")
-- nobody answering is a failed turn, not an empty one
by_name = { Ines = function() error("overloaded") end, Rook = "  " }
iserr(A{ noun = "play", action = "turn", id = PE, say = "Hello?" }, "no answer from anyone fails the turn")
ok(#sp2.load(sbk.load(B), PE).turns == 3, "and leaves the session as it was")

-- resume: every turn plays from the saved file alone, so what the file holds is
-- what a new process would go on from
ok(sp2.load(sbk.load(B), PE).voices == "each", "the saved session records its mode")
by_name = { Ines = { say = "I am leaving.", changes = { "move ines to archive" } }, Rook = { say = "Good." } }
calls = {}
local e4 = A{ noun = "play", action = "turn", id = PE, say = "Go on." }
ok(#calls == 2, "a resumed session still asks each character")
hasnt(calls[1].user, "Marigold", "isolation holds after a resume")
has(calls[2].user, INES .. ": Ines forged", "and what was learned in play is kept")
has(calls[2].user, "Rook: \"Cat got your tongue?\"", "with what was heard")
has(e4, "[world] move ines to archive", "a character can leave")
-- someone who left neither answers nor hears
by_name = { Rook = { say = "Now we can talk.", tells = { ROOK .. " to ines" } } }
calls = {}
local e5 = A{ noun = "play", action = "turn", id = PE, say = "She is gone." }
ok(#calls == 1 and calls[1].who == "Rook", "a character who left is not asked")
hasnt(calls[1].user, "With you: Ines", "nor listed as present")
has(e5, "ines is not there to hear it", "nor told anything")
by_name = { Rook = { say = "Follow her?", changes = { "move vera-lind to archive" } } }
A{ noun = "play", action = "turn", id = PE, say = "I go after her." }
by_name, calls = { Ines = { say = "You again." } }, {}
A{ noun = "play", action = "turn", id = PE, say = "Wait." }
ok(#calls == 1 and calls[1].who == "Ines", "the player's move changes who answers")
hasnt(calls[1].user, "Now we can talk.", "and what was said while she was away is not told to her")
has(calls[1].user, "Rook: \"Good.\"", "though what she was there for is")

-- a branch keeps the mode; one call for the cast stays the default
local eb = A{ noun = "play", action = "branch", id = PE, turn = 3 }
local PB = assert(eb:match("Play (P%d+)"), eb)
has(eb, "[no answer] Ines", "a branch keeps who was silent")
by_name, calls = { Ines = { say = "Still here." }, Rook = {} }, {}
A{ noun = "play", action = "turn", id = PB, say = "And?" }
ok(#calls == 2, "a branch keeps a voice each")
has(calls[1].user, "Ines shuts the ledger.", "with each character's own past")
has(A{ noun = "play", action = "list" }, "a voice each", "the list says which sessions have it")
local n1 = 0
sp.model_impl = function(system) n1 = n1 + 1; ok(system == sp.SYSTEM, "the default is one call for the whole cast"); return "{}", "end_turn" end
A{ noun = "play", action = "start", scene = SC, as = "vera" }
ok(n1 == 1, "and one call only")

-- a model call takes time, and somebody else can play meanwhile: two scenes
-- opened together are two sessions, and a turn never writes over another
local inner
sp.model_impl = function()
  if inner then local f = inner; inner = nil; f() end
  return '{"narration":"Rain."}', "end_turn"
end
local first
inner = function() first = A{ noun = "play", action = "start", scene = SC, as = "vera" } end
local second = A{ noun = "play", action = "start", scene = SC, as = "vera" }
ok(first:match("Play (P%d+)") and first:match("Play (P%d+)") ~= second:match("Play (P%d+)"), "two scenes opened together have an id each")
local PT = second:match("Play (P%d+)")
inner = function() A{ noun = "play", action = "turn", id = PT, say = "I go first." } end
has(A{ noun = "play", action = "turn", id = PT, say = "I go second." }, "went on while this turn was being answered", "the later turn is refused")
local pt = A{ noun = "play", action = "show", id = PT }
has(pt, "I go first.", "the turn that was kept stays")
hasnt(pt, "I go second.", "and the other is not there")
inner = function() A{ noun = "play", action = "end", id = PT } end
has(A{ noun = "play", action = "turn", id = PT, say = "Wait." }, "went on while", "nor is a scene that was ended opened again")

io.write(string.format("story_play: %d passed, %d failed\n", passed, failed))
if failed > 0 then os.exit(1) end
