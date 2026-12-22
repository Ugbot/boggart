-- BMUX-54 in Studio: terminal:import-ghostty-config copies a Ghostty config's
-- colors onto open terminal panes at once, adds its keybinds in front of
-- (not instead of) the editor's, sets the code font size, stores all of it so
-- the next start applies it again, and logs every setting it did not take.
local ok,err=xpcall(function()
  local core=require 'core'; local terminal=require 'terminal'; local View=require 'core.terminalview'
  local keymap=require 'core.keymap'; local style=require 'core.style'
  local import=require 'core.ghosttyimport'
  local home=assert(os.getenv('HOME')); local dir=home..'/ghostty'
  assert(sys.mkdir_p(dir..'/themes'))
  local function write(path,text) local f=assert(io.open(path,'wb')); f:write(text); f:close() end
  write(dir..'/config',table.concat({
    'theme = Night','font-family = No Such Family','font-size = 17',
    'background = #102030','palette = 1=#ff0000','cursor-color = #00ff00',
    'keybind = super+c=copy_to_clipboard','keybind = super+shift+k=jump_to_prompt:1',
    'window-padding-x = 4',''},'\n'))
  write(dir..'/themes/Night','foreground = #e0e0e0\npalette = 2=#00aa00\n')

  local t <close> =terminal.new(20,4,10)
  local view=View{terminal=t,send=function() return true end}
  local node=core.root_view:get_active_node(); node:add_view(view); core.set_active_view(view)
  core.step()
  -- The suite's HOME outlives a run: start from what a fresh install has.
  View.set_colors(nil); local before=view:resolve_colors{style={fg=terminal.COLOR_INDEXED|1,bg=0,underline=0,attrs=0}}

  local lines=import.import{paths={dir..'/config'}}
  local text=table.concat(lines,'\n')
  assert(lines[1]:find('Imported Ghostty config',1,true),'a summary first: '..text)
  assert(text:find('font-family = No Such Family',1,true),'an unknown family is reported: '..text)
  assert(text:find('window-padding-x = 4: no boggart equivalent',1,true),'an unsupported key is reported: '..text)

  -- the open pane picks the colors up on its next frame
  core.step()
  local red=view:resolve_colors{style={fg=terminal.COLOR_INDEXED|1,bg=0,underline=0,attrs=0}}
  local green=view:resolve_colors{style={fg=terminal.COLOR_INDEXED|2,bg=0,underline=0,attrs=0}}
  local plain=view:resolve_colors{style={fg=0,bg=0,underline=0,attrs=0}}
  assert(red[1]==255 and red[2]==0 and red[3]==0 and before[1]~=255,'palette 1 from the config: '..table.concat(red,',')..' before '..table.concat(before,','))
  assert(green[2]==0xaa,'palette 2 from the theme')
  assert(plain[1]==0xe0,'the theme foreground')
  assert(view.render_theme.background[1]==0x10 and view.render_theme.background[3]==0x30,'the native renderer gets the background')

  -- keybinds go in front of what the stroke did before
  local cmdc=keymap.map['cmd+c']
  assert(cmdc[1]=='terminal:copy' and #cmdc>1,'Cmd-C copies in the terminal and still in the editor: '..table.concat(cmdc,','))
  assert(keymap.map['cmd+shift+k'][1]=='terminal:next-prompt','jump_to_prompt:1')
  local n=#cmdc; import.apply_stored(); assert(#keymap.map['cmd+c']==n,'applying again adds nothing twice')

  assert(require('core.fonts').settings().code.size==17,'the code font size')

  -- what is stored is what the next start applies
  View.set_colors(nil)
  local reset=view:resolve_colors{style={fg=terminal.COLOR_INDEXED|1,bg=0,underline=0,attrs=0}}
  assert(reset[1]==before[1] and reset[2]==before[2],'set_colors(nil) restores the defaults')
  import.apply_stored()
  red=view:resolve_colors{style={fg=terminal.COLOR_INDEXED|1,bg=0,underline=0,attrs=0}}
  assert(red[1]==255 and red[2]==0,'the stored colors come back')
  local none=import.import{paths={dir..'/absent'}}
  assert(none[1]:find('No Ghostty config found',1,true),'no config is said plainly')
  print('Studio Ghostty import: colors on open panes, keybinds in front, font size, stored for the next start, unsupported keys logged')
end,debug.traceback)
if not ok then io.stderr:write(tostring(err),'\n'); rawset(_G,'STUDIO_BOOT_FAILED',true) end
require('core').quit(true)
