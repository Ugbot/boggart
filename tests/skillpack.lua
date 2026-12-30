-- skillpack.lua -- skill packs exported from the skills table, signed per
-- principal, with a capability manifest held at activation (BTEAM-18;
-- lua/skillpack.lua, lua/extensions/loader.lua, src/lauth.c).
--
-- ana exports a skill as a pack, signed with her key; it installs with her
-- signature on its record and activates. A pack whose files or capability
-- manifest changed after signing, or that claims ana with someone else's key,
-- is refused before anything is written. A pack whose skill names a tool its
-- capabilities do not list is refused at activation.
local fails, count = 0, 0
local function ck(c, msg) count = count + 1; if not c then fails = fails + 1; io.write("  FAIL: ", msg, "\n") end; return c end
local function eq(a, b, msg) return ck(a == b, string.format("%s (got %s, want %s)", msg, tostring(a), tostring(b))) end

local base = os.tmpname() .. "_boggart_skillpack"
bog.userdir = base .. "/home"
sys.mkdir_p(bog.userdir)
if bog.db then bog.db:close() end
bog.db = nil
bog.store.open()

local SP = require("skillpack")
local L = require("extensions.loader")
local S = require("skills")
local P = require("principals")
local util = require("util")

if not SP.available() then
  io.write("SKIP: this build has no ECDSA (Windows); packs are not signed here\n")
  os.exit(0)
end

local function as(principal) bog.store.kv_set(P.SETTING, principal) end
local function read(p) return util.read_file(p) end
local function write(p, s) assert(util.write_file(p, s)) end
local function copy_dir(from, to)
  sys.mkdir_p(to)
  for _, name in ipairs(sys.listdir(from) or {}) do
    local a, b = from .. "/" .. name, to .. "/" .. name
    if sys.stat(a) == "dir" then copy_dir(a, b) else write(b, read(a)) end
  end
end

-- ---- the signing primitive ---------------------------------------------------------
as("ana")
local key = SP.my_key()
ck(type(key) == "string" and #key == 130 and key:match("^04"), "ana has a P-256 public key")
eq(SP.my_key(), key, "the same key next time")
eq(SP.key_of("human:ana"), key, "recorded as ana's")
local sig = auth.sign("human:ana", "msg")
ck(auth.verify(key, "msg", sig), "a signature verifies with the key")
ck(not auth.verify(key, "msg2", sig), "and not over other bytes")
local file = read(auth.path()) or ""
ck(file:find("skey.human:ana=", 1, true), "the private key is a sealed record in the credential store")
ck(not file:find(sig:sub(1, 16), 1, true), "nothing signed is kept")

-- ---- export ------------------------------------------------------------------------
assert(S.save("triage", {
  description = "Triage a failing build",
  instructions = "Read the log, find the first error, say which file.",
  tools = { "read", "grep", "shout" },
  provides = { shout = { description = "upper-case", body = "return string.upper(tostring(args.text or ''))" } },
}, nil, "db"))
local out, err = SP.export("triage", { dir = base .. "/out/triage" })
ck(out ~= nil, "export the skill as a pack (" .. tostring(err) .. ")")
local dir = out and out.dir
local m = out and out.manifest or {}
eq(m.id, "triage", "the pack is named for the skill")
eq(m.skills and m.skills.triage, "skills/triage.lua", "it carries the skill file")
eq(m.tools and m.tools.shout, "tools/shout.lua", "and the tool the skill provides, as a pack tool")
eq(table.concat(m.capabilities.tools, ","), "grep,read", "capabilities list the tools it reaches")
eq(m.capabilities.exec, false, "no exec")
eq(m.capabilities.write, false, "no write")
ck(read(dir .. "/pack.sig"), "pack.sig is written")
local v, verr = SP.verify(dir)
ck(v ~= nil, "the signature verifies (" .. tostring(verr) .. ")")
eq(v and v.principal, "human:ana", "signed by ana")
eq(v and v.trusted, true, "with ana's recorded key")
ck(SP.export("no_such_skill") == nil, "exporting a skill that does not exist fails")

-- ---- install and activate ----------------------------------------------------------
local rec, ierr = L.install(dir)
ck(rec ~= nil, "a signed pack installs (" .. tostring(ierr) .. ")")
eq(rec and rec.signature and rec.signature.principal, "human:ana", "its record names the signer")
eq(rec and rec.capabilities and rec.capabilities.exec, false, "and carries the capability manifest")
ck(read(L.root() .. "/triage/1.0.0/pack.sig"), "the signature is installed with it")
-- The local skill of the same name would clash: activate as a machine that
-- received the pack would, without it.
local local_src = bog.store.kv_get("skill:triage")
bog.store.kv_del("skill:triage")
S._dbcache = {}
local act, aerr = L.activate("triage", "1.0.0")
ck(act ~= nil, "it activates (" .. tostring(aerr) .. ")")
local sk = L.skill("triage")
ck(sk and sk.instructions and sk.instructions:find("first error", 1, true), "the pack's skill is live")
L.disable("triage")
bog.store.kv_set("skill:triage", local_src)

-- ---- tampering ---------------------------------------------------------------------
-- a changed skill file
local t1 = base .. "/out/t1"
copy_dir(dir, t1)
write(t1 .. "/skills/triage.lua", read(t1 .. "/skills/triage.lua"):gsub("first error", "every warning"))
local r1, e1 = L.install(t1)
ck(r1 == nil and tostring(e1):find("signature_invalid", 1, true), "a file changed after signing is refused: " .. tostring(e1))
-- a widened capability manifest
local t2 = base .. "/out/t2"
copy_dir(dir, t2)
write(t2 .. "/pack.lua", read(t2 .. "/pack.lua"):gsub("exec = false", "exec = true"))
local r2, e2 = L.install(t2)
ck(r2 == nil and tostring(e2):find("changed after it was signed", 1, true), "a widened capability manifest is refused: " .. tostring(e2))
-- a bad signature over the right hash
local t3 = base .. "/out/t3"
copy_dir(dir, t3)
local sj = require("json").decode(read(t3 .. "/pack.sig"))
sj.sig = (sj.sig:sub(1, 1) == "0" and "1" or "0") .. sj.sig:sub(2)
write(t3 .. "/pack.sig", require("json").encode(sj))
local r3, e3 = L.install(t3)
ck(r3 == nil and tostring(e3):find("signature_invalid", 1, true), "a forged signature is refused: " .. tostring(e3))

-- bo signs a pack and claims to be ana: refused, ana's key is known
as("bo")
local bokey = SP.my_key()
ck(bokey and bokey ~= key, "bo has his own key")
local t4 = base .. "/out/t4"
copy_dir(dir, t4)
write(t4 .. "/pack.lua", read(t4 .. "/pack.lua"):gsub('version = "1.0.0"', 'version = "1.0.1"'))
local hash4, m4 = L.pack_hash(t4)
local s4 = auth.sign("human:bo", SP.message(m4.id, m4.version, hash4))
write(t4 .. "/pack.sig", require("json").encode({ format = 1, alg = SP.ALG, principal = "human:ana",
  key = bokey, hash = hash4, sig = s4 }))
local r4, e4 = L.install(t4)
ck(r4 == nil and tostring(e4):find("not human:ana's", 1, true), "a pack signed as ana with bo's key is refused: " .. tostring(e4))

-- a signer nobody here has recorded: verifies, not trusted
local t5 = base .. "/out/t5"
copy_dir(dir, t5)
write(t5 .. "/pack.lua", read(t5 .. "/pack.lua"):gsub('version = "1.0.0"', 'version = "1.0.2"'))
local _, named = SP.sign(t5, "human:bo")
ck(tostring(named):find("names human:ana as its signer", 1, true), "a pack that names its signer is signed by nobody else: " .. tostring(named))
write(t5 .. "/pack.lua", (read(t5 .. "/pack.lua"):gsub('signer = "human:ana"', 'signer = "human:bo"')))
assert(SP.sign(t5, "human:bo"))
bog.store.kv_set("signing_key:human:bo", "")
local r5, e5 = L.install(t5)
ck(r5 ~= nil, "a pack by an unknown signer installs (" .. tostring(e5) .. ")")
eq(r5 and r5.signature and r5.signature.trusted, false, "marked untrusted")
ck(SP.trust("human:bo", bokey), "trusting bo's key")
eq(SP.verify(t5).trusted, true, "then it is trusted")

-- an unsigned pack installs with no signature on its record
local t6 = base .. "/out/t6"
local o6 = assert(SP.export("triage", { dir = t6, version = "2.0.0", sign = false }))
ck(read(o6.dir .. "/pack.sig") == nil, "export with sign=false writes no signature")
local r6 = L.install(t6)
ck(r6 and r6.signature == nil, "an unsigned pack has no signature on its record")

-- ---- the capability manifest is held at activation -------------------------------------
local function hand_pack(path, id, caps, tools_line)
  sys.mkdir_p(path .. "/skills")
  write(path .. "/pack.lua", "return { format = 1, id = " .. string.format("%q", id)
    .. ", version = '1.0.0', host = '^1.0', skills = { s = 'skills/s.lua' }, capabilities = " .. caps .. " }\n")
  write(path .. "/skills/s.lua", "return { description = 'x', instructions = 'y', tools = " .. tools_line .. " }\n")
end
hand_pack(base .. "/out/c1", "capover", "{ tools = { 'read' } }", "{ 'read', 'grep' }")
ck(L.install(base .. "/out/c1"), "a pack whose skill exceeds its capabilities installs")
local a1, ae1 = L.activate("capover")
ck(a1 == nil and tostring(ae1):find("capability_exceeded", 1, true) and tostring(ae1):find("grep", 1, true),
  "but does not activate: " .. tostring(ae1))
hand_pack(base .. "/out/c2", "capexec", "{ tools = { 'bash' } }", "{ 'bash' }")
L.install(base .. "/out/c2")
local a2, ae2 = L.activate("capexec")
ck(a2 == nil and tostring(ae2):find("exec = true", 1, true), "a tool that runs programs needs exec: " .. tostring(ae2))
hand_pack(base .. "/out/c3", "capmcp", "{ mcp = { 'gh' }, exec = true, network = true }", "{ 'mcp__gh__issues' }")
L.install(base .. "/out/c3")
local a3, ae3 = L.activate("capmcp")
ck(a3 ~= nil, "an MCP server listed in capabilities.mcp may be named (" .. tostring(ae3) .. ")")
hand_pack(base .. "/out/c4", "capbad", "{ tools = { 'read' }, root = true }", "{ 'read' }")
local r7, e7 = L.install(base .. "/out/c4")
ck(r7 == nil and tostring(e7):find("not a capability", 1, true), "an unknown capability is refused: " .. tostring(e7))

-- ---- the CLI: boggart pack ... (lua/packcli.lua) ------------------------------------------
local CLI = require("packcli")
local okh, help = pcall(function() return require("modes").mode_help("pack") end)
ck(okh and tostring(help):find("export", 1, true), "`boggart pack` is a registered mode: " .. tostring(help))
local text, code = CLI.main({})
eq(code, 2, "no verb is a usage error")
as("ana")
assert(S.save("lint", { description = "Lint", instructions = "Run the linter, report the first issue.",
  tools = { "read" } }, nil, "db"))
text, code = CLI.main({ "export", "lint", "--dir", base .. "/cli/lint", "--pack-version", "0.3.0", "--json" })
eq(code, 0, "pack export: " .. tostring(text))
local ex = select(2, pcall(require("json").decode, text))
eq(type(ex) == "table" and ex.version, "0.3.0", "at the version asked for")
eq(type(ex) == "table" and ex.signature and ex.signature.principal, "human:ana", "signed as ana")
text, code = CLI.main({ "key", "--json" })
local kj = select(2, pcall(require("json").decode, text))
eq(code, 0, "pack key")
eq(type(kj) == "table" and kj.key, key, "prints ana's public key")
-- on bo's machine (here: ana's key forgotten), the pack verifies but is not trusted
bog.store.kv_set("signing_key:human:ana", "")
as("bo")
text, code = CLI.main({ "verify", base .. "/cli/lint", "--json" })
local vj = select(2, pcall(require("json").decode, text))
ck(code == 0 and type(vj) == "table" and vj.principal == "human:ana" and vj.trusted == false,
  "pack verify: signed by ana, key not recorded: " .. tostring(text))
text = CLI.main({ "verify", base .. "/cli/lint" })
ck(tostring(text):find("NOT recorded", 1, true), "and says how to trust it: " .. tostring(text))
text, code = CLI.main({ "trust", "ana", kj.key })
eq(code, 0, "pack trust ana KEY: " .. tostring(text))
text, code = CLI.main({ "trust", "ana", "nonsense" })
eq(code, 1, "a malformed key is refused")
text = CLI.main({ "keys" })
ck(tostring(text):find("human:ana " .. key, 1, true), "pack keys lists ana's: " .. tostring(text))
text, code = CLI.main({ "verify", base .. "/cli/lint", "--json" })
vj = select(2, pcall(require("json").decode, text))
ck(type(vj) == "table" and vj.trusted == true, "now trusted: " .. tostring(text))
text, code = CLI.main({ "install", base .. "/cli/lint" })
ck(code == 0 and tostring(text):find("installed lint@0.3.0", 1, true) and tostring(text):find("signed by human:ana", 1, true),
  "pack install: " .. tostring(text))
text, code = CLI.main({ "list", "--json" })
local lj = select(2, pcall(require("json").decode, text)) or {}
local seen
for _, r in ipairs(type(lj) == "table" and lj or {}) do if r.id == "lint" and r.version == "0.3.0" then seen = r end end
ck(seen and seen.signature and seen.signature.trusted == true, "pack list shows it with its signer: " .. tostring(text))
-- switched on, back a version and off from a shell, as Studio's Library does it
bog.store.kv_del("skill:lint"); S._dbcache = nil   -- the local skill of that name would clash
local function saved() return require("json").decode(read(L.root() .. "/active.json") or "{}") end
text, code = CLI.main({ "activate", "lint" })
ck(code == 0 and tostring(text):find("switched on lint@0.3.0", 1, true) and L.active().lint == "0.3.0", "pack activate: " .. tostring(text))
eq(saved().lint, "0.3.0", "and it is on at the next start")
text = CLI.main({ "list" })
ck(tostring(text):find("lint%s+0%.3%.0%s+active"), "pack list says so: " .. tostring(text))
text, code = CLI.main({ "activate", "lint@9.0.0" })
ck(code == 1 and tostring(text):find("not_installed", 1, true) and L.active().lint == "0.3.0", "a version that is not here changes nothing: " .. tostring(text))
-- another process switched a pack of its own meanwhile: this one's change leaves it
local both = saved(); both.other = "2.0.0"
write(L.root() .. "/active.json", require("json").encode(both))
text, code = CLI.main({ "disable", "lint" })
ck(code == 0 and L.active().lint == nil, "pack disable: " .. tostring(text))
ck(saved().lint == nil and saved().other == "2.0.0", "what another process switched on stays on")
text, code = CLI.main({ "disable", "other" })
ck(code == 0 and saved().other == nil, "one that is only on for the next start can be switched off too: " .. tostring(text))
eq(select(2, CLI.main({ "disable", "lint" })), 1, "one that is off is not switched off again")
local rows = CLI.rows()
for _, r in ipairs(rows) do if r.id == "lint" then
  ck(r.brings.skills == 1 and type(r.capabilities) == "table" and r.description == "Lint", "a row says what the pack brings and asks for")
end end
-- tampered after signing: verify and install both refuse
local tl = base .. "/cli/lint-t"
copy_dir(base .. "/cli/lint", tl)
write(tl .. "/skills/lint.lua", read(tl .. "/skills/lint.lua"):gsub("first issue", "every issue"))
text, code = CLI.main({ "verify", tl })
ck(code == 1 and tostring(text):find("changed after it was signed", 1, true), "pack verify refuses a changed pack: " .. tostring(text))
text, code = CLI.main({ "install", tl })
ck(code == 1 and tostring(text):find("signature_invalid", 1, true), "pack install refuses it: " .. tostring(text))
-- re-signing it as bo makes it bo's, once its manifest stops saying ana
text, code = CLI.main({ "sign", tl })
eq(code, 1, "bo cannot sign a pack that names ana: " .. tostring(text))
write(tl .. "/pack.lua", (read(tl .. "/pack.lua"):gsub('signer = "human:ana"', 'signer = "human:bo"')))
text, code = CLI.main({ "sign", tl })
eq(code, 0, "pack sign: " .. tostring(text))
eq(SP.verify(tl).principal, "human:bo", "now signed by bo")

io.write(string.format("skillpack: %d/%d passed\n", count - fails, count))
os.exit(fails == 0 and 0 or 1)
