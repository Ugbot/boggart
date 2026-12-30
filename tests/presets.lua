-- tests/presets.lua -- presets from a catalog, and asking an endpoint before
-- `/model <preset>` switches to it.
--   * a registered provider's entries and the config.presets.catalog file are
--     merged read-only; a user preset of the same name wins; nothing merged is
--     written to presets.json
--   * /model refuses a preset whose port is closed, answers something that is
--     not a model list, or does not serve the model, and changes nothing
-- The second half needs python3 and a POSIX shell, and says so when it skips.
-- Run: boggart --eval tests/presets.lua
bog.store.open()
local json = require("json")
local presets = require("presets")

local fails = 0
local function ck(ok, msg) if not ok then fails = fails + 1; io.write("  FAIL: ", msg, "\n") end end
local function eq(a, b, msg) ck(a == b, string.format("%s (got %s, want %s)", msg, tostring(a), tostring(b))) end

sys.mkdir_p((presets.path():match("^(.*)/[^/]*$")))
presets.save{ mine = { url = "http://127.0.0.1:9", wire = "openai", model = "my-model" } }

-- ---- the catalog hook --------------------------------------------------------------
local file = os.tmpname()
do
  local f = assert(io.open(file, "w"))
  f:write(json.encode({ filed = { url = "http://127.0.0.1:12", model = "f-model" },
                        up = { url = "http://127.0.0.1:13", model = "shadowed" } }))
  f:close()
end
presets.register_provider("fixture", function()
  return { mine = { url = "http://127.0.0.1:10", model = "theirs" },
           up = { url = "http://127.0.0.1:11", wire = "openai", model = "up-model", active = true },
           down = { url = "http://127.0.0.1:11", model = "down-model", active = false } }
end)
presets.register_provider("broken", function() error("catalog is away") end)
bog.store.kv_set("config.presets.catalog", file)

local names, t = presets.list()
eq(table.concat(names, " "), "down filed mine up", "every source is listed")
eq(t.mine and t.mine.model, "my-model", "the user's preset wins over a catalog entry of the same name")
eq(t.mine and t.mine.readonly, nil, "and is not read-only")
eq(t.up and t.up.readonly, true, "a catalog entry is read-only")
eq(t.up and t.up.source, "fixture", "and names its source")
eq(t.up and t.up.active, true, "active = true is kept")
eq(t.down and t.down.active, false, "active = false is kept")
eq(t.filed and t.filed.active, "unknown", "and is unknown when the source does not say")
eq(require("route").resolve("up").model, "up-model", "a catalog entry can be routed to by name")

presets.set("second", { url = "http://127.0.0.1:14", model = "s" })
presets.save(presets.load())
local f = assert(io.open(presets.path())); local saved = json.decode(f:read("a")); f:close()
ck(saved.mine and saved.second and not saved.up and not saved.filed, "only the user's presets are written")
eq(presets.remove("up"), false, "a catalog entry cannot be removed")
ck(presets.load().up ~= nil, "and is still there")

presets.register_provider("fixture", nil)
presets.register_provider("broken", nil)
bog.store.kv_del("config.presets.catalog")
os.remove(file)
eq(presets.load().up, nil, "an unregistered provider's entries are gone")

-- ---- which names are providers ------------------------------------------------------
-- A thread's `provider` is checked by the rule its turn is routed with: one
-- rule, so a name the thread takes is one the turn can use.
do
  local route, tm = require("route"), require("threadmodel")
  for name, want in pairs{ mine = true, second = true, anthropic = true, deepseek = true, nobody = false, [""] = false } do
    eq(route.known_provider and route.known_provider(name), want, "the route's answer for '" .. name .. "'")
    eq(tm.known_provider(name), want, "and the thread's")
  end
  for _, odd in ipairs{ 7, true, {} } do eq(tm.known_provider(odd), false, "a name is a string") end
  eq(tm.known_provider(nil), false, "no name is no provider")
  local rule = route.known_provider
  route.known_provider = function(name) return name == "only-the-route-knows" end
  eq(tm.known_provider("only-the-route-knows"), true, "the thread asks the route, it has no list of its own")
  route.known_provider = rule
end

-- ---- /model says where the model it names goes ---------------------------------------
-- It printed the configured endpoint, whichever provider the request went to.
local function switch(name)
  local out, write = {}, io.write
  io.write = function(...) for _, s in ipairs({ ... }) do out[#out + 1] = tostring(s) end return io.stdout end
  local ok, err = pcall(bog.handle_command, "/model " .. name)
  io.write = write
  ck(ok, "/model " .. name .. " runs: " .. tostring(err))
  return table.concat(out)
end
local function place(id)
  local said = switch(id)
  return said:match("running%s+(%S+)"), said:match("endpoint%s+(%S+)"), said
end
if (os.getenv("ANTHROPIC_BASE_URL") or "") == "" then
  auth.clear("base_url"); auth.clear("wire")   -- an earlier run's, in the same home
  local route = require("route")
  local running, endpoint, said = place("deepseek-v4-pro")
  eq(running, "deepseek", "a catalogued model runs at its own provider")
  eq(endpoint, "https://api.deepseek.com/anthropic/v1/messages", "and /model prints the endpoint it goes to")
  eq(endpoint, bog.api.endpoint(route.resolve("deepseek-v4-pro").url, route.resolve("deepseek-v4-pro").wire),
    "which is the one a turn resolves")
  ck(not said:find("no provider", 1, true), "a known model has no warning: " .. said)
  eq(bog.api._call_provider(route.resolve("deepseek-v4-pro")), "deepseek", "its usage is the provider's")
  eq(place("claude-opus-5"), "anthropic", "and back")
  -- a preset's url says whose it is, for the usage it is charged to
  eq(bog.api._call_provider({ url = "https://api.deepseek.com/anthropic" }), "deepseek", "a url names its provider")

  running, endpoint, said = place("deepseek")
  eq(running, "anthropic", "an id nobody knows goes to the configured endpoint")
  ck(said:find("no provider or preset here has a model called deepseek", 1, true), "and is reported: " .. said)
  ck(said:find("deepseek-chat", 1, true), "with the ids near it: " .. said)
  ck(switch("deepseek-v4-por"):find("Closest: deepseek-v4-pro", 1, true), "a typing mistake finds the id")
  eq(auth.model(), "deepseek-v4-por", "it is still set")
  ck(not switch("zzzzqqqqxxxx"):find("Closest", 1, true), "nothing close, nothing offered")
  eq(#route.nearest("claude", 2), 2, "no more than were asked for")
  ck(route.known("deepseek/anything") and route.known("mine") and not route.known("deepseek"),
    "a provider's model, a preset and a stray name are told apart")

  -- a configured endpoint wins over the catalog, and /model says that too
  auth.set("base_url", "http://127.0.0.1:9")
  running, endpoint = place("deepseek-v4-pro")
  eq(running, "local", "with an endpoint configured the model runs there")
  eq(endpoint, "http://127.0.0.1:9/v1/messages", "and that is what is printed")
  auth.clear("base_url")
end

-- ---- /model <preset> asks first ------------------------------------------------------
local function python()
  if package.config:sub(1, 1) ~= "/" then return false end
  local p = io.popen("command -v python3 2>/dev/null"); if not p then return false end
  local s = p:read("l"); p:close(); return s ~= nil and s ~= ""
end
if python() then
  local srv = io.popen("python3 tests/fixtures/http/models_server.py 120", "r")
  local at = "http://127.0.0.1:" .. tostring(srv:read("l"))
  auth.set("model", "before-model")
  auth.set("base_url", "http://127.0.0.1:9")
  presets.save{
    good   = { url = at .. "/llm", wire = "openai", model = "served-model" },
    v1     = { url = at .. "/llm/v1", wire = "openai", model = "served-model" },
    absent = { url = at .. "/llm", wire = "openai", model = "other-model" },
    page   = { url = at .. "/page", wire = "openai", model = "served-model" },
    other  = { url = at .. "/other", wire = "anthropic", model = "served-model" },
    closed = { url = "http://127.0.0.1:1", wire = "openai", model = "served-model" },
    bare   = { url = at .. "/bare", wire = "openai", model = "served-model" },
    alias  = { url = at .. "/dated", wire = "openai", model = "served-model" },
  }
  for name, want in pairs({
    closed = "no answer from http://127.0.0.1:1",
    page = "not an LLM endpoint", other = "not an LLM endpoint",
    absent = "model other-model not served at " .. at .. "/llm",
  }) do
    local said = switch(name)
    ck(said:find(want, 1, true) ~= nil, name .. ": says '" .. want .. "' (said: " .. said .. ")")
    eq(auth.model(), "before-model", name .. ": the model is unchanged")
    eq(auth.base_url(), "http://127.0.0.1:9", name .. ": the endpoint is unchanged")
  end
  for _, name in ipairs({ "good", "v1", "bare" }) do
    auth.set("model", "before-model")
    switch(name)
    eq(auth.model(), "served-model", name .. ": a served model is switched to")
  end
  -- A hosted endpoint's list is not the last word on what it serves: an alias
  -- of a dated id, or a model on a later page, is switched to with a note. The
  -- fixture is on this machine, so it is called remote here.
  auth.set("model", "before-model")
  ck(switch("alias"):find("not served at", 1, true), "a local server is held to its list")
  eq(auth.model(), "before-model", "and the model is unchanged")
  local ts = require("toolsearch")
  local is_local = ts.is_local
  ts.is_local = function() return false end
  local said = switch("alias")
  eq(auth.model(), "served-model", "a hosted endpoint's alias is switched to")
  ck(said:find("served-model is not in the model list", 1, true), "and the user is told (said: " .. said .. ")")
  auth.set("model", "before-model")
  ck(switch("page"):find("not an LLM endpoint", 1, true), "a hosted page that is not a list is still refused")
  ts.is_local = is_local
  pcall(http.request, { url = at .. "/quit", method = "GET", timeout = 5 })
  srv:close()
  auth.clear("base_url")
else
  io.write("presets: endpoint half skipped (needs python3, a POSIX shell)\n")
end

if fails == 0 then
  io.write("ok  presets: catalog entries merge read-only; /model asks the endpoint first\n")
else
  io.write(string.format("FAIL presets: %d check(s) failed\n", fails))
  os.exit(1)
end
