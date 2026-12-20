-- speak.lua -- read replies aloud.
--
-- Off by default. `/speak on` turns it on for the current project (a story or
-- game project can narrate while a coding project stays quiet), and every
-- finished reply of the foreground session is spoken: prose only, with code,
-- tool output and markdown furniture stripped.
--
-- Engines, in the order `auto` tries them:
--   elevenlabs  ElevenLabs text-to-speech, when a key is set
--               (`/auth key elevenlabs <key>` or ELEVENLABS_API_KEY). The key
--               is attached in C (src/lauth.c, the xi-api-key style); Lua and
--               the model never see it.
--   say         the platform's own voice: macOS `say`, else espeak / spd-say.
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
  say_voice = nil,                       -- `say -v` name; nil = system default
}
M.MAX_CHARS = 2500                       -- per reply; ElevenLabs bills by character
M.TIMEOUT = 60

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
  if #text > M.MAX_CHARS then
    local cut = text:sub(1, M.MAX_CHARS)
    cut = cut:match("^(.*[%.!?])%s") or cut
    text = cut
  end
  return text
end

-- ---- processes ---------------------------------------------------------------
local function find_exe(names)
  local path = os.getenv("PATH") or "/usr/bin:/bin"
  for _, name in ipairs(names) do
    for dir in path:gmatch("[^:]+") do
      local full = dir .. "/" .. name
      local ok, st = pcall(sys.stat, full)
      if ok and st then return full end
    end
  end
end
M.find_exe = find_exe

local playing   -- the uv process handle currently speaking, if any
local current   -- the key of what is being spoken (or synthesized), if any
local gen = 0   -- bumped by stop(), so a synthesis already in flight is dropped

-- What is speaking now: the key passed to speak() (a UI uses its message), or nil.
function M.speaking() return current end

function M.stop()
  gen = gen + 1
  current = nil
  local h = playing
  playing = nil
  if h then pcall(function() h:kill("sigterm") end) end
  if bog.events then pcall(bog.events.emit, "speak:state", { speaking = nil }) end
end

-- Start `file args...` detached from the turn; `after` runs when it exits.
local function play(file, args, after)
  local uv = require("uv")
  local h0 = playing
  playing = nil
  if h0 then pcall(function() h0:kill("sigterm") end) end
  local handle
  local ok, h = pcall(uv.spawn, file, { args = args, stdio = { nil, nil, nil } }, function()
    if playing == handle then
      playing = nil
      current = nil
      if bog.events then pcall(bog.events.emit, "speak:state", { speaking = nil }) end
    end
    if handle and not handle:is_closing() then handle:close() end
    if after then pcall(after) end
  end)
  if not ok or not h then
    if after then pcall(after) end
    return nil, "cannot start " .. tostring(file) .. ": " .. tostring(h)
  end
  handle = h
  playing = h
  return true
end

local function say(text, s)
  local exe = find_exe({ "say", "spd-say", "espeak-ng", "espeak" })
  if not exe then return nil, "no system voice found (say, spd-say or espeak)" end
  local args = {}
  if exe:match("/say$") and s.say_voice then args = { "-v", s.say_voice } end
  args[#args + 1] = text
  return play(exe, args)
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
  local ok, req = pcall(http.begin, {
    url = M.PROVIDER.url .. path, method = method,
    headers = { "content-type: application/json", "accept: " .. (accept or "application/json") },
    auth = true, key_slot = M.PROVIDER.key_slot, auth_style = M.PROVIDER.auth,
    body = body, timeout = M.TIMEOUT,
  })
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
  local body = json.encode({ text = text, model_id = s.model })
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

local function play_file(path)
  local exe = find_exe({ "afplay", "mpg123", "ffplay", "mpv" })
  if not exe then return nil, "no audio player found (afplay, mpg123, ffplay or mpv)" end
  local args = { path }
  if exe:match("/ffplay$") then args = { "-nodisp", "-autoexit", "-loglevel", "quiet", path } end
  if exe:match("/mpv$") then args = { "--no-video", "--really-quiet", path } end
  return play(exe, args, function() os.remove(path) end)
end

-- ---- speaking ----------------------------------------------------------------
local warned = {}
local function note(msg)
  if warned[msg] then return end
  warned[msg] = true
  if bog.events then pcall(bog.events.emit, "speak:notice", { text = msg }) end
  io.stderr:write("speak: ", msg, "\n")
end

-- Speak now, on the calling coroutine (it may yield on the HTTP request).
function M.speak_now(text, s)
  s = s or M.settings()
  text = M.clean(text)
  if text == "" then return nil, "nothing to say" end
  local engine = s.engine
  if engine == "auto" then engine = M.has_key() and "elevenlabs" or "say" end
  if engine == "elevenlabs" then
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

-- Speak in the background: never on the turn's own coroutine. `key` names
-- what is being read (Studio passes the message) so a UI can show which reply
-- is speaking and offer Stop on it.
local seq = 0
function M.speak(text, s, key)
  s = s or M.settings()
  M.stop()
  seq = seq + 1
  local id = "speak:" .. seq
  local mine = gen
  current = key or id
  if bog.events then pcall(bog.events.emit, "speak:state", { speaking = current }) end
  local co = coroutine.create(function()
    if mine ~= gen then return end
    local ok, err = M.speak_now(text, s)
    if mine ~= gen then M.stop() return end   -- stopped while synthesizing
    if not ok then
      current = nil
      if bog.events then pcall(bog.events.emit, "speak:state", { speaking = nil }) end
      if err ~= "nothing to say" then note(tostring(err)) end
    end
  end)
  if bog.sched and bog.sched.add then
    bog.sched.add(id, co, { background = true })
  else
    coroutine.resume(co)
  end
  return id
end

-- ---- wiring: speak each finished foreground reply -----------------------------
local function foreground(session_id)
  local s = bog.active_session and bog.active_session() or bog.session
  return s and (session_id == nil or s.id == nil or s.id == session_id)
end

function M.attach()
  if M._attached or not (bog and bog.events and bog.events.on) then return end
  M._attached = true
  bog.events.on("turn:start", function(ev)
    if current and foreground(ev and ev.session) then M.stop() end
  end)
  bog.events.on("turn:end", function(ev)
    -- A UI that shows the transcript (Studio) reads its own finished replies,
    -- so the same reply is never spoken twice.
    if M.ui_driven then return end
    if not ev or ev.stop == "tool_use" or not foreground(ev.session) then return end
    local s = M.settings()
    if not s.enabled then return end
    local ok, text = pcall(function() return require("take").last_assistant() end)
    if ok and type(text) == "string" and text ~= "" then M.speak(text, s) end
  end)
end

-- ---- /speak -----------------------------------------------------------------
M.USAGE = "/speak on | off | stop | test [text] | engine auto|elevenlabs|say | voice <id> | voices | model <id> | say-voice <name> | status"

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
    w("  voice ", tostring(s.voice), "  model ", tostring(s.model))
    if not M.has_key() then w("  set a key with /auth key elevenlabs <key> or ELEVENLABS_API_KEY") end
  else
    w("usage: ", M.USAGE)
  end
  return table.concat(out, "\n")
end

return M
