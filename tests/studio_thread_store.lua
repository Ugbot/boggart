-- BSTUD-86 item 3: the Threads store and the review cursor across changes.
--   * a refresh whose server changed mid-request still answers its callback
--     and every queued waiter (with a read of the new server, or the reason
--     there is none) instead of dropping them, which hung the resume picker
--   * the review's diff cursor follows the same file/hunk/line across a
--     reload, and is dropped when that line is gone, never left on whatever
--     the old index now names
-- Driven through the real store and view with a stand-in client per server.
local ok,err=xpcall(function()
  local store=require 'core.threadstore'
  local ThreadsView=require 'core.threadsview'
  local TV=require 'bmux.threadview'

  -- ---- refresh across a server change -------------------------------------
  local real_client=package.loaded['bmux.threadclient']
  local real_ws=package.loaded['shell.workspaces.bmux']
  local made={}
  package.loaded['bmux.threadclient']={new=function(o)
    local c={socket=o.socket,lists={}}
    function c:list(cb) self.lists[#self.lists+1]=cb end
    function c:close() self.closed=true end
    made[#made+1]=c
    return c
  end}
  local ws={session={socket='server-a'}}
  package.loaded['shell.workspaces.bmux']=ws
  store._client,store._for,store.loading,store.waiters,store.again=nil,nil,nil,nil,nil

  local answers={}
  local function waiter(name) return function(why) answers[#answers+1]={name=name,why=why} end end
  store.refresh(waiter('first'))
  local a=assert(made[1],'a client for server a'); assert(#a.lists==1,'one read in flight')
  store.refresh(waiter('queued'))           -- the resume picker, say
  assert(#a.lists==1,'a second refresh waits on the first')

  ws.session={socket='server-b'}             -- joined another server mid-read
  local b=store.client(); assert(b==made[2] and b.socket=='server-b','a client for server b')
  a.lists[1](nil,{threads={{id='old',title='from a'}}})
  assert(#store.rows==0,'server a\'s answer is not shown as server b\'s rows')
  assert(#b.lists>=1,'the stale answer starts a read of the new server')
  assert(#answers==0,'nobody is answered with the old server\'s rows')
  b.lists[1](nil,{threads={{id='new',title='from b'}}})
  for i=2,#b.lists do b.lists[i](nil,{threads={{id='new',title='from b'}}}) end
  assert(#answers==2,'both callbacks answered, got '..#answers)
  assert(answers[1].name=='first' and answers[1].why==nil,'the first caller gets server b\'s read')
  assert(answers[2].name=='queued' and answers[2].why==nil,'the queued waiter is not lost')
  assert(store.find('new') and not store.find('old'),'rows are server b\'s')

  -- leaving the server mid-read answers with the reason, not silence
  answers={}
  store.refresh(waiter('gone'))
  local b_read=b.lists[#b.lists]
  ws.session=nil
  assert(store.client()==nil,'no server joined')
  b_read(nil,{threads={}})
  assert(#answers==1 and answers[1].why and answers[1].why.message:find('Join',1,true),
    'a waiter on a server that went away hears why')

  package.loaded['bmux.threadclient']=real_client
  package.loaded['shell.workspaces.bmux']=real_ws
  store._client,store._for,store.loading,store.waiters,store.again=nil,nil,nil,nil,nil
  store.rows={}

  -- ---- the diff cursor across a reload ------------------------------------
  local patch1=table.concat({
    'diff --git a/a.txt b/a.txt','--- a/a.txt','+++ b/a.txt',
    '@@ -1,2 +1,2 @@','-x','+y',' ctx',
    '@@ -10,1 +10,1 @@','-p','+q',''},'\n')
  local d1={files={{path='a.txt',status='M'}},patch=patch1}
  -- after hunk 2 was discarded, with another file listed ahead of it, so
  -- every surviving line has moved
  local patch2=table.concat({
    'diff --git a/0.txt b/0.txt','--- a/0.txt','+++ b/0.txt','@@ -1 +1 @@','-m','+n',
    'diff --git a/a.txt b/a.txt','--- a/a.txt','+++ b/a.txt',
    '@@ -1,2 +1,2 @@','-x','+y',' ctx',''},'\n')
  local d2={files={{path='0.txt',status='M'},{path='a.txt',status='M'}},patch=patch2}
  local l1=TV.diff_lines(d1); local l2=TV.diff_lines(d2)
  local function at(lines,text,nth)
    local n=0
    for i,l in ipairs(lines) do if l.text==text then n=n+1; if n==(nth or 1) then return i end end end
    error('no line '..text)
  end
  local y1,y2=at(l1,'+y'),at(l2,'+y')
  assert(y1~=y2,'the fixture moves the line')
  assert(ThreadsView.reanchor(l1,l2,y1)==y2,'the cursor follows +y to where it went')
  local h2=at(l1,'@@ -10,1 +10,1 @@')
  local stale=ThreadsView.reanchor(l1,l2,h2)
  assert(stale==nil,'the discarded hunk\'s cursor is dropped, not left on line '..tostring(stale)..
    ' ('..tostring(l2[h2] and l2[h2].text)..')')
  assert(ThreadsView.reanchor(l1,l2,at(l1,'== a.txt'))==at(l2,'== a.txt'),'a file header follows its file')
  assert(ThreadsView.reanchor(l1,l2,nil)==nil,'no cursor stays none')

  print('studio_thread_store: refresh answers every waiter across a server change; the diff cursor follows or drops')
end,debug.traceback)
if not ok then io.stderr:write(tostring(err),'\n'); rawset(_G,'STUDIO_BOOT_FAILED',true) end
require('core').quit(true)
