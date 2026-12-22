-- Split geometry across workspace switches (BSTUD-75) and per-project layout
-- persistence (BSTUD-77), through the real shell and the real Node tree.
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
  -- The suite's HOME outlives a run: start from a store with no layouts in it.
  local proj=require 'project'
  if proj.get('layout-other')then proj.delete('layout-other')end
  bog.store.kv_del(layout.key('global'));bog.store.kv_del(layout.key('layout-other'))
  -- A scripted run skips the launch load and the save hooks; install them here.
  layout.install()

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

  -- ---- BSTUD-74: the Ctrl-w window gestures reach the pane commands -----------
  local modal=require 'shell.modal';local keymap=require 'core.keymap'
  local function ctrl_w(key,shift)
    modal.pending='window';keymap.modkeys.shift=shift or nil
    local took=modal.intercept(key);keymap.modkeys.shift=nil;frame();return took
  end
  top=content();core.set_active_view(va)
  assert(ctrl_w('l',true) and root:get_node_for_view(va)~=top.a,'Ctrl-w L moves the pane right')
  assert(root:get_node_for_view(va)==top.b.a or root:get_node_for_view(va)==top.b.b)
  assert(ctrl_w('h',true) and root:get_node_for_view(va)==top.a,'Ctrl-w H moves it back')
  assert(ctrl_w('=') and top.divider==0.5 and top.b.divider==0.5,'Ctrl-w = balances every split')
  assert(ctrl_w('o') and #leaves()==1 and core.active_view==va,'Ctrl-w o zooms the pane')
  assert(ctrl_w('o') and #leaves()==3,'and o again gives the others back')
  top.divider=0.3

  -- ---- BSTUD-77: per-project persistence --------------------------------------
  assert(proj.current()=='global')
  assert(layout.save('global'),'the first save writes')
  assert(not layout.save('global'),'an unchanged layout is not rewritten')
  local saved=layout.decode(bog.store.kv_get(layout.key('global')))
  assert(saved and saved.workspaces.edit,'EDIT is saved for global')
  local e=saved.workspaces.edit
  assert(e.type=='hsplit' and math.abs(e.divider-0.3)<1e-9 and e.b.type=='vsplit','saved shape mirrors the tree')
  assert(e.a.tabs[1].path==system.absolute_path(pa) and e.b.b.tabs[1].path==system.absolute_path(pc),'tabs are saved by path')
  assert(saved.workspaces.agent and layout.tabs(saved.workspaces.agent)[1].view=='agent','AGENT saves its conversation')
  assert(not saved.workspaces.bmux,'BMUX is not saved here')

  -- An unsaved buffer follows you to another project; clean ones stay home.
  vc.doc:insert(1,1,'dirty ');assert(vc.doc:is_dirty())
  assert(proj.create('layout-other',{dir}))
  assert(proj.switch('layout-other'));frame()
  ls=leaves();assert(#ls==1,'a project with nothing saved opens an empty window, got '..#ls..' panes')
  assert(root:get_node_for_view(vc) and not root:get_node_for_view(va),'only the dirty buffer is carried')

  -- This project gets its own layout ...
  core.root_view:open_view_in('right',require('core.docview')(core.open_doc(pd)));frame()
  assert(#leaves()==2)
  -- ... saved when it is left, and global's is loaded back.
  assert(proj.switch('global'));frame()
  ls=leaves();assert(#ls==3,'global gets its three panes back, got '..#ls)
  top=content();assert(math.abs(top.divider-0.3)<1e-9,'with its ratio')
  local c_views=0
  for _,leaf in ipairs(ls)do for _,v in ipairs(leaf.views)do if v.doc==vc.doc then c_views=c_views+1 end end end
  assert(c_views==1,'a carried buffer the layout also shows is not doubled, got '..c_views)
  local other=layout.decode(bog.store.kv_get(layout.key('layout-other')))
  assert(other and layout.leaf_count(other.workspaces.edit)==2,'the other project\'s split was saved on leaving it')

  -- A file that has gone leaves its pane empty rather than reshaping the layout.
  vc.doc:undo();os.remove(pd)
  assert(proj.switch('layout-other'));frame()
  ls=leaves();assert(#ls==2,'the pane of a missing file is kept, got '..#ls)
  local empty_panes=0
  for _,leaf in ipairs(ls)do if leaf.active_view:is(EmptyView)then empty_panes=empty_panes+1 end end
  assert(empty_panes==1,'and shows the splash')
  assert(proj.switch('global'));frame()

  -- A garbled or foreign entry is ignored, never applied.
  assert(layout.decode('{not json')==nil and layout.decode('{"version":99}')==nil)
  bog.store.kv_set(layout.key('global'),'{not json');assert(layout.load('global')==false and #leaves()==3)

  -- Launch: the saved layout is loaded into a window that has none.
  bog.store.kv_del(layout.key('global'));layout._saved['global']=nil;assert(layout.save('global'))
  -- Launch lands in AGENT, so EDIT's layout goes to a workspace not yet shown.
  layout.apply(nil);frame();assert(#leaves()==1,'a blank window to load into')
  shell.switch('agent');frame();shell._stash.edit=nil
  assert(layout.load('global'));frame()
  shell.switch('edit');frame()
  ls=leaves();assert(#ls==3 and math.abs(content().divider-0.3)<1e-9,'launch restores EDIT\'s split')
  print('studio_layout: split geometry across workspace switches and per-project layouts pass')
end,debug.traceback)
if not ok then io.stderr:write(tostring(err),'\n');rawset(_G,'STUDIO_BOOT_FAILED',true)end
require('core').quit(true)
