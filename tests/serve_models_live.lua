-- serve_models_live.lua -- endpoint presets change under a running serve
-- (BSWARM-51). Editing presets.json -- by hand, or another boggart's
-- /endpoint save -- shows in GET /models at once, with no restart, and the
-- serve tells attached clients with a models:changed event, from a file
-- watcher (sys.watch) rather than polling. Stopping the serve closes it.
local passed, failed = 0, 0
local function ok(cond, name)
  if cond then passed = passed + 1 else failed = failed + 1; io.write("FAIL: ", name, "\n") end
end

local json = require "json"
local proc = require "proc"
local uv = require "uv"
local presets = require "presets"
local watch = require "watch"
local S = require "control"
require("perm").state().headless = "allow"

local function models(url)
  local r = proc.run(string.format("curl -sS --max-time 5 -H 'Authorization: Bearer %s' '%s/models'",
    S.client_token(), url), 10)
  local okj, body = pcall(json.decode, r.out or "")
  return okj and type(body) == "table" and body or nil, r.out
end
local function has_preset(body, name)
  for _, p in ipairs(body and body.presets or {}) do
    if p == name or (type(p) == "table" and p.name == name) then return true end
  end
  return false
end
local function spin(ms, until_fn)
  local deadline = uv.hrtime() + ms * 1e6
  local t = uv.new_timer()
  uv.timer_start(t, 10, 10, function() end)
  while uv.hrtime() < deadline and not (until_fn and until_fn()) do uv.run("once") end
  uv.timer_stop(t); uv.close(t)
end

-- When the kernel reports the edit to this process at all, marked by a bare
-- libuv watcher: a busy fseventsd delivers late, or drops an event around the
-- start of a new watch, and neither is the serve's doing.
local raw_at
local dir, base = presets.path():match("^(.*)[/\\]([^/\\]+)$")
sys.mkdir_p(dir)
local raw_ev = uv.new_fs_event()
uv.fs_event_start(raw_ev, dir, {}, function(e, fname)
  if not e and fname and fname:match("([^/\\]+)$") == base then raw_at = uv.hrtime() end
end)
uv.unref(raw_ev)

local before = watch.count()
local server, url = S.start{ host = "127.0.0.1", port = 0 }
ok(server ~= nil, "control plane starts: " .. tostring(url))
if not server then os.exit(1) end
ok(watch.count() == before + 1, "the serve watches presets.json")

local changed = 0
local h = bog.events.on("models:changed", function() changed = changed + 1 end)

local body, raw = models(url)
ok(body ~= nil, "GET /models answers: " .. tostring(raw))
ok(not has_preset(body, "live-edit"), "no live-edit preset yet")

-- written by hand, the way an editor or a second process would: not through
-- this process's presets.save
local f
raw_at = nil
for _ = 1, 60 do -- ends a hang; a busy fseventsd has taken more than 16 s
  f = assert(io.open(presets.path(), "w"))
  f:write(json.encode({ ["live-edit"] = { url = "http://127.0.0.1:9", wire = "openai", model = "m-live" } }))
  f:close()
  spin(2000, function() return raw_at end)
  if raw_at then break end
end
ok(raw_at, "the kernel reports the edit")
spin(30000, function() return changed > 0 end)
ok(changed >= 1, "the edit reaches attached clients as models:changed (" .. changed .. ")")
body, raw = models(url)
ok(has_preset(body, "live-edit"), "GET /models shows the new preset without a restart: " .. tostring(raw))

S.stop()
ok(watch.count() == before, "stopping the serve closes its watcher (" .. watch.count() .. " open)")
local after = changed
f = assert(io.open(presets.path(), "w")); f:write("{}"); f:close()
spin(300)
ok(changed == after, "and no models:changed after the stop")

bog.events.off(h)
uv.close(raw_ev)
os.remove(presets.path())
io.write(string.format("serve_models_live: %d passed, %d failed\n", passed, failed))
os.exit(failed == 0 and 0 or 1)
