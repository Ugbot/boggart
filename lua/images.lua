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
-- which resolve()/resolve_result() turn into the image block. Only bytes this
-- process stored (read, an attachment, /image) are in the store, so a marker
-- in a prompt cannot pull in any other file.
local M = {}

M.MAX = 5 * 1024 * 1024   -- bytes in one image (the Anthropic API's limit)
M.EXT = { png = "image/png", jpg = "image/jpeg", jpeg = "image/jpeg", gif = "image/gif", webp = "image/webp" }
M.MARKERS_MAX = 8         -- images resolved from one text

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

-- put(bytes) -> sha, media_type | nil, code, why
function M.put(data)
  if type(data) ~= "string" then return nil, "validation", "no image bytes" end
  if #data > M.MAX then return nil, "too_large", "image is over 5 MB (" .. #data .. " bytes)" end
  local mt = M.media_type(data)
  if not mt then return nil, "unsupported", "not a png, jpeg, gif or webp image" end
  local sha = sha256(data)
  if not sha then return nil, "unavailable", "no sha256 in this build" end
  local dir = M.dir()
  if not sys.mkdir_p(dir) then return nil, "capability", "cannot create " .. dir end
  pcall(os.execute, "chmod 700 '" .. dir:gsub("'", "'\\''") .. "' 2>/dev/null")
  local path = dir .. "/" .. sha
  if sys.stat(path) ~= "file" then
    local f = io.open(path .. ".tmp", "wb")
    if not f then return nil, "capability", "cannot write " .. path end
    f:write(data); f:close()
    os.rename(path .. ".tmp", path)
  end
  return sha, mt
end

-- get(sha) -> bytes, media_type | nil
function M.get(sha)
  if type(sha) ~= "string" or not sha:match("^%x+$") or #sha ~= 64 then return nil end
  local f = io.open(M.dir() .. "/" .. sha:lower(), "rb")
  if not f then return nil end
  local data = f:read("a"); f:close()
  local mt = M.media_type(data)
  if not mt or sha256(data) ~= sha:lower() then return nil end
  return data, mt
end

-- block(bytes, media_type) -> the Anthropic image block
function M.block(data, mt)
  return { type = "image", source = { type = "base64", media_type = mt or M.media_type(data),
    data = require("b64").encode(data) } }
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

-- blocks named by markers in a text -> {image blocks}
local function marked(text)
  local out = {}
  if type(text) ~= "string" or not text:find("[image sha256=", 1, true) then return out end
  local seen = {}
  for sha in text:gmatch("%[image sha256=(%x+) [^%]\n]*%]") do
    if not seen[sha] and #out < M.MARKERS_MAX then
      seen[sha] = true
      local data, mt = M.get(sha)
      if data then out[#out + 1] = M.block(data, mt) end
    end
  end
  return out
end

-- resolve(text) -> text unchanged, or {text block, image blocks...}
function M.resolve(text)
  local imgs = marked(text)
  if #imgs == 0 then return text end
  local content = { { type = "text", text = text } }
  for _, b in ipairs(imgs) do content[#content + 1] = b end
  return content
end
M.resolve_result = M.resolve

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
