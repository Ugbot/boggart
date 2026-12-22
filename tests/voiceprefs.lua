-- voiceprefs.lua -- the dictation settings shared by the cTUI and the studio
-- (lua/voiceprefs.lua): /voice devices|device|language, what voice.start is
-- given, and the Settings-screen fields for dictation and read aloud
-- (BVOICE-4, BVOICE-12). The audio stack is faked, so no mic or model.
local fails = 0
local function check(ok, msg)
  if not ok then fails = fails + 1; io.write("  FAIL: ", msg, "\n") end
end
local function has(s, needle, msg)
  check(type(s) == "string" and s:find(needle, 1, true) ~= nil, msg .. " -- got: " .. tostring(s))
end

local real_voice = rawget(_G, "voice")
local pick = real_voice._pick_device          -- the real matcher, in any build
local started
local system_why            -- nil: system audio can be captured here
rawset(_G, "voice", {
  built = function() return true end,
  available = function() return true end,
  model_path = function() return "/models/ggml-base.en.bin" end,
  devices = function()
    return { { name = "MacBook Pro Microphone", default = true },
             { name = "BlackHole 2ch", default = false },
             { name = "USB Mic", default = false } }
  end,
  _pick_device = pick,
  sources = function()
    return { { name = "mic", available = true },
             { name = "system", available = system_why == nil, why = system_why } }
  end,
  start = function(opts) started = opts; return true end,
})

if bog.store and bog.store.kv_set then bog.store.kv_set("voice:prefs", "") end
local prefs = require("voiceprefs")

-- ---- choosing the microphone ---------------------------------------------------
check(prefs.settings().device == nil, "no microphone chosen at first")
check(prefs.start_opts({}).device == nil, "unset: voice.start gets no device, so the default opens")
has(prefs.command("devices"), "* 1  MacBook Pro Microphone", "the list marks the default in use")
has(prefs.command("devices"), "3  USB Mic", "the list numbers every input")

has(prefs.command("device blackhole"), "microphone BlackHole 2ch", "a part of a name picks the device")
check(prefs.settings().device == "BlackHole 2ch", "the full name is what is stored")
has(prefs.command("devices"), "* 2  BlackHole 2ch", "the list marks the chosen one")
has(prefs.command("device 3"), "USB Mic", "a number picks by position")
check(prefs.settings().device == "USB Mic", "a number is stored as the name, not the position")
has(prefs.command("device nothing-like-it"), "no input device", "an unknown device is refused")
check(prefs.settings().device == "USB Mic", "and the choice is unchanged")
has(prefs.command("device"), "USB Mic", "/voice device shows the choice")

local o = prefs.start_opts({ on_event = print })
check(o.device == "USB Mic" and o.on_event == print, "voice.start gets the saved microphone and keeps its handler")
check(prefs.start_opts({ device = "other" }).device == "other", "a caller's own device wins")
has(prefs.command("device default"), "system default", "default clears the choice")
check(prefs.start_opts({}).device == nil, "and voice.start is back to the default")

-- ---- language --------------------------------------------------------------------
has(prefs.command("language de"), "language de", "a language code is saved")
check(prefs.start_opts({}).language == "de", "voice.start gets the language")
has(prefs.command("language klingon!"), "two- or three-letter", "nonsense is refused")
check(prefs.settings().language == "de", "and the language is unchanged")
has(prefs.command("language auto"), "auto", "auto lets whisper detect it")
prefs.command("language default")
check(prefs.start_opts({}).language == nil, "default clears it")

has(prefs.command("status"), "ready", "status says the model is ready")
has(prefs.command("status"), "microphone system default", "status names the microphone")
check(prefs.command("toggle") == nil, "the front end's own subcommands are left to it")
has(prefs.USAGE, "devices", "usage mentions devices")

-- ---- the source: microphone or system audio (BVOICE-1) ----------------------------
check(prefs.start_opts({}).source == nil, "unset: voice.start gets no source, so the mic opens")
has(prefs.command("source"), "microphone", "/voice source shows the microphone at first")
has(prefs.command("source system"), "system audio", "system audio can be chosen")
check(prefs.settings().source == "system", "and is stored")
check(prefs.start_opts({}).source == "system", "the next dictation listens to system audio")
check(prefs.start_opts({ source = "mic" }).source == "mic", "a caller's own source wins")
has(prefs.command("status"), "source system audio", "status names the source")
has(prefs.command("source speakers"), "mic or system", "an unknown source is refused")
check(prefs.settings().source == "system", "and the source is unchanged")
has(prefs.command("source mic"), "microphone", "mic goes back to the microphone")
check(prefs.start_opts({}).source == nil, "and voice.start is back to the mic")
system_why = "system audio capture needs macOS 14.2 or later"
has(prefs.command("source system"), "macOS 14.2", "where it cannot work, the reason is given")
check(prefs.settings().source == nil, "and nothing is stored")
system_why = nil
has(prefs.USAGE, "source <mic|system>", "usage mentions the source")

-- ---- the Settings screen ---------------------------------------------------------
local function field(key)
  for _, f in ipairs(prefs.settings_fields()) do if f.key == key then return f end end
end
local st = field("voice_status")
check(st and st.readonly and st.value == "ready", "dictation status is shown, read-only")
has(st and st.hint, "/models/ggml-base.en.bin", "with the model path")
local dev = field("voice_device")
check(dev and dev.value == "system default", "the microphone field shows the default")
has(select(1, dev.set("usb")), "USB Mic", "setting the microphone field resolves the name")
check(field("voice_device").value == "USB Mic", "and the field shows it after")
check(prefs.start_opts({}).device == "USB Mic", "the next dictation uses it, no restart")
local bad, why = dev.set("nope")
check(bad == nil and type(why) == "string", "an unknown microphone is refused with a reason")
dev.clear()
check(field("voice_device").value == "system default", "clear goes back to the default")
local src = field("voice_source")
check(src and src.value == "mic", "the source field shows mic")
has(select(1, src.set("system")), "system audio", "the source field chooses system audio")
check(field("voice_source").value == "system", "and shows it after")
src.clear()
check(prefs.start_opts({}).source == nil, "clear goes back to the mic")

local sp = require("speak")
local proj = require("project")
local saved_current = proj.current
proj.current = function() return "voiceprefs-test" end
if bog.store and bog.store.kv_set then bog.store.kv_set("speak:voiceprefs-test", "") end
local on = field("speak_enabled")
check(on and on.value == "off", "read aloud shows off")
has(select(1, on.set("on")), "on", "the read-aloud field turns it on")
check(sp.settings().enabled == true, "and that is the /speak setting")
check(select(1, on.set("maybe")) == nil, "only on or off")
on.set("off")
local rate = field("speak_rate")
check(rate and rate.value == "1.0", "speed shows normal: " .. tostring(rate and rate.value))
has(select(1, rate.set("1.5")), "1.5", "speed is set")
check(sp.rate(sp.settings()) == 1.5, "and the next reading uses it")
check(select(1, rate.set("9")) == nil, "an out-of-range speed is refused")
rate.clear()
check(sp.rate(sp.settings()) == 1.0, "clear is normal speed")
local eng = field("speak_engine")
check(select(1, eng.set("bogus")) == nil, "an unknown engine is refused")
eng.set("say")
local voice_f = field("speak_voice")
voice_f.set("Samantha")
check(sp.settings().say_voice == "Samantha", "with the system engine the voice field sets the system voice")
voice_f.clear()
check(sp.settings().say_voice == nil, "and clear goes back to the default voice")
proj.current = saved_current

-- ---- not built: the fields still describe the truth -------------------------------
rawset(_G, "voice", { built = function() return false end })
local nb = prefs.settings_fields()
check(nb[1].key == "voice_status" and nb[1].value == "not built", "not built is said, not hidden")
check(field("voice_device") == nil, "no microphone field when there is no voice")
has(prefs.command("devices"), "not built", "/voice devices says it is not built")
local m, e = prefs.set_device("x")
check(m == nil and tostring(e):find("not built", 1, true), "choosing a device without voice is refused")

rawset(_G, "voice", real_voice)
if bog.store and bog.store.kv_set then bog.store.kv_set("voice:prefs", "") end
if fails > 0 then io.write(string.format("FAILED: %d assertion(s)\n", fails)); os.exit(1) end
io.write("ok  voiceprefs: microphone, source, language, settings fields\n")
