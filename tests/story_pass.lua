-- story_pass.lua -- named edit passes (lua/story/passes.lua, BSTORY-6):
-- deslop / tighten / voice over a chapter or a span, flags by default, safe
-- mechanical fixes, an optional model rewrite measured before it is offered,
-- a reviewable diff, the author's apply, and a log of which pass changed what.
for _, t in ipairs{ "sty_books", "sty_files", "sty_fts", "sty_chapters", "sty_entities", "sty_mentions", "sty_payoffs" } do
  bog.db:run("DROP TABLE IF EXISTS " .. t)
end
local sc, sb, sp, sd = require("story.core"), require("story.book"), require("story.passes"), require("story.draft")
local passed, failed = 0, 0
local function ok(c, n) if c then passed = passed + 1 else failed = failed + 1; io.write("FAIL: ", n, "\n") end end
local function has(s, needle, n) ok(type(s) == "string" and s:find(needle, 1, true) ~= nil, n .. " -- got: " .. tostring(s)) end
local function hasnt(s, needle, n) ok(type(s) == "string" and s:find(needle, 1, true) == nil, n .. " -- got: " .. tostring(s)) end
local function iserr(s, n) ok(type(s) == "string" and s:find("^Error:") ~= nil, n .. " -- got: " .. tostring(s)) end
local function fresh_dir(tag)
  local base = os.getenv("HOME") .. "/stp-" .. tag .. "-" .. tostring(os.time())
  local d, i = base, 0
  while sys.stat(d) do i = i + 1; d = base .. "-" .. i end
  sys.mkdir_p(d)
  return d
end
local function put(path, text)
  sys.mkdir_p(path:match("^(.*)/[^/]+$"))
  local f = assert(io.open(path, "wb")); f:write(text); f:close()
end

local B = fresh_dir("book")
put(B .. "/.boggart/story.json", [[{"title":"Passes","manuscript":{"glob":["chapters/*.md"],"number":"^(%d+)","prefer":[""],"done":[""]}}]])
put(B .. "/.boggart/style.lua", [[
return {
  voice = { "Plain and cold." },
  rules = { { id = "Book.Spelling", type = "substitution", level = "warning", swap = { ["toward"] = "towards" } } },
}
]])
local CH = table.concat({
  "# One",                                                               -- 1
  "",                                                                    -- 2
  "Vera nodded her head and walked toward the door.",                    -- 3
  "",                                                                    -- 4
  "It was very cold, a tapestry of frost on the the glass.",             -- 5
  "",                                                                    -- 6
  "Moth shrugged his shoulders in order to look calm.",                  -- 7
  "",                                                                    -- 8
  "> Nodded his head, the memo said.",                                   -- 9
}, "\n") .. "\n"
put(B .. "/chapters/01.md", CH)
local function A(a) a.book = B; a._author = true; return sc.call(a) end
local function Mdl(a) a.book = B; return sc.tool.run(a) end
local function ch() return sb.read(B .. "/chapters/01.md") end

has(A{ noun = "pass" }, "tighten", "pass list names the passes")
iserr(A{ noun = "pass", action = "run", name = "polish", n = 1 }, "an unknown pass is an error")
iserr(A{ noun = "pass", action = "run", name = "tighten", n = 9 }, "an unknown chapter is an error")

-- ---- tighten: flags filler, fixes the redundant forms, touches nothing yet --------------------------
local t1 = A{ noun = "pass", action = "run", name = "tighten", n = 1 }
has(t1, "filler: 'very'", "filler is flagged")
has(t1, "@@ chapters/01.md:3 (tighten: 'nodded her head' -> 'nodded')", "the diff names the pass, line and why")
has(t1, "- Vera nodded her head and walked toward the door.", "the diff shows before")
has(t1, "+ Vera nodded and walked toward the door.", "and after")
has(t1, "+ Moth shrugged to look calm.", "two fixes on one line")
has(t1, "+ It was very cold, a tapestry of frost on the glass.", "a doubled word is fixed; 'very' is only flagged")
hasnt(t1, "memo", "a quoted document is never edited")
has(t1, "Pending as PS1", "the pass is kept for review")
ok(ch() == CH, "running a pass does not touch the manuscript")

-- span= limits the pass to those lines
local t2 = A{ noun = "pass", action = "run", name = "tighten", n = 1, span = "7-7" }
has(t2, "@@ chapters/01.md:7", "span: line 7 is in")
hasnt(t2, "@@ chapters/01.md:3", "span: line 3 is out")
hasnt(t2, "filler: 'very'", "span: findings outside it are not reported")
has(t2, "Pending as PS2", "a second pending pass")

-- ---- apply: the author only, line by line, logged ---------------------------------------------------
iserr(Mdl{ noun = "pass", action = "apply", id = "PS1" }, "the model cannot apply a pass")
ok(ch() == CH, "and the manuscript is unchanged")
local ap = A{ noun = "pass", action = "apply", id = "ps1" }
has(ap, "PS1 (tighten): applied 3 line(s) to chapters/01.md", "the author applies it")
has(ch(), "Vera nodded and walked toward the door.\n", "the change is in the chapter")
has(ch(), "> Nodded his head, the memo said.", "the blockquote is untouched")
iserr(A{ noun = "pass", action = "apply", id = "PS1" }, "a pass applies once")
-- PS2 was computed against the old line 7: it is stale now, and refused
has(A{ noun = "pass", action = "apply", id = "PS2" }, "NOT applied, changed since the run: line 7", "a stale line is refused")
local lg = A{ noun = "pass", action = "log", n = 1 }
has(lg, "PS1 tighten  chapters/01.md:3", "the log says which pass changed which line")
has(lg, "- Vera nodded her head and walked toward the door.", "with the before")
has(lg, "+ Vera nodded and walked toward the door.", "and the after")
local raw = sb.read(B .. "/.boggart/story/passes.jsonl") or ""
has(raw, '"pass":"tighten"', "the log is a JSONL record in the book")

-- ---- deslop and voice ---------------------------------------------------------------------------------
put(B .. "/chapters/02.md", "# Two\n\nShe delved into a tapestry of lies, and and left.\n")
local d1 = A{ noun = "pass", action = "run", name = "deslop", n = 2 }
has(d1, "AI tell: 'tapestry'", "deslop flags the slop pack")
has(d1, "+ She delved into a tapestry of lies, and left.", "and fixes the doubled word")
local v1 = A{ noun = "pass", action = "run", name = "voice", n = 1 }
has(v1, "+ Vera nodded and walked towards the door.", "voice applies the book's own substitution")
has(v1, "(voice: 'toward' -> 'towards')", "and says it was the book's rule")
local x = A{ noun = "pass", action = "run", name = "deslop", text = "Plain words here." }
has(x, "No changes proposed", "clean text: nothing to change")

-- ---- rewrite=true: a model rewrite is offered only if it is better and not flattened -------------------
sd.model_impl = function(_, user)
  ok(user:find("## Flagged", 1, true) and user:find("tapestry", 1, true), "the rewrite prompt carries the findings")
  return "She lied, and left.", "end_turn"
end
local r1 = A{ noun = "pass", action = "run", name = "deslop", n = 2, rewrite = true }
has(r1, "+ She lied, and left.", "a better rewrite is offered")
has(r1, "rewrite: findings", "and the diff says it was a rewrite")
sd.model_impl = function() return "She delved into a tapestry of lies, a testament to grief.", "end_turn" end
local r2 = A{ noun = "pass", action = "run", name = "deslop", n = 2, rewrite = true }
has(r2, "rewrite not offered (findings", "a rewrite with as many findings is not offered")
has(r2, "+ She delved into a tapestry of lies, and left.", "the mechanical fix still is")
-- a rewrite that moves the prose toward the AI median is withheld
local human = string.rep("I didn't go. I'd had it with them and I knew it, so I sat by the stove and I didn't say a word. ", 6)
  .. "It was a tapestry of rain."
local flat = string.rep("Consequently, the protagonist deliberately abstained from attending; furthermore, she remained "
  .. "contemplatively stationed beside the illuminated hearth, articulating absolutely nothing whatsoever. ", 5)
put(B .. "/chapters/03.md", "# Three\n\n" .. human .. "\n")
sd.model_impl = function() return flat, "end_turn" end
local r3 = A{ noun = "pass", action = "run", name = "deslop", n = 3, rewrite = true }
has(r3, "rewrite not offered: AI-normalization", "a flattening rewrite is measured and withheld")

io.write(string.format("story_pass: %d passed, %d failed\n", passed, failed))
if failed > 0 then os.exit(1) end
