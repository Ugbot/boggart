-- auth_sealed.lua -- the sealed credential store (BBONE-148, src/lauth.c).
--
-- Before: every API key and named secret sat in the auth file in the clear,
-- so any copy of the file (a backup, a dotfiles commit, a model reading it)
-- carried live keys. Now values are AES-256-GCM sealed under a master key kept
-- outside the file, each bound to its record name; a legacy file migrates
-- without losing a value, the migration reverses, and a lost key or a tampered
-- value fails closed. The test runs in its own HOME (CMake sets one per
-- suite), so the key file it makes is its own; the Keychain is never touched.
local passed, failed = 0, 0
local function ok(c, n) if c then passed = passed + 1 else failed = failed + 1; io.write("FAIL: ", n, "\n") end end

if not auth.storage then
  io.write("FAIL: auth.storage is missing -- no sealed store\n")
  os.exit(1)
end
local st0 = auth.storage()
if not st0.crypto then
  io.write("SKIP: this build has no AES-GCM (Windows); the store stays plaintext\n")
  os.exit(0)
end

local path = auth.path()
local keypath = path .. ".key"
local function read(p) local f = io.open(p, "rb"); local s = f and f:read("a") or nil; if f then f:close() end; return s end
local function write(p, s) local f = assert(io.open(p, "wb")); f:write(s); f:close() end

local ANT = "sk-ant-sealed-test-0123456789abcdefghijklmnopqrstuv"
local DS  = "sk-deepseek-sealed-test-abcdefghijklmnopqrstuvwxyz"
local GH  = "ghp_sealedtest0123456789ABCDEFGHIJKLMNOP"

-- start from nothing: no file, no key
auth.clear()
os.remove(path); os.remove(keypath)

-- 1. a legacy plaintext file, as every earlier build wrote it
local legacy = "key.anthropic=" .. ANT .. "\nkey.deepseek=" .. DS .. "\nsecret.GH_TOKEN=" .. GH
  .. "\nbase_url=https://api.anthropic.com\nmodel=some-model\n"
write(path, legacy)
local st = auth.storage()
ok(st.format == "legacy", "a file with no store line is legacy -- got " .. tostring(st.format))
ok(st.plaintext_records == 3, "three plaintext secrets counted -- got " .. tostring(st.plaintext_records))
local m_ant, m_ds = auth.masked("anthropic"), auth.masked("deepseek")
ok(m_ant ~= "(unset)" and m_ds ~= "(unset)", "legacy values are readable before migration")

-- 2. migrate: nothing secret left in the file, nothing lost
local r, how = auth.migrate()
ok(r == true and how == "migrated", "auth.migrate() seals a legacy file -- got " .. tostring(how))
local s = read(path) or ""
ok(not s:find(ANT, 1, true) and not s:find(DS, 1, true) and not s:find(GH, 1, true),
  "no secret value is left in the file in the clear")
ok(not s:find("sealed-test", 1, true) and not s:find("sealedtest", 1, true), "not even a fragment")
ok(s:find("store=encrypted", 1, true) and s:find("key.anthropic=enc1:", 1, true)
  and s:find("secret.GH_TOKEN=enc1:", 1, true), "the records are sealed under their names")
ok(s:find("model=some-model", 1, true) and s:find("base_url=https://api.anthropic.com", 1, true),
  "configuration stays readable")
local kind, _, _, mode = sys.stat(keypath)
ok(kind == "file", "the master key is outside the store, in " .. keypath)
ok(mode == tonumber("600", 8), "the key file is 0600 -- got " .. string.format("%o", mode or 0))
ok(not s:find(read(keypath):sub(1, 64), 1, true), "the key is not in the credential file")
st = auth.storage()
ok(st.format == "encrypted" and st.keystore == "file" and not st.locked, "storage reports a sealed, open store")
ok(st.sealed_records == 3 and st.plaintext_records == 0, "three sealed, none plaintext")
ok(auth.masked("anthropic") == m_ant and auth.masked("deepseek") == m_ds, "the same keys come back out")
ok(auth.has_secret("GH_TOKEN"), "the named secret survives")
r, how = auth.migrate()
ok(r == true and how == "unchanged", "migrating again is a no-op")
local sealed_file = read(path)

-- 3. another process appending the old way: kept, then sealed by the next write
local f = assert(io.open(path, "ab")); f:write("key.openai=sk-openai-sealed-test-abcdefghijklmnop\n"); f:close()
ok(auth.masked("openai") ~= "(unset)", "a plaintext key appended to a sealed file is used")
ok(auth.set("model", "other-model"), "an unrelated write")
s = read(path)
ok(not s:find("sk-openai-sealed-test", 1, true) and s:find("key.openai=enc1:", 1, true),
  "and the appended key is sealed by it")
ok(auth.masked("openai") ~= "(unset)", "and still opens")

-- 4. the reverse migration: lossless, byte for byte the same values
r, how = auth.migrate("plaintext")
ok(r == true and how == "migrated", "auth.migrate('plaintext') -- got " .. tostring(how))
s = read(path)
ok(s:find("store=plaintext", 1, true), "the choice is recorded")
ok(s:find("key.anthropic=" .. ANT .. "\n", 1, true) and s:find("key.deepseek=" .. DS .. "\n", 1, true)
  and s:find("secret.GH_TOKEN=" .. GH .. "\n", 1, true), "every value comes back exactly")
ok(auth.set("model", "third-model"), "a write on a plaintext-by-choice store")
ok((read(path) or ""):find("key.anthropic=" .. ANT, 1, true), "stays plaintext: the choice is not undone")
ok(auth.migrate() and auth.storage().format == "plaintext", "start-up migration leaves a chosen plaintext store alone")
-- and forward again
ok(auth.migrate("encrypted"), "auth.migrate('encrypted') re-seals")
ok(not (read(path) or ""):find(ANT, 1, true), "sealed again")
ok(auth.masked("anthropic") == m_ant, "still the same key")

-- 5. a value moved to another record does not open: the ciphertext is bound to its record id
sealed_file = read(path)
local ant_ct = sealed_file:match("key%.anthropic=(enc1:[^\n]+)")
local ds_ct = sealed_file:match("key%.deepseek=(enc1:[^\n]+)")
local swapped = sealed_file:gsub("key%.anthropic=enc1:[^\n]+", "key.anthropic=" .. ds_ct, 1)
write(path, swapped)
st = auth.storage()
ok(st.locked, "a sealed value under the wrong record locks the store")
ok(st.reason and st.reason:find("key.anthropic", 1, true), "and says which -- got " .. tostring(st.reason))
ok(auth.masked("anthropic") == "(unset)" and auth.masked("deepseek") == "(unset)" and not auth.has_secret("GH_TOKEN"),
  "fail closed: no secret from a half-trusted file is used")
local okset, err = auth.set("api_key", "sk-new-key-0000000000000000", "anthropic")
ok(okset == nil and tostring(err):find("locked", 1, true), "writes are refused while locked -- got " .. tostring(err))
ok(read(path) == swapped, "and the file is untouched")
ok(auth.migrate("plaintext") == nil, "a locked store cannot be migrated either")
write(path, sealed_file)
ok(not auth.storage().locked and auth.masked("anthropic") == m_ant, "restoring the file unlocks it")

-- 6. a flipped ciphertext byte fails closed too
local b64 = ant_ct:sub(6)
local c = b64:sub(10, 10)
local flipped = b64:sub(1, 9) .. (c == "A" and "B" or "A") .. b64:sub(11)
write(path, (sealed_file:gsub("key%.anthropic=enc1:[^\n]+", "key.anthropic=enc1:" .. flipped, 1)))
ok(auth.storage().locked and auth.masked("anthropic") == "(unset)", "an edited ciphertext locks the store")
write(path, sealed_file)

-- 7. a lost key fails closed; it is never silently replaced
-- (the values already open in memory stay usable to a running process; what
-- matters is the next read of the file, so each case rewrites it unchanged)
local function reread() write(path, read(path)) end
local key = read(keypath)
os.remove(keypath)
reread()
st = auth.storage()
ok(st.locked and tostring(st.reason):find("missing", 1, true), "no key file: locked -- got " .. tostring(st.reason))
ok(auth.masked("anthropic") == "(unset)", "nothing sealed is used")
ok(auth.set_secret("X", "y") == nil, "a secret write is refused")
ok(sys.stat(keypath) == nil, "and no new key was made over the sealed values")
ok(read(path) == sealed_file, "the file is untouched")
write(keypath, key)
ok(not auth.storage().locked and auth.masked("anthropic") == m_ant, "putting the key back unlocks without a restart")

-- 8. the wrong key (another machine's) fails closed
write(keypath, string.rep("ab", 32) .. "\n")
reread()
ok(auth.storage().locked, "a different key locks the store")
write(keypath, key)

-- 9. a full clear is the way out of a lost key, and only that
os.remove(keypath)
reread()
ok(auth.storage().locked, "locked again")
ok(auth.clear() == true, "auth.clear() resets a locked store")
ok(not auth.storage().locked, "unlocked")
ok(auth.set("api_key", ANT, "anthropic"), "and takes a new key")
ok(sys.stat(keypath) == "file", "under a new master key")
ok(not (read(path) or ""):find(ANT, 1, true) and auth.masked("anthropic") == m_ant, "sealed and readable")

-- 10. approval_id: changes when the secret behind a ${NAME} is replaced, and
-- with nothing else a save does; not a digest anybody could try values against
if ok(type(auth.approval_id) == "function", "auth.approval_id is there") or auth.approval_id then
  local text = "env: TOKEN=${APPR_TOKEN}"
  local absent = auth.approval_id(text)
  ok(auth.set_secret("APPR_TOKEN", "1234"), "a short secret")
  local one = auth.approval_id(text)
  ok(type(one) == "string" and #one == 64 and one ~= absent, "a secret set where there was none is another id")
  ok(auth.approval_id(text) == one, "the same twice is the same id")
  ok(auth.set("model", "third-model") and auth.set_secret("OTHER", "x"), "unrelated writes")
  ok(auth.approval_id(text) == one, "...leave the id as it is")
  ok(auth.set_secret("APPR_TOKEN", "1234") and auth.approval_id(text) == one, "...and so does the same value again")
  ok(auth.approval_id("env: TOKEN=x") ~= auth.approval_id("env: TOKEN=y"), "another text is another id")
  ok(auth.set_secret("APPR_TOKEN", "5678"), "the secret is replaced")
  local two = auth.approval_id(text)
  ok(two ~= one, "...and the id with it")
  ok(auth.set_secret("APPR_TOKEN", "1234") and auth.approval_id(text) ~= one, "...also when an old value comes back")
  local file = read(path)
  ok(not file:find(two, 1, true) and not file:find("5678", 1, true), "neither is kept in the file")
  one = auth.approval_id(text)
  write(path, (file:gsub("\n$", "") .. "\n"))
  ok(auth.approval_id(text) == one, "read again from the file, as after a restart, it is the same")
  local k = read(keypath)
  write(keypath, string.rep("cd", 32) .. "\n")
  reread()
  local other = auth.approval_id(text)
  ok(type(other) == "string" and other ~= one, "without the store's key an id matches none made with it")
  write(keypath, k)
  reread()
  ok(auth.approval_id(text) == one, "...and with it back it does")
  local sha = require("hash_c").sha256
  for pin = 0, 9999 do
    if sha(text:gsub("%${APPR_TOKEN}", string.format("%04d", pin))) == one then ok(false, "guessed by its digest") end
  end
  ok(sha(text) ~= auth.approval_id(text), "it is keyed: not the digest of what went in")
end

auth.clear()
io.write(string.format("auth_sealed: %d passed, %d failed\n", passed, failed))
if failed > 0 then os.exit(1) end
