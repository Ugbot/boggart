-- Optional ligature shaping in terminal rows (BMUX-25). The fixture font
-- (tests/fixtures/fonts/LigatureTest.ttf) turns "->" into one two-cell arrow
-- whose shaft crosses the seam between the cells; the separate '-' and '>'
-- leave a gap there. Real pixels through the SDL3 software renderer.
local ok,err=xpcall(function()
  local terminal=require 'terminal'
  local font=assert(renderer.font.load('tests/fixtures/fonts/LigatureTest.ttf',40))
  local cw,ch=font:get_width('a'),font:get_height()
  local white,black={255,255,255,255},{0,0,0,255}
  local dir=assert(os.getenv('BMUX_RENDER_DIR'))
  local function read(path)local f=assert(io.open(path,'rb'));local s=f:read('a');f:close();return s end
  local function shot(name)
    local path=dir..'/'..name..'.bmp';assert(system.save_screenshot(path))
    local bmp=read(path);local start=string.unpack('<I4',bmp,11)
    local bw,bh=string.unpack('<i4',bmp,19),string.unpack('<i4',bmp,23)
    local bits=string.unpack('<I2',bmp,29);assert(bits==24 or bits==32)
    local size=bits//8;local stride=((bw*bits+31)//32)*4
    return function(x,y)
      local row=bh>0 and bh-1-y or y;local o=start+row*stride+x*size+1
      local b,g,r=bmp:byte(o,o+2);return r,g,b
    end,bmp
  end
  local OX,OY=10,10
  local function draw(text,ligatures,name)
    local theme={foreground=white,background=black,palette={},ligatures=ligatures}
    for i=0,15 do theme.palette[i]=white end
    local t <close> =terminal.new(8,1,0);t:feed(text)
    local ctx=renderer.new_terminal(font,t,theme)
    renderer.begin_frame();renderer.set_clip_rect(0,0,10000,10000)
    renderer.draw_rect(0,0,10000,10000,black);ctx:draw(OX,OY,cw,ch,1,1);renderer.end_frame()
    getmetatable(ctx).__gc(ctx)
    return shot(name)
  end
  local function lit(px,x,y)return (px(x,y))>160 end

  -- Off (the default): '-' and '>' are separate glyphs with a gap at the seam.
  local px=draw('->',false,'plain')
  local shaft
  for y=OY,OY+ch-1 do if lit(px,OX+cw//2,y)then shaft=y;break end end
  assert(shaft,'hyphen drawn')
  shaft=shaft+1
  assert(not lit(px,OX+cw-2,shaft) and not lit(px,OX+cw+2,shaft),'unshaped -> has a gap at the seam')

  -- On: one arrow whose shaft is unbroken from the first cell into the second.
  px=draw('->',true,'liga')
  for x=OX+cw//2,OX+cw+cw//2 do assert(lit(px,x,shaft),'ligature shaft broken at x='..x)end

  -- A style change between the two cells ends the run: no ligature.
  px=draw('-\27[31m>',true,'styled')
  assert(not lit(px,OX+cw-2,shaft),'a style change splits the ligature run')

  -- Text the font does not substitute draws exactly as with ligatures off.
  local _,off=draw('a=a-a',false,'same-off')
  local _,on=draw('a=a-a',true,'same-on')
  assert(off==on,'unsubstituted runs keep their per-cell pixels')

  -- Cells after a ligature stay on the grid: the 'a' after "->" is where it is
  -- without ligatures.
  local function first_lit(p,from,to)for x=from,to do if lit(p,x,OY+ch//2+2)then return x end end end
  local plain=first_lit(draw('->a',false,'grid-off'),OX+2*cw,OX+3*cw-1)
  local shaped=first_lit(draw('->a',true,'grid-on'),OX+2*cw,OX+3*cw-1)
  assert(plain and plain==shaped,'cell after a ligature keeps its column: '..tostring(plain)..' vs '..tostring(shaped))

  -- Studio's panes take the setting from config.terminal_ligatures, off by default.
  assert(require('core.config').terminal_ligatures==false,'ligatures are opt-in')
  print('terminal ligatures: seam joined when on, split by style, unchanged text identical, grid kept')
end,debug.traceback)
if not ok then io.stderr:write(tostring(err),'\n');rawset(_G,'STUDIO_BOOT_FAILED',true)end
require('core').quit(true)
