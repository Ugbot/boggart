-- release_pack.lua -- SHA256SUMS, feed.json and the Homebrew cask for a
-- directory of release archives (lua/release.lua, docs/install.md).
--
--   DIST=dist TAG=v0.3.0 REPO=owner/boggart [CHANNEL=stable] [BASE_URL=...]
--   [NOTES=...] [PREVIOUS_FEED=old-feed.json] [SIGNING_KEY=~/path/to/key]
--   [ALLOW_DIRTY=1]  (pack archives whose binary says it was built dirty;
--                     refused by default)
--   boggart --eval tools/release_pack.lua
--
-- Writes into DIST and prints what it wrote. It signs only with a key file
-- on this machine named by SIGNING_KEY, and uploads nothing.
local function env(k, d) local v = os.getenv(k); if v == nil or v == "" then return d end; return v end
local dir = assert(env("DIST"), "DIST: the directory holding the archives")
local tag = assert(env("TAG"), "TAG: the release tag, e.g. v0.3.0")
local prev = env("PREVIOUS_FEED")
local previous
if prev then local f = io.open(prev, "rb"); if f then previous = f:read("a"); f:close() end end
local written = require("release").pack({
  dir = dir, tag = tag, repo = env("REPO"), channel = env("CHANNEL", "stable"),
  base_url = env("BASE_URL", ""), notes = env("NOTES"), version = env("VERSION"),
  previous = previous, signing_key = env("SIGNING_KEY"), allow_dirty = env("ALLOW_DIRTY") == "1",
})
for _, p in ipairs(written) do io.write(p, "\n") end
