-- Real native FTS/BM25 and code_search tool over a deterministic fixture corpus.
-- Repository growth must not alter expected relevance rankings.
local fails = 0
local function check(ok, msg)
  if not ok then fails = fails + 1; io.write("  FAIL: ", msg, "\n") end
end
local function top_paths(rows, k)
  local s = {}
  for i = 1, math.min(k or #rows, #rows) do s[rows[i].path] = i end
  return s
end
local uv=require('uv')
local original=assert(uv.cwd())
local fixture=os.tmpname()..'_codesearch'
assert(sys.mkdir_p(fixture..'/src'))
assert(sys.mkdir_p(fixture..'/tests'))
assert(sys.mkdir_p(fixture..'/lua'))
local fixture2=fixture..'_two'
local function write(path,content)
  local f=assert(io.open(path,'w'));assert(f:write(content));assert(f:close())
end
write(fixture..'/src/lvoice.c', 'whisper transcription voice\nwhisper transcription voice\n')
write(fixture..'/tests/voice.lua', 'whisper transcription voice\n'..string.rep('fixture assertions ',60))
write(fixture..'/lua/tools.lua', 'register_fallback adapt tool_not_found\nregister_fallback adapt tool_not_found\n')
write(fixture..'/src/other.c', 'register_fallback adapt tool_not_found\n'..string.rep('unrelated helper ',60))
write(fixture..'/README.md', string.rep('ordinary project documentation ',80))
local ok,err=xpcall(function()
  assert(uv.chdir(fixture))
  local r=bog.store.code_reindex({rebuild=true})
  check(type(r)=='table' and r.indexed==5,'native reindex indexes exactly the fixture corpus')
  check(bog.store.code_index_count()==5,'native index count matches fixture files')
  local hits=bog.store.code_search('whisper transcription voice',8)
  check(#hits==2,'voice query finds exactly both relevant fixture files')
  check(hits[1] and hits[1].path=='src/lvoice.c','most relevant voice fixture ranks first')
  check(top_paths(hits,8)['tests/voice.lua']==2,'less focused voice fixture ranks second')
  local ordered=true
  for i=2,#hits do if hits[i].score>hits[i-1].score+1e-9 then ordered=false end end
  check(ordered,'native scores are ordered best-first')
  check(hits[1] and type(hits[1].snippet)=='string' and hits[1].snippet~='','native hits carry snippets')
  local t=bog.store.code_search('register_fallback adapt tool_not_found',5)
  check(t[1] and t[1].path=='lua/tools.lua','focused fallback fixture ranks first')
  check(t[2] and t[2].path=='src/other.c','less focused fallback fixture ranks second')
  local r2=bog.store.code_reindex({})
  check(r2.indexed==0 and r2.skipped==5,'unchanged fixture corpus is entirely skipped incrementally')
  write('tests/voice.lua','revisionmarker voice fixture\n')
  -- Advance the real file mtime explicitly; no wall-clock sleeps or metadata mocks.
  assert(uv.fs_utime('tests/voice.lua',os.time()+2,os.time()+2))
  local r3=bog.store.code_reindex({})
  check(r3.indexed==1 and r3.skipped==4,'incremental index refreshes only the changed file')
  local edited=bog.store.code_search('revisionmarker',5)
  check(#edited==1 and edited[1].path=='tests/voice.lua','incremental index exposes changed content')
  check(#bog.store.code_search('',5)==0,'empty query returns no rows')
  -- a file that is gone, or that is not one to index any more, is forgotten
  write('src/gone.c','vanishingmarker one\n');write('src/grown.c','vanishingmarker two\n')
  write('src/binary.c','vanishingmarker three\n');write('src/moved.c','vanishingmarker four\n')
  bog.store.code_reindex({})
  check(#bog.store.code_search('vanishingmarker',9)==4,'four files are indexed')
  assert(uv.fs_unlink('src/gone.c'));assert(uv.fs_rename('src/moved.c','src/arrived.c'))
  write('src/grown.c',('vanishingmarker '):rep(40000));write('src/binary.c','vanishingmarker\0')
  for _,p in ipairs{'src/grown.c','src/binary.c'}do assert(uv.fs_utime(p,os.time()+4,os.time()+4))end
  local r4=bog.store.code_reindex({})
  local left=bog.store.code_search('vanishingmarker',9)
  check(#left==1 and left[1].path=='src/arrived.c','a reindex leaves the one that is still there ('..#left..')')
  check(r4.forgotten==4,'and says how many it forgot ('..tostring(r4.forgotten)..')')
  check(#bog.db:query("SELECT fts_id FROM code_files WHERE path LIKE 'src/%' AND fts_id NOT IN (SELECT rowid FROM code_index)")==0
    and bog.store.code_index_count()==6,'with nothing left over in either table')
  for _,p in ipairs{'src/arrived.c','src/grown.c','src/binary.c'}do assert(uv.fs_unlink(p))end
  local said=bog.tools.registry.code_index.run({})
  check(said:find('1 forgotten',1,true),'the tool says so too: '..said)
  check(bog.store.code_index_count()==5,'the fixture is as it was')
  local out=bog.tools.run('code_search',{query='whisper voice',limit=5})
  check(type(out)=='string' and out:find('src/lvoice.c',1,true),'tool returns the native fixture result')
  check(out:find('native bm25',1,true),'tool labels the native backend')
  check(bog.tools.run('code_search',{}):find('^Tool error: %[validation_error%]'),'tool requires a query')
  -- a second checkout sharing the data directory (BTEST-46): same relative
  -- paths, its own index, and neither answers for the other
  assert(sys.mkdir_p(fixture2..'/src'))
  write(fixture2..'/src/lvoice.c','secondcheckout marker\n')
  assert(uv.chdir(fixture2))
  check(bog.store.code_index_count()==0,'a checkout never indexed counts no files')
  local two=bog.tools.run('code_search',{query='secondcheckout marker',limit=5})
  check(two:find('native bm25',1,true)and two:find('src/lvoice.c',1,true),'the first search in it builds its index: '..two)
  check(#bog.store.code_search('whisper transcription voice',8)==0,'and holds nothing of the first checkout')
  assert(uv.chdir(fixture))
  local back=bog.store.code_search('whisper transcription voice',8)
  check(back[1]and back[1].path=='src/lvoice.c','the first checkout keeps its own copy of the shared path')
  check(#bog.store.code_search('secondcheckout',8)==0,'and holds nothing of the second')
  bog.store.code_reindex({rebuild=true})
  assert(uv.chdir(fixture2))
  check(bog.store.code_index_count()==1,'rebuilding one checkout leaves the other')
  assert(uv.chdir(fixture))
  sys.rmtree(fixture2)
  bog.store.code_reindex({})
  check(#bog.db:query("SELECT DISTINCT root FROM code_files")==1,'a removed checkout is dropped from the index')
  -- in a repository git's list decides: a file it ignores now goes too
  local proc=require('proc')
  assert(sys.mkdir_p(fixture2));assert(uv.chdir(fixture2))
  local done
  local step=coroutine.create(function()
    assert(proc.run('git init -q .',30).code==0)
    write('kept.txt','repomarker kept\n');write('notes.txt','repomarker private\n')
    bog.store.code_reindex({})
    check(#bog.store.code_search('repomarker',9)==2,'both files of a repository are indexed')
    write('.gitignore','notes.txt\n')
    bog.store.code_reindex({})
    local now=bog.store.code_search('repomarker',9)
    check(#now==1 and now[1].path=='kept.txt','one that is ignored now is forgotten ('..#now..')')
    -- the list could not be had: what is there stays, what is not goes
    local run=proc.run;proc.run=function()return {code=124,out=''}end
    assert(sys.mkdir_p('build'));write('build/made.txt','repomarker made\n')
    proc.run=run;bog.store.code_reindex({});proc.run=function()return {code=124,out=''}end
    assert(uv.fs_unlink('kept.txt'));assert(uv.fs_unlink('notes.txt'))
    bog.store.code_reindex({});proc.run=run
    now=bog.store.code_search('repomarker',9)
    check(#now==1 and now[1].path=='build/made.txt','without the list only what is gone is forgotten')
    done=true
  end)
  bog.sched=bog.sched or require('sched')
  bog.sched.add('codesearch',step)
  local t0=os.time()
  while coroutine.status(step)~='dead'and os.time()-t0<60 do bog.sched.resume_ready();uv.run('nowait');uv.sleep(1)end
  check(done,'the repository steps ran to their end')
  check(bog.db:query("SELECT COUNT(*) AS n FROM code_files WHERE root=?",{uv.cwd()})[1].n>=1,'in their own checkout')
  assert(uv.chdir(fixture))
  check(type(bog.tools.registry.code_search.fallback_chain)=='table','tool chain remains introspectable')
end,debug.traceback)
assert(uv.chdir(original))
sys.rmtree(fixture);sys.rmtree(fixture2)
if not ok then error(err,0) end
if fails==0 then io.write('ok  codesearch: all assertions passed\n')
else io.write(string.format('FAILED: %d assertion(s)\n',fails));os.exit(1) end
