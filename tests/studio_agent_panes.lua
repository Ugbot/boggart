-- BSTUD-78/79 (docs/studio-panels.md phases 5 and 6). Pull: a file the agent
-- writes opens in a pane beside the chat, scrolled to the change, without
-- taking the keyboard; a shell result lands in one agent-shell pane that
-- accumulates the run. Drive: the `workspace` tool lists, splits, opens,
-- focuses, reads, closes, runs a terminal and switches workspace through the
-- same pane operations a person uses, and the approval gate asks about every
-- action but list and read. A turn that edits ends with the cross-file review
-- in the pull pane; a command that needs a terminal runs in a live PTY pane
-- instead of hanging captured; layout_save/layout_load name and recall a
-- layout through the shell's serializer.
local ok,err=xpcall(function()
  local core=require 'core'; local config=require 'core.config'
  local studio=require 'core.studio'; local AgentView=require 'core.agentview'
  local panes=require 'core.agentpanes'; local perm=require 'perm'
  local function frame() core.redraw=true; core.frame_start=system.get_time(); core.step() end
  frame()

  -- the chat, alone in its pane: the state pull has to split
  local chat=studio.agent_view()
  if not chat then
    chat=AgentView(); studio.view=chat
    core.root_view:get_primary_node():add_view(chat)
  end
  local chat_node=core.root_view.root_node:get_node_for_view(chat)
  for _,v in ipairs(chat_node.views) do if v~=chat then chat_node:close_view(v,core.root_view.root_node) end end
  chat_node=core.root_view.root_node:get_node_for_view(chat)
  core.set_active_view(chat); frame()
  local function leaves() return core.root_view.root_node:get_leaves() end
  assert(#leaves()==1,'start with the chat alone, got '..#leaves()..' panes')

  local dir=assert(os.getenv('BOGGART_HOME'))..'/agentpanes'
  os.execute('mkdir -p '..dir)
  -- The stubbed turns below write and page files here in auto mode. ctest runs
  -- this from the source dir while BOGGART_HOME sits under the build dir, so
  -- the files are inside the workspace only when the build dir is inside the
  -- source tree; an out-of-tree build (cmake -B /elsewhere) made every write
  -- ask "outside the workspace" and the turn waited for approval forever.
  -- The boundary is not what this suite tests: put the dir inside it.
  assert(perm.add_child_root(nil,dir),'the scratch dir joins the workspace')
  local function put(path,text) local f=assert(io.open(path,'wb')); f:write(text); f:close() end
  local lines={}; for i=1,60 do lines[i]='line '..i end
  local was=table.concat(lines,'\n')..'\n'
  lines[42]='CHANGED forty-two'
  local a=dir..'/a.txt'; put(a,table.concat(lines,'\n')..'\n')

  -- pull: an edit opens the file beside the chat at the changed line
  panes.pull('edit',{path=a,old_string='line 42',new_string='CHANGED forty-two'},'edited',was)
  frame()
  assert(#leaves()==2,'the chat pane split once for the pulled file')
  assert(core.active_view==chat,'the chat keeps the keyboard')
  local function holder(path)
    for _,leaf in ipairs(leaves()) do
      for _,v in ipairs(leaf.views) do
        if v.doc and v.doc.filename and v.doc.filename:find(path,1,true) then return leaf,v end
      end
    end
  end
  local pull_leaf,av=holder('a.txt')
  assert(pull_leaf and pull_leaf~=core.root_view.root_node:get_node_for_view(chat),'the file is in its own pane, not behind the chat')
  assert(pull_leaf.active_view==av,'and showing')
  assert(av.doc.lines[42]=='CHANGED forty-two\n','the pane shows the written text')
  assert(av.doc:get_selection()==42,'scrolled to the first changed line, got '..av.doc:get_selection())

  -- a second write lands in the same pane, not a third one
  local b=dir..'/b.txt'; put(b,'new file\n')
  panes.pull('write',{path=b,content='new file\n'},'wrote',nil); frame()
  assert(#leaves()==2,'one pull pane for the run')
  assert(holder('b.txt')==pull_leaf,'second file joins the pull pane')
  -- a failed edit and a disabled pull move nothing
  panes.pull('edit',{path=dir..'/missing.txt'},'Tool error: [not_found] no file',nil)
  assert(not holder('missing.txt'),'a failed edit opens nothing')

  -- pull: shell output accumulates in one agent-shell terminal pane
  panes.pull('bash',{command='echo hi'},'hi\nthere\n'); frame()
  panes.pull('bash',{command='false'},'Tool error: exit 1',nil); frame()
  local shell=panes.shell_view()
  assert(core.root_view.root_node:get_node_for_view(shell)==pull_leaf,'shell output in the pull pane')
  assert(core.active_view==chat,'still the chat')
  local text=assert(shell:tail_text(50),'shell pane has text')
  assert(text:find('$ echo hi',1,true) and text:find('there',1,true),'first command and output: '..text)
  assert(text:find('$ false',1,true) and text:find('[failed]',1,true),'second command marked failed: '..text)
  local count=0
  for _,v in ipairs(core.root_view.root_node:get_children()) do if v.agent_shell then count=count+1 end end
  assert(count==1,'one agent shell pane, got '..count)
  config.agent_pull_shell=false
  panes.pull('bash',{command='echo quiet'},'quiet\n'); frame()
  assert(not shell:tail_text(50):find('echo quiet',1,true),'agent_pull_shell=false keeps output inline only')
  config.agent_pull_shell=true

  -- the wiring: a write the coordinator's own run_tool performs is pulled
  local c=dir..'/c.txt'
  local saved_run_on,saved_mode=bog.api.run_on,chat.mode
  chat:set_mode('auto')
  local wrote
  bog.api.run_on=function(_,_,_,opts)
    wrote=opts.run_tool('write',{path=c,content='from the turn\n'})
    return true
  end
  chat:submit('write c')
  -- the studio's pump is a core thread; step the scheduler the way it does
  for _=1,100 do
    if not chat.busy then break end
    if bog.sched and #bog.sched.actors>0 then bog.sched.step(false) end
    chat:tick(); frame()
  end
  bog.api.run_on=saved_run_on; chat:set_mode(saved_mode or 'smart')
  assert(not chat.busy,'the stubbed turn finished')
  assert(type(wrote)=='string' and not wrote:find('^Tool error'),'the write ran: '..tostring(wrote))
  assert(holder('c.txt')==pull_leaf,'a write from the turn opens in the pull pane')

  -- a second turn: an edit to an existing file and a command that needs a
  -- terminal. The edit leaves review marks, so the turn ends on the Review
  -- list in the pull pane; `less` runs live in a PTY pane, not captured.
  assert(panes.needs_terminal('less README.md') and panes.needs_terminal('FOO=1 vim x')
    and panes.needs_terminal('tail -f log') and panes.needs_terminal('python3'),'tty programs need a terminal')
  assert(not panes.needs_terminal('less x | cat') and not panes.needs_terminal('python3 run.py')
    and not panes.needs_terminal('tail -n 5 log') and not panes.needs_terminal('make test'),
    'captured stdout, a script, a plain command run captured')
  local studio_mod=require 'core.studio'
  if studio_mod.review then
    local n=core.root_view.root_node:get_node_for_view(studio_mod.review)
    if n then n:close_view(studio_mod.review,core.root_view.root_node) end
  end
  local handed
  chat:set_mode('auto')
  bog.api.run_on=function(_,_,_,opts)
    local now=(bog.util.read_file(a) or ''):gsub('line 7\n','SEVEN\n',1)
    opts.run_tool('write',{path=a,content=now})
    handed=opts.run_tool('bash',{command='less '..a})
    return true
  end
  chat:submit('edit a, page it')
  for _=1,100 do
    if not chat.busy then break end
    if bog.sched and #bog.sched.actors>0 then bog.sched.step(false) end
    chat:tick(); frame()
  end
  bog.api.run_on=saved_run_on; chat:set_mode(saved_mode or 'smart')
  assert(not chat.busy,'the second stubbed turn finished')
  assert(type(handed)=='string' and handed:find('running live in pane %d+'),'less was handed to a pane: '..tostring(handed))
  local live_id=tonumber(handed:match('pane (%d+)'))
  local live
  for _,v in ipairs(core.root_view.root_node:get_children()) do if v.agent_pane_id==live_id then live=v end end
  assert(live and live.terminal and not live.agent_shell and not live.dead,'a live PTY terminal pane, not the captured shell')
  assert(not shell:tail_text(200):find('$ less',1,true),'a handed-off command is not echoed into the captured shell pane')
  local review=assert(studio_mod.review,'the turn opened the review')
  local rnode=core.root_view.root_node:get_node_for_view(review)
  assert(rnode and rnode~=core.root_view.root_node:get_node_for_view(chat),'the review is in a pane beside the chat')
  assert(rnode.active_view==review,'and showing')
  assert(review.total_hunks>=1,'it lists the turn\'s hunk, got '..tostring(review.total_hunks))
  assert(core.active_view==chat,'the chat keeps the keyboard')
  core.root_view.root_node:get_node_for_view(live):close_view(live,core.root_view.root_node)
  frame()

  -- drive: the tool is registered and goes through the ordinary registry
  assert(bog.tools.registry.workspace,'workspace tool registered in the studio')
  -- the ungated call is refused: changing the layout needs a yes
  assert(bog.tools.run('workspace',{action='split',dir='down'}):find('permission_error',1,true),
    'a split with nobody to approve it is refused')
  -- through the approval path the coordinator uses, with a person saying yes
  local asks={}
  local gated=perm.wrap_run(bog.tools.run,{mode='smart'},{untracked=true,on_ask=function(rec)
    asks[#asks+1]=perm.summarise(rec.tool or 'workspace',rec.input); rec.decision='approve'
  end})
  local function ws(input) return gated('workspace',input) end
  local list=ws{action='list'}
  assert(#asks==0,'list does not ask')
  assert(list:find('a.txt',1,true) and list:find('agent shell',1,true),'list names the panes: '..list)
  local before=#leaves()
  local out=ws{action='split',dir='down',kind='file',path=a,line=10}
  assert(out:find('^opened pane %d+'),out)
  assert(#asks==1 and asks[1]:find('^split'),'the split asked first: '..tostring(asks[1]))
  assert(#leaves()==before+1,'split added a pane')
  assert(core.active_view.doc and core.active_view.doc:get_selection()==10,'split opened at the line asked for')
  local split_id=tonumber(out:match('pane (%d+)'))
  out=ws{action='focus',pane='b.txt'}; assert(out:find('^focused'),out)
  assert(core.active_view.doc.filename:find('b.txt',1,true),'focus by path fragment')
  out=ws{action='read',pane=tostring(split_id),lines=1}
  assert(out=='line 60\n','read a file pane: '..out)
  assert(ws{action='close',pane=tostring(chat.agent_pane_id or 0)}:find('^Tool error'),'closing nothing / the chat is refused')
  panes.panes() -- assigns the chat an id
  assert(ws{action='close',pane=tostring(chat.agent_pane_id)}:find('chat pane is not closed'),'the chat is never closed by the agent')
  out=ws{action='close',pane=tostring(split_id)}; assert(out:find('^closed'),out)
  assert(#leaves()==before,'close removed the split pane')
  assert(ws{action='split',dir='diagonal'}:find('^Tool error: %[bad_request%]'),'bad dir')
  assert(ws{action='explode'}:find('^Tool error: %[bad_request%]'),'bad action')
  assert(ws{action='workspace',name='nowhere'}:find('^Tool error'),'unknown workspace')

  -- terminal: a real command in a real pane, read back
  out=ws{action='terminal',command="printf 'READY-%s' 42",cwd=dir}
  assert(out:find('^opened pane %d+ %(terminal'),out)
  local tid=out:match('pane (%d+)')
  local start=system.get_time(); local got
  repeat frame(); got=ws{action='read',pane=tid}; if got:find('READY-42',1,true) then break end; system.wait_event(0.05)
  until system.get_time()-start>5
  if not got:find('READY-42',1,true) then
    -- say whether the command never ran, never wrote or was never read
    local seen={}
    for _,v in ipairs(core.root_view.root_node:get_children()) do
      if v.terminal and tostring(v.agent_pane_id)==tid then
        for k,value in pairs(v.terminal:process_state() or {}) do seen[#seen+1]=k..'='..tostring(value) end
        local c,r,h=v.terminal:geometry(); seen[#seen+1]=string.format('grid=%dx%d+%d',c,r,h)
        seen[#seen+1]='error='..tostring(v.spawn_error)
      end
    end
    table.sort(seen); error('terminal output read back: '..tostring(got)..' ['..table.concat(seen,' ')..']',0)
  end
  ws{action='close',pane=tid}

  -- the gate: smart mode asks about every action but list and read
  local st={mode='smart'}
  assert(perm.policy_for('workspace',st,{action='list'})=='allow','list just looks')
  assert(perm.policy_for('workspace',st,{action='read',pane='1'})=='allow','read just looks')
  for _,act in ipairs{'split','open','focus','close','terminal','workspace'} do
    assert(perm.policy_for('workspace',st,{action=act})=='ask',act..' asks')
  end
  assert(perm.policy_for('workspace',{mode='auto'},{action='close'})=='allow','autonomous runs it')
  assert(perm.policy_for('workspace',st,{action='layout_save'})=='ask' and perm.policy_for('workspace',st,{action='layout_load'})=='ask',
    'saving and loading a layout ask')

  -- layouts by name, through the shell's own serializer
  local n0=#leaves()
  out=ws{action='layout_save',name='reviewing'}
  assert(out:find("as 'reviewing'",1,true),out)
  out=ws{action='split',dir='down',kind='file',path=b}; assert(out:find('^opened'),out)
  assert(#leaves()==n0+1,'a pane added after the save')
  out=ws{action='layout_load',name='reviewing'}
  assert(out=="loaded layout 'reviewing'",out); frame()
  assert(#leaves()==n0,'loading puts the saved panes back, got '..#leaves()..' want '..n0)
  assert(core.root_view.root_node:get_node_for_view(chat),'the chat is still on screen')
  assert(ws{action='layout_load',name='nowhere'}:find('^Tool error: %[not_found%]'),'an unknown layout')
  assert(ws{action='layout_save',name='../x'}:find('^Tool error: %[bad_request%]'),'a name is a plain word')
  out=ws{action='layout_save'}; assert(out:find("project",1,true),out)
  assert(ws{action='layout_load'}:find('^loaded'),'the project layout comes back')
  local s=perm.summarise('workspace',{action='terminal',command='make test',dir='down'})
  assert(s:find('^terminal') and s:find('command=make test',1,true),'the ask says what it does: '..s)

  perm.remove_child_root(nil,dir)
  print('Studio agent panes: pull file/shell beside the chat, workspace tool drive, gate asks for layout changes pass')
end,debug.traceback)
if not ok then io.stderr:write(tostring(err),'\n'); rawset(_G,'STUDIO_BOOT_FAILED',true) end
require('core').quit(true)
