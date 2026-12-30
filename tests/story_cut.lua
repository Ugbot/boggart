-- story_cut.lua -- a reply that stopped at the token limit is half a reply. No
-- part of the story tool may take one as finished: not an edit, a repair, a
-- pass, a played turn or its draft, an extraction, or an answer to a check.
for _, t in ipairs{ "st_entity", "st_alias", "st_event", "st_delta", "st_fact", "st_knows", "st_promise",
                    "st_exemption", "st_proposal", "st_change", "st_seq", "st_fts", "st_scene", "st_beat", "st_line",
                    "st_thread", "st_beat_thread", "st_chapter", "st_dimension", "st_ledger", "st_assumption", "st_rule",
                    "sty_books", "sty_files", "sty_fts", "sty_chapters", "sty_entities", "sty_mentions", "sty_payoffs" } do
  bog.db:run("DROP TABLE IF EXISTS " .. t)
end
local sc, sb, sd, sx = require("story.core"), require("story.book"), require("story.draft"), require("story.extract")
local passed, failed = 0, 0
local function ok(c, n) if c then passed = passed + 1 else failed = failed + 1; io.write("FAIL: ", n, "\n") end end
local function has(s, needle, n) ok(type(s) == "string" and s:find(needle, 1, true) ~= nil, n .. " -- got: " .. tostring(s)) end
local function hasnt(s, needle, n) ok(type(s) == "string" and s:find(needle, 1, true) == nil, n .. " -- got: " .. tostring(s)) end
local function iserr(s, n) ok(type(s) == "string" and s:find("^Error:") ~= nil, n .. " -- got: " .. tostring(s)) end
local function put(path, text)
  sys.mkdir_p(path:match("^(.*)/[^/]+$"))
  local f = assert(io.open(path, "wb")); f:write(text); f:close()
end
local base = os.getenv("HOME") .. "/stcut-" .. tostring(os.time())
local B, i = base, 0
while sys.stat(B) do i = i + 1; B = base .. "-" .. i end
put(B .. "/.boggart/story.json", [[{"title":"Cut","manuscript":{"glob":["chapters/*.md"],"number":"^(%d+)","prefer":[""],"done":[""]}}]])
put(B .. "/.boggart/style.lua", [[
return { rules = { { id = "Book.Banned", type = "existence", level = "error", tokens = { "gadget" } } } }
]])
local ONE = "Ada set the kettle on the stove and waited for it to sing.\n\n"
  .. "Bram came in from the yard with the lamp, and he put it down by the window where the light was poor.\n\n"
  .. "The rain kept on."
put(B .. "/chapters/01.md", "# One\n\n" .. ONE .. "\n")
local function A(a) a.book = B; a._author = true; return sc.call(a) end
local function ch(n) return sb.read(string.format("%s/chapters/%02d.md", B, n)) end
local CUT = "cut off at the token limit"

-- the model: what each kind of call answers, and why it stopped
local writes, checks, asked = {}, {}, {}
sd.model_impl = function(system, user)
  asked[#asked + 1] = { system = system, user = user }
  local r
  if system == sx.CHECK_SYSTEM then r = checks[user:match("^## ([^\n]+)")] or { "NO", "end_turn" }
  else r = table.remove(writes, 1) or { "", "end_turn" } end
  return r[1], r[2]
end

A{ noun = "entity", action = "add", kind = "character", name = "Ada" }
A{ noun = "entity", action = "add", kind = "character", name = "Bram" }
A{ noun = "entity", action = "add", kind = "item", name = "Lamp" }
A{ noun = "event", action = "add", t = 1, summary = "Bram brings the lamp in", deltas = "bram acquires lamp" }
A{ noun = "anchor", action = "list", n = 1 }
A{ noun = "anchor", action = "link", id = "A2", event = "E1" }

-- ---- the span edits ------------------------------------------------------------------------------------------
-- shorter than the original and well formed: everything but the stop reason
-- says this is a good tighten
for _, stop in ipairs{ "max_tokens", "model_context_window_exceeded" } do
  asked, writes = {}, { { "Bram came in with the lamp", stop }, { "Bram came in with the lamp and set it down.", "end_turn" } }
  local r = A{ noun = "edit", action = "run", op = "tighten", n = 1, span = "A2" }
  has(r, "REJECTED after 1 try; the original is kept.", "a tighten cut at " .. stop .. " is rejected")
  has(r, CUT, "with that reason")
  hasnt(r, "Pending as", "and never offered")
  ok(#asked == 1, "it is not asked for again, nor checked -- got " .. #asked .. " calls")
  local id = r:match("(ED%d+) REJECTED")
  has(A{ noun = "edit", action = "show", id = id }, CUT, "the record says why")
  iserr(A{ noun = "edit", action = "apply", id = id }, "it cannot be applied")
end
for _, op in ipairs{ "expand", "voice", "style", "fix", "lengthen" } do
  writes = { { "Bram came in from the yard with the lamp held high, and he put it down with great care by the window where the light was poor", "max_tokens" } }
  local r = A{ noun = "edit", action = "run", op = op, n = 1, span = "A1-A2", finding = "x", brief = "Bram waits." }
  has(r, CUT, op .. " is refused the same way")
  has(r, "shorter span", "and says what to do about it")
end
has(ch(1), ONE, "the chapter is as it was")

-- the re-reading that must quote: half of one is no evidence
writes = { { "Bram brought the lamp in and set it by the window.", "end_turn" } }
checks["Event check"] = { 'YES: "Bram brought the lamp in"', "max_tokens" }
local ev = A{ noun = "edit", action = "run", op = "tighten", n = 1, span = "A2" }
has(ev, "the re-reading did not finish", "an event check that was cut off does not pass the edit")
hasnt(ev, "Pending as", "so the edit is not offered")
checks["Event check"] = { 'YES: "Bram brought the lamp in"', "end_turn" }

-- the canon check: what it did not get to is unchecked, and the author is told
A{ noun = "fact", action = "add", body = "Bram is left-handed.", subject = "bram" }
checks["Canon check"] = { "I will take the facts one at a time. NO", "max_tokens" }
writes = { { "Bram brought the lamp in and set it by the window.", "end_turn" } }
local cc = A{ noun = "edit", action = "run", op = "tighten", n = 1, span = "A2" }
has(cc, "note: canon check did not finish: the reply was " .. CUT, "a canon check that was cut off is not a pass")
checks["Canon check"] = { 'CONTRADICTS F1: "set it by the window"\nCONTRADICTS', "max_tokens" }
writes = { { "Bram brought the lamp in and set it by the window.", "end_turn" } }
has(A{ noun = "edit", action = "run", op = "tighten", n = 1, span = "A2" }, "contradicts canon F1", "but what it had quoted counts")
checks["Canon check"] = nil

-- ---- the passes ----------------------------------------------------------------------------------------------
put(B .. "/chapters/02.md", "# Two\n\nAda delved into a tapestry of lies, a testament to the rain.\n")
writes = { { "Ada lied about", "max_tokens" } }
local ps = A{ noun = "pass", action = "run", name = "deslop", n = 2, rewrite = true }
has(ps, "rewrite not offered: the reply was " .. CUT, "a pass does not offer half a rewrite")
hasnt(ps, "+ Ada lied about", "nor show it as a change")

-- ---- drafting: the outline and the beat were refused already; the repair was not -----------------------------
A{ noun = "plan", action = "set", n = 3, beats = "- Ada mends the lamp." }
A{ noun = "plan", action = "expand", n = 3, id = "1", lines = "Ada mends it." }
-- the ban survives the backtracking, so the paragraph goes to repair
local function answer(system, user)
  if user:find("Rewrite this paragraph", 1, true) then return "Ada turned the", "max_tokens" end
  return "Ada turned the gadget over in her hands until it lit.", "end_turn"
end
local queue = sd.model_impl
sd.model_impl = answer
local dr = A{ noun = "draft", action = "run", n = 3 }
has(dr, "not repaired: the reply was " .. CUT, "a repair that was cut off is not used")
has(ch(3), "over in her hands until it lit.", "the paragraph stays whole")
sd.model_impl = function() return "Ada lit the lamp and", "max_tokens" end
A{ noun = "plan", action = "set", n = 4, beats = "- Ada waits." }
A{ noun = "plan", action = "expand", n = 4, id = "1", lines = "Ada waits." }
local cd = A{ noun = "draft", action = "candidates", n = 4, k = 2 }
iserr(cd, "candidates that were all cut off are none")
has(cd, "2 of 2: the reply was " .. CUT, "and the error says why")
ok(sd.judge("Ada waits.", function() return "I would say 9 but", "max_tokens" end) == nil, "half a judgement is no score")
ok(sd.judge("Ada waits.", function() return "9", "end_turn" end) == 9, "a whole one is")
sd.model_impl = queue

-- ---- extraction ----------------------------------------------------------------------------------------------
local first = '{"a":"A1","kind":"fact","subject":"Ada","body":"Ada has a kettle.","quote":"Ada set the kettle"}\n'
writes = { { first .. '{"a":"A2","kind":"fa', "max_tokens" } }
local xr = A{ noun = "extract", action = "run", n = 1 }
iserr(xr, "an extraction that was cut off is an error")
has(xr, CUT .. ", so nothing was taken from A1-A3; read fewer paragraphs at a time (chunk=1)", "it says what to do")
has(A{ noun = "extract", action = "status", n = 1 }, "3 to read", "and no paragraph counts as read")
hasnt(A{ noun = "proposal", action = "list" }, "Ada has a kettle", "nothing was proposed from it")
asked, writes = {}, {}
local xc = A{ noun = "extract", action = "run", n = 1, chunk = 1, checks = false }
has(xc, "read 3 paragraph(s)", "extract run takes chunk=")
ok(#asked == 3, "one call a paragraph -- got " .. #asked)
-- a check that was cut off found nothing out, and is counted as that
writes = { { first, "end_turn" } }
A{ noun = "fact", action = "add", body = "Ada has no kettle.", subject = "ada" }
checks["Canon check"] = { 'CONTRADICTS F2: "Ada set the kettle"', "max_tokens" }
has(A{ noun = "extract", action = "run", n = 1, all = true }, "1 of them cut off at the token limit and not counted",
  "a model check that was cut off is said to be")
checks["Canon check"] = nil

-- ---- play ----------------------------------------------------------------------------------------------------
A{ noun = "entity", action = "add", kind = "place", name = "Kitchen" }
A{ noun = "scene", action = "add", chapter = 1, title = "Tea", pov = "ada", place = "kitchen", cast = "bram", t = 2 }
writes = { { '{"narration": "The kettle sings.", "lines": []}', "end_turn" }, { '{"narration": "Bram sits. {', "max_tokens" } }
A{ noun = "play", action = "start", scene = "S1", as = "ada" }
local pt = A{ noun = "play", action = "turn", id = "P1", say = "Sit down." }
iserr(pt, "a turn that was cut off is not played")
has(pt, CUT, "and says so")
hasnt(A{ noun = "play", action = "show", id = "P1" }, "Sit down.", "the session is as it was")
writes = { { "The kettle sang and Bram", "max_tokens" } }
local pd = A{ noun = "play", action = "draft", id = "P1" }
iserr(pd, "a draft of the session that was cut off is not saved")
has(pd, "max_tokens=8000", "and says how to give it more room")
ok(sys.stat(B .. "/.boggart/story/play/P1.draft.md") == nil, "no file is left behind")
writes = { { '{"act": "Bram looks up.", "say": "Good evening."}', "end_turn" } }
A{ noun = "play", action = "start", scene = "S1", as = "ada", voices = "each" }
writes = { { '{"act": "Bram looks up.", "say": "Good', "max_tokens" } }
has(A{ noun = "play", action = "turn", id = "P2", say = "Well?" }, CUT, "a character whose answer was cut off gave none")

-- ---- the bench ------------------------------------------------------------------------------------------------
local jr = require("story.bench").judge({ { label = "a", text = "Ada waits." } }, function() return '{"coherence": 9', "max_tokens" end)
ok(jr.judged == 0 and jr.rows[1].err:find(CUT, 1, true) ~= nil, "a judge's verdict that was cut off is not a score")

io.write(string.format("story_cut: %d passed, %d failed\n", passed, failed))
if failed > 0 then os.exit(1) end
