-- update.lua -- `boggart update` and `boggart uninstall`: install a release
-- from a feed, switch to it, roll back, and remove the install.
--
-- The layout (docs/install.md):
--
--   <prefix>/releases/<version>/bin/boggart[-studio]   one directory per release
--   <prefix>/current -> releases/<version>              the one that runs
--   <prefix>/update.json                                feed, channel, signers
--   <prefix>/allowed_signers                            ssh-keygen -Y verify keys
--   <prefix>/state.json                                 every switch, newest last
--   <bin-dir>/boggart -> <prefix>/current/bin/boggart   what PATH finds
--
-- A release directory is never written to once it is in place, and `current`
-- moves with rename(2). A process started from the old release keeps running
-- the inode it opened, and the next launch gets the new one: there is no
-- moment at which `current` names a half-installed release.
--
-- The store under BOGGART_HOME belongs to the user, not to a release. Update
-- reads it (a copy, for the preflight) and snapshots it before a release with
-- a newer schema runs; it never rewrites it, except for `--rollback
-- --restore-snapshot`, which moves the current store aside first.
--
-- POSIX only: it relies on tar, symlinks and ssh-keygen. Windows installs are
-- a zip someone unpacks, and this refuses there with a message saying so.

local M = {}

local json = require("json")

M.NAMESPACE = "boggart-release" -- the ssh-keygen -Y namespace a release is signed under
M.KEEP = 3                      -- releases kept on disk, the current one included
M.APP = "Boggart Studio.app"     -- the macOS bundle a release may carry (tools/make_app.sh)

-- ---- small helpers ----------------------------------------------------------

local function q(s) return "'" .. tostring(s):gsub("'", "'\\''") .. "'" end

local function read(path)
  local f = io.open(path, "rb"); if not f then return nil end
  local s = f:read("a"); f:close(); return s
end

local function write(path, s)
  local tmp = path .. ".tmp." .. tostring(sys.pid and sys.pid() or os.time())
  local f, err = io.open(tmp, "wb"); if not f then return nil, err end
  f:write(s); f:close()
  return os.rename(tmp, path)
end

local function kind(path) return (sys.stat(path)) end
local function lkind(path) return sys.lstat and sys.lstat(path) or sys.stat(path) end

local function run(cmd, timeout)
  local r = sys.exec(cmd, timeout or 120)
  return (r.code == 0 and not r.timed_out), (r.out or ""), r
end

local function readlink(path)
  if lkind(path) ~= "link" then return nil end
  local ok, out = run("readlink " .. q(path), 10)
  if not ok then return nil end
  return (out:gsub("%s+$", ""))
end

local function basename(p) return (p:gsub("/+$", ""):match("([^/]+)$")) end
local function dirname(p) return (p:gsub("/+$", ""):match("^(.*)/[^/]*$")) or "." end

-- A version is a directory name: refuse anything that could climb out of
-- releases/ or that the shell quoting above was not written for.
local function safe_version(v)
  return type(v) == "string" and v ~= "" and v:match("^[%w%.%+%-_]+$") and v ~= "." and v ~= ".."
end

-- "0.10.2+abc" -> {0,10,2}. The suffix names a build, not an order, so only
-- the base is compared; two builds of one base are "different", not "newer".
local function base_parts(v)
  local t = {}
  for n in tostring(v):match("^[^+%-]*"):gmatch("%d+") do t[#t + 1] = tonumber(n) end
  return t
end

function M.compare(a, b)
  local x, y = base_parts(a), base_parts(b)
  for i = 1, math.max(#x, #y) do
    local p, r = x[i] or 0, y[i] or 0
    if p ~= r then return p < r and -1 or 1 end
  end
  return 0
end

-- Not deleted: moved where the desktop's trash keeps things, so an uninstall
-- or a pruned release can be got back. ~/.Trash on macOS, the XDG trash
-- elsewhere (created if need be).
local function to_trash(path)
  local home = os.getenv("HOME") or sys.home()
  local trash = home .. "/.Trash"
  if kind(trash) ~= "dir" then
    trash = (os.getenv("XDG_DATA_HOME") or (home .. "/.local/share")) .. "/Trash/files"
    sys.mkdir_p(trash)
  end
  local dest = trash .. "/" .. basename(path) .. "." .. os.date("%Y%m%d-%H%M%S")
  local n = 0
  while lkind(dest) do n = n + 1; dest = dest .. "." .. n end
  if os.rename(path, dest) then return dest end
  -- rename(2) cannot cross filesystems; mv copies then removes.
  local ok, out = run("mv " .. q(path) .. " " .. q(dest), 600)
  if ok then return dest end
  return nil, out
end

-- ---- configuration ----------------------------------------------------------

local function parse(args)
  local o, rest = {}, {}
  local VALUE = { ["--feed"] = "feed", ["--channel"] = "channel", ["--prefix"] = "prefix",
    ["--bin-dir"] = "bin_dir", ["--allowed-signers"] = "allowed_signers",
    ["--platform"] = "platform", ["--app-dir"] = "app_dir" }
  local FLAG = { ["--check"] = "check", ["--rollback"] = "rollback", ["--list"] = "list",
    ["--json"] = "json", ["--force"] = "force", ["--no-signature"] = "no_signature",
    ["--restore-snapshot"] = "restore_snapshot", ["--purge"] = "purge", ["--yes"] = "yes",
    ["--keep-releases"] = "keep_releases", ["--help"] = "help", ["-h"] = "help" }
  local i = 1
  while i <= #args do
    local a = args[i]
    local k, v = a:match("^(%-%-[%w%-]+)=(.*)$")
    if k and VALUE[k] then o[VALUE[k]] = v
    elseif VALUE[a] then
      if args[i + 1] == nil then return nil, a .. " needs a value" end
      o[VALUE[a]] = args[i + 1]; i = i + 1
    elseif FLAG[a] then o[FLAG[a]] = true
    else rest[#rest + 1] = a end
    i = i + 1
  end
  if #rest > 0 then return nil, "unknown argument: " .. rest[1] end
  return o
end

local function platform()
  local ok, s = run("uname -s", 10); local ok2, m = run("uname -m", 10)
  if not ok or not ok2 then return nil end
  s, m = s:gsub("%s+", ""):lower(), m:gsub("%s+", ""):lower()
  s = (s == "darwin") and "macos" or s
  m = (m == "aarch64") and "arm64" or (m == "amd64") and "x86_64" or m
  return s .. "-" .. m
end

-- Flags win over the environment, which wins over <prefix>/update.json.
function M.config(o)
  local home = os.getenv("HOME") or sys.home()
  local c = {}
  c.prefix = o.prefix or os.getenv("BOGGART_PREFIX") or (home .. "/.local/opt/boggart")
  c.bin_dir = o.bin_dir or os.getenv("BOGGART_BIN_DIR") or (home .. "/.local/bin")
  c.app_dir = o.app_dir or os.getenv("BOGGART_APP_DIR") or (home .. "/Applications")
  local raw = read(c.prefix .. "/update.json")
  local ok, saved = pcall(json.decode, raw or "{}")
  saved = (ok and type(saved) == "table") and saved or {}
  c.feed = o.feed or os.getenv("BOGGART_UPDATE_FEED") or saved.feed
  c.channel = o.channel or os.getenv("BOGGART_UPDATE_CHANNEL") or saved.channel or "stable"
  c.allowed_signers = o.allowed_signers or saved.allowed_signers
  if not c.allowed_signers and kind(c.prefix .. "/allowed_signers") == "file" then
    c.allowed_signers = c.prefix .. "/allowed_signers"
  end
  -- A private feed's token is named, never stored: the settings file says
  -- which variable holds it, so the token itself stays in the environment.
  c.token_env = saved.token_env or "BOGGART_UPDATE_TOKEN"
  -- Filled in by main(): uname is two processes, and launch_check runs on
  -- every interactive start without needing it.
  c.platform = o.platform or saved.platform
  c.check = saved.check or "never"
  c.data = os.getenv("BOGGART_HOME") or (home .. "/.boggart")
  return c
end

-- ---- state ------------------------------------------------------------------

local function state_path(c) return c.prefix .. "/state.json" end

function M.state(c)
  local ok, s = pcall(json.decode, read(state_path(c)) or "{}")
  s = (ok and type(s) == "table") and s or {}
  s.history = type(s.history) == "table" and s.history or {}
  return s
end

local function save_state(c, s) return write(state_path(c), json.encode(s)) end

-- The version `current` points at, or nil when nothing is installed.
function M.current(c)
  local t = readlink(c.prefix .. "/current")
  return t and basename(t) or nil
end

function M.releases(c)
  local out = {}
  for _, name in ipairs(sys.listdir(c.prefix .. "/releases") or {}) do
    if name:sub(1, 1) ~= "." and kind(c.prefix .. "/releases/" .. name .. "/bin/boggart") == "file" then
      out[#out + 1] = name
    end
  end
  table.sort(out, function(a, b)
    local d = M.compare(a, b); if d ~= 0 then return d > 0 end; return a > b
  end)
  return out
end

-- ---- the feed ---------------------------------------------------------------

local function resolve(base, url)
  if url:match("^%a[%w+.-]*://") or url:sub(1, 1) == "/" then return url end
  return base:gsub("[^/]*$", "") .. url
end

-- Fetch a URL (https://, http://, file:// or a plain path) to a local file.
-- curl, not the in-process client: this runs before anything else is set up,
-- and curl is on every machine this installs on. A private feed's token goes
-- in a header file, never on the command line, where `ps` would show it.
local function fetch(c, url, dest)
  local path = url:match("^file://(.*)$") or (not url:match("^%a[%w+.-]*://") and url)
  if path then
    local s = read(path)
    if not s then return nil, "cannot read " .. path end
    local f, err = io.open(dest, "wb"); if not f then return nil, err end
    f:write(s); f:close(); return true
  end
  local hdr, token = nil, os.getenv(c.token_env)
  if token and token ~= "" then
    hdr = dest .. ".hdr"
    local f = io.open(hdr, "wb"); f:write("Authorization: Bearer ", token, "\n"); f:close()
    sys.chmod(hdr, tonumber("600", 8))
  end
  local ok, out = run("curl -fsSL --retry 2 -o " .. q(dest) .. (hdr and (" -H @" .. q(hdr)) or "") .. " " .. q(url), 900)
  if hdr then os.remove(hdr) end
  if not ok then return nil, "download failed: " .. url .. ": " .. out:gsub("%s+$", "") end
  return true
end

-- The feed is a JSON index (docs/install.md):
--   { "format": 1, "channels": { "<channel>": [ <release>, ... newest first ] } }
--   <release> = { "version", "schema_version", "notes", "artifacts": [
--     { "platform", "url", "sha256", "sig" } ] }
-- URLs may be relative to the feed's own.
function M.feed(c, tmp)
  if not c.feed then
    return nil, "no feed configured: pass --feed URL, set BOGGART_UPDATE_FEED, or put " ..
      "{\"feed\": \"URL\"} in " .. c.prefix .. "/update.json"
  end
  local dest = tmp .. "/feed.json"
  local ok, err = fetch(c, c.feed, dest)
  if not ok then return nil, err end
  local okd, f = pcall(json.decode, read(dest) or "")
  if not okd or type(f) ~= "table" or type(f.channels) ~= "table" then
    return nil, "the feed at " .. c.feed .. " is not a boggart release feed"
  end
  return f
end

-- The newest release on the channel that has an artifact for this platform.
-- A static Linux build serves a Linux machine when no glibc one is listed.
function M.latest(c, f)
  local list = f.channels[c.channel]
  if type(list) ~= "table" then return nil, "the feed has no '" .. c.channel .. "' channel" end
  for _, rel in ipairs(list) do
    for _, want in ipairs({ c.platform, c.platform .. "-static" }) do
      for _, a in ipairs(rel.artifacts or {}) do
        -- An artifact may carry its own version: the one its binary was
        -- stamped with, when that differs from the release's.
        local version = a.version or rel.version
        if a.platform == want and safe_version(version) then
          return { version = version, schema_version = tonumber(rel.schema_version),
            notes = rel.notes, url = resolve(c.feed, a.url),
            sha256 = a.sha256, sig = a.sig and resolve(c.feed, a.sig) }
        end
      end
    end
  end
  return nil, "no release on '" .. c.channel .. "' for " .. tostring(c.platform)
end

-- ---- verify -----------------------------------------------------------------

local function sha256_file(path)
  local s = read(path); if not s then return nil end
  return require("hash_c").sha256(s)
end

-- Checksum always; signature whenever signers are configured, and refused
-- without one unless --no-signature says the caller knows. The checksum alone
-- only proves the download matches the feed, and the feed came over the same
-- wire.
local function verify(c, o, rel, file, tmp)
  if type(rel.sha256) ~= "string" or #rel.sha256 ~= 64 then
    return nil, "the feed gives no sha256 for " .. rel.version
  end
  local got = sha256_file(file)
  if got ~= rel.sha256:lower() then
    return nil, "checksum mismatch for " .. rel.version .. ": the feed says " .. rel.sha256 ..
      ", the download is " .. tostring(got)
  end
  if not c.allowed_signers then
    if o.no_signature then return true, "checksum ok, signature not checked (--no-signature)" end
    return nil, "no allowed_signers configured, so the release cannot be verified. Put the " ..
      "release keys in " .. c.prefix .. "/allowed_signers, or pass --no-signature to " ..
      "install on the checksum alone"
  end
  if not rel.sig then return nil, "the feed gives no signature for " .. rel.version end
  local sig = tmp .. "/artifact.sig"
  local ok, err = fetch(c, rel.sig, sig)
  if not ok then return nil, err end
  local okp, principal = run("ssh-keygen -Y find-principals -s " .. q(sig) .. " -f " .. q(c.allowed_signers), 30)
  principal = okp and principal:match("^%s*(%S+)")
  if not principal then
    return nil, "signature check failed for " .. rel.version .. ": not signed by a key in " .. c.allowed_signers
  end
  local okv, out = run("ssh-keygen -Y verify -f " .. q(c.allowed_signers) .. " -I " .. q(principal) ..
    " -n " .. M.NAMESPACE .. " -s " .. q(sig) .. " < " .. q(file), 30)
  if not okv then
    return nil, "signature check failed for " .. rel.version .. ": " .. out:gsub("%s+$", "")
  end
  return true, "checksum and signature ok (" .. principal .. ")"
end

-- ---- stage ------------------------------------------------------------------

-- Unpack into a staging directory and shape it as a release: bin/ holds the
-- executables. release.yml's archives have one top directory with the
-- binaries at its root; an archive that already has bin/ is taken as is.
local function stage(c, file, version, tmp)
  local x = tmp .. "/x"
  sys.mkdir_p(x)
  local ok, out = run("tar -xzf " .. q(file) .. " -C " .. q(x), 600)
  if not ok then return nil, "cannot unpack the release: " .. out end
  local root = x
  local names = sys.listdir(x) or {}
  if #names == 1 and kind(x .. "/" .. names[1]) == "dir" then root = x .. "/" .. names[1] end
  if kind(root .. "/bin/boggart") ~= "file" then
    if kind(root .. "/boggart") ~= "file" then return nil, "the release has no boggart executable" end
    sys.mkdir_p(root .. "/bin")
    for _, exe in ipairs({ "boggart", "boggart-studio" }) do
      if kind(root .. "/" .. exe) == "file" then os.rename(root .. "/" .. exe, root .. "/bin/" .. exe) end
    end
  end
  return root
end

-- Run the new binary before anything points at it. It must report the
-- version the feed promised, and it must open a copy of the user's store: a
-- release that cannot read the store would otherwise be found out on the next
-- launch, with `current` already moved.
local function preflight(c, bin, want, store_copy_of, tmp)
  local ok, out = run(q(bin) .. " --version --json", 30)
  local okd, v = pcall(json.decode, ok and out:match("{.*}") or "")
  if not okd or type(v) ~= "table" then
    return nil, "preflight: " .. bin .. " --version --json failed: " .. out
  end
  if want and v.version ~= want then
    return nil, "preflight: the binary says " .. tostring(v.version) .. ", the feed says " .. want
  end
  if store_copy_of and kind(store_copy_of) == "file" then
    local home = tmp .. "/home"
    sys.mkdir_p(home)
    local okc, err = M.backup(store_copy_of, home .. "/boggart.db")
    if not okc then return nil, "preflight: cannot copy the store: " .. tostring(err) end
    local script = tmp .. "/preflight.lua"
    local f = io.open(script, "wb")
    f:write('io.write("preflight-ok ", tostring(bog.store.schema_version(bog.db)), "\\n")\n'); f:close()
    local okp, pout = run("BOGGART_HOME=" .. q(home) .. " HOME=" .. q(home) .. " " .. q(bin) ..
      " --eval " .. q(script) .. " 2>&1", 120)
    if not okp or not pout:find("preflight-ok", 1, true) then
      return nil, "preflight: " .. (v.version or "the release") .. " cannot open a copy of the store:\n" .. pout
    end
  end
  return v
end

-- ---- the store --------------------------------------------------------------

-- A consistent copy of a live SQLite database: VACUUM INTO reads it in one
-- transaction, so a running boggart writing to it does not tear the copy.
function M.backup(src, dest)
  local conn, err = db.open(src)
  if not conn then return nil, err end
  local ok, e = pcall(conn.run, conn, "VACUUM INTO ?", { dest })
  conn:close()
  if not ok then return nil, e end
  return true
end

function M.store_schema(path)
  if kind(path) ~= "file" then return nil end
  local conn = db.open(path)
  if not conn then return nil end
  local v = require("store").schema_version(conn)
  conn:close()
  return v
end

-- ---- switch -----------------------------------------------------------------

-- Point a symlink at target with rename(2), so it is never missing or half
-- made. (`ln -sfn` unlinks then links: a launch in between finds nothing.)
local function relink(link, target)
  local tmp = link .. ".new"
  os.remove(tmp)
  local ok, out = run("ln -s " .. q(target) .. " " .. q(tmp), 10)
  if not ok then return nil, out end
  local okr, err = os.rename(tmp, link)
  if not okr then os.remove(tmp); return nil, err end
  return true
end

-- PATH links, made once; they go through `current`, so a switch never has to
-- touch them. A file there that is not our link is left alone and reported.
local function link_bins(c, notes)
  sys.mkdir_p(c.bin_dir)
  for _, exe in ipairs({ "boggart", "boggart-studio" }) do
    local target = c.prefix .. "/current/bin/" .. exe
    local link = c.bin_dir .. "/" .. exe
    local have = readlink(link)
    if have == target then -- already ours
    elseif lkind(link) and not have then
      notes[#notes + 1] = link .. " exists and is not a link; left as it is"
    elseif kind(c.prefix .. "/current/bin/" .. exe) == "file" or have then
      relink(link, target)
    end
  end
  -- macOS: the release's app bundle, linked into ~/Applications through
  -- `current` like the binaries, so Finder and Spotlight launch whichever
  -- release is current.
  local app_target = c.prefix .. "/current/" .. M.APP
  if kind(app_target) == "dir" then
    local link = c.app_dir .. "/" .. M.APP
    local have = readlink(link)
    if have ~= app_target then
      if lkind(link) and not have then
        notes[#notes + 1] = link .. " exists and is not a link; left as it is"
      else
        sys.mkdir_p(c.app_dir)
        relink(link, app_target)
      end
    end
  end
end

-- Older releases beyond M.KEEP go to the trash; current and the one a
-- rollback would return to stay whatever their age.
local function prune(c, s)
  local keep = { [M.current(c) or ""] = true }
  local last = s.history[#s.history]
  if last and last.from then keep[last.from] = true end
  local n = 0
  for _, v in ipairs(M.releases(c)) do
    if keep[v] then n = n + 1
    elseif n < M.KEEP then n = n + 1
    else to_trash(c.prefix .. "/releases/" .. v) end
  end
end

-- ---- commands ---------------------------------------------------------------

local function tmpdir(c)
  local d = c.prefix .. "/.staging/" .. tostring(sys.pid and sys.pid() or os.time()) .. "-" .. os.time()
  sys.mkdir_p(d)
  return d
end

local function cleanup(d) if d and kind(d) == "dir" then sys.rmtree(d) end end

local function check(c, o)
  local tmp = tmpdir(c)
  local f, err = M.feed(c, tmp)
  cleanup(tmp)
  if not f then return err, 1 end
  local rel, lerr = M.latest(c, f)
  if not rel then return lerr, 1 end
  local cur = M.current(c)
  local available = cur ~= rel.version and (cur == nil or M.compare(rel.version, cur) >= 0)
  if o.json then
    return json.encode({ current = cur or json.null, latest = rel.version, available = available,
      channel = c.channel, platform = c.platform, notes = rel.notes or json.null,
      schema_version = rel.schema_version or json.null }), 0
  end
  if available then
    return "update available: " .. (cur or "(not installed)") .. " -> " .. rel.version ..
      " (" .. c.channel .. ")" .. (rel.notes and ("\n" .. rel.notes) or ""), 0
  end
  return "boggart " .. tostring(cur) .. " is the newest on " .. c.channel, 0
end

local function install(c, o)
  local tmp = tmpdir(c)
  local function fail(msg) cleanup(tmp); return msg, 1 end
  local f, err = M.feed(c, tmp)
  if not f then return fail(err) end
  local rel, lerr = M.latest(c, f)
  if not rel then return fail(lerr) end
  local cur = M.current(c)
  if cur == rel.version and not o.force then
    cleanup(tmp); return "boggart " .. cur .. " is already the newest on " .. c.channel, 0
  end
  if cur and M.compare(rel.version, cur) < 0 and not o.force then
    return fail("the feed's newest (" .. rel.version .. ") is older than " .. cur ..
      "; pass --force to install it anyway, or --rollback to go back")
  end
  local file = tmp .. "/artifact.tar.gz"
  local okf, ferr = fetch(c, rel.url, file)
  if not okf then return fail(ferr) end
  local okv, vmsg = verify(c, o, rel, file, tmp)
  if not okv then return fail(vmsg) end
  local root, serr = stage(c, file, rel.version, tmp)
  if not root then return fail(serr) end

  local dbpath = c.data .. "/boggart.db"
  local v, perr = preflight(c, root .. "/bin/boggart", rel.version, dbpath, tmp)
  if not v then return fail(perr) end
  local store_v = M.store_schema(dbpath)
  local new_v = tonumber(v.schema_version)
  if store_v and new_v and new_v < store_v then
    return fail(rel.version .. " understands store schema " .. new_v .. " but the store is at " ..
      store_v .. "; it would refuse to start")
  end

  local dest = c.prefix .. "/releases/" .. rel.version
  sys.mkdir_p(c.prefix .. "/releases")
  if lkind(dest) then
    if rel.version == cur then return fail(rel.version .. " is the running release; not replacing it in place") end
    to_trash(dest)
  end
  local okr, rerr = os.rename(root, dest)
  if not okr then return fail("cannot place the release: " .. tostring(rerr)) end

  -- The snapshot is what lets a rollback past a schema bump get its data back.
  local snapshot
  if store_v and new_v and new_v > store_v then
    sys.mkdir_p(c.data .. "/backups")
    snapshot = c.data .. "/backups/boggart.db." .. (cur or "none") .. "." .. os.date("%Y%m%d-%H%M%S")
    local okb, berr = M.backup(dbpath, snapshot)
    if not okb then return fail("cannot snapshot the store before the schema change: " .. tostring(berr)) end
  end

  local okl, lerr2 = relink(c.prefix .. "/current", "releases/" .. rel.version)
  if not okl then return fail("cannot switch current: " .. tostring(lerr2)) end
  local notes = {}
  link_bins(c, notes)
  local s = M.state(c)
  s.history[#s.history + 1] = { version = rel.version, from = cur or json.null, at = os.time(),
    channel = c.channel, schema_version = new_v or json.null, snapshot = snapshot or json.null }
  save_state(c, s)
  prune(c, s)
  cleanup(tmp)
  local lines = { (cur and ("updated " .. cur .. " -> ") or "installed ") .. rel.version, "  " .. vmsg }
  if snapshot then lines[#lines + 1] = "  store snapshot: " .. snapshot end
  for _, n in ipairs(notes) do lines[#lines + 1] = "  " .. n end
  lines[#lines + 1] = "  running boggart processes keep the old release until they restart"
  return table.concat(lines, "\n"), 0
end

local function rollback(c, o)
  local cur = M.current(c)
  if not cur then return "nothing is installed under " .. c.prefix, 1 end
  local s = M.state(c)
  local last
  for i = #s.history, 1, -1 do
    if s.history[i].version == cur then last = s.history[i]; break end
  end
  local target = last and type(last.from) == "string" and last.from or nil
  if not target then
    for _, v in ipairs(M.releases(c)) do if v ~= cur then target = v; break end end
  end
  if not target or kind(c.prefix .. "/releases/" .. target .. "/bin/boggart") ~= "file" then
    return "no earlier release to roll back to", 1
  end
  local tmp = tmpdir(c)
  local function fail(msg) cleanup(tmp); return msg, 1 end
  local bin = c.prefix .. "/releases/" .. target .. "/bin/boggart"
  local v, perr = preflight(c, bin, nil, nil, tmp)
  if not v then return fail(perr) end

  local dbpath = c.data .. "/boggart.db"
  local store_v = M.store_schema(dbpath)
  local old_v = tonumber(v.schema_version)
  local snapshot = last and type(last.snapshot) == "string" and last.snapshot or nil
  local moved
  if store_v and old_v and old_v < store_v then
    -- The older release would refuse the store as it is now. Its data from
    -- before the upgrade is in the snapshot; what was written since is in
    -- the current store, which is moved aside, not lost.
    if not snapshot or kind(snapshot) ~= "file" then
      return fail(target .. " cannot open the store (schema " .. store_v .. ", it reads " .. old_v ..
        ") and no snapshot from before the upgrade exists")
    end
    if not o.restore_snapshot then
      return fail(target .. " cannot open the store as it is now (schema " .. store_v .. ", it reads " ..
        old_v .. ").\nA snapshot from before the upgrade exists: " .. snapshot ..
        "\nRun again with --restore-snapshot to restore it; the current store is kept in " ..
        c.data .. "/backups, so what was written since is not lost.")
    end
    local okp, perr2 = preflight(c, bin, nil, snapshot, tmp)
    if not okp then return fail(perr2) end
    sys.mkdir_p(c.data .. "/backups")
    moved = c.data .. "/backups/boggart.db." .. cur .. ".rolled-back." .. os.date("%Y%m%d-%H%M%S")
    local okm, merr = os.rename(dbpath, moved)
    if not okm then return fail("cannot move the current store aside: " .. tostring(merr)) end
    for _, sfx in ipairs({ "-wal", "-shm" }) do
      if kind(dbpath .. sfx) == "file" then os.rename(dbpath .. sfx, moved .. sfx) end
    end
    local okb, berr = M.backup(snapshot, dbpath)
    if not okb then
      os.rename(moved, dbpath)
      return fail("cannot restore the snapshot: " .. tostring(berr))
    end
  else
    local okp, perr2 = preflight(c, bin, nil, dbpath, tmp)
    if not okp then return fail(perr2) end
  end

  local okl, lerr = relink(c.prefix .. "/current", "releases/" .. target)
  if not okl then return fail("cannot switch current: " .. tostring(lerr)) end
  s.history[#s.history + 1] = { version = target, from = cur, at = os.time(), rollback = true,
    schema_version = old_v or json.null }
  save_state(c, s)
  cleanup(tmp)
  local out = "rolled back " .. cur .. " -> " .. target
  if moved then out = out .. "\n  store restored from " .. snapshot .. "\n  the store it replaced: " .. moved end
  return out, 0
end

local function list(c, o)
  local cur = M.current(c)
  local rels = M.releases(c)
  if o.json then
    return json.encode({ current = cur or json.null, releases = #rels > 0 and rels or json.array,
      prefix = c.prefix }), 0
  end
  if #rels == 0 then return "nothing is installed under " .. c.prefix, 0 end
  local out = {}
  for _, v in ipairs(rels) do out[#out + 1] = (v == cur and "* " or "  ") .. v end
  return table.concat(out, "\n"), 0
end

M.UPDATE_HELP = [[
usage: boggart update [--check | --rollback | --list] [options]

  boggart update              install the newest release on the channel and switch to it
  boggart update --check      say whether a newer release exists (--json for scripts)
  boggart update --rollback   switch back to the release before this one
  boggart update --list       the installed releases, * marks the current one

options:
  --feed URL                  release feed (also BOGGART_UPDATE_FEED, update.json "feed")
  --channel NAME              stable (default), edge, ... (also BOGGART_UPDATE_CHANNEL)
  --allowed-signers FILE      ssh-keygen allowed_signers (default <prefix>/allowed_signers)
  --no-signature              accept a release on its checksum alone
  --restore-snapshot          with --rollback: restore the store snapshot taken at the upgrade
  --force                     reinstall the same release, or install an older one
  --prefix DIR                install root (default ~/.local/opt/boggart; BOGGART_PREFIX)
  --bin-dir DIR               where the PATH links go (default ~/.local/bin; BOGGART_BIN_DIR)
  --platform P                artifact platform (default: this machine, e.g. macos-arm64)

A private feed's token is read from BOGGART_UPDATE_TOKEN (or the variable
update.json's "token_env" names) and sent as a bearer header.
See docs/install.md.]]

M.UNINSTALL_HELP = [[
usage: boggart uninstall [--keep-releases] [--purge --yes] [--prefix DIR] [--bin-dir DIR]

Removes the PATH links and the app bundle this install made, and moves the
releases under the prefix to the trash. BOGGART_HOME (sessions, keys,
overlays) is kept unless --purge --yes. Nothing is deleted outright: what goes
is moved to the trash.]]

function M.main(args)
  local o, perr = parse(args or {})
  if not o then return perr .. "\n" .. M.UPDATE_HELP, 2 end
  if o.help then return M.UPDATE_HELP, 0 end
  if package.config:sub(1, 1) == "\\" then
    return "boggart update is for macOS and Linux installs; on Windows, unpack the new release's zip", 1
  end
  local c = M.config(o)
  c.platform = c.platform or platform()
  if not c.platform and not o.list and not o.rollback then return "cannot tell this machine's platform; pass --platform", 1 end
  local n = (o.check and 1 or 0) + (o.rollback and 1 or 0) + (o.list and 1 or 0)
  if n > 1 then return "--check, --rollback and --list are separate commands", 2 end
  if o.check then return check(c, o) end
  if o.rollback then return rollback(c, o) end
  if o.list then return list(c, o) end
  return install(c, o)
end

-- ---- the check at launch -----------------------------------------------------

-- Opt-in, and never on the launch's own time: update.json's "check" is
-- "daily", "launch" or "never" (the default, which makes no network call at
-- all). When a check is due, the installed binary runs `update --check
-- --json` in the background into <prefix>/last-check.json; this launch says
-- what the previous check found. Only an install made by `boggart update`
-- checks: a build from a checkout has no release to update.
--
-- Returns the line to show, or nil.
function M.launch_check(o)
  if package.config:sub(1, 1) == "\\" then return nil end
  local c = M.config(o or {})
  if c.check ~= "daily" and c.check ~= "launch" then return nil end
  local cur = M.current(c)
  local self = c.prefix .. "/current/bin/boggart"
  if not cur or kind(self) ~= "file" then return nil end
  local path = c.prefix .. "/last-check.json"
  local _, mtime = sys.stat(path)
  local okd, last = pcall(json.decode, read(path) or "")
  last = (okd and type(last) == "table") and last or nil
  if not mtime or c.check == "launch" or os.time() - mtime >= 86400 then
    local tmp = path .. ".tmp"
    os.execute("(" .. q(self) .. " update --check --json --prefix " .. q(c.prefix) ..
      " > " .. q(tmp) .. " 2>/dev/null && mv " .. q(tmp) .. " " .. q(path) .. ") >/dev/null 2>&1 &")
  end
  if last and last.available == true and type(last.latest) == "string" and last.latest ~= cur
     and M.compare(last.latest, cur) >= 0 then
    return "boggart " .. last.latest .. " is available (you have " .. cur .. "): boggart update"
  end
  return nil
end

-- What --purge would take, named, so a confirmation says what it means.
local function describe_home(dir)
  local names = {}
  for _, n in ipairs(sys.listdir(dir) or {}) do names[#names + 1] = n end
  table.sort(names)
  return #names > 0 and table.concat(names, ", ") or "(empty)"
end

function M.uninstall(args)
  local o, perr = parse(args or {})
  if not o then return perr .. "\n" .. M.UNINSTALL_HELP, 2 end
  if o.help then return M.UNINSTALL_HELP, 0 end
  local c = M.config(o)
  if o.purge and not o.yes then
    return "--purge also moves " .. c.data .. " to the trash: " .. describe_home(c.data) ..
      "\nThat is every session, key and overlay. Run again with --purge --yes to do it.", 2
  end
  local out = {}
  for _, exe in ipairs({ "boggart", "boggart-studio" }) do
    local link = c.bin_dir .. "/" .. exe
    local t = readlink(link)
    if t and t:sub(1, #c.prefix) == c.prefix then
      os.remove(link); out[#out + 1] = "removed link " .. link
    end
  end
  local app = c.app_dir .. "/" .. M.APP
  local t = readlink(app)
  if t and t:sub(1, #c.prefix) == c.prefix then
    os.remove(app); out[#out + 1] = "removed link " .. app
  end
  if not o.keep_releases and lkind(c.prefix) then
    local d, err = to_trash(c.prefix)
    if not d then return "cannot move " .. c.prefix .. " to the trash: " .. tostring(err), 1 end
    out[#out + 1] = "moved " .. c.prefix .. " to " .. d
  end
  if o.purge and kind(c.data) == "dir" then
    local d, err = to_trash(c.data)
    if not d then return "cannot move " .. c.data .. " to the trash: " .. tostring(err), 1 end
    out[#out + 1] = "moved " .. c.data .. " to " .. d
  elseif kind(c.data) == "dir" then
    out[#out + 1] = "kept " .. c.data .. " (sessions, keys, overlays); --purge --yes moves it too"
  end
  if #out == 0 then out[1] = "nothing to uninstall under " .. c.prefix end
  return table.concat(out, "\n"), 0
end

return M
