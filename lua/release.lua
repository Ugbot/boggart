-- release.lua -- turn a directory of release archives into what installs
-- them: SHA256SUMS, the update feed `boggart update` reads (lua/update.lua,
-- docs/install.md) and a Homebrew cask.
--
-- Run by tools/release_pack.lua after release.yml has built every platform.
-- It reads files and writes files; it signs only when handed a key path on
-- the machine it runs on, and it publishes nothing. Where the output goes,
-- and with which credentials, is the caller's business.

local M = {}

local json = require("json")

M.FEED_KEEP = 20 -- releases kept per channel; older ones fall off the feed

local function read(path)
  local f = io.open(path, "rb"); if not f then return nil end
  local s = f:read("a"); f:close(); return s
end

local function write(path, s)
  local f, err = io.open(path, "wb"); if not f then return nil, err end
  f:write(s); f:close(); return true
end

local function q(s) return "'" .. tostring(s):gsub("'", "'\\''") .. "'" end

local function is_archive(name) return name:match("%.tar%.gz$") or name:match("%.zip$") end

-- release.yml names an archive boggart-<tag>-<platform>.<ext>. The tag is
-- given rather than guessed: "v0.3.0-rc1" and a platform both contain '-'.
function M.platform_of(name, tag)
  local p = "boggart-" .. tag .. "-"
  if name:sub(1, #p) ~= p then return nil end
  return (name:sub(#p + 1):gsub("%.tar%.gz$", ""):gsub("%.zip$", ""))
end

function M.archives(dir)
  local out = {}
  for _, n in ipairs(sys.listdir(dir) or {}) do
    if is_archive(n) then out[#out + 1] = n end
  end
  table.sort(out)
  return out
end

-- SHA256SUMS in the format `shasum -a 256 -c` and `sha256sum -c` read.
function M.sums(dir)
  local lines, by = {}, {}
  local h = require("hash_c")
  for _, n in ipairs(M.archives(dir)) do
    local s = read(dir .. "/" .. n)
    by[n] = h.sha256(s)
    lines[#lines + 1] = by[n] .. "  " .. n
  end
  assert(write(dir .. "/SHA256SUMS", table.concat(lines, "\n") .. "\n"))
  return by
end

-- Sign every archive with ssh-keygen under update.lua's namespace. key is a
-- path to a private key on this machine; it is never read here, only named
-- to ssh-keygen.
function M.sign(dir, key)
  for _, n in ipairs(M.archives(dir)) do
    local r = sys.exec("ssh-keygen -Y sign -q -f " .. q(key) .. " -n " ..
      require("update").NAMESPACE .. " " .. q(dir .. "/" .. n) .. " 2>&1", 60)
    if r.code ~= 0 then return nil, n .. ": " .. tostring(r.out) end
  end
  return true
end

-- The feed with this release put first on its channel. o: dir, tag, version,
-- channel, schema_version, notes, base_url (prefix for artifact URLs; empty
-- means relative to the feed), previous (an existing feed's JSON text, whose
-- other releases and channels are kept).
--
-- Each archive may have <archive>.version.json beside it: that binary's own
-- `--version --json`. A build that stamped a different version (a platform
-- built without the commit, say) gets it on its artifact, because update's
-- preflight compares the binary's word with the feed's.
function M.feed(o)
  local sums = M.sums(o.dir)
  local f = { format = 1, channels = {} }
  if o.previous and o.previous ~= "" then
    local ok, prev = pcall(json.decode, o.previous)
    if ok and type(prev) == "table" and type(prev.channels) == "table" then f.channels = prev.channels end
  end
  local rel = { version = o.version, schema_version = o.schema_version, notes = o.notes,
    published = os.date("!%Y-%m-%dT%H:%M:%SZ"), artifacts = {} }
  for _, n in ipairs(M.archives(o.dir)) do
    local plat = M.platform_of(n, o.tag)
    if plat then
      local a = { platform = plat, url = (o.base_url or "") .. n, sha256 = sums[n] }
      if read(o.dir .. "/" .. n .. ".sig") then a.sig = (o.base_url or "") .. n .. ".sig" end
      local okv, v = pcall(json.decode, read(o.dir .. "/" .. n .. ".version.json") or "")
      if okv and type(v) == "table" and v.version then
        -- A build from a tree with uncommitted changes cannot be rebuilt
        -- from its tag, so what users install would match no source. Refuse
        -- it here, the last step before anything is published.
        if (v.dirty == true or tostring(v.version):match("%-dirty$")) and not o.allow_dirty then
          error(n .. ": built from a dirty tree (" .. tostring(v.version) ..
            "); rebuild from a clean checkout, or set ALLOW_DIRTY=1 for a local test", 0)
        end
        if not rel.version then rel.version = v.version end
        if not rel.schema_version then rel.schema_version = v.schema_version end
        if v.version ~= rel.version then a.version = v.version end
      end
      rel.artifacts[#rel.artifacts + 1] = a
    end
  end
  assert(rel.version, "no version: pass one, or put <archive>.version.json beside the archives")
  local list = { rel }
  for _, r in ipairs(f.channels[o.channel or "stable"] or {}) do
    if r.version ~= rel.version and #list < M.FEED_KEEP then list[#list + 1] = r end
  end
  f.channels[o.channel or "stable"] = list
  return f
end

-- A Homebrew cask for the macOS archives. o: tag, version (the cask's
-- version, a plain semver), repo ("owner/name" on GitHub), sums
-- (archive -> sha256), homepage. The archive holds the CLI, the studio and
-- `Boggart Studio.app`; the cask links the first two and installs the app.
-- auto_updates is false: Homebrew owns a brew-installed copy, and `boggart
-- update` manages only its own prefix.
function M.cask(o)
  local arm = "boggart-" .. o.tag .. "-macos-arm64.tar.gz"
  local intel = "boggart-" .. o.tag .. "-macos-x86_64.tar.gz"
  local has_arm, has_intel = o.sums[arm] ~= nil, o.sums[intel] ~= nil
  assert(has_arm or has_intel, "no macOS archive for " .. o.tag)
  local L = {}
  local function add(s) L[#L + 1] = s end
  add('cask "boggart" do')
  if has_arm and has_intel then
    add('  arch arm: "arm64", intel: "x86_64"')
    add('')
    add('  version "' .. o.version .. '"')
    add('  sha256 arm:   "' .. o.sums[arm] .. '",')
    add('         intel: "' .. o.sums[intel] .. '"')
  else
    add('  version "' .. o.version .. '"')
    add('  sha256 "' .. (o.sums[arm] or o.sums[intel]) .. '"')
  end
  local archname = (has_arm and has_intel) and "#{arch}" or (has_arm and "arm64" or "x86_64")
  local dir = "boggart-v#{version}-macos-" .. archname
  add('')
  add('  url "https://github.com/' .. o.repo .. '/releases/download/v#{version}/' .. dir .. '.tar.gz"')
  add('  name "Boggart"')
  add('  desc "Self-modifying coding agent: CLI, terminal UI and desktop studio"')
  add('  homepage "' .. (o.homepage or ("https://github.com/" .. o.repo)) .. '"')
  add('')
  if not (has_arm and has_intel) then
    add('  depends_on arch: :' .. (has_arm and "arm64" or "x86_64"))
  end
  add('  depends_on macos: ">= :ventura"')
  add('  auto_updates false')
  add('')
  add('  app "' .. dir .. '/Boggart Studio.app"')
  add('  binary "' .. dir .. '/boggart"')
  add('  binary "' .. dir .. '/boggart-studio"')
  add('')
  add('  zap trash: "~/.boggart"')
  add('end')
  return table.concat(L, "\n") .. "\n"
end

-- Everything at once, as tools/release_pack.lua runs it. Returns the paths
-- written.
function M.pack(o)
  local out = {}
  if o.signing_key and o.signing_key ~= "" then
    assert(M.sign(o.dir, o.signing_key))
  end
  local f = M.feed(o)
  local feedpath = o.dir .. "/feed.json"
  assert(write(feedpath, json.encode(f)))
  out[#out + 1] = o.dir .. "/SHA256SUMS"
  out[#out + 1] = feedpath
  if o.repo and o.repo ~= "" then
    local sums = {}
    for line in (read(o.dir .. "/SHA256SUMS") or ""):gmatch("[^\n]+") do
      local h, n = line:match("^(%x+)  (.+)$"); if h then sums[n] = h end
    end
    local ok, c = pcall(M.cask, { tag = o.tag, version = (o.tag:gsub("^v", "")), repo = o.repo, sums = sums })
    if ok then
      assert(write(o.dir .. "/boggart.rb", c))
      out[#out + 1] = o.dir .. "/boggart.rb"
    end
  end
  return out
end

return M
