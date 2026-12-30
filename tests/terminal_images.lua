-- BMUX-330: inline images in the terminal core. Kitty graphics (APC G), sixel
-- (DCS q) and iTerm2 inline files (OSC 1337;File=) are stored with their
-- placement; a renderer reads them back through images()/image_data().
local terminal = require "terminal"
local b64 = require "b64"
local passed = 0
local function check(value, name) assert(value, name); passed = passed + 1 end
local ESC, ST = "\27", "\27\\"
local function kitty(control, payload) return ESC .. "_G" .. control .. (payload and (";" .. payload) or "") .. ST end
local function only(t)
  local list = t:images(); assert(#list == 1, "expected one image, got " .. #list); return list[1]
end
local function pixel(data, w, x, y)
  local i = (y * w + x) * 4 + 1; return { data:byte(i, i + 3) }
end
local function same(a, b) for i = 1, 4 do if a[i] ~= b[i] then return false end end return true end

-- A real 1x1 PNG, and headers only for the sizes the core reads.
local PNG = b64.decode("iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8DwHwAFBQIAX8jx0gAAAABJRU5ErkJggg==")
local function png_header(w, h, padding)
  return "\137PNG\r\n\26\n\0\0\0\13IHDR" .. string.pack(">I4>I4", w, h) .. "\8\6\0\0\0" .. ("\0"):rep(padding or 0)
end
local GIF = "GIF89a" .. string.pack("<I2<I2", 25, 15) .. "\0\0\0"
local JPEG = "\255\216\255\224" .. string.pack(">I2", 16) .. ("J"):rep(14) .. "\255\192" .. string.pack(">I2", 17) .. "\8" .. string.pack(">I2>I2", 30, 50) .. ("\0"):rep(12)

do -- no images, and the device attributes now announce sixel
  local t <close> = terminal.new(20, 5, 10); t:cell_size(10, 20)
  local list, generation = t:images()
  check(#list == 0 and generation == 0, "a fresh terminal has no images")
  t:feed(ESC .. "[c"); check(t:replies() == ESC .. "[?62;4;22c", "DA1 lists sixel (4)")
  check(t:image_data(1) == nil, "unknown serial has no data")
end

do -- kitty: transmit and display raw RGB, reply, cursor after the image
  local t <close> = terminal.new(20, 5, 10); t:cell_size(10, 20)
  t:feed(kitty("a=T,f=24,s=2,v=1,i=5", b64.encode("\255\0\0\0\255\0")))
  check(t:replies() == ESC .. "_Gi=5;OK" .. ST, "kitty a=T replies OK to a named image")
  local g = only(t)
  check(g.format == "rgba" and g.width == 2 and g.height == 1 and g.id == 5, "kitty RGB stored as RGBA")
  check(g.row == 1 and g.col == 1 and g.columns == 1 and g.rows == 1, "placed at the cursor, one cell")
  check(g.display_width == 2 and g.display_height == 1 and g.cell_width == 10 and g.cell_height == 20, "native size in host cells")
  local data = t:image_data(g.serial)
  check(#data == 8 and same(pixel(data, 2, 0, 0), {255, 0, 0, 255}) and same(pixel(data, 2, 1, 0), {0, 255, 0, 255}), "RGB pixels gain opaque alpha")
  local s = t:state(); check(s.row == 1 and s.col == 2, "cursor moves past the image")
  -- quiet and error replies
  t:feed(kitty("a=p,i=99")); check(t:replies() == ESC .. "_Gi=99;ENOENT:no such image" .. ST, "placing a missing image is ENOENT")
  t:feed(kitty("a=p,i=99,q=2")); check(t:replies() == "", "q=2 silences errors")
  t:feed(kitty("a=T,f=24,s=1,v=1,i=6,q=1", "AAAA")); check(t:replies() == "", "q=1 silences OK")
  t:feed(kitty("a=T,t=f,i=7", b64.encode("/nonexistent/boggart/x.png"))); check(t:replies():find("ENOENT", 1, true), "a missing file is ENOENT")
  t:feed(kitty("a=T,o=z,f=24,s=1,v=1,i=8", "AAAA")); check(t:replies():find("EINVAL:bad zlib data", 1, true), "corrupt zlib refused")
  t:feed(kitty("a=T,f=24,s=2,v=2,i=9", "AAAA")); check(t:replies():find("ENODATA", 1, true), "short pixel data refused")
  t:feed(kitty("a=T,f=24,s=1,v=1", "AAAA")); check(t:replies() == "", "an anonymous image gets no reply")
  check(#t:images() == 3, "anonymous and quiet images are placed too")
end

do -- kitty: chunked transmit, then place with c/r and C=1; delete
  local t <close> = terminal.new(20, 6, 10); t:cell_size(10, 20)
  local rgba = ("\1\2\3\255"):rep(4) -- 2x2
  local encoded = b64.encode(rgba)
  t:feed(kitty("a=t,f=32,s=2,v=2,i=7,m=1", encoded:sub(1, 8)))
  check(#t:images() == 0 and t:replies() == "", "nothing happens until the last chunk")
  t:feed(kitty("m=0", encoded:sub(9)))
  check(t:replies() == ESC .. "_Gi=7;OK" .. ST and #t:images() == 0, "a=t stores without placing")
  t:feed(ESC .. "[2;3H" .. kitty("a=p,i=7,p=3,c=4,r=2"))
  local g = only(t)
  check(g.row == 2 and g.col == 3 and g.columns == 4 and g.rows == 2 and g.placement == 3, "c/r set the footprint")
  check(g.display_width == 40 and g.display_height == 40, "c/r stretch the image to the cells")
  check(t:image_data(g.serial) == rgba, "chunks decode to the whole image")
  local s = t:state(); check(s.row == 3 and s.col == 7, "cursor ends right of the last image row")
  t:feed(ESC .. "[5;1H" .. kitty("a=p,i=7,p=3,C=1"))
  check(#t:images() == 1 and t:images()[1].row == 5, "same placement id moves the placement")
  s = t:state(); check(s.row == 5 and s.col == 1, "C=1 leaves the cursor alone")
  t:feed(kitty("a=p,i=7,p=4,C=1")); check(#t:images() == 2, "another placement id adds one")
  t:feed(kitty("a=d,d=i,i=7,p=4")); check(#t:images() == 1 and t:images()[1].placement == 3, "d=i with p deletes one placement")
  t:feed(kitty("a=d,d=i,i=7")); check(#t:images() == 0, "d=i deletes the image's placements")
  t:feed(kitty("a=p,i=7,C=1")); check(#t:images() == 1, "lowercase delete keeps the image data")
  t:replies()
  t:feed(kitty("a=d,d=I,i=7")); t:feed(kitty("a=p,i=7"))
  check(#t:images() == 0 and t:replies():find("ENOENT", 1, true), "uppercase delete frees it")
  t:feed(kitty("a=T,f=24,s=1,v=1", "AAAA") .. kitty("a=T,f=24,s=1,v=1", "AAAA"))
  check(#t:images() == 2, "two anonymous images"); t:feed(kitty("a=d")); check(#t:images() == 0, "d=a clears the screen's images")
end

do -- kitty PNG passes through as file bytes
  local t <close> = terminal.new(20, 5, 10); t:cell_size(10, 20)
  t:feed(kitty("a=T,f=100,i=1", b64.encode(PNG)))
  local g = only(t)
  check(g.format == "png" and g.width == 1 and g.height == 1 and t:image_data(g.serial) == PNG, "PNG kept as sent")
  t:replies(); t:feed(kitty("a=T,f=100,i=2", b64.encode("not a png at all")))
  check(t:replies():find("EBADPNG", 1, true) and #t:images() == 1, "a non-PNG f=100 is refused")
end

do -- sixel: colours, bands, repeats, raster size, cursor below
  local t <close> = terminal.new(20, 5, 10); t:cell_size(10, 20)
  t:feed(ESC .. "[2;4H" .. ESC .. "Pq#1;2;100;0;0#1~~-#2;1;120;50;100#2!3~" .. ST)
  local g = only(t)
  check(g.format == "rgba" and g.width == 3 and g.height == 12, "two bands, widest row three")
  check(g.row == 2 and g.col == 4 and g.columns == 1 and g.rows == 1, "anchored at the cursor")
  local data = t:image_data(g.serial)
  check(same(pixel(data, 3, 0, 0), {255, 0, 0, 255}) and same(pixel(data, 3, 1, 5), {255, 0, 0, 255}), "RGB register")
  check(same(pixel(data, 3, 2, 0), {0, 0, 0, 0}), "undrawn pixels are transparent")
  check(same(pixel(data, 3, 2, 6), {255, 0, 0, 255}) and same(pixel(data, 3, 0, 11), {255, 0, 0, 255}), "HLS 120 is red; repeat fills")
  local s = t:state(); check(s.row == 3 and s.col == 4, "cursor on the row below, same column")
  t:feed(ESC .. "Pq\"1;1;30;45#0@" .. ST)
  local list = t:images(); local r = list[2]
  check(#list == 2 and r.width == 30 and r.height == 45 and r.columns == 3 and r.rows == 3, "raster attributes set the size")
  t:feed(ESC .. "Pq" .. ST); check(#t:images() == 2, "an empty sixel places nothing")
  local before = t:state().row; t:feed(ESC .. "P$q\"p" .. ST); t:replies()
  check(t:state().row == before, "other DCS requests are unaffected")
end

do -- iTerm2 inline files
  local t <close> = terminal.new(20, 5, 10); t:cell_size(10, 20)
  t:feed(ESC .. "]1337;File=name=eC5wbmc=;inline=1;width=3:" .. b64.encode(PNG) .. "\7")
  local g = only(t)
  check(g.format == "png" and g.columns == 3 and g.rows == 2 and g.display_width == 30 and g.display_height == 30, "width in cells keeps the aspect")
  check(t:image_data(g.serial) == PNG, "file bytes kept")
  local s = t:state(); check(s.row == 2 and s.col == 4, "cursor right of the image's last row")
  t:feed(ESC .. "]1337;File=inline=0:" .. b64.encode(PNG) .. "\7"); check(#t:images() == 1, "inline=0 is a download, not shown")
  t:feed(ESC .. "]1337;File=inline=1:" .. b64.encode("plain text") .. "\7"); check(#t:images() == 1, "unknown file types are not shown")
  t:feed(ESC .. "[H" .. ESC .. "]1337;File=inline=1;height=40px:" .. b64.encode(GIF) .. ST)
  local list = t:images()
  check(list[2].format == "gif" and list[2].width == 25 and list[2].height == 15 and list[2].display_height == 40 and list[2].display_width == 66, "GIF size, px height")
  t:feed(ESC .. "]1337;File=inline=1;width=50%;height=1;preserveAspectRatio=0:" .. b64.encode(JPEG) .. "\7")
  list = t:images()
  check(list[3].format == "jpeg" and list[3].width == 50 and list[3].height == 30, "JPEG size from its SOF")
  check(list[3].display_width == 100 and list[3].display_height == 20, "percent of the screen; aspect off")
  -- A file far past the parser's OSC buffer streams through.
  local big = png_header(640, 480, 20000)
  t:feed(ESC .. "[H" .. ESC .. "]1337;File=inline=1:" .. b64.encode(big) .. "\7")
  list = t:images(); local last = list[#list]
  check(last.width == 640 and last.height == 480 and last.size == #big and t:image_data(last.serial) == big, "long OSC decoded whole")
  check(last.display_width == 200 and last.display_height == 150, "wider than the screen: shrunk to fit")
  -- Cancelled mid-way: nothing placed, and the terminal keeps going.
  local count = #t:images()
  t:feed(ESC .. "[H" .. ESC .. "]1337;File=inline=1:" .. b64.encode(big):sub(1, 9000) .. "\24X")
  check(#t:images() == count and t:row(1).cells[1].text == "X", "a cancelled long OSC places nothing")
  -- Other long OSCs are still dropped, not mistaken for files.
  t:feed(ESC .. "]2;" .. ("t"):rep(9000) .. "\7"); check(#t:events() == 0 and #t:images() == count, "long titles still dropped")
end

do -- placements follow their text: scrolling, history, clears, screens, reset
  local t <close> = terminal.new(10, 3, 2); t:cell_size(10, 20)
  local one = kitty("a=T,f=24,s=1,v=1,C=1", "AAAA")
  t:feed(ESC .. "[2;1H" .. one)
  local _, g0 = t:images()
  t:feed("\n\n"); local g = only(t)
  check(g.row == 1, "scrolling up one row moves the image up")
  local _, g1 = t:images(); check(g1 > g0, "generation moves on")
  t:feed("\n"); check(only(t).row == 0, "row 0 is the newest history row")
  t:feed("\n"); check(only(t).row == -1, "further into history")
  t:feed("\n"); check(#t:images() == 0, "evicted with the history row it sat on")
  t:feed(ESC .. "[3;1H" .. one .. "\n\n"); check(only(t).row == 1, "image in history again")
  t:feed(ESC .. "[3J"); check(#t:images() == 1, "ED 3 keeps on-screen images")
  t:feed("\n\n"); check(only(t).row == -1, "scrolled off"); t:feed(ESC .. "[3J"); check(#t:images() == 0, "ED 3 drops history images")
  t:feed(ESC .. "[2;1H" .. one .. ESC .. "[2J"); check(#t:images() == 0, "ED 2 drops screen images")
  -- scroll regions: an image leaving the region is gone, others stay
  t:feed(ESC .. "[1;1H" .. one .. ESC .. "[2;1H" .. one .. ESC .. "[2;3r" .. ESC .. "[3;1H\n" .. ESC .. "[r")
  local list = t:images(); check(#list == 1 and list[1].row == 1, "region scroll drops the image it pushes out")
  t:feed(ESC .. "[2J" .. ESC .. "[2;1H" .. one .. ESC .. "[T"); check(only(t).row == 3, "scroll down moves it down")
  t:feed(ESC .. "[T"); check(#t:images() == 0, "and off the bottom")
  -- the alternate screen has its own images
  t:feed(ESC .. "[1;1H" .. one .. ESC .. "[?1049h"); check(#t:images() == 0, "alternate screen starts clean")
  t:feed(one); check(#t:images() == 1, "alternate screen image")
  t:feed(ESC .. "[?1049l"); check(#t:images() == 1 and t:images()[1].row == 1, "primary image back")
  t:feed(ESC .. "[?1049h"); check(#t:images() == 0, "1049 clears the alternate screen's images")
  t:feed(ESC .. "[?1049l" .. ESC .. "c"); check(#t:images() == 0, "RIS frees everything")
  -- resize: an image stays with its row when rows go to history
  t:feed(ESC .. "[3;1H" .. one); t:resize(10, 2); check(only(t).row == 2, "shrinking rows moves the image up with its text")
end

do -- kitty quota: the oldest images go first, unplaced before placed
  local t <close> = terminal.new(10, 3, 0); t:cell_size(10, 20)
  -- 64 MiB frames of zeros: base64 "A"s, rounded up so the decoded length is exact
  local frame = ("A"):rep((4096 * 4096 * 4 * 8 + 5) // 6)
  for i = 1, 5 do t:feed(kitty("a=t,f=32,s=4096,v=4096,i=" .. i, frame)) end
  t:replies(); t:feed(kitty("a=p,i=1,C=1")); check(t:replies():find("ENOENT", 1, true), "oldest unplaced image evicted past the quota")
  t:feed(kitty("a=p,i=5,C=1")); check(t:replies() == ESC .. "_Gi=5;OK" .. ST, "newest kept")
end

-- zlib (RFC 1950) streams for o=z: one stored block built here, the others
-- made by zlib itself (fixed and dynamic Huffman blocks).
local function adler32(s)
  local a, b = 1, 0
  for i = 1, #s do a = (a + s:byte(i)) % 65521; b = (b + a) % 65521 end
  return b << 16 | a
end
local function zstored(s)
  return "\x78\x01\x01" .. string.pack("<I2<I2", #s, ~#s & 0xffff) .. s .. string.pack(">I4", adler32(s))
end
local Z_FIXED = "eNr7z8DA8J8BAAf+Af8=" -- 2x1 RGB: red, green
local Z_DYNAMIC = "eNoNyzFrFTgAwPGc1trWZxtKlXdaHhEfWIqFnIh2eGB0KAVRctBB6hL0BgWRLEJvkSCCi2AmB3HIIuiWQZwD+gGCnyD3DfIN/pfhN/6EEMhBDXowgx3c4IcwxCENeShDHdrQByHHl3+g5Cm0PI2RS1h5BieX8fIsQa4Q5SpJrpHlOYqcUOV5mlynyw2EGl+dQqkltFrGqBWsWsOpCV6tE5Qkqk2S2iKrixQ1papLNLVNVzOEHl+fRulltF7F6AlWb+D0Jl5fIOgpUV8m6RlZX6HoOVVfo+ldut5DmPHNEsqsoM0EYyTWbOHMFG+2CUYRzZxkdsjmOsVoqrlJM/t0s0DY8e0ZlF1D2w2M3cLaP3F2hrdXCXaHaPdI9gbZ3qbYBdXepdkDur2PcOO7ZZSboN0mxk2xboZzc7zbJThNdLdIbkF29yjukOoe0twR3R0j/Pj+LMqvo/0FjN/G+qs4v4v3fxH8PtHfIfkDsn9A8UdU/5jmn9D9c0QYP6yggkSHKSYobNjBBY0P+4RgiOGQFCw5PKIERw3PaMHTwwkijh9XUXETHS9j4hwb93DxFj7eIcRDYvybFI/J8SklvqDGV7T4mh7fIdL4aQ2VttBphkk72HQDlxb4dEBIlpiOSekfcnpJSSfU9IaW3tPTR0QeP59D5YvofAWTr2PzbVy+h88PCPkRMT8l5Zfk/C8lv6XmD7T8iZ6/IMr4ZYIqU3SZY4rGlgWuHOLLEaE4YnlBKifk8pZSIrV8ppWv9PIdUcev51H1Erpew9Sb2HoXVx/i62NCfUasr0j1Dbl+oNTP1PqNVn/Q609EG7+to9o2uu1i2j62HeDaEb49ITRPbK9J7T25faK0r9T2g9Z+0dtvRB+/b6D6DN33MH2B7fdx/RjfnxP6CbG/I/WP5P6F0r9T+09a/03v//E/gFYnXw=="
local function gradient()
  local out = {}
  for y = 0, 15 do for x = 0, 15 do out[#out + 1] = string.char(x * 16, y * 16, (x * y) % 256, 255) end end
  return table.concat(out)
end

do -- kitty o=z: compressed pixels and PNG, in every block type
  local t <close> = terminal.new(20, 5, 10); t:cell_size(10, 20)
  t:feed(kitty("a=T,o=z,f=24,s=2,v=1,i=1", Z_FIXED))
  check(t:replies() == ESC .. "_Gi=1;OK" .. ST, "fixed-Huffman zlib accepted")
  local g = only(t); local data = t:image_data(g.serial)
  check(same(pixel(data, 2, 0, 0), {255, 0, 0, 255}) and same(pixel(data, 2, 1, 0), {0, 255, 0, 255}), "fixed block inflates to the pixels")
  t:feed(kitty("a=T,o=z,f=32,s=16,v=16,i=2,m=1", Z_DYNAMIC:sub(1, 400)) .. kitty("m=0", Z_DYNAMIC:sub(401)))
  check(t:replies() == ESC .. "_Gi=2;OK" .. ST, "chunked dynamic-Huffman zlib accepted")
  check(t:image_data(t:images()[2].serial) == gradient(), "dynamic block inflates exactly")
  t:feed(kitty("a=T,o=z,f=100,i=3", b64.encode(zstored(PNG))))
  check(t:replies() == ESC .. "_Gi=3;OK" .. ST and t:image_data(t:images()[3].serial) == PNG, "stored block, PNG inside")
  local bad = zstored(PNG); bad = bad:sub(1, -2) .. string.char((bad:byte(-1) + 1) % 256)
  t:feed(kitty("a=T,o=z,f=100,i=4", b64.encode(bad)))
  check(t:replies():find("EINVAL:bad zlib data", 1, true), "a wrong Adler-32 is refused")
  t:feed(kitty("a=T,o=z,f=24,s=2,v=1,i=5", b64.encode(zstored("\1\2\3")))); check(t:replies():find("ENODATA", 1, true), "inflated size is still checked")
  t:feed(kitty("a=T,o=x,f=24,s=1,v=1,i=6", "AAAA")); check(t:replies():find("EINVAL:unknown compression", 1, true), "unknown o refused")
  check(#t:images() == 3, "only the good images are placed")
end

do -- kitty t=f and t=t: images read from files
  local t <close> = terminal.new(20, 5, 10); t:cell_size(10, 20)
  local path = os.tmpname()
  local f = assert(io.open(path, "wb")); f:write("junk" .. "\255\0\0\0\255\0" .. "tail"); f:close()
  t:feed(kitty("a=T,t=f,f=24,s=2,v=1,O=4,S=6,i=1", b64.encode(path)))
  check(t:replies() == ESC .. "_Gi=1;OK" .. ST, "t=f with O/S accepted")
  local data = t:image_data(only(t).serial)
  check(same(pixel(data, 2, 0, 0), {255, 0, 0, 255}) and same(pixel(data, 2, 1, 0), {0, 255, 0, 255}), "pixels from the file's range")
  check(io.open(path, "rb") ~= nil, "t=f leaves the file alone")
  f = assert(io.open(path, "wb")); f:write(PNG); f:close()
  t:feed(kitty("a=T,t=f,f=100,i=2", b64.encode(path))); t:replies()
  check(t:image_data(t:images()[2].serial) == PNG, "t=f without S reads the whole file")
  t:feed(kitty("a=T,t=f,f=100,O=99999,i=3", b64.encode(path))); check(t:replies():find("EINVAL", 1, true), "offset past the end refused")
  t:feed(kitty("a=T,t=f,f=100,S=99999,i=3", b64.encode(path))); check(t:replies():find("ENODATA", 1, true), "size past the end refused")
  t:feed(kitty("a=T,t=f,f=100,i=3", b64.encode("relative.png"))); check(t:replies():find("EINVAL", 1, true), "relative paths refused")
  t:feed(kitty("a=T,t=f,f=100,i=3", b64.encode("/tmp"))); check(t:replies():find("EPERM", 1, true), "directories refused")
  t:feed(kitty("a=T,t=f,f=100,i=3", b64.encode("/dev/null"))); check(t:replies():find("EPERM", 1, true), "devices refused")
  -- t=t: the same file, but deleted once read, and only a real temp file
  t:feed(kitty("a=T,t=t,f=100,i=3", b64.encode(path)))
  check(t:replies():find("EPERM", 1, true) and io.open(path, "rb") ~= nil, "t=t without the protocol's name refused, file kept")
  os.remove(path)
  local temp = sys.tmpdir() .. "/tty-graphics-protocol-boggart-" .. tostring(os.time()) .. "-" .. tostring(math.random(1 << 30))
  f = assert(io.open(temp, "wb")); f:write(PNG); f:close()
  t:feed(kitty("a=T,t=t,f=100,i=4", b64.encode(temp)))
  check(t:replies() == ESC .. "_Gi=4;OK" .. ST and t:image_data(t:images()[3].serial) == PNG, "t=t reads a temp file")
  check(io.open(temp, "rb") == nil, "and deletes it")
  t:feed(kitty("a=T,t=x,f=100,i=5", b64.encode(temp))); check(t:replies():find("EINVAL", 1, true), "unknown media refused")
end

do -- iTerm2 multipart files: MultipartFile, FilePart..., FileEnd
  local t <close> = terminal.new(20, 5, 10); t:cell_size(10, 20)
  local big = png_header(40, 20, 9000)
  local encoded = b64.encode(big)
  t:feed(ESC .. "]1337;MultipartFile=name=eC5wbmc=;size=" .. #big .. ";inline=1\7")
  check(#t:images() == 0, "nothing shown before the parts")
  -- odd-sized parts split base64 quanta; one is past the OSC buffer
  local cuts = {1, 1001, 1002, 8000, #encoded + 1}
  for i = 1, #cuts - 1 do t:feed(ESC .. "]1337;FilePart=" .. encoded:sub(cuts[i], cuts[i + 1] - 1) .. "\7") end
  check(#t:images() == 0, "nothing shown before FileEnd")
  t:feed(ESC .. "]1337;FileEnd\7")
  local g = only(t)
  check(g.format == "png" and g.width == 40 and g.height == 20 and t:image_data(g.serial) == big, "parts join into the file")
  local s = t:state(); check(s.row == 1 and s.col == 5, "cursor after the image as for File=")
  t:feed(ESC .. "]1337;FilePart=" .. b64.encode(PNG) .. "\7" .. ESC .. "]1337;FileEnd\7")
  check(#t:images() == 1, "parts without a MultipartFile are ignored")
  t:feed(ESC .. "]1337;MultipartFile=inline=1\7" .. ESC .. "]1337;FilePart=" .. b64.encode(PNG):sub(1, 8) .. "\7")
  t:feed(ESC .. "]1337;File=inline=1:" .. b64.encode(PNG) .. "\7" .. ESC .. "]1337;FileEnd\7")
  check(#t:images() == 2 and t:image_data(t:images()[2].serial) == PNG, "a File= abandons an unfinished multipart file")
  t:feed(ESC .. "]1337;MultipartFile=inline=0\7" .. ESC .. "]1337;FilePart=" .. b64.encode(PNG) .. "\7" .. ESC .. "]1337;FileEnd\7")
  check(#t:images() == 2, "multipart inline=0 is a download, not shown")
end

do -- XTSMGRAPHICS: sixel colour registers and geometry
  local t <close> = terminal.new(20, 5, 10)
  t:feed(ESC .. "[?1;1;0S"); check(t:replies() == ESC .. "[?1;0;256S", "colour registers")
  t:feed(ESC .. "[?1;4;0S"); check(t:replies() == ESC .. "[?1;0;256S", "maximum colour registers")
  t:feed(ESC .. "[?1;3;16S"); check(t:replies() == ESC .. "[?1;3;256S", "registers cannot be changed")
  t:feed(ESC .. "[?2;1;0S"); check(t:replies() == ESC .. "[?2;0;4096;4096S", "geometry without a cell size is the sixel limit")
  t:cell_size(10, 20)
  t:feed(ESC .. "[?2;1;0S"); check(t:replies() == ESC .. "[?2;0;200;100S", "geometry is the screen in pixels")
  t:feed(ESC .. "[?3;1;0S"); check(t:replies() == ESC .. "[?3;1;0S", "ReGIS is an unknown item")
  t:feed(ESC .. "[?1;9;0S"); check(t:replies() == ESC .. "[?1;2;0S", "unknown action")
  t:feed(ESC .. "[2S"); check(t:replies() == "", "plain SU is still a scroll")
end

io.write(string.format("terminal images: %d passed\n", passed))
