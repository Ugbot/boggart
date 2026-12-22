-- pack_share.lua -- one versioned pack skill shared with worker threads
-- (lua/extensions/loader.lua share/adopt). A worker is a separate Lua state
-- with no packs loaded; handed a pin it must resolve the exact revision the
-- pin holds, from the same store, with provenance -- while a run started
-- after an upgrade gets the new one. A pin is the grant: packs it does not
-- name stay invisible, and a revision that is gone or was changed on disk is
-- refused by name rather than replaced by whatever is active.
local util = require("util")
local passed, failed = 0, 0
local function ok(cond, name)
  if cond then passed = passed + 1
  else failed = failed + 1; io.write("FAIL: ", name, "\n") end
end

bog.userdir = os.tmpname() .. "_packshare"
sys.mkdir_p(bog.userdir)
local loader = require("extensions.loader")
local skills = require("skills")
local src_root = bog.userdir .. "/src"

local function write_pack(id, version, skill_text)
  local dir = src_root .. "/" .. id .. "-" .. version
  sys.mkdir_p(dir .. "/skills")
  util.write_file(dir .. "/pack.lua", table.concat({
    "return {",
    "  format = 1, id = " .. string.format("%q", id) .. ", version = " .. string.format("%q", version) .. ", host = '^1.0',",
    "  skills = { shared_notes = 'skills/notes.lua' },",
    "}",
  }, "\n"))
  util.write_file(dir .. "/skills/notes.lua", skill_text or
    ("return { description = 'notes " .. version .. "', instructions = 'notes rev " .. version .. "' }"))
  return dir
end

-- The worker resolves through skills.resolve with the adopted pin, exactly as
-- an agent does, and reports what it got.
local WORKER = [[
  local loader = require("extensions.loader")
  local pin, perr = loader.adopt(worker.arg)
  if not pin then return json.encode({ err = perr }) end
  local s, prov_or_err = loader.skill("shared_notes", pin)
  if not s then return json.encode({ err = tostring(prov_or_err) }) end
  local instr, _, unknown, prov = require("skills").resolve({ "shared_notes" }, { pin = pin })
  return json.encode({ instr = instr, unknown = #unknown, prov = prov.shared_notes })
]]
local function in_worker(shared)
  local h = worker.spawn(WORKER, { arg = shared })
  local jok, res = worker.join(h)
  if not jok then return { err = "worker failed: " .. tostring(res) } end
  return json.decode(res)
end

-- ---- v1 live: a worker gets v1 -------------------------------------------------
assert(loader.install(write_pack("acme.share", "1.0.0")))
assert(loader.install(write_pack("acme.share", "2.0.0")))
assert(loader.activate("acme.share", "1.0.0"))
local pin1 = loader.pin()
local shared1 = loader.share(pin1)
local r = in_worker(shared1)
ok(r.instr and r.instr:find("notes rev 1.0.0", 1, true), "worker resolves the pinned v1 skill: " .. tostring(r.instr or r.err))
ok(r.prov and r.prov.source == "pack" and r.prov.pack == "acme.share" and r.prov.version == "1.0.0",
  "worker provenance names pack and revision")
ok(r.prov and r.prov.hash and r.prov.pack_hash == pin1.packs["acme.share"].hash,
  "worker provenance carries the skill and pack hashes")

-- ---- upgrade: the old pin stays on v1, a new run gets v2 -----------------------
assert(loader.activate("acme.share", "2.0.0"))
r = in_worker(shared1)
ok(r.instr and r.instr:find("notes rev 1.0.0", 1, true), "an existing run's pin stays on v1 after the upgrade")
local r2 = in_worker(loader.share())
ok(r2.instr and r2.instr:find("notes rev 2.0.0", 1, true), "a run started after the upgrade gets v2")
-- ---- an agent hands its pin over on its own -----------------------------------
-- Spawned through bog.worker while an agent's pin is in force, a worker
-- inherits it: the worker's code passes no pin and still gets v1.
local workers = require("workers")
local AMBIENT = [[
  local loader = require("extensions.loader")
  local instr, _, _, prov = require("skills").resolve({ "shared_notes" })
  local pin = loader.pin()
  return json.encode({ instr = instr, prov = prov.shared_notes,
    pinned = pin.packs["acme.share"] and pin.packs["acme.share"].version or false })
]]
local function join_json(hh)
  local jok, res = worker.join(hh)
  if not jok then return { err = "worker failed: " .. tostring(res) } end
  return json.decode(res)
end
local hw
loader.with_pin(pin1, function() hw = workers.spawn(AMBIENT) end)
r = join_json(hw)
ok(r.instr and r.instr:find("notes rev 1.0.0", 1, true),
  "a worker spawned under an agent's pin resolves v1 with no pin passed: " .. tostring(r.instr or r.err))
ok(r.prov and r.prov.version == "1.0.0", "its provenance names v1")
ok(r.pinned == "1.0.0", "pin() in the worker is the inherited pin, so its own agents start on v1")

-- the agent record the scheduler is running hands its pin over too
local th = require("thread")
local saved_agent = bog.current_agent
th.live_recs["packshare-agent"] = { id = "packshare-agent", skill_pin = pin1 }
bog.current_agent = "packshare-agent"
r = join_json(workers.spawn(AMBIENT))
ok(r.instr and r.instr:find("notes rev 1.0.0", 1, true), "the running agent's record pin is handed over: " .. tostring(r.instr or r.err))
-- workers.map hands it to every pool worker
local res = workers.map([[return function() return require("skills").resolve({ "shared_notes" }) end]], { 1, 2 }, { slots = 2 })
ok(res[1] and res[1]:find("notes rev 1.0.0", 1, true) and res[2] and res[2]:find("notes rev 1.0.0", 1, true),
  "workers.map pool workers inherit the pin: " .. tostring(res[1]))
-- opts.pin = false hands nothing over: the worker has no active set, so no skill
r = join_json(workers.spawn(AMBIENT, { pin = false }))
ok(r.instr == "" or r.instr == nil, "pin = false hands nothing over: " .. tostring(r.instr))
th.live_recs["packshare-agent"] = nil
bog.current_agent = saved_agent
-- outside any agent nothing is handed over
ok(loader.handover() == nil, "no hand-over outside an agent")
r = join_json(workers.spawn(AMBIENT))
ok(r.pinned == false, "a plain script's worker inherits no pin")
-- a hand-over the worker cannot adopt fails the worker, not silently unpinned
local bad_src = workers.with_handover("return 'ran'", { packs = { ["acme.share"] = { version = "1.0.0", hash = "zz" } } })
local bj = worker.join(workers.spawn(bad_src, { pin = false }))
ok(not bj, "an invalid inherited pin stops the worker")

-- the same holds in this interpreter
local s1 = skills.load("shared_notes", pin1)
ok(s1 and s1.instructions == "notes rev 1.0.0", "main state: the v1 pin still resolves v1")

-- ---- the pin is the grant ------------------------------------------------------
local narrow = loader.adopt(loader.share({ packs = {} }))
ok(narrow and next(narrow.packs) == nil, "an empty pin adopts")
-- a pin that names only acme.other gets acme.other's skill of that name and
-- never acme.share's, though both are installed in the same store
local other = loader.install(write_pack("acme.other", "1.0.0")) or {}
local only_other = loader.share({ packs = { ["acme.other"] = { version = "1.0.0", hash = other.hash } } })
r = in_worker(only_other)
ok(r.prov and r.prov.pack == "acme.other", "a worker gets only the pack the pin names: " .. tostring(r.prov and r.prov.pack or r.err))
local h = worker.spawn([[
  local loader = require("extensions.loader")
  local pin = assert(loader.adopt(worker.arg))
  -- nothing is active in a worker and the pin names no pack
  local granted = loader.skill("shared_notes", pin) ~= nil
  local ambient = loader.skill("shared_notes") ~= nil
  return json.encode({ granted = granted, ambient = ambient })
]], { arg = loader.share({ packs = {} }) })
local _, seen = worker.join(h)
seen = json.decode(seen or "{}")
ok(seen.granted == false and seen.ambient == false, "a worker with an empty pin sees no pack skill")

-- ---- malformed hand-overs are refused, not read as "no pin" --------------------
local bad = {
  "not json",
  json.encode({ packs = {} }),
  json.encode({ root = "/etc", packs = {} }),
  json.encode({ root = bog.userdir .. "/packs", packs = { ["acme.share"] = { version = "one", hash = "ab" } } }),
  json.encode({ root = bog.userdir .. "/packs", packs = { ["../x"] = { version = "1.0.0", hash = "ab" } } }),
}
for i, text in ipairs(bad) do
  local p, e = loader.adopt(text)
  ok(p == nil and tostring(e):match("^pin_invalid"), "malformed pin " .. i .. " refused")
end

-- ---- an invalid revision is refused by name ------------------------------------
-- a pin to a revision whose recorded hash is not what is installed
local forged = json.decode(shared1)
forged.packs["acme.share"].hash = string.rep("0", 64)
r = in_worker(json.encode(forged))
ok(r.err and r.err:match("hash_mismatch"), "a pin to other bytes is refused: " .. tostring(r.err))
-- a pin to a version that is not installed
local missing = json.decode(shared1)
missing.packs["acme.share"].version = "9.9.9"
r = in_worker(json.encode(missing))
ok(r.err and r.err:match("not_installed"), "a pin to a missing version is refused: " .. tostring(r.err))
local s, e = skills.load("shared_notes", loader.adopt(json.encode(missing)))
ok(s == nil and tostring(e):match("not_installed"), "skills.load returns the refusal, not a silent nil")
-- an installed revision edited in place is not that revision any more
local v1file = bog.userdir .. "/packs/acme.share/1.0.0/skills/notes.lua"
util.write_file(v1file, "return { description = 'tampered', instructions = 'tampered' }")
r = in_worker(shared1)
ok(r.err and r.err:match("hash_mismatch"), "a worker refuses a revision changed on disk: " .. tostring(r.err))

-- ---- rollback: re-activating v1 is explicit, and new pins get it ---------------
-- (restore the edited file first: rollback goes to the recorded bytes)
util.write_file(v1file, "return { description = 'notes 1.0.0', instructions = 'notes rev 1.0.0' }")
assert(loader.activate("acme.share", "1.0.0"))
r = in_worker(loader.share())
ok(r.instr and r.instr:find("notes rev 1.0.0", 1, true), "after rollback a new run's worker gets v1")
ok(r.prov and r.prov.version == "1.0.0", "and its provenance says so")

sys.rmtree(bog.userdir)
io.write(string.format("pack_share: %d passed, %d failed\n", passed, failed))
if failed > 0 then os.exit(1) end
