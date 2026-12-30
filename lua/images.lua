-- images.lua -- images in the conversation (BBENCH-29).
--
-- The transcript holds Anthropic image blocks,
--
--   { type = "image", source = { type = "base64", media_type = "image/png", data = <base64> } }
--
-- in a user message (an attached image) or inside a tool_result's content
-- (what `read` returns for a png, jpeg, gif or webp). The wire adapters
-- translate them at the boundary only (lua/api.lua): OpenAI chat takes an
-- image_url part, Responses an input_image item, and a provider that takes
-- no images gets a text placeholder in the request (the transcript keeps the
-- image).
--
-- Image bytes are stored once by their sha256 under $BOGGART_HOME/images/.
-- A tool result or a prompt names a stored image with a marker line,
--
--   [image sha256=<64 hex> image/png 1234 bytes]
--
-- which resolve()/resolve_result() turn into the image block. Only bytes
-- something stored (read, an attachment, /image) are in the store, so a
-- marker cannot pull in any other file.
--
-- The store is shared by every session of this user, and a tool result can
-- carry text from anywhere (a web page, a gh comment, bash output), so a
-- marker alone is not enough: a sha seen in one thread must not open
-- another thread's image. A marker resolves for a session only when that
-- session produced it (BMUX-299): a put this process made moments ago that no
-- session has claimed yet (read, an attachment and /image put the bytes just
-- before their marker reaches the loop), or an image already in the
-- session's own transcript.
--
-- A stored session keeps each image as a reference to the store, not its
-- base64 (BMUX-299): pack() before the store writes a transcript, unpack()
-- after it reads one. An image the store has since dropped comes back as a
-- text line saying so.
local M = {}

M.MAX = 5 * 1024 * 1024   -- bytes in one image (the Anthropic API's limit)
M.EXT = { png = "image/png", jpg = "image/jpeg", jpeg = "image/jpeg", gif = "image/gif", webp = "image/webp" }
M.MARKERS_MAX = 8         -- images resolved from one text
-- The store under $BOGGART_HOME/images is a cache of what read, attachments
-- and /image saw, not an archive: past STORE_MAX bytes the least recently
-- used images go (BMUX-299). A marker naming one that went resolves to
-- nothing, as a marker naming bytes nobody stored does.
M.STORE_MAX = 256 * 1024 * 1024
M.TMP_STALE_S = 3600      -- a put's .tmp left by a crash goes after this long
-- A put not claimed by a session within this long is no longer claimable: its
-- marker went nowhere (a composer attachment that was never sent).
M.FRESH_S = 600
-- What one image costs in a request, for the context estimate (BMUX-299):
-- Anthropic bills about width * height / 750 tokens after scaling the long
-- edge down to 1568 px, and resizes anything that would cost more than
-- about 1600. An image whose size cannot be read is counted at that cap.
M.TOKENS_PER_PIXEL = 1 / 750
M.LONG_EDGE_MAX = 1568
M.TOKENS_MAX = 1600

-- media_type(bytes) -> "image/png" | ... | nil, from the magic number
function M.media_type(data)
  if type(data) ~= "string" then return nil end
  if data:sub(1, 8) == "\137PNG\r\n\26\n" then return "image/png" end
  if data:sub(1, 3) == "\255\216\255" then return "image/jpeg" end
  if data:sub(1, 6) == "GIF87a" or data:sub(1, 6) == "GIF89a" then return "image/gif" end
  if data:sub(1, 4) == "RIFF" and data:sub(9, 12) == "WEBP" then return "image/webp" end
  return nil
end

-- is_image_path(path) -> media type by extension | nil
function M.is_image_path(path)
  local ext = tostring(path or ""):match("%.([%w]+)$")
  return ext and M.EXT[ext:lower()] or nil
end

local function sha256(data)
  local okh, h = pcall(require, "hash_c")
  if okh and type(h) == "table" and h.sha256 then return h.sha256(data) end
  return nil
end

function M.dir() return (bog.userdir or ".") .. "/images" end

-- store_max() -> bytes the store may hold: BOGGART_IMAGES_MAX_BYTES, else
-- STORE_MAX; 0 or less means no cap
function M.store_max()
  local v = tonumber(os.getenv("BOGGART_IMAGES_MAX_BYTES") or "")
  return v or M.STORE_MAX
end

-- touch(path): the file was used now, so gc keeps it over older ones
local function touch(path)
  local now = os.time()
  pcall(function() require("uv").fs_utime(path, now, now) end)
end

-- gc(max?, keep?) -> {removed, bytes, kept_bytes}. Drops the least recently
-- used images (by mtime, which put and get refresh) until the store is at
-- most `max` bytes; `keep` (a sha) is never dropped, so the image a put just
-- wrote survives even when it alone is over the cap. Only names the store
-- wrote are touched: 64 hex digits, and their stale .tmp files.
function M.gc(max, keep)
  max = max or M.store_max()
  local dir = M.dir()
  local names = sys.listdir(dir)
  local res = { removed = 0, bytes = 0, kept_bytes = 0 }
  if type(names) ~= "table" then return res end
  local now, files = os.time(), {}
  for _, name in ipairs(names) do
    local path = dir .. "/" .. name
    if #name == 64 and name:match("^%x+$") then
      local kind, mtime, size = sys.stat(path)
      if kind == "file" then
        files[#files + 1] = { name = name, path = path, mtime = mtime or 0, size = size or 0 }
        res.bytes = res.bytes + (size or 0)
      end
    elseif #(name:match("^(%x+)%.[%d%.]*tmp$") or "") == 64 then
      local kind, mtime = sys.stat(path)
      if kind == "file" and now - (mtime or now) >= M.TMP_STALE_S then os.remove(path) end
    end
  end
  local total = res.bytes
  if max > 0 and total > max then
    table.sort(files, function(a, b)
      if a.mtime ~= b.mtime then return a.mtime < b.mtime end
      return a.name < b.name
    end)
    for _, f in ipairs(files) do
      if total <= max then break end
      if f.name ~= keep and os.remove(f.path) then
        total = total - f.size
        res.removed = res.removed + 1
      end
    end
  end
  res.kept_bytes = total
  return res
end

-- puts not yet claimed by a session: sha -> {n = puts, t = last put}
local fresh = {}
-- sess -> {[sha] = true}: what each live session produced or holds
local owned = setmetatable({}, { __mode = "k" })
-- image block -> sha of its bytes, so pack and the transcript scan decode
-- each block once
local block_sha = setmetatable({}, { __mode = "k" })

local function mark_fresh(sha)
  local now = os.time()
  for k, v in pairs(fresh) do if now - v.t > M.FRESH_S then fresh[k] = nil end end
  local e = fresh[sha]
  if e then e.n, e.t = e.n + 1, now else fresh[sha] = { n = 1, t = now } end
end

local function claim_fresh(sha)
  local e = fresh[sha]
  if not e or os.time() - e.t > M.FRESH_S then fresh[sha] = nil; return false end
  e.n = e.n - 1
  if e.n <= 0 then fresh[sha] = nil end
  return true
end

-- store(bytes) -> sha, media_type | nil, code, why: the bytes in the store,
-- with no claim to them (pack keeps a transcript's own images this way).
-- may_yield: the caller lets other actors run while the file is written, so
-- the write goes to the threadpool when there is an actor to wait in.
local store_seq = 0
local function store(data, may_yield)
  if type(data) ~= "string" then return nil, "validation", "no image bytes" end
  if #data > M.MAX then return nil, "too_large", "image is over 5 MB (" .. #data .. " bytes)" end
  local mt = M.media_type(data)
  if not mt then return nil, "unsupported", "not a png, jpeg, gif or webp image" end
  local sha = sha256(data)
  if not sha then return nil, "unavailable", "no sha256 in this build" end
  local dir = M.dir()
  if not sys.mkdir_p(dir) then return nil, "capability", "cannot create " .. dir end
  pcall(sys.chmod, dir, 448)   -- 0700, by a syscall: this runs on the serve loop
  local path = dir .. "/" .. sha
  if sys.stat(path) ~= "file" then
    -- a name of its own: two actors may be writing the same image
    store_seq = store_seq + 1
    local tmp = path .. "." .. require("uv").os_getpid() .. "." .. store_seq .. ".tmp"
    local function write() return sys.work("write_file", tmp, data) end
    local okw
    if may_yield then okw = write() else okw = require("work").atomic(write) end
    if not okw then os.remove(tmp); return nil, "capability", "cannot write " .. path end
    os.rename(tmp, path)
    -- the store only grows here, so this is where it is held to its cap
    pcall(M.gc, M.store_max(), sha)
  else
    touch(path)
  end
  return sha, mt
end

-- put(bytes, may_yield?) -> sha, media_type | nil, code, why. The next marker
-- naming the sha may be claimed by whichever session it reaches first.
function M.put(data, may_yield)
  local sha, mt, why = store(data, may_yield)
  if sha then mark_fresh(sha) end
  return sha, mt, why
end

-- get(sha) -> bytes, media_type | nil
function M.get(sha)
  if type(sha) ~= "string" or not sha:match("^%x+$") or #sha ~= 64 then return nil end
  local path = M.dir() .. "/" .. sha:lower()
  local f = io.open(path, "rb")
  if not f then return nil end
  local data = f:read("a"); f:close()
  local mt = M.media_type(data)
  if not mt or sha256(data) ~= sha:lower() then return nil end
  touch(path)
  return data, mt
end

-- block(bytes, media_type, sha?) -> the Anthropic image block
function M.block(data, mt, sha)
  local b = { type = "image", source = { type = "base64", media_type = mt or M.media_type(data),
    data = require("b64").encode(data) } }
  block_sha[b] = sha or sha256(data)
  return b
end

-- sha_of(image block) -> sha256 of its bytes | nil, and the bytes when they
-- had to be decoded
local function sha_of(b)
  local hit = block_sha[b]
  if hit then return hit end
  local src = type(b) == "table" and type(b.source) == "table" and b.source or {}
  if src.type ~= "base64" or type(src.data) ~= "string" then return nil end
  local okd, raw = pcall(require("b64").decode, src.data)
  if not okd or not raw then return nil end
  local sha = sha256(raw)
  block_sha[b] = sha
  return sha, raw
end
M.sha_of = sha_of

-- size(bytes) -> width, height | nil, read from the header of a png, gif,
-- webp or jpeg. Only the first bytes are needed (a jpeg's frame header may
-- follow up to 64 KB of metadata).
function M.size(d)
  if type(d) ~= "string" then return nil end
  local u = string.unpack
  if d:sub(1, 8) == "\137PNG\r\n\26\n" and #d >= 24 and d:sub(13, 16) == "IHDR" then
    return u(">I4", d, 17), u(">I4", d, 21)
  end
  if (d:sub(1, 6) == "GIF87a" or d:sub(1, 6) == "GIF89a") and #d >= 10 then
    return u("<I2", d, 7), u("<I2", d, 9)
  end
  if d:sub(1, 4) == "RIFF" and d:sub(9, 12) == "WEBP" and #d >= 30 then
    local chunk = d:sub(13, 16)
    if chunk == "VP8X" then
      return u("<I3", d, 25) + 1, u("<I3", d, 28) + 1
    elseif chunk == "VP8 " and d:sub(24, 26) == "\157\1\42" then
      return u("<I2", d, 27) & 0x3fff, u("<I2", d, 29) & 0x3fff
    elseif chunk == "VP8L" and d:byte(21) == 0x2f then
      local b = u("<I4", d, 22)
      return (b & 0x3fff) + 1, ((b >> 14) & 0x3fff) + 1
    end
    return nil
  end
  if d:sub(1, 3) == "\255\216\255" then
    local i = 3
    while i + 8 <= #d do
      if d:byte(i) ~= 0xFF then return nil end
      local m = d:byte(i + 1)
      if m == 0xFF then i = i + 1   -- fill byte
      elseif (m >= 0xC0 and m <= 0xCF) and m ~= 0xC4 and m ~= 0xC8 and m ~= 0xCC then
        return u(">I2", d, i + 7), u(">I2", d, i + 5)
      elseif m == 0x01 or (m >= 0xD0 and m <= 0xD9) then i = i + 2
      else i = i + 2 + u(">I2", d, i + 2) end
    end
  end
  return nil
end

-- tokens_for(width, height) -> estimated request tokens for one image
function M.tokens_for(w, h)
  if not (w and h and w > 0 and h > 0) then return M.TOKENS_MAX end
  local long = math.max(w, h)
  if long > M.LONG_EDGE_MAX then
    local s = M.LONG_EDGE_MAX / long
    w, h = w * s, h * s
  end
  return math.max(1, math.min(M.TOKENS_MAX, math.ceil(w * h * M.TOKENS_PER_PIXEL)))
end

-- block_tokens(image block) -> estimated request tokens. Remembered per
-- block table, since the estimate runs on every request of a conversation.
local tok_cache = setmetatable({}, { __mode = "k" })
function M.block_tokens(b)
  if type(b) ~= "table" then return M.TOKENS_MAX end
  local hit = tok_cache[b]
  if hit then return hit end
  local src = type(b.source) == "table" and b.source or {}
  local n = M.TOKENS_MAX
  if src.type == "base64" and type(src.data) == "string" then
    -- 87384 base64 characters are 65538 bytes: enough for any header
    local okd, head = pcall(require("b64").decode, src.data:sub(1, 87384))
    if okd and head then n = M.tokens_for(M.size(head)) end
  end
  tok_cache[b] = n
  return n
end

function M.marker(sha, mt, bytes)
  return string.format("[image sha256=%s %s %d bytes]", sha, mt, bytes)
end

-- load_file(path) -> marker text | nil, code, why. Refuses over MAX before
-- reading a byte.
function M.load_file(path)
  local kind, _, size = sys.stat(path)
  if kind ~= "file" then return nil, "capability", "cannot read " .. tostring(path) .. ": not a file" end
  if (size or 0) > M.MAX then
    return nil, "too_large", "image " .. path .. " is over 5 MB (" .. tostring(size) .. " bytes); images on the wire are capped at 5 MB"
  end
  local f = io.open(path, "rb")
  if not f then return nil, "capability", "cannot read " .. path end
  local data = f:read("a"); f:close()
  local sha, mt_or_code, why = M.put(data)
  if not sha then return nil, mt_or_code, why end
  return M.marker(sha, mt_or_code, #data), mt_or_code, #data
end

-- in_transcript(sess, sha) -> whether an image with these bytes is already
-- in the session's messages (a user message or a tool result)
local function in_transcript(sess, sha)
  local function scan(content)
    if type(content) ~= "table" then return false end
    for _, b in ipairs(content) do
      if type(b) == "table" then
        if b.type == "image" and sha_of(b) == sha then return true end
        if b.type == "tool_result" and scan(b.content) then return true end
      end
    end
    return false
  end
  for _, m in ipairs(type(sess) == "table" and type(sess.messages) == "table" and sess.messages or {}) do
    if type(m) == "table" and scan(m.content) then return true end
  end
  return false
end

-- may(sess, sha) -> whether this session produced the image (see the top)
local function may(sess, sha)
  local mine = sess and owned[sess]
  if mine and mine[sha] then return true end
  -- the transcript first, so a session that already holds the image does not
  -- use up a claim another session's marker is waiting for
  local yes = (sess ~= nil and in_transcript(sess, sha)) or claim_fresh(sha)
  if yes and sess then
    if not mine then mine = {}; owned[sess] = mine end
    mine[sha] = true
  end
  return yes
end

-- blocks named by markers in a text -> {image blocks}
local function marked(text, sess)
  local out = {}
  if type(text) ~= "string" or not text:find("[image sha256=", 1, true) then return out end
  local seen = {}
  for hex in text:gmatch("%[image sha256=(%x+) [^%]\n]*%]") do
    local sha = hex:lower()
    if not seen[sha] and #out < M.MARKERS_MAX and #sha == 64 then
      seen[sha] = true
      if sys.stat(M.dir() .. "/" .. sha) == "file" and may(sess, sha) then
        local data, mt = M.get(sha)
        if data then out[#out + 1] = M.block(data, mt, sha) end
      end
    end
  end
  return out
end

-- claim(text, sess) -> {sha...}: the images a marker in `text` names that
-- `sess` may have, claimed for it as resolve() would claim them. grant(sess,
-- sha) records one as that session's. A session whose turn runs on a worker
-- actor (workers.session_turn) has its claims made here, where the put that
-- made them fresh happened (an attachment, a `read` run on main), and granted
-- to its copy of the session in the actor's state, which saw no put.
function M.claim(text, sess)
  local out = {}
  if type(text) ~= "string" or not text:find("[image sha256=", 1, true) then return out end
  local seen = {}
  for hex in text:gmatch("%[image sha256=(%x+) [^%]\n]*%]") do
    local sha = hex:lower()
    if not seen[sha] and #out < M.MARKERS_MAX and #sha == 64 then
      seen[sha] = true
      if sys.stat(M.dir() .. "/" .. sha) == "file" and may(sess, sha) then out[#out + 1] = sha end
    end
  end
  return out
end

function M.grant(sess, sha)
  if type(sess) ~= "table" or type(sha) ~= "string" then return end
  local mine = owned[sess]
  if not mine then mine = {}; owned[sess] = mine end
  mine[sha:lower()] = true
end

-- resolve(text, sess?) -> text unchanged, or {text block, image blocks...}.
-- Only images `sess` produced are resolved; with no session, only a put this
-- process made that nothing has claimed.
function M.resolve(text, sess)
  local imgs = marked(text, sess)
  if #imgs == 0 then return text end
  local content = { { type = "text", text = text } }
  for _, b in ipairs(imgs) do content[#content + 1] = b end
  return content
end
M.resolve_result = M.resolve

-- ---- stored sessions ----------------------------------------------------------

local function map_content(content, fn)
  local out, changed = {}, false
  for i, b in ipairs(content) do
    local nb = b
    if type(b) == "table" and b.type == "image" then
      nb = fn(b)
    elseif type(b) == "table" and b.type == "tool_result" and type(b.content) == "table" then
      local inner, ch = map_content(b.content, fn)
      if ch then
        nb = {}
        for k, v in pairs(b) do nb[k] = v end
        nb.content = inner
      end
    end
    if nb ~= b then changed = true end
    out[i] = nb
  end
  return out, changed
end

local function map_messages(messages, fn)
  if type(messages) ~= "table" then return messages end
  local out, any = {}, false
  for i, m in ipairs(messages) do
    out[i] = m
    if type(m) == "table" and type(m.content) == "table" then
      local c, ch = map_content(m.content, fn)
      if ch then
        local mm = {}
        for k, v in pairs(m) do mm[k] = v end
        mm.content = c
        out[i] = mm
        any = true
      end
    end
  end
  return any and out or messages
end

-- pack(messages) -> the messages to store: each base64 image becomes
--   { type = "image", source = { type = "store", sha256, media_type, bytes } }
-- with its bytes kept in the image store. The live messages are not touched
-- (only what changes is copied). An image the store refuses keeps its bytes.
function M.pack(messages)
  return map_messages(messages, function(b)
    local src = type(b.source) == "table" and b.source or {}
    if src.type ~= "base64" or type(src.data) ~= "string" then return b end
    local sha, raw = sha_of(b)
    if not sha then return b end
    if sys.stat(M.dir() .. "/" .. sha) ~= "file" then
      if not raw then
        local okd, r = pcall(require("b64").decode, src.data)
        raw = okd and r or nil
      end
      if not raw or store(raw) ~= sha then return b end
    end
    return { type = "image", source = { type = "store", sha256 = sha, media_type = src.media_type,
      bytes = (#src.data * 3) // 4 - (src.data:match("(=*)$") or ""):len() } }
  end)
end

-- unpack(messages) -> the messages with each stored reference back as a
-- base64 image block, or, when the store no longer has it, a text block
-- naming what was there
function M.unpack(messages)
  return map_messages(messages, function(b)
    local src = type(b.source) == "table" and b.source or {}
    if src.type ~= "store" then return b end
    local data, mt = M.get(src.sha256)
    if data then return M.block(data, mt, tostring(src.sha256):lower()) end
    return { type = "text", text = string.format("[image sha256=%s %s %s bytes: no longer in the image store]",
      tostring(src.sha256), tostring(src.media_type or "image"), tostring(src.bytes or "?")) }
  end)
end

-- ---- the wire boundary --------------------------------------------------------

-- Does this request's provider take images? route.images (catalog) says so
-- explicitly; DeepSeek's Anthropic-compatible endpoint and local ds4 ignore
-- image content (see api.lua's provider notes); BOGGART_NO_IMAGES=1 forces
-- the placeholder everywhere.
function M.takes_images(w, model, rt)
  if os.getenv("BOGGART_NO_IMAGES") == "1" then return false end
  if type(rt) == "table" and rt.images ~= nil then return rt.images == true end
  local m = tostring(model or ""):lower()
  if m:find("deepseek", 1, true) or m:find("ds4", 1, true) then return false end
  return true
end

function M.placeholder(b)
  local src = type(b) == "table" and type(b.source) == "table" and b.source or {}
  local n = type(src.data) == "string" and (#src.data * 3) // 4 or 0
  return { type = "text", text = string.format("[image: %s, about %d bytes; this model does not take images]",
    tostring(src.media_type or "image"), n) }
end

local function has_image(content)
  if type(content) ~= "table" then return false end
  for _, b in ipairs(content) do
    if type(b) == "table" then
      if b.type == "image" then return true end
      if b.type == "tool_result" and has_image(b.content) then return true end
    end
  end
  return false
end
M.has_image = has_image

local function strip_content(content)
  local out = {}
  for i, b in ipairs(content) do
    if type(b) == "table" and b.type == "image" then
      out[i] = M.placeholder(b)
    elseif type(b) == "table" and b.type == "tool_result" and has_image(b.content) then
      local nb = {}
      for k, v in pairs(b) do nb[k] = v end
      nb.content = strip_content(b.content)
      out[i] = nb
    else
      out[i] = b
    end
  end
  return out
end

-- strip(messages) -> messages with every image a text placeholder (copies
-- only what changes; the transcript is never touched)
function M.strip(messages)
  local out = {}
  for i, m in ipairs(messages or {}) do
    if type(m) == "table" and has_image(m.content) then
      local mm = {}
      for k, v in pairs(m) do mm[k] = v end
      mm.content = strip_content(m.content)
      out[i] = mm
    else
      out[i] = m
    end
  end
  return out
end

-- data_url(block) -> "data:<media>;base64,<data>"
function M.data_url(b)
  local src = type(b) == "table" and type(b.source) == "table" and b.source or {}
  return "data:" .. tostring(src.media_type or "image/png") .. ";base64," .. tostring(src.data or "")
end

-- images(content) -> the image blocks of a content list (one level, and
-- inside tool_results)
function M.images_in(content)
  local out = {}
  if type(content) ~= "table" then return out end
  for _, b in ipairs(content) do
    if type(b) == "table" and b.type == "image" then out[#out + 1] = b end
  end
  return out
end

return M
