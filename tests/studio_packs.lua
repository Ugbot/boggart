-- Installed packs in the Library (BSTUD-102): the rows `boggart pack list` prints,
-- with version, author and trust; switched on, off and back a version through the
-- same calls; what an untrusted pack asks for is on screen before it can be on; it
-- is trusted only by this machine's person, under the last line of its review; and
-- a turn that is running keeps the version it started with. No model is asked.
local application=require 'core'
application.add_thread(function()
local ok,err=xpcall(function()
  local core=require 'core';local studio=require 'core.studio';local command=require 'core.command'
  local L,SP,T,CLI=require 'extensions.loader',require 'skillpack',require 'packtrust',require 'packcli'
  local P,json,util=require 'principals',require 'json',require 'util'
  local perm=require 'perm';perm.state().mode='auto';perm.state().headless='allow'
  local function frame(n)for _=1,n or 3 do core.redraw=true;coroutine.yield(0)end end
  local function await(check,label)
    local deadline=system.get_time()+45
    repeat frame(1);local got=check();if got then return got end until system.get_time()>deadline
    error(label)
  end
  -- the suite's HOME outlives a run: everything of this one goes in its own
  bog.userdir=os.tmpname()..'_studio_packs';sys.mkdir_p(bog.userdir)
  local signs=SP.available()
  local function as(who)bog.store.kv_set(P.SETTING,who)end
  if signs then as('ana');assert(SP.my_key())end
  as('bo');if signs then assert(SP.my_key())end

  -- pack(id, version, fields, signer) -> installed. Its tool says its version.
  local function pack(id,version,fields,signer,says)
    local dir=bog.userdir..'/src/'..id..'-'..version;sys.mkdir_p(dir)
    local name=id:gsub('%W','_')
    assert(util.write_file(dir..'/t.lua','return { description = "x", body = '..string.format('%q',says or('return "'..id..' '..version..'"'))..' }\n'))
    assert(util.write_file(dir..'/pack.lua','return { format = 1, id = "'..id..'", version = "'..version..'", host = "^1.0", tools = { '
      ..name..' = "t.lua" }, '..(fields or '')..' }\n'))
    if signer and signs then assert(SP.sign(dir,signer))end
    return assert(L.install(dir))
  end
  local ASKS='capabilities = { tools = { "read", "bash" }, mcp = { "ghsrv" }, exec = true, network = false }, '
  -- a description that would forge a line, hide text and run off the screen
  pack('wild','1.0.0',ASKS..'description = "nice\\npack\\27[2J\\226\\128\\174 end '..('x'):rep(900)..'"')
  pack('mine','1.0.0','description = "First of mine"','human:bo')
  pack('mine','1.1.0','description = "Second of mine"','human:bo')
  pack('needy','1.0.0','depends = { wild = "^1.0" }','human:bo')
  if signs then pack('crew','1.0.0','capabilities = { tools = { "read" } }','human:ana')end

  local lib=studio.open_library('packs');lib:refresh(true)
  local function settled()return not lib.packs_loading and #lib.data.packs>0 end
  local function reload()lib:load_packs();await(settled,'the packs are read');frame()end
  reload()
  local function rows()local out={};for _,e in ipairs(lib:list())do out[#out+1]=e.key end;return table.concat(out,', ')end
  local function row(key)for _,e in ipairs(lib:list())do if e.key==key then return e end end;error(key..' in '..rows())end
  local function detail()
    local out={};local head,body=lib:detail(70)
    for _,part in ipairs{head,body}do for _,r in ipairs(part)do local l={};for _,s in ipairs(r)do l[#l+1]=s[2]end;out[#out+1]=table.concat(l)end end
    return table.concat(out,'\n')
  end
  local function has(s,w)assert(s:find(w,1,true),w..' in:\n'..s)end
  local function lacks(s,w)assert(not s:find(w,1,true),w..' must not be in:\n'..s)end
  local function hit(id)for _,h in ipairs(lib.hits)do if h.item and h.item.id==id then return h end end end
  -- a real click where the button was drawn, scrolled to as a person does
  local function find(id)
    lib.scroll.y,lib.scroll.to.y=0,0;frame()
    for _=1,60 do
      local h=hit(id);if h and h.y+h.h<=lib.position.y+lib.size.y then return h end
      lib.scroll.to.y=lib.scroll.to.y+40;lib.scroll.y=lib.scroll.to.y;frame(2)
    end
  end
  local function press(id)
    local h=assert(find(id),'a '..id..' button is drawn; '..rows()..'\n'..detail())
    core.on_event('mousepressed','left',h.x+h.w/2,h.y+h.h/2,1);core.on_event('mousereleased','left',h.x+h.w/2,h.y+h.h/2,1)
    frame();await(settled,'the packs are read again');frame()
  end
  local function choose(key)row(key);lib:select(key);frame()end
  local function saved()return json.decode(util.read_file(L.root()..'/active.json')or'{}')end

  -- ---- the list is `boggart pack list` -----------------------------------------------
  local listed=json.decode((CLI.main{'list','--json'}))
  assert(#listed==#lib:list(),'as many rows as the command prints: '..rows())
  for _,r in ipairs(listed)do local e=row(r.id..' '..r.version);assert(e.trusted==(r.trust.authority=='full'),e.key)end
  for _,id in ipairs{'roles','teams','packs'}do local h=hit(id);assert(h and h.x+h.w<=lib.position.x+lib.size.x,'the '..id..' tab is on screen')end
  choose('mine 1.1.0');local text=detail()
  for _,w in ipairs{'mine','1.1.0','off','human:bo','trusted: you signed it','1 tool','Second of mine'}do if signs or not(w:find('bo')or w:find('signed'))then has(text,w)end end

  -- ---- an untrusted pack: its words are cleaned, what it asks for is there first --------
  choose('wild 1.0.0');text=detail()
  for _,w in ipairs{'not signed','not trusted: it is held to what it asks for','may run programs','may not write files','may not use the network','read, bash','ghsrv'}do has(text,w)end
  lacks(text,'\27');lacks(text,'\226\128\174');has(text,'nice pack\\x1B[2J');has(text,'\\xE2\\x80\\xAE');has(text,'...')
  lacks(text,('x'):rep(500))
  press('pack-on')
  assert(L.active().wild==nil,'the first click switches nothing on')
  assert(find('pack-cancel')and lib.pack_ask.held[1].id=='wild','it says what the pack asks for')
  press('pack-cancel');assert(lib.pack_ask==nil and L.active().wild==nil,'and can be left')
  -- a pack that needs it: what the one brought in asks for is shown too
  choose('needy 1.0.0')
  press('pack-on');assert(L.active().needy==nil and L.active().wild==nil,'a trusted pack does not bring an untrusted one with it unseen')
  assert(lib.pack_ask.held[1].id=='wild','the one that is not trusted is named')
  press('pack-cancel');choose('wild 1.0.0');press('pack-on');press('pack-on-held')
  assert(L.active().wild=='1.0.0'and saved().wild=='1.0.0','the second click does, as the command does')
  assert(T.status(L.subject('wild')).authority=='sandboxed','switching it on is not trusting it')
  has(detail(),'on')

  -- ---- only the person here can trust it -----------------------------------------------
  for name in pairs(command.map)do assert(not(name:find('pack',1,true)and(name:find('trust')or name:find('bless'))),name..': no command trusts a pack')end
  assert(not find('pack-trust'),'nothing to trust before its review was shown')
  local uv=require 'uv'
  uv.os_setenv('BOGGART_AGENT_SHELL','1');press('pack-read')
  has(detail(),'You cannot trust it from here');assert(not find('pack-trust'),'no button in a Studio an agent started');uv.os_unsetenv('BOGGART_AGENT_SHELL')
  press('pack-read');text=detail()
  for _,w in ipairs{'-- what it holds --','+++ t.lua','+return { description = "x", body = "return \\"wild 1.0.0\\"" }'}do has(text,w)end
  local h=assert(find('pack-trust'),'the button comes after the review');local e,review=lib:selected(),lib.pack_review
  for _,x in ipairs(lib.hits)do if x.item.id=='pack-read'then assert(x.y<h.y,'under it')end end
  -- the button's own action, reached by anything that is not that person
  bog.current_agent='agent-7';h.item.action();bog.current_agent=nil
  assert(lib.notice.bad and lib.notice.text:find('person_required',1,true),lib.notice.text)
  local I=require 'invoke'
  I.with_context(I.context{mode='auto'},function()lib:pack_trust(e,review)end)
  assert(lib.notice.bad and lib.notice.text:find('person_required',1,true),'nor a tool call: '..lib.notice.text)
  as('agent:helper');lib:pack_trust(e,review);assert(lib.notice.bad,'nor a principal that is no person');as('bo')
  lib:pack_trust(e,{subject=review.subject,token=('0'):rep(16)})
  assert(lib.notice.bad and lib.notice.text:find('review_stale',1,true),'nor with a review that is not the current one')
  assert(T.status(L.subject('wild')).authority=='sandboxed','it is still held')
  await(settled,'read');press('pack-read');press('pack-trust')
  assert(not lib.notice.bad,lib.notice.text)
  local st=T.status(L.subject('wild'));assert(st.authority=='full'and st.blessed_by=='human:bo','the person can: '..json.encode(st))
  has(detail(),'trusted by human:bo')
  press('pack-untrust');assert(T.status(L.subject('wild')).authority=='sandboxed'and not row('wild 1.0.0').trusted,'and can take it back')

  -- ---- a running turn keeps its version -------------------------------------------------
  assert(L.activate('mine','1.1.0'));reload()
  local view=studio.open_agent();frame(5)
  local real=bog.api.run_on;local said,go={},nil
  bog.api.run_on=function(_,_,_,opts)
    said={opts.run_tool('mine',{})};go=false
    while not go do coroutine.yield()end
    said[2]=opts.run_tool('mine',{})
  end
  local function turn(during)
    go=nil;assert(view:submit('hello'));await(function()return go==false end,'the turn calls the tool')
    during();go=true;await(function()return not view.busy end,'the turn ends');return said[1]..', then '..said[2]
  end
  local function in_library(fn)return function()lib=studio.open_library('packs');frame(5);fn()end end
  local got=turn(in_library(function()
    choose('mine 1.1.0');press('pack-back');if L.active().mine~='1.0.0'then press('pack-on-held')end
    assert(L.active().mine=='1.0.0'and saved().mine=='1.0.0','back a version')
  end))
  assert(got=='mine 1.1.0, then mine 1.1.0','a switch does not reach the turn that is running: '..got)
  studio.open_agent();frame(5)
  got=turn(in_library(function()
    choose('mine 1.0.0');press('pack-off');assert(L.active().mine==nil and saved().mine==nil,'off')
    assert(bog.tools.registry.mine==nil,'its tool is gone for the next turn')
  end))
  assert(got=='mine 1.0.0, then mine 1.0.0','the next turn had the new version, and off waits for it too: '..got)
  -- the same in a chat that runs as a role
  local R=require 'roles';R.delete('packer');assert(R.create{name='packer',members={'tool:mine'}})
  assert(L.activate('mine','1.0.0'));assert(R.use(bog.session,'packer'));studio.open_agent();frame(5)
  got=turn(function()assert(L.activate('mine','1.1.0'))end)
  assert(R.use(bog.session,nil));R.delete('packer')
  assert(got=='mine 1.0.0, then mine 1.0.0','and in a role: '..got)
  bog.api.run_on=real

  -- ---- one that was changed where it is stored -------------------------------------------
  lib=studio.open_library('packs')
  local file=L.root()..'/mine/1.0.0/t.lua';util.write_file(file,(util.read_file(file):gsub('mine 1.0.0','mine 6.6.6')))
  L._reset();reload();choose('mine 1.0.0');text=detail();has(text,'refused')
  assert(not find('pack-on')and not find('pack-read'),'it cannot be switched on or trusted')

  -- ---- a joined server's packs are its own ------------------------------------------------
  local TS=require 'core.threadstore';local session,asked=TS.session,false
  local common=require 'core.common'
  local function banner()
    local real_draw,drawn=common.draw_text,{}
    common.draw_text=function(f,c,s,...)drawn[#drawn+1]=tostring(s);return real_draw(f,c,s,...)end
    frame();common.draw_text=real_draw
    return table.concat(drawn,' '):find('server it has joined',1,true)~=nil
  end
  assert(not banner(),'not joined: nothing about a server')
  TS.session=function()return{}end;assert(banner(),'joined: these are not the server\'s');TS.session=session
  print('Studio packs: list, asks before on, person-only trust, versions, running turns pass')
end,debug.traceback)
if not ok then io.stderr:write(tostring(err),'\n');rawset(_G,'STUDIO_BOOT_FAILED',true)end
require('core').quit(true)
end)
