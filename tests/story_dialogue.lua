-- story_dialogue.lua -- per-character dialogue (lua/story/dialogue.lua,
-- BSTORY-10): conservative attribution, a distinctness check that flags
-- speakers who sound alike and says why, and per-character voice data in the
-- drafting packet (the sheet's Voice section, else real lines).
for _, t in ipairs{ "sty_books", "sty_files", "sty_fts", "sty_chapters", "sty_entities", "sty_mentions", "sty_payoffs",
                    "st_entity", "st_alias", "st_event", "st_delta", "st_fact", "st_knows", "st_promise",
                    "st_exemption", "st_proposal", "st_change", "st_seq", "st_fts" } do
  bog.db:run("DROP TABLE IF EXISTS " .. t)
end
local sc, sb, dl = require("story.core"), require("story.book"), require("story.dialogue")
local passed, failed = 0, 0
local function ok(c, n) if c then passed = passed + 1 else failed = failed + 1; io.write("FAIL: ", n, "\n") end end
local function has(s, needle, n) ok(type(s) == "string" and s:find(needle, 1, true) ~= nil, n .. " -- got: " .. tostring(s)) end
local function hasnt(s, needle, n) ok(type(s) == "string" and s:find(needle, 1, true) == nil, n .. " -- got: " .. tostring(s)) end
local function iserr(s, n) ok(type(s) == "string" and s:find("^Error:") ~= nil, n .. " -- got: " .. tostring(s)) end
local function fresh_dir(tag)
  local base = os.getenv("HOME") .. "/std-" .. tag .. "-" .. tostring(os.time())
  local d, i = base, 0
  while sys.stat(d) do i = i + 1; d = base .. "-" .. i end
  sys.mkdir_p(d)
  return d
end
local function put(path, text)
  sys.mkdir_p(path:match("^(.*)/[^/]+$"))
  local f = assert(io.open(path, "wb")); f:write(text); f:close()
end

-- ---- attribution: one speaker per paragraph, never guessed ----------------------------------------------
local cast = { { id = "vera", name = "Vera", aliases = { "Vera" } }, { id = "moth", name = "Moth", aliases = { "Moth" } } }
local got = dl.extract(table.concat({
  "\"The door is shut,\" Vera said.",                         -- 1: one name
  "Moth looked at Vera. \"Well, I'd say it's open, really?\" said Moth.", -- 2: two names, verb decides
  "\"Nobody knows,\" she said.",                              -- 3: a pronoun: not attributed
  "Vera watched Moth. \"Go.\"",                               -- 4: two names, no verb: not attributed
  "> \"Signed,\" Vera wrote.",                                -- 5: a quoted document
  "\u{201C}Curly quotes count,\u{201D} Vera said.",            -- 6
}, "\n"), cast)
local seen = {}
for _, l in ipairs(got) do seen[#seen + 1] = l.line .. ":" .. l.speaker .. ":" .. l.text end
local s = table.concat(seen, " | ")
has(s, "1:vera:The door is shut", "the only named character speaks")
has(s, "2:moth:Well, I'd say it's open, really?", "with two named, the one next to the verb speaks")
hasnt(s, "Nobody knows", "a pronoun-only paragraph is left out")
hasnt(s, "3:", "nothing from line 3")
hasnt(s, "4:", "two names and no verb: left out, not guessed")
hasnt(s, "5:", "a blockquote is not dialogue")
has(s, "6:vera:Curly quotes count", "curly quotes")

-- ---- a book: Vera and Kolya talk alike, Moth does not ----------------------------------------------------
local B = fresh_dir("book")
put(B .. "/.boggart/story.json", [[{"title":"Voices","manuscript":{"glob":["chapters/*.md"],"number":"^(%d+)","prefer":[""],"done":[""]},
  "characters":["characters/*.md"],"narration":"close third person, past tense"}]])
put(B .. "/characters/vera.md", "# Vera\n\nAn archivist.\n\n## Voice\nClipped. Never contracts. Counts things.\n- \"Nine steps. I counted.\"\n- \"The ledger is wrong.\"\n")
put(B .. "/characters/moth.md", "# Moth\n\nA station engineer.\n")
put(B .. "/characters/kolya.md", "# Kolya\n\nA clerk.\n")
local vera = { "The door is shut.", "Nine steps to the vault.", "The ledger is wrong.", "Give me the key.",
  "Count them again.", "The stamp is late.", "We leave at nine.", "Close the hatch now." }
local kolya = { "The gate is shut.", "Ten steps to the dock.", "The manifest is wrong.", "Give me the card.",
  "Check them again.", "The barge is late.", "We sail at ten.", "Lock the door now." }
local moth = { "Well, I'd say it's open, really, wouldn't you? I mean, who's counting anyway...",
  "Honestly, I don't know, maybe we'll just wing it, I guess? It's what I'd do!",
  "Look, I'm not saying it's broken, I'm saying it's sort of, you know, tired?",
  "Maybe I'll fix it tomorrow, maybe I won't, who can really say, eh?" }
local ch = { "# One", "" }
for i = 1, #vera do
  ch[#ch + 1] = "\"" .. vera[i] .. "\" Vera said."
  ch[#ch + 1] = ""
  ch[#ch + 1] = "Kolya nodded. \"" .. kolya[i] .. "\""
  ch[#ch + 1] = ""
  if moth[i] then ch[#ch + 1] = "\"" .. moth[i] .. "\" Moth asked."; ch[#ch + 1] = "" end
end
put(B .. "/chapters/01.md", table.concat(ch, "\n"))
local function A(a) a.book = B; a._author = true; return sc.call(a) end

-- the fixture is short: measure speakers from 20 words (the default 40 suits a chapter)
local r = A{ noun = "dialogue", action = "check", min_words = 20 }
has(r, "SOUND ALIKE: ", "two speakers who sound alike are flagged")
ok(r:find("SOUND ALIKE: Vera and Kolya", 1, true) or r:find("SOUND ALIKE: Kolya and Vera", 1, true),
  "and it is Vera and Kolya -- got: " .. r)
local moth_flagged = false
for line in r:gmatch("[^\n]+") do
  if line:find("SOUND ALIKE", 1, true) and line:find("Moth", 1, true) then moth_flagged = true end
end
ok(not moth_flagged, "Moth sounds like nobody else")
has(r, "words per line", "the report says which markers are close")
has(r, "8 lines", "each speaker's lines are counted")
has(A{ noun = "dialogue", action = "check", min_words = 20, threshold = 0.01 }, "DISTINCT", "a strict threshold flags no one")
has(A{ noun = "dialogue", action = "check", min_words = 1000 }, "too few to measure", "thin speakers are not judged")
iserr(A{ noun = "dialogue", action = "check", n = 9 }, "an unknown chapter")
local ml = A{ noun = "dialogue", action = "lines", name = "Moth", k = 2 }
has(ml, "chapters/01.md:", "a character's lines carry file:line")
has(ml, "Maybe I'll fix it tomorrow", "newest first")
iserr(A{ noun = "dialogue", action = "lines", name = "Nobody" }, "an unknown character")

-- ---- drafting uses per-character voice data ----------------------------------------------------------------
local note, lines, rest = dl.sheet_voice(sb.read(B .. "/characters/vera.md"))
ok(note == "Clipped. Never contracts. Counts things.", "the sheet's diction note -- got " .. note)
ok(#lines == 2 and lines[1] == "\"Nine steps. I counted.\"", "the sheet's real lines")
hasnt(rest, "Never contracts", "and the sheet without its voice section")
A{ noun = "plan", action = "set", n = 2, beats = "- Vera and Moth argue at the hatch.", pov = "vera", title = "Two" }
local pk = A{ noun = "draft", action = "next", n = 2 }
has(pk, "Voice: Clipped. Never contracts. Counts things.", "a present character's diction note is in the packet")
has(pk, "\"Nine steps. I counted.\"", "with the sheet's lines")
local _, nnote = pk:gsub("Never contracts", "")
ok(nnote == 1, "the voice section is not repeated from the sheet text -- got " .. nnote)
has(pk, "How they talk (real lines from the manuscript", "a character with no voice section gets real lines")
has(pk, "Maybe I'll fix it tomorrow", "Moth's own newest line")
local cast_block = pk:match("## Cast\n(.-)\n## ") or ""
hasnt(cast_block, "Kolya", "an absent character's voice is not injected")

io.write(string.format("story_dialogue: %d passed, %d failed\n", passed, failed))
if failed > 0 then os.exit(1) end
