-- story_lengthen.lua -- "make chapter 3 longer" (lua/story/lengthen.lua): a
-- plan of added beats with its cost, nothing written before a yes, each passage
-- an ordinary span edit that can be kept or dropped, a run that stops at its
-- call limit and goes on later, and the continuity checks on the result.
for _, t in ipairs{ "st_entity", "st_alias", "st_event", "st_delta", "st_fact", "st_knows", "st_promise",
                    "st_exemption", "st_proposal", "st_change", "st_seq", "st_fts", "st_scene", "st_beat",
                    "st_thread", "st_beat_thread", "st_chapter", "st_line",
                    "st_dimension", "st_ledger", "st_assumption", "st_rule",
                    "sty_books", "sty_files", "sty_fts", "sty_chapters", "sty_entities", "sty_mentions", "sty_payoffs" } do
  bog.db:run("DROP TABLE IF EXISTS " .. t)
end
local sc, sb, sd = require("story.core"), require("story.book"), require("story.draft")
local sl, ed, an = require("story.lengthen"), require("story.edit"), require("story.anchor")
local st, sm, json = require("story.structure"), require("story.model"), require("json")
local passed, failed = 0, 0
local function ok(c, n) if c then passed = passed + 1 else failed = failed + 1; io.write("FAIL: ", n, "\n") end end
local function has(s, needle, n) ok(type(s) == "string" and s:find(needle, 1, true) ~= nil, n .. " -- got: " .. tostring(s)) end
local function hasnt(s, needle, n) ok(type(s) == "string" and s:find(needle, 1, true) == nil, n .. " -- got: " .. tostring(s)) end
local function iserr(s, n) ok(type(s) == "string" and s:find("^Error:") ~= nil, n .. " -- got: " .. tostring(s)) end
local function fresh_dir(tag)
  local base = os.getenv("HOME") .. "/stl-" .. tag .. "-" .. tostring(os.time())
  local d, i = base, 0
  while sys.stat(d) do i = i + 1; d = base .. "-" .. i end
  sys.mkdir_p(d)
  return d
end
local function put(path, text)
  sys.mkdir_p(path:match("^(.*)/[^/]+$"))
  local f = assert(io.open(path, "wb")); f:write(text); f:close()
end
-- `n` words that belong to no rule, fact or name
local function filler(n, w)
  local out = {}
  for i = 1, n do out[i] = w or "slowly" end
  return table.concat(out, " ") .. "."
end

-- ---- a small book: chapter 3 has two scenes, a scene break and a notes section ---------------------------------
local B = fresh_dir("book")
put(B .. "/.boggart/story.json", [[{"title":"Longer","manuscript":{"glob":["chapters/*.md"],"number":"^(%d+)","prefer":[""],"done":[""]},
  "drop_sections":["Notes"]}]])
local CH = "# Three\n\nAda filled the kettle and set it on the stove. <!-- l:1.1 B1 -->\n\n"
  .. "Bram came in from the yard with the lamp. <!-- l:2.1 B2 -->\n\n"
  .. "\"You are late,\" said Ada. " .. filler(80) .. " <!-- l:2.2 B2 -->\n\n"
  .. "***\n\n"
  .. "In the barn Bram hung the lamp on its nail. " .. filler(70) .. " <!-- l:3.1 B3 -->\n\n"
  .. "The rain kept on.\n\n"
  .. "## Notes\n\nCheck the lamp against chapter one.\n"
put(B .. "/chapters/03.md", CH)
put(B .. "/.boggart/plans/ch03.md", "---\nchapter: 3\ntarget: chapters/03.md\n---\n"
  .. "- Ada fills the kettle. [B1]\n  - [x] The kettle.\n"
  .. "- Bram comes in late. [B2]\n  - [x] He comes in.\n  - [x] She says so.\n"
  .. "- The barn. [B3]\n  - [x] The lamp on its nail.\n")
local function file() return sb.read(B .. "/chapters/03.md") end
local function A(a) a.book = B; a._author = true; return sc.call(a) end
local function Mdl(a) a.book = B; return sc.tool.run(a) end

A{ noun = "entity", action = "add", kind = "character", name = "Ada" }
A{ noun = "entity", action = "add", kind = "character", name = "Bram" }
A{ noun = "entity", action = "add", kind = "place", name = "Kitchen" }
A{ noun = "entity", action = "add", kind = "place", name = "Barn" }
has(A{ noun = "fact", action = "add", subject = "bram", body = "Bram has a scar on his left hand." }, "F1", "a canon fact")
has(A{ noun = "fact", action = "add", subject = "bram", body = "Bram sold the grey horse.", visibility = "secret" }, "F2",
  "a secret Ada does not know")
has(A{ noun = "thread", action = "add", title = "What Bram hides", kind = "subplot", pos = 1 }, "T1", "an open thread")
A{ noun = "scene", action = "add", chapter = 3, title = "Late", pov = "ada", place = "kitchen", cast = "ada, bram", t = 3 }
A{ noun = "scene", action = "add", chapter = 3, title = "The barn", pov = "bram", place = "barn", t = 3.5 }
A{ noun = "beat", action = "add", scene = "S1", text = "Ada fills the kettle." }
A{ noun = "beat", action = "add", scene = "S1", text = "Bram comes in late." }
A{ noun = "beat", action = "add", scene = "S2", text = "The barn." }

-- ---- the model ------------------------------------------------------------------------------------------------------
local PLAN, WRITE, CANON, READ                     -- how it answers each question
local log = { plan = {}, write = {}, canon = {}, read = {}, check = {} }
local function calls() local n = 0; for _, l in pairs(log) do n = n + #l end; return n end
local real_model, real_session = sd.model_impl, bog.session
sd.model_impl = function(system, user, opts)
  if system == sl.SYSTEM then log.plan[#log.plan + 1] = user; return PLAN(user), "end_turn" end
  if user:find("## Canon check", 1, true) then log.canon[#log.canon + 1] = user; return CANON(user), "end_turn" end
  if system == sd.SYSTEM then
    log.write[#log.write + 1] = { user = user, opts = opts }
    local t, stop = WRITE(user)
    return t, stop or "end_turn"
  end
  if system == require("story.extract").SYSTEM then log.read[#log.read + 1] = user; return READ(user), "end_turn" end
  log.check[#log.check + 1] = user
  return "NO", "end_turn"
end
CANON = function() return "NO" end
READ = function() return "" end
local function J(t) return json.encode(t) end
local THREE = table.concat({
  J{ after = "A5", kind = "action", beat = "Bram counts the lamps twice.", threads = "", lines = { "He counts them.", "One is missing." }, words = 120, why = "the loss lands later" },
  J{ after = "A1", kind = "decision", beat = "Ada decides to ask about the yard.", threads = "T1:complicates", lines = { "She listens for the gate." }, words = 100, why = "she is not only cross" },
  J{ after = "A2", kind = "reaction", beat = "Bram hides his hand.", threads = {}, lines = { "He puts it in his pocket." }, words = 80, why = "the scar" },
  J{ after = "A4", kind = "beat", beat = "Something at the break.", lines = { "x" }, words = 80 },
  J{ after = "A7", kind = "beat", beat = "Something in the notes.", lines = { "x" }, words = 80 },
  J{ after = "A2", kind = "beat", beat = "Twice after one.", lines = { "x" }, words = 80 },
  J{ after = "A6", kind = "beat", beat = "A thread that is not there.", threads = "T9:advances", lines = { "x" }, words = 80 },
}, "\n")
PLAN = function() return "```json\n" .. THREE .. "\n```" end
-- as many paragraphs as the brief asks for, about as many words as it says
local function write_as_asked(user)
  local brief = user:match("## Brief %(one paragraph each%)\n(.-)\n\n")
  local n = select(2, brief:gsub("%- ", ""))
  local w = tonumber(user:match("Write about (%d+) words"))
  local out = {}
  for i = 1, n do out[i] = "New " .. filler(w // n - 1, "quietly") end
  return table.concat(out, "\n\n")
end
WRITE = write_as_asked

-- ---- the plan ---------------------------------------------------------------------------------------------------------
iserr(A{ noun = "lengthen" }, "which chapter")
has(A{ noun = "lengthen", n = 3 }, "has no plan", "nothing planned yet")
iserr(A{ noun = "lengthen", action = "run", n = 3 }, "nothing is written without a plan")
local now = 188
ok(sb.word_count(sb.drop_sections(CH, { "Notes" })) == now, "the chapter's words, its notes not counted -- got "
  .. sb.word_count(sb.drop_sections(CH, { "Notes" })))
for _, bad in ipairs{ { target = 150 }, { add = 5 }, { by = "soon" }, { target = 900, add = 5 }, { add = 1e6 }, { target = "nan" }, { target = "inf" } } do
  bad.noun, bad.action, bad.n = "lengthen", "plan", 3
  iserr(A(bad), "a target that means nothing is refused")
end
ok(calls() == 0, "and the model was not asked")
local before = file()
local p = A{ noun = "lengthen", action = "plan", n = 3, add = 300, text = "more of Bram" }
has(p, "Plan L1: chapter 3 (chapters/03.md) has " .. now .. " words; the target is " .. (now + 300) .. ".", "the plan says where it stands")
has(p, "3 passages adding about 300", "and what it adds, brought to what was asked for")
has(p, " 1  to write after A1    ~100 words  S1 Ada decides to ask about the yard. (T1:complicates)", "in the order of the chapter, with its scene")
has(p, " 2  to write after A2    ~80 words  S1 Bram hides his hand.", "the second")
has(p, " 3  to write after A5    ~120 words  S2 Bram counts the lamps twice.", "the third is in the second scene")
has(p, "gains: the scar", "why each is there")
has(p, "Cost: about 300 words of new prose, about 6 model calls to write and check it, 17 at most in a run", "what it costs, before it starts")
has(p, "at most 9 more to read them back", "with the reading back")
has(p, "A4 is a scene break", "a scene break is not a place to add")
has(p, "A7 is not part of the manuscript", "nor are the notes")
has(p, "a second addition after A2", "one addition for each place")
has(p, "no thread T9", "a beat is checked against the model like any other")
ok(#log.plan == 1 and calls() == 1, "one call")
has(log.plan[1], "more of Bram", "the author's wish is in the question")
has(log.plan[1], "[A2 S1] Bram came in from the yard with the lamp.", "the chapter with its anchors")
has(log.plan[1], "Ada does NOT know yet: Bram sold the grey horse.", "what the POV does not know")
has(log.plan[1], "T1 [subplot] What Bram hides", "the open threads")
hasnt(log.plan[1], "Check the lamp against chapter one", "the notes are not shown as the chapter")
ok(file() == before, "planning changes no prose")
ok(#st.beats(sb.resolve(B).name, "S1") == 2, "and no beat")

-- a reply with nothing usable gets one more go, then it is an error
local n_plan = #log.plan
PLAN = function() return "Certainly! Here is a plan." end
iserr(A{ noun = "lengthen", action = "plan", n = 3 }, "no usable plan is an error")
ok(#log.plan == n_plan + 2, "after two tries")
has(log.plan[#log.plan], "Your last answer could not be used", "the second is told why")
has(A{ noun = "lengthen", n = 3 }, "Lengthen L1", "the plan there was is kept")

-- ---- the yes: the model does not start by itself --------------------------------------------------------------------------
PLAN = function() return THREE end
bog.session = { id = "conv1", messages = { { role = "user", content = "make chapter 3 longer" } } }
local mp = Mdl{ noun = "lengthen", action = "plan", n = 3, add = 300 }
has(mp, "Plan L2", "the model makes the plan")
has(mp, "Show the author this plan and its cost, and ask.", "and is told to ask")
local n0 = calls()
local r0 = Mdl{ noun = "lengthen", action = "run", n = 3 }
iserr(r0, "it cannot answer for the author")
has(r0, "has not answered yet", "and is told so")
has(r0, "Name plan L2 in the question", "and how to ask")
ok(calls() == n0, "nothing was asked of a model")
bog.session.messages[2] = { role = "assistant", content = "Shall I?" }
bog.session.messages[3] = { role = "user", content = { { type = "tool_result", tool_use_id = "x", content = "yes" } } }
iserr(Mdl{ noun = "lengthen", action = "run", n = 3 }, "a tool result is not an answer")
-- a message that answers something else, or says something else, is not the yes
do
  local function after(asked, reply)
    bog.session = { id = "conv1", messages = { { role = "user", content = "make chapter 3 longer" },
      { role = "assistant", content = asked and { { type = "text", text = asked } } or { { type = "tool_use", id = "t", name = "story", input = {} } } },
      { role = "user", content = reply } } }
    return Mdl{ noun = "lengthen", action = "run", n = 3 }
  end
  local ASK = "Plan L2 adds 300 words for about 6 model calls. Shall I write it?"
  for _, no in ipairs{ "no", "not yet", "wait", "what does passage 2 do?", "ok?", "ok, first fix the title of chapter two",
      "yes, but more of Ada", "thanks", "2", "L1", "yes, write chapter 4", "go to chapter 5", "the lamp is brass",
      "[The turn stopped early. Carry on.]", "I'm good, thanks", "all good for now", "it is fine as it is", "looks good as it is", "start again", "yes " .. ("yes "):rep(200) } do
    local r = after(ASK, no)
    iserr(r, "not a yes: " .. no:sub(1, 40))
    has(r, "is not a yes to plan L2", "and the reason: " .. no:sub(1, 40))
  end
  for _, asked in ipairs{ "The title has a typo. Shall I fix it?", "Plan L20 is ready. Shall I write it?", false } do
    local r = after(asked, "yes")
    iserr(r, "a yes to something else: " .. tostring(asked))
    has(r, "was not asked about plan L2", "and the reason: " .. tostring(asked))
  end
  -- two messages in a row: the second does not answer the question
  bog.session.messages[2].content = ASK
  bog.session.messages[4] = { role = "user", content = "yes" }
  iserr(Mdl{ noun = "lengthen", action = "run", n = 3 }, "the question was answered with something else already")
  -- a yes given before the plan was made is for another one
  bog.session = { id = "conv9", messages = { { role = "user", content = "longer" }, { role = "assistant", content = "Plan L3 of the other book?" },
    { role = "user", content = "yes" } } }
  has(Mdl{ noun = "lengthen", action = "plan", n = 3, add = 300 }, "Plan L3", "a plan made under that yes")
  has(Mdl{ noun = "lengthen", action = "run", n = 3 }, "has not answered yet", "does not have it")
  -- what does count, up to the run's own argument check: nothing is written here
  for _, yes in ipairs{ "yes", "Yes, please.", "ok go ahead", "Go for it!", "sounds good", "Looks good to me, thanks", "OK great", "L3", "l3", "yes, L3", "do it", "Let’s go",
      "yes, write chapter 3", "yes, only 1 and 3", "ja, bitte", "sí", "👍" } do
    bog.session = { id = "conv9", messages = { { role = "user", content = "hello" }, { role = "assistant", content = "Hello." },
      { role = "user", content = "longer" }, { role = "assistant", content = "Write plan L3?" }, { role = "user", content = yes } } }
    has(Mdl{ noun = "lengthen", action = "run", n = 3, max_calls = 2 }, "max_calls= must be at least", "a yes: " .. yes)
  end
  n0 = n0 + 1   -- the plan made here
end
bog.session = { id = "conv2", messages = { { role = "user", content = "hello" } } }
iserr(Mdl{ noun = "lengthen", action = "run", n = 3 }, "another conversation has not seen the plan")
bog.session = nil
iserr(Mdl{ noun = "lengthen", action = "run", n = 3 }, "a shell without a conversation cannot")
iserr(Mdl{ noun = "lengthen", action = "keep", n = 3 }, "the model cannot keep a passage")
ok(calls() == n0 and file() == before, "still nothing written")

-- ---- written span by span; the limit stops it, and it goes on ------------------------------------------------------------
bog.session = { id = "conv2", messages = { { role = "user", content = "hello" }, { role = "assistant", content = "Plan L3: ... Write it?" },
  { role = "user", content = "yes, go on" } } }
iserr(Mdl{ noun = "lengthen", action = "run", n = 3, max_calls = 2 }, "a limit too small for one passage is refused")
-- a spawned agent's "user" is the agent that spawned it, not a person
local real_sched, real_thread = bog.sched, bog.thread
bog.sched, bog.thread = { current = function() return "kid" end }, { live_recs = {} }
bog.thread.live_recs.kid = { session = { id = "kid", messages = { { role = "user", content = "lengthen it" } } } }
iserr(Mdl{ noun = "lengthen", action = "run", n = 3 }, "a spawned agent cannot answer for the author")
-- the conversation's own agent is one of the live ones too
bog.thread.live_recs.kid = { root = true, session = bog.session }
local r1 = Mdl{ noun = "lengthen", action = "run", n = 3, max_calls = 5 }
bog.sched, bog.thread = real_sched, real_thread
has(r1, "Wrote 100 words in 1 passage", "after the yes, the first is written")
has(r1, "Stopped: the call limit was reached", "it stops before it could go over")
has(r1, " 1  waiting  after A1    +100 words", "the first waits for the author")
has(r1, " 2  to write", "the second is still to do")
ok(calls() - n0 <= 5, "never more calls than the limit")
ok(file() == before, "a written passage is not in the chapter yet")
has(A{ noun = "edit", action = "list" }, "ED1   pending   lengthen chapters/03.md A1", "it is an edit like any other")
local w1 = log.write[1].user
has(w1, "## The beat these paragraphs add\nAda decides to ask about the yard. (decision; threads T1:complicates)", "the beat is in the brief")
has(w1, "Bram came in from the yard with the lamp.", "and what follows, so it joins up")
has(w1, "Ada does NOT yet know (t=3", "and what the POV does not know at that scene")
ok(select(2, w1:gsub("Ada filled the kettle and set it on the stove%.", "")) == 1, "the span is there once")

-- the canon check of the second finds something, every time: rejected, not offered
CANON = function(u) return u:find("pocket", 1, true) and 'CONTRADICTS F1: "his right hand was scarred"' or "NO" end
WRITE = function(u)
  if u:find("- He puts it in his pocket.", 1, true) then return "Bram put it in his pocket: his right hand was scarred. " .. filler(80, "quietly") end
  return write_as_asked(u)
end
local r2 = Mdl{ noun = "lengthen", action = "run", n = 3 }
has(r2, " 2  rejected after A2", "a passage that contradicts canon is not offered")
has(r2, "contradicts canon F1", "with the reason")
has(r2, " 3  waiting  after A5    +120 words", "the others go on")
has(r2, "waiting for the author: 220 words in 2 passages", "how far it got")
has(Mdl{ noun = "lengthen", action = "run", n = 3 }, "Nothing left to write", "a rejected one is not asked for again by itself")

-- a server that is away is not a rejected passage
WRITE = function() error("connection refused") end
local r3 = Mdl{ noun = "lengthen", action = "run", n = 3, items = "2" }
has(r3, "Stopped: the model call failed", "the run stops")
has(r3, " 2  rejected", "and the passage stands as it did")
WRITE = write_as_asked
CANON = function() return "NO" end
has(Mdl{ noun = "lengthen", action = "run", n = 3, items = 2 }, " 2  waiting  after A2", "asked for by name, it is tried again")
has(Mdl{ noun = "lengthen", action = "run", n = 3, items = "2" }, "2 is waiting already", "a passage that waits is not written twice")
iserr(Mdl{ noun = "lengthen", action = "run", n = 3, items = "9" }, "a passage that is not in the plan")

-- ---- some are kept, others are not -----------------------------------------------------------------------------------------
iserr(Mdl{ noun = "lengthen", action = "drop", n = 3, items = "2" }, "the model does not drop what is written")
local k1 = A{ noun = "lengthen", action = "keep", n = 3, items = "1" }
has(k1, "applied to chapters/03.md", "one is kept, by the edit's own apply")
has(k1, "beat B4 added to S1", "its beat is in the model")
has(k1, "Kept: 100 of 300 words (33%)", "how far against the target")
ok(#log.read == 0, "with others undecided nothing is read back yet")
local name = sb.resolve(B).name
local order = {}
for _, bt in ipairs(st.beats(name, "S1")) do order[#order + 1] = bt.id end
ok(table.concat(order, ",") == "B1,B4,B2", "right after the beat it follows -- got " .. table.concat(order, ","))
ok(st.thread_beats(name, "T1")[1] and st.thread_beats(name, "T1")[1].effect == "complicates", "with the thread it moves")
local plan3 = sb.read(B .. "/.boggart/plans/ch03.md")
has(plan3, "- Ada decides to ask about the yard. [B4]\n  - [x] She listens for the gate.", "and in the chapter's plan, done")
has(A{ noun = "lengthen", action = "drop", n = 3, items = "2" }, " 2  dropped", "one is refused")
has(A{ noun = "edit", action = "show", id = "ED4" }, "(discarded)", "its edit with it")
-- the third is taken in the edits queue, not here: it counts all the same
local id3 = A{ noun = "lengthen", n = 3 }:match(" 3  waiting [^\n]*%[(ED%d+)%]")
has(A{ noun = "edit", action = "apply", id = id3 }, "beat B5 added to S2", "applied as any edit is")
local s3 = A{ noun = "lengthen", n = 3 }
has(s3, "Kept: 220 of 300 words (73%)", "the plan knows")
has(s3, "Not read back for continuity yet", "and that the result was not read")

-- ---- nothing outside the added passages changed ------------------------------------------------------------------------------
local text = file()
for _, r in ipairs(ed.edits(sb.resolve(B))) do
  if r.status == "applied" then
    local body = table.concat(r.after, "\n\n") .. "\n\n"
    local at = text:find(body, 1, true)
    ok(at ~= nil, r.id .. " is in the chapter as it was shown")
    if at then text = text:sub(1, at - 1) .. text:sub(at + #body) end
  end
end
ok(text == before, "without the added passages the chapter is what it was, byte for byte")
local li = A{ noun = "line", action = "list", n = 3 }
hasnt(li, "no paragraph", "every plan line still has its paragraph")
local paras = an.anchored(sb.resolve(B), "chapters/03.md")
local by = {}
for _, q in ipairs(paras) do by[q.id] = q end
ok(by.A2.beat == "B2" and by.A5.beat == "B3" and by.A3.line == "2.2", "the old paragraphs keep their anchors, lines and beats")

-- ---- continuity on the result --------------------------------------------------------------------------------------------------
READ = function(u)
  local id = u:match("%[(A%d+)%][^\n]*New quietly")
  return J{ a = id, kind = "fact", subject = "Bram", body = "Bram is tired.", quote = "New quietly" }
end
local c1 = Mdl{ noun = "lengthen", action = "check", n = 3 }
has(c1, "Read 3 added paragraphs back", "the added paragraphs are read back")
has(c1, "1 proposal for the author", "what they say is proposed, not canon")
ok(#log.read == 1, "in one call")
hasnt(log.read[1], "You are late", "and only they are")
hasnt(A{ noun = "lengthen", n = 3 }, "Not read back", "the plan knows that too")
has(c1, "Continuity:", "and the detectors were run")

-- a new finding is named; one that was there before the plan is not this chapter's doing
local fresh = "New " .. filler(99, "quietly")
PLAN = function() return J{ after = "A6", kind = "beat", beat = "The rain gets into the hay.", lines = { "He moves it." }, words = 100, why = "work" } end
has(A{ noun = "lengthen", action = "plan", n = 3, add = 100 }, "Plan L4", "a finished chapter can be planned again")
A{ noun = "lengthen", action = "run", n = 3 }
CANON = function(u) return u:find("quietly", 1, true) and 'CONTRADICTS F1: "New quietly"' or "NO" end
local k2 = A{ noun = "lengthen", action = "keep", n = 3 }
has(k2, "beat B6 added to S2", "kept")
has(k2, "Read 1 added paragraph back", "the last one decided, the result is read back at once")
has(k2, "contradicts-fact", "and what it breaks is reported")
CANON = function() return "NO" end

-- ---- hand edits in between ---------------------------------------------------------------------------------------------------------
PLAN = function() return J{ after = "A1", kind = "beat", beat = "The kettle ticks.", lines = { "It ticks." }, words = 100, why = "time" } end
A{ noun = "lengthen", action = "plan", n = 3, add = 100 }
A{ noun = "lengthen", action = "run", n = 3 }
put(B .. "/chapters/03.md", (file():gsub("Ada filled the kettle", "Ada filled the big kettle")))
has(A{ noun = "lengthen", action = "keep", n = 3 }, "the span changed since the run", "a paragraph changed by hand is not written over")
has(A{ noun = "lengthen", n = 3 }, " 1  stale", "the passage is stale")
has(A{ noun = "lengthen", action = "run", n = 3 }, " 1  waiting", "and is written again against the new text")
has(A{ noun = "lengthen", action = "keep", n = 3, checks = false }, "beat B7 added to S1", "then it fits")

-- ---- `draft redo` still means the last step drafted ------------------------------------------------------------------------------------
local C = fresh_dir("redo")
put(C .. "/.boggart/story.json", [[{"title":"Redo","manuscript":{"glob":["chapters/*.md"],"number":"^(%d+)","prefer":[""],"done":[""]}}]])
put(C .. "/.boggart/plans/ch01.md", "---\nchapter: 1\ntarget: chapters/01.md\n---\n- One.\n  - [ ] First.\n- Two.\n  - [ ] Second.\n")
local function AC(a) a.book = C; a._author = true; return sc.call(a) end
AC{ noun = "draft", action = "write", n = 1, id = "1", text = "The first paragraph stands here." }
AC{ noun = "draft", action = "write", n = 1, id = "2", text = "The second paragraph stands here." }
WRITE = function() return "An added paragraph, " .. filler(60, "quietly") end
has(AC{ noun = "edit", action = "run", op = "lengthen", n = 1, span = "A1", brief = "Something between.", beat = "1" }, "Pending as ED1", "a paragraph is added")
has(AC{ noun = "edit", action = "apply", id = "ED1" }, "plan beat 1 gained 1 line", "before the last step's")
AC{ noun = "draft", action = "redo", n = 1, text = "The second paragraph, told again." }
local rt = sb.read(C .. "/chapters/01.md")
has(rt, "The first paragraph stands here.", "redo leaves the first alone")
has(rt, "An added paragraph,", "and the added one whole")
has(rt, "The second paragraph, told again.", "and replaces the last step")
hasnt(rt, "The second paragraph stands here.", "only that")

-- ---- a chapter with a plan file and no scenes -------------------------------------------------------------------------------------------
PLAN = function() return J{ after = "A1", kind = "beat", beat = "A pause.", lines = { "She waits." }, words = 100, why = "breath" } end
WRITE = write_as_asked
local pc = AC{ noun = "lengthen", action = "plan", n = 1, add = 100 }
has(pc, "no scenes in the story model, so the new lines go in its plan file", "said before anything is written")
AC{ noun = "lengthen", action = "run", n = 1 }
has(AC{ noun = "lengthen", action = "keep", n = 1 }, "plan beat 1 gained 1 line", "recorded there")

-- a plan that does not name its file, for a chapter kept under a variant name
local D = fresh_dir("variant")
put(D .. "/.boggart/story.json", [[{"title":"Variant","manuscript":{"glob":["chapters/*.md"],"number":"^(%d+)","prefer":["v2"],"done":["v2"]}}]])
put(D .. "/.boggart/plans/ch01.md", "---\nchapter: 1\n---\n- One.\n  - [x] First.\n")
put(D .. "/chapters/01_v2.md", "# One\n\nThe first paragraph stands here.\n")
WRITE = function() return "One more paragraph." end
sc.call{ noun = "edit", action = "run", op = "lengthen", n = 1, span = "A1", brief = "More.", beat = "1", book = D, _author = true }
has(sc.call{ noun = "edit", action = "apply", id = "ED1", book = D, _author = true }, "plan beat 1 gained 1 line", "its plan is still kept in step")
WRITE = write_as_asked

-- ---- typed at the prompt ------------------------------------------------------------------------------------------------------------------
local view = require("story.view")
has(view.command("lengthen 1 +120 book=" .. C, 200, { author = true }), "adding about 120", "/story lengthen 1 +120 plans")
has(view.command("lengthen 1 50% book=" .. C, 200, { author = true }), "Plan L3", "a percentage")
has(view.command("lengthen 1 book=" .. C, 200, { author = true }), "Lengthen L3", "without an amount: how far it got")
has(view.HELP, "/story lengthen <n>", "and the help says so")
has(sc.tool.description, "make chapter 3 longer", "the plain sentence is in the tool's description")
has(sc.tool.input_schema.properties.noun.description, "|lengthen|", "with its noun")

sd.model_impl, bog.session = real_model, real_session
io.write(string.format("story_lengthen: %d passed, %d failed\n", passed, failed))
os.exit(failed == 0 and 0 or 1)
