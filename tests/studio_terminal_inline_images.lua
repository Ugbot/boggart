-- BMUX-330: kitty, sixel and iTerm2 images drawn in a Studio terminal pane,
-- checked as real pixels through the SDL3 software renderer.
local ok,err=xpcall(function()
  local terminal=require 'terminal';local View=require 'core.terminalview';local b64=require 'b64'
  local dir=assert(os.getenv('BMUX_RENDER_DIR'))
  local function read(path)local f=assert(io.open(path,'rb'));local s=f:read('a');f:close();return s end
  local serial=0
  local function shot()
    serial=serial+1;local path=dir..'/inline-'..serial..'.bmp';assert(system.save_screenshot(path))
    local bmp=read(path);local start=string.unpack('<I4',bmp,11)
    local bw,bh=string.unpack('<i4',bmp,19),string.unpack('<i4',bmp,23)
    local bits=string.unpack('<I2',bmp,29);assert(bits==24 or bits==32)
    local size=bits//8;local stride=((bw*bits+31)//32)*4
    return function(x,y)
      x,y=math.floor(x),math.floor(y)
      local row=bh>0 and bh-1-y or y;local o=start+row*stride+x*size+1
      local b,g,r=bmp:byte(o,o+2);return r,g,b
    end
  end
  local function is(px,x,y,r,g,b,label)
    local pr,pg,pb=px(x,y)
    assert(math.abs(pr-r)<=8 and math.abs(pg-g)<=8 and math.abs(pb-b)<=8,
      string.format('%s: pixel %d,%d is %d,%d,%d, wanted %d,%d,%d',label,x,y,pr,pg,pb,r,g,b))
  end
  -- A PNG with a stored (uncompressed) deflate block: a real file stb decodes.
  local function crc32(s)
    local c=0xffffffff
    for i=1,#s do c=c~s:byte(i);for _=1,8 do c=(c&1)~=0 and (0xedb88320~(c>>1)) or (c>>1) end end
    return c~0xffffffff
  end
  local function chunk(kind,data)return string.pack('>I4',#data)..kind..data..string.pack('>I4',crc32(kind..data))end
  local function png(w,h,r,g,b)
    local raw={};for _=1,h do raw[#raw+1]='\0'..string.char(r,g,b):rep(w)end;raw=table.concat(raw)
    local a,b2=1,0;for i=1,#raw do a=(a+raw:byte(i))%65521;b2=(b2+a)%65521 end
    local z='\120\1\1'..string.pack('<I2<I2',#raw,(~#raw)&0xffff)..raw..string.pack('>I4',(b2<<16)|a)
    return '\137PNG\r\n\26\n'..chunk('IHDR',string.pack('>I4>I4',w,h)..'\8\2\0\0\0')..chunk('IDAT',z)..chunk('IEND','')
  end
  assert(renderer.image_from_bytes(png(2,2,0,0,255)),'fixture PNG decodes')

  -- The view clips to core's root rect, which a scripted run never laid out.
  local core=require 'core';core.clip_rect_stack={{0,0,10000,10000}}
  local t<close> =terminal.new(24,8,20)
  local view=View{terminal=t}
  view.position.x,view.position.y=0,0;view.size.x,view.size.y=24*view.cw,8*view.lh
  local cw,lh=view.cw,view.lh
  local function frame(top)
    view:sync(true)
    if top then view.scroll.to.y=0 end
    view.scroll.y=view.scroll.to.y
    renderer.begin_frame();renderer.set_clip_rect(0,0,10000,10000);renderer.draw_rect(0,0,10000,10000,{0,0,0,255})
    view:draw();renderer.end_frame()
    local ox,oy=view:get_content_offset()
    return shot(),ox,oy
  end
  local bg=view.render_theme.background

  -- sixel: a 24x12 red block at row 2, column 3
  t:feed('\27[2;3H\27Pq#1;2;100;0;0#1!24~-!24~\27\\')
  local g=t:images()[1]
  assert(g.cell_width==math.floor(cw+0.5) and g.cell_height==math.floor(lh+0.5),'the pane reported its cell size')
  local px,ox,oy=frame()
  is(px,ox+2*cw+3,oy+lh+3,255,0,0,'sixel drawn at its cell')
  is(px,ox+2*cw+20,oy+lh+10,255,0,0,'sixel covers its pixels')
  is(px,ox+2*cw+30,oy+lh+3,bg[1],bg[2],bg[3],'nothing right of the sixel')

  -- kitty: 2x2 green RGBA stretched over 3 cells by 1 row at row 5
  t:feed('\27[5;1H\27_Ga=T,f=32,s=2,v=2,c=3,r=1;'..b64.encode(('\0\255\0\255'):rep(4))..'\27\\')
  px,ox,oy=frame()
  is(px,ox+1,oy+4*lh+1,0,255,0,'kitty image at its first cell')
  is(px,ox+3*cw-2,oy+5*lh-2,0,255,0,'kitty image stretched to its cells')
  -- (the cursor now sits just right of it, at column 4)
  is(px,ox+4*cw+2,oy+4*lh+2,bg[1],bg[2],bg[3],'kitty image ends at its last column')
  is(px,ox+1,oy+5*lh+2,bg[1],bg[2],bg[3],'kitty image ends at its last row')

  -- iTerm2: a blue PNG two cells wide at row 7, column 10
  t:feed('\27[7;10H\27]1337;File=inline=1;width=2;preserveAspectRatio=0;height=1:'..b64.encode(png(4,4,0,0,255))..'\7')
  px,ox,oy=frame()
  is(px,ox+9*cw+2,oy+6*lh+2,0,0,255,'iTerm2 PNG decoded and drawn')
  is(px,ox+11*cw-2,oy+7*lh-2,0,0,255,'iTerm2 PNG fills its cells')

  -- scrolling carries images with their rows; a clear removes them
  t:feed('\27[8;1H\n\n')
  px,ox,oy=frame(true)
  assert(view.history_rows==2 and t:images()[1].row==0,'sixel row went into history')
  is(px,ox+2*cw+3,oy+lh+3,255,0,0,'sixel drawn on its history row')
  is(px,ox+2*cw+3,oy+3*lh+3,bg[1],bg[2],bg[3],'not where it was')
  local cached=0;for _ in pairs(view.image_cache)do cached=cached+1 end
  assert(cached==3,'one decoded image per placement, got '..cached)
  t:feed('\27[2J\27[3J')
  px,ox,oy=frame()
  assert(#t:images()==0 and view.image_cache==nil,'clear drops images and the cache')
  is(px,ox+9*cw+2,oy+4*lh+2,bg[1],bg[2],bg[3],'cleared screen shows no image')
  view:try_close(function()end)
  print('studio inline images: sixel, kitty and iTerm2 drawn, scrolled and cleared')
end,debug.traceback)
if not ok then io.stderr:write(tostring(err),'\n');rawset(_G,'STUDIO_BOOT_FAILED',true)end
require('core').quit(true)
