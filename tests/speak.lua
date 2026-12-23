-- speak.lua -- /speak: text cleaning, per-project settings, the ElevenLabs
-- request shape (key attached in C via key_slot + the xi-api-key style), and
-- the fallback to the system voice.
local sp = require("speak")
local json = require("json")
local passed, failed = 0, 0
local function ok(c, what) if c then passed = passed + 1 else failed = failed + 1; io.write("FAIL: ", what, "\n") end end
local function eq(a, b, what) ok(a == b, what .. " (" .. tostring(a) .. " ~= " .. tostring(b) .. ")") end

-- ---- what gets said ----------------------------------------------------------
local c = sp.clean("# Scene\nYou stand at the **gate**.\n\n```lua\nlocal x=1\n```\n"
  .. "| a | b |\n1. Open it\n- Walk away\n> a quote\n[the map](http://x.y/m) and `brass key` https://z.q/r")
ok(c:find("You stand at the gate.", 1, true), "prose kept, emphasis stripped")
ok(not c:find("local x", 1, true), "fenced code dropped")
ok(not c:find("| a |", 1, true), "table rows dropped")
ok(c:find("1. Open it", 1, true), "numbered choices kept")
ok(c:find("Walk away", 1, true) and not c:find("- Walk", 1, true), "bullet marks dropped")
ok(c:find("the map", 1, true) and not c:find("http", 1, true), "links keep their text, urls dropped")
ok(c:find("brass key", 1, true) and not c:find("`", 1, true), "inline code keeps its text")
ok(not c:find("^Scene#") and c:find("^Scene"), "heading marks dropped")
eq(sp.clean("```\nonly code\n```"), "", "a code-only reply says nothing")

-- ---- long replies are read in full, in sentence chunks (BVOICE-13) ------------
local function words(t) local n = 0; for _ in t:gmatch("%S+") do n = n + 1 end; return n end
local long = {}
for i = 1, 400 do long[#long + 1] = "Sentence number " .. i .. " is here." end
long = table.concat(long, " ")
ok(sp.clean(long) == long, "clean no longer cuts a long reply")
local chunks = sp.split(sp.clean(long))
ok(#chunks > 10, "a long reply becomes many chunks (" .. #chunks .. ")")
local all, fits, whole = {}, true, true
for _, c in ipairs(chunks) do
  all[#all + 1] = c
  if #c > sp.CHUNK_CHARS then fits = false end
  if not c:match("%.$") then whole = false end
end
ok(fits, "every chunk is at most CHUNK_CHARS")
ok(whole, "chunks end at sentence ends")
ok(table.concat(all, " ") == long, "the chunks are the whole reply, in order")
local runon = sp.split(("word "):rep(300))
ok(#runon >= 3 and #runon[1] <= sp.CHUNK_CHARS and runon[1]:sub(-1) ~= " ",
   "a sentence longer than a chunk is cut at a space")
eq(words(table.concat(runon, " ")), 300, "and nothing of it is lost")
eq(sp.split("Pick one:\n1. Open it\n2. Walk away")[1], "Pick one: 1. Open it 2. Walk away",
   "a numbered choice stays with its text")

-- streaming: chunks come out as sentences complete, code never
local st = sp.streamer()
local heard = {}
local function feed(t) for _, c in ipairs(st:feed(t)) do heard[#heard + 1] = c end end
feed("The gate is ")
eq(#heard, 0, "half a sentence is held back")
feed("locked. You hear")
eq(heard[1], "The gate is locked.", "a finished sentence is spoken while the reply streams")
feed(" footsteps. Here is code:\n```lua\nlocal x = 1.")
feed(" y = 2. z\n")
eq(#heard, 2, "nothing inside an open code fence is spoken")
feed("```\nAfter the code. Then **bold** words")
local rest = st:finish()
for _, c in ipairs(rest) do heard[#heard + 1] = c end
local said = table.concat(heard, " ")
ok(not said:find("local x", 1, true) and not said:find("y = 2", 1, true), "the fenced code was dropped: " .. said)
ok(said:find("You hear footsteps.", 1, true) and said:find("After the code.", 1, true)
   and said:find("Then bold words", 1, true), "all the prose was spoken, in order: " .. said)
local tbl = sp.streamer()
eq(#tbl:feed("| a. | b |"), 0, "a table row is not cut at its full stop")

-- ---- settings are per project --------------------------------------------------
local proj = require("project")
local saved_current = proj.current
local which = "p1"
proj.current = function() return which end
if bog.store and bog.store.kv_set then bog.store.kv_set("speak:p1", ""); bog.store.kv_set("speak:p2", "") end
sp.set("enabled", true)
ok(sp.settings().enabled == true, "enabled in p1")
which = "p2"
ok(sp.settings().enabled == false, "p2 unaffected by p1")
eq(sp.settings().engine, "auto", "default engine auto")
which = "p1"
sp.set("voice", "VOICE123")
eq(sp.settings().voice, "VOICE123", "voice saved")
ok(sp.command("engine bogus"):find("usage", 1, true), "bad engine rejected")
sp.command("engine say")
eq(sp.settings().engine, "say", "engine set by command")
ok(sp.command("status"):find("speak: on", 1, true), "status reports on")
sp.command("off")
ok(sp.settings().enabled == false, "/speak off")
ok(sp.command("frobnicate"):find("usage", 1, true), "unknown subcommand prints usage")

-- ---- the ElevenLabs request ----------------------------------------------------
local real_begin, real_pump = http.begin, http.pump
local captured
local function fake(status, body)
  http.begin = function(spec)
    captured = spec
    local done = false
    return {
      take = function() if done then return "" end; done = true; return body end,
      status = function() return "done", status end,
      close = function() end,
    }
  end
  http.pump = function() end
end

fake(200, ("\255\251"):rep(200))
local path, err = sp.synthesize("Hello there.", { voice = "V1", model = "eleven_flash_v2_5" })
ok(path ~= nil, "synthesize returns a file (" .. tostring(err) .. ")")
eq(captured.url, "https://api.elevenlabs.io/v1/text-to-speech/V1?output_format=mp3_44100_128", "tts url carries voice and format")
eq(captured.method, "POST", "tts is a POST")
eq(captured.auth, true, "credential attached in C")
eq(captured.key_slot, "elevenlabs", "elevenlabs key slot")
eq(captured.auth_style, "xi-api-key", "xi-api-key header style")
local sent = json.decode(captured.body)
eq(sent.text, "Hello there.", "text sent")
eq(sent.model_id, "eleven_flash_v2_5", "model sent")
local headers = table.concat(captured.headers, "\n")
ok(headers:find("accept: audio/mpeg", 1, true), "asks for audio/mpeg")
ok(not headers:lower():find("xi-api-key", 1, true), "no key header built in Lua")
if path then
  local f = io.open(path, "rb"); local data = f and f:read("a"); if f then f:close() end
  eq(data and #data, 400, "audio written to the file")
  os.remove(path)
end

fake(401, json.encode({ detail = { status = "invalid_api_key", message = "Invalid API key" } }))
local p2, e2 = sp.synthesize("x", { voice = "V1", model = "m" })
ok(p2 == nil and tostring(e2):find("401", 1, true) and tostring(e2):find("Invalid API key", 1, true),
   "an API error is reported with its message: " .. tostring(e2))

fake(200, json.encode({ voices = { { voice_id = "a1", name = "Ava", category = "premade" } } }))
local vs = sp.voices()
ok(vs and vs[1] and vs[1].id == "a1" and vs[1].name == "Ava", "voices listed")
eq(captured.url, "https://api.elevenlabs.io/v1/voices", "voices url")

-- an ElevenLabs failure falls back to the system voice
local real_say_find = sp.find_exe
local spoke_with
fake(500, "boom")
local true_bin = sys.stat("/bin/true") and "/bin/true" or "/usr/bin/true" -- macOS has only the latter
sp.find_exe = function(names) for _, n in ipairs(names) do if n == "say" or n == "spd-say" then return true_bin end end end
local okf, how = sp.speak_now("Fallback please.", { engine = "elevenlabs", voice = "V", model = "m" })
eq(how, "say", "elevenlabs failure falls back to the system voice")
ok(okf, "fallback spoke")
sp.find_exe = real_say_find
sp.stop()

-- ---- speed ----------------------------------------------------------------------
fake(200, ("\255\251"):rep(200))
local p3 = sp.synthesize("Quick.", { voice = "V1", model = "m", rate = 1.5 })
local sent3 = json.decode(captured.body)
eq(sent3.voice_settings and sent3.voice_settings.speed, 1.2, "ElevenLabs speed is the rate, clamped to 1.2")
if p3 then os.remove(p3) end
local p4 = sp.synthesize("Normal.", { voice = "V1", model = "m" })
eq(json.decode(captured.body).voice_settings, nil, "normal rate sends no voice settings")
if p4 then os.remove(p4) end
local r1, rerr = sp.set_rate("3")
ok(r1 == nil and rerr:find("0.5", 1, true), "an out-of-range rate is refused")
eq(sp.set_rate("1.25"), 1.25, "a rate is stored")
eq(sp.settings().rate, 1.25, "and read back")
ok(sp.command("rate 0.8"):find("rate 0.8", 1, true), "/speak rate sets it")

-- The system voice is found on PATH, so the tests put stand-in programs on a
-- PATH of their own; each one exits at once.
local uv = require("uv")
local bindir = os.getenv("HOME") .. "/speak-bin-" .. tostring(os.time())
sys.mkdir_p(bindir)
local function mkexe(name)
  local f = io.open(bindir .. "/" .. name, "wb"); f:write("#!/bin/sh\nexit 0\n"); f:close()
  os.execute("chmod +x '" .. bindir .. "/" .. name .. "'")
end
mkexe("say")
local real_path = os.getenv("PATH")
local function with_path(dir, fn)
  uv.os_setenv("PATH", dir)
  local okr, a, b, c = pcall(fn)
  uv.os_setenv("PATH", real_path)
  assert(okr, a)
  return a, b, c
end
do
  local exe, args = with_path(bindir, function() return sp.say_command("Hi.", { rate = 1.2, say_voice = "Alex" }) end)
  eq(exe, bindir .. "/say", "macOS say found on PATH")
  eq(table.concat(args, " "), "-v Alex -r 210 Hi.", "say gets the voice and words per minute")
  sp.windows = true
  mkexe("powershell.exe")
  local wexe, wargs, wtmp = with_path(bindir, function() return sp.say_command("It's here.", { rate = 1.5, say_voice = "Zira" }) end)
  sp.windows = false
  eq(wexe, bindir .. "/powershell.exe", "Windows speaks through PowerShell")
  local script = wargs and wargs[#wargs] or ""
  ok(script:find("System.Speech", 1, true) and script:find("$s.Rate = 5", 1, true)
     and script:find("SelectVoice('Zira')", 1, true), "SAPI gets the rate and voice: " .. script)
  ok(not script:find("It's here", 1, true), "the text is not on the command line")
  local f = wtmp and io.open(wtmp, "rb"); local body = f and f:read("a"); if f then f:close() end
  eq(body, "It's here.", "the text is in a file SAPI reads")
  if wtmp then os.remove(wtmp) end
  local none, nerr = with_path(bindir .. "/nothing", function() return sp.say_command("x", {}) end)
  ok(none == nil and type(nerr) == "string", "no system voice is nil, err")
end

-- ---- the queue plays every chunk, in order, one at a time ------------------------
if bog.events and bog.events.on then
  sp.set("engine", "say")
  local played = {}
  local h = bog.events.on("speak:chunk", function(_, e) played[#played + 1] = e.text end)
  local function drain()
    local t0 = os.time()
    while sp.speaking() ~= nil and os.time() - t0 < 20 do uv.run("once") end
  end
  with_path(bindir, function()
    sp.speak(long, { engine = "say", rate = 1 }, "reply-1")
    eq(sp.speaking(), "reply-1", "the reading is keyed by its message")
    drain()
  end)
  eq(sp.speaking(), nil, "the reading ends after the last chunk")
  ok(table.concat(played, " ") == long, "the whole long reply was played, in order (" .. #played .. " chunks)")

  -- streaming: the first sentence plays before the reply has finished
  played = {}
  with_path(bindir, function()
    local tok = sp.stream_begin(nil, { engine = "say", rate = 1 })
    sp.stream_feed(tok, "First sentence here. And the sec")
    eq(played[1], "First sentence here.", "the first sentence plays while the reply streams")
    sp.stream_feed(tok, "ond one.", "reply-2")
    eq(sp.speaking(), "reply-2", "the stream takes its message's key once it exists")
    sp.stream_end(tok)
    drain()
    -- a stopped stream ignores its old token
    local tok2 = sp.stream_begin()
    sp.stop()
    sp.stream_feed(tok2, "Should not play. ")
    sp.stream_end(tok2)
  end)
  eq(table.concat(played, " "), "First sentence here. And the second one.", "the streamed reply was played in full")
  eq(sp.speaking(), nil, "a stopped stream stays stopped")

  -- the cTUI path: the turn's own events drive the stream
  played = {}
  sp.set("enabled", true)
  sp.set("rate", 1)
  sp.attach()
  -- a session id, so a delta from another session can be told apart
  local had_id = bog.session and bog.session.id
  if bog.session and not had_id then bog.session.id = "speak-test-session" end
  local sid = bog.session and bog.session.id
  with_path(bindir, function()
    bog.events.emit("turn:start", { session = sid })
    bog.events.emit("turn:text", { session = sid, text = "Streamed from the turn. More" })
    eq(played[1], "Streamed from the turn.", "turn:text deltas are spoken as they arrive")
    bog.events.emit("turn:text", { session = "someone-else", text = " NOT THIS." })
    bog.events.emit("turn:text", { session = sid, text = " text." })
    bog.events.emit("turn:end", { session = sid, stop = "end_turn" })
    drain()
  end)
  eq(table.concat(played, " "), "Streamed from the turn. More text.", "the reply was spoken in full, and only the foreground's")
  sp.set("enabled", false)
  if bog.session and not had_id then bog.session.id = nil end
  bog.events.off(h)
end
os.execute("rm -rf '" .. bindir .. "'")

http.begin, http.pump = real_begin, real_pump
proj.current = saved_current
io.write(string.format("speak: %d passed, %d failed\n", passed, failed))
if failed > 0 then os.exit(1) end
