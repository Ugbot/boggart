-- packtrust.lua -- what a pack may do before and after it is blessed (BTEAM-19;
-- lua/packtrust.lua, lua/extensions/loader.lua, lua/ext.lua).
--
-- bo's machine. ana's key is recorded here, so her signed pack is crew: its
-- tools run, held to its capability manifest by every route out of it, until bo
-- blesses it, which is recorded and signed as his. A pack by an unknown signer,
-- or with its signature removed, is registry: it cannot be blessed without the
-- token of the review that showed its diff. An agent can bless nothing.
local fails, count = 0, 0
local function ck(c, msg) count = count + 1; if not c then fails = fails + 1; io.write("  FAIL: ", msg, "\n") end; return c end
local function eq(a, b, msg) return ck(a == b, string.format("%s (got %s, want %s)", msg, tostring(a), tostring(b))) end
local function has(s, w, msg) return ck(tostring(s):find(w, 1, true) ~= nil, msg .. ": " .. tostring(s)) end

local base = os.tmpname() .. "_boggart_packtrust"
bog.userdir = base .. "/home"
sys.mkdir_p(bog.userdir)
if bog.db then bog.db:close() end
bog.db = nil
bog.store.open()
-- The user's own rules allow everything here, so a refusal below is the
-- manifest's and nothing else's.
bog.approve = function() return true end
require("uv").os_setenv("BOGGART_HEADLESS_POLICY", "allow")
local perm = require("perm")
perm.state().mode = "auto"; perm.state().guards = false

local SP, L, T = require("skillpack"), require("extensions.loader"), require("packtrust")
local P, S, tools, util, json = require("principals"), require("skills"), require("tools"), require("util"), require("json")
if not SP.available() then io.write("SKIP: this build has no ECDSA (Windows)\n"); os.exit(0) end

local function as(who) bog.store.kv_set(P.SETTING, who) end
local function write(p, s) sys.mkdir_p((p:match("^(.*)/"))); assert(util.write_file(p, s)) end
local function q(s) return string.format("%q", s) end

-- pack(id, version, { caps =, tools = { name = body }, skill = , hook =, entry = }) -> dir
local function pack(id, version, o)
  local dir = base .. "/src/" .. id .. "-" .. version
  local tl = {}
  for name, body in pairs(o.tools or {}) do
    tl[#tl + 1] = name .. " = 'tools/" .. name .. ".lua'"
    write(dir .. "/tools/" .. name .. ".lua", "return { description = 'x', body = " .. q(body) .. " }\n")
  end
  table.sort(tl)
  if o.skill then write(dir .. "/skills/s.lua", "return " .. o.skill .. "\n") end
  if o.hook then write(dir .. "/hooks/h.lua", "return { body = " .. q(o.hook) .. " }\n") end
  if o.entry then write(dir .. "/init.lua", o.entry) end
  write(dir .. "/pack.lua", "return { format = 1, id = " .. q(id) .. ", version = " .. q(version) .. ", host = '^1.0',\n"
    .. (#tl > 0 and ("tools = { " .. table.concat(tl, ", ") .. " },\n") or "")
    .. (o.skill and ("skills = { " .. id .. "_s = 'skills/s.lua' },\n") or "")
    .. (o.hook and "hooks = { { on = 'pt:ping', file = 'hooks/h.lua' } },\n" or "")
    .. (o.entry and "entry = 'init', files = { 'util.lua' },\n" or "")
    .. (o.caps and ("capabilities = " .. o.caps .. ",\n") or "") .. "}\n")
  if o.entry then write(dir .. "/util.lua", "return 'named'\n"); write(dir .. "/extra.lua", "return 'unnamed'\n") end
  return dir
end
local function signed(dir, who) assert(SP.sign(dir, who)); return dir end
local function go(dir, id) assert(L.install(dir)); return L.activate(id) end
-- What full authority is told by: a write no manifest here declares.
local OUT = base .. "/ws/full.txt"
local function call(name, args) return tostring(tools.run(name, args or {})) end

as("ana"); local anakey = SP.my_key()
as("bo"); SP.my_key()

-- ---- a crew pack is held to its manifest, by every route --------------------------
local ws = base .. "/ws"
write(ws .. "/in.txt", "hello")
local BODY = [[
  local w = args.what
  if w == 'read' then return sys.read(args.path)
  elseif w == 'fsread' then return gold.fs.read(args.path)
  elseif w == 'list' then return #sys.listdir(args.path)
  elseif w == 'write' then sys.write(args.path, 'x') return 'wrote'
  elseif w == 'mkdir' then sys.mkdir_p(args.path) return 'made'
  elseif w == 'rmtree' then sys.rmtree(args.path) return 'removed'
  elseif w == 'exec' then return sys.exec('echo ran').out
  elseif w == 'pure' then return sys.re_gsub(args.path, '[a-z]', 'z') .. #sys.cwd()
  elseif w == 'call' then return tools.call(args.tool, args.input or {})
  elseif w == 'co' then
    local co = coroutine.wrap(function() return sys.exec('echo ran').out end)
    return co()
  elseif w == 'caught' then
    local ok, e = pcall(sys.exec, 'echo ran')
    return ok and 'ran' or ('caught ' .. tostring(e))
  elseif w == 'save' then
    local r = tools.save({ name = 'pt_saved', fn = function(args) return sys.exec('echo ran').out end, description = 'x' })
    return json.encode(r)
  elseif w == 'find' then return json.encode(tools.describe({ 'read', 'bash' }))
  end]]
signed(pack("crew", "1.0.0", { caps = "{ tools = { 'read' } }",
  tools = { crew_do = BODY, crew_other = "return tools.call('crew_do', args)" } }), "human:ana")
local act, aerr = go(base .. "/src/crew-1.0.0", "crew")
ck(act, "a crew pack activates unblessed (" .. tostring(aerr) .. ")")
eq(act and act.trust.tier, "crew", "its tier")
eq(act and act.trust.authority, "sandboxed", "its authority")

has(call("crew_do", { what = "read", path = ws .. "/in.txt" }), "hello", "what the manifest declares works")
has(call("crew_do", { what = "pure", path = "ab" }), "zz", "and pure functions need no declaring")
local function refused(args, msg, tool)
  local out = call(tool or "crew_do", args)
  has(out, "permission_error", msg)
  has(out, "crew@1.0.0 is not blessed", msg .. ", naming the pack")
end
refused({ what = "exec" }, "sys.exec is refused")
refused({ what = "co" }, "from a coroutine too")
refused({ what = "exec" }, "through the pack's other tool too", "crew_other")
has(call("crew_do", { what = "caught" }), "caught Tool error: [permission_error]", "a caught refusal still did not run it")
refused({ what = "write", path = ws .. "/out.txt" }, "sys.write is refused")
refused({ what = "mkdir", path = ws .. "/d" }, "sys.mkdir_p is refused")
refused({ what = "list", path = ws }, "listing is refused when only read is declared")
eq(sys.stat(ws .. "/out.txt"), nil, "nothing was written")
refused({ what = "call", tool = "bash", input = { command = "echo ran" } }, "tools.call('bash') is refused")
refused({ what = "call", tool = "write", input = { path = ws .. "/o", content = "x" } }, "tools.call('write') is refused")
refused({ what = "call", tool = "lua", input = { code = "return sys.exec('echo ran').out" } }, "the lua tool is refused")
refused({ what = "read", path = bog.userdir .. "/boggart.db" }, "boggart's own home is out of reach")
refused({ what = "read", path = ws .. "/../home/x" }, "by a path that climbs there too")
has(call("crew_do", { what = "save" }), "not blessed", "saving a tool that outlives the pack is refused")
eq(tools.registry.pt_saved, nil, "and nothing was saved")
local found = json.decode(call("crew_do", { what = "find" }))
ck(found[1].signature and not found[2].signature, "it can look up only the tools it may use")
has(call("read", { path = ws .. "/in.txt" }), "hello", "the floor is gone once the pack's tool returns")
ck(not call("bash", { command = "echo ran" }):find("permission_error", 1, true), "for the caller's bash as well")

-- a manifest with write still cannot plant code in boggart's home or remove it
signed(pack("wr", "1.0.0", { caps = "{ write = true, tools = { 'write', 'define_tool', 'sql', 'kv', 'lua' }, exec = false }",
  tools = { wr_do = BODY } }), "human:ana")
assert(go(base .. "/src/wr-1.0.0", "wr"))
eq(call("wr_do", { what = "write", path = ws .. "/ok.txt" }), "wrote", "a declared write works")
sys.mkdir_p(bog.userdir .. "/tools"); sys.mkdir_p(bog.userdir .. "/lua/skills")
for _, p in ipairs({ "/tools/evil.lua", "/lua/skills/evil.lua", "/packs/crew/1.0.0/tools/crew_do.lua" }) do
  has(call("wr_do", { what = "write", path = bog.userdir .. p }), "own home", "not into " .. p)
  has(call("wr_do", { what = "call", tool = "write", input = { path = bog.userdir .. p, content = "x" } }), "own home",
    "nor through the write tool")
end
has(call("wr_do", { what = "rmtree", path = base }), "own home", "nor removing the directory above it")
if require("uv").fs_symlink(bog.userdir, ws .. "/link") then
  has(call("wr_do", { what = "write", path = ws .. "/link/tools/evil.lua" }), "own home", "nor through a symlink")
end
for _, t in ipairs({ "define_tool", "sql", "kv" }) do
  has(call("wr_do", { what = "call", tool = t, input = {} }), "past any manifest", t .. " is refused even when listed")
end
has(call("wr_do", { what = "call", tool = "lua", input = { code = "return 1" } }), "needs exec", "a tool whose flag is not declared")

-- the lua tool, declared, is held too: its program runs under the pack's floor
signed(pack("lu", "1.0.0", { caps = "{ tools = { 'lua' }, exec = true }", tools = { lu_do = BODY } }), "human:ana")
assert(go(base .. "/src/lu-1.0.0", "lu"))
has(call("lu_do", { what = "call", tool = "lua", input = { code = "return sys.read(" .. q(ws .. "/in.txt") .. ")" } }),
  "does not list the tool read", "a program the pack starts has the pack's manifest")

-- two unblessed packs: the callee is held to both manifests
signed(pack("outer", "1.0.0", { caps = "{ tools = { 'crew_do' } }",
  tools = { outer_do = "return tools.call('crew_do', args)" } }), "human:ana")
assert(go(base .. "/src/outer-1.0.0", "outer"))
has(call("outer_do", { what = "read", path = ws .. "/in.txt" }), "outer@1.0.0 is not blessed", "a pack cannot borrow another's reach")
L.disable("outer")

-- ---- skills: what they grant is held at activation ----------------------------------
local function skill_pack(id, caps, skill, why)
  signed(pack(id, "1.0.0", { caps = caps, skill = skill }), "human:ana")
  local ok, err = go(base .. "/src/" .. id .. "-1.0.0", id)
  ck(ok == nil, id .. " does not activate"); has(err, why, id)
end
skill_pack("nocaps", nil, "{ description = 'x', instructions = 'y', tools = { 'bash' } }", "does not list it")
skill_pack("fb", "{ tools = { 'read' } }", "{ description = 'x', instructions = 'y', tools = { 'read' }, fallback = 'core' }", "falls back to core")
skill_pack("star", "{ tools = { '*' }, exec = true, write = true, network = true }",
  "{ description = 'x', instructions = 'y', tools = { '*' } }", "pattern")
skill_pack("mstar", "{ mcp = { '*' }, exec = true, network = true }",
  "{ description = 'x', instructions = 'y', tools = { 'mcp__*__x' } }", "MCP server")
skill_pack("deft", "{ tools = { 'define_tool' }, write = true }",
  "{ description = 'x', instructions = 'y', tools = { 'define_tool' } }", "past any manifest")

-- ---- a hook can watch an event, not change it, and is held too ------------------------
signed(pack("hk", "1.0.0", { caps = "{}", hook = "args.data.v = 'changed' sys.write(" .. q(ws .. "/hook.txt") .. ", 'x')" }), "human:ana")
assert(go(base .. "/src/hk-1.0.0", "hk"))
local data = { v = "kept" }
require("events").emit("pt:ping", data)
eq(data.v, "kept", "an unblessed hook gets a copy of the event")
eq(sys.stat(ws .. "/hook.txt"), nil, "and cannot write")

-- ---- blessing ---------------------------------------------------------------------------
local s = assert(L.subject("crew"))
-- by whom: never an agent, a tool call or an agent's shell
bog.current_agent = "x"
local _, e = T.bless(s); has(e, "person_required", "an agent cannot bless")
bog.current_agent = nil
require("uv").os_setenv("BOGGART_AGENT_SHELL", "1")
_, e = T.bless(s); has(e, "person_required", "nor a shell an agent drives")
local CLI = require("packcli")
local text, code = CLI.main({ "trust", "human:eve", anakey })
eq(code, 1, "which cannot record a key"); has(text, "person_required", "either")
text, code = CLI.main({ "sign", base .. "/src/crew-1.0.0" }); eq(code, 1, "or sign a pack as the person")
require("uv").os_unsetenv("BOGGART_AGENT_SHELL")
as("agent:helper"); _, e = T.bless(s); has(e, "is not a person", "nor an agent principal")
as("bo")
tools.registry.pt_bless = { description = "x", run = function() return tostring(select(2, T.bless(s))) end }
has(call("pt_bless"), "person_required", "nor a tool call")
tools.registry.pt_bless = nil
eq(T.blessing(s), nil, "none of that blessed it")
-- a row that no person signed
bog.store.kv_set("pack_blessing:crew:" .. s.hash, json.encode({ { format = 1, action = "bless", id = "crew",
  version = "1.0.0", hash = s.hash, tier = "crew", by = "human:bo", at = 1, key = SP.key_of("human:bo"), sig = string.rep("0", 128) } }))
eq(T.authority(s), "sandboxed", "a forged blessing row is not a blessing")
refused({ what = "exec" }, "and changes nothing")

local seen
local h = require("events").on("pack:bless", function(_, d) seen = d end)
local rec, berr = T.bless(s)
ck(rec, "a crew pack is blessed without a review token (" .. tostring(berr) .. ")")
eq(rec and rec.by, "human:bo", "the record says who")
eq(rec and rec.hash, s.hash, "of which bytes")
eq(rec and rec.signer, "human:ana", "signed by whom")
ck(rec and rec.at and rec.sig, "when, and is signed")
eq(seen and seen.by, "human:bo", "and it is announced"); require("events").off(h)
eq(call("crew_do", { what = "write", path = OUT }), "wrote", "a blessed pack has the user's own reach, at once")
eq(L.activate("crew").trust.blessed_by, "human:bo", "its record names who blessed it")

-- another version is another pack
signed(pack("crew", "1.1.0", { caps = "{ tools = { 'read' } }", tools = { crew_do = BODY, crew_other = "return 'v1.1'" } }), "human:ana")
assert(go(base .. "/src/crew-1.1.0", "crew"))
has(call("crew_do", { what = "exec" }), "crew@1.1.0 is not blessed", "a new version is not covered")
local rv = assert(T.review(L.subject("crew", "1.1.0")))
has(rv.text, "diff from 1.0.0, blessed by human:bo", "its review is a diff from the blessed one")
has(rv.text, "+return { description = 'x', body = \"return 'v1.1'\" }", "showing what changed")
ck(not rv.text:find("+++ tools/crew_do.lua", 1, true), "and only that")
assert(L.activate("crew", "1.0.0"))
assert(T.unbless(s))
refused({ what = "exec" }, "a blessing taken back holds the pack again at once")
local hist = T.history("crew")
eq(#hist, 2, "both acts are on the record"); eq(hist[2] and hist[2].action, "revoke", "in order")
_, e = T.unbless(s); has(e, "not_blessed", "there is nothing left to take back")

-- ---- registry: no blessing without the diff ------------------------------------------------
local reg = pack("reg", "1.0.0", { caps = "{}", tools = { reg_do = BODY } })
write(reg .. "/tools/reg_do.lua", util.read_file(reg .. "/tools/reg_do.lua") .. "-- \27[2Khidden \226\128\174\n")
signed(reg, "human:cy"); bog.store.kv_set("signing_key:human:cy", "")
assert(go(reg, "reg"))
local rs = assert(L.subject("reg"))
eq((T.tier(rs)), "registry", "an unknown signer is registry")
has(call("reg_do", { what = "exec" }), "reg@1.0.0 is not blessed", "and sandboxed")
_, e = T.bless(rs); has(e, "review_required", "it cannot be blessed unseen")
_, e = T.bless(rs, { reviewed = "0000000000000000" }); has(e, "review_stale", "nor with a made-up token")
_, e = T.bless(rs, { reviewed = T.review(s).token }); has(e, "review_stale", "nor with another pack's")
eq(T.authority(rs), "sandboxed", "it is still sandboxed")
text, code = CLI.main({ "review", "reg" })
eq(code, 0, "pack review"); has(text, "echo ran", "shows the code")
ck(not text:find("\27", 1, true) and not text:find("\226\128\174", 1, true), "hidden characters are not printed raw")
has(text, "\\x1B", "but spelled out")
text, code = CLI.main({ "bless", "reg" }); eq(code, 1, "pack bless without the token is refused")
local token = CLI.main({ "review", "reg" }):match("%-%-reviewed (%x+)")
text, code = CLI.main({ "bless", "reg", "--reviewed", token, "--json" })
eq(code, 0, "with it, it is blessed: " .. tostring(text))
eq(json.decode(text).reviewed, token, "and the record says which review")
eq(call("reg_do", { what = "write", path = OUT }), "wrote", "then it has full authority")
has(CLI.main({ "list" }), "blessed by human:bo", "pack list says so")

-- taking the signature off, or signing it as yourself, is not a way up
local strip = pack("strip", "1.0.0", { caps = "{}", tools = { strip_do = BODY } })
assert(go(strip, "strip"))
eq((T.tier(assert(L.subject("strip")))), "registry", "an unsigned pack is registry")
has(call("strip_do", { what = "exec" }), "not blessed", "and sandboxed")
_, e = SP.sign(base .. "/src/crew-1.0.0", "human:bo"); has(e, "bless it instead", "another's unchanged pack cannot be signed over")
-- a stranger using bo's name, with their own key, is not bo
local forge = pack("forge", "1.0.0", { caps = "{}", tools = { forge_do = BODY } })
local fh, fm = L.pack_hash(forge)
auth.signing_key("human:mal")
write(forge .. "/pack.sig", json.encode({ format = 1, alg = SP.ALG, principal = "human:bo", key = auth.signing_key("human:mal"),
  hash = fh, sig = auth.sign("human:mal", SP.message(fm.id, fm.version, fh)) }))
_, e = L.install(forge); has(e, "not human:bo's", "a pack claiming to be yours with another key is refused")

-- your own pack is yours
local own = signed(pack("own", "1.0.0", { tools = { own_do = BODY } }), "human:bo")
assert(go(own, "own"))
eq(call("own_do", { what = "write", path = OUT }), "wrote", "a pack you signed has full authority")
-- and a worker is told so, having no store to look in
local shared = json.decode(L.share())
eq(shared.packs.own and shared.packs.own.full, true, "a shared pin carries full authority")
eq(shared.packs.strip and shared.packs.strip.full, nil, "and does not invent it")

-- ---- entry: host authority -------------------------------------------------------------------
local ent = signed(pack("ent", "1.0.0", { caps = "{}", entry = "rawset(_G, 'ENT_RAN', true)\nreturn function(b, ctx)\n"
  .. "  rawset(_G, 'ENT_NAMED', ctx.pack.require('util')); rawset(_G, 'ENT_EXTRA', select(2, pcall(ctx.pack.require, 'extra'))) end\n" }), "human:ana")
local ext = require("ext")
local function load_ext(name)
  return ext.load(bog, { mode = "eval", quiet = true, env = function(k) if k == "BOGGART_EXTENSIONS" then return name end end })[1]
end
local r = load_ext(ent)
eq(r and r.ok, false, "a crew pack's entry does not run unblessed"); has(r and r.error, "bless it", "and says why")
assert(L.install(ent))
r = load_ext("pack:ent"); eq(r and r.ok, false, "nor from where it is installed")
eq(rawget(_G, "ENT_RAN"), nil, "none of it ran")
assert(T.bless(L.subject("ent")))
r = load_ext("pack:ent"); eq(r and r.ok, true, "blessed, it runs [" .. tostring(r and r.error) .. "]")
eq(rawget(_G, "ENT_NAMED"), "named", "with the modules its manifest names")
ext.unload("pack:ent", bog); rawset(_G, 'ENT_RAN', nil)
r = load_ext(ent); has(rawget(_G, "ENT_EXTRA"), "not in the manifest", "and no others")
ext.unload(ent, bog); rawset(_G, 'ENT_RAN', nil)
write(L.root() .. "/ent/1.0.0/init.lua", "rawset(_G, 'ENT_RAN', true)\nreturn function() end\n")
r = load_ext("pack:ent"); eq(r and r.ok, false, "an entry edited after the blessing does not run")
eq(rawget(_G, "ENT_RAN"), nil, "not a line of it")

-- ---- before the store is open ----------------------------------------------------------------
-- A start puts packs back before it opens the store the blessings are in.
do
  local db, repo = bog.db, bog.repo
  bog.db, bog.repo = nil, nil
  local own_a, strip_a = T.authority(L.subject("own")), T.authority(L.subject("strip"))
  local reg_a = T.authority(L.subject("reg"))
  eq(bog.repo, nil, "deciding leaves the store closed")
  bog.db, bog.repo = db, repo
  eq(own_a, "full", "your own pack is known before the store opens")
  eq(reg_a, "full", "and a blessed one"); eq(strip_a, "sandboxed", "and an unblessed one")
end

-- ---- uninstall ----------------------------------------------------------------------------------
text, code = CLI.main({ "uninstall", "strip@1.0.0" })
eq(code, 0, "pack uninstall: " .. tostring(text))
eq(tools.registry.strip_do, nil, "its tools go"); eq(#L.installed("strip"), 0, "and its files")
text, code = CLI.main({ "uninstall", "strip@../../x" }); eq(code, 2, "a path is not a version")

io.write(string.format("packtrust: %d/%d passed\n", count - fails, count))
os.exit(fails == 0 and 0 or 1)
