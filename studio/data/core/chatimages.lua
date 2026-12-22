-- chatimages.lua -- images in the Studio chat (BSTUD-89).
--
-- The wires already carry images (lua/images.lua, BBENCH-29): an attachment
-- or a `read` of a png puts a marker line
--
--   [image sha256=<64 hex> image/png 1234 bytes]
--
-- in the text, and the store under $BOGGART_HOME/images holds the bytes. The
-- transcript showed that marker as a line of hex. This module turns the
-- references an entry carries into thumbnails:
--
--   refs(text)          markers in a text -> {{sha = ..}}
--   paths(text)         image files an image tool says it saved -> {{path = ..}}
--   from_blocks(list)   Anthropic image blocks -> {{data = ..}}
--   thumb(ref, w, h)    -> Image, width, height (scaled to fit w x h) | nil
--   display(text)       the text with each marker shortened to a label
--
-- Thumbnails are decoded once and kept in a small cache: the decode is the
-- cost, and a transcript redraws sixty times a second.
local M = {}

M.CACHE_MAX = 48            -- decoded thumbnails kept
M.FILE_MAX = 32 * 1024 * 1024  -- a saved image larger than this is not decoded

local MARK = "%[image sha256=(%x+) ([%w/%.%-+]+) (%d+) bytes%]"

local function kib(n) return math.max(1, math.ceil(n / 1024)) .. " KiB" end

function M.refs(text)
  local out = {}
  if type(text) ~= "string" or not text:find("[image sha256=", 1, true) then return out end
  local seen = {}
  for sha, mt, n in text:gmatch(MARK) do
    if #sha == 64 and not seen[sha] then
      seen[sha] = true
      out[#out + 1] = { sha = sha:lower(), media_type = mt, bytes = tonumber(n) }
    end
  end
  return out
end

-- display(text) -> text with markers as "[image: image/png, 2 KiB]". The hex
-- is for the model's wire, not for a person reading the transcript.
function M.display(text)
  if type(text) ~= "string" or not text:find("[image sha256=", 1, true) then return text end
  return (text:gsub(MARK, function(_, mt, n)
    return "[image: " .. mt .. ", " .. kib(tonumber(n) or 0) .. "]"
  end))
end

-- paths(text) -> absolute image paths named in a tool's output that exist on
-- disk. Used for generate_image ("Saved /a/b.png, /a/c.png (openai, ...)")
-- and /imagine's notice; a path that is not a file is left out.
function M.paths(text)
  local out = {}
  if type(text) ~= "string" then return out end
  local seen = {}
  for p in text:gmatch("(/[^%s,;()\"']+%.[%a]+)") do
    local ext = p:match("%.([%a]+)$"):lower()
    if (ext == "png" or ext == "jpg" or ext == "jpeg" or ext == "gif") and not seen[p] then
      seen[p] = true
      local info = system.get_file_info(p)
      if info and info.type == "file" then out[#out + 1] = { path = p } end
    end
  end
  return out
end

-- from_blocks(content) -> refs for the image blocks of a message's content
-- (one level, and inside tool_results), decoded from their base64
function M.from_blocks(content)
  local out = {}
  if type(content) ~= "table" then return out end
  local ok, b64 = pcall(require, "b64")
  if not ok then return out end
  local function walk(list)
    for _, b in ipairs(list) do
      if type(b) == "table" then
        if b.type == "image" and type(b.source) == "table" and type(b.source.data) == "string" then
          local data = b64.decode(b.source.data)
          if data then out[#out + 1] = { data = data, media_type = b.source.media_type } end
        elseif b.type == "tool_result" and type(b.content) == "table" then
          walk(b.content)
        end
      end
    end
  end
  walk(content)
  return out
end

-- the bytes a ref names, or nil
function M.bytes(ref)
  if ref.data then return ref.data end
  if ref.sha then
    local ok, I = pcall(require, "images")
    if ok and I then return (I.get(ref.sha)) end
    return nil
  end
  if ref.path then
    local info = system.get_file_info(ref.path)
    if not info or info.type ~= "file" or (info.size or 0) > M.FILE_MAX then return nil end
    local f = io.open(ref.path, "rb")
    if not f then return nil end
    local data = f:read("a"); f:close()
    return data
  end
end

-- in-memory refs get a serial, not their table address: an address is
-- reused once the table is collected, and would hand back another's picture
local serial = 0
local function key(ref, w, h)
  if ref.data and not ref._id then serial = serial + 1; ref._id = serial end
  local id = ref.sha or ref.path or (ref._id and ("data:" .. ref._id))
  return id and (id .. "@" .. w .. "x" .. h) or nil
end

local cache, order = {}, {}

-- thumb(ref, max_w, max_h) -> Image, w, h | nil. A failed decode is cached as
-- false, so a broken file is read once, not every frame.
function M.thumb(ref, max_w, max_h)
  max_w, max_h = math.max(1, math.floor(max_w)), math.max(1, math.floor(max_h))
  local k = key(ref, max_w, max_h)
  if not k then return nil end
  local hit = cache[k]
  if hit ~= nil then
    if not hit then return nil end
    return hit.img, hit.w, hit.h
  end
  local data = M.bytes(ref)
  local img
  if data and renderer.image_from_bytes then
    local ok, im = pcall(renderer.image_from_bytes, data, max_w, max_h)
    if ok then img = im end
  end
  if img then
    local w, h = img:size()
    cache[k] = { img = img, w = w, h = h }
  else
    cache[k] = false
  end
  order[#order + 1] = k
  if #order > M.CACHE_MAX then cache[table.remove(order, 1)] = nil end
  if not img then return nil end
  return cache[k].img, cache[k].w, cache[k].h
end

-- clipboard() -> bytes, media type | nil: an image on the system clipboard,
-- checked by its magic number (a mime type is only the owner's claim)
function M.clipboard()
  if not system.get_clipboard_image then return nil end
  local ok, data = pcall(system.get_clipboard_image)
  if not ok or type(data) ~= "string" or data == "" then return nil end
  local okI, I = pcall(require, "images")
  local mt = okI and I.media_type(data) or nil
  if not mt then return nil end
  return data, mt
end

return M
