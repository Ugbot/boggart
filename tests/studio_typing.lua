-- What is typed in a text field arrives there, in every view that has one. Keys
-- go in as the window system sends them (a press, then its text), because the
-- press can stop the text: shell/modal.lua takes g, j, k and space for itself
-- wherever a view does not say it is taking text, and a test that calls
-- on_text_input directly never sees that. The find fields of the chat and the
-- review are in studio_chat_find and studio_review_find.
local ok,err=xpcall(function()
  local core=require 'core'
  local home=core.root_view:get_active_node()
  local function frame() core.redraw=true; core.frame_start=system.get_time(); core.step() end
  local function key(name,text)
    system._test_event{type='keypressed',key=name}
    if text then system._test_event{type='textinput',text=text} end
    system._test_event{type='keyreleased',key=name}
    frame()
  end
  local TEXT='a jgk b'
  local function typed(s) for c in s:gmatch('.') do key(c==' ' and 'Space' or c:upper(),c) end end
  local function show(view) home:add_view(view); core.set_active_view(view); frame(); return view end
  assert(require('shell.modal').installed,'the shell takes keys here, as in the application')

  local settings=show(require('core.settingsview')())
  settings:edit(1); typed(TEXT)
  assert(settings.field.text==TEXT,'a settings field: '..settings.field.text)
  key('Escape')

  local library=show(require('core.libraryview')())
  typed(TEXT); assert(library.query==TEXT,'the library search: '..library.query)

  local picker=show(require('core.pickerview')('file',sys.cwd(),function() end))
  typed(TEXT); assert(picker.filter==TEXT,'the file filter: '..picker.filter)
  key('Escape')

  local welcome=show(require('core.welcomeview')())
  welcome:choose('api'); welcome:edit(1); welcome.field:set(''); typed(TEXT)
  assert(welcome.field and welcome.field.text==TEXT,'a setup field: '..tostring(welcome.field and welcome.field.text))

  local rail=core.studio.sidebar
  rail:focus_search(); typed(TEXT)
  assert(rail.search==TEXT,'the session search: '..rail.search)
  key('Escape')

  -- Outside a field those keys belong to the shell, which hands j and k to a
  -- view that moves by them.
  local story=show(require('core.storyview').View())
  story.refresh=function() end
  for i=1,500 do story.lines[i]='line '..i end
  key('J','j'); local down=story.scroll_y
  key('K','k')
  assert(down>0 and story.scroll_y==0,'j and k scroll the story: '..down..', '..story.scroll_y)

  local goals=show(require('core.goalsview')())
  goals.client=function() return true end
  goals.pane.goals={{id=1,status='open',title='one'},{id=2,status='open',title='two'}}
  key('J','j'); assert(goals.gindex==2,'j moves in the goals: '..tostring(goals.gindex))
  key('K','k'); assert(goals.gindex==1,'k moves back')

  print('Studio typing: settings, library, file picker, setup and session search take every letter; j/k move in story and goals')
end,debug.traceback)
if not ok then io.stderr:write(tostring(err),'\n'); rawset(_G,'STUDIO_BOOT_FAILED',true) end
require('core').quit(true)
