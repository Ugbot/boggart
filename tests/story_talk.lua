-- story_talk.lua -- what was agreed in a spoken conversation about a book
-- becomes proposals, and nothing else (lua/story/talk.lua, BVOICE-15). The
-- model is a stand-in; code decides that an item quotes the author.
-- ctest reuses HOME per suite: start from empty st_* tables.
for _, t in ipairs{ "st_entity", "st_alias", "st_event", "st_delta", "st_fact", "st_knows", "st_promise",
                    "st_exemption", "st_proposal", "st_change", "st_seq", "st_fts", "st_thread",
                    "st_dimension", "st_ledger", "st_assumption", "st_rule", "st_scene", "st_beat" } do
  bog.db:run("DROP TABLE IF EXISTS " .. t)
end
local sm, sc, sd = require("story.model"), require("story.core"), require("story.draft")
local talk, sbk, json = require("story.talk"), require("story.book"), require("json")
local passed, failed = 0, 0
local function ok(c, n) if c then passed = passed + 1 else failed = failed + 1; io.write("FAIL: ", n, "\n") end end
local function has(s, needle, n) ok(type(s) == "string" and s:find(needle, 1, true) ~= nil, n .. " -- got: " .. tostring(s)) end
local function hasnt(s, needle, n) ok(type(s) == "string" and s:find(needle, 1, true) == nil, n .. " -- got: " .. tostring(s)) end

local base = os.getenv("HOME") .. "/sttalk-book-" .. tostring(os.time())
local B, i = base, 0
while sys.stat(B) do i = i + 1; B = base .. "-" .. i end
sys.mkdir_p(B .. "/.boggart")
local f = io.open(B .. "/.boggart/story.json", "w"); f:write('{"title":"Talk Test"}'); f:close()
local b = sbk.load(B)
local function A(a) a.book = B; a._author = true; return sc.call(a) end
A{ noun = "entity", action = "add", kind = "character", name = "Vera Lind", aliases = "Vera" }
A{ noun = "fact", action = "add", body = "The harbour is closed in winter." }

local replies, seen = {}, {}
sd.model_impl = function(system, user)
  ok(system == talk.SYSTEM, "the talk's own instructions")
  seen[#seen + 1] = user
  local r = table.remove(replies, 1) or ""
  if type(r) == "function" then return r() end
  if type(r) == "table" then
    local out = {}
    for _, it in ipairs(r) do out[#out + 1] = json.encode(it) end
    r = table.concat(out, "\n")
  end
  return r, "end_turn"
end
local function count(sql, p) return #sm.q(sql, p or { b.name }) end
local function canon() return count("SELECT id FROM st_fact WHERE book = ?") + count("SELECT id FROM st_entity WHERE book = ?")
  + count("SELECT id FROM st_rule WHERE book = ?") + count("SELECT id FROM st_thread WHERE book = ?") end

-- ---- what was agreed is proposed, with the author's words as evidence -----------------------------------
sm.ensure_schema()
local before = canon()
local turns = {
  { you = "Vera should have a sister. Call her Osk\u{2019}s twin? No, Irina.", reply = "Irina it is.\nPerhaps she drowned long ago?" },
  { you = "No, she is alive, and she runs the lamp.\27[31m Keep it in the present tense.", reply = "Then who lit it on the night of the storm?" },
  { you = "That's the thing we find out at the end.", reply = "Good. Moth could have done it." },
}
replies[1] = {
  { kind = "note", body = "The book is told in the present tense.", quote = "Keep it in the present tense" },
  { kind = "fact", subject = "Irina", body = "Irina runs the lamp.", quote = "she is alive, and she runs the lamp" },
  { kind = "entity", type = "character", name = "Irina", body = "Vera's sister.", quote = "No, Irina." },
  { kind = "thread", title = "Who lit the lamp", body = "Who lit it on the night of the storm comes out at the end.",
    quote = "the thing we find out at the end" },
  { kind = "fact", body = "The harbour is closed in winter.", quote = "No, Irina" },
  { kind = "fact", body = "Moth lit the lamp.", quote = "Moth could have done it" },
  { kind = "fact", body = "Irina drowned.", quote = "Perhaps she drowned long ago" },
  { kind = "fact", body = "The rain never stops.", quote = "she is a" },
  { kind = "fact", body = "Nobody quoted." },
  { kind = "canon", body = "x", quote = "Irina" },
}
local text, err = talk.keep(b, turns)
ok(text ~= nil, "the talk is kept: " .. tostring(err))
has(seen[1], "Author: Vera should have a sister", "the model reads what the author said")
has(seen[1], "Boggart: Irina it is. Perhaps she drowned", "and what was answered, a line a turn")
has(seen[1], "Vera Lind [character]", "with the names the book has")
hasnt(seen[1], "\27", "without control bytes")
local rows = sm.q("SELECT * FROM st_proposal WHERE book = ? ORDER BY CAST(SUBSTR(id, 2) AS INTEGER)", { b.name })
ok(#rows == 4, "four things were agreed: " .. #rows .. "\n" .. tostring(text))
local kinds = {}
for _, r in ipairs(rows) do
  kinds[#kinds + 1] = r.kind
  ok(r.status == "pending" and r.grp == "talk-T1" and r.origin == "talk", "each waits for the author, in the talk's group")
end
ok(table.concat(kinds, " ") == "entity fact thread rule", "somebody new comes before what is said of them: " .. table.concat(kinds, " "))
ok(canon() == before, "nothing became canon by being said")
has(text, "5 left out", "the assistant's ideas, a made-up quote and half a word are left out")
has(text, "1 already in the book", "and so is what the book has")
hasnt(text, "Moth lit", "an idea the author did not take up is not put forward")
hasnt(text, "drowned", "nor one they turned down")
has(text, "group=talk-T1", "it says how to accept them")
local ev = json.decode(rows[2].evidence)
ok(ev.path == ".boggart/story/talk/T1.md", "the evidence is the talk itself")
local n = 0
for l in io.lines(B .. "/" .. ev.path) do n = n + 1; if n == ev.line then has(l, "she runs the lamp", "at its line") end end

-- ---- the author accepts, and only then is it canon --------------------------------------------------------
has(sc.tool.run{ book = B, noun = "proposal", action = "accept", group = "talk-T1" }, "only the author", "the model cannot accept them")
ok(canon() == before, "still nothing")
has(A{ noun = "proposal", action = "accept", group = "talk-T1" }, "accepted", "the author can")
ok(canon() == before + 4, "a person, a fact, a thread and an invariant: " .. (canon() - before))
ok(#sm.resolve(b.name, "Irina") == 1, "Irina is in the book")
ok(sm.q("SELECT subject FROM st_fact WHERE book = ? AND body = 'Irina runs the lamp.'", { b.name })[1].subject == "irina", "and the fact is about her")

-- ---- again: nothing twice, a number of its own ---------------------------------------------------------------
replies[1] = { { kind = "fact", subject = "Irina", body = "irina runs the lamp", quote = "she runs the lamp" } }
text = talk.keep(b, { turns[2] })
has(text, "Nothing new was agreed in this talk; 1 already in the book", "what is canon is not proposed again")
has(text, "T2.md", "the second talk has its own file")

-- ---- a call that fails loses nothing ---------------------------------------------------------------------------
replies[1] = function() error("no route to the model") end
text, err = talk.keep(b, { { you = "Set it in the winter.", reply = "Yes." } })
ok(text == nil, "a failed call is a failure")
has(err, "no route to the model", "with its reason")
has(err, "T3.md", "and where the talk was saved")
ok(sys.stat(B .. "/.boggart/story/talk/T3.md") == "file", "it is there")

-- ---- a long talk is read in parts, and a name nobody knows is not a subject ------------------------------------------
local long, asked = {}, #seen
for k = 1, 30 do long[k] = { you = "Turn " .. k .. ". " .. ("and on "):rep(150), reply = "Go on." } end
replies[1] = {}
replies[2] = { { kind = "fact", subject = "Nobody Known", body = "It goes on.", quote = "and on and on" } }
text = talk.keep(b, long)
ok(#seen - asked >= 2 and #seen - asked <= 4, "a few calls, not one per turn: " .. (#seen - asked))
ok(#seen[asked + 1] < talk.CHUNK + 4000, "each of a bounded size: " .. #seen[asked + 1])
local last = sm.q("SELECT * FROM st_proposal WHERE book = ? AND grp = 'talk-T4'", { b.name })[1]
ok(last and json.decode(last.payload).subject == nil, "a fact about a stranger is a fact without a subject")

-- ---- an answer that was cut off says so ------------------------------------------------------------------------------
sd.model_impl = function()
  return '{"kind":"note","body":"The book is told in the past tense.","quote":"past tense"}\n{"kind":"note","body":"It is', "max_tokens"
end
text = talk.keep(b, { { you = "Past tense, and it is set in winter.", reply = "Yes." } })
has(text, "The book is told in the past tense.", "the whole lines are put forward")
has(text, "(you: \"Past tense, and it is set in winter.\")", "a quote in other capitals is shown as it was said")
has(text, "cut off at its token limit, so something you agreed may be missing", "and the rest is not passed over in silence")

io.write(string.format("story_talk: %d passed, %d failed\n", passed, failed))
if failed > 0 then os.exit(1) end
