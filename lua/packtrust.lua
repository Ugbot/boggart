-- packtrust.lua -- what a pack may do, by who signed it and who blessed it
-- (BTEAM-19). Used by the pack loader (lua/extensions/loader.lua) and by
-- domain-packs shared through moot (lua/domainpack.lua).
--
-- A pack is somebody's code. Its tier says how much is known about it:
--
--   own       signed with this machine's person's own key
--   crew      signed by a principal whose key is recorded here
--   registry  anything else: an unknown signer, or no signature. Unsigned is
--             the lowest tier, not a neutral one: otherwise deleting pack.sig
--             would be how a stranger's pack got more authority.
--
-- An own pack has full authority: the user's permission rules and nothing
-- more, which is what a tool written with define_tool has. Any other pack
-- runs under a floor (invoke.pack_context) that refuses every capability its
-- manifest does not declare, until a person blesses it. The floor only ever
-- narrows: the permission rules still decide what the manifest does allow.
--
-- A blessing is a record, signed by the person who gave it, of the exact
-- bytes blessed (the pack hash). A new version, or an edited one, is not
-- covered. A registry pack can be blessed only with the token its review
-- prints, which is a hash of the diff that was shown. Which record of a pack
-- stands is kept outside the store as well (the head, below), so a withdrawn
-- blessing does not come back with a copy of its row.
--
-- A subject is what all of this is about:
--   { id, version, hash, signature = { principal, key }?, capabilities?, files? }
-- files (path -> text) is needed only to review and bless.
local M = {}

local json = require("json")
local util = require("util")

M.FORMAT = 1
local BLESSING, SNAPSHOT = "pack_blessing:", "pack_snapshot:"

local function E(code, msg) return nil, code .. ": " .. msg end
local function hash(s) return require("workflow").hash(s) end

local function kv_get(k)
  local st = rawget(_G, "bog") and bog.store
  if not (st and st.kv_get) then return nil end
  local ok, v = pcall(st.kv_get, k)
  return ok and type(v) == "string" and v ~= "" and v or nil
end

local function sorted_keys(t)
  local out = {}
  for k in pairs(t or {}) do out[#out + 1] = k end
  table.sort(out)
  return out
end

-- ---- tiers -------------------------------------------------------------------------

-- Is `key` really this person's: can this machine sign with it? The recorded
-- key alone is not proof, since recording one is also how a colleague's key
-- gets here. auth.sign never makes a key, so asking has no side effect.
local mine = {}
local function own_key(principal, key)
  if mine[key] == principal then return true end
  local a = rawget(_G, "auth")
  if not (a and a.sign and a.verify) then return false end
  local probe = "boggart-own/1\n" .. principal
  local ok, sig = pcall(a.sign, principal, probe)
  if not (ok and type(sig) == "string" and a.verify(key, probe, sig)) then return false end
  mine[key] = principal
  return true
end

-- Packs are put back, and extensions loaded, before the store opens (boot.lua),
-- and `doctor` never opens it, while the recorded keys and blessings are in it.
-- So with no store open, a decision reads them through a connection of its own
-- that cannot write. A store that is missing or unreadable says nothing, and a
-- pack nothing is said about is sandboxed.
local function reading(fn, ...)
  local b = rawget(_G, "bog")
  if not b or b.repo or not (b.store and b.store.path) then return fn(...) end
  local okc, conn = pcall(function()
    local path = b.store.path()
    if sys.stat(path) ~= "file" then return nil end
    local c = require("db").open(path)
    if c then c:run("PRAGMA query_only=ON"); c:run("PRAGMA busy_timeout=2000") end
    return c
  end)
  if not (okc and conn) then return fn(...) end
  local okr, repo = pcall(function() return require("repo").sqlite(conn) end)
  if not okr then pcall(conn.close, conn); return fn(...) end
  b.repo = repo
  local res = table.pack(pcall(fn, ...))
  b.repo = nil
  pcall(conn.close, conn)
  if not res[1] then error(res[2], 0) end
  return table.unpack(res, 2, res.n)
end

-- tier(subject) -> "own" | "crew" | "registry", why. Decided afresh each time:
-- a key recorded or replaced since the pack was installed counts at once.
function M.tier(s)
  local sig = s.signature
  if not sig then
    if s.signer then return "registry", "unsigned, though it names " .. s.signer .. " as its signer" end
    return "registry", "unsigned"
  end
  local ok, known = pcall(function() return require("skillpack").key_of(sig.principal) end)
  if not ok or not known or known ~= sig.key then
    return "registry", "signed by " .. tostring(sig.principal) .. ", whose key is not recorded here"
  end
  local okl, me = pcall(function() return require("principals").local_id() end)
  if okl and me == sig.principal and me:match("^human:") and own_key(me, sig.key) then
    return "own", "signed by you"
  end
  local okr, barred = pcall(function() return require("principals").refused(sig.principal) end)
  if not okr or barred then return "registry", "signed by " .. sig.principal .. ", who may not vouch for it: " .. tostring(barred) end
  return "crew", "signed by " .. sig.principal
end

-- ---- blessings ----------------------------------------------------------------------

local function blessing_key(s) return BLESSING .. s.id .. ":" .. s.hash end

-- Encoded, decoded and encoded again, so the writer and every reader hash the
-- same text (the same reason as moot.sig_message).
local function message(rec)
  local t = {}
  for k, v in pairs(rec) do if k ~= "sig" then t[k] = v end end
  return "boggart-blessing/1\n" .. json.encode(json.decode(json.encode(t)))
end

-- Does a record hold: made by this machine's own person, over this id and hash,
-- and signed with the key this machine signs as them with? Only they can lift
-- the sandbox here. Another recorded person's signature is not enough: whoever
-- can write to the store can record a key and a row to go with it. A build
-- without ECDSA cannot sign or check, and takes the row at its word.
local function local_person()
  local ok, me = pcall(function() return require("principals").local_id() end)
  return ok and type(me) == "string" and me:match("^human:") and me or nil
end
local function sound(rec, id, h)
  if type(rec) ~= "table" or rec.format ~= M.FORMAT or rec.id ~= id or rec.hash ~= h then return false end
  if rec.action ~= "bless" and rec.action ~= "revoke" then return false end
  if type(rec.by) ~= "string" or rec.by ~= local_person() then return false end
  local SP = require("skillpack")
  if not SP.available() then return true end
  if type(rec.key) ~= "string" or type(rec.sig) ~= "string" or SP.key_of(rec.by) ~= rec.key
    or not own_key(rec.by, rec.key) then
    return false
  end
  return auth.verify(rec.key, message(rec), rec.sig) == true
end

local parsed = {}   -- kv key -> { raw, by-key, records }: signatures are checked once per change
local function records(id, h)
  local k = BLESSING .. id .. ":" .. h
  local raw = kv_get(k)
  if not raw then return {} end
  local ok, list = pcall(json.decode, raw)
  if not ok or type(list) ~= "table" then return {} end
  -- who the person here is and the signer's recorded key are part of what makes
  -- a record sound, so they are part of what the cache is keyed by
  local stamp = raw .. "\0" .. tostring(local_person())
  for _, r in ipairs(list) do
    if type(r) == "table" and type(r.by) == "string" then
      stamp = stamp .. "\0" .. tostring(require("skillpack").key_of(r.by))
    end
  end
  local c = parsed[k]
  if c and c.stamp == stamp then return c.list end
  local out = {}
  for _, r in ipairs(list) do if sound(r, id, h) then out[#out + 1] = r end end
  parsed[k] = { stamp = stamp, list = out }
  return out
end

-- The head: which record of a pack's bytes is the one that stands, in a signed
-- file of its own beside the store. A withdrawn blessing's row is still well
-- signed, and whoever can write to the store (the kv and sql tools can) could
-- put it back; it is not the head's any more. Each blessing has a nonce for the
-- head to name. A row without one was written before heads were, and holds as
-- long as there is no head: blessing or withdrawing it makes one. A row with one
-- and no head does not hold, so removing the file restores nothing.
local function head_path(id, h)
  return bog.userdir .. "/pack-blessings/" .. hash(id .. ":" .. h) .. ".json"
end
local function head_message(rec)
  return "boggart-blessing-head/1\n" .. json.encode({ format = rec.format, id = rec.id, hash = rec.hash,
    standing = rec.standing, by = rec.by, key = rec.key })
end
-- names_head(rec) -> does rec stand, as far as the head says?
local function names_head(rec)
  local path = head_path(rec.id, rec.hash)
  if not sys.stat(path) then return rec.nonce == nil end
  local ok, head = pcall(json.decode, util.read_file(path) or "")
  if not ok or type(head) ~= "table" or head.format ~= M.FORMAT or head.id ~= rec.id or head.hash ~= rec.hash
    or head.by ~= rec.by or type(head.standing) ~= "string" or head.standing ~= rec.nonce then
    return false
  end
  if not require("skillpack").available() then return true end
  return head.key == rec.key and type(head.sig) == "string"
    and auth.verify(head.key, head_message(head), head.sig) == true
end
-- write_head(rec) -> true | nil, err: rec is the record that stands now, or a
-- revocation, after which none does ("" is no nonce).
local function write_head(rec)
  local SP = require("skillpack")
  local head = { format = M.FORMAT, id = rec.id, hash = rec.hash, standing = rec.nonce or "", by = rec.by }
  if SP.available() then
    local sig, serr = SP.person_sign(function(key) head.key = key; return head_message(head) end, rec.by)
    if not sig then return nil, tostring(serr) end
    head.sig = sig
  end
  local path = head_path(rec.id, rec.hash)
  sys.mkdir_p((path:match("^(.*)/")))
  local tmp = path .. ".tmp." .. sys.pid()
  local ok, err = util.write_file(tmp, json.encode(head) .. "\n")
  if not ok then return nil, tostring(err) end
  local okr, rerr = os.rename(tmp, path)
  if not okr then return nil, tostring(rerr) end
  return true
end

-- blessing(subject) -> the standing blessing | nil.
function M.blessing(s)
  local ok, list = pcall(records, s.id, s.hash)
  local last = ok and list[#list]
  if not (last and last.action == "bless") then return nil end
  local okh, stands = pcall(names_head, last)
  return okh and stands and last or nil
end

-- history(id) -> every sound blessing and revocation of the pack, oldest first.
function M.history(id)
  local out = {}
  local prefix = BLESSING .. id .. ":"
  local ok, rows = pcall(function() return bog.store.kv_list(prefix) end)
  for _, row in ipairs(ok and type(rows) == "table" and rows or {}) do
    local h = tostring(row.key):sub(#prefix + 1)
    if h:match("^%x+$") then for _, r in ipairs(records(id, h)) do out[#out + 1] = r end end
  end
  table.sort(out, function(a, b) return (a.at or 0) < (b.at or 0) end)
  return out
end

-- Packs a parent interpreter vouched for (loader.adopt): a worker thread may
-- have no store open to read keys and blessings from.
local handed = {}
function M.hand_over(h) handed[h] = true end

-- authority(subject) -> "full" | "sandboxed", why, tier. Anything that cannot
-- be established is "sandboxed".
local function authority(s)
  if handed[s.hash] then return "full", "vouched for by the agent that started this worker" end
  local tier, why = M.tier(s)
  if tier == "own" then return "full", why, tier end
  local b = M.blessing(s)
  if b and tier == "registry" and not b.whole then
    -- It was blessed on the signer's word. Nobody here vouches for the signer
    -- any more (their key was removed or replaced), and nobody read the pack.
    return "sandboxed", why .. ", blessed unread while its signer was known: review it", tier
  end
  if b then return "full", why .. ", blessed by " .. b.by, tier end
  return "sandboxed", why .. ", not blessed", tier
end
function M.authority(s) return reading(authority, s) end

-- status(subject) -> plain record for listings.
local function status(s)
  local granted, why, tier = authority(s)
  local b = granted == "full" and M.blessing(s) or nil
  return { tier = tier, authority = granted, why = why,
           blessed_by = b and b.by or nil, blessed_at = b and b.at or nil }
end
function M.status(s) return reading(status, s) end

-- person() -> principal | nil, err. Vouching for code is a person's act, so it
-- is refused to an agent, to a tool call, and to a shell an agent drives.
function M.person()
  local mark = os.getenv(require("tools").AGENT_SHELL_ENV)
  if mark and mark ~= "" then return E("person_required", "a shell an agent drives cannot do this; run it yourself") end
  if (rawget(_G, "bog") and bog.current_agent) or require("invoke").current() then
    return E("person_required", "an agent or a tool call cannot do this; a person does")
  end
  local who = require("principals").acting()
  local barred = require("principals").refused(who)
  if barred then return E("person_required", barred) end
  if type(who) ~= "string" or not who:match("^human:") then
    return E("person_required", tostring(who) .. " is not a person")
  end
  -- A session can belong to someone else (a remote user of this serve). This
  -- machine's key and its trust are its own person's to use.
  if who ~= local_person() then
    return E("person_required", who .. " is not this machine's own person")
  end
  return who
end

-- ---- review ---------------------------------------------------------------------------

-- The reviewer must see what is there. A control byte can rewrite the
-- terminal's lines, and bidirectional or invisible characters can make code
-- read as something else, so each is spelled out instead of printed.
local HIDDEN = {
  "\194[\128-\159]", "\216\156", "\226\128[\139-\143\168-\174]", "\226\129[\160-\175]",
  "\239\187\191", "\243\160[\128-\135][\128-\191]",
}
local function hex(s) return (s:gsub(".", function(c) return string.format("\\x%02X", c:byte()) end)) end
function M.visible(s)
  s = tostring(s):gsub("[\0-\8\11-\31\127]", hex)
  for _, pat in ipairs(HIDDEN) do s = s:gsub(pat, hex) end
  return util.to_valid_utf8(s)
end

-- The files of the last blessed version of this pack, to diff against. Taken
-- from the snapshot kept with the blessing, and only if it is still what was
-- signed for: a doctored base would hide the change it was doctored to match.
-- For a pack nobody vouches for, the base must have been read itself, or the
-- diff would leave out code no person here ever saw.
local function base_of(s, tier)
  local list = M.history(s.id)
  for i = #list, 1, -1 do
    local r = list[i]
    if r.action == "bless" and r.hash ~= s.hash and (tier ~= "registry" or r.whole)
      and M.blessing({ id = s.id, hash = r.hash }) then
      local raw = kv_get(SNAPSHOT .. r.hash)
      if raw and hash(raw) == r.snapshot then
        local ok, files = pcall(json.decode, raw)
        if ok and type(files) == "table" then return r, files end
      end
    end
  end
end

-- review(subject) -> { text, token, tier, base?, whole } | nil, err. whole: this
-- text and the reviews it is a diff from show all of the pack. text is the whole
-- pack when no version of it was blessed before, else the diff from the last
-- one that was. token names this text for these bytes: bless takes it as the
-- evidence that the diff was shown.
function M.review(s)
  if type(s.files) ~= "table" then return E("review_unavailable", "the pack's files are not here to review") end
  local D = require("diff")
  local tier, why = M.tier(s)
  local base, old = base_of(s, tier)
  old = old or {}
  local names = {}
  for p in pairs(s.files) do names[p] = true end
  for p in pairs(old) do names[p] = true end
  local out = { M.visible(string.format("pack %s@%s  %s\ntier: %s (%s)", s.id, tostring(s.version), s.hash, tier, why)),
                base and ("diff from " .. tostring(base.version) .. ", blessed by " .. base.by)
                  or "no version of this pack was blessed before; this is all of it" }
  for _, p in ipairs(sorted_keys(names)) do
    local a, b = old[p], s.files[p]
    if a ~= b then
      out[#out + 1] = ""
      local shown = M.visible((p:gsub("%c", hex)))
      out[#out + 1] = "--- " .. (a and shown or "(new)")
      out[#out + 1] = "+++ " .. (b and shown or shown .. " (removed)")
      local d = D.compute(a or "", b or "")
      if d.unchanged then out[#out + 1] = "(differs only in its last newline)" end
      if #d.hunk > 0 then out[#out + 1] = "@@ line " .. d.start_line end
      for _, h in ipairs(d.hunk) do out[#out + 1] = h[1] .. M.visible(h[2]) end
    end
  end
  local text = table.concat(out, "\n")
  return { text = text, token = hash("boggart-review/1\n" .. s.hash .. "\n" .. text):sub(1, 16), tier = tier, base = base,
           whole = base == nil or base.whole == true }
end

local function append(s, rec, who)
  local SP = require("skillpack")
  if SP.available() then
    local sig, serr = SP.person_sign(function(key) rec.key = key; return message(rec) end, who)
    if not sig then return E("bless_failed", tostring(serr)) end
    rec.sig = sig
  end
  local list = {}
  for i, r in ipairs(records(s.id, s.hash)) do list[i] = r end
  list[#list + 1] = rec
  -- Before the row: if only one of the two is written, the pack is sandboxed.
  local okh, herr = write_head(rec)
  if not okh then return E("bless_failed", "cannot record it outside the store: " .. herr) end
  local ok, err = pcall(function() bog.store.kv_set(blessing_key(s), json.encode(list)) end)
  if not ok then return E("bless_failed", tostring(err)) end
  if bog.events and bog.events.emit then
    pcall(bog.events.emit, "pack:" .. rec.action, { id = rec.id, version = rec.version, hash = rec.hash,
      by = rec.by, tier = rec.tier, reviewed = rec.reviewed })
  end
  return rec
end

local function open_store()
  if not (rawget(_G, "bog") and bog.db and bog.store and bog.store.kv_set) then
    return E("bless_failed", "the store is not open")
  end
  return true
end

-- bless(subject, { reviewed = token }) -> record | nil, err. A registry pack
-- needs the token of its current review; a crew pack may be blessed on the
-- signer's word, and a token given for one is still checked.
function M.bless(s, opts)
  opts = opts or {}
  local who, werr = M.person()
  if not who then return nil, werr end
  local open, oerr = open_store()
  if not open then return nil, oerr end
  local review, rerr = M.review(s)
  if not review then return nil, rerr end
  if opts.reviewed ~= nil then
    if opts.reviewed ~= review.token then
      return E("review_stale", "that is not the token of this pack's current review; review it again")
    end
  elseif review.tier == "registry" then
    return E("review_required", s.id .. " is not from someone whose key is recorded here; read its diff first (boggart pack review "
      .. s.id .. ") and bless it with the token the review ends with")
  end
  local snap = json.encode(s.files)
  local ok, err = pcall(function() bog.store.kv_set(SNAPSHOT .. s.hash, snap) end)
  if not ok then return E("bless_failed", tostring(err)) end
  local nonce = hash(table.concat({ s.hash, sys.pid(), os.time(), require("uv").hrtime() }, ":")):sub(1, 32)
  return append(s, { format = M.FORMAT, action = "bless", nonce = nonce, id = s.id, version = s.version, hash = s.hash,
    tier = review.tier, signer = s.signature and s.signature.principal or nil, by = who, at = os.time(),
    reviewed = opts.reviewed, whole = (opts.reviewed ~= nil and review.whole) or nil,
    base = review.base and review.base.hash or nil, snapshot = hash(snap) }, who)
end

-- unbless(subject) -> record | nil, err. The blessing stays in the record,
-- followed by who took it back.
function M.unbless(s)
  local who, werr = M.person()
  if not who then return nil, werr end
  local open, oerr = open_store()
  if not open then return nil, oerr end
  if not M.blessing(s) then return E("not_blessed", s.id .. "@" .. tostring(s.version)) end
  return append(s, { format = M.FORMAT, action = "revoke", id = s.id, version = s.version, hash = s.hash,
    by = who, at = os.time() }, who)
end

-- ---- the floor -------------------------------------------------------------------------

-- Refused to a sandboxed pack whatever its manifest lists. Each would let it
-- outlive or step around the manifest: code registered to run later without
-- the floor, agents that act for it, and boggart's own store, where the
-- recorded keys and the skills live.
M.NEVER = {}
for n in ([[define_tool publish_tool remove_tool reload_tools reload define_skill import_skill on_event
  define_task define_action define_htn panel_refresh mcp_add mcp_resource sql kv spawn plan_wave loop]]):gmatch("%S+") do
  M.NEVER[n] = true
end

local SYS = { read = "read", stat = "read", listdir = "list", glob = "list", write = "write", mkdir_p = "write",
  rmtree = "write", chmod = "write", exec = "exec", shell = "exec",
  cwd = true, home = true, tmpdir = true, pid = true, width = true, wtake = true, re_find = true, re_gsub = true }
local METADATA = { ["registry.names"] = true, ["registry.search"] = true, ["registry.describe"] = true }

-- floor(subject) -> what a sandboxed run of it is held to.
function M.floor(s)
  local c = s.capabilities or {}
  local f = { id = s.id, hash = s.hash, label = s.id .. "@" .. tostring(s.version), tools = {}, mcp = {},
              exec = c.exec == true, write = c.write == true, network = c.network == true }
  for _, t in ipairs(c.tools or {}) do f.tools[t] = true end
  for _, srv in ipairs(c.mcp or {}) do f.mcp[srv] = true end
  return f
end

-- needs(name, entry) -> the flags a tool needs declared beside its name.
local function needs(name, entry)
  local need = require("extensions.loader").tool_needs(name)
  local T = require("tools")
  if T.EFFECTS[name] or (entry and entry.body and entry.effect == nil) then
    return need   -- a sandboxed body acts only through calls that meet this floor themselves
  end
  local e = T.declared_effect(name)
  if e == "write" or e == "destructive" then need.write = true
  elseif e == "exec" or e == "mediated" or e == "unknown" then need.exec = true end
  return need
end

-- refusal(floor, name, entry?) -> why the manifest does not cover this
-- capability | nil. entry is the registered tool; without one (a skill's tool
-- list at activation) only what the name says is known, and unknown needs exec.
function M.refusal(f, name, entry)
  name = tostring(name)
  local function no(why) return "pack " .. f.label .. " is not blessed and may not use " .. M.visible(name) .. ": " .. why end
  if METADATA[name] then return nil end
  local prim = name:match("^sys%.(.+)$")
  if prim then
    local need = SYS[prim]
    if need == true then return nil end
    if need == "read" or need == "list" then
      if f.tools[need] or (prim == "stat" and f.tools.list) then return nil end
      return no("its manifest does not list the tool " .. need)
    end
    if need and f[need] then return nil end
    return no("its manifest does not allow " .. (need or "it"))
  end
  local own = entry and entry.subject
  if own and own.id == f.id and own.hash == f.hash then return nil end
  if M.NEVER[name] then return no("it reaches past any manifest") end
  local srv = name:match("^mcp__(.-)__")
  if srv then
    if srv:find("*", 1, true) or not f.mcp[srv] then return no("its manifest does not list the MCP server " .. M.visible(srv)) end
  elseif name:find("*", 1, true) then
    return no("a pattern names tools the manifest cannot")
  elseif not f.tools[name] then
    return no("its manifest does not list it")
  end
  if entry and (entry.full_authority or (entry.skill_origin and not entry.body)) then
    return no("it runs with boggart's own authority")
  end
  for _, flag in ipairs({ "exec", "write", "network" }) do
    if needs(name, entry)[flag] and not f[flag] then return no("it needs " .. flag .. ", which its manifest does not allow") end
  end
  return nil
end

-- run(subject, fn, ...) -> fn(...), under the floor unless the pack has full
-- authority now. Asked per call, so blessing and revoking take effect on the
-- next one.
function M.run(s, fn, ...)
  if M.authority(s) == "full" then return fn(...) end
  local I = require("invoke")
  return I.with_context(I.pack_context(M.floor(s)), fn, ...)
end

-- skills_refusal(subject, skills, own_tools) -> why this pack's skills may not
-- load while it is sandboxed | nil. A skill grants its tools to an agent, whose
-- calls do not run under the floor, so what it grants is held here instead.
function M.skills_refusal(s, skills, own_tools)
  if M.authority(s) == "full" then return nil end
  local f = M.floor(s)
  local T = require("tools")
  for _, name in ipairs(sorted_keys(skills)) do
    local sk = skills[name]
    for _, t in ipairs(sk.tools or {}) do
      if not (own_tools or {})[t] then
        local why = M.refusal(f, t, T.registry[t])
        if why then return "skill " .. name .. ": " .. why end
      end
    end
    -- A fallback grants another skill's tools, which no manifest here lists.
    local fb = sk.fallback
    for _, n in ipairs(type(fb) == "table" and fb or { fb }) do
      if not skills[n] then
        return "skill " .. name .. " falls back to " .. M.visible(n) .. ", outside pack " .. f.label .. ", which is not blessed"
      end
    end
  end
  return nil
end

return M
