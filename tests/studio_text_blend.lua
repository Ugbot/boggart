-- Gamma-correct glyph blending and markdown subsyntax (BMUX-328).
local ok,err=xpcall(function()
  -- ---- fenced code in markdown is tokenized as its own language ----------
  local syntax=require 'core.syntax';local tokenizer=require 'core.tokenizer'
  local md=syntax.get('notes.md');assert(md and #md.patterns>0,'markdown syntax loaded')
  local function run(lines)
    local out,states,state={}, {},nil
    for i,line in ipairs(lines) do
      local toks;toks,state=tokenizer.tokenize(md,line,state)
      local list={};for _,tp,tx in tokenizer.each_token(toks) do list[#list+1]={tp,tx} end
      out[i]=list;states[i]=state
    end
    return out,states
  end
  local function has(list,tp,text)
    for _,t in ipairs(list) do if t[1]==tp and t[2]:find(text,1,true) then return true end end
    return false
  end
  local toks,states=run{'# Title\n','```lua\n','local x = "s" -- note\n','return x\n','```\n','after\n'}
  assert(has(toks[3],'keyword','local'),'lua keyword inside the fence')
  assert(has(toks[3],'string','"s"'),'lua string inside the fence')
  assert(has(toks[3],'comment','-- note'),'lua comment inside the fence')
  assert(has(toks[4],'keyword','return'),'the language carries over to the next line')
  assert(type(states[3])=='string' and states[3]==states[4],'open fence state compares by value')
  assert(has(toks[5],'string','```') and states[5]==nil,'the closing fence ends the block')
  assert(has(toks[6],'normal','after'),'markdown resumes after the fence')
  -- The embedded language's own pair state survives a line break inside the block.
  toks,states=run{'```lua\n','x = [[one\n','two]] y\n','```\n'}
  assert(has(toks[3],'string','two]]') and has(toks[3],'symbol','y'),'lua long string spans fence lines')
  assert(states[4]==nil,'block closes after a multi-line string')
  -- A fence inside a string does not end the block early only when it is not
  -- at the start of a line; a line-start fence always closes.
  toks,states=run{'```python\n','s = "```"\n','```\n'}
  assert(has(toks[2],'string','"```"') and type(states[2])=='string','inline fence stays code')
  assert(states[3]==nil,'line-start fence closes')
  -- Unknown or absent languages keep the old behaviour: one string run.
  toks,states=run{'```nosuchlang\n','local x\n','```\n'}
  assert(has(toks[2],'string','local x') and not has(toks[2],'keyword','local'),'unknown language is plain')
  assert(states[3]==nil)
  toks=run{'```\n','local x\n','```\n'}
  assert(has(toks[2],'string','local x'),'bare fence is plain')

  -- ---- glyph coverage blends in linear light -----------------------------
  -- Draw the same text white-on-black and black-on-white. In linear light the
  -- two are complements pixel for pixel (a and 1-a of the same coverage), so
  -- their linear values sum to one; the old sRGB-byte blend made the bytes
  -- sum to 255 instead, which is ~0.43 in linear light at half coverage.
  local dir=assert(os.getenv('BMUX_RENDER_DIR'))
  local function read(path)local f=assert(io.open(path,'rb'));local s=f:read('a');f:close();return s end
  local function shot(name)
    local path=dir..'/'..name..'.bmp';assert(system.save_screenshot(path))
    local bmp=read(path);local start=string.unpack('<I4',bmp,11)
    local bw,bh=string.unpack('<i4',bmp,19),string.unpack('<i4',bmp,23)
    local bits=string.unpack('<I2',bmp,29);local size=bits//8;local stride=((bw*bits+31)//32)*4
    return function(x,y)local row=bh>0 and bh-1-y or y;local o=start+row*stride+x*size+1;return bmp:byte(o+1) end
  end
  local function lin(v)v=v/255;return v<=0.04045 and v/12.92 or ((v+0.055)/1.055)^2.4 end
  local font=assert(renderer.font.load('studio/data/fonts/font.ttf',22))
  local mono=assert(renderer.font.load('studio/data/fonts/monospace.ttf',22))
  local function paint(fg,bg,draw)
    renderer.begin_frame();renderer.set_clip_rect(0,0,10000,10000)
    renderer.draw_rect(0,0,400,60,bg);draw(fg);renderer.end_frame()
  end
  local W,H=300,40
  local function check(label,draw)
    paint({255,255,255,255},{0,0,0,255},draw);local light=shot(label..'-light')
    paint({0,0,0,255},{255,255,255,255},draw);local dark=shot(label..'-dark')
    local partial,worst=0,0
    for y=0,H-1 do for x=0,W-1 do
      local w,k=light(x,y),dark(x,y)
      if w>12 and w<243 then
        partial=partial+1
        local e=math.abs(lin(w)+lin(k)-1);if e>worst then worst=e end
      end
    end end
    assert(partial>50,label..': text has antialiased edges to test ('..partial..')')
    assert(worst<0.035,label..': light and dark coverage are linear complements (worst '..worst..')')
  end
  check('text',function(fg)renderer.draw_text(font,'Wave glyphs',6,6,fg)end)
  check('shaped',function(fg)renderer.draw_grid(mono,'éàçñ ü→ö',6,6,fg)end)
  print('text blend: fenced subsyntax by language, linear-light glyph coverage on both polarities pass')
end,debug.traceback)
if not ok then io.stderr:write(tostring(err),'\n');rawset(_G,'STUDIO_BOOT_FAILED',true)end
require('core').quit(true)
