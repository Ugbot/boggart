-- speak.lua -- read replies aloud.
--
-- Off by default. `/speak on` turns it on for the current project (a story or
-- game project can narrate while a coding project stays quiet), and every
-- reply of the foreground session is spoken as it streams: prose only, with
-- code, tool output and markdown furniture stripped.
--
-- Text is spoken in sentence chunks. A streaming reply is cut at sentence ends
-- as the deltas arrive (never inside an unclosed code fence), each chunk joins
-- a queue, and one chunk is synthesized while the one before it plays, so the
-- first sentence is heard while the model is still writing and a reply of any
-- length is read in full.
--
-- Engines, in the order `auto` tries them:
--   elevenlabs  ElevenLabs text-to-speech, when a key is set
--               (`/auth key elevenlabs <key>` or ELEVENLABS_API_KEY). The key
--               is attached in C (src/lauth.c, the xi-api-key style); Lua and
--               the model never see it.
--   say         the platform's own voice: macOS `say`, Windows SAPI through
--               PowerShell, else spd-say / espeak.
-- An ElevenLabs failure (no key, quota, network) falls back to `say` and says
-- why once, so speech never silently stops.
--
-- Nothing here blocks a turn: synthesis runs as a background scheduler actor
-- and playback is a detached process. A new turn stops whatever is playing.
local json = require("json")

local M = {}

M.PROVIDER = {
  label = "ElevenLabs (text to speech)", url = "https://api.elevenlabs.io",
  wire = "elevenlabs", auth = "xi-api-key",
  key_slot = "elevenlabs", env = "ELEVENLABS_API_KEY",
}
M.DEFAULTS = {
  enabled = false,
  engine = "auto",                       -- auto | elevenlabs | say
  voice = "21m00Tcm4TlvDq8ndOTt",        -- ElevenLabs premade voice "Rachel"
  model = "eleven_multilingual_v2",
  say_voice = nil,                       -- system voice name; nil = system default
  rate = 1.0,                            -- speaking speed, 0.5 (slow) to 2 (fast)
}
-- One synthesis request at most this long. Short enough that the first one
-- comes back quickly; long enough that a reply is not hundreds of requests.
M.CHUNK_CHARS = 400
M.TIMEOUT = 60
M.windows = package.config:sub(1, 1) == "\\"
M.RATE_MIN, M.RATE_MAX = 0.5, 2.0

-- ---- settings, per project -------------------------------------------------
local function project()
  local ok, p = pcall(function() return require("project").current() end)
  return ok and p or "global"
end
local function key() return "speak:" .. tostring(project()) end

function M.settings()
  local s = {}
  for k, v in pairs(M.DEFAULTS) do s[k] = v end
  local ok, raw = pcall(function() return bog.store and bog.store.kv_get(key()) end)
  if ok and type(raw) == "string" and raw ~= "" then
    local okd, t = pcall(json.decode, raw)
    if okd and type(t) == "table" then for k, v in pairs(t) do s[k] = v end end
  end
  return s
end

function M.set(field, value)
  local s = M.settings()
  s[field] = value
  local saved = {}
  for k, v in pairs(s) do if v ~= M.DEFAULTS[k] then saved[k] = v end end
  if bog.store and bog.store.kv_set then bog.store.kv_set(key(), json.encode(saved)) end
  return s
end

-- ---- text: what is worth saying ---------------------------------------------
-- Code, tables and links are for reading; a voice reading `local x = 1` or a
-- URL aloud is noise. Keep the prose and the numbered choices.
function M.clean(text)
  text = tostring(text or "")
  text = text:gsub("```.-```", " ")                 -- fenced code
  text = text:gsub("~~~.-~~~", " ")
  text = text:gsub("<[^>\n]+>", " ")                -- html-ish tags
  text = text:gsub("!%[[^%]]*%]%b()", " ")          -- images
  text = text:gsub("%[([^%]]+)%]%b()", "%1")        -- links keep their text
  text = text:gsub("https?://%S+", " ")
  text = text:gsub("`([^`\n]*)`", "%1")             -- inline code keeps its text
  local lines = {}
  for raw in (text .. "\n"):gmatch("([^\n]*)\n") do
    local line = raw
    if not line:match("^%s*|") then                  -- table rows
      line = line:gsub("^%s*#+%s*", "")             -- headings
      line = line:gsub("^%s*[-*+]%s+", "")          -- bullets
      line = line:gsub("^%s*>%s?", "")              -- quotes
      lines[#lines + 1] = line
    end
  end
  text = table.concat(lines, "\n")
  text = text:gsub("[*_~]+", "")                    -- emphasis marks
  text = text:gsub("[ \t]+", " "):gsub("\n%s*\n+", "\n\n")
  text = text:gsub("^%s+", ""):gsub("%s+$", "")
  return text
end

-- Cleaned text -> chunks of whole sentences, each at most CHUNK_CHARS. A
-- sentence longer than that is cut at the last space that fits.
-- The end of the next sentence in text from pos: its first and last index.
-- "1. " opening a numbered item is not a sentence end, so a choice is never
-- read as a bare number followed by its text.
local function sentence_end(text, pos)
  while true do
    local s, e = text:find("[%.!?][\"')%]]*%s+", pos)
    if not s then return nil end
    local line = text:sub(1, s - 1):match("([^\n]*)$")
    if not line:match("^%s*%d+$") then return s, e end
    pos = e + 1
  end
end

function M.split(text, limit)
  limit = limit or M.CHUNK_CHARS
  local sentences = {}
  local rest = tostring(text or "")
  while rest ~= "" do
    local s, e = sentence_end(rest, 1)
    local para = rest:find("\n%s*\n")
    if para and (not s or para < s) then s, e = para, select(2, rest:find("\n%s*\n")) end
    local piece
    if s then piece, rest = rest:sub(1, e), rest:sub(e + 1) else piece, rest = rest, "" end
    piece = piece:gsub("%s+", " "):gsub("^ ", ""):gsub(" $", "")
    while #piece > limit do
      local cut = piece:sub(1, limit):match("^(.*) ") or piece:sub(1, limit)
      sentences[#sentences + 1] = cut
      piece = piece:sub(#cut + 1):gsub("^ ", "")
    end
    if piece ~= "" then sentences[#sentences + 1] = piece end
  end
  local chunks, cur = {}, nil
  for _, sentence in ipairs(sentences) do
    if cur and #cur + 1 + #sentence <= limit then cur = cur .. " " .. sentence
    else
      if cur then chunks[#chunks + 1] = cur end
      cur = sentence
    end
  end
  if cur then chunks[#chunks + 1] = cur end
  return chunks
end

-- A streaming splitter: feed() it deltas as they arrive and it returns the
-- chunks that are complete -- text up to the last sentence end, outside any
-- code fence that is still open, and not mid-way through a table row --
-- holding back the rest; finish() returns what is left.
function M.streamer()
  local st = { buf = "" }
  local function ready_upto(buf)
    -- an odd number of fences means one is still open: nothing from it on
    local limit, n, at = #buf, 0, 1
    while true do
      local f = buf:find("```", at, true)
      if not f then break end
      n = n + 1
      if n % 2 == 1 then limit = f - 1 end
      at = f + 3
    end
    if n % 2 == 0 then limit = #buf end
    local head = buf:sub(1, limit)
    -- the last sentence end or line end whose line is not a table row
    local best, pos = 0, 1
    while true do
      local s, e = sentence_end(head, pos)
      local nl = head:find("\n", pos, true)
      if nl and (not s or nl < s) then s, e = nl, nl end
      if not s then break end
      local line_start = (head:sub(1, s):match(".*()\n") or 0) + 1
      if s == e and head:sub(s, s) == "\n" then
        best = e
      elseif not head:sub(line_start, s):match("^%s*|") then
        best = e
      end
      pos = e + 1
    end
    return best
  end
  function st:feed(text)
    self.buf = self.buf .. tostring(text or "")
    local upto = ready_upto(self.buf)
    if upto == 0 then return {} end
    local head = self.buf:sub(1, upto)
    self.buf = self.buf:sub(upto + 1)
    return M.split(M.clean(head))
  end
  function st:finish()
    local head = self.buf
    self.buf = ""
    return M.split(M.clean(head))
  end
  return st
end

-- ---- processes ---------------------------------------------------------------
local function find_exe(names)
  local win = M.windows
  local path = os.getenv("PATH") or (win and "" or "/usr/bin:/bin")
  for _, name in ipairs(names) do
    for dir in path:gmatch(win and "[^;]+" or "[^:]+") do
      for _, ext in ipairs(win and { ".exe", "" } or { "" }) do
        local full = dir .. "/" .. name .. ext
        local ok, st = pcall(sys.stat, full)
        if ok and st then return full end
      end
    end
  end
end
M.find_exe = find_exe


-- ---- speed -------------------------------------------------------------------
-- One setting, a multiplier, mapped to each engine's own scale.
function M.rate(s)
  local r = tonumber(s and s.rate) or 1.0
  if r < M.RATE_MIN then r = M.RATE_MIN elseif r > M.RATE_MAX then r = M.RATE_MAX end
  return r
end

-- ---- the system voice ------------------------------------------------------
-- The command that says `text`: exe, args, and a file to remove afterwards
-- (Windows reads the text from one, so nothing is quoted onto a command line).
-- nil, err when the platform has no voice.
local function ps_quote(str) return "'" .. tostring(str):gsub("'", "''") .. "'" end

function M.say_command(text, s)
  s = s or M.settings()
  local rate = M.rate(s)
  if M.windows then
    local exe = M.find_exe({ "powershell", "pwsh" })
    if not exe then return nil, "no system voice found (PowerShell is needed for Windows speech)" end
    local dir = (sys.tmpdir and sys.tmpdir()) or os.getenv("TEMP") or "."
    local file = string.format("%s/boggart-say-%d-%d.txt", dir:gsub("[/\\]$", ""), os.time(), math.random(1, 1e9))
    local f = io.open(file, "wb")
    if not f then return nil, "cannot write " .. file end
    f:write(text); f:close()
    local sapi = math.floor((rate - 1) * 10 + 0.5)
    if sapi < -10 then sapi = -10 elseif sapi > 10 then sapi = 10 end
    local script = "Add-Type -AssemblyName System.Speech; "
      .. "$s = New-Object System.Speech.Synthesis.SpeechSynthesizer; "
      .. "$s.Rate = " .. sapi .. "; "
      .. (s.say_voice and ("$s.SelectVoice(" .. ps_quote(s.say_voice) .. "); ") or "")
      .. "$s.Speak([IO.File]::ReadAllText(" .. ps_quote(file) .. "))"
    return exe, { "-NoProfile", "-NonInteractive", "-Command", script }, file
  end
  local exe = M.find_exe({ "say", "spd-say", "espeak-ng", "espeak" })
  if not exe then return nil, "no system voice found (say, spd-say or espeak)" end
  local args = {}
  local wpm = tostring(math.floor(175 * rate + 0.5))
  if exe:match("/say$") then
    if s.say_voice then args = { "-v", s.say_voice } end
    if rate ~= 1 then args[#args + 1] = "-r"; args[#args + 1] = wpm end
  elseif exe:match("/spd%-say$") then
    if rate ~= 1 then
      local r = math.floor((rate - 1) * 100 + 0.5)
      if r > 100 then r = 100 end
      args = { "-r", tostring(r) }
    end
    if s.say_voice then args[#args + 1] = "-y"; args[#args + 1] = s.say_voice end
  else -- espeak / espeak-ng
    if rate ~= 1 then args = { "-s", wpm } end
    if s.say_voice then args[#args + 1] = "-v"; args[#args + 1] = s.say_voice end
  end
  args[#args + 1] = text
  return exe, args
end

-- ---- ElevenLabs --------------------------------------------------------------
local registered = false
function M.ensure_provider()
  if registered then return true end
  if not (bog and bog.db) then return false end
  local okc, cat = pcall(require, "catalog")
  if not okc then return false end
  local ok, have = pcall(cat.provider, "elevenlabs")
  if ok and have then registered = true; return true end
  registered = pcall(cat.import, { providers = { elevenlabs = M.PROVIDER } }, "seed") and true or false
  return registered
end

function M.has_key()
  local ok, has = pcall(function() return auth and auth.has_key and auth.has_key("elevenlabs") end)
  if ok and has then return true end
  local env = os.getenv(M.PROVIDER.env)
  return env ~= nil and env ~= ""
end

-- Same wait as lua/typesafe.lua: yield the request to the scheduler, or pump
-- the loop when not in a coroutine.
local function wait(req)
  local raw = {}
  while true do
    if coroutine.isyieldable() then coroutine.yield("io", req) else http.pump(50) end
    local chunk = req:take()
    if chunk ~= "" then raw[#raw + 1] = chunk end
    local st, extra = req:status()
    if st == "done" then return extra, table.concat(raw)
    elseif st == "error" then return nil, extra end
  end
end

local function eleven_request(method, path, body, accept)
  if not (http and http.begin) then return nil, "http unavailable" end
  M.ensure_provider()
  local r = {
    url = M.PROVIDER.url .. path, method = method,
    headers = { "content-type: application/json", "accept: " .. (accept or "application/json") },
    auth = true, key_slot = M.PROVIDER.key_slot, auth_style = M.PROVIDER.auth,
    body = body, timeout = M.TIMEOUT,
  }
  local oka, awhy = require("provideraccounts").attach(r)
  if not oka then return nil, awhy end
  local ok, req = pcall(http.begin, r)
  if not ok then return nil, tostring(req) end
  local status, raw = wait(req)
  pcall(function() req:close() end)
  if not status then return nil, tostring(raw) end
  if status < 200 or status >= 300 then
    local okd, e = pcall(json.decode, raw or "")
    local detail = okd and type(e) == "table" and e.detail
    local msg = type(detail) == "table" and (detail.message or detail.status) or detail or raw
    return nil, string.format("ElevenLabs HTTP %d: %s", status, tostring(msg):sub(1, 200))
  end
  return raw
end

-- Synthesize `text` to an mp3 file; returns the path.
function M.synthesize(text, s)
  s = s or M.settings()
  local req = { text = text, model_id = s.model }
  -- ElevenLabs takes speed from 0.7 to 1.2; the rate is clamped to that.
  local rate = M.rate(s)
  if rate ~= 1 then req.voice_settings = { speed = math.max(0.7, math.min(1.2, rate)) } end
  local body = json.encode(req)
  local audio, err = eleven_request("POST",
    "/v1/text-to-speech/" .. tostring(s.voice) .. "?output_format=mp3_44100_128", body, "audio/mpeg")
  if not audio then return nil, err end
  if #audio < 100 then return nil, "ElevenLabs returned no audio" end
  local dir = (sys.tmpdir and sys.tmpdir()) or os.getenv("TMPDIR") or "/tmp"
  local path = string.format("%s/boggart-speak-%d-%d.mp3", dir:gsub("/$", ""), os.time(), math.random(1, 1e9))
  local f = io.open(path, "wb")
  if not f then return nil, "cannot write " .. path end
  f:write(audio); f:close()
  return path
end

function M.voices()
  local raw, err = eleven_request("GET", "/v1/voices")
  if not raw then return nil, err end
  local ok, t = pcall(json.decode, raw)
  if not ok or type(t) ~= "table" then return nil, "unreadable voice list" end
  local out = {}
  for _, v in ipairs(t.voices or {}) do
    out[#out + 1] = { id = v.voice_id, name = v.name, category = v.category }
  end
  return out
end


-- ---- playback ------------------------------------------------------------------
-- One process plays at a time. Chunks wait in `queue` for synthesis and in
-- `ready` (a file, or text for the system voice) to be played; while one plays
-- the next is synthesized, so the gap between chunks is a process start, not a
-- network round trip.
local playing   -- the uv process handle currently speaking, if any
local current   -- the key of what is being spoken (or synthesized), if any
local gen = 0   -- bumped by stop(), so a synthesis already in flight is dropped
local queue, ready = {}, {}
local synth_busy = false
local streaming = false   -- a stream is open: more text may still come
local cur_settings        -- the settings the current reading started with
local eleven_failed       -- this reading fell back to the system voice

local function state_changed()
  if bog.events then pcall(bog.events.emit, "speak:state", { speaking = current }) end
end

-- What is speaking now: the key passed to speak() (a UI uses its message), or nil.
function M.speaking() return current end

local function discard(item) if item and item.path then os.remove(item.path) end end

function M.stop()
  gen = gen + 1
  for _, item in ipairs(ready) do discard(item) end
  queue, ready = {}, {}
  synth_busy, streaming, eleven_failed = false, false, nil
  local was = current
  current = nil
  local h = playing
  playing = nil
  if h then pcall(function() h:kill("sigterm") end) end
  if was ~= nil then state_changed() end
end

-- Start `file args...` detached from the turn; `after` runs when it exits.
local function play(file, args, after)
  local uv = require("uv")
  local h0 = playing
  playing = nil
  if h0 then pcall(function() h0:kill("sigterm") end) end
  local handle
  local ok, h = pcall(uv.spawn, file, { args = args, stdio = { nil, nil, nil } }, function()
    if playing == handle then playing = nil end
    if handle and not handle:is_closing() then handle:close() end
    if after then pcall(after) end
  end)
  if not ok or not h then
    return nil, "cannot start " .. tostring(file) .. ": " .. tostring(h)
  end
  handle = h
  playing = h
  return true
end

local function say(text, s, after)
  local exe, args, tmp = M.say_command(text, s)
  if not exe then return nil, args end
  local ok, err = play(exe, args, function()
    if tmp then os.remove(tmp) end
    if after then after() end
  end)
  if not ok and tmp then os.remove(tmp) end
  return ok, err
end

local function play_file(path, after)
  local exe = M.find_exe({ "afplay", "mpg123", "ffplay", "mpv" })
  if not exe then return nil, "no audio player found (afplay, mpg123, ffplay or mpv)" end
  local args = { path }
  if exe:match("/ffplay[^/]*$") then args = { "-nodisp", "-autoexit", "-loglevel", "quiet", path } end
  if exe:match("/mpv[^/]*$") then args = { "--no-video", "--really-quiet", path } end
  return play(exe, args, function()
    os.remove(path)
    if after then after() end
  end)
end

-- ---- speaking ----------------------------------------------------------------
local warned = {}
local function note(msg)
  if warned[msg] then return end
  warned[msg] = true
  if bog.events then pcall(bog.events.emit, "speak:notice", { text = msg }) end
  io.stderr:write("speak: ", msg, "\n")
end

local function engine_of(s)
  local engine = s.engine
  if engine == "auto" then engine = M.has_key() and "elevenlabs" or "say" end
  return engine
end

-- Speak now, on the calling coroutine (it may yield on the HTTP request).
-- The whole text in one go; speak() and the stream queue chunks instead.
function M.speak_now(text, s)
  s = s or M.settings()
  text = M.clean(text)
  if text == "" then return nil, "nothing to say" end
  if engine_of(s) == "elevenlabs" then
    local path, err = M.synthesize(text, s)
    if path then
      local ok, perr = play_file(path)
      if ok then return true, "elevenlabs" end
      os.remove(path)
      err = perr
    end
    note("ElevenLabs unavailable (" .. tostring(err) .. "); using the system voice")
  end
  local ok, err = say(text, s)
  if ok then return true, "say" end
  return nil, err
end

local seq = 0
local pump

-- Take the next text to synthesize: queued chunks merged up to CHUNK_CHARS,
-- so a backlog that built up while one played becomes one request.
local function next_text()
  local text = table.remove(queue, 1)
  while queue[1] and #text + 1 + #queue[1] <= M.CHUNK_CHARS do
    text = text .. " " .. table.remove(queue, 1)
  end
  return text
end

-- Move the reading along: play what is ready, synthesize the next chunk, and
-- when nothing is left (and no stream is open) say that reading has ended.
-- Called after every change: a chunk queued, a synthesis done, a play ended.
pump = function()
  local mine = gen
  while not playing and ready[1] do
    local item = table.remove(ready, 1)
    if bog.events then pcall(bog.events.emit, "speak:chunk", { text = item.text, key = current }) end
    local ok, err
    if item.path then
      ok, err = play_file(item.path, pump)
      if not ok then
        os.remove(item.path)
        note(tostring(err) .. "; using the system voice")
        ok, err = say(item.text, cur_settings, pump)
      end
    else
      ok, err = say(item.text, cur_settings, pump)
    end
    if not ok then note(tostring(err)) end
  end
  if not synth_busy and queue[1] and #ready < 2 then
    local text = next_text()
    local s = cur_settings or M.settings()
    if engine_of(s) ~= "elevenlabs" or eleven_failed then
      ready[#ready + 1] = { text = text }
      return pump()
    end
    synth_busy = true
    seq = seq + 1
    local co = coroutine.create(function()
      local path, err = M.synthesize(text, s)
      if mine ~= gen then
        if path then os.remove(path) end
        return
      end
      synth_busy = false
      if path then
        ready[#ready + 1] = { path = path, text = text }
      else
        eleven_failed = true
        note("ElevenLabs unavailable (" .. tostring(err) .. "); using the system voice")
        ready[#ready + 1] = { text = text }
      end
      pump()
    end)
    if bog.sched and bog.sched.add then
      bog.sched.add("speak:" .. seq, co, { background = true })
    else
      coroutine.resume(co)
    end
    return
  end
  if current ~= nil and not playing and not synth_busy and not queue[1] and not ready[1]
     and not streaming then
    current = nil
    state_changed()
  end
end

local function enqueue(chunks)
  for _, c in ipairs(chunks) do queue[#queue + 1] = c end
end

-- Begin a reading. `key` names what is being read (Studio passes the message)
-- so a UI can show which reply is speaking and offer Stop on it.
local function begin(s, key)
  M.stop()
  seq = seq + 1
  cur_settings = s or M.settings()
  current = key or ("speak:" .. seq)
  state_changed()
  return gen
end

-- Speak a whole text in the background, in sentence chunks: never on the
-- turn's own coroutine. Returns the reading's token.
function M.speak(text, s, key)
  local token = begin(s, key)
  enqueue(M.split(M.clean(text)))
  pump()
  return token
end

-- Speak a reply while it streams: stream_begin() opens a reading, each
-- stream_feed() hands over the newest delta (and, once it exists, the key of
-- the message it belongs to), stream_end() speaks what is left. A token from
-- an earlier reading is ignored, so a reply the user stopped stays stopped.
local splitter
function M.stream_begin(key, s)
  local token = begin(s, key)
  streaming = true
  splitter = M.streamer()
  return token
end

function M.stream_feed(token, text, key)
  if token ~= gen or not streaming then return end
  if key ~= nil and key ~= current then current = key; state_changed() end
  local chunks = splitter:feed(text)
  if chunks[1] then enqueue(chunks); pump() end
end

function M.stream_end(token)
  if token ~= gen or not streaming then return end
  enqueue(splitter:finish())
  streaming = false
  splitter = nil
  pump()
end

-- Stop a reading, but only if it is still the one `token` opened: a reply
-- the user has since replaced with another is left alone.
function M.cancel(token)
  if token == gen then M.stop() end
end

-- ---- wiring: speak each foreground reply as it streams -------------------------
local function foreground(session_id)
  local s = bog.active_session and bog.active_session() or bog.session
  return s and (session_id == nil or s.id == nil or s.id == session_id)
end

function M.attach()
  if M._attached or not (bog and bog.events and bog.events.on) then return end
  M._attached = true
  local ev = bog.events
  -- handlers are called with (name, payload)
  local token, text_h
  local function close()
    if text_h then ev.off(text_h); text_h = nil end
  end
  ev.on("turn:start", function(_, e)
    if not foreground(e and e.session) then return end
    -- A new turn silences the last reply, unless a UI (Studio) has already
    -- opened the stream that will read this one.
    if current and not streaming then M.stop() end
    -- A UI that shows the transcript reads its own replies, so the same
    -- reply is never spoken twice.
    if M.ui_driven or not M.settings().enabled then return end
    close()
    token = M.stream_begin()
    -- Listening to every delta costs an emit per token, so only while a
    -- reading is open.
    text_h = ev.on("turn:text", function(_, t)
      if foreground(t and t.session) then M.stream_feed(token, t.text) end
    end)
  end)
  ev.on("turn:end", function(_, e)
    if not text_h or not foreground(e and e.session) then return end
    close()
    M.stream_end(token)
  end)
  ev.on("turn:error", function(_, e)
    if not text_h or not foreground(e and e.session) then return end
    close()
    M.stream_end(token)
  end)
end

-- ---- /speak -----------------------------------------------------------------
M.USAGE = "/speak on | off | stop | test [text] | engine auto|elevenlabs|say | voice <id> | voices | model <id> | say-voice <name> | rate <0.5-2> | status"

-- Set the speed from text; returns the stored value or nil, err.
function M.set_rate(v)
  local r = tonumber(v)
  if not r or r < M.RATE_MIN or r > M.RATE_MAX then
    return nil, string.format("rate is a multiplier from %.1f to %.1f (1 is normal)", M.RATE_MIN, M.RATE_MAX)
  end
  M.set("rate", r)
  return r
end

function M.command(rest)
  rest = tostring(rest or ""):gsub("^%s+", ""):gsub("%s+$", "")
  local sub, arg = rest:match("^(%S*)%s*(.*)$")
  local out = {}
  local function w(...) out[#out + 1] = table.concat({ ... }) end
  if sub == "on" then
    M.set("enabled", true); M.attach()
    w("speak: on for project '", tostring(project()), "' (", M.settings().engine, ")")
  elseif sub == "off" then
    M.set("enabled", false); M.stop()
    w("speak: off for project '", tostring(project()), "'")
  elseif sub == "stop" then
    M.stop(); w("speak: stopped")
  elseif sub == "test" then
    M.attach()
    M.speak(arg ~= "" and arg or "Boggart speaking. This is how replies will sound.")
    w("speak: testing")
  elseif sub == "engine" then
    if arg ~= "auto" and arg ~= "elevenlabs" and arg ~= "say" then w("usage: /speak engine auto|elevenlabs|say")
    else M.set("engine", arg); w("speak: engine ", arg) end
  elseif sub == "voice" and arg ~= "" then
    M.set("voice", arg); w("speak: ElevenLabs voice ", arg)
  elseif sub == "model" and arg ~= "" then
    M.set("model", arg); w("speak: ElevenLabs model ", arg)
  elseif sub == "say-voice" then
    M.set("say_voice", arg ~= "" and arg or nil); w("speak: system voice ", arg ~= "" and arg or "(default)")
  elseif sub == "rate" then
    if arg == "" then w("speak: rate ", tostring(M.rate(M.settings())))
    else
      local r, err = M.set_rate(arg)
      w("speak: ", r and ("rate " .. tostring(r)) or err)
    end
  elseif sub == "voices" then
    local list, err = M.voices()
    if not list then w("speak: ", tostring(err))
    else
      local cur = M.settings().voice
      for _, v in ipairs(list) do
        w(v.id == cur and "* " or "  ", v.id, "  ", tostring(v.name), v.category and ("  (" .. v.category .. ")") or "")
      end
      if #list == 0 then w("speak: no voices on this account") end
    end
  elseif sub == "" or sub == "status" then
    local s = M.settings()
    w("speak: ", s.enabled and "on" or "off", " for project '", tostring(project()), "'")
    w("  engine ", s.engine, "  (ElevenLabs key: ", M.has_key() and "set" or "not set", ")")
    w("  voice ", tostring(s.voice), "  model ", tostring(s.model), "  rate ", tostring(M.rate(s)))
    if not M.has_key() then w("  set a key with /auth key elevenlabs <key> or ELEVENLABS_API_KEY") end
  else
    w("usage: ", M.USAGE)
  end
  return table.concat(out, "\n")
end

return M
