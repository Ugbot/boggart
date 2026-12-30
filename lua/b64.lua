-- b64.lua -- standard base64 (RFC 4648, with padding) for image blocks on the
-- wire (BBENCH-29) and binary attachments on a thread prompt (BMUX-219).
-- The Lua here works in 3-byte groups with one table.concat per call.
local M = {}

local ALPHA = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/"
local ENC, DEC = {}, {}
for i = 0, 63 do
  local c = ALPHA:sub(i + 1, i + 1)
  ENC[i] = c; DEC[c:byte()] = i
end

function M.encode(s)
  local out, n = {}, #s
  local k = 0
  for i = 1, n - 2, 3 do
    local a, b, c = s:byte(i, i + 2)
    local v = (a << 16) | (b << 8) | c
    k = k + 1
    out[k] = ENC[v >> 18] .. ENC[(v >> 12) & 63] .. ENC[(v >> 6) & 63] .. ENC[v & 63]
  end
  local rest = n % 3
  if rest == 1 then
    local a = s:byte(n)
    out[k + 1] = ENC[a >> 2] .. ENC[(a & 3) << 4] .. "=="
  elseif rest == 2 then
    local a, b = s:byte(n - 1, n)
    local v = (a << 8) | b
    out[k + 1] = ENC[v >> 10] .. ENC[(v >> 4) & 63] .. ENC[(v & 15) << 2] .. "="
  end
  return table.concat(out)
end

-- decode(s) -> bytes | nil, why. Whitespace is ignored; anything else that
-- is not base64 is refused.
function M.decode(s)
  if type(s) ~= "string" then return nil, "not a string" end
  s = s:gsub("%s+", "")
  if #s % 4 ~= 0 then return nil, "base64 length is not a multiple of 4" end
  local out, k = {}, 0
  local n = #s
  for i = 1, n, 4 do
    local c1, c2, c3, c4 = s:byte(i, i + 3)
    local a, b = DEC[c1], DEC[c2]
    if a == nil or b == nil then return nil, "invalid base64" end
    local last = i + 3 == n
    if c3 == 61 and c4 == 61 and last then
      k = k + 1; out[k] = string.char(((a << 2) | (b >> 4)) & 255)
    elseif c4 == 61 and last then
      local c = DEC[c3]
      if c == nil then return nil, "invalid base64" end
      k = k + 1; out[k] = string.char(((a << 2) | (b >> 4)) & 255, ((b << 4) | (c >> 2)) & 255)
    else
      local c, d = DEC[c3], DEC[c4]
      if c == nil or d == nil then return nil, "invalid base64" end
      local v = (a << 18) | (b << 12) | (c << 6) | d
      k = k + 1; out[k] = string.char(v >> 16, (v >> 8) & 255, v & 255)
    end
  end
  return table.concat(out)
end

-- In C where the build has it (src/lhash.c): this runs on the serve loop, and
-- the Lua above takes over a second for a 5 MB image (BMUX-300).
M.lua_encode, M.lua_decode = M.encode, M.decode
local okc, C = pcall(require, "hash_c")
if okc and type(C) == "table" and C.b64encode then M.encode, M.decode = C.b64encode, C.b64decode end

return M
