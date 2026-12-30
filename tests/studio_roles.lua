-- Roles and Teams in the Library, and the role chip beside the model (BTEAM-76):
-- the sections show members, version and teams; switching the chip changes the
-- tools the next turn is offered, a call outside the role is refused, and a role
-- that is gone stops the turn rather than widening it to every tool.
local application=require 'core'
application.add_thread(function()
local ok,err=xpcall(function()
  local core=require 'core';local studio=require 'core.studio';local menu=require 'core.menu'
  local R=require 'roles';local access=require 'access'
  local function frame(n)for _=1,n or 3 do core.redraw=true;coroutine.yield(0)end end
  -- the suite's HOME outlives a run
  for _,r in ipairs(R.list{all=true})do R.delete(r.name)end
  local me=require('principals').acting()
  assert(access.join(me,'eng'));assert(access.join('human:other','ops'))
  assert(R.create{name='reader',members={'tool:read','mcp:ghsrv'},teams='eng'})
  assert(R.create{name='secret',members={'tool:bash'},teams='ops'})

  local lib=studio.open_library('roles');lib:refresh(true);frame(5)
  local function rows(section)
    lib:set_section(section);lib.last_refresh=0;lib:refresh();frame()
    local out={};for _,e in ipairs(lib:list())do out[#out+1]=e.key end;return table.concat(out,' ')
  end
  local function detail()
    local out={};local head,body=lib:detail(60)
    for _,part in ipairs{head,body}do for _,row in ipairs(part)do for _,s in ipairs(row)do out[#out+1]=s[2]end end end
    return table.concat(out,'\n')
  end
  for _,id in ipairs{'tools','workflows','roles','teams'}do
    local found;for _,h in ipairs(lib.hits)do if h.item.id==id then found=h end end
    assert(found and found.x+found.w<=lib.position.x+lib.size.x,'the '..id..' tab is on screen')
  end
  assert(rows('roles')=='reader','only the roles this person may see: '..rows('roles'))
  local text=detail()
  for _,want in ipairs{'reader','v1','eng','read','ghsrv'}do assert(text:find(want,1,true),want..' in '..text)end
  assert(rows('teams'):find('eng',1,true)and rows('teams'):find('ops',1,true),rows('teams'))
  lib:select('eng');text=detail();assert(text:find(me,1,true)and text:find('reader',1,true),text)

  -- the chip, clicked as a person does
  local view=studio.open_agent();frame(5)
  assert(core.root_view.root_node:get_node_for_view(view).active_view==view,'opening the chat brings its tab forward of the Library')
  local function await(check,label)
    local deadline=system.get_time()+45
    repeat frame(1);local got=check();if got then return got end until system.get_time()>deadline
    error(label)
  end
  -- the chip once it is drawn with this label and has stopped moving
  local function chip(label)
    local at,still
    return await(function()
      core.redraw=true;coroutine.yield(0.02)
      for _,h in ipairs(view.hits)do if h.item and h.item.command=='agent:set-role'and(not label or h.item.label==label)then
        local here=h.x..' '..h.y;still=here==at and(still or 0)+1 or 0;at=here
        return still>=3 and h
      end end
    end,'role chip '..tostring(label))
  end
  local function pick(name)
    -- on a loaded machine the composer can still move after the chip looked
    -- still, and the click lands beside it: click again, as a person would
    await(function()
      if menu.open and menu.items[1].label=='No role'then return true end
      menu.hide();local h=chip()
      core.on_event('mousepressed','left',h.x+h.w/2,h.y+h.h/2,1);core.on_event('mousereleased','left',h.x+h.w/2,h.y+h.h/2,1)
    end,'the chip opens its menu')
    local seen={}
    for i,it in ipairs(menu.items)do seen[#seen+1]=it.label;if it.label==name then menu.sel=i end end
    assert(menu.items[menu.sel].label==name,name..' in '..table.concat(seen,', '))
    menu.activate();frame();return seen
  end
  -- what a turn is offered, and what its runner does; no model is asked
  local real=bog.api.run_on;local offered,refusal
  bog.api.run_on=function(_,_,_,opts)
    offered={};for _,t in ipairs(opts.tools and opts.tools()or{})do offered[#offered+1]=t.name end
    table.sort(offered);refusal=opts.run_tool('bash_not_a_tool',{})
  end
  local function turn()
    offered,refusal=nil,nil;assert(view:submit('hello'))
    await(function()return not view.busy end,'the turn did not end')
  end
  chip('No role');turn();local all=#offered;assert(all>2,'every tool: '..all)
  local seen=pick('reader');assert(table.concat(seen,' ')=='No role reader',table.concat(seen,' '))
  assert(bog.session.role=='reader');chip('Role: reader')
  turn();assert(table.concat(offered,' ')=='read','the role is the whole offer: '..table.concat(offered,' '))
  assert(refusal:find("is not in role 'reader'",1,true),refusal)
  R.delete('reader');offered=nil;assert(view:submit('again'))
  await(function()return not view.busy end,'the refused turn ends')
  assert(offered==nil,'a role that is gone runs no turn')
  local last;for _,e in ipairs(view.entries)do if tostring(e.text):find('no longer exists',1,true)then last=e end end
  assert(last,'and the chat says why')
  pick('No role');assert(bog.session.role==nil);turn();assert(#offered==all,'every tool again')
  -- the same for skills: one that is gone runs no turn
  local skills=bog.session.skills;bog.session.skills={'no-such-skill'}
  offered=nil;assert(view:submit('with a lost skill'));await(function()return not view.busy end,'that turn ends')
  bog.session.skills=skills
  assert(offered==nil,'a skill that is gone runs no turn')
  last=nil;for _,e in ipairs(view.entries)do if tostring(e.text):find('no-such-skill',1,true)then last=e end end
  assert(last,'and the chat names it')
  bog.api.run_on=real
  print('Studio roles: Library sections, role chip, offered tools and fail-closed role pass')
end,debug.traceback)
if not ok then io.stderr:write(tostring(err),'\n');rawset(_G,'STUDIO_BOOT_FAILED',true)end
require('core').quit(true)
end)
