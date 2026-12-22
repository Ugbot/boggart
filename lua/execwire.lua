-- execwire.lua -- the frames between the code-mode executor pool
-- (lua/execpool.lua) and its `boggart exec-worker` children (BBONE-120).
--
-- A frame is a little-endian u32 length and that many bytes of one encoded
-- value. The value codec is binary rather than JSON because what crosses is
-- Lua data, not JSON: sys.* results are packed argument lists ({n=2, ...}),
-- strings are bytes (a file read need not be UTF-8), and integers must stay
-- integers. Only data crosses: nil, booleans, numbers, strings and tables of
-- those. A function, a userdata or a cycle is refused at encode time, and the
-- decoder checks every length against what is left, so a corrupt or hostile
-- frame is an error, never a read past the end or an unbounded allocation.
local M = {}

M.MAX_FRAME = 64 * 1024 * 1024 -- one frame; larger is a broken peer
M.MAX_DEPTH = 64

local pack, unpack = string.pack, string.unpack

-- json.null and json.array are marker tables; they cross as themselves, so a
-- decoded tool result in the worker still means what it meant here.
local json = require("json")

local function enc(v, out, depth, seen)
  local t = type(v)
  if v == nil then out[#out + 1] = "z"
  elseif v == json.null then out[#out + 1] = "N"
  elseif v == json.array then out[#out + 1] = "A"
  elseif v == true then out[#out + 1] = "t"
  elseif v == false then out[#out + 1] = "f"
  elseif t == "number" then
    if math.type(v) == "integer" then out[#out + 1] = "i" .. pack("<j", v)
    else out[#out + 1] = "d" .. pack("<n", v) end
  elseif t == "string" then out[#out + 1] = "s" .. pack("<s4", v)
  elseif t == "table" then
    if depth >= M.MAX_DEPTH then error("execwire: value nested deeper than " .. M.MAX_DEPTH, 0) end
    if seen[v] then error("execwire: cyclic table", 0) end
    seen[v] = true
    local n = 0
    for _ in next, v do n = n + 1 end
    out[#out + 1] = "T" .. pack("<I4", n)
    for k, x in next, v do
      enc(k, out, depth + 1, seen)
      enc(x, out, depth + 1, seen)
    end
    seen[v] = nil
  else
    error("execwire: cannot send a " .. t, 0)
  end
end

function M.encode(v)
  local out = {}
  enc(v, out, 0, {})
  return table.concat(out)
end

local function dec(s, pos, depth)
  local tag = s:sub(pos, pos)
  if tag == "" then error("execwire: truncated value", 0) end
  pos = pos + 1
  if tag == "z" then return nil, pos
  elseif tag == "N" then return json.null, pos
  elseif tag == "A" then return json.array, pos
  elseif tag == "t" then return true, pos
  elseif tag == "f" then return false, pos
  elseif tag == "i" or tag == "d" then
    if #s - pos + 1 < 8 then error("execwire: truncated number", 0) end
    return unpack(tag == "i" and "<j" or "<n", s, pos)
  elseif tag == "s" then
    if #s - pos + 1 < 4 then error("execwire: truncated string", 0) end
    local len = unpack("<I4", s, pos)
    if len > #s - pos - 3 then error("execwire: string runs past the frame", 0) end
    return s:sub(pos + 4, pos + 3 + len), pos + 4 + len
  elseif tag == "T" then
    if depth >= M.MAX_DEPTH then error("execwire: value nested deeper than " .. M.MAX_DEPTH, 0) end
    if #s - pos + 1 < 4 then error("execwire: truncated table", 0) end
    local n = unpack("<I4", s, pos)
    pos = pos + 4
    -- each entry is at least two tag bytes: a count past that is a lie
    if n > (#s - pos + 1) // 2 then error("execwire: table count runs past the frame", 0) end
    local t = {}
    for _ = 1, n do
      local k, x
      k, pos = dec(s, pos, depth + 1)
      x, pos = dec(s, pos, depth + 1)
      if k == nil or k ~= k then error("execwire: bad table key", 0) end
      t[k] = x
    end
    return t, pos
  end
  error("execwire: unknown tag " .. string.format("%q", tag), 0)
end

function M.decode(s)
  local v, pos = dec(s, 1, 0)
  if pos ~= #s + 1 then error("execwire: trailing bytes after the value", 0) end
  return v
end

-- One frame for `msg`. -> bytes | nil, why
function M.frame(msg)
  local ok, body = pcall(M.encode, msg)
  if not ok then return nil, body end
  if #body > M.MAX_FRAME then return nil, "execwire: frame of " .. #body .. " bytes is over the cap" end
  return pack("<I4", #body) .. body
end

-- Pop one complete frame off `buf`. -> msg, rest | nil, buf (need more) |
-- false, why (the stream is broken and must be dropped)
function M.take(buf)
  if #buf < 4 then return nil, buf end
  local len = unpack("<I4", buf)
  if len > M.MAX_FRAME then return false, "execwire: frame of " .. len .. " bytes is over the cap" end
  if #buf < 4 + len then return nil, buf end
  local ok, msg = pcall(M.decode, buf:sub(5, 4 + len))
  if not ok then return false, msg end
  return msg, buf:sub(5 + len)
end

-- Blocking reads for the worker side, on a Lua file (io.stdin). -> msg |
-- nil (EOF: the parent is gone) ; raises on a broken frame.
function M.read_file(f)
  local head = f:read(4)
  if not head or #head < 4 then return nil end
  local len = unpack("<I4", head)
  if len > M.MAX_FRAME then error("execwire: frame of " .. len .. " bytes is over the cap", 0) end
  local body = len == 0 and "" or f:read(len)
  if not body or #body < len then return nil end
  return M.decode(body)
end

return M
