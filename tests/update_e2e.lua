-- update_e2e.lua -- `boggart update` / `--check` / `--rollback` / `uninstall`
-- end to end against a file:// feed (lua/update.lua, BMUX-173).
--
-- Each "release" is a tarball in release.yml's shape whose boggart is a
-- wrapper: it reports its own version and schema to --version --json and runs
-- the real binary for everything else, so the preflight really opens a copy
-- of the store. Everything lives in one temp root: prefix, PATH links,
-- BOGGART_HOME and HOME (so the trash is there too).
local passed, failed = 0, 0
local function ok(c, n) if c then passed = passed + 1 else failed = failed + 1; io.write("FAIL: ", n, "\n") end end
local json = require("json")

local real = assert(os.getenv("BOGGART_TEST_BIN"), "BOGGART_TEST_BIN not set")
local root = sys.tmpdir() .. "/update-e2e-" .. tostring(sys.pid())
sys.rmtree(root)
local home, prefix, bindir, data, feeddir =
  root .. "/home", root .. "/opt", root .. "/bin", root .. "/data", root .. "/feed"
for _, d in ipairs({ home, data, feeddir }) do sys.mkdir_p(d) end

local function q(s) return "'" .. tostring(s):gsub("'", "'\\''") .. "'" end
local function sh(cmd) local r = sys.exec(cmd, 300); return r.code, r.out or "" end
local function write(p, s) local f = assert(io.open(p, "wb")); f:write(s); f:close() end
local function read(p) local f = io.open(p, "rb"); if not f then return nil end; local s = f:read("a"); f:close(); return s end
-- XDG_DATA_HOME is dropped so the XDG trash lands under this HOME, not the caller's
-- (a CI gate sets XDG_* to its own home).
local ENV = "env -u XDG_DATA_HOME HOME=" .. q(home) .. " BOGGART_HOME=" .. q(data) .. " BOGGART_PREFIX=" .. q(prefix) ..
  " BOGGART_BIN_DIR=" .. q(bindir) .. " BOGGART_APP_DIR=" .. q(home .. "/Applications") .. " "
local function boggart(args) return sh(ENV .. q(real) .. " " .. args .. " 2>&1") end

-- A store at schema 2, as a user's would be.
write(root .. "/noop.lua", "")
sh(ENV .. q(real) .. " --eval " .. q(root .. "/noop.lua"))
ok(sys.stat(data .. "/boggart.db") == "file", "the user's store exists")

local plat = (function()
  local _, s = sh("uname -s"); local _, m = sh("uname -m")
  s, m = s:gsub("%s+", ""):lower(), m:gsub("%s+", ""):lower()
  return ((s == "darwin") and "macos" or s) .. "-" .. ((m == "aarch64") and "arm64" or m)
end)()

local function make_release(version, schema)
  local name = "boggart-v" .. version .. "-" .. plat
  local dir = root .. "/build/" .. name
  sys.mkdir_p(dir)
  write(dir .. "/boggart", "#!/bin/sh\n" ..
    "for a in \"$@\"; do case \"$a\" in --version|-V)\n" ..
    "  echo '{\"version\":\"" .. version .. "\",\"schema_version\":" .. schema .. "}'; exit 0;; esac; done\n" ..
    "exec " .. q(real) .. " \"$@\"\n")
  sys.chmod(dir .. "/boggart", tonumber("755", 8))
  write(dir .. "/LICENSE", "BSL\n")
  local tgz = feeddir .. "/" .. name .. ".tar.gz"
  sh("tar -czf " .. q(tgz) .. " -C " .. q(root .. "/build") .. " " .. q(name))
  return { version = version, schema = schema, file = tgz, name = name .. ".tar.gz",
    sha = require("hash_c").sha256(read(tgz)) }
end

local A = make_release("0.9.0+aaaaaaa", 2)
local B = make_release("0.9.1+bbbbbbb", 3)

-- Signing: a throwaway key, the way a release key would sign.
local have_ssh = sh("command -v ssh-keygen") == 0
local signers = root .. "/allowed_signers"
local function sign(rel, key)
  sh("ssh-keygen -Y sign -q -f " .. q(key) .. " -n boggart-release " .. q(rel.file))
  return rel.name .. ".sig"
end
local key, otherkey = root .. "/key", root .. "/otherkey"
if have_ssh then
  sh("ssh-keygen -q -t ed25519 -N '' -C release -f " .. q(key))
  sh("ssh-keygen -q -t ed25519 -N '' -C other -f " .. q(otherkey))
  write(signers, "release@boggart " .. read(key .. ".pub"))
  A.sig = sign(A, key); B.sig = sign(B, key)
else
  io.write("SKIP: no ssh-keygen; signatures are not exercised\n")
end
local sigflag = have_ssh and (" --allowed-signers " .. q(signers)) or " --no-signature"

local function feed(path, rels)
  local list = {}
  for _, r in ipairs(rels) do
    list[#list + 1] = { version = r.version, schema_version = r.schema, notes = "notes for " .. r.version,
      artifacts = { { platform = plat, url = r.name, sha256 = r.sha_override or r.sha, sig = r.sig } } }
  end
  write(path, json.encode({ format = 1, channels = { stable = list } }))
  return "file://" .. path
end
local feed1 = feed(feeddir .. "/feed1.json", { A })
local feed2 = feed(feeddir .. "/feed2.json", { B, A })

-- ---- usage ------------------------------------------------------------------
local code, out = boggart("update --bogus")
ok(code == 2, "an unknown flag is a usage error (2) -- got " .. code .. ": " .. out)
code, out = boggart("update --help")
ok(code == 0 and out:find("--rollback", 1, true), "update --help is the verb's own")
code, out = boggart("update --check --feed " .. q(feed1))
ok(code == 0 and out:find("update available: (not installed) -> 0.9.0+aaaaaaa", 1, true),
  "--check before an install says what would install -- got " .. out)

-- ---- an unsigned install is refused unless asked for --------------------------
if have_ssh then
  code, out = boggart("update --feed " .. q(feed1))
  ok(code == 1 and out:find("allowed_signers", 1, true), "no signers configured: refused -- got " .. out)
  ok(sys.lstat(prefix .. "/current") == nil, "and nothing is installed")
end

-- ---- install ----------------------------------------------------------------
code, out = boggart("update --feed " .. q(feed1) .. sigflag)
ok(code == 0 and out:find("installed 0.9.0+aaaaaaa", 1, true), "fresh install -- got " .. out)
ok(sys.lstat(prefix .. "/current") == "link", "current is a link")
code, out = sh(q(bindir .. "/boggart") .. " --version --json")
ok(out:find("0.9.0+aaaaaaa", 1, true), "the PATH link runs the installed release -- got " .. out)
ok(sys.stat(prefix .. "/releases/0.9.0+aaaaaaa/LICENSE") == "file", "the release keeps its licence")

code, out = boggart("update --check --feed " .. q(feed1))
ok(code == 0 and out:find("is the newest", 1, true), "--check: up to date -- got " .. out)
code, out = boggart("update --check --json --feed " .. q(feed2))
local okj, chk = pcall(json.decode, out)
ok(okj and chk.available == true and chk.current == A.version and chk.latest == B.version
  and chk.schema_version == 3, "--check --json: B is available -- got " .. out)

-- ---- tampered and wrongly signed releases are refused -------------------------
local bad = { version = B.version, schema = 3, name = B.name, sha = B.sha, sig = B.sig,
  sha_override = string.rep("0", 64) }
code, out = boggart("update --feed " .. q(feed(feeddir .. "/bad-sum.json", { bad })) .. sigflag)
ok(code == 1 and out:find("checksum mismatch", 1, true), "a wrong checksum is refused -- got " .. out)
code, out = sh(q(bindir .. "/boggart") .. " --version --json")
ok(out:find("0.9.0+aaaaaaa", 1, true), "current is unchanged after the refusal")
if have_ssh then
  -- Signed by a key the signers file does not list.
  local forged = root .. "/forged"; sys.mkdir_p(forged)
  sh("cp " .. q(B.file) .. " " .. q(forged .. "/" .. B.name))
  sh("ssh-keygen -Y sign -q -f " .. q(otherkey) .. " -n boggart-release " .. q(forged .. "/" .. B.name))
  write(forged .. "/feed.json", json.encode({ format = 1, channels = { stable = { {
    version = B.version, schema_version = 3,
    artifacts = { { platform = plat, url = B.name, sha256 = B.sha, sig = B.name .. ".sig" } } } } } }))
  code, out = boggart("update --feed " .. q("file://" .. forged .. "/feed.json") .. sigflag)
  ok(code == 1 and out:find("signature check failed", 1, true), "a foreign signature is refused -- got " .. out)
  -- Right key, but the tarball changed after signing (and the feed's sum with it).
  local t = forged .. "/" .. B.name
  local f = assert(io.open(t, "ab")); f:write("tamper"); f:close()
  write(forged .. "/feed.json", json.encode({ format = 1, channels = { stable = { {
    version = B.version, schema_version = 3, artifacts = { { platform = plat, url = B.name,
      sha256 = require("hash_c").sha256(read(t)), sig = feeddir .. "/" .. B.sig } } } } } }))
  code, out = boggart("update --feed " .. q("file://" .. forged .. "/feed.json") .. sigflag)
  ok(code == 1 and out:find("signature check failed", 1, true), "a tampered, re-summed tarball is refused -- got " .. out)
  code, out = sh(q(bindir .. "/boggart") .. " --version --json")
  ok(out:find("0.9.0+aaaaaaa", 1, true), "current is still A")
end

-- ---- update across a schema bump: a snapshot first ----------------------------
code, out = boggart("update --feed " .. q(feed2) .. sigflag)
ok(code == 0 and out:find("updated 0.9.0+aaaaaaa -> 0.9.1+bbbbbbb", 1, true), "update to B -- got " .. out)
local snap = out:match("store snapshot: (%S+)")
ok(snap and sys.stat(snap) == "file", "the store was snapshotted before the schema bump -- got " .. tostring(snap))
code, out = sh(q(bindir .. "/boggart") .. " --version --json")
ok(out:find("0.9.1+bbbbbbb", 1, true), "the new suffix is what runs")
-- A process started from A keeps a working binary: A's release is untouched.
code, out = sh(q(prefix .. "/releases/0.9.0+aaaaaaa/bin/boggart") .. " --version --json")
ok(out:find("0.9.0+aaaaaaa", 1, true), "the old release is still in place for running processes")
code, out = boggart("update --list")
ok(out:find("* 0.9.1+bbbbbbb", 1, true) and out:find("  0.9.0+aaaaaaa", 1, true), "--list marks current -- got " .. out)

-- B "migrates" the store, which A cannot read.
local conn = assert(db.open(data .. "/boggart.db"))
conn:run("INSERT OR REPLACE INTO meta(key,value) VALUES('schema_version','3')")
conn:run("INSERT OR REPLACE INTO meta(key,value) VALUES('written_by_b','yes')")
conn:close()

-- ---- rollback: offers the snapshot, then restores it ---------------------------
code, out = boggart("update --rollback")
ok(code == 1 and out:find("--restore-snapshot", 1, true) and out:find(snap, 1, true),
  "rollback past the schema bump names the snapshot -- got " .. out)
code, out = sh(q(bindir .. "/boggart") .. " --version --json")
ok(out:find("0.9.1+bbbbbbb", 1, true), "and changes nothing")
code, out = boggart("update --rollback --restore-snapshot")
ok(code == 0 and out:find("rolled back 0.9.1+bbbbbbb -> 0.9.0+aaaaaaa", 1, true), "rollback with the snapshot -- got " .. out)
code, out = sh(q(bindir .. "/boggart") .. " --version --json")
ok(out:find("0.9.0+aaaaaaa", 1, true), "A runs again")
conn = assert(db.open(data .. "/boggart.db"))
ok(require("store").schema_version(conn) == 2, "the store is back at schema 2")
conn:close()
local moved = (sys.glob(data .. "/backups/boggart.db.0.9.1+bbbbbbb.rolled-back.*") or {})[1]
ok(moved ~= nil, "the store written by B is kept in backups, not lost")
if moved then
  conn = assert(db.open(moved))
  local rows = conn:query("SELECT value FROM meta WHERE key='written_by_b'")
  ok(rows[1] and rows[1].value == "yes", "with what B wrote")
  conn:close()
end

-- ---- uninstall --------------------------------------------------------------
code, out = boggart("uninstall --purge")
ok(code == 2 and out:find("--purge --yes", 1, true), "--purge asks for --yes -- got " .. out)
code, out = boggart("uninstall")
ok(code == 0, "uninstall -- got " .. out)
ok(sys.lstat(bindir .. "/boggart") == nil, "the PATH link is gone")
ok(sys.lstat(prefix) == nil, "the prefix is gone")
ok(#(sys.glob(home .. "/.local/share/Trash/files/opt.*") or {}) + #(sys.glob(home .. "/.Trash/opt.*") or {}) == 1,
  "moved to the trash, not deleted")
ok(sys.stat(data .. "/boggart.db") == "file", "BOGGART_HOME is kept")

sys.rmtree(root)
io.write(string.format("update_e2e: %d passed, %d failed\n", passed, failed))
if failed > 0 then os.exit(1) end
