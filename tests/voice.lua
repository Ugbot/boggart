-- tests/voice.lua -- the native voice module (src/lvoice.c), exercised headless.
--
-- Two layers, so this suite is green in every build:
--   * Shape + degradation: the `voice` global exists and its API is well-formed
--     whether or not BOGGART_VOICE was compiled in. This is all that runs in the
--     default (voice-OFF) build and in CI.
--   * Transcription: only when the binary was built with voice AND the model is
--     present does it actually transcribe the bundled fixture and assert the
--     words came back. Deterministic and offline -- no mic, no network.
--
-- Run: `boggart --eval tests/voice.lua`. cwd is the repo root under --eval, which
-- the fixture path relies on.

local fails = 0
local function check(ok, msg)
  if not ok then fails = fails + 1; io.write("  FAIL: ", msg, "\n") end
end

-- ---- the module is always present ------------------------------------------
check(type(voice) == "table", "voice global is a table")
check(type(voice.built) == "function", "voice.built is a function")
check(type(voice.available) == "function", "voice.available is a function")
check(type(voice.model_path) == "function", "voice.model_path is a function")
check(type(voice.transcribe_wav) == "function", "voice.transcribe_wav is a function")
check(type(voice.start) == "function", "voice.start is a function")
check(type(voice.stop) == "function", "voice.stop is a function")
check(type(voice.listening) == "function", "voice.listening is a function")

-- ---- streaming contract, mic-free -------------------------------------------
-- These never open a device, so they are safe in CI: nothing is listening yet,
-- so listening() is false and stop() is a no-op returning nil. (The full
-- capture->partials->final path is exercised manually; it needs a microphone.)
check(voice.listening() == false, "voice.listening() is false before any start")
check(voice.stop() == nil, "voice.stop() returns nil when not listening")

-- ---- long dictation is chunked, not cut off (BVOICE-5, BVOICE-14) ----------
-- voice._chunk_selftest runs the capture buffer and commit logic the live
-- path uses, with synthetic speech (0.9 s bursts, 0.3 s gaps) and a fake
-- recogniser that names each burst by its number, so it needs no model, mic
-- or BOGGART_VOICE.
local function burst_list(n)
  local t = {}
  for i = 0, n - 1 do t[#t + 1] = tostring(i) end
  return table.concat(t, " ")
end
check(type(voice._chunk_selftest) == "function", "voice._chunk_selftest is a function")
if type(voice._chunk_selftest) == "function" then
  -- three minutes of speech: every burst transcribed exactly once, in order
  local r = voice._chunk_selftest{ seconds = 180 }
  check(r.dropped == 0, "180 s of speech: nothing dropped (" .. tostring(r.dropped) .. ")")
  check(r.text == burst_list(150), "every burst transcribed once, in order: " .. r.text:sub(1, 80))
  check(r.loud_cuts == 0, "every cut landed in a pause (" .. tostring(r.loud_cuts) .. " in speech)")
  -- settled segments are committed, so a pass decodes only the open tail: it
  -- stays a few seconds long however long dictation runs
  check(type(r.max_pass) == "number" and r.max_pass <= 6 * 16000,
    "a partial pass covers at most ~6 s of audio (" .. tostring(r.max_pass) .. " samples)")
  check(r.commits >= 60, "settled segments are committed as they finish (" .. tostring(r.commits) .. ")")
  local short = voice._chunk_selftest{ seconds = 20 }
  check(r.max_pass == short.max_pass,
    string.format("per-pass length is flat: %d at 3 min, %d at 20 s", r.max_pass or -1, short.max_pass or -1))

  -- with segment commits off, pause commits still bound the buffer
  local p = voice._chunk_selftest{ seconds = 300, settle_ms = 0 }
  check(p.dropped == 0, "pause commits only: nothing dropped")
  check(p.text == burst_list(250), "pause commits only: every burst once, in order")
  check(p.commits >= 10, "pause commits only: committed in chunks (" .. tostring(p.commits) .. ")")
  check(p.loud_cuts == 0, "pause commits only: every cut in a pause")
  check(p.max_pass > 20 * 16000 and p.max_pass <= 26 * 16000,
    "pause commits only: a pass grows to one whisper window (" .. tostring(p.max_pass) .. ")")

  -- without chunking the buffer still stops at its cap, and the loss is counted
  local off = voice._chunk_selftest{ seconds = 150, commit_s = 0 }
  check(off.dropped == off.fed - 120 * 16000,
    "unchunked: audio past the 120 s buffer is counted as dropped (" .. tostring(off.dropped) .. ")")
end

-- ---- choosing a capture device (BVOICE-4) -----------------------------------
-- voice.devices() lists inputs; voice.start{device=...} and
-- $BOGGART_VOICE_DEVICE pick one by exact name, 1-based index, or a part of a
-- name only one device has. The matcher is shared and testable in any build.
check(type(voice.devices) == "function", "voice.devices is a function")
check(type(voice._pick_device) == "function", "voice._pick_device is a function")
if type(voice._pick_device) == "function" then
  local names = { "MacBook Pro Microphone", "BlackHole 2ch", "BlackHole 16ch", "USB Mic" }
  check(voice._pick_device(names, "USB Mic") == 4, "exact name")
  check(voice._pick_device(names, "2") == 2, "1-based index")
  check(voice._pick_device(names, "macbook") == 1, "unique part of a name, any case")
  check(voice._pick_device(names, "BlackHole 16ch") == 3, "exact name beats a shared prefix")
  local i, e = voice._pick_device(names, "blackhole")
  check(i == nil and tostring(e):find("more than one", 1, true), "an ambiguous part is an error: " .. tostring(e))
  i, e = voice._pick_device(names, "Nope")
  check(i == nil and tostring(e):find("no input device", 1, true), "an unknown name is an error: " .. tostring(e))
  i, e = voice._pick_device(names, "9")
  check(i == nil and type(e) == "string", "an index past the end is an error")
end
if type(voice.devices) == "function" then
  local list, err = voice.devices()
  if voice.built() then
    -- a machine with no audio hardware lists nothing, but it is still a list
    check(type(list) == "table" or type(err) == "string", "voice.devices() lists inputs or says why not")
    for _, d in ipairs(list or {}) do
      check(type(d.name) == "string" and type(d.default) == "boolean", "a device has a name and a default flag")
    end
    -- an unknown device is refused before the model or mic are touched
    local ok, serr = voice.start{ device = "no such input device \u{2603}" }
    check(ok == nil and type(serr) == "string", "start with an unknown device is nil,err: " .. tostring(serr))
    check(not voice.listening(), "an unknown device does not leave the mic open")
  else
    check(list == nil and type(err) == "string", "voice.devices() is nil,err when not built")
  end
end

-- ---- well-formed results, in any build -------------------------------------
local built = voice.built()
check(type(built) == "boolean", "voice.built() returns a boolean")

local avail = voice.available()
check(type(avail) == "boolean", "voice.available() returns a boolean")
-- available implies built: you cannot be usable without the code compiled in.
check(not avail or built, "voice.available() implies voice.built()")

local mp = voice.model_path()
check(mp == nil or type(mp) == "string", "voice.model_path() is a string or nil")
if type(mp) == "string" then
  check(mp:match("%.bin$") ~= nil, "model_path names a .bin file: " .. mp)
end

-- ---- degradation: voice-OFF build reports cleanly, never crashes -----------
if not built then
  check(avail == false, "voice.available() is false when not built")
  local text, err = voice.transcribe_wav("tests/fixtures/voice/quick_brown_fox.wav")
  check(text == nil and type(err) == "string",
    "transcribe_wav returns nil,err when voice is not built")
  io.write("ok  voice: shape + degradation (built without BOGGART_VOICE)\n")
  if fails > 0 then io.write(string.format("FAILED: %d assertion(s)\n", fails)); os.exit(1) end
  return
end

-- ---- transcription (voice-ON build) ----------------------------------------
-- Missing model is a graceful nil,err -- CI may build voice without the weights.
if not avail then
  local text, err = voice.transcribe_wav("tests/fixtures/voice/quick_brown_fox.wav")
  check(text == nil and type(err) == "string",
    "transcribe_wav returns nil,err when the model is absent")
  io.write("ok  voice: built, model absent -- reported cleanly (skipped transcription)\n")
  if fails > 0 then io.write(string.format("FAILED: %d assertion(s)\n", fails)); os.exit(1) end
  return
end

-- Built AND model present: the real smoke test. The fixture says the pangram;
-- whisper should recover its distinctive content words.
local fixture = "tests/fixtures/voice/quick_brown_fox.wav"
local text, err = voice.transcribe_wav(fixture)
check(type(text) == "string", "transcribe_wav returns text: " .. tostring(err))
if type(text) == "string" then
  local low = text:lower()
  check(low:find("quick", 1, true) ~= nil, "transcript contains 'quick': " .. text)
  check(low:find("brown", 1, true) ~= nil, "transcript contains 'brown': " .. text)
  check(low:find("fox", 1, true) ~= nil, "transcript contains 'fox': " .. text)
end

-- A missing file is an error, not a crash.
local t2, e2 = voice.transcribe_wav("tests/fixtures/voice/does-not-exist.wav")
check(t2 == nil and type(e2) == "string", "transcribe_wav of a missing file returns nil,err")

if fails == 0 then
  io.write("ok  voice: transcription -> " .. text .. "\n")
else
  io.write(string.format("FAILED: %d assertion(s)\n", fails))
  os.exit(1)
end
