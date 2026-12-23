-- BBONE-110 and BRAIN-36, the Studio rows. A generated tool in the Library can
-- be tested, exported and rolled back to an earlier revision (define_tool now
-- keeps the body it replaces). A learned workflow has its own section: why it
-- ran, its source steps, cost and savings, and mode / disable / roll back /
-- compare controls that go through the registry, never SQLite.
-- Run as a studio thread: Test runs the tool on one, so the frame loop has to
-- be the real one, not core.step called by hand.
local application=require 'core'
application.add_thread(function()
local ok,err=xpcall(function()
  local core=require 'core'; local LibraryView=require 'core.libraryview'; local json=require 'json'
  require('perm').state().headless='allow'
  local view=LibraryView();core.root_view:get_active_node():add_view(view);core.set_active_view(view)
  local function frame() core.redraw=true; coroutine.yield(0) end
  local function hit(id)for _,h in ipairs(view.hits)do if h.item and h.item.id==id then return h end end end
  -- A button below the fold is reached the way a person reaches it: scrolling.
  local function press(id)
    view.scroll.y,view.scroll.to.y=0,0;frame()
    for _=1,40 do
      if hit(id) then break end
      view.scroll.to.y=view.scroll.to.y+40;view.scroll.y=view.scroll.to.y;frame()
    end
    local h=assert(hit(id),'a '..id..' button is drawn')
    h.item.action();frame();frame();frame()
    view.scroll.y,view.scroll.to.y=0,0
  end
  local function settle(cond)for _=1,200 do frame();if cond()then return true end end;return false end

  -- ---- tools: revisions, rollback, export, test ------------------------------
  -- The suite's HOME outlives a run, so each run names its own tool.
  local name=string.format('lib_echo_%d_%d',os.time(),math.random(1e6))
  local define=bog.tools.registry.define_tool.run
  local schema={type='object',properties={word={type='string',default='hi'}}}
  assert(define{name=name,description='echo a word',input_schema=schema,lua='return "one:"..tostring(args.word)',scope='global'}:find('Defined',1,true))
  assert(define{name=name,description='echo a word',input_schema=schema,lua='return "two:"..tostring(args.word)',scope='global'}:find('Defined',1,true))
  local dir=bog.tools.tools_dir('global')
  local revs=require('toolrevisions').list(dir,name)
  assert(#revs==1 and not revs[1].current,'redefining kept the replaced body as a revision')

  view:set_section('tools');view.last_refresh=0;view:refresh();view:select(name);frame()
  press('tool-test')
  assert(settle(function()return view.test_result and not view.test_result.running end),'the test finishes: '..json.encode(view.test_result))
  assert(view.test_result.ok and view.test_result.text=='two:hi','the test ran the live body with the default argument: '..json.encode(view.test_result))

  press('tool-export')
  local exported=assert(io.open(bog.userdir..'/exports/'..name..'.lua')):read('a')
  assert(exported:find('two:',1,true) and exported:find('return {',1,true),'export writes the portable tool file')

  press('tool-rollback')
  assert(not (view.notice and view.notice.bad),'rollback succeeded: '..tostring(view.notice and view.notice.text))
  assert(bog.tools.registry[name].body:find('one:',1,true),'the earlier body is live again')
  revs=require('toolrevisions').list(dir,name)
  local live,kept=0,0;for _,r in ipairs(revs)do if r.current then live=live+1 else kept=kept+1 end end
  assert(#revs==2 and live==1 and kept==1,'the body it replaced was kept, so the rollback is undoable')
  view:select(name);frame()
  press('tool-rollback')
  assert(bog.tools.registry[name].body:find('two:',1,true),'and rolling back again restores it')

  -- ---- workflows ----------------------------------------------------------------
  local fixture=dofile('tests/fixtures/process_bench/followup.lua')
  local path=os.tmpname();local db=assert(require('db').open(path))
  local r=assert(require('learning.registry').open{db=db,project='library-bench',validate=function()return true,'fixture:owner'end,
    qualification={id='fixture',revision='1',check=function()return true,'fixture:runtime'end}})
  if not require('capability').resolve('bench.send','1') then
    assert(require('capability').register({id='bench.send',version='1',effect='write'},function()error('not dispatched in this suite')end))
  end
  local function add(version,dataset)
    local c=fixture.candidate(false);c.source=c.source..'\n-- version '..version;c.source_hash=require('workflow').hash(c.source)
    assert(r:register('followup',version,c));local report=assert(r:evaluate('followup',version,dataset or fixture.dataset(false),fixture.policy()))
    fixture.qualify(r,'followup',version);return report
  end
  local first=add('1');assert(r:activate('followup','1',first,{expected_generation=0}))
  local dear=fixture.dataset(false);dear.costs.candidate.synthesis=1000
  local second=add('2',dear);assert(r:activate('followup','2',second,{expected_generation=1}))
  assert(r:resolve('followup',{run_id='studio-run'}))

  view:set_section('workflows');view.last_refresh=0;view:refresh();frame()
  local rows={};for _,e in ipairs(view:list())do rows[e.key]=e end
  local e=assert(rows['library-bench/followup'],'the workflow is listed')
  assert(e.active.version=='2' and e.sub=='amortized-negative','listed with its active version and verdict')
  view:select('library-bench/followup');frame()
  local head,body=view:detail(80)
  local function text(rows_)local t={};for _,row in ipairs(rows_)do local l={};for _,s in ipairs(row)do l[#l+1]=s[2]end;t[#t+1]=table.concat(l)end;return table.concat(t,'\n')end
  local shown=text(head)..'\n'..text(body)
  -- displayed_total_cost == evaluation.total_cost
  local num=require('learning.inspect').num
  assert(shown:find(num(second.costs.candidate.total_known)..' total',1,true),'the active cost is the evaluation total: '..shown)
  assert(shown:find('amortized-negative',1,true),'the verdict is shown')
  assert(shown:find('studio-run',1,true) and shown:find('pinned v2',1,true),'why it ran: the run and its pinned version')
  assert(shown:find('ctx:call',1,true) and shown:find('>',1,true),'the source with its step marked')
  -- Nothing was recorded for a run that was only admitted: unknown, not none.
  assert(shown:find('context: unknown',1,true) and shown:find('delegated job: unknown',1,true),'a run with no evidence says unknown: '..shown)
  -- The outline jumps: clicking the call brings its source line into view, lit.
  do
    local I=require('learning.inspect')
    local call,at;for i,it in ipairs(I.source(r,'followup','2').outline)do if it.kind=='call' then call,at=it,i end end
    assert(call and shown:find('-- outline (click to jump) --',1,true) and shown:find('call     bench.send',1,true),'the outline is listed: '..shown)
    local id='wf-outline-'..at
    view.scroll.y,view.scroll.to.y=0,0;frame()
    for _=1,80 do
      if hit(id) then break end
      view.scroll.to.y=view.scroll.to.y+40;view.scroll.y=view.scroll.to.y;frame()
    end
    local h=assert(hit(id),'the call has a row to click')
    local before=view.scroll.to.y
    h.item.action()
    assert(view.jumped and view.jumped.line==call.line,'the jump is to the call line')
    assert(view.scroll.to.y>before,'and scrolls down to it: '..before..' -> '..view.scroll.to.y)
    frame();frame()
    view.scroll.y,view.scroll.to.y=0,0
  end
  -- The pane carries the CLI's component table and example reasons: the
  -- synthesis row that made v2 amortized-negative, and each example's why.
  assert(shown:find('-- cost of v2',1,true),'the cost breakdown is shown: '..shown)
  local syn=shown:match('learning%s+synthesis%s+(%S+)')
  assert(syn==num(1000),'the synthesis row carries the evaluated cost: '..tostring(syn))
  local tot=shown:match('\n%s+total%s+(%S+)')
  assert(tot==num(second.costs.candidate.total_known),'the table total is the headline total: '..tostring(tot))
  local ex=e.active.examples
  assert(#ex>0 and shown:find('-- examples --',1,true),'examples are listed')
  for _,x in ipairs(ex)do assert(shown:find(tostring(x.id)..'  '..x.reason,1,true),'example '..tostring(x.id)..' reason shown') end

  press('wf-compare')
  shown=text(select(2,view:detail(80)))
  assert(shown:find('-- v1 -> v2 --',1,true) and shown:find('+ -- version 2',1,true),'compare shows the diff: '..shown)

  press('wf-mode-review')
  assert(r:mode('followup')=='review','mode review set through the registry')
  press('wf-mode-auto')

  press('wf-rollback')
  assert(r:head('followup').version=='1','roll back to v1')
  assert(r:resolve('followup',{run_id='studio-run'}).version=='2','the pinned run keeps its version')
  view:select('library-bench/followup');frame()
  press('wf-disable')
  local blocked,why=r:resolve('followup',{run_id='after'})
  assert(not blocked and why.code=='version_blocked','disabled: no new run admits it')
  assert(not (view.notice and view.notice.bad),'disable reported as done: '..tostring(view.notice and view.notice.text))

  -- BRAIN-52: an evaluated version is qualified by a plan the host registered.
  local c3=fixture.candidate(false);c3.source=c3.source..'\n-- version 3';c3.source_hash=require('workflow').hash(c3.source)
  assert(r:register('followup','3',c3));assert(r:evaluate('followup','3',fixture.dataset(false),fixture.policy()))
  require('learning.inspect').register_plan('library-bench','followup','bench',function()return (fixture.qualification(false))end)
  view.last_refresh=0;view:refresh();view:select('library-bench/followup');frame()
  press('wf-qualify-1')
  assert(not (view.notice and view.notice.bad),'qualify reported as done: '..tostring(view.notice and view.notice.text))
  assert(r:get('followup','3').host_qualification.qualified==true,'the record is stored on v3 through the registry')
  require('learning.inspect').unregister_plan('library-bench','followup','bench')

  pcall(db.close,db);os.remove(path)
  -- Only the files this run made.
  for _,r in ipairs(require('toolrevisions').list(dir,name))do os.remove(r.path)end
  os.remove(dir..'/'..name..'.lua');os.remove(bog.userdir..'/exports/'..name..'.lua')
  print('Studio Library: tool test/export/rollback and workflow inspect/mode/rollback/disable/compare')
end,debug.traceback)
if not ok then io.stderr:write(tostring(err),'\n'); rawset(_G,'STUDIO_BOOT_FAILED',true) end
application.quit(true)
end)
