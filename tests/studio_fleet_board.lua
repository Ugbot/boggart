-- studio_fleet_board: the Fleet workspace draws the shared blackboard's claims
-- and work (lua/bb.lua board()), written the way another boggart process would
-- write them: straight into the store, not through anything the view owns.
local core=require 'core'
core.add_thread(function()
local ok,err=xpcall(function()
  local shell=require 'shell'
  core.project_dir=system.absolute_path('.')
  local function frame(n)for _=1,n or 1 do core.redraw=true;coroutine.yield(0)end end
  assert(bog and bog.repo,'Studio opens the store, so the board is the shared one')
  local bb=require 'bb'
  local fleet=require('core.swarmview').ensure()
  shell.switch('fleet');frame(3)
  bb.take_work({queue='(none)'}) -- creates the board's tables in a new home
  -- the test home persists between runs; start from an empty board
  bog.db:exec("DELETE FROM bb_work");bog.db:exec("DELETE FROM bb_work_deps")
  bog.db:exec("DELETE FROM bb_work_gone");bog.db:exec("DELETE FROM file_claims")

  bb.add_work('fb-1',{title='port the lexer'},{queue='work/fleet-board'})
  bb.add_work('fb-2',{title='port the parser'},{queue='work/fleet-board'})
  bb.add_work('fb-3',{title='wire the cli'},{queue='work/fleet-board'})
  local held=bb.take_work({queue='work/fleet-board',agent='worker-7',ttl=300})
  -- a second process's take, by a holder that is presumed dead
  bog.repo:work_take('ghost@1',5,'work/fleet-board',os.time()-60)
  assert(bb.claim('docs/fleet-board.md','write',120,'rewriting the intro','worker-7'))

  fleet.board_at=nil;frame(3)
  -- what the view drew this frame, and the rows it holds for the section: a
  -- short window draws a prefix of them and says how many more there are
  assert((fleet.board_drawn or {})[1]=='CLAIMS','the board section is drawn in the Fleet workspace')
  local rows={};for i,r in ipairs(fleet:board_snapshot())do rows[i]=r[1]end
  local drawn=table.concat(rows,'\n')
  if #fleet.board_drawn<#rows then
    assert(fleet.board_more==#rows-#fleet.board_drawn,'a cut board says how many rows it left out')
  end
  local function has(s)assert(drawn:find(s,1,true),'Fleet board shows '..s..'\n'..drawn)end
  has('CLAIMS');has('docs/fleet-board.md  worker-7  rewriting the intro')
  has('WORK');has('work/fleet-board  1 open, 1 held, 1 expired')
  has('port the lexer  '..held.owner);has('left')
  has('ghost@1  lease expired')
  if os.getenv('BMUX_RENDER_DIR')then assert(system.save_screenshot(os.getenv('BMUX_RENDER_DIR')..'/fleet-board.bmp'))end

  -- a group cancelled and forgotten leaves the view once its holder reports
  bb.cancel('work/fleet-board');bb.forget('work/fleet-board')
  assert(bb.done(held,'ok'),'the late report is accepted')
  bb.take_work({queue='work/fleet-board'}) -- any take sweeps the dead holder's item
  bb.release('docs/fleet-board.md','worker-7')
  fleet.board_at=nil;frame(3)
  assert(#fleet:board_snapshot()==0 and #fleet.board_drawn==0,'an empty board draws nothing')
  drawn=table.concat(fleet.board_drawn or {},'\n')
  assert(not drawn:find('fleet-board',1,true),'a forgotten group and a released claim leave the board\n'..drawn)
  print('studio_fleet_board: claims with intent and lease, work counts, held and expired items, and forgotten-group cleanup are drawn from the shared board')
end,debug.traceback)
if not ok then io.stderr:write(tostring(err),'\n');rawset(_G,'STUDIO_BOOT_FAILED',true)end
core.quit(true)
end)
