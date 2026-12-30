-- release_pack.lua -- the packaging half of releases (BMUX-58): the app
-- bundle (tools/make_app.sh), SHA256SUMS, the update feed and the Homebrew
-- cask (lua/release.lua via tools/release_pack.lua), then `boggart update`
-- installing from exactly that feed, and the opt-in check at launch.
--
-- The archives are shaped as release.yml shapes them; the binaries inside
-- are wrappers that report their own version and run the real boggart.
local passed, failed = 0, 0
local function ok(c, n) if c then passed = passed + 1 else failed = failed + 1; io.write("FAIL: ", n, "\n") end end
local json = require("json")

local real = assert(os.getenv("BOGGART_TEST_BIN"), "BOGGART_TEST_BIN not set")
local src = assert(os.getenv("BOGGART_SOURCE_DIR"), "BOGGART_SOURCE_DIR not set")
local root = sys.tmpdir() .. "/release-pack-" .. tostring(sys.pid())
sys.rmtree(root)
local home, prefix, bindir, appdir, data, dist =
  root .. "/home", root .. "/opt", root .. "/bin", root .. "/Applications", root .. "/data", root .. "/dist"
for _, d in ipairs({ home, data, dist }) do sys.mkdir_p(d) end

local function q(s) return "'" .. tostring(s):gsub("'", "'\\''") .. "'" end
local function sh(cmd) local r = sys.exec(cmd, 300); return r.code, r.out or "" end
local function write(p, s) local f = assert(io.open(p, "wb")); f:write(s); f:close() end
local function read(p) local f = io.open(p, "rb"); if not f then return nil end; local s = f:read("a"); f:close(); return s end
local function has(cmd) return sh("command -v " .. cmd) == 0 end
local ENV = "HOME=" .. q(home) .. " BOGGART_HOME=" .. q(data) .. " BOGGART_PREFIX=" .. q(prefix) ..
  " BOGGART_BIN_DIR=" .. q(bindir) .. " BOGGART_APP_DIR=" .. q(appdir) .. " "

local plat = (function()
  local _, s = sh("uname -s"); local _, m = sh("uname -m")
  s, m = s:gsub("%s+", ""):lower(), m:gsub("%s+", ""):lower()
  return ((s == "darwin") and "macos" or s) .. "-" .. ((m == "aarch64") and "arm64" or m)
end)()

local function wrapper(path, version)
  write(path, "#!/bin/sh\n" ..
    "for a in \"$@\"; do case \"$a\" in --version|-V)\n" ..
    "  echo '{\"version\":\"" .. version .. "\",\"schema_version\":2}'; exit 0;; esac; done\n" ..
    "exec " .. q(real) .. " \"$@\"\n")
  sys.chmod(path, tonumber("755", 8))
end

-- One release as release.yml packages it: per platform an archive with the
-- binaries at the root of one directory, the app bundle in the macOS ones,
-- and <archive>.version.json from the binary's --version --json.
local function build_release(tag, version, outdir)
  sys.mkdir_p(outdir)
  local plats = { "macos-arm64", "macos-x86_64" }
  if not plat:match("^macos") then plats[#plats + 1] = plat end
  for _, p in ipairs(plats) do
    local name = "boggart-" .. tag .. "-" .. p
    local d = root .. "/stage-" .. tag .. "/" .. name
    sys.mkdir_p(d)
    wrapper(d .. "/boggart", version)
    wrapper(d .. "/boggart-studio", version)
    write(d .. "/LICENSE", "BSL\n")
    if p:match("^macos") then
      local code, out = sh(q(src .. "/tools/make_app.sh") .. " " .. q(d .. "/boggart-studio") .. " " .. q(d) .. " " .. q(version) .. " 2>&1")
      ok(code == 0, "make_app.sh -- got " .. out)
    end
    sh("tar -czf " .. q(outdir .. "/" .. name .. ".tar.gz") .. " -C " .. q(root .. "/stage-" .. tag) .. " " .. q(name))
    local _, v = sh(q(d .. "/boggart") .. " --version --json")
    write(outdir .. "/" .. name .. ".tar.gz.version.json", v)
  end
end

-- ---- the app bundle ---------------------------------------------------------
build_release("v0.9.2", "0.9.2+ccccccc", dist)
local app = root .. "/stage-v0.9.2/boggart-v0.9.2-macos-arm64/Boggart Studio.app"
local plist = read(app .. "/Contents/Info.plist") or ""
ok(sys.stat(app .. "/Contents/MacOS/boggart-studio") == "file", "the studio is the bundle's executable")
ok(plist:find("<key>CFBundleShortVersionString</key><string>0.9.2</string>", 1, true),
  "short version is the plain x.y.z")
ok(plist:find("<key>CFBundleVersion</key><string>0.9.2+ccccccc</string>", 1, true), "bundle version names the build")
ok(plist:find("NSMicrophoneUsageDescription", 1, true), "the microphone usage string is there")
-- voice.start{source="system"} uses a Core Audio process tap; without this
-- key macOS never asks, and the tap just hands back silence.
ok(plist:find("NSAudioCaptureUsageDescription", 1, true), "the system-audio usage string is there")
-- bmux://inbox/<id>, the link an inbox notice carries, opens this app
ok(plist:find("<key>CFBundleURLSchemes</key><array><string>bmux</string></array>", 1, true), "the bmux link scheme is registered")
if has("plutil") then
  local code, out = sh("plutil -lint " .. q(app .. "/Contents/Info.plist"))
  ok(code == 0, "Info.plist lints -- got " .. out)
end
if has("codesign") then
  local code, out = sh("codesign -dv " .. q(app) .. " 2>&1")
  ok(code == 0 and out:find("Identifier=dev.boggart.studio", 1, true), "signed with the fixed identifier -- got " .. out)
end

-- ---- pack: sums, signatures, feed, cask -------------------------------------
local have_ssh = has("ssh-keygen")
local key = root .. "/key"
local signers = root .. "/allowed_signers"
if have_ssh then
  sh("ssh-keygen -q -t ed25519 -N '' -C release -f " .. q(key))
  write(signers, "release@example " .. read(key .. ".pub"))
end
local function pack(dir, tag, previous)
  return sh("DIST=" .. q(dir) .. " TAG=" .. tag .. " REPO=example/boggart CHANNEL=stable NOTES='notes " .. tag .. "'" ..
    (previous and (" PREVIOUS_FEED=" .. q(previous)) or "") ..
    (have_ssh and (" SIGNING_KEY=" .. q(key)) or "") ..
    " HOME=" .. q(home) .. " BOGGART_HOME=" .. q(data) .. " " .. q(real) .. " --eval " .. q(src .. "/tools/release_pack.lua") .. " 2>&1")
end
local code, out = pack(dist, "v0.9.2")
ok(code == 0 and out:find("feed.json", 1, true) and out:find("boggart.rb", 1, true), "release_pack -- got " .. out)

local sumtool = has("sha256sum") and "sha256sum -c" or "shasum -a 256 -c"
code, out = sh("cd " .. q(dist) .. " && " .. sumtool .. " SHA256SUMS 2>&1")
ok(code == 0, "SHA256SUMS verifies with " .. sumtool .. " -- got " .. out)
if have_ssh then
  local a = dist .. "/boggart-v0.9.2-macos-arm64.tar.gz"
  code, out = sh("ssh-keygen -Y verify -f " .. q(signers) .. " -I release@example -n boggart-release -s " ..
    q(a .. ".sig") .. " < " .. q(a) .. " 2>&1")
  ok(code == 0, "the signature verifies with ssh-keygen -- got " .. out)
end

-- A tarball changed after packing no longer matches SHA256SUMS. Done on a
-- copy so the real dist stays installable below.
local tdist = root .. "/tampered"
sys.mkdir_p(tdist)
sh("cp " .. q(dist) .. "/*.tar.gz " .. q(dist .. "/SHA256SUMS") .. " " .. q(tdist))
local victim = tdist .. "/boggart-v0.9.2-macos-arm64.tar.gz"
local f = assert(io.open(victim, "ab")); f:write("tamper"); f:close()
code, out = sh("cd " .. q(tdist) .. " && " .. sumtool .. " SHA256SUMS 2>&1")
ok(code ~= 0 and out:find("boggart-v0.9.2-macos-arm64.tar.gz: FAILED", 1, true),
  "a tampered tarball fails " .. sumtool .. " -- got " .. out)
if have_ssh then
  code, out = sh("ssh-keygen -Y verify -f " .. q(signers) .. " -I release@example -n boggart-release -s " ..
    q(dist .. "/boggart-v0.9.2-macos-arm64.tar.gz.sig") .. " < " .. q(victim) .. " 2>&1")
  ok(code ~= 0, "and its signature no longer verifies -- got " .. out)
end

-- Archives whose binary was built from a dirty tree are not packed: nothing
-- could rebuild them from the tag.
local ddist = root .. "/dirty"
build_release("v0.9.9", "0.9.9+eeeeeee-dirty", ddist)
code, out = pack(ddist, "v0.9.9")
ok(code ~= 0 and out:find("dirty tree", 1, true), "a dirty build is refused -- got " .. out)
ok(sys.stat(ddist .. "/feed.json") == nil, "and no feed is written")
code, out = sh("ALLOW_DIRTY=1 DIST=" .. q(ddist) .. " TAG=v0.9.9 HOME=" .. q(home) .. " BOGGART_HOME=" .. q(data) ..
  " " .. q(real) .. " --eval " .. q(src .. "/tools/release_pack.lua") .. " 2>&1")
ok(code == 0 and sys.stat(ddist .. "/feed.json") == "file", "ALLOW_DIRTY=1 packs it anyway -- got " .. out)

local okf, feed = pcall(json.decode, read(dist .. "/feed.json") or "")
ok(okf and feed.format == 1 and feed.channels.stable[1].version == "0.9.2+ccccccc", "feed names the release")
local rel = okf and feed.channels.stable[1] or { artifacts = {} }
ok(rel.notes == "notes v0.9.2" and rel.schema_version == 2, "with its notes and schema")
local found
for _, a in ipairs(rel.artifacts) do if a.platform == plat then found = a end end
ok(found and #found.sha256 == 64 and (not have_ssh or found.sig), "an artifact for this platform, summed" .. (have_ssh and " and signed" or ""))

local cask = read(dist .. "/boggart.rb") or ""
local sums = {}
for line in (read(dist .. "/SHA256SUMS") or ""):gmatch("[^\n]+") do local h, n = line:match("^(%x+)  (.+)$"); sums[n] = h end
ok(cask:find('version "0.9.2"', 1, true), "cask version")
ok(cask:find(sums["boggart-v0.9.2-macos-arm64.tar.gz"], 1, true) and cask:find(sums["boggart-v0.9.2-macos-x86_64.tar.gz"], 1, true),
  "cask carries both macOS checksums")
ok(cask:find("releases/download/v#{version}/boggart-v#{version}-macos-#{arch}.tar.gz", 1, true), "cask url follows release.yml's names")
ok(cask:find('app "boggart-v#{version}-macos-#{arch}/Boggart Studio.app"', 1, true), "cask installs the app")
if has("ruby") then
  write(root .. "/boggart.rb", cask)
  code, out = sh("ruby -c " .. q(root .. "/boggart.rb") .. " 2>&1")
  ok(code == 0, "cask is valid Ruby -- got " .. out)
end

-- ---- boggart update installs what was packed --------------------------------
local feedurl = "file://" .. dist .. "/feed.json"
local sig = have_ssh and (" --allowed-signers " .. q(signers)) or " --no-signature"
sh(ENV .. q(real) .. " --eval /dev/null")
code, out = sh(ENV .. q(real) .. " update --feed " .. q(feedurl) .. sig .. " 2>&1")
ok(code == 0 and out:find("installed 0.9.2+ccccccc", 1, true), "update installs the packed release -- got " .. out)
if plat:match("^macos") then
  ok(sys.lstat(appdir .. "/Boggart Studio.app") == "link", "the app is linked into Applications")
  ok(sys.stat(appdir .. "/Boggart Studio.app/Contents/Info.plist") == "file", "through current")
end

-- ---- the next release keeps the last in the feed ------------------------------
local dist2 = root .. "/dist2"
build_release("v0.9.3", "0.9.3+ddddddd", dist2)
code, out = pack(dist2, "v0.9.3", dist .. "/feed.json")
okf, feed = pcall(json.decode, read(dist2 .. "/feed.json") or "")
ok(okf and feed.channels.stable[1].version == "0.9.3+ddddddd" and feed.channels.stable[2].version == "0.9.2+ccccccc",
  "the new release is first, the old one kept")

-- ---- the check at launch: opt-in, in the background ---------------------------
local U = require("update")
ok(U.launch_check({ prefix = prefix }) == nil, "no update.json: no check, no notice")
ok(sys.stat(prefix .. "/last-check.json") == nil, "and no check was run")
-- The cross-directory URLs in dist2's feed are relative, so the feed sits
-- beside its archives.
write(prefix .. "/update.json", json.encode({ feed = "file://" .. dist2 .. "/feed.json", check = "launch" }))
ok(U.launch_check({ prefix = prefix }) == nil, "first launch: nothing known yet")
local last
for _ = 1, 100 do
  last = read(prefix .. "/last-check.json")
  if last and last:find("0.9.3", 1, true) then break end
  sh("sleep 0.1")
end
ok(last and last:find('"available":true', 1, true), "the background check recorded what it found -- got " .. tostring(last))
local notice = U.launch_check({ prefix = prefix })
ok(notice and notice:find("0.9.3+ddddddd is available", 1, true) and notice:find("boggart update", 1, true),
  "the next launch says so -- got " .. tostring(notice))

sys.rmtree(root)
io.write(string.format("release_pack: %d passed, %d failed\n", passed, failed))
if failed > 0 then os.exit(1) end
