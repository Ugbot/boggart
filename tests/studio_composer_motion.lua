local ok,err=xpcall(function()
  local AgentView=require('core.agentview');local perm=require('perm');local modes=require('vimmode')
  local original=modes.enabled;modes.enabled=function()return false end
  local view=AgentView();view.entries={};view.edit_mode='insert'
  local function at(text,cy,cx) view:set_input(text);view.cy,view.cx=cy,cx;view.sel_anchor=nil end
  local function key(k) assert(view:on_key_pressed(k),k) end

  -- word motion: runs of one class, spaces skipped, lines joined at the edges
  at('foo bar.baz',1,12);key('alt+left');assert(view.cx==9,'word left over baz')
  key('alt+left');assert(view.cx==8,'word left over punctuation')
  key('alt+left');assert(view.cx==5,'word left over bar')
  at('foo bar',1,1);key('alt+right');assert(view.cx==4,'word right')
  key('alt+right');assert(view.cx==8,'word right skips the space')
  at('ab\ncd',2,1);key('alt+left');assert(view.cy==1 and view.cx==3,'word left crosses a line')
  at('ab\ncd',1,3);key('alt+right');assert(view.cy==2 and view.cx==1,'word right crosses a line')

  -- line and document motion, with and without extending
  at('one\ntwo',2,3);key('cmd+left');assert(view.cy==2 and view.cx==1)
  key('cmd+right');assert(view.cx==4)
  key('cmd+up');assert(view.cy==1 and view.cx==1)
  key('cmd+down');assert(view.cy==2 and view.cx==4)
  at('hello world',1,7);key('cmd+shift+left');assert(view:composer_selection()=='hello ')
  at('hello world',1,1);key('alt+shift+right');assert(view:composer_selection()=='hello')

  -- delete to a boundary
  at('hello world',1,7);key('cmd+backspace');assert(view:input_text()=='world' and view.cx==1)
  at('hello world',1,6);key('ctrl+k');assert(view:input_text()=='hello')
  at('hello\nworld',1,6);key('ctrl+k');assert(view:input_text()=='helloworld','ctrl+k at end joins lines')
  at('foo bar',1,1);key('alt+delete');assert(view:input_text()==' bar')
  at('hello world',1,1);key('alt+shift+right');key('cmd+backspace')
  assert(view:input_text()==' world','a selection is what gets deleted')

  -- wrapping breaks between words, slices stay contiguous
  view:set_input('aaa bbb ccc')
  local rows=view:composer_visual_rows(8)
  local joined={};for _,r in ipairs(rows) do joined[#joined+1]=r.text end
  assert(table.concat(joined)=='aaa bbb ccc','wrapped rows reassemble the line')
  assert(rows[1].text=='aaa bbb ' and rows[2].text=='ccc','break after the space, not mid-word')
  local b=1;for _,r in ipairs(rows) do assert(r.byte0==b,'byte0 contiguous');b=b+#r.text end
  view:set_input('abcdefghijkl')
  rows=view:composer_visual_rows(5)
  assert(#rows==3 and rows[1].text=='abcde','a word wider than the row still hard-splits')

  -- a parked approval follows the mode, but only when decide() agrees
  local st=perm.state();local saved={st.mode,st.approve_all}
  st.mode='smart';st.approve_all=false
  view.mode,view.approve_all='smart',false
  view.pending={name='write',input={path='/definitely/outside/ws/x.txt'}}
  view:set_mode('auto')
  assert(view.pending.decision==nil,'auto must not approve an outside-workspace write the guard still asks about')
  view.pending={name='write',input={path='inside.txt'}}
  view:set_mode('smart');assert(view.pending.decision==nil)
  view:set_mode('auto');assert(view.pending.decision=='approve','auto settles an ordinary parked call')
  view.pending={name='write',input={path='inside.txt'}}
  view:set_mode('chat');assert(view.pending.decision=='reject','chat rejects a parked call')

  -- approval keys: a means always
  st.mode='smart';view.mode='smart';view.approve_all=false;st.approve_all=false
  view.pending={name='bash',input={command='ls'}}
  key('y');assert(view.pending.decision=='approve' and not st.approve_all,'y approves once')
  view.pending={name='bash',input={command='ls'}}
  key('a');assert(view.pending.decision=='approve' and st.approve_all,'a approves and waives later asks')

  st.mode,st.approve_all=saved[1],saved[2];modes.enabled=original
  print('Studio composer: word/line motion, delete-to-boundary, word wrap, mode-aware approvals pass')
end,debug.traceback)
if not ok then io.stderr:write(tostring(err),'\n');rawset(_G,'STUDIO_BOOT_FAILED',true)end
require('core').quit(true)
