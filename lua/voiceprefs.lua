-- voiceprefs.lua -- the dictation settings both front ends share.
--
-- The cTUI and the studio each start dictation (voice.start) and each have a
-- /voice command, so the choices a user makes about it -- which microphone,
-- whether to hear the mic or what the speakers play, which language -- live here, stored once for the machine (a microphone
-- belongs to the machine, not to a project). Every voice.start reads them
-- afresh, so a change applies to the next dictation with no restart.
--
-- settings_fields() also describes these and the read-aloud settings
-- (lua/speak.lua) as fields for the studio's Settings screen, so the screen
-- and /voice, /speak agree about what each value means and what is accepted.
local json = require("json")

local M = {}

local KEY = "voice:prefs"
M.DEFAULTS = { device = nil, language = nil, source = nil }

function M.settings()
  local s = {}
  local ok, raw = pcall(function() return bog.store and bog.store.kv_get(KEY) end)
  if ok and type(raw) == "string" and raw ~= "" then
    local okd, t = pcall(json.decode, raw)
    if okd and type(t) == "table" then for k, v in pairs(t) do s[k] = v end end
  end
  return s
end

function M.set(field, value)
  local s = M.settings()
  s[field] = value
  if bog.store and bog.store.kv_set then bog.store.kv_set(KEY, json.encode(s)) end
  return s
end

local function built() return voice and voice.built and voice.built() end

-- voice.start's options with the saved choices filled in; anything the
-- caller already set wins. $BOGGART_VOICE_DEVICE still applies when no
-- device was saved, because voice.start reads it itself.
function M.start_opts(opts)
  opts = opts or {}
  local s = M.settings()
  if opts.device == nil and s.device then opts.device = s.device end
  if opts.language == nil and s.language then opts.language = s.language end
  if opts.source == nil and s.source then opts.source = s.source end
  return opts
end

-- Resolve a device the user typed to the name voice.devices() reports, so
-- what is stored is the device itself, not a position that changes when a
-- headset is plugged in. nil, err when nothing (or more than one) matches.
function M.resolve_device(want)
  if not built() then return nil, "voice input is not built (configure with -DBOGGART_VOICE=ON)" end
  local list, err = voice.devices()
  if not list then return nil, err end
  local names = {}
  for i, d in ipairs(list) do names[i] = d.name end
  local i, perr = voice._pick_device(names, tostring(want))
  if not i then return nil, perr end
  return names[i]
end

function M.set_device(want)
  want = tostring(want or ""):gsub("^%s+", ""):gsub("%s+$", "")
  if want == "" or want == "default" then
    M.set("device", nil)
    return "voice: the system default microphone"
  end
  local name, err = M.resolve_device(want)
  if not name then return nil, err end
  M.set("device", name)
  return "voice: microphone " .. name
end

function M.set_language(code)
  code = tostring(code or ""):gsub("^%s+", ""):gsub("%s+$", ""):lower()
  if code == "" or code == "default" then
    M.set("language", nil)
    return "voice: language " .. (os.getenv("BOGGART_WHISPER_LANG") or "en") .. " (default)"
  end
  if code ~= "auto" and not code:match("^%a%a%a?$") then
    return nil, "a language is a two- or three-letter code like en or de, or auto"
  end
  M.set("language", code)
  return "voice: language " .. code
end

-- What voice.start listens to: "mic" (the default) or "system", the audio
-- the speakers play, for transcribing a call or a video. Refused, with
-- voice.sources()' reason, where this build or machine cannot capture it,
-- so the next dictation does not fail on a setting that could never work.
local function source_info(name)
  local list = voice.sources and voice.sources() or {}
  for _, s in ipairs(list) do if s.name == name then return s end end
end

function M.set_source(want)
  want = tostring(want or ""):gsub("^%s+", ""):gsub("%s+$", ""):lower()
  if want == "" or want == "default" or want == "mic" then
    M.set("source", nil)
    return "voice: listening to the microphone"
  end
  if want ~= "system" then return nil, "a source is mic or system" end
  if not built() then return nil, "voice input is not built (configure with -DBOGGART_VOICE=ON)" end
  local info = source_info("system")
  if not info then return nil, "this build cannot capture system audio" end
  if not info.available then return nil, info.why or "system audio capture is not available here" end
  M.set("source", "system")
  return "voice: listening to system audio (what the speakers play)"
end

local function source_label(s)
  return (s.source == "system") and "system audio" or "microphone"
end

-- The device list, for /voice devices.
function M.devices_text()
  if not built() then return "voice: not built (configure with -DBOGGART_VOICE=ON)" end
  local list, err = voice.devices()
  if not list then return "voice: " .. tostring(err) end
  if #list == 0 then return "voice: no input devices" end
  local chosen = M.settings().device
  local out = { "voice: input devices (/voice device <name|number|default>)" }
  for i, d in ipairs(list) do
    local mark = (chosen and d.name == chosen) and "*" or (not chosen and d.default) and "*" or " "
    out[#out + 1] = string.format("%s %d  %s%s", mark, i, d.name, d.default and "  (system default)" or "")
  end
  return table.concat(out, "\n")
end

function M.status_text()
  if not built() then return "voice: not built (configure with -DBOGGART_VOICE=ON)" end
  local s = M.settings()
  local lines = {}
  if voice.available() then
    lines[1] = "voice: ready \u{2014} model " .. (voice.model_path() or "?")
  else
    lines[1] = "voice: built, but no model at " .. (voice.model_path() or "?")
  end
  lines[#lines + 1] = "  source " .. source_label(s)
  lines[#lines + 1] = "  microphone " .. (s.device or os.getenv("BOGGART_VOICE_DEVICE") or "system default")
  lines[#lines + 1] = "  language " .. (s.language or os.getenv("BOGGART_WHISPER_LANG") or "en")
  return table.concat(lines, "\n")
end

-- The /voice subcommands that are settings, shared by both front ends.
-- Returns the text to show, or nil when `rest` is not one of these.
M.USAGE = "/voice [toggle|start|stop|ptt|talk|keep|status|devices|device <name|n|default>|source <mic|system>|language <code|auto|default>|download [cancel]]"

function M.command(rest)
  rest = tostring(rest or ""):gsub("^%s+", ""):gsub("%s+$", "")
  local sub, arg = rest:match("^(%S*)%s*(.*)$")
  if sub == "status" then return M.status_text() end
  if sub == "talk" or sub == "keep" then
    return "voice: talking and hearing the answer is in Studio's chat (docs/voice-talk.md)"
  end
  if sub == "devices" then return M.devices_text() end
  if sub == "device" then
    if arg == "" then return "voice: microphone " .. (M.settings().device or "system default") end
    local msg, err = M.set_device(arg)
    return msg or ("voice: " .. tostring(err):gsub("^voice: ", ""))
  end
  if sub == "source" then
    if arg == "" then return "voice: listening to the " .. source_label(M.settings()) end
    local msg, err = M.set_source(arg)
    return msg or ("voice: " .. tostring(err):gsub("^voice: ", ""))
  end
  if sub == "language" then
    if arg == "" then
      return "voice: language " .. (M.settings().language or os.getenv("BOGGART_WHISPER_LANG") or "en")
    end
    local msg, err = M.set_language(arg)
    return msg or ("voice: " .. tostring(err))
  end
  return nil
end

-- ---- the studio's Settings screen ---------------------------------------------
-- Fields as studio/data/core/settingsview.lua draws them: label, value, hint,
-- set(v) -> message | nil, err, and optionally clear() or readonly.
local NOT_SET = "not set"

function M.settings_fields()
  local fields = {}
  local function add(f) fields[#fields + 1] = f end

  -- dictation
  local status, hint
  if not built() then
    status, hint = "not built", "this binary was built without voice (configure with -DBOGGART_VOICE=ON)"
  elseif voice.available() then
    status, hint = "ready", "whisper model at " .. (voice.model_path() or "?")
  else
    status, hint = "no model", "run /voice download, or set BOGGART_WHISPER_MODEL; expected at "
      .. (voice.model_path() or "?")
  end
  add({ key = "voice_status", label = "Dictation", value = status, hint = hint, readonly = true })
  if built() then
    local s = M.settings()
    add({
      key = "voice_device", label = "Dictation microphone",
      value = s.device or "system default",
      hint = "a device name, part of one, or its number in /voice devices",
      set = M.set_device,
      clear = function() return M.set_device("default") end,
    })
    add({
      key = "voice_source", label = "Dictation source",
      value = (s.source == "system") and "system" or "mic",
      hint = "mic, or system to transcribe what the speakers play (a call, a video)",
      set = M.set_source,
      clear = function() return M.set_source("mic") end,
    })
    add({
      key = "voice_language", label = "Dictation language",
      value = s.language or os.getenv("BOGGART_WHISPER_LANG") or "en",
      hint = "en, de, fr ... or auto to detect it (needs a multilingual model)",
      set = M.set_language,
      clear = function() return M.set_language("default") end,
    })
  end

  -- read aloud
  local okspk, spk = pcall(require, "speak")
  if okspk and type(spk) == "table" and spk.settings then
    local s = spk.settings()
    local eleven = (s.engine == "elevenlabs") or (s.engine == "auto" and spk.has_key())
    add({
      key = "speak_enabled", label = "Read replies aloud",
      value = s.enabled and "on" or "off",
      hint = "on or off, for this project; replies are read as they stream",
      set = function(v)
        v = tostring(v):lower()
        local on = (v == "on" or v == "yes" or v == "true" or v == "1")
        if not on and not (v == "off" or v == "no" or v == "false" or v == "0") then
          return nil, "say on or off"
        end
        spk.set("enabled", on)
        if on then spk.attach() else spk.stop() end
        return "read aloud: " .. (on and "on" or "off")
      end,
    })
    add({
      key = "speak_engine", label = "Read-aloud engine",
      value = s.engine .. (s.engine == "auto" and (eleven and " (ElevenLabs)" or " (system voice)") or ""),
      hint = "auto, elevenlabs or say (the system voice); ElevenLabs needs /auth key elevenlabs",
      set = function(v)
        v = tostring(v):lower()
        if v ~= "auto" and v ~= "elevenlabs" and v ~= "say" then return nil, "auto, elevenlabs or say" end
        spk.set("engine", v)
        return "read-aloud engine: " .. v
      end,
    })
    add({
      key = "speak_voice", label = "Read-aloud voice",
      value = (eleven and s.voice) or s.say_voice or "system default",
      hint = eleven and "an ElevenLabs voice id (/speak voices lists them)"
        or "a system voice name (macOS: say -v '?'; Windows: an installed SAPI voice)",
      set = function(v)
        spk.set(eleven and "voice" or "say_voice", v)
        return "read-aloud voice: " .. v
      end,
      clear = function()
        if eleven then spk.set("voice", spk.DEFAULTS.voice) else spk.set("say_voice", nil) end
        return "read-aloud voice: the default"
      end,
    })
    add({
      key = "speak_rate", label = "Read-aloud speed",
      value = tostring(spk.rate(s)),
      hint = string.format("%.1f (slow) to %.1f (fast); 1 is normal", spk.RATE_MIN, spk.RATE_MAX),
      set = function(v)
        local r, err = spk.set_rate(v)
        if not r then return nil, err end
        return "read-aloud speed: " .. tostring(r)
      end,
      clear = function() spk.set("rate", 1.0); return "read-aloud speed: normal" end,
    })
  end
  for _, f in ipairs(fields) do if f.value == nil then f.value = NOT_SET end end
  return fields
end

return M
