-- Split geometry across workspace switches (BSTUD-75), through the real shell
-- and the real Node tree.
local ok,err=xpcall(function()
  local core=require 'core';local shell=require 'shell';local layout=require 'shell.layout'
  local command=require 'core.command';local EmptyView=require('core.rootview').EmptyView
  assert(shell.attached,'the shell composes the window')
  local root=core.root_view.root_node
  local function frame()core.redraw=true;core.frame_start=system.get_time();core.step()end
  local function leaves()return root:get_leaves()end
  local function content()return core.root_view:get_primary_node():get_content_root(root)end
  local dir=assert(os.getenv('HOME'),'the suite runs in its own HOME')
  local function file(name,text)
    local path=dir..'/layout-'..name;local f=assert(io.open(path,'w'));f:write(text or name..'\n');f:close();return path
  end
  local pa,pb,pc,pd=file('a.c'),file('b.c'),file('c.c'),file('d.c')
  local function open(path)return core.root_view:open_doc(core.open_doc(path))end
  -- ---- BSTUD-75: EDIT keeps its split across a switch -------------------------
  shell.switch('edit');frame()
  local va=open(pa)
  local vb=core.root_view:open_view_in('right',require('core.docview')(core.open_doc(pb)))
  local vc=core.root_view:open_view_in('down',require('core.docview')(core.open_doc(pc)))
  local top=content();top:set_divider(0.3);frame()
  assert(#leaves()==3,'three panes before the switch')
  core.set_active_view(vb)

  shell.switch('agent');frame()
  assert(#leaves()==1,'AGENT shows one content pane, not EDIT\'s split')
  local agent_node=core.root_view:get_primary_node()
  for _,v in ipairs(agent_node.views)do assert(v~=va and v~=vb and v~=vc,'no EDIT buffer leaks into AGENT')end

  shell.switch('edit');frame()
  local ls=leaves();assert(#ls==3,'EDIT comes back with three panes, got '..#ls)
  top=content()
  assert(top.type=='hsplit' and math.abs(top.divider-0.3)<1e-9,'outer split and its ratio are kept')
  assert(top.b.type=='vsplit','inner split is kept')
  assert(root:get_node_for_view(va)==top.a,'a stays in the left pane')
  assert(root:get_node_for_view(vb)==top.b.a and root:get_node_for_view(vc)==top.b.b,'b and c stay stacked on the right')
  assert(core.active_view==vb,'the focused pane is focused again')

  -- Zoom is not part of the layout: leave zoomed, return to the full split.
  command.perform('root:zoom');frame();assert(#leaves()==1,'zoom shows one pane')
  shell.switch('fleet');frame();shell.switch('edit');frame()
  assert(#leaves()==3,'a zoomed layout comes back whole')

  -- The agent view in a split of AGENT is found where it is, not added twice.
  shell.switch('agent');frame()
  local studio=require 'core.studio';local note=open(pd)
  core.set_active_view(studio.view);core.root_view:open_view_in('right',EmptyView())
  shell.switch('edit');frame();shell.switch('agent');frame()
  local count=0
  for _,leaf in ipairs(leaves())do for _,v in ipairs(leaf.views)do if v==studio.view then count=count+1 end end end
  assert(count==1,'AGENT\'s conversation is in exactly one pane, got '..count)
  assert(root:get_node_for_view(note),'AGENT keeps its own buffer')
  for _,leaf in ipairs(leaves())do -- drop the extra pane again
    if leaf.active_view:is(EmptyView)then leaf:close_active_view(root);break end
  end
  frame();assert(#leaves()==1)
  shell.switch('edit');frame()

  print('studio_layout: split geometry across workspace switches passes')
end,debug.traceback)
if not ok then io.stderr:write(tostring(err),'\n');rawset(_G,'STUDIO_BOOT_FAILED',true)end
require('core').quit(true)
