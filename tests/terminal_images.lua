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
  t:feed(kitty("a=T,t=f,i=7", b64.encode("/tmp/x.png"))); check(t:replies():find("EINVAL", 1, true), "file transmission refused")
  t:feed(kitty("a=T,o=z,f=24,s=1,v=1,i=8", "AAAA")); check(t:replies():find("EINVAL:compression", 1, true), "compression refused")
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

io.write(string.format("terminal images: %d passed\n", passed))
