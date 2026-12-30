-- threadattach.lua -- files attached to a thread prompt (BMUX-219).
--
-- POST /threads/:id/prompt takes
--
--   attachments = { {name, content}            -- text
--                 | {name, content_base64} }   -- any bytes
--
-- Each file is stored under the thread's own directory,
-- $BOGGART_HOME/threads/<id>/attachments/ (0700), never in its worktree, so
-- an attachment is not part of the thread's diff and cannot overwrite a file
-- of the repository. The name is reduced to a safe basename and prefixed
-- with a stamp, so nothing a client sends can name a path outside that
-- directory or replace an earlier attachment.
--
-- The model receives every file's path, and the content of a text file
-- inline (up to INLINE_MAX bytes each and INLINE_TOTAL for the prompt; the
-- rest is read from the path). An image (png, jpeg, gif, webp) goes on the
-- prompt's user message as an image block (BBENCH-29), and `read` of its
-- path returns it again.
local M = {}

M.FILES_MAX = 8                 -- attachments on one prompt
M.FILE_MAX = 1024 * 1024        -- bytes in one attachment that is not an image
-- An image may be as large as the wire takes one (lua/images.lua MAX, 5 MB),
-- the cap Studio's composer and /image already use (BMUX-299): holding a
-- screenshot to the text cap refused ordinary retina captures. The prompt
-- total makes room for one such image; base64 of it still fits the serve's
-- 8 MiB request body.
M.IMAGE_MAX = 5 * 1024 * 1024
M.TOTAL_MAX = 5 * 1024 * 1024   -- bytes of attachments on one prompt
M.INLINE_MAX = 64 * 1024        -- bytes of one text file put into the prompt
M.INLINE_TOTAL = 128 * 1024     -- bytes of text put into one prompt
M.NAME_MAX = 80
M.UNOWNED_KEEP_S = 7 * 86400    -- a composer paste no thread owns is kept this long (BMUX-312)

local function valid_id(id) return type(id) == "string" and #id <= 40 and id:match("^t_[2-7a-z]+$") ~= nil end

function M.dir(id)
  if not valid_id(id) then return nil end
  return (bog.userdir or ".") .. "/threads/" .. id .. "/attachments"
end

-- a basename made of [A-Za-z0-9._-], no leading dot, at most NAME_MAX bytes
function M.safe_name(name)
  local s = tostring(name or ""):match("([^/\\]*)$") or ""
  s = s:gsub("[^%w%._%-]", "_"):gsub("^[%._]+", "")
  if #s > M.NAME_MAX then
    local ext = s:match("(%.[%w]+)$") or ""
    if #ext > 12 then ext = "" end
    s = s:sub(1, M.NAME_MAX - #ext) .. ext
  end
  return s ~= "" and s or "attachment"
end

-- the image type of some bytes, from their magic number
function M.image_type(data) return require("images").media_type(data) end

local function is_text(data) return not data:find("%z") and utf8.len(data) ~= nil end

-- check(list) -> {{name, data}} | nil, status, code, why
function M.check(list)
  if type(list) ~= "table" or (next(list) ~= nil and #list == 0) then
    return nil, 400, "bad_request", "`attachments` must be a list"
  end
  if #list > M.FILES_MAX then
    return nil, 413, "too_large", "at most " .. M.FILES_MAX .. " attachments on one prompt"
  end
  local out, total = {}, 0
  for i, a in ipairs(list) do
    if type(a) ~= "table" then return nil, 400, "bad_request", "attachment " .. i .. " must be an object" end
    if a.name ~= nil and type(a.name) ~= "string" then
      return nil, 400, "bad_request", "attachment " .. i .. ": `name` must be a string"
    end
    local data
    if type(a.content) == "string" and a.content_base64 == nil then
      data = a.content
    elseif type(a.content_base64) == "string" and a.content == nil then
      -- refuse before decoding something far over the larger (image) cap
      if #a.content_base64 > (M.IMAGE_MAX * 4) // 3 + 8 then
        return nil, 413, "too_large", "attachment " .. i .. " is over " .. M.IMAGE_MAX .. " bytes"
      end
      local why
      data, why = require("b64").decode(a.content_base64)
      if not data then return nil, 400, "bad_request", "attachment " .. i .. ": " .. tostring(why) end
    else
      return nil, 400, "bad_request", "attachment " .. i .. " needs one of `content` (text) or `content_base64`"
    end
    local cap = M.image_type(data) and M.IMAGE_MAX or M.FILE_MAX
    if #data > cap then
      return nil, 413, "too_large", "attachment " .. i .. " is over " .. cap .. " bytes"
        .. (cap == M.FILE_MAX and " (an image may be up to " .. M.IMAGE_MAX .. ")" or "")
    end
    total = total + #data
    if total > M.TOTAL_MAX then
      return nil, 413, "too_large", "attachments over " .. M.TOTAL_MAX .. " bytes on one prompt"
    end
    out[#out + 1] = { name = M.safe_name(a.name or ("attachment-" .. i)), data = data }
  end
  return out
end

local seq = 0
-- store(id, items) -> {{name, path, bytes, kind = text|image|binary, data}} | nil, why
function M.store(id, items)
  local dir = M.dir(id)
  if not dir then return nil, "invalid thread id" end
  return M.store_at(dir, items, (bog.userdir or ".") .. "/threads/" .. id)
end

-- store_at(dir, items, parent?) -> as store: the files under `dir` (and
-- `parent`, when given) made 0700. The Studio composer keeps its pasted
-- attachments this way (BMUX-219).
function M.store_at(dir, items, parent)
  if not sys.mkdir_p(dir) then return nil, "cannot create " .. dir end
  -- a syscall, not a shell: Studio stores from its frame
  if parent then pcall(sys.chmod, parent, 448) end
  pcall(sys.chmod, dir, 448)
  local out = {}
  for _, it in ipairs(items) do
    seq = seq + 1
    local fname = string.format("%d-%d-%s", os.time(), seq, it.name)
    local path = dir .. "/" .. fname
    -- on the threadpool from a scheduler actor (lua/work.lua), so a large file
    -- on a slow disk does not hold the serve loop; inline anywhere else
    local okw, why = sys.work("write_file", path, it.data)
    if not okw then
      M.remove(out); os.remove(path)
      return nil, "cannot write " .. tostring(why)
    end
    local kind = M.image_type(it.data) and "image" or (is_text(it.data) and "text" or "binary")
    out[#out + 1] = { name = it.name, path = path, bytes = #it.data, kind = kind,
      media_type = M.image_type(it.data), data = it.data }
  end
  return out
end

-- text(prompt, stored, room?, heading?) -> the prompt with the attachments
-- after it; room caps the inline text (what the prompt may still grow by)
function M.text(prompt, stored, room, heading)
  if type(stored) ~= "table" or #stored == 0 then return prompt end
  local parts = { prompt or "", "", heading or "[Attached files: stored with this thread, outside its worktree]" }
  local budget = math.min(M.INLINE_TOTAL, math.max(0, (room or M.INLINE_TOTAL) - 1024 * #stored))
  for _, a in ipairs(stored) do
    local head = string.format("- %s (%d bytes) at %s", a.name, a.bytes, a.path)
    if a.kind == "image" then
      -- under 5 MB it rides on this message as an image block (BBENCH-29)
      local I = require("images")
      local sha, mt = I.put(a.data, true)
      parts[#parts + 1] = head .. ": an image (" .. a.media_type .. ")"
        .. (sha and ("\n" .. I.marker(sha, mt, a.bytes)) or "; read it to see it")
    elseif a.kind == "binary" then
      parts[#parts + 1] = head .. ": binary data"
    else
      local n = math.min(#a.data, M.INLINE_MAX, budget)
      if n <= 0 then
        parts[#parts + 1] = head .. ": text; read it from the path"
      else
        local body = a.data:sub(1, n)
        -- never cut a character in two
        while #body > 0 and utf8.len(body) == nil do body = body:sub(1, -2) end
        budget = budget - #body
        parts[#parts + 1] = head .. (#body < #a.data and (": text, the first " .. #body .. " bytes (read the path for the rest):")
          or ": text:")
        parts[#parts + 1] = "<attachment name=\"" .. a.name .. "\">\n" .. body .. "\n</attachment>"
      end
    end
  end
  return table.concat(parts, "\n")
end

-- purge(id) -> the number of files removed | nil, why. An archived or
-- removed thread's attachments go with it (BMUX-219): the directory holds
-- only the flat files store() wrote, so this removes those entries (a link
-- is removed, never followed) and the directory itself. Nothing outside
-- $BOGGART_HOME/threads/<id>/attachments is touched.
function M.purge(id)
  local dir = M.dir(id)
  if not dir then return nil, "invalid thread id" end
  local names = sys.listdir(dir)
  if type(names) ~= "table" then return 0 end
  local n = 0
  for _, name in ipairs(names) do
    if name ~= "." and name ~= ".." and not name:find("/", 1, true) then
      if os.remove(dir .. "/" .. name) then n = n + 1 end
    end
  end
  os.remove(dir)
  return n
end

-- remove(stored): delete the files a store()/store_at() call wrote, for a
-- prompt that stored them and then was not sent (BMUX-312).
function M.remove(stored)
  local n = 0
  for _, a in ipairs(type(stored) == "table" and stored or {}) do
    if type(a) == "table" and type(a.path) == "string" and os.remove(a.path) then n = n + 1 end
  end
  return n
end

-- prune(dir, max_age_s, now?) -> files removed. For a directory no thread
-- owns (the Studio composer's pastes): drop what store_at() wrote more than
-- max_age_s ago. The age is the stamp store_at() put at the front of the
-- name, so a file this module did not name is never touched, and no stat is
-- needed. Like purge, a link is removed, never followed.
function M.prune(dir, max_age_s, now)
  now = now or os.time()
  local names = type(dir) == "string" and sys.listdir(dir) or nil
  if type(names) ~= "table" then return 0 end
  local n = 0
  for _, name in ipairs(names) do
    local stamp = tonumber(name:match("^(%d+)%-%d+%-[^/]+$") or "")
    if stamp and now - stamp >= max_age_s and os.remove(dir .. "/" .. name) then n = n + 1 end
  end
  return n
end

-- views for a reply: no data
function M.views(stored)
  local out = {}
  for _, a in ipairs(stored or {}) do
    out[#out + 1] = { name = a.name, path = a.path, bytes = a.bytes, kind = a.kind, media_type = a.media_type }
  end
  return out
end

return M
