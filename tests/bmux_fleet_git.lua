-- tests/bmux_fleet_git.lua -- the Fleet pane's diff, commit and push, against a
-- modal with a stand-in client and no server.
--
--   * the diff view paints paths and patch lines without control bytes (BMUX-308)
--   * a commit or push on a row that is only "alive" (a wrapped terminal that
--     reports no turns) says in the confirm that the agent may be working; an
--     idle row does not (BMUX-309)
--
-- Run from the source root: boggart --eval tests/bmux_fleet_git.lua
local Fleet=require 'bmux.tuifleet'
local passed,failed=0,0
local function ok(cond,name)
  if cond then passed=passed+1 else failed=failed+1;io.write('FAIL: ',name,'\n')end
end
local painted
local tc={clear=function()painted={}end,puts=function(_,_,text)painted[#painted+1]=text end}
local app={opts={},dirty=false}
local ui=Fleet.new(app);ui:open('fleet')
local sent={}
ui.client={close=function()end,find=function()end,git_op=function(_,id,_,action,fields,done)
  sent[#sent+1]={id=id,action=action,fields=fields}
  done(nil,{result={branch='b\27[31m',files={{path='a\27[31m.txt',status='M',added=1,removed=0}},
    patch='@@ -0,0 +1 @@\n+\27]0;title\7\tred\n'}})
end}
local function row(state)
  return {id='r',remote_id='external:x:1',generation=1,name='wrapped\27[1m',cwd='/w',state=state,capabilities={},short_id='R1',provider='custom'}
end

ui:git_diff(row('idle'))
ok(ui.mode=='diff'and ui.diff,'the diff view opens')
ui:draw(tc,100,24)
local all=table.concat(painted,'\n')
ok(all:find('.txt',1,true)and all:find('red',1,true),'the path and the patch are drawn')
ok(not all:find('[%z\1-\8\11-\31\127]'),'no control byte is painted')
local texts={};for _,l in ipairs(ui.diff.lines)do texts[#texts+1]=l.text end
ok(not(table.concat(texts)..ui.diff.title):find('[%z\1-\8\11-\31\127]'),'nor kept in the lines')
ui.mode='fleet'

-- what a narrow screen shows while the question is up
local cur
local function shown()
  ui.source={rows={cur},close=function()end};ui:draw(tc,90,24)
  return ui.confirm and table.concat(painted,'\n')or ''
end
local function commit_text(state)
  ui.confirm=nil;cur=row(state);ui:git_commit(cur);ui.editor.submit('message')
  return shown()
end
local function push_text(state)ui.confirm=nil;cur=row(state);ui:git_push(cur);return shown()end
for name,fn in pairs{commit=commit_text,push=push_text}do
  ok(fn('alive'):find('may be working',1,true),name..' on an alive row warns: '..fn('alive'))
  ok(fn('alive'):find('y confirms',1,true),name..' still takes a y')
  ok(not fn('idle'):find('may be working',1,true),name..' on an idle row does not')
end
ui.client=nil;ui:close()
io.write(passed,' passed, ',failed,' failed\n')
if failed>0 then os.exit(1)end
