-- welcomeview.lua -- the first thing a new install shows.
--
-- Someone downloads one file and runs it. Until now what they got was an empty
-- conversation and a grey line saying there were no credentials, which is a
-- diagnosis rather than an onboarding: it names a problem and offers nothing to
-- press. Everything needed to fix it existed, behind command names you can only
-- learn from documentation you have not read yet.
--
-- So this screen has one job: get from "I have a binary" to "I have sent a
-- message". It says what boggart is, offers the two ways to reach a model as
-- buttons rather than commands -- a hosted provider picked from the model
-- catalog, or a local server -- tests the connection and says in plain words
-- whether it worked, then offers a few first things to ask, says where the
-- files live, and gets out of the way.
--
-- Two things it deliberately does not do:
--
--   * It does not invent a second HTTP path to test with. The test is a real
--     turn through bog.api.run_on, driven the way agentview.lua drives one, so
--     the thing it proves is the thing the agent will do next. api.lua already
--     classifies auth, endpoint and model failures; a private probe would be a
--     second opinion, and the two would eventually disagree.
--
--   * It does not display an API key. Credentials live in C (src/lauth.c) and
--     are write-only from Lua: this screen can set one and can ask for a mask,
--     and that is all it will ever be able to do.
local core = require "core"
local common = require "core.common"
local style = require "core.style"
local ui = require "core.ui"
local View = require "core.view"
local widgets = require "core.widgets"
local diagram = require "core.diagram"

local WelcomeView = View:extend()

-- What DwarfStar (ds4-server) serves on, and the address in every local-model
-- example we ship. A suggestion until something uses it -- see apply().
local DEFAULT_LOCAL = "http://127.0.0.1:8000"

-- Offered as buttons on the Anthropic route. A local endpoint gets its list
-- from the server instead (fetch_models), which is better than a guess.
local ANTHROPIC_MODELS = { "claude-opus-5-5", "claude-fable-5-2", "claude-sonnet-5-5", "claude-haiku-5-5" }

local NOT_SET = "not set"

-- The connection test, as small as a turn can be: no tools, no boggart system
-- prompt (which is thousands of tokens of tool documentation), one word back.
local TEST_TEXT = "Reply with the single word OK."
local TEST_SYSTEM = "You are answering a connection test. Reply with one word."

-- api.lua's error kinds, said the way you would say them to someone who has not
-- read any documentation. The kind is the classification; this is only the
-- wording. api.lua's own .message goes underneath, because it carries the
-- status code and the server's explanation, and its .hint does not, because the
-- hint is written for the CLI ("re-run `ant auth login`", "curl ...") and this
-- screen has the buttons the hint is describing.
local VERDICT = {
  auth        = "That key was not accepted.",
  endpoint    = "Nothing answered at that address.",
  model       = "The server answered, but not for that model.",
  bad_request = "The server understood us and refused the request.",
  rate_limit  = "The credentials work -- the account is rate limited right now.",
  overloaded  = "The service is busy. Not your configuration; try again.",
  server      = "The server failed. Not your configuration.",
  stream      = "The reply started and then broke off part-way.",
}

local INTRO = "A coding agent that reads your files, edits them, runs commands, "
  .. "and rewrites its own source. This window is the whole application: you "
  .. "work by talking to it, and it does the work on this machine."

-- Prose wraps; labels elide. The difference matters at 420 pixels, where a
-- fixed three-line paragraph would otherwise run past the column. The view is
-- clipped to its rect (Node:draw), but hits still have to land inside it -- a
-- button drawn past the edge is a button you cannot press.
--
-- Counting characters is enough here and nowhere else in this app: every string
-- this wraps is ASCII we wrote, in the monospace font. Anything from a server
-- (a model name, an error) is elided instead, because that can be any script
-- and would need agentview.lua's cell-width wrapper.
local function wrap(text, cols)
  local lines, line = {}, ""
  for word in text:gmatch("%S+") do
    if line == "" then line = word
    elseif #line + 1 + #word <= cols then line = line .. " " .. word
    else lines[#lines + 1] = line; line = word end
  end
  if line ~= "" then lines[#lines + 1] = line end
  return lines
end

-- Text that does not fit is elided rather than drawn past its box: a data
-- directory under a temporary HOME is long, and an endpoint or a model name is
-- whatever a server or a person supplied.
--
-- The bisection walks CHARACTERS. Over bytes it lands part-way through any
-- multi-byte character -- and this file's own comment two paragraphs up says
-- that anything from a server "can be any script", which is exactly the input
-- that breaks it: both the measurement and the drawn result are then made from
-- a string the decoder cannot read.
local ui = require "core.ui"
local elide = ui.elide   -- one shared implementation now (core/ui.lua)

-- What C is willing to say about the key: a mask, and where the value came
-- from. "(unset)" is a sentinel for the caller rather than a phrase to put in
-- front of a person, so it becomes nil.
--
-- `source` is "stored" or the name of the environment variable that is winning
-- (src/lauth.c names it, because WHICH variable matters when it is the wrong one).
local function key_summary(slot)
  local ok, masked, source
  if slot then ok, masked, source = pcall(auth.masked, slot)
  else ok, masked, source = pcall(auth.masked) end
  if not ok or not masked or masked == "" or masked == "(unset)" then return nil end
  return masked, source
end

local function from_env(source) return source ~= nil and source ~= "stored" end

local function configured()
  local ok, has = pcall(function() return auth.has_key() or auth.base_url() end)
  return ok and has and true or false
end

-- ---------------------------------------------------------------------------
-- Provider presets
-- ---------------------------------------------------------------------------
--
-- The hosted providers the model catalog knows (lua/models.json, seeded into
-- the store), so the key route is not Anthropic-only: picking one is picking
-- its URL, wire and key slot together, which is three settings nobody new can
-- be expected to know. Local servers stay on the other route, which asks the
-- server what it serves; a catalog row cannot know what you have loaded.

local ANTHROPIC = {
  name = "anthropic", label = "Anthropic", url = "https://api.anthropic.com",
  wire = "anthropic", key_slot = "anthropic", env = "ANTHROPIC_API_KEY",
}
local WIRES = { anthropic = true, openai = true, responses = true }

-- Asked several times a frame (the row, the stray-endpoint check), so held for
-- a couple of seconds: a catalog import is rare, a store query per call is not.
local providers_cache, providers_at = nil, -math.huge

function WelcomeView.providers()
  local now = system.get_time()
  if providers_cache and now - providers_at < 2 then return providers_cache end
  local out, have_anthropic = {}, false
  local ok, rows = pcall(function() return require("catalog").providers() end)
  for _, p in ipairs(ok and rows or {}) do
    -- https only: the catalog's local rows point at 127.0.0.1, and a row whose
    -- wire is not a chat wire (a typed judge) is not something to talk to.
    if type(p.url) == "string" and p.url:match("^https://") and WIRES[p.wire or ""] then
      out[#out + 1] = {
        name = p.name, label = p.label or p.name, url = p.url, wire = p.wire,
        key_slot = p.key_slot or p.name, env = p.env,
      }
      have_anthropic = have_anthropic or p.name == "anthropic"
    end
  end
  if not have_anthropic then table.insert(out, 1, ANTHROPIC) end
  -- Anthropic first (it is what the default endpoint is), then by label.
  table.sort(out, function(a, b)
    if (a.name == "anthropic") ~= (b.name == "anthropic") then return a.name == "anthropic" end
    return a.label < b.label
  end)
  providers_cache, providers_at = out, now
  return out
end

local function provider_named(name)
  for _, p in ipairs(WelcomeView.providers()) do
    if p.name == name then return p end
  end
  return nil
end

-- The provider a stored endpoint already is, if it is one of the presets.
local function provider_for_url(url)
  if not url then return nil end
  url = url:gsub("/+$", "")
  for _, p in ipairs(WelcomeView.providers()) do
    if p.url:gsub("/+$", "") == url then return p end
  end
  return nil
end

-- What the catalog says a provider serves. Anthropic falls back to the list
-- this build ships, so an empty catalog still offers something to press.
local function provider_models(p)
  local ids = {}
  local ok, rows = pcall(function() return require("catalog").models{ provider = p.name } end)
  for _, m in ipairs(ok and rows or {}) do
    if type(m.id) == "string" then ids[#ids + 1] = m.id end
  end
  table.sort(ids)
  if p.name ~= "anthropic" then return ids end
  -- The current models first, in the order this build recommends them; the
  -- catalog's older ids after, so the first button is not whichever sorts first.
  local out, have = {}, {}
  for _, id in ipairs(ANTHROPIC_MODELS) do out[#out + 1] = id; have[id] = true end
  for _, id in ipairs(ids) do if not have[id] then out[#out + 1] = id end end
  return out
end

-- ---------------------------------------------------------------------------
-- What next
-- ---------------------------------------------------------------------------
--
-- Once a model answers, the screen's last job is the first move. A blank
-- conversation is a blank canvas; these are runnable suggestions, each one
-- click, that work in any repository (docs/ux-review.md 2.1). `send` false
-- puts the text in the composer instead, for the one that needs finishing.

WelcomeView.NEXT_STEPS = {
  { label = "Explain this repository",
    prompt = "Explain this repository: what it is, how it is laid out, and where I should start reading.",
    send = true },
  { label = "Review my uncommitted changes",
    prompt = "Review my uncommitted changes (git status and git diff) and point out anything that looks wrong.",
    send = true },
  { label = "Write a tool for...",
    prompt = "Write yourself a tool that ",
    send = false },
}

-- One line on what boggart does that other agents do not, with the door to it.
-- The Library is where the tools it writes for itself collect, and it was
-- three clicks deep with nothing pointing at it (docs/ux-review.md 2.5).
WelcomeView.LIBRARY_LINE = "It writes its own tools as you work; they collect in the Library."
WelcomeView.LIBRARY_LABEL = "Open the Library"

function WelcomeView.open_library()
  if core.studio and core.studio.open_library then return core.studio.open_library("tools") end
  require("core.command").perform("agent:library")
end

-- ---------------------------------------------------------------------------
-- First run
-- ---------------------------------------------------------------------------

-- Where boggart keeps its files. Asked at runtime, never spelled out: the
-- directory is not ~/.boggart on every platform, and the policy that decides it
-- is C's (src/bogpaths.h -- sys.paths() is how Lua asks). bog.userdir is the
-- older spelling and still correct on macOS; it is the fallback so this screen
-- works either side of that work landing.
local function datadir()
  local ok, p = pcall(sys.paths)
  if ok and type(p) == "table" and p.data then return p.data end
  return (bog and bog.userdir) or "?"
end

local SEEN_KEY = "studio.welcome.seen"

local function seen()
  local ok, v = pcall(function() return bog.store.kv_get(SEEN_KEY) end)
  return ok and v and true or false
end

-- Deliberately the only place that decides this.
--
-- bog.first_run (lua/boot.lua) is "this start created the database", the same
-- answer the CLI's welcome uses. The fallback is for a host without it: a
-- fresh install has no credentials and has never dismissed this screen.
--
-- The marker is in the kv table rather than a file of our own, so wiping the
-- data directory is enough to get the first run back -- which is exactly what
-- someone testing a fresh install will try.
function WelcomeView.is_first_run()
  if bog and type(bog.first_run) == "boolean" then return bog.first_run end
  if seen() then return false end
  return not configured()
end

-- Not a first run, but nothing to talk to either, and this screen never
-- answered: someone who used the CLI's scripted commands first (which create
-- the database) and opens the window with no model. The agent panel's opening
-- lines point at the Welcome tab in exactly this case, so it has to be there.
function WelcomeView.needs_setup()
  return not configured() and not seen()
end

function WelcomeView.mark_seen()
  pcall(function() bog.store.kv_set(SEEN_KEY, tostring(os.time())) end)
end

-- ---------------------------------------------------------------------------
-- Opening
-- ---------------------------------------------------------------------------

-- The first-run surface, opened as a sibling tab beside the conversation.
function WelcomeView.open()
  local node = core.root_view:get_primary_node()
  local existing = WelcomeView.instance
  if existing and node:get_node_for_view(existing) then
    node:set_active_view(existing)
    core.set_active_view(existing)
    return existing
  end
  local v = WelcomeView()
  WelcomeView.instance = v
  node:add_view(v)
  core.set_active_view(v)
  return v
end

function WelcomeView.maybe_open()
  if not (WelcomeView.is_first_run() or WelcomeView.needs_setup()) then return nil end
  -- Rail: the conversation leaf shows this as the empty state, not a second
  -- tab that hides the agent. Legacy still opens a sibling tab.
  return WelcomeView.open()
end

-- ---------------------------------------------------------------------------

function WelcomeView:new()
  WelcomeView.super.new(self)
  self.scrollable = true
  self.focus = nil          -- index of the field being edited
  self.field = nil          -- the ui.textfield while a field is being edited
  self.hits = {}
  self.notice = nil         -- what the last field commit did
  self.result = nil         -- { good, headline, detail }
  self.job = nil            -- the test turn, or the model fetch
  self.status = nil         -- what the job is doing, in words
  self.models = nil         -- what a local endpoint said it serves
  self.gen = diagram.generator(7)

  -- Reopened from the palette rather than shown on a fresh install: start on
  -- whichever route the existing configuration is already on.
  -- A stored endpoint that IS a hosted preset is the key route with that
  -- provider picked, not a "local model".
  local ok, base = pcall(auth.base_url)
  base = ok and base or nil
  local preset = provider_for_url(base)
  self.provider = (preset or ANTHROPIC).name
  self.route = (preset and "api") or (base and "local") or (configured() and "api") or nil

  -- A stored model counts as chosen. The one the session starts with does not:
  -- it is the harness default, and a local endpoint's own list should be
  -- allowed to replace it (see fetch_models).
  local okm, stored = pcall(auth.model)
  self.model_chosen = (okm and stored and stored ~= "") and true or false
  self.model = (self.model_chosen and stored)
    or (bog and bog.session and bog.session.model) or nil

  -- Which shape the local endpoint speaks. It matters because the two wires go
  -- to different paths -- /v1/messages for anthropic, /v1/chat/completions for
  -- openai -- and a local OpenAI server pointed at with the wrong wire fails on
  -- a request it never saw the right form of. A stored choice is respected on
  -- reopen; a fresh local route defaults to "openai" at apply(), because the
  -- /v1/models catalogue this screen fetches IS the OpenAI route and answering
  -- it strongly implies the rest of that shape.
  local okw, wire = pcall(auth.wire)
  self.wire = (okw and wire) or nil
end

function WelcomeView:get_name() return "Welcome" end

function WelcomeView:get_scrollable_size()
  return self.content_height or self.size.y
end

-- ---------------------------------------------------------------------------
-- Fields
-- ---------------------------------------------------------------------------
--
-- Described rather than drawn, so the layout and the behaviour cannot disagree
-- about what exists. Same mechanism as settingsview.lua -- click to focus, text
-- into a buffer, enter commits, esc cancels, tab moves on -- because the app
-- should have one way to type into a field.

function WelcomeView:fields()
  local out = {}
  if self.route == "api" then
    local p = self:current_provider()
    local masked, source = key_summary(p.key_slot)
    out[#out + 1] = {
      key = "api_key",
      label = p.label .. " API key",
      value = masked or NOT_SET,
      -- The environment case is called out rather than summarised, because it
      -- is the one where storing a key here changes nothing: C prefers the
      -- variable over the file, so the form would be accepting a value the
      -- process then ignores.
      hint = (from_env(source)
          and (source .. " is set here, and the environment wins over anything stored"))
        or "paste the key and press enter -- it is stored, never shown again",
      secret = true,
      set = function(v)
        -- Into the picked provider's slot, not whichever one the endpoint
        -- points at now: the endpoint is only written when this is tested.
        local ok, err = require("core.settings").set("api_key", v, p.key_slot)
        if not ok then return nil, err end
        self.result = nil
        local m, src = key_summary(p.key_slot)
        if from_env(src) then
          return nil, "stored, but " .. src .. " is still the key being sent"
        end
        return "key stored (" .. (m or "?") .. ")"
      end,
    }
  elseif self.route == "local" then
    out[#out + 1] = {
      key = "base_url",
      label = "Endpoint",
      value = auth.base_url() or DEFAULT_LOCAL,
      -- Dim while it is only a suggestion, like every other unset field, so
      -- "already configured" and "here is a sensible default" do not look the
      -- same. Testing or starting adopts it; see apply().
      dim = (auth.base_url() == nil),
      hint = "a server speaking /v1/messages -- llama.cpp, vLLM, ds4-server",
      set = function(v)
        local ok, err = require("core.settings").set("base_url", v)
        if not ok then return nil, err end
        self.result, self.models = nil, nil
        self:fetch_models()
        return "endpoint: " .. bog.api.endpoint()
      end,
    }
  end
  if self.route then
    out[#out + 1] = {
      key = "model",
      label = "Model",
      value = self.model or NOT_SET,
      dim = (self.model == nil),
      hint = self.route == "local"
        and "whatever your server serves -- the buttons below ask it"
        or "the buttons below are the ones this build knows about",
      set = function(v)
        self.model, self.model_chosen = v, true
        self.result = nil
        return "model: " .. v
      end,
    }
  end
  return out
end

function WelcomeView:current_provider()
  return provider_named(self.provider) or ANTHROPIC
end

-- A preset is a URL, a wire and a key slot. Nothing is written here -- apply()
-- does that when the connection is tested or "Start chatting" is pressed --
-- so looking through the list costs nothing. The model follows the provider
-- unless someone chose one that the new provider also lists.
function WelcomeView:choose_provider(name)
  local p = provider_named(name)
  if not p then return end
  self.provider = p.name
  self.focus, self.field = nil, nil
  self.result, self.notice = nil, nil
  local ids = provider_models(p)
  local listed = false
  for _, id in ipairs(ids) do listed = listed or (id == self.model) end
  if not (self.model_chosen and listed) then
    self.model, self.model_chosen = ids[1], false
  end
  core.redraw = true
end

function WelcomeView:report(ok, msg, why)
  if not ok then self.notice = { text = tostring(msg), bad = true }
  elseif msg == nil then self.notice = { text = why or "not accepted", bad = true }
  else self.notice = { text = msg } end
  core.redraw = true
end

function WelcomeView:commit()
  local f = self:fields()[self.focus or 0]
  if not f then return end
  -- Parenthesised: gsub returns the count as well, and the bare call was
  -- handing a second argument to everything downstream.
  local value = ((self.field and self.field:value() or ""):gsub("^%s+", ""):gsub("%s+$", ""))
  self.focus, self.field = nil, nil
  if value == "" then
    -- Said out loud. Pressing enter on an empty field did nothing and reported
    -- nothing, which on the screen a new install opens on is the difference
    -- between "I have not typed anything" and "this application is broken".
    self.notice = { text = "nothing entered -- the " .. f.label:lower()
      .. " is unchanged", bad = true }
    core.redraw = true
    return
  end
  self:report(pcall(f.set, value))
end

function WelcomeView:edit(i)
  local f = self:fields()[i]
  if not f then return end
  self.focus = i
  -- A secret starts empty because there is nothing to start from: C will not
  -- give a key back. Everything else starts from what is on screen -- including
  -- the suggested endpoint -- so correcting a port number is a backspace rather
  -- than a retype.
  self.field = ui.textfield((not f.secret and f.value ~= NOT_SET) and f.value or "")
  core.set_active_view(self)
  core.redraw = true
end

function WelcomeView:choose(route)
  self.route = route
  self.focus, self.field = nil, nil
  self.result, self.notice = nil, nil
  if route == "api" then self:choose_provider(self.provider or "anthropic") end
  if route == "local" then
    -- Ask the server what it has, immediately: a model name is the one thing
    -- on this screen nobody can guess, and the endpoint is the only party that
    -- knows. Failure is silent here -- the Test button is where a connection
    -- gets a verdict, and two failure messages for one unreachable server is
    -- one too many.
    self:fetch_models()
  end
  core.redraw = true
end

-- ---------------------------------------------------------------------------
-- Jobs: the test turn, and asking an endpoint what it serves
-- ---------------------------------------------------------------------------
--
-- Both run as a coroutine driven from update(), the way agentview.lua drives a
-- turn: yield "io" to have the HTTP pumped, "proc" for a libuv timer (api.lua's
-- backoff arms one). Neither may block the frame -- an unreachable endpoint
-- takes as long as its timeout to say so, and a window frozen for that long is
-- indistinguishable from a crash.

-- The suggested endpoint becomes the real one at the moment something uses it.
-- Testing and starting both count, and both come through here, so the value the
-- test proves is the value the next request will go to.
function WelcomeView:apply()
  -- These are already-valid internal defaults, not raw user input, but they go
  -- through the same core.settings write-path so the cache invalidation and the
  -- settings:changed event fire exactly as they do for a typed value.
  local settings = require "core.settings"
  if self.route == "local" and not auth.base_url() then
    settings.set("base_url", DEFAULT_LOCAL)
  end
  -- The wire is written down with everything else, so the value the test proves
  -- is the value the next request goes out under. The local route defaults to
  -- "openai" (see :new()); the Anthropic route says "anthropic" out loud rather
  -- than leaving a wire left over from a previous local attempt, so switching
  -- back is clean.
  if self.route == "local" then
    settings.set("wire", self.wire or "openai")
  elseif self.route == "api" then
    local p = self:current_provider()
    if p.name == "anthropic" then
      -- An endpoint this screen wrote for another preset is cleared on the way
      -- back; one set some other way is left, and the warning in draw() says so.
      if provider_for_url(auth.base_url()) then settings.clear("base_url") end
    else
      settings.set("base_url", p.url)
    end
    settings.set("wire", p.wire or "anthropic")
  end
  if self.model and self.model ~= "" then
    settings.set("model", self.model)
    if bog.session then bog.session.model = self.model end
  end
end

function WelcomeView:busy() return self.job ~= nil end

function WelcomeView:cancel()
  self.job, self.status = nil, nil
  self.result = { headline = "Stopped before it answered." }
  core.redraw = true
end

function WelcomeView:test()
  if self:busy() then return end
  if not (bog and bog.api) then
    self.result = { headline = "This build has no agent harness in it." }
    return
  end
  self:apply()
  if not configured() then
    self.result = { headline = "Nothing to test yet.",
      detail = "Add a key, or point at a local endpoint." }
    return
  end

  local model = (bog.session and bog.session.model) or self.model
  local endpoint = bog.api.endpoint()
  self.result = nil
  self.status = "asking " .. tostring(model) .. " at " .. endpoint .. " ..."

  -- A session of its own, never saved: a connection test should not turn up in
  -- the conversation the person is about to start.
  local sess = { model = model, messages = {}, max_tokens = 64 }
  local reply = {}
  local t0 = system.get_time()

  self.job_kind = "test"
  self.job = coroutine.create(function()
    local ok, err = pcall(bog.api.run_on, sess, TEST_TEXT,
      function(chunk) reply[#reply + 1] = chunk end,
      {
        async = true,
        system = function() return TEST_SYSTEM end,
        tools = function() return {} end,
      })
    local secs = system.get_time() - t0
    if ok then
      local said = table.concat(reply):gsub("%s+", " "):gsub("^%s+", ""):gsub("%s+$", "")
      self.result = {
        good = true,
        headline = string.format("It works. %s replied in %.1fs.", model, secs),
        detail = said ~= "" and ("It said: " .. said:sub(1, 120)) or
          "It replied with no text, which still means the connection is good.",
      }
      -- Configured and proven. Whatever happens next -- a crash, a close, a
      -- window they never came back to -- this screen has done its job and
      -- should not greet them again.
      WelcomeView.mark_seen()
    else
      local kind = (type(err) == "table" and err.kind) or nil
      self.result = {
        headline = VERDICT[kind] or "That did not work.",
        detail = (type(err) == "table" and err.message) or tostring(err),
      }
    end
    self.status = nil
    core.redraw = true
  end)
end

-- What the endpoint says it serves. This is the one place that talks HTTP
-- directly rather than through the turn loop, because there is no turn that
-- asks this question: /v1/models is a catalogue, not a conversation. It stays
-- honest by having no opinion about failure -- if the server is unreachable,
-- Test is what says so.
function WelcomeView:fetch_models()
  if self:busy() then return end
  local base = (auth.base_url() or DEFAULT_LOCAL):gsub("/+$", "")
  self.status = "asking " .. base .. " what it serves ..."
  self.job_kind = "models"
  self.job = coroutine.create(function()
    local found = {}
    -- `req` lives in the outer scope so it is closed even when the body throws
    -- (a decode error, say). A raw HTTP handle left open leaks a uv handle and
    -- a socket for the life of the window.
    local req
    local ok = pcall(function()
      req = http.begin { url = base .. "/v1/models", method = "GET", timeout = 10 }
      local raw = {}
      while true do
        coroutine.yield("io")
        local chunk = req:take()
        if chunk ~= "" then raw[#raw + 1] = chunk end
        local st = req:status()
        if st ~= "running" then break end
      end
      local body = bog.json.decode(table.concat(raw))
      for _, m in ipairs((type(body) == "table" and body.data) or {}) do
        if type(m) == "table" and type(m.id) == "string" then found[#found + 1] = m.id end
      end
    end)
    if req then pcall(function() req:close() end) end
    if ok and #found > 0 then
      self.models = found
      -- The list from the server outranks anything nobody chose. On a fresh
      -- install the model is "claude-opus-5-5" -- the harness default, and a name
      -- a local server has never heard of -- so leaving it alone means the
      -- first test fails on a model name the person never typed. An explicit
      -- choice (a click, or a name typed into the field) is never overruled,
      -- even if the server does not list it: some servers serve models they do
      -- not advertise.
      local listed = false
      for _, name in ipairs(found) do listed = listed or (name == self.model) end
      if not self.model_chosen and not listed then self.model = found[1] end
    end
    self.status = nil
    core.redraw = true
  end)
end

function WelcomeView:tick()
  if not self.job then return end
  if coroutine.status(self.job) == "dead" then self.job = nil; return end
  local ok, kind = coroutine.resume(self.job)
  if not ok then
    -- A bug in this screen, not a verdict on the connection, and it says so:
    -- "the endpoint is unreachable" would be a lie about someone else's server.
    self.result = { headline = "boggart-studio itself failed while "
      .. (self.job_kind == "test" and "testing" or "asking for the model list")
      .. ".", detail = tostring(kind) }
    self.job, self.status = nil, nil
    return
  end
  if kind == "io" then
    pcall(http.pump, 0)
  elseif kind == "proc" then
    local okuv, uv = pcall(require, "uv")
    if okuv then pcall(uv.run, "nowait") end
  end
end

function WelcomeView:update()
  self:tick()
  if self.job then core.redraw = true end
  WelcomeView.super.update(self)
end

-- Done here: stop greeting them, and leave them in the conversation.
--
-- `commit` separates the two ways out. "Start chatting" adopts what is on
-- screen; "Not now" writes nothing at all -- a suggested endpoint that someone
-- declined must not end up in their configuration because they looked at it.
-- Both stop the screen coming back, because both are an answer.
function WelcomeView:finish(commit)
  if commit then self:apply() end
  WelcomeView.mark_seen()
  local node = core.root_view.root_node:get_node_for_view(self)
  if node then
    node:set_active_view(self)
    node:close_active_view(core.root_view.root_node)
  end
  local v
  if core.studio then
    v = core.studio.open_agent()
    if v and configured() then
      -- The panel says "No credentials" in its opening lines, decided once when
      -- it was constructed -- which was before any of this. Leaving that on
      -- screen underneath "ready" would be the application contradicting itself.
      -- The hint entries are tagged { hint = "no-creds" } at construction, so
      -- retract them by tag rather than by matching their (mutable) English text.
      for i = #v.entries, 1, -1 do
        if v.entries[i].hint == "no-creds" then table.remove(v.entries, i) end
      end
      v:push("system", "ready -- model " .. tostring((bog.session or {}).model)
        .. " at " .. bog.api.endpoint())
    end
    core.set_active_view(v)
  end
  return v
end

-- Configured and either proven by a test here or set up before this screen was
-- opened: the point at which "what now?" is the useful question.
function WelcomeView:ready()
  if self.result then return self.result.good == true end
  return self.route ~= nil and configured() and not self:busy()
end

-- Leave for the conversation and make the first move there. A suggestion that
-- needs finishing goes into the composer rather than being sent half-written.
function WelcomeView:run_next(step)
  local v = self:finish(true)
  if not (v and step) then return v end
  if step.send and v.send_prompt then v:send_prompt(step.prompt)
  elseif v.set_input then v:set_input(step.prompt) end
  return v
end

-- ---------------------------------------------------------------------------
-- Input
-- ---------------------------------------------------------------------------

-- For shell/modal.lua, which otherwise takes g, j, k and space as its own keys.
function WelcomeView:is_text_input() return self.field ~= nil end

function WelcomeView:on_text_input(text)
  if self.field then self.field:input(text); core.redraw = true end
end

function WelcomeView:on_key_pressed(key)
  if not self.focus then return false end
  -- The shared field owns the editing keys (arrows, Home/End, paste, UTF-8
  -- backspace, word-delete); this view only owns escape/return/tab.
  if self.field and self.field:key(key) then core.redraw = true; return true end
  if key == "escape" then
    self.focus, self.field = nil, nil
  elseif key == "return" then
    self:commit()
  elseif key == "tab" then
    local n = #self:fields()
    if n == 0 then self.focus, self.field = nil, nil; return true end
    local next_i = (self.focus % n) + 1
    self:commit()
    self:edit(next_i)
  else
    return false
  end
  core.redraw = true
  return true
end

function WelcomeView:on_mouse_moved(x, y, dx, dy)
  WelcomeView.super.on_mouse_moved(self, x, y, dx, dy)
  self.mouse = { x = x, y = y }
  local item = widgets.hit(self.hits, x, y)
  local was = self.hover
  self.hover = item and item.id or nil
  if was ~= self.hover then core.redraw = true end
  self.cursor = item and "arrow" or "ibeam"
end

function WelcomeView:on_mouse_pressed(button, x, y, clicks)
  if WelcomeView.super.on_mouse_pressed(self, button, x, y, clicks) then return true end
  core.set_active_view(self)
  local item = widgets.hit(self.hits, x, y)
  if item and item.action then item.action() end
  return true
end

-- ---------------------------------------------------------------------------
-- Drawing
-- ---------------------------------------------------------------------------

local FIELD = ui.styles.field
local FIELD_FOCUSED = ui.styles.field_focused

function WelcomeView:draw()
  self:draw_background(style.background)
  local font = style.code_font
  local m = ui.metrics(font)
  local lh, pad, vpad, bh = m.line_height, m.pad_x, m.pad_y, m.button
  self.hits = {}
  local function add(hit, id, action)
    hit.item = { id = id, action = action }
    self.hits[#self.hits + 1] = hit
  end
  -- A row of buttons, hit-tested, with the ids widgets.row does not assign.
  -- Wrapping rather than clipping, and returning the y it ended on: widgets.row
  -- drops a button that would cross the limit, which is right for a toolbar and
  -- wrong for a list of model names -- a model you cannot see is a model you
  -- cannot pick, and the names come from a server, so their width is not ours
  -- to assume.
  local function row(items, x0, y0, limit)
    local gap = style.padding.x * widgets.GAP
    local cx, cy = x0, y0
    for _, it in ipairs(items) do
      -- one wider than the whole column gets the column, and an elided label
      local label, bw = it.label, widgets.width(font, it.label)
      if bw > limit - x0 then
        label = elide(font, label, limit - x0 - (bw - font:get_width(label)))
        bw = limit - x0
      end
      if cx > x0 and cx + bw > limit then cx, cy = x0, cy + bh + gap end
      local hovered = self.mouse and widgets.inside(
        { x = cx, y = cy, w = bw, h = bh }, self.mouse.x, self.mouse.y)
      add(widgets.button(font, label, cx, cy,
        { w = bw, active = it.active, dim = it.dim, hover = hovered }),
        it.label, it.action)
      cx = cx + bw + gap
    end
    return cy + bh
  end

  local w = math.min(self.size.x - pad * 2, 78 * m.char_width)
  local x = self.position.x + math.max(pad, (self.size.x - w) / 2)
  local y = self.position.y + vpad * 2 - self.scroll.y
  local right = x + w
  local cols = math.max(16, math.floor(w / m.char_width))

  -- A paragraph, wrapped to the column.
  local function para(text, colour)
    for _, line in ipairs(wrap(text, cols)) do
      common.draw_text(font, colour, line, "left", x, y, w, lh)
      y = y + lh
    end
  end

  -- ---- what this is --------------------------------------------------------
  local title_font = style.big_font or font
  local th = title_font:get_height()
  common.draw_text(title_font, style.accent, "boggart", "left", x, y, w, th)
  -- A drawn underline rather than a ruled one: the only decoration on the
  -- screen, and it costs two strokes.
  diagram.line(self.gen, style.dim, 1.2, x, y + th - vpad / 2,
    x + title_font:get_width("boggart"), y + th - vpad / 2)
  y = y + th + vpad

  para(INTRO, style.text)
  y = y + vpad / 2
  para(WelcomeView.LIBRARY_LINE, style.dim)
  y = y + vpad / 2
  y = row({ { label = WelcomeView.LIBRARY_LABEL, dim = true,
    action = function() WelcomeView.open_library() end } }, x, y, right) + vpad

  -- ---- the choice ----------------------------------------------------------
  para("To answer you, it needs a model. Two ways:", style.dim)
  y = y + vpad / 2
  y = row({
    { label = "Use a provider's API key", active = self.route == "api",
      action = function() self:choose("api") end },
    { label = "Point at a local model", active = self.route == "local",
      action = function() self:choose("local") end },
  }, x, y, right) + vpad

  if not self.route then
    para("Pick one. Nothing is sent anywhere until you do.", style.dim)
    y = y + vpad / 2
  end

  -- ---- which provider (the key route) --------------------------------------
  if self.route == "api" then
    para("Provider:", style.dim)
    y = y + vpad / 4
    local items = {}
    for _, p in ipairs(WelcomeView.providers()) do
      local name = p.name
      items[#items + 1] = { label = p.label, active = (self.provider == name),
        action = function() self:choose_provider(name) end }
    end
    y = row(items, x, y, right) + vpad
  end

  -- ---- the fields ----------------------------------------------------------
  local fields = self:fields()
  for i, f in ipairs(fields) do
    local editing = (self.focus == i)
    common.draw_text(font, style.text, f.label, "left", x, y, w, lh)
    y = y + lh

    local boxh = lh + vpad
    ui.box(editing and ui.derive(FIELD, FIELD_FOCUSED) or FIELD, x, y, w, boxh)

    local tx, tw = x + pad / 2, w - pad * 1.5
    if editing and self.field then
      -- The shared field owns the text and caret; mask a secret's glyphs but
      -- keep the caret at its real (per-codepoint) offset.
      local t = self.field.text
      local before = t:sub(1, self.field.caret)
      local disp = f.secret and string.rep("*", utf8.len(t) or #t) or t
      local dispbefore = f.secret and string.rep("*", utf8.len(before) or #before) or before
      common.draw_text(font, style.accent, elide(font, disp, tw), "left", tx, y, w - pad, boxh)
      local voff = (boxh - font:get_height()) / 2
      local cx = math.min(tx + font:get_width(dispbefore), x + w - pad / 2 - 1)
      renderer.draw_rect(cx, y + voff, math.max(1, SCALE), font:get_height(),
        style.caret or style.accent)
    else
      local colour = (f.dim or f.value == NOT_SET) and style.dim or style.accent
      common.draw_text(font, colour, elide(font, f.value, tw), "left", tx, y, w - pad, boxh)
    end
    add({ x = x, y = y, w = w, h = boxh }, "field" .. i, function() self:edit(i) end)
    y = y + boxh + vpad / 2

    common.draw_text(font, style.dim, elide(font,
      editing and "enter to save, esc to cancel, tab for the next field" or f.hint, w),
      "left", x, y, w, lh)
    y = y + lh

    -- The endpoint's shape, as a two-way toggle: /v1/models answering is a
    -- strong hint but not proof (some anthropic-shaped servers proxy it), so the
    -- choice is offered rather than assumed, defaulting to OpenAI where the
    -- catalogue fetched. apply() is where it is written; see :new() for the
    -- default.
    if f.key == "base_url" then
      local wire = self.wire or "openai"
      y = y + vpad / 2
      y = row({
        { label = "OpenAI-shaped", active = (wire == "openai"),
          action = function() self.wire, self.result = "openai", nil end },
        { label = "Anthropic-shaped", active = (wire == "anthropic"),
          action = function() self.wire, self.result = "anthropic", nil end },
      }, x, y, right)
    end

    -- Models as buttons: from the endpoint itself where there is one, and from
    -- what this build knows about where there is not.
    if f.key == "model" then
      local choices = (self.route == "local" and self.models) or
        (self.route == "api" and provider_models(self:current_provider())) or nil
      y = y + vpad / 2
      local items = {}
      for _, name in ipairs(choices or {}) do
        local pick = name
        items[#items + 1] = { label = name, active = (self.model == name),
          action = function()
            self.model, self.model_chosen, self.result = pick, true, nil
          end }
      end
      if self.route == "local" then
        items[#items + 1] = { label = self.models and "Ask again" or "What does it serve?",
          dim = true, action = function() self:fetch_models() end }
      end
      y = row(items, x, y, right)
    end
    y = y + vpad
  end

  -- A stored endpoint outranks the key: requests go there, with the key
  -- attached. Someone who has been round this screen once and come back to try
  -- an Anthropic key would otherwise watch it fail against their own server
  -- with nothing on screen even mentioning that a server is involved.
  --
  -- Only for the Anthropic preset, and only for an endpoint that is not itself
  -- a preset: picking OpenAI is supposed to set one, and an endpoint an earlier
  -- pick wrote is cleared by apply() on the way back.
  local stray = (self.route == "api" and self.provider == "anthropic")
    and auth.base_url() or nil
  if stray and provider_for_url(stray) then stray = nil end
  if stray then
    para("An endpoint is set, so the key would be sent there and not to "
      .. "Anthropic:", style.warn)
    common.draw_text(font, style.warn, elide(font, "  " .. stray, w),
      "left", x, y, w, lh)
    y = y + lh + vpad / 2
    y = row({ { label = "Clear the endpoint", action = function()
      require("core.settings").clear("base_url")
      self.result = nil
      self.notice = { text = "endpoint cleared -- using the Anthropic API" }
    end } }, x, y, right) + vpad
  end

  if self.notice then
    common.draw_text(font, self.notice.bad and style.error or style.good,
      elide(font, self.notice.text, w), "left", x, y, w, lh)
    y = y + lh + vpad / 2
  end

  -- ---- test, and go --------------------------------------------------------
  local actions = {}
  if self.route then
    if self:busy() then
      actions[#actions + 1] = { label = "Stop", action = function() self:cancel() end }
    else
      actions[#actions + 1] = { label = "Test connection",
        action = function() self:test() end }
    end
    actions[#actions + 1] = { label = "Start chatting",
      -- Filled in once the test has passed, so the screen points at the way
      -- out instead of leaving three buttons of equal weight.
      active = (self.result and self.result.good) or false,
      action = function() self:finish(true) end }
  end
  actions[#actions + 1] = { label = "Not now", dim = true,
    action = function() self:finish(false) end }
  y = row(actions, x, y, right) + vpad / 2

  if self.route then
    -- Said out loud because it is a side effect: testing writes the endpoint and
    -- the model down first. There is no dry-run credential in C, and a test that
    -- did not use the stored settings would be testing something else.
    para("Test saves these settings and sends one short message the same way "
      .. "the agent will.", style.dim)
    y = y + vpad / 2
  end

  -- ---- and what happened ---------------------------------------------------
  if self.status then
    common.draw_text(font, style.text, elide(font, self.status, w), "left", x, y, w, lh)
    y = y + lh
  end
  local r = self.result
  if r then
    common.draw_text(font, r.good and style.good or style.error,
      elide(font, r.headline, w), "left", x, y, w, lh)
    y = y + lh
    -- api.lua's own message, line by line: it is multi-line for some kinds and
    -- carries the status code and the server's words, which are the parts worth
    -- quoting to whoever is going to fix it.
    for line in ((r.detail or "") .. "\n"):gmatch("(.-)\n") do
      if line ~= "" then
        common.draw_text(font, style.dim, elide(font, line, w), "left", x, y, w, lh)
        y = y + lh
      end
    end
  end

  -- ---- what now -------------------------------------------------------------
  if self:ready() then
    y = y + vpad
    para("Ready. Some first things to ask:", style.text)
    y = y + vpad / 2
    local items = {}
    for _, step in ipairs(WelcomeView.NEXT_STEPS) do
      local st = step
      items[#items + 1] = { label = st.label, action = function() self:run_next(st) end }
    end
    y = row(items, x, y, right) + vpad / 2
    para("Or close this tab and type anything. Agent > Models... switches model later.",
      style.dim)
  end

  -- ---- where the files are -------------------------------------------------
  --
  -- Not a footnote out of politeness: this program writes to a directory on
  -- your machine, keeps your conversations there and can rewrite its own code,
  -- and you should be told that before you type into it rather than after.
  y = y + vpad * 1.5
  renderer.draw_rect(x, y, w, 1, style.divider)
  y = y + vpad
  local dir = datadir()
  local okp, keypath = pcall(auth.path)
  -- Relative to the directory named on the line above where it sits under it,
  -- which is the usual case; absolute otherwise, because a credential file
  -- somewhere else entirely is exactly when you want to be told where.
  local keyname = (okp and keypath) or "auth"
  if keyname:sub(1, #dir + 1) == dir .. "/" then keyname = keyname:sub(#dir + 2) end
  -- The path goes on its own line when the sentence will not hold it. A path is
  -- the one string here that must not be elided if it can be helped: half a
  -- directory name is no use to anyone.
  local intro_line = "boggart keeps its files in " .. dir
  local lines = { intro_line }
  if font:get_width(intro_line) > w then
    lines = { "boggart keeps its files in", "  " .. dir }
  end
  lines[#lines + 1] = string.format("  %-13s%s", "boggart.db",
    "conversations, memory, and the tools it writes for itself")
  lines[#lines + 1] = string.format("  %-13s%s", keyname,
    "the API key, mode 0600, never in the database")
  for _, line in ipairs(lines) do
    common.draw_text(font, style.dim, elide(font, line, w), "left", x, y, w, lh)
    y = y + lh
  end

  self.content_height = (y + self.scroll.y) - self.position.y + vpad * 2
  self:draw_scrollbar()
end

return WelcomeView
