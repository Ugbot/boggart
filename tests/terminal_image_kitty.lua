-- BMUX-330: kitty animation (a=f/a=a/a=c, frames composed in the core, PNG
-- decoded when it must be) and Unicode placeholders (U=1 virtual placements
-- drawn by U+10EEEE cells).
local terminal = require "terminal"
local b64 = require "b64"
local passed = 0
local function check(value, name) assert(value, name); passed = passed + 1 end
local ESC, ST = "\27", "\27\\"
local function kitty(control, payload) return ESC .. "_G" .. control .. (payload and (";" .. payload) or "") .. ST end
local function rgba(...) local t = {} for _, p in ipairs{...} do t[#t + 1] = string.char(table.unpack(p)) end return table.concat(t) end
local function pixels(data)
  local out = {}
  for i = 1, #data, 4 do out[#out + 1] = table.concat({data:byte(i, i + 3)}, ",") end
  return table.concat(out, " ")
end
local RED, GREEN, BLUE, CLEAR = {255, 0, 0, 255}, {0, 255, 0, 255}, {0, 0, 255, 255}, {0, 0, 0, 0}
local function shown(t)
  local g = t:images()[1]; return pixels(t:image_data(g.serial)), g
end

-- A real PNG with a stored deflate block, so each colour type and filter can
-- be written byte for byte. rows are the raw scanlines, filter bytes included.
local function crc32(s)
  local c = 0xffffffff
  for i = 1, #s do c = c ~ s:byte(i); for _ = 1, 8 do c = (c & 1) ~= 0 and (0xedb88320 ~ (c >> 1)) or (c >> 1) end end
  return c ~ 0xffffffff
end
local function chunk(kind, data) return string.pack(">I4", #data) .. kind .. data .. string.pack(">I4", crc32(kind .. data)) end
local function png(w, h, depth, kind, raw, extra, interlace)
  local a, b = 1, 0
  for i = 1, #raw do a = (a + raw:byte(i)) % 65521; b = (b + a) % 65521 end
  local z = "\120\1\1" .. string.pack("<I2<I2", #raw, (~#raw) & 0xffff) .. raw .. string.pack(">I4", (b << 16) | a)
  return "\137PNG\r\n\26\n" .. chunk("IHDR", string.pack(">I4>I4BBBBB", w, h, depth, kind, 0, 0, interlace or 0))
    .. (extra or "") .. chunk("IDAT", z) .. chunk("IEND", "")
end

do -- frames: a=f adds frames on a background or a base, a=a runs them on the host's clock
  local t <close> = terminal.new(20, 5, 10); t:cell_size(10, 20)
  t:feed(kitty("a=T,f=32,s=2,v=1,i=1", b64.encode(rgba(RED, RED))))
  check(t:replies() == ESC .. "_Gi=1;OK" .. ST, "root frame placed")
  local data, g = shown(t)
  check(g.frame == 1 and g.frames == 1 and data == "255,0,0,255 255,0,0,255", "a still has one frame")
  -- frame 2: transparent background, blue at x=1, gap 100ms
  t:feed(kitty("a=f,i=1,f=32,s=1,v=1,x=1,z=100", b64.encode(rgba(BLUE))))
  check(t:replies() == ESC .. "_Gi=1;OK" .. ST, "a=f replies OK")
  -- frame 3: a copy of frame 1 with green at x=0 (RGB data, alpha added)
  t:feed(kitty("a=f,i=1,f=24,s=1,v=1,c=1", b64.encode("\0\255\0")))
  -- frame 4: an opaque white background from Y, half-transparent red blended over it
  t:feed(kitty("a=f,i=1,f=32,s=1,v=1,Y=4294967295", b64.encode(rgba({255, 0, 0, 128}))))
  check(t:replies() == (ESC .. "_Gi=1;OK" .. ST):rep(2), "every frame is acknowledged")
  data, g = shown(t)
  check(g.frames == 4 and g.frame == 1 and data == "255,0,0,255 255,0,0,255", "frames wait for a=a")
  check(t:animate(1000) == nil, "nothing runs before a=a")
  t:feed(kitty("a=a,i=1,s=3"))
  check(t:replies() == ESC .. "_Gi=1;OK" .. ST, "a=a replies OK")
  check(t:animate(1000) == 1040, "frame 1 shows for the default 40ms")
  local generation = select(2, t:images())
  check(t:animate(1039) == 1040 and select(2, t:images()) == generation, "not yet due: no change")
  check(t:animate(1040) == 1140, "frame 2 has its own 100ms gap")
  data, g = shown(t)
  check(g.frame == 2 and data == "0,0,0,0 0,0,255,255", "frame 2 is blue over a clear background")
  check(select(2, t:images()) > generation, "a new frame bumps the generation")
  t:animate(1140); data, g = shown(t)
  check(g.frame == 3 and data == "0,255,0,255 255,0,0,255", "frame 3 is frame 1 with green on top")
  t:animate(1180); data, g = shown(t)
  check(g.frame == 4 and data == "255,127,127,255 255,255,255,255", "frame 4 blends red over white")
  t:animate(1220); check(t:images()[1].frame == 1, "the animation loops")
  -- a host that was away resumes from now, it does not race through the backlog
  check(t:animate(100000) == 100040 and t:images()[1].frame == 1, "a long absence restarts the gap")

  -- a=a: pick the frame, change a gap, stop, loop counts
  t:feed(kitty("a=a,i=1,s=1,c=2")); check(t:images()[1].frame == 2, "c= makes a frame current")
  check(t:animate(200000) == nil, "s=1 stops")
  t:feed(kitty("a=a,i=1,r=2,z=10")); t:feed(kitty("a=a,i=1,s=3,v=2"))
  check(t:animate(300000) == 300010, "r=,z= changes frame 2's gap")
  t:animate(300010); t:animate(300050); check(t:images()[1].frame == 4, "plays on to the last frame")
  check(t:animate(300090) == nil and t:images()[1].frame == 4, "v=2 plays once and stops on the last frame")
  -- loading mode waits at the last frame for more
  t:feed(kitty("a=a,i=1,s=2,c=4")); t:animate(400000)
  check(t:animate(400100) and t:images()[1].frame == 4, "s=2 waits at the end")
  t:feed(kitty("a=f,i=1,f=32,s=2,v=1", b64.encode(rgba(GREEN, GREEN))))
  t:animate(400200); check(t:images()[1].frame == 5, "a frame that arrives is played")
  t:replies()

  -- a=c composes a rectangle of one frame onto another
  t:feed(kitty("a=c,i=1,r=2,c=1,x=1,w=1,h=1,X=0,Y=0,C=1"))
  check(t:replies() == ESC .. "_Gi=1;OK" .. ST, "a=c replies OK")
  t:feed(kitty("a=a,i=1,s=1,c=1")); data = shown(t)
  check(data == "0,0,255,255 255,0,0,255", "the copied rectangle replaces frame 1's pixel")
  local before = t:images()[1].version
  t:feed(kitty("a=c,i=1,r=2,c=1,x=0,w=1,h=1,X=1,Y=0")); data = shown(t)
  check(data == "0,0,255,255 255,0,0,255", "blending a clear pixel changes nothing")
  check(t:images()[1].version > before, "editing frame pixels moves the version")

  -- errors
  t:feed(kitty("a=f,i=9,f=32,s=1,v=1", b64.encode(rgba(RED)))); check(t:replies():find("ENOENT:no such image", 1, true), "a=f on a missing image")
  t:feed(kitty("a=f,i=1,r=9,f=32,s=1,v=1", b64.encode(rgba(RED)))); check(t:replies():find("ENOENT:no such frame", 1, true), "a=f on a missing frame")
  t:feed(kitty("a=f,i=1,x=2,f=32,s=1,v=1", b64.encode(rgba(RED)))); check(t:replies():find("EINVAL", 1, true), "frame data must fit the image")
  t:feed(kitty("a=c,i=1,r=1,c=9")); check(t:replies():find("ENOENT", 1, true), "a=c on a missing frame")
  t:feed(kitty("a=c,i=1,r=1,c=1,w=2,h=1,X=1")); check(t:replies():find("EINVAL", 1, true), "a=c rectangle must fit")
  t:feed(kitty("a=a,i=1,c=9")); check(t:replies():find("ENOENT", 1, true), "a=a on a missing frame")
  -- d=f drops the frames, leaving the root
  t:feed(kitty("a=d,d=f,i=1"))
  data, g = shown(t); check(g.frames == 1 and g.frame == 1 and t:animate(500000) == nil, "d=f leaves a still")
end

do -- a PNG image decodes to RGBA once it animates; PNG frames decode too
  local t <close> = terminal.new(20, 5, 10); t:cell_size(10, 20)
  local root = png(2, 1, 8, 2, "\0" .. "\10\20\30\40\50\60")
  t:feed(kitty("a=T,f=100,i=2", b64.encode(root)))
  check(t:images()[1].format == "png", "a still PNG stays file bytes")
  -- an RGB frame with Sub filter, a palette frame with tRNS, grey 1-bit, Adam7
  t:feed(kitty("a=f,i=2,f=100", b64.encode(png(2, 1, 8, 2, "\1" .. "\10\20\30\5\5\5"))))
  local g = t:images()[1]
  check(g.format == "rgba" and g.frames == 2 and pixels(t:image_data(g.serial)) == "10,20,30,255 40,50,60,255", "root decoded to RGBA")
  t:feed(kitty("a=a,i=2,c=2")); check(pixels(t:image_data(g.serial)) == "10,20,30,255 15,25,35,255", "Sub filter undone")
  local palette = chunk("PLTE", "\255\0\0\0\0\255") .. chunk("tRNS", "\255\0")
  t:feed(kitty("a=f,i=2,f=100", b64.encode(png(2, 1, 8, 3, "\0\0\1", palette))))
  t:feed(kitty("a=a,i=2,c=3")); check(pixels(t:image_data(g.serial)) == "255,0,0,255 0,0,255,0", "palette with tRNS")
  t:feed(kitty("a=f,i=2,f=100", b64.encode(png(2, 1, 1, 0, "\0\128"))))
  t:feed(kitty("a=a,i=2,c=4")); check(pixels(t:image_data(g.serial)) == "255,255,255,255 0,0,0,255", "1-bit grey")
  t:feed(kitty("a=f,i=2,f=100", b64.encode(png(2, 1, 8, 6, "\2" .. "\1\2\3\4\5\6\7\8"))))
  t:feed(kitty("a=a,i=2,c=5")); check(pixels(t:image_data(g.serial)) == "1,2,3,4 5,6,7,8", "Up filter on a first row")
  t:replies()
  -- a 2x2 Adam7 image: pass 1 has (0,0), pass 6 (1,0), pass 7 the second row
  local t2 <close> = terminal.new(20, 5, 10)
  t2:feed(kitty("a=T,f=32,s=2,v=2,i=3", b64.encode(rgba(CLEAR, CLEAR, CLEAR, CLEAR))))
  t2:feed(kitty("a=f,i=3,f=100", b64.encode(png(2, 2, 8, 0, "\0\10" .. "\0\20" .. "\0\30\40", nil, 1))))
  t2:feed(kitty("a=a,i=3,c=2")); g = t2:images()[1]
  check(pixels(t2:image_data(g.serial)) == "10,10,10,255 20,20,20,255 30,30,30,255 40,40,40,255", "Adam7 interlacing")
  t2:feed(kitty("a=f,i=3,f=100", b64.encode("\137PNG\r\n\26\nnonsense")))
  check(t2:replies():find("EBADPNG", 1, true), "a broken PNG frame is refused")
end

do -- Unicode placeholders: U=1 virtual placements drawn by U+10EEEE cells
  local t <close> = terminal.new(20, 5, 10); t:cell_size(10, 20)
  local P = utf8.char(0x10EEEE)
  local function mark(n) local d = {0x0305, 0x030D, 0x030E, 0x0310} return utf8.char(d[n + 1]) end
  t:feed(kitty("a=t,f=32,s=1,v=1,i=42", b64.encode(rgba(RED))))
  t:replies()
  t:feed(kitty("a=p,U=1,i=42,c=4,r=2"))
  check(t:replies() == ESC .. "_Gi=42;OK" .. ST, "U=1 replies OK")
  local s = t:state(); check(s.row == 1 and s.col == 1, "a virtual placement leaves the cursor")
  check(#t:images() == 0, "a virtual placement is not drawn by itself")
  check(#t:placeholders(1, 5) == 0, "no placeholder cells yet")
  -- row 0 marked on its first cell only; the rest continue it
  t:feed(ESC .. "[38;5;42m" .. P .. mark(0) .. mark(0) .. P .. P .. P .. ESC .. "[m\r\n")
  t:feed(ESC .. "[38;5;42m" .. P .. mark(1) .. P .. mark(1) .. mark(1) .. P .. P .. ESC .. "[m")
  local runs = t:placeholders(1, 5)
  check(#runs == 2, "one run per row, got " .. #runs)
  local r = runs[1]
  check(r.row == 1 and r.col == 1 and r.columns == 4 and r.source_row == 1 and r.source_col == 1, "first row's run")
  check(r.grid_columns == 4 and r.grid_rows == 2 and r.id == 42 and r.placement == 0, "the grid of the virtual placement")
  local img = t:image(r.serial)
  check(img and img.width == 1 and img.format == "rgba" and pixels(t:image_data(r.serial)) == "255,0,0,255", "image() and image_data() reach a virtual-only image")
  r = runs[2]
  check(r.row == 2 and r.columns == 4 and r.source_row == 2 and r.source_col == 1, "the second row is grid row 2")
  -- a column mark that does not follow on starts a new run
  t:feed("\r\n" .. ESC .. "[38;5;42m" .. P .. mark(0) .. mark(0) .. P .. mark(0) .. mark(3) .. ESC .. "[m")
  runs = t:placeholders(3, 3)
  check(#runs == 2 and runs[1].columns == 1 and runs[2].col == 2 and runs[2].source_col == 4, "a jump in columns splits the run")
  -- RGB colours carry 24-bit ids; the third mark the high byte; underline colour the placement
  t:feed(kitty("a=t,f=32,s=1,v=1,i=300", b64.encode(rgba(GREEN))))
  t:feed(kitty("a=p,U=1,i=300,p=7,c=2,r=1"))
  t:feed(kitty("a=t,f=32,s=1,v=1,i=16777258", b64.encode(rgba(BLUE))))
  t:feed(kitty("a=p,U=1,i=16777258,c=3,r=3"))
  t:replies()
  t:feed("\r\n" .. ESC .. "[38;2;0;1;44;58;5;7m" .. P .. P .. ESC .. "[38;5;42;59m" .. P .. mark(2) .. mark(0) .. mark(1) .. ESC .. "[m")
  runs = t:placeholders(4, 4)
  check(#runs == 2 and runs[1].id == 300 and runs[1].placement == 7 and runs[1].columns == 2 and runs[1].grid_columns == 2, "RGB id with a placement id")
  check(runs[2].id == 16777258 and runs[2].source_row == 3 and runs[2].grid_rows == 3, "the third mark is the id's high byte")
  -- a cell naming no virtual placement shows nothing
  t:feed("\r\n" .. ESC .. "[38;5;99m" .. P .. ESC .. "[m")
  check(#t:placeholders(5, 5) == 0, "an unknown image is skipped")
  -- the cells scroll into history and their runs follow them
  t:feed("\r\n\r\n")
  runs = t:placeholders(-10, 5)
  check(#runs == 6 and runs[1].row == -1, "runs follow their rows into history, got " .. (runs[1] and runs[1].row or "none"))
  -- deleting the image by id removes its virtual placements
  t:feed(kitty("a=d,d=I,i=42"))
  runs = t:placeholders(-10, 5)
  check(#runs == 2 and runs[1].id == 300, "d=I deletes the virtual placement and its runs")
  -- an anonymous image cannot be named by cells, so U=1 keeps nothing
  t:feed(kitty("a=T,U=1,f=32,s=1,v=1", b64.encode(rgba(RED))))
  check(t:replies() == "" and #t:images() == 0, "anonymous U=1 places nothing")
  check(#t:placeholders(-10, 5) == 2, "and adds no virtual placement")
end

do -- an animated image shown through placeholders: image() follows the frame
  local t <close> = terminal.new(10, 3, 0); t:cell_size(10, 20)
  t:feed(kitty("a=t,f=32,s=1,v=1,i=5,q=2", b64.encode(rgba(RED))))
  t:feed(kitty("a=f,i=5,f=32,s=1,v=1,q=2", b64.encode(rgba(GREEN))))
  t:feed(kitty("a=p,U=1,i=5,q=2")); t:feed(kitty("a=a,i=5,s=3,q=2"))
  t:feed(ESC .. "[38;5;5m" .. utf8.char(0x10EEEE) .. ESC .. "[m")
  local r = t:placeholders(1, 3)[1]
  t:animate(0); t:animate(40)
  check(t:image(r.serial).frame == 2 and pixels(t:image_data(r.serial)) == "0,255,0,255", "a placeholder image animates")
end

io.write(string.format("terminal image kitty: %d passed\n", passed))
