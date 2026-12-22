-- images_store.lua -- the image store's cap and gc, and image tokens in the
-- context estimate (BMUX-299), in process:
--
--   * size() reads width and height from png, gif, webp (VP8X, VP8, VP8L)
--     and jpeg headers; tokens_for() is w*h/750 after the long edge is scaled
--     to 1568, capped at 1600, and 1600 when the size is unknown
--   * window.tokens() counts an image block by those tokens, in a user
--     message and inside a tool_result, not as 0
--   * past BOGGART_IMAGES_MAX_BYTES, a put drops the least recently used
--     images (get and put refresh them), never the one it just wrote, never
--     a file the store did not name; a stale .tmp goes
local passed, failed = 0, 0
local function ok(cond, name)
  if cond then passed = passed + 1 else failed = failed + 1; io.write("FAIL: ", name, "\n") end
end
local function eq(a, b, name)
  ok(a == b, string.format("%s (got %s, want %s)", name, tostring(a), tostring(b)))
end

bog.userdir = os.tmpname() .. "_boggart_imgstore"
sys.mkdir_p(bog.userdir)

local I = require("images")
local W = require("window")
local B64 = require("b64")
local uv = require("uv")
local p = string.pack

-- ---- sizes -----------------------------------------------------------------------
local function png(w, h, pad)
  return "\137PNG\r\n\26\n" .. p(">I4", 13) .. "IHDR" .. p(">I4>I4", w, h) .. "\8\2\0\0\0" .. (pad or "")
end
local pw, ph = I.size(png(640, 480))
eq(pw, 640, "png width"); eq(ph, 480, "png height")
local fx = io.open("tests/fixtures/x.png", "rb"); local xpng = fx:read("a"); fx:close()
local xw, xh = I.size(xpng)
ok(xw == 1 and xh == 1, "the 1x1 fixture reads as 1x1")
local gw, gh = I.size("GIF89a" .. p("<I2<I2", 320, 200) .. "\0\0\0")
ok(gw == 320 and gh == 200, "gif size")
local function riff(chunk, body) return "RIFF" .. p("<I4", 4 + 8 + #body) .. "WEBP" .. chunk .. p("<I4", #body) .. body end
local vw, vh = I.size(riff("VP8X", "\0\0\0\0" .. p("<I3", 1023) .. p("<I3", 767)))
ok(vw == 1024 and vh == 768, "webp VP8X size")
local lw, lh = I.size(riff("VP8 ", "\0\0\0" .. "\157\1\42" .. p("<I2<I2", 800, 600) .. "\0\0"))
ok(lw == 800 and lh == 600, "webp VP8 size")
local bits = (300 - 1) | ((150 - 1) << 14)
local kw, kh = I.size(riff("VP8L", "\47" .. p("<I4", bits) .. "\0\0\0\0\0"))
ok(kw == 300 and kh == 150, "webp VP8L size")
-- a jpeg with an APP0 segment before its frame header
local jpeg = "\255\216" .. "\255\224" .. p(">I2", 16) .. "JFIF\0" .. string.rep("\0", 9)
  .. "\255\192" .. p(">I2", 17) .. "\8" .. p(">I2>I2", 1080, 1920) .. string.rep("\0", 12)
local jw, jh = I.size(jpeg)
ok(jw == 1920 and jh == 1080, "jpeg size from its SOF0 after an APP0 (got " .. tostring(jw) .. "x" .. tostring(jh) .. ")")
eq(I.size("not an image"), nil, "no size for other bytes")

-- ---- tokens ----------------------------------------------------------------------
eq(I.tokens_for(1000, 1000), 1334, "1000x1000 is about 1334 tokens")
eq(I.tokens_for(200, 200), 54, "a small image costs little")
eq(I.tokens_for(4000, 3000), 1600, "a large one is scaled and capped")
eq(I.tokens_for(nil, nil), 1600, "an unknown size counts at the cap")

local blk = I.block(png(1000, 1000, string.rep("\0", 5000)), "image/png")
eq(I.block_tokens(blk), 1334, "block_tokens reads the base64 header")
local user = { role = "user", content = { { type = "text", text = "" }, blk } }
ok(W.tokens(user) >= 1334, "an image in a user message counts its tokens (got " .. W.tokens(user) .. ")")
local tr = { role = "user", content = { { type = "tool_result", tool_use_id = "t1",
  content = { { type = "text", text = "" }, I.block(xpng, "image/png") } } } }
ok(W.tokens(tr) >= 1, "an image inside a tool_result counts (got " .. W.tokens(tr) .. ")")
local unknown = { role = "user", content = { { type = "image", source = { type = "url", url = "https://x.invalid/a.png" } } } }
eq(W.tokens(unknown), 1600, "an image the estimate cannot size counts at the cap")

-- ---- the store's cap and gc -------------------------------------------------------
local dir = I.dir()
local function img(n) return png(10, 10, string.rep(string.char(n), 1000)) end   -- ~1029 bytes each
local shas = {}
for n = 1, 4 do shas[n] = assert(I.put(img(n)), "put " .. n) end
-- make the age order explicit: 1 oldest ... 4 newest, then use 1 again
local base = os.time() - 1000
for n = 1, 4 do uv.fs_utime(dir .. "/" .. shas[n], base + n, base + n) end
uv.fs_utime(dir .. "/" .. shas[1], base + 10, base + 10)
local foreign = dir .. "/README"
local fw = assert(io.open(foreign, "wb")); fw:write(string.rep("r", 5000)); fw:close()
local stale = dir .. "/" .. string.rep("a", 64) .. ".tmp"
local sw = assert(io.open(stale, "wb")); sw:write("x"); sw:close()
uv.fs_utime(stale, base - I.TMP_STALE_S, base - I.TMP_STALE_S)

uv.os_setenv("BOGGART_IMAGES_MAX_BYTES", tostring(3 * 1100))
eq(I.store_max(), 3300, "the environment sets the cap")
local s5 = assert(I.put(img(5)))
ok(sys.stat(dir .. "/" .. s5) == "file", "the image just put is kept")
ok(sys.stat(dir .. "/" .. shas[2]) == nil, "the least recently used image is dropped")
ok(sys.stat(dir .. "/" .. shas[1]) == "file", "an older image used since is kept over it")
ok(sys.stat(dir .. "/" .. shas[4]) == "file", "the newest older image is kept")
ok(sys.stat(foreign) == "file", "a file the store did not name is never touched")
ok(sys.stat(stale) == nil, "a stale .tmp is removed")
eq(I.get(shas[2]), nil, "a dropped image no longer resolves")
ok(I.resolve("[image sha256=" .. shas[2] .. " image/png 1029 bytes]") ==
   "[image sha256=" .. shas[2] .. " image/png 1029 bytes]", "its marker stays text")

-- one image over the whole cap is still kept: it is the one in use
uv.os_setenv("BOGGART_IMAGES_MAX_BYTES", "100")
local s6 = assert(I.put(img(6)))
ok(sys.stat(dir .. "/" .. s6) == "file", "an image over the cap by itself survives its own put")
local res = I.gc(100, s6)
eq(res.removed, 0, "nothing else is left to drop")
uv.os_setenv("BOGGART_IMAGES_MAX_BYTES", "0")
eq(I.gc().removed, 0, "a cap of 0 means no cap")
uv.os_unsetenv("BOGGART_IMAGES_MAX_BYTES")
eq(I.store_max(), I.STORE_MAX, "unset, the default cap applies")

io.write(string.format("images_store: %d passed, %d failed\n", passed, failed))
if failed > 0 then os.exit(1) end
