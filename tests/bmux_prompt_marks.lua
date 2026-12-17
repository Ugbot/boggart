-- BMUX-27, prompt jumps: OSC 133 marks kept on the C grid's rows, carried in
-- the replicated row, used by bmux (Ctrl-B { and }).
--   * the grid: term:row(y).mark, term:prompts(), marks through history and
--     a reflowing resize
--   * the pure lookups in bmux.scrollfind
--   * the real cTUI against a server terminal whose shell marked three
--     prompts at the start (older than the attached tail) and one near the
--     end: { scrolls to the near one locally, { again asks the server and
--     names the older one with its line number, } goes back to live
if package.config:sub(1,1)=='\\'then return 0 end
local uv=require 'uv';local terminal=require 'terminal';local control=require 'control'
local Find=require 'bmux.scrollfind'

-- ---- the grid --------------------------------------------------------------
do
  local t=terminal.new(12,4,50)
  t:feed('\27]133;A\a$ one\r\n\27]133;C\aout\r\n\27]133;P;k=c\a> more\r\n\27]133;A\a$ two two two two\r\n')
  local _,_,history=t:geometry()
  local function row(line)
    if line<=history then return t:row(line,true)end
    return t:row(line-history)
  end
  local p=t:prompts(nil,-1,10)
  assert(p.total==history+4,'numbered over history and screen')
  assert(#p.lines==2,'two prompt starts (a k=c continuation is not one): '..#p.lines)
  assert(row(p.lines[1]).mark=='prompt' and row(p.lines[2]).mark=='prompt','the rows carry the mark')
  local outs=0
  for line=1,p.total do if row(line).mark=='output' then outs=outs+1 end end
  assert(outs==1,'one output mark')
  -- a narrower grid wraps the long prompt; the mark stays on its first row
  t:resize(6,4)
  _,_,history=t:geometry()
  p=t:prompts(nil,1,10)
  assert(#p.lines==2,'still two prompts after reflow: '..#p.lines)
  for _,line in ipairs(p.lines)do
    local r=row(line);assert(r.cells[1].text=='$','a mark sits on the row its prompt starts')
  end
  local q=t:prompts(p.lines[1],1,1)
  assert(q.lines[1]==p.lines[2],'from is exclusive and the scan goes on')
  assert(#t:prompts(0,-1,1).lines==0,'nothing before the first line')
  t:close()
end

-- ---- a screen clear drops the marks on the rows it wipes -------------------
-- `clear`/Ctrl-L (ED 2, ED 0 from home, ED 3 + ED 2) and a full reset (RIS):
-- output printed later onto those rows must not be found as a prompt.
do
  local function texts(t)
    local p=t:prompts(nil,1,20);local _,_,history=t:geometry();local out={}
    for _,line in ipairs(p.lines)do
      local r=line<=history and t:row(line,true) or t:row(line-history)
      local s={};for _,c in ipairs(r.cells)do s[#s+1]=c.text end
      out[#out+1]=table.concat(s):gsub('%s+$','')
    end
    return out
  end
  for _,clear in ipairs{'\27[H\27[2J','\27[H\27[J','\27[H\27[2J\27[3J','\27c'}do
    local t=terminal.new(20,8,50)
    t:feed('\27]133;A\a$ ls\r\n\27]133;C\afile line A\r\nfile line B\r\n\27]133;A\a$ pwd\r\n\27]133;C\a/home\r\n')
    assert(#texts(t)==2,'two prompts before the clear')
    t:feed(clear..'\27[Hl1\r\nfile line B\r\nl3\r\n')
    local found=texts(t)
    assert(#found==0,('no prompt after %q: %s'):format(clear,table.concat(found,' | ')))
    t:feed('\27]133;A\a$ next')
    found=texts(t)
    assert(#found==1 and found[1]=='$ next','the prompt drawn after the clear is found: '..table.concat(found,' | '))
    t:close()
  end
end

-- ---- the lookups -----------------------------------------------------------
do
  local function row(text,mark)
    local cells={}
    for _,ch in utf8.codes(text)do cells[#cells+1]={text=utf8.char(ch),width=1}end
    return {cells=cells,mark=mark}
  end
  local snap={scrollback={rows={row('$ a','prompt'),row('x'),row('$ b','prompt')}},
    screen={row('y','output'),row('$ c   ','prompt')}}
  local m=assert(Find.prompt(snap,nil,-1))
  assert(m.line==5 and m.shown=='$ c','newest first going up, padding dropped from shown')
  m=assert(Find.prompt(snap,m.line,-1));assert(m.line==3,'then the older one')
  m=assert(Find.prompt(snap,m.line,-1));assert(m.line==1)
  assert(Find.prompt(snap,m.line,-1)==nil,'no wrap at the oldest')
  m=assert(Find.prompt(snap,1,1));assert(m.line==3,'down from a line')
  assert(Find.prompt(snap,5,1)==nil,'no wrap at the newest')
  assert(Find.prompt(snap,nil,1).line==1,'down from nothing starts at the oldest')
  assert(Find.revalidate(snap,m)==m,'a prompt match revalidates like a find match')
  assert(Find.top_line(snap,0)==4 and Find.top_line(snap,2)==2 and Find.top_line(snap,99)==1,'top line from an offset')
end

-- ---- the real cTUI ---------------------------------------------------------
local Client=require 'terminal.client';local Layout=require 'bmux.client'
local dir=assert(uv.fs_mkdtemp('/tmp/t15-prompts-XXXXXX'));local socket=dir..'/sock'
assert(uv.fs_mkdir(dir..'/home',448))
local child,admin,layout;local ended=false
local function q(s)return "'"..s:gsub("'","'\\''").."'"end
local function screen()
  if not child then return ''end
  local out={};local _,rows=child:geometry()
  for y=1,rows do for _,c in ipairs(child:row(y).cells)do if c.width>0 then out[#out+1]=c.text end end;out[#out+1]='\n'end
  return table.concat(out)
end
local function await(check,label)
  local deadline=uv.hrtime()+20e9
  repeat uv.run('nowait');if check()then return end;uv.sleep(2)until uv.hrtime()>deadline
  error((label or 'cTUI deadline')..'\n'..screen())
end
local function good(fn)
  local done,why,result=false
  fn(function(e,v)done=true;why=e;result=v end);await(function()return done end)
  assert(not why,why and why.message);return result
end
local function command(op,args)return good(function(cb)layout:command(op,args,cb)end)end
local function request(method,path,body)return good(function(cb)admin:request(method,path,body,cb)end)end
local function prefix(key)assert(child:write('\2'..key)==#key+1)end
local ok,why=xpcall(function()
  assert(control.start{socket=socket})
  admin=Client.new{socket=socket};layout=Layout.new{socket=socket};good(function(cb)layout:start(cb)end)
  command('workspace_create',{title='Prompts'})
  local w=layout:view().workspaces[1];local s=w.surfaces[1];local pane=s.tree.id
  local script=[[for i in 1 2 3; do printf '\033]133;A\007$ cmd-00%s\r\n' $i; done; i=1; while [ $i -le 600 ]; do printf 'row-%03d\r\n' $i; i=$((i+1)); done; printf '\033]133;A\007$ near\r\n'; i=601; while [ $i -le 620 ]; do printf 'row-%03d\r\n' $i; i=$((i+1)); done; stty -echo; while IFS= read -r line; do :; done]]
  local record=request('POST','/terminals',{cmd='/bin/sh',args={'-c',script},cols=80,rows=10,history=2000})
  command('view_add',{workspace_id=w.id,surface_id=s.id,pane_id=pane,view={kind='terminal',terminal_id=record.id,generation=record.generation,title='Shell'}})
  local term=control.terminals.entries[record.id].term
  await(function()local _,_,h=term:geometry();return h and h>=610 end,'history filled')
  assert(#term:prompts(nil,-1,10).lines==4,'the server grid holds four prompt marks')
  -- the server route answers past any tail
  local found=request('GET','/terminals/'..record.id..'/find?mark=prompt&dir=down&limit=3&generation='..record.generation)
  assert(#found.matches==3 and found.matches[1].text=='$ cmd-001' and found.matches[1].line==1,'GET .../find?mark=prompt')
  local command_line=q(uv.exepath())..' bmux --socket '..q(socket)
  child=assert(terminal.open{cmd='/bin/sh',args={'-c',command_line},cols=100,rows=16,history=0,
    env={'HOME='..dir..'/home','BOGGART_HOME='..dir..'/home/.boggart'}})
  await(function()return screen():find('row-620',1,true)end,'the cTUI shows the live screen')
  prefix('{')
  local function count(text)local n=0;for _ in screen():gmatch(text:gsub('%p','%%%0'))do n=n+1 end;return n end
  await(function()return screen():find('Prompt: $ near',1,true)and count('$ near')>=2 end,
    '{ scrolls to the newest prompt above the screen, from the replicated row marks')
  prefix('{')
  await(function()return screen():find('Prompt at line 3/',1,true)and screen():find('(before the attached tail): $ cmd-003',1,true)end,
    '{ past the attached tail asks the server and names the prompt with its line')
  prefix('{')
  await(function()return screen():find('Prompt at line 2/',1,true)and screen():find('(before the attached tail): $ cmd-002',1,true)end,
    '{ again keeps stepping older on the server')
  prefix('}')
  await(function()return screen():find('Prompt at line 3/',1,true)end,'} steps newer on the server')
  prefix('}')
  await(function()return screen():find('Prompt: $ near',1,true)end,'} past the server prompts comes back into the tail')
  prefix('}')
  await(function()return screen():find('Back to the live screen',1,true)and screen():find('row-620',1,true)end,
    '} past the newest prompt returns to the live screen')
  prefix('q');await(function()return child:process_state().exited and child:process_state().eof end,'clean detach')
  ended=true
end,debug.traceback)
if child then child:close()end
if layout then layout:close()end
if admin then admin:close()end
control.stop();uv.run('nowait')
os.execute('rm -rf '..q(dir))
assert(ok,why)
assert(ended)
print('bmux_prompt_marks: grid marks, prompts(), the find route, and { } jumps in the real cTUI pass')
return 0
