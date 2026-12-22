-- story_views: the story model's views (milestone M6, BSTORY-7). One model per
-- screen in lua/story/view.lua -- the bible, a character as of a story time,
-- the timeline, scenes and beats, findings and proposals -- rendered by /story
-- in the TUI and drawn by the studio's Story tab from the same tables.
-- ctest reuses HOME per suite: start from empty st_* tables.
for _, t in ipairs{ "st_entity", "st_alias", "st_event", "st_delta", "st_fact", "st_knows", "st_promise",
                    "st_exemption", "st_proposal", "st_change", "st_seq", "st_fts",
                    "st_dimension", "st_ledger", "st_assumption", "st_rule", "st_scene", "st_beat" } do
  bog.db:run("DROP TABLE IF EXISTS " .. t)
end
local sc, sv = require("story.core"), require("story.view")
local passed, failed = 0, 0
local function ok(c, n) if c then passed = passed + 1 else failed = failed + 1; io.write("FAIL: ", n, "\n") end end
local function has(s, needle, n) ok(type(s) == "string" and s:find(needle, 1, true) ~= nil, n .. " -- got: " .. tostring(s)) end
local function hasnt(s, needle, n) ok(type(s) == "string" and s:find(needle, 1, true) == nil, n .. " -- got: " .. tostring(s)) end

local base = os.getenv("HOME") .. "/stv-book-" .. tostring(os.time())
local B, i = base, 0
while sys.stat(B) do i = i + 1; B = base .. "-" .. i end
sys.mkdir_p(B .. "/.boggart")
local f = io.open(B .. "/.boggart/story.json", "w"); f:write('{"title":"Views Test"}'); f:close()
local function A(a) a.book = B; a._author = true; return sc.call(a) end
local function Mdl(a) a.book = B; return sc.tool.run(a) end
local function cmd(s, w) return sv.command(s .. " book=" .. B, w or 100, { author = true }) end

A{ noun = "entity", action = "add", kind = "character", name = "Vera Lind", aliases = "Vera" }
A{ noun = "entity", action = "add", kind = "character", name = "Moth" }
A{ noun = "entity", action = "add", kind = "place", name = "Titan Station", aliases = "the station" }
A{ noun = "entity", action = "add", kind = "item", name = "Brass Key", aliases = "the key" }
A{ noun = "event", action = "add", t = 1, summary = "Arrivals", deltas = "move vera-lind to titan-station; move moth to titan-station" }
A{ noun = "event", action = "add", t = 2, summary = "Vera pockets the key", deltas = "vera-lind acquires brass-key" }
A{ noun = "event", action = "add", t = 5, summary = "Moth snatches the key", deltas = "moth acquires brass-key" }   -- E3: a slip
A{ noun = "fact", action = "add", body = "The brass key opens the red door.", subject = "brass-key", visibility = "secret" }
A{ noun = "knows", action = "add", holder = "moth", fact = "F1", t = 4, how = "told", from = "vera" }

-- ---- the bible: entities by kind, with state as of a story time ------------------------------------
local bm = assert(sv.bible_model(B))
ok(bm.count == 4, "four entities in the bible")
ok(bm.groups[1].kind == "character" and #bm.groups[1].rows == 2, "characters first")
local bible = cmd("bible")
has(bible, "Characters  2", "the bible groups by kind")
has(bible, "Vera Lind  (vera-lind)  aka Vera", "a name, its id and its aliases")
has(bible, "held by moth", "the key's holder now")
local early = cmd("bible @2")
has(early, "as of t=2", "@t sets the story time")
has(early, "held by vera-lind", "and the state is the state then")

-- ---- one character, as of a story time ----------------------------------------------------------------
local m3 = assert(sv.character_model(B, "moth", 3))
ok(#m3.knows == 0 and #m3.unknown == 1, "at t=3 Moth does not yet know the secret")
local m5 = assert(sv.character_model(B, "moth", 5))
ok(#m5.knows == 1 and #m5.unknown == 0, "by t=5 he has been told")
local ch = cmd("char vera @2")
has(ch, "Vera Lind  (vera-lind, character)  as of t=2", "a character resolved by alias, as of t")
has(ch, "at titan-station · holds brass-key", "where she is and what she carries")
has(ch, "Does NOT yet know  1", "the leak guard: the secret she has not learned")
has(ch, "t=2      E2   vera-lind acquires brass-key", "her history up to then")
hasnt(ch, "E3", "nothing after t=2")
has(cmd("char nobody"), "story:", "an unknown name says so")

-- ---- timeline, scenes and beats ----------------------------------------------------------------------------
local tl = cmd("timeline")
has(tl, "t=1      E1   Arrivals", "events in story-time order")
has(tl, "vera-lind → titan-station", "with their deltas")
A{ noun = "scene", action = "add", chapter = 1, title = "The Red Door", pov = "vera", place = "titan-station", t = 6 }
A{ noun = "beat", action = "add", scene = "S1", text = "Vera finds the door.", deltas = "move vera to titan-station" }
has(cmd("timeline"), "Planned (not yet written)", "the plan's events come after canon")
local scn = cmd("scenes")
has(scn, "Chapter 1", "scenes by chapter")
has(scn, "S1  The Red Door", "a scene with its title")
has(scn, "B1 [beat] Vera finds the door.", "and its beats")

-- ---- findings and proposals ------------------------------------------------------------------------------
local fm = assert(sv.findings_model(B))
ok(fm.errors >= 1, "the slip is an error")
local fd = cmd("findings")
has(fd, "two-holders:E3", "the detectors' findings")
has(fd, "/story detect fix key=two-holders:E3", "with the command that proposes the fix")
has(cmd("proposals"), "0 pending", "no proposals yet")
Mdl{ noun = "entity", action = "add", kind = "character", name = "Irina", group = "ch03" }
local pr = cmd("proposals")
has(pr, "1 pending", "a model write is a proposal")
has(pr, "ch03 / entity", "grouped as it is decided")

-- ---- @ takes a scene or a chapter, not only a story time ---------------------------------------------------
has(cmd("bible @S1"), "as of S1 (t=6)", "@S1 is the scene's story time")
has(cmd("char moth @ch1"), "as of the end of chapter 1 (t=6)", "@ch1 is where chapter 1 leaves the world")
has(cmd("char moth @ch1"), "holds brass-key", "and the state is the state then")
has(cmd("bible @S9"), "story: no scene S9", "an unknown scene says so")
has(cmd("bible @ch9"), "chapter 9 has no scenes", "a chapter with no scenes says so")
has(cmd("bible @soon"), "is not a story time, a scene (S3) or a chapter (ch7)", "and anything else")
local bm2 = assert(sv.bible_model(B, "ch1"))
ok(bm2.at == 6, "the model resolves @ the same way for the studio")

-- ---- the context inspector as a view -----------------------------------------------------------------------
local cx = cmd("context S1")
has(cx, "context for S1  The Red Door", "the context view names its scene")
has(cx, "POV vera-lind", "with its POV")
has(cx, "Tier 1  always", "tier by tier")
has(cx, "Tier 2  pinned to this scene", "every tier")
has(cx, "✓ kept", "each item with its fate")
has(cx, "scene S1 — the scene being drafted", "and why it is there")
has(cmd("context B1"), "context for S1  The Red Door, beat B1", "a beat opens its scene's context")
has(cmd("context"), "story: /story context <S1|B4>", "it needs a scene")
has(cmd("context show scene=S1"), "Context for S1", "context show still reaches the tool's inspector")
local cm = assert(sv.context_model(B, "S1"))
ok(cm.kept >= 1 and #cm.tiers == 6, "the model: six tiers and what was kept")

-- ---- the edits view: span edits and redos as a review queue (BSTORY-2, M6 for M5) ----------------------------
has(cmd("edits"), "No edits.", "no edits yet")
sys.mkdir_p(B .. "/chapters")
local cf = io.open(B .. "/chapters/01.md", "w")
cf:write("# One\n\nThe corridor smelled of rust.\n\nVera found the red door.\n\nNobody spoke.\n"); cf:close()
local CP = "chapters/01.md"
has(Mdl{ noun = "draft", action = "redo", path = CP, span = "A3", text = "Nobody said a word." }, "Pending as ED1", "a model redo")
has(Mdl{ noun = "draft", action = "redo", path = CP, span = "A1", text = "The corridor smelled of rust and rain." },
  "Pending as ED2", "another")
A{ noun = "rule", action = "add", body = "No portals in this book.", test = "forbid portal", severity = "error" }
has(Mdl{ noun = "draft", action = "redo", path = CP, span = "A2", text = "She found a portal." }, "REJECTED", "a rejected one")
A{ noun = "edit", action = "apply", id = "ED2" }
local em = assert(sv.edits_model(B))
ok(em.pending == 1 and em.applied == 1 and em.rejected == 1, "the counts by status")
ok(em.rows[1].id == "ED1" and em.rows[#em.rows].id == "ED2", "pending first, decided last")
local ev = cmd("edits")
has(ev, "1 pending, 0 stale, 1 rejected, 1 applied", "the edits view counts them")
has(ev, "◐ ED1  pending redo  chapters/01.md A3  2 -> 4 words", "a pending edit: glyph, status, op, span, size")
has(ev, "    - Nobody spoke.", "with what it replaces")
has(ev, "    + Nobody said a word.", "and what it writes")
has(ev, "apply: /story edit apply id=ED1", "and how to decide it")
has(ev, "✗ ED3  rejected redo", "a rejected edit")
has(ev, "why: breaks rule", "says why")
has(ev, "✓ ED2  applied redo", "an applied one")
has(ev, "anchors now A1", "with where it landed")
hasnt(ev, "- The corridor smelled of rust.\n", "no diff for what is decided")
A{ noun = "edit", action = "discard", id = "ED1" }
has(cmd("edits"), "0 pending", "a discarded edit leaves the queue")

-- ---- one table of views for both surfaces ------------------------------------------------------------
for _, name in ipairs(sv.VIEW_ORDER) do ok(sv.VIEWS[name] ~= nil, "view " .. name .. " is registered") end
local narrow = assert(sv.render_view("bible", B, nil, nil, 40))
local widest = 0
for l in (narrow .. "\n"):gmatch("(.-)\n") do widest = math.max(widest, require("tracker_view").display_width(l)) end
ok(widest <= 40, "no line wider than asked: " .. widest)
has(sv.HELP, "/story bible", "the help lists the views")

io.write(string.format("story_views: %d passed, %d failed\n", passed, failed))
if failed > 0 then os.exit(1) end
