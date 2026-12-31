-- jpeg(width, height, "red"|"blue") -> a JPEG of one colour, any size: the pictures
-- of the stand-in browser. Its length is a multiple of three, so its base64 can have
-- more put after it. Every block is one colour: a first one that says which, and
-- the rest all zero bits.
local YCC = { red = { 76, 85, 255 }, blue = { 29, 255, 107 } }
local DC = { [0] = "00", "010", "011", "100", "101", "110", "1110", "11110", "111110" }
local function segment(mark, body) return string.pack(">BBI2", 0xff, mark, #body + 2) .. body end
return function(width, height, colour)
  local bits = {}
  for _, v in ipairs(YCC[colour]) do
    local d = v - 128
    local n = 0
    while math.abs(d) >> n > 0 do n = n + 1 end
    if d < 0 then d = d + (1 << n) - 1 end
    bits[#bits + 1] = DC[n]
    for i = n - 1, 0, -1 do bits[#bits + 1] = tostring(d >> i & 1) end
    bits[#bits + 1] = "0" -- the end of the block
  end
  bits = table.concat(bits)
  local blocks = ((width + 7) // 8) * ((height + 7) // 8)
  local total = (#bits + 9 * (blocks - 1) + 7) // 8
  bits = bits .. ("0"):rep(-#bits % 8)
  local scan = bits:gsub("%d%d%d%d%d%d%d%d", function(b) return string.char(tonumber(b, 2)) end)
  scan = (scan .. ("\0"):rep(total - #scan)):gsub("\xff", "\xff\0")
  local out = "\xff\xd8" .. segment(0xdb, "\0" .. ("\8"):rep(64))
    .. segment(0xc0, string.pack(">BI2I2B", 8, height, width, 3) .. "\1\17\0\2\17\0\3\17\0")
    .. segment(0xc4, "\0" .. string.char(0, 1, 5, 1, 1, 1, 1, 1, 1, 0, 0, 0, 0, 0, 0, 0) .. string.char(0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11))
    .. segment(0xc4, "\16" .. "\1" .. ("\0"):rep(15) .. "\0")
    .. segment(0xda, "\3\1\0\2\0\3\0\0\63\0") .. scan .. "\xff\xd9"
  return out .. ("\0"):rep(-#out % 3)
end
