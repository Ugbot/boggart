-- BSTUD-96: "/" finds in the Studio review view. A query names a file or
-- some text; every hunk whose path or text (now, or what it replaced) holds it
-- is a match, Enter selects the first, n / N step across files (wrapping) and
-- scroll the hunk into view, Enter again opens it in its buffer.
local ok,err=xpcall(function()
  local core=require 'core'; local marks=require 'core.marks'
  local ReviewView=require 'core.reviewview'
  local dir=(os.getenv('HOME') or '.')..'/review_find'
  pcall(sys.mkdir_p, dir)
  local function lines(n,tag) local t={} for i=1,n do t[i]=tag..' line '..i end return t end
  local function edit(name,old,new)
    local path=system.absolute_path(dir)..'/'..name
    local f=assert(io.open(path,'wb')); f:write(table.concat(new,'\n')..'\n'); f:close()
    marks.from_edit(path,table.concat(old,'\n')..'\n',table.concat(new,'\n')..'\n',{path=path})
    return path
  end
  -- alpha.txt: two hunks; beta.txt (later in the list): one hunk holding the
  -- needle, and one whose OLD text held a removed needle
  local a0=lines(40,'alpha'); local a1=lines(40,'alpha'); a1[3]='alpha changed'; a1[30]='alpha changed again'
  local alpha=edit('alpha.txt',a0,a1)
  local b0=lines(40,'beta'); local b1=lines(40,'beta')
  b0[10]='the old Platypus said hi'; b1[10]='a new line'
  b1[35]='here is the Platypus'
  local beta=edit('beta.txt',b0,b1)

  local view=ReviewView();core.root_view:get_active_node():add_view(view);core.set_active_view(view)
  local function frame() core.redraw=true; core.frame_start=system.get_time(); core.step() end
  frame()
  assert(#view.files==2 and view.total_hunks==4,'two files, four hunks: '..view.total_hunks)

  -- a key as the window system sends it, with its text when it has some
  local function key(name,text)
    system._test_event{type='keypressed',key=name}
    if text then system._test_event{type='textinput',text=text} end
    system._test_event{type='keyreleased',key=name}
    frame()
  end
  local function typed(s) for c in s:gmatch('.') do key(c==' ' and 'Space' or c:upper(),c) end end
  local function sel_path() return view.selected and view.selected:match('(/.*)$') end

  -- text: the needle only lives in beta.txt (one now, one replaced)
  typed('/'); assert(view.find and view.find.editing,'/ opens the find field')
  typed('platypus'); frame()
  local ms=view:find_matches()
  assert(#ms==2,'two hunks match, got '..#ms)
  assert(ms[1].path==beta and ms[2].path==beta,'both in the later file')
  key('Return'); frame()
  assert(not view.find.editing and view.find.i==1,'enter takes the query, first match selected')
  assert(view.selected==ms[1].group..beta,'selected the hunk in beta.txt')
  typed('n'); frame()
  assert(view.find.i==2 and view.selected==ms[2].group..beta,'n: next match')
  typed('n'); frame()
  assert(view.find.i==1,'n wraps')
  typed('N'); frame()
  assert(view.find.i==2,'N: previous, wrapping back')

  -- a file name: every hunk in that file, across the list
  key('Escape'); assert(view.find==nil,'escape drops the search')
  typed('/alpha.txt'); key('Return'); frame()
  ms=view:find_matches()
  assert(#ms==2 and ms[1].path==alpha and ms[2].path==alpha,'the file name matches its two hunks')
  assert(sel_path()==alpha,'first alpha hunk selected')
  typed('/'); typed('changed again'); key('Return'); frame()
  ms=view:find_matches()
  assert(#ms==1 and ms[1].line==30,'text in the second alpha hunk')
  -- backspace edits; no match selects nothing
  typed('/zzz'); frame()
  assert(#view:find_matches()==0 and view.selected==nil,'no matches')
  key('Backspace'); assert(view.find.query=='zz','backspace')
  key('Escape')

  -- g, j, k and space are text in the field, though they are keys of the shell
  -- outside one
  typed('/a jgk b'); assert(view.find and view.find.query=='a jgk b','every letter is text')
  key('Up'); key('Left'); assert(view.find.query=='a jgk b' and view.find.editing,'an arrow is not')
  key('Escape'); assert(view.find==nil)

  -- Enter on a selected hunk opens it in its buffer at the hunk's line
  typed('/platypus'); key('Return'); typed('n'); frame()
  local line=view:find_matches()[2].line
  key('Return')
  local dv=core.active_view
  assert(dv.doc and system.absolute_path(dv.doc.filename)==beta,'beta.txt is open')
  assert(dv.doc:get_selection()==line,'caret on the hunk: '..tostring(dv.doc:get_selection())..' vs '..line)

  print('Studio review find: / by text and file name, n/N across files, old text, open on Enter pass')
end,debug.traceback)
if not ok then io.stderr:write(tostring(err),'\n'); rawset(_G,'STUDIO_BOOT_FAILED',true) end
require('core').quit(true)
