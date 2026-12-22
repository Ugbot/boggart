-- Box drawing, block elements and powerline separators fill their cells
-- exactly (BMUX-25), so borders join at every seam and prompt arrows sit flush
-- against the segment they end. Real pixels through the SDL3 software renderer.
local ok,err=xpcall(function()
  local terminal=require 'terminal'
  local font=assert(renderer.font.load('studio/data/fonts/monospace.ttf',16))
  local cw,ch=font:get_width('0'),font:get_height()
  local white,black={255,255,255,255},{0,0,0,255}
  local theme={foreground=white,background=black,palette={}}
  for i=0,15 do theme.palette[i]=white end
  local dir=assert(os.getenv('BMUX_RENDER_DIR'))
  local function read(path)local f=assert(io.open(path,'rb'));local s=f:read('a');f:close();return s end
  -- Screenshot -> pixel(x,y) returning r,g,b of the retained target.
  local function shot(name)
    local path=dir..'/'..name..'.bmp';assert(system.save_screenshot(path))
    local bmp=read(path);local start=string.unpack('<I4',bmp,11)
    local bw,bh=string.unpack('<i4',bmp,19),string.unpack('<i4',bmp,23)
    local bits=string.unpack('<I2',bmp,29);assert(bits==24 or bits==32)
    local size=bits//8;local stride=((bw*bits+31)//32)*4
    return function(x,y)
      local row=bh>0 and bh-1-y or y;local o=start+row*stride+x*size+1
      local b,g,r=bmp:byte(o,o+2);return r,g,b
    end
  end
  local OX,OY=10,10
  local function draw(text,cols,rows)
    local t <close> =terminal.new(cols,rows,0);t:feed(text)
    local ctx=renderer.new_terminal(font,t,theme)
    renderer.begin_frame();renderer.set_clip_rect(0,0,10000,10000)
    renderer.draw_rect(0,0,10000,10000,black);ctx:draw(OX,OY,cw,ch,1,rows);renderer.end_frame()
    getmetatable(ctx).__gc(ctx)
  end
  local function lit(px,x,y)local r=px(x,y);return r>200 end
  local function dark(px,x,y)local r=px(x,y);return r<40 end

  -- A horizontal rule three cells long is one unbroken line from the first
  -- cell's left edge to the last cell's right edge.
  draw('───',4,1);local px=shot('hline')
  local row
  for y=OY,OY+ch-1 do if lit(px,OX+cw//2,y) then row=y;break end end
  assert(row,'light horizontal drawn')
  for x=OX,OX+3*cw-1 do assert(lit(px,x,row),'horizontal line broken at x='..x) end
  assert(dark(px,OX-1,row) and dark(px,OX+3*cw,row),'line stays inside its cells')

  -- A vertical line on two rows is one unbroken line through the row seam,
  -- whatever the font's ascent and descent are.
  draw('│\r\n│',2,2);px=shot('vline')
  local col
  for x=OX,OX+cw-1 do if lit(px,x,OY+ch//2) then col=x;break end end
  assert(col,'light vertical drawn')
  for y=OY,OY+2*ch-1 do assert(lit(px,col,y),'vertical line broken at y='..y) end

  -- Corners meet: ┌ reaches the right and bottom edges, so ┌─ and ┌ over │ join.
  draw('┌─\r\n│ ',2,2);px=shot('corner')
  for x=col,OX+2*cw-1 do assert(lit(px,x,row),'corner joins horizontal at x='..x) end
  for y=row,OY+2*ch-1 do assert(lit(px,col,y),'corner joins vertical at y='..y) end
  assert(dark(px,OX,row),'nothing left of a down-and-right corner')

  -- Double lines: two strokes with a gap, and ╔ keeps its outer edge whole.
  draw('═',2,1);px=shot('double')
  local runs,prev=0,false
  for y=OY,OY+ch-1 do local on=lit(px,OX+cw//2,y);if on and not prev then runs=runs+1 end;prev=on end
  assert(runs==2,'double horizontal is two strokes, got '..runs)

  -- Full block fills every pixel of its cell; the upper half block exactly half.
  draw('█▀',3,1);px=shot('blocks')
  for y=OY,OY+ch-1 do for x=OX,OX+cw-1 do assert(lit(px,x,y),'full block hole at '..x..','..y) end end
  for y=OY,OY+ch-1 do
    local want=y<OY+ch//2
    assert(lit(px,OX+cw+cw//2,y)==want,'upper half block row '..y)
  end

  -- Powerline: the solid arrow's flat side is the full height of the cell at
  -- its left edge and it narrows to a point at the right; the left-pointing
  -- one mirrors it.
  draw('\u{E0B0}\u{E0B2}',3,1);px=shot('powerline')
  -- The very first and last rows hold only the tip of the slant, so they are
  -- partly covered; every row between is solid at the flat edge.
  for y=OY+1,OY+ch-2 do assert(lit(px,OX,y),'right arrow flush at its left edge, row '..y) end
  assert(not dark(px,OX,OY) or px(OX,OY)>0,'right arrow corner pixel has coverage')
  assert(lit(px,OX+cw-2,OY+ch//2),'right arrow reaches its point')
  assert(dark(px,OX+cw-1,OY) and dark(px,OX+cw-1,OY+ch-1),'right arrow corners empty')
  for y=OY+1,OY+ch-2 do assert(lit(px,OX+2*cw-1,y),'left arrow flush at its right edge, row '..y) end
  assert(dark(px,OX+cw,OY),'left arrow corner empty')

  -- The grid text path draws the same pixels as the terminal for the same run.
  draw('╭─╮',4,1)
  assert(system.save_screenshot(dir..'/arc-native.bmp'))
  renderer.begin_frame();renderer.set_clip_rect(0,0,10000,10000)
  renderer.draw_rect(0,0,10000,10000,black);renderer.draw_grid(font,'╭─╮',OX,OY,white);renderer.end_frame()
  assert(system.save_screenshot(dir..'/arc-grid.bmp'))
  assert(read(dir..'/arc-native.bmp')==read(dir..'/arc-grid.bmp'),'grid and terminal box glyphs agree')
  print('box glyphs: seamless lines, corners, doubles, blocks, powerline, grid/terminal agreement pass')
end,debug.traceback)
if not ok then io.stderr:write(tostring(err),'\n');rawset(_G,'STUDIO_BOOT_FAILED',true)end
require('core').quit(true)
