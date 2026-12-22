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

io.write(string.format("story_play: %d passed, %d failed\n", passed, failed))
if failed > 0 then os.exit(1) end
