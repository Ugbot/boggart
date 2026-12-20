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
local long = sp.clean(("A sentence here. "):rep(400))
ok(#long <= sp.MAX_CHARS and long:sub(-1) == ".", "long text cut at a sentence within MAX_CHARS")
eq(sp.clean("```\nonly code\n```"), "", "a code-only reply says nothing")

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
sp.find_exe = function(names) for _, n in ipairs(names) do if n == "say" or n == "spd-say" then return "/bin/true" end end end
local okf, how = sp.speak_now("Fallback please.", { engine = "elevenlabs", voice = "V", model = "m" })
eq(how, "say", "elevenlabs failure falls back to the system voice")
ok(okf, "fallback spoke")
sp.find_exe = real_say_find
sp.stop()

http.begin, http.pump = real_begin, real_pump
proj.current = saved_current
io.write(string.format("speak: %d passed, %d failed\n", passed, failed))
if failed > 0 then os.exit(1) end
