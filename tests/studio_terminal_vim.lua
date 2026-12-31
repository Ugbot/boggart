local core=require 'core'; local View=require 'core.terminalview'
local path=os.getenv('BOGGART_HOME')..'/native-vim.txt'
local file=assert(io.open(path,'wb')); file:write('vim native test\n'); file:close()
local view=View{cmd='/usr/bin/vim',args={'-Nu','NONE','-n','-i','NONE',path}}
core.root_view:get_active_node():add_view(view)
local function frame() core.frame_start=system.get_time(); core.step() end
-- A wait ends on its condition; the cap only bounds a hung Vim, so it is
-- generous enough for a loaded machine.
local function wait_for(test)
  local start=system.get_time()
  repeat frame(); if test() then return end; system.wait_event(0.05) until system.get_time()-start>30
  local rows={}
  for y=1,view.rows do local chars={};for _,cell in ipairs(view.terminal:row(y).cells)do chars[#chars+1]=cell.text end;rows[#rows+1]=table.concat(chars)end
  error('native Vim deadline: '..require('json').encode{process=view.terminal:process_state(),state=view.state,cols=view.cols,rows=view.rows}..'\n'..table.concat(rows,'\n'))
end
local function text()
  local lines={}
  for y=1,view.rows do local cells={}; for _,c in ipairs(view.terminal:row(y).cells) do cells[#cells+1]=c.text end; lines[#lines+1]=table.concat(cells) end
  return table.concat(lines,'\n')
end
local function key(name,commit)
  system._test_event{type='keypressed',key=name}
  if commit then system._test_event{type='textinput',text=commit} end
  system._test_event{type='keyreleased',key=name}
end
local ok,err=xpcall(function()
  -- Vim forgets what was just typed when its window changes size, and Studio's
  -- first frames change it twice. So: until the size has settled, and Vim has
  -- drawn its last empty line where that size puts it.
  local still,size=0
  while still<10 do
    core.redraw=true; frame(); system.wait_event(0.005)
    local now=view.cols..'x'..view.rows; still=now==size and still+1 or 0; size=now
  end
  wait_for(function()
    if not(view.state and view.state.alternate and text():find('vim native test',1,true))then return end
    local cells=view.terminal:row(view.rows-1).cells
    return cells[1].text=='~'
  end)
  key('I','i'); frame()
  wait_for(function() return text():find('-- INSERT --',1,true) end)
  system._test_event{type='textinput',text='HELLO_'}; frame()
  wait_for(function() return text():find('HELLO_vim native test',1,true) end)
  key('Escape'); system._test_event{type='textinput',text=':wq'}; key('Return'); frame()
  wait_for(function() return view.dead end)
  assert(view.terminal:process_state().exit_status==0 and not view.state.alternate)
  local result=assert(io.open(path,'rb')); local bytes=result:read('a'); result:close()
  assert(bytes=='HELLO_vim native test\n','SDL text reached Vim exactly once')
  view:try_close(function() end)
  print('actual Vim: native alternate-screen, SDL insert/escape/enter, exact saved text and normal exit pass')
end,debug.traceback)
if not ok then io.stderr:write(tostring(err),'\n'); rawset(_G,'STUDIO_BOOT_FAILED',true) end
core.quit(true)
