-- BSTUD-97: the most-recently-used thread switcher. Cmd/Ctrl+1..9 in the
-- Threads view go to the Nth most recently focused thread; focusing a thread
-- (clicking it, or switching to it) moves it to the front; threads never
-- focused follow in list order; a thread the serve stops listing drops out.
-- Driven through the real keymap; the rows stand in for a joined serve's.
local ok,err=xpcall(function()
  local core=require 'core'; local keymap=require 'core.keymap'
  local store=require 'core.threadstore'
  local ThreadsView=require 'core.threadsview'
  local function row(id) return {id=id,title=id,glyph=' '} end
  store.rows={row('t1'),row('t2'),row('t3'),row('t4')}
  local function frame() core.redraw=true; core.frame_start=system.get_time(); core.step() end
  local function chord(mod,k)
    keymap.modkeys[mod]=true
    local claimed=keymap.on_key_pressed(k)
    keymap.modkeys[mod]=nil
    return claimed
  end
  local function order() return table.concat(store.recent(),',') end

  assert(order()=='t1,t2,t3,t4','nothing focused yet: list order')
  local v=ThreadsView.open(); frame()
  assert(v.selected_id=='t1','the first thread is shown')
  v:select('t3')
  assert(order()=='t3,t1,t2,t4','focus moves t3 to the front: '..order())

  -- mod+2: the previous thread, and the order flips
  assert(chord('ctrl','2'),'ctrl+2 is claimed in the Threads view')
  assert(v.selected_id=='t1','ctrl+2 goes to the 2nd most recent')
  assert(order()=='t1,t3,t2,t4',order())
  assert(chord('cmd','2')); assert(v.selected_id=='t3','cmd+2 flips back')
  assert(chord('cmd','3')); assert(v.selected_id=='t2','cmd+3: the 3rd most recent')
  assert(order()=='t2,t3,t1,t4',order())
  assert(chord('ctrl','4')); assert(v.selected_id=='t4')
  assert(order()=='t4,t2,t3,t1',order())
  -- mod+1 is the one shown: nothing moves
  assert(chord('cmd','1')); assert(v.selected_id=='t4' and order()=='t4,t2,t3,t1')
  -- past the end: no thread, nothing changes
  chord('ctrl','9'); assert(v.selected_id=='t4','ctrl+9 with four threads does nothing')

  -- a thread the serve no longer lists drops out; a new one joins at the end
  store.rows={row('t1'),row('t3'),row('t4'),row('t5')}
  assert(order()=='t4,t3,t1,t5','t2 gone, t5 last: '..order())
  assert(chord('ctrl','4')); assert(v.selected_id=='t5','the new thread is reachable')

  -- outside the Threads view the chords are not the switcher's
  local AgentView=require 'core.agentview'
  local a=AgentView(); core.root_view:get_active_node():add_view(a); core.set_active_view(a)
  local before=order()
  chord('ctrl','2')
  assert(v.selected_id=='t5' and order()==before,'ctrl+2 elsewhere leaves the threads alone')

  print('Studio thread MRU: focus order, Cmd/Ctrl+1..9 switch, flip-back, list changes, scoped to Threads pass')
end,debug.traceback)
if not ok then io.stderr:write(tostring(err),'\n'); rawset(_G,'STUDIO_BOOT_FAILED',true) end
require('core').quit(true)
