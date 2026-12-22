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
iserr(A{ noun = "play", action = "draft", id = "P9" }, "an unknown session cannot be drafted")
sp.model_impl = function() return "  ", "end_turn" end
iserr(A{ noun = "play", action = "draft", id = "P1" }, "an empty reply is not a draft")

io.write(string.format("story_play: %d passed, %d failed\n", passed, failed))
if failed > 0 then os.exit(1) end
