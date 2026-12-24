-- Native terminal pane: C owns PTY bytes, parsing, grids and scrollback.
-- Lua owns layout, input policy and presentation of visible/damaged rows.
local core=require 'core'
local common=require 'core.common'
local style=require 'core.style'
local keymap=require 'core.keymap'
local command=require 'core.command'
local View=require 'core.view'
local terminal=require 'terminal'
local Input=require 'core.terminalinput'
local Selection=require 'core.terminalselection'
local config=require 'core.config'
local Clipboard=require 'terminal.clipboard'
local ViewSignals=require 'terminal.viewsignals'
local Attention=require 'core.attention'
local pane_serial=0
local TerminalView=View:extend()
local PALETTE={
  [0]={common.color '#3f3f46'},[8]={common.color '#6b6b72'},
  [1]={common.color '#F77483'},[9]={common.color '#ff8f9c'},
  [2]={common.color '#7FB77E'},[10]={common.color '#96d194'},
  [3]={common.color '#FFA94D'},[11]={common.color '#ffc06b'},
  [4]={common.color '#93DDFA'},[12]={common.color '#b0e6ff'},
  [5]={common.color '#E58AC9'},[13]={common.color '#f0a8de'},
  [6]={common.color '#f7c95c'},[14]={common.color '#ffe08a'},
  [7]={common.color '#e1e1e6'},[15]={common.color '#ffffff'},
}
-- Imported colors (BMUX-54, core/ghosttyimport.lua). Any one left nil falls
-- back to the editor style, so a partial theme still reads as one theme.
local COLORS={}
local DEFAULT_PALETTE={}; for i=0,15 do DEFAULT_PALETTE[i]=PALETTE[i] end
local cube={0,95,135,175,215,255}
local function modifier_key(event)
  local key=event and event.key
  if type(key)~='string'then return false end
  return keymap.is_modkey(key:lower():gsub('_',' '))
end
local function copy_event(event)
  local copy={};for key,value in pairs(event or {})do copy[key]=value end;return copy
end
local function color(value,bold)
  if not value or value==0 then return nil end
  if (value&terminal.COLOR_RGB)~=0 then return {(value>>16)&255,(value>>8)&255,value&255,255} end
  local index=value&255
  if index<16 then return PALETTE[bold and index<8 and index+8 or index] end
  if index>=232 then local level=8+(index-232)*10; return {level,level,level,255} end
  local n=index-16; return {cube[math.floor(n/36)+1],cube[math.floor(n/6)%6+1],cube[n%6+1],255}
end
function TerminalView:new(opts)
  TerminalView.super.new(self); opts=opts or {}; self.raw_keys=true; self.scrollable=true
  self.font=style.code_font; self.cw=self.font:get_width('M'); self.lh=self.font:get_height()
  self.cols,self.rows,self.history_rows=opts.cols or 80,opts.rows or 24,0
  self.last_size={x=0,y=0}; self.revision=-1
  self.mouse_buttons={}; self.custom_title=opts.title
  local cmd=opts.cmd or os.getenv('SHELL') or '/bin/sh'; self.title=opts.title or cmd:match('([^/]+)$') or 'terminal'
  self.owns_terminal=opts.terminal==nil; self.terminal=opts.terminal
  -- OSC 52 (BMUX-319): config.terminal_clipboard, off|write|read-write.
  -- An attached pane's reads stay denied on the server; writes reach here.
  self.clipboard=Clipboard.policy(config.terminal_clipboard)
  pane_serial=pane_serial+1; self.pane_id='studio-'..pane_serial
  if opts.attachment then
    assert(not opts.terminal,'choose a local terminal or remote attachment')
    self.remote=require('core.terminalremote').new(opts.attachment,function()
      if self.remote and self.input then
        local controlling=self.remote:can_control()
        if controlling~=self.controlling then
          self.controlling=controlling
          self.input.pending=nil;self.input.held={};self.input.composing=false
          self.mouse_buttons={}
          if controlling then
            if core.active_view==self then self:on_focus_gained()else self:on_window_focus(false)end
          end
        end
      end
      core.redraw=true
    end)
    self.terminal=self.remote;self.remote_header=require('core.terminalremoteheader').new(self.remote)
  end
  if not self.terminal then
    local env=opts.bmux_context and require('core.manualagents').attach(self,opts.cwd,opts.fleet_agent) or opts.env
    local t,err=terminal.open{cmd=cmd,args=opts.args,cwd=opts.cwd,env=env,control=opts.control,cols=self.cols,rows=self.rows,history=opts.history or 2000}
    self.terminal=t; if not t then self.dead=true; self.spawn_error=err end
    if t then pcall(t.clipboard_policy,t,self.clipboard.read,self.clipboard.write)end
    if not t and self.manual_pane then require('core.manualagents').revoke(self)end
  end
  self.send_override=opts.send
  if self.terminal then
    self.render_theme={foreground=COLORS.foreground or style.text,background=COLORS.background or style.background,palette=PALETTE,
      ligatures=config.terminal_ligatures==true}
    self.render_source=self.remote and self.remote.native_image or self.terminal
    self.render_context=renderer.new_terminal(self.font,self.render_source,self.render_theme)
    self.input=Input.new(self.terminal,function(bytes) return self:send(bytes) end,system.get_clipboard,
      self.remote and function(kind,value)
        local accepted=self.remote:event(kind,value)
        if accepted and (kind=='key' or kind=='paste')then self:scroll_to_bottom()end
        return accepted
      end)
    self:report_cell_size();self:report_theme()
    self.terminal:focus(false); self:sync(true)
  end
end
function TerminalView:get_name() return self.title..(self.dead and ' [exited]' or '') end
-- The tab is highlighted while the pane has unread bells or notifications.
function TerminalView:needs_attention() return Attention.unread(self) end
function TerminalView:is_text_input() return not self.dead and (not self.remote or self.remote:can_control()) end
function TerminalView:try_close(close)
  if self.manual_pane then require('core.manualagents').revoke(self)end
  if self.terminal and self.owns_terminal then self.terminal:close() end
  if self.render_context then getmetatable(self.render_context).__close(self.render_context)end
  self.terminal=nil; self.input=nil; self.render_context=nil; self.render_source=nil; self.selection=nil; self.image_cache=nil; self.animation_due=nil; close()
end
function TerminalView:send(bytes)
  if self.dead or not self.terminal or #bytes==0 or self.remote and not self.remote:can_control()then return false end
  if self.send_override then return self.send_override(bytes) end
  local n,err=self.terminal:write(bytes)
  if not n then self.spawn_error=err; core.redraw=true; return false end
  self:scroll_to_bottom(); return true
end
-- Cmd chords are bound in the keymap and reach their commands before this
-- view sees them (keymap.lua). Off macOS the same verbs use Ctrl+Shift, the
-- convention of Linux terminals, which a raw-key pane would otherwise send
-- to the shell; they are taken here first.
local CTRL_SHIFT={
  ['ctrl+shift+c']='terminal:copy',['ctrl+shift+f']='terminal:find',
  ['ctrl+shift+g']='terminal:find-previous',
  ['ctrl+shift+=']='terminal:zoom-in',['ctrl+shift+-']='terminal:zoom-out',['ctrl+shift+0']='terminal:zoom-reset',
}
function TerminalView:on_key_pressed(stroke,event)
  local verb=CTRL_SHIFT[stroke]
  if verb and command.perform(verb)then return true,true end
  if self.dead or not self.input then return false end
  -- typing into the shell makes an old selection stale; a bare modifier
  -- does not, or Shift for a shift-drag would drop what is being built
  if self.selection and not self.selecting and not modifier_key(event)and not keymap.is_modkey(stroke:match('[^+]*$'))then self.selection=nil;core.redraw=true end
  if self.remote then
    if stroke:find('ctrl+alt+',1,true)then
      self.pending_remote_modifiers=nil;return false,true
    end
    if not self.remote:can_control()then self.pending_remote_modifiers=nil;return true,true end
    if modifier_key(event)then
      self.pending_remote_modifiers=self.pending_remote_modifiers or {}
      self.pending_remote_modifiers[#self.pending_remote_modifiers+1]={stroke=stroke,event=copy_event(event)}
      return true,true
    end
    if self.pending_remote_modifiers then
      for _,pending in ipairs(self.pending_remote_modifiers)do self.input:key_pressed(pending.stroke,pending.event)end
      self.pending_remote_modifiers=nil
    end
  end
  return self.input:key_pressed(stroke,event)
end
function TerminalView:on_key_released(key,event)
  if not self.dead and self.input and self.remote and modifier_key(event)and self.pending_remote_modifiers then
    for _,pending in ipairs(self.pending_remote_modifiers)do self.input:key_pressed(pending.stroke,pending.event)end
    self.pending_remote_modifiers=nil
  end
  if not self.dead and self.input then self.input:key_released(event) end
end
function TerminalView:on_text_input(text)
  if not self.dead and self.input then
    if self.selection and not self.selecting then self.selection=nil;core.redraw=true end
    if self.remote and self.pending_remote_modifiers then
      for _,pending in ipairs(self.pending_remote_modifiers)do self.input:key_pressed(pending.stroke,pending.event)end
      self.pending_remote_modifiers=nil
    end
    self.input:text_input(text)
  end
end
function TerminalView:on_text_editing(text) if not self.dead and self.input then self.input:text_editing(text) end end
function TerminalView:flush_input() if not self.dead and self.input then self.input:flush() end end
function TerminalView:on_window_focus(focused) if self.input and not self.dead then self.input:focus(focused) end end
function TerminalView:on_focus_lost()
  self.pending_remote_modifiers=nil;self:on_window_focus(false)
end
function TerminalView:on_focus_gained()
  local focused=core.window_focused; if focused==nil then focused=system.window_has_focus() end
  self:on_window_focus(focused)
end
function TerminalView:resize_to_fit()
  -- New/hidden views have no layout yet. Keep the initial PTY geometry until
  -- they do: a transient 1x1 resize can put applications into a startup pager.
  if self.size.x<=0 or self:body_height()<=0 then return end
  self:report_cell_size()
  local cols=common.clamp(math.floor(self.size.x/self.cw),1,4096)
  local rows=common.clamp(math.floor(self:body_height()/self.lh),1,4096)
  if self.remote then self.remote:resize(cols,rows);return end
  if cols==self.cols and rows==self.rows then return end
  -- a new width reflows the grid, so a selection would cover other text; a
  -- new height only moves rows between screen and history, and lines are
  -- numbered from the oldest history row, so the selection still holds
  if cols~=self.cols then self.selection=nil;self.selecting=false end
  if self.terminal then self.terminal:resize(cols,rows) end
  self.cols,self.rows=cols,rows; self:sync(true)
end
-- The terminal sizes inline images in cells of this many pixels, and answers
-- XTWINOPS pixel queries with it (image tools size their output from those).
-- An attached pane's cells are the server's business.
function TerminalView:report_cell_size()
  local t=self.terminal
  if self.remote or not t or not t.cell_size then return end
  local w,h=math.max(1,math.floor(self.cw+0.5)),math.max(1,math.floor(self.lh+0.5))
  if w~=self.reported_cw or h~=self.reported_lh then
    self.reported_cw,self.reported_lh=w,h; pcall(t.cell_size,t,w,h)
  end
end
-- What a program is told when it asks for the terminal's colours (OSC 4, 10,
-- 11, 12): vim, delta and others pick a light or dark theme by the background.
-- An attached pane's program is answered by the server, which has no view.
function TerminalView:report_theme()
  local t=self.terminal
  if self.remote or not t or not t.theme then return end
  local fg,bg,cursor=COLORS.foreground or style.text,COLORS.background or style.background,COLORS.cursor or style.caret
  if fg==self.reported_fg and bg==self.reported_bg and cursor==self.reported_cursor and COLORS==self.reported_colors then return end
  self.reported_fg,self.reported_bg,self.reported_cursor,self.reported_colors=fg,bg,cursor,COLORS
  local function rgb(c)
    local function v(n)return common.clamp(math.floor(n+0.5),0,255)end
    return v(c[1])<<16|v(c[2])<<8|v(c[3])
  end
  local palette={};for i=0,15 do palette[i]=rgb(PALETTE[i])end
  t:theme{foreground=rgb(fg),background=rgb(bg),cursor=rgb(cursor),palette=palette}
end
function TerminalView:header_height()return self.remote_header and self.remote_header:height(self.size.x) or 0 end
function TerminalView:body_height()return math.max(0,self.size.y-self:header_height())end
function TerminalView:get_scrollable_size()
  if self.remote then return self:header_height()+self.history_rows*self.lh+math.max(self.rows*self.lh,self:body_height())end
  return (self.history_rows+self.rows)*self.lh
end
function TerminalView:at_bottom() return self.scroll.to.y>=self:get_scrollable_size()-self.size.y-self.lh end
function TerminalView:scroll_to_bottom() self.scroll.to.y=math.max(0,self:get_scrollable_size()-self.size.y) end
function TerminalView:sync(force)
  if not self.terminal then return end
  local revision=self.terminal:process_revision(); if not force and revision and revision==self.revision then return end
  local was_bottom=not self.state or self:at_bottom(); local state=self.terminal:state()
  if not state then self.revision=revision;core.redraw=true;return end
  local cols,rows,history=self.terminal:geometry()
  local geometry_changed=cols~=self.cols or rows~=self.rows or history~=self.history_rows or (self.state and self.state.alternate~=state.alternate)
  -- a reflow (a remote pane's width changing) or a switch of screens moves
  -- every cell: a selection made on the old grid would cover other text
  if geometry_changed and self.selection and (cols~=self.cols or (self.state and self.state.alternate~=state.alternate))then
    self.selection=nil;self.selecting=false
  end
  self.cols,self.rows,self.history_rows=cols,rows,history; self.state=state; self.revision=revision
  local damaged=self.terminal:damage()
  self.terminal:ack_damage()
  local process=self.terminal:process_state()
  if process then self.dead=process.exited and process.eof; if process.error then self.spawn_error=process.error end end
  local events,dropped=self.terminal:events(); self.dropped_events=(self.dropped_events or 0)+dropped
  -- An attached pane's server already published its events on the bus.
  for _,event in ipairs(events)do Attention.signal(self,event)end
  ViewSignals.apply(self,self.terminal,events,{clipboard=self.clipboard,
    set_clipboard=system.set_clipboard,get_clipboard=system.get_clipboard,
    pane_id=not self.remote and self.owns_terminal and self.pane_id or nil})
  if force or geometry_changed or #damaged>0 or process then core.redraw=true end
  if was_bottom or (state.alternate and geometry_changed) then self:scroll_to_bottom() end
end
-- The pane the user last had focus in, for @terminal (lua/mention.lua). Weak,
-- so a closed pane is not kept alive by being remembered.
local focused=setmetatable({},{__mode='v'})
function TerminalView.last_focused() return focused[1] end
function TerminalView:update()
  TerminalView.super.update(self)
  if core.active_view==self then focused[1]=self end
  Attention.seen(self)
  local header=self:header_height()
  if self.size.x~=self.last_size.x or self.size.y~=self.last_size.y or header~=self.last_header_height then
    self.last_size.x,self.last_size.y=self.size.x,self.size.y
    self.last_header_height=header
    if self.cw>0 and self.lh>0 then self:resize_to_fit() end
  end
  self:sync(false)
end
local buttons={left=1,middle=2,right=3,x1=8,x2=9}
function TerminalView:report_mouse(action,button,x,y)
  if self.dead or not self.input or not self:at_bottom() then return false end
  if y<self.position.y+self:header_height()then return false end
  local pressed=false; for _,down in pairs(self.mouse_buttons) do if down then pressed=true end end
  return self.input:mouse{action=action,button=button or 0,x=math.floor(x-self.position.x),y=math.floor(y-self.position.y-self:header_height()),
    cell_width=math.max(1,math.floor(self.cw)),cell_height=math.max(1,math.floor(self.lh)),
    modifiers=(keymap.input_modifiers or 0)&7,any_button_pressed=pressed}
end
-- cell_at(x, y) -> line, col under a window point, clamped to the grid.
function TerminalView:cell_at(x,y)
  local ox,oy=self:get_content_offset(); oy=oy+self:header_height()
  local count=math.max(1,self.history_rows+self.rows)
  local line=common.clamp(math.floor((y-oy)/self.lh)+1,1,count)
  local col=common.clamp(math.floor((x-ox)/self.cw)+1,1,math.max(1,self.cols))
  return line,col
end
-- The mouse selects when the application has not asked for it, when the
-- view is scrolled into history (nothing is reported there), or when Shift
-- is held: the override every terminal offers to an app that grabs the mouse.
function TerminalView:wants_selection()
  if keymap.modkeys['shift'] or not self:at_bottom()then return true end
  local input=self.terminal and self.terminal.input_state and self.terminal:input_state()
  return not input or input.mouse_mode=='none'
end
function TerminalView:on_mouse_pressed(button,x,y,clicks)
  if self.remote_header and y<self.position.y+self:header_height()then
    self.remote_header:pressed(button,x,y);return true
  end
  if TerminalView.super.on_mouse_pressed(self,button,x,y,clicks) then return true end
  if button=='left' and self.state and not self.dead then
    local line,col=self:cell_at(x,y)
    -- Cmd-click opens a link even when the app owns the mouse, as Ghostty
    -- and iTerm do; a click on no link falls through to the usual handling.
    if keymap.modkeys['cmd'] and self:open_link_at(line,col)then return true end
    if self:wants_selection()then
      local mode=(clicks or 1)>=3 and 'line' or clicks==2 and 'word' or 'char'
      self.selection={anchor={line=line,col=col},head={line=line,col=col},mode=mode,
        rect=keymap.modkeys['alt'] and true or nil,moved=mode~='char'}
      self.selecting=true;core.redraw=true;return true
    end
  end
  if self.selection then self.selection=nil;core.redraw=true end
  local number=buttons[button]; if not number then return false end
  self.mouse_buttons[number]=true; return self:report_mouse('press',number,x,y)
end
function TerminalView:on_mouse_released(button,x,y)
  TerminalView.super.on_mouse_released(self,button,x,y)
  if self.selecting and button=='left' then
    self.selecting=false
    -- a plain click selects nothing; it only clears
    if self.selection and not self.selection.moved then self.selection=nil end
    core.redraw=true;return
  end
  local number=buttons[button]; if number then self.mouse_buttons[number]=nil; self:report_mouse('release',number,x,y) end
end
function TerminalView:on_mouse_moved(x,y,dx,dy)
  if self.remote_header then self.remote_header.mouse={x=x,y=y}end
  TerminalView.super.on_mouse_moved(self,x,y,dx,dy)
  if self.selecting and self.selection then
    -- dragging past the top or bottom edge scrolls the history with it
    local top=self.position.y+self:header_height()
    if y<top then self.scroll.to.y=math.max(0,self.scroll.to.y-self.lh)
    elseif y>self.position.y+self.size.y then
      self.scroll.to.y=math.min(math.max(0,self:get_scrollable_size()-self.size.y),self.scroll.to.y+self.lh)
    end
    local line,col=self:cell_at(x,y);local head=self.selection.head
    if line~=head.line or col~=head.col then head.line,head.col=line,col;self.selection.moved=true;core.redraw=true end
    return
  end
  if keymap.modkeys['cmd'] and self.state and y>=self.position.y+self:header_height()then
    local line,col=self:cell_at(x,y)
    self.cursor=self:link_at(line,col) and 'hand' or 'arrow'
  elseif self.cursor~='arrow' then self.cursor='arrow' end
  if not self.dragging_scrollbar then
    local number=0; for b,down in pairs(self.mouse_buttons) do if down then number=b; break end end
    self:report_mouse('motion',number,x,y)
  end
end
function TerminalView:on_mouse_wheel(amount,x,y,horizontal)
  x,y=x or self.position.x,y or self.position.y; local reported=false
  local reporting=self.terminal and self:at_bottom() and self.terminal:input_state().mouse_mode~='none'
  if not reporting then TerminalView.super.on_mouse_wheel(self,amount); return end
  self.wheel_y=(self.wheel_y or 0)+amount; self.wheel_x=(self.wheel_x or 0)+(horizontal or 0)
  local function ticks(value) return value>=0 and math.floor(value) or math.ceil(value) end
  local vertical,lateral=ticks(self.wheel_y),ticks(self.wheel_x)
  self.wheel_y,self.wheel_x=self.wheel_y-vertical,self.wheel_x-lateral
  for _=1,math.min(100,math.abs(vertical)) do reported=self:report_mouse('press',vertical>0 and 4 or 5,x,y) or reported end
  for _=1,math.min(100,math.abs(lateral)) do reported=self:report_mouse('press',lateral>0 and 7 or 6,x,y) or reported end
  if vertical==0 and lateral==0 then return end
  if not reported then TerminalView.super.on_mouse_wheel(self,amount) end
end
-- Jump between shell prompts (BMUX-27): the rows an OSC 133 prompt mark
-- starts, kept on the C grid (a local pane) or carried in the replicated row
-- (a remote pane: its attached tail). Steps from the last prompt jumped to
-- while the view has not moved since, else from the top visible line; the
-- prompt lands on the top line. Down past the newest prompt goes live.
-- One bounded C scan (local) or a walk of rows already held (remote): no I/O.
-- A remote pane older than its attached tail asks the server (GET
-- /terminals/:id/find?mark=prompt) as bmux does: that prompt's line and text
-- are shown in the status bar, since the view cannot scroll to rows it does
-- not hold; up and down then keep stepping on the server until down comes
-- back into the tail (its oldest prompt) and then to the live screen.
local function clean(s) return (tostring(s or ''):gsub('[%z\1-\31\127]',' ')):sub(1,200) end
function TerminalView:prompt_note(text)
  self.prompt_message=clean(text)
  if core.status_view and core.status_view.show_message then
    core.status_view:show_message('i',style.text,self.prompt_message)
  end
  core.redraw=true
end
function TerminalView:show_prompt(line)
  local max=math.max(0,self:get_scrollable_size()-self.size.y)
  self.scroll.to.y=math.max(0,math.min(max,(line-1)*self.lh))
  self.prompt_line,self.prompt_scroll,self.prompt_remote=line,self.scroll.to.y,nil
end
-- ask_prompt(from, direction, otherwise): the server's prompt before the tail
function TerminalView:ask_prompt(from,direction,otherwise)
  local t=self.terminal
  local token={};self.prompt_ask=token
  t:find_prompt(from,direction,function(why,result)
    if self.prompt_ask~=token then return end
    self.prompt_ask=nil;core.redraw=true
    local hit=not why and type(result)=='table' and type(result.matches)=='table' and result.matches[1]
    local snap=t.snapshot
    local first=snap and snap.scrollback and snap.scrollback.first or 1
    if hit and type(hit.line)=='number' and hit.line<first then
      self.prompt_line=nil;self.prompt_remote={line=hit.line}
      self.scroll.to.y=0;self.prompt_scroll=0
      self:prompt_note('Prompt at line '..math.tointeger(hit.line)..'/'..tostring(math.tointeger(result.total) or '?')
        ..' (before the attached tail): '..clean(hit.text))
    elseif why then self:prompt_note('Prompt search failed: '..clean(why.message or why.code))
    else otherwise() end
  end)
end
function TerminalView:jump_prompt(direction)
  local t=self.terminal
  if self.dead or not t or not t.prompts or not self.state then return false end
  if self.prompt_ask then return true end
  local lh=self.lh
  -- stepping on the server, past the tail, while the view has not moved
  local rp=self.prompt_remote
  if rp and self.prompt_scroll~=self.scroll.to.y then rp=nil;self.prompt_remote=nil end
  if rp and t.find_prompt then
    if direction==-1 then self:ask_prompt(rp.line,-1,function() self:prompt_note('No older prompt') end)
    else
      self:ask_prompt(rp.line,1,function()
        local ok,found=pcall(t.prompts,t,nil,1,1)
        local line=ok and type(found)=='table' and found.lines and found.lines[1]
        if line then self:show_prompt(line) else self.prompt_line,self.prompt_remote=nil,nil;self:scroll_to_bottom() end
      end)
    end
    return true
  end
  local from=self.prompt_line
  if not from or self.prompt_scroll~=self.scroll.to.y then from=math.floor(self.scroll.to.y/lh+0.5)+1 end
  local ok,found=pcall(t.prompts,t,from,direction,1)
  local line=ok and type(found)=='table' and found.lines and found.lines[1]
  if line then
    self:show_prompt(line)
  elseif direction==1 then
    self.prompt_line=nil;self:scroll_to_bottom()
  else
    -- older than the attached tail: the server's history (a remote pane)
    local snap=t.snapshot
    local first=snap and snap.scrollback and snap.scrollback.first or 1
    if t.find_prompt and first>1 then
      self:ask_prompt(first,-1,function() self:prompt_note('No older prompt') end)
      return true
    end
  end
  core.redraw=true
  return line~=nil
end
-- Links (BMUX-26): an OSC 8 hyperlink on the cell, else a URL written in
-- the text. Opened by the OS, never through a shell, and only for schemes a
-- browser or mail client owns (Selection.SCHEMES).
function TerminalView:link_at(line,col)
  if not self.terminal or not self.state then return nil end
  local ok,row=pcall(self.visible_row,self,line)
  if not ok or not row then return nil end
  return Selection.safe_url((Selection.url_at(row,col)))
end
function TerminalView.open_url(url)
  url=Selection.safe_url(url); if not url then return false end
  local plat=rawget(_G,'PLATFORM') or ''
  local opener=(plat=='macOS' or plat=='Mac OS X') and 'open' or plat~='Windows' and 'xdg-open'
  if not opener then core.log('Cannot open links on %s',plat);return false end
  -- system.exec tokenizes itself rather than running a shell; quoting keeps
  -- the URL one argument, and safe_url has already refused whitespace
  return (pcall(system.exec,opener..' "'..url:gsub('[\\"]','\\%0')..'"'))
end
function TerminalView:open_link_at(line,col)
  local url=self:link_at(line,col); if not url then return false end
  return TerminalView.open_url(url)
end
-- Selection (BMUX-26): drawn over the grid, copied as text.
function TerminalView:selected_text()
  if not self.selection or not self.terminal then return nil end
  local ok,text=pcall(Selection.text,self,self.selection)
  if not ok or text=='' then return nil end
  return text
end
function TerminalView:copy_selection()
  local text=self:selected_text(); if not text then return false end
  system.set_clipboard(text); return true
end
function TerminalView:draw_selection(ox,oy,first,last)
  local sel=self.selection; if not sel then return end
  local ok,l1,c1,l2,c2,rect=pcall(Selection.range,self,sel)
  if not ok then return end
  local base=COLORS.selection_background or style.selection
  local color={base[1],base[2],base[3],140}
  for line=math.max(first,l1),math.min(last,l2)do
    local a,b=Selection.span(l1,c1,l2,c2,rect,line,self.cols)
    if a then renderer.draw_rect(ox+(a-1)*self.cw,oy+(line-1)*self.lh,(b-a+1)*self.cw,self.lh,color)end
  end
end
-- Search (BMUX-26): the whole retained history, newest first. A local pane
-- asks the C grid (one bounded scan); a remote pane walks the rows it holds.
-- The match becomes the selection, so Cmd-C copies it, and is scrolled into
-- view; the next search steps on from it.
function TerminalView:find_line(needle,from,direction)
  local t=self.terminal
  if t.find then
    local ok,found=pcall(t.find,t,needle,from,direction,1)
    local hit=ok and type(found)=='table' and found.matches and found.matches[1]
    return hit and hit.line
  end
  local total=self.history_rows+self.rows
  for line=from+direction,direction<0 and 1 or total,direction do
    local ok,row=pcall(self.visible_row,self,line)
    if ok and row and Selection.find_in_row(row,needle)then return line end
  end
end
function TerminalView:find(needle,direction)
  if self.dead or not self.terminal or not self.state then return false end
  needle=needle or (self.search and self.search.needle)
  if not needle or needle=='' or #needle>256 then return false end
  direction=direction or -1
  local total=self.history_rows+self.rows
  local search=self.search
  local from=search and search.needle:lower()==needle:lower() and self.selection==search.selection
    and search.line or (direction<0 and total+1 or 0)
  local line=self:find_line(needle,from,direction)
  local row=line and self:visible_row(line)
  local c1,c2
  if row then c1,c2=Selection.find_in_row(row,needle)end
  if not c1 then
    self:prompt_note((from>0 and from<=total and 'No more matches for ' or 'No matches for ')..clean(needle))
    -- keep the last match, so find-next/previous can still turn back
    self.search=search or {};self.search.needle=needle
    return false
  end
  self.selection={anchor={line=line,col=c1},head={line=line,col=c2},mode='char',moved=true}
  self.search={needle=needle,line=line,selection=self.selection}
  local top=(line-1)*self.lh;local body=self:body_height()
  if top<self.scroll.to.y or top+self.lh>self.scroll.to.y+body then
    local max=math.max(0,self:get_scrollable_size()-self.size.y)
    self.scroll.to.y=common.clamp(top-math.floor(body/2),0,max)
  end
  core.redraw=true
  return true
end
function TerminalView:open_find()
  local view=self
  core.command_view:enter('Find in terminal',function(text)
    core.set_active_view(view);view:find(text,-1)
  end,nil,nil,self.search and self.search.needle)
end
-- Font zoom (BMUX-26), per pane, in whole points over the configured code
-- face (a point is the smallest step that reliably changes the cell grid):
-- the face is reloaded at the new size, the renderer rebuilt against it and
-- the PTY resized to the cells that now fit. Zoom 0 is the shared face.
local ZOOM_MIN,ZOOM_MAX=-6,24
function TerminalView:load_font(zoom)
  if zoom==0 then return style.code_font end
  local ok,fonts=pcall(require,'core.fonts')
  local face=ok and fonts.DEFAULTS.code or {path=DATADIR..'/fonts/monospace.ttf',size=13.5}
  local opt={hinting='slight'}
  if ok then
    local got,settings=pcall(fonts.settings)
    if got and settings.code then face=settings.code;opt={hinting=face.hinting,antialiasing=face.antialiasing}end
  end
  local size=math.max(4,face.size+zoom)
  local loaded,font=pcall(renderer.font.load,face.path,size*SCALE,opt)
  return loaded and font or nil
end
function TerminalView:set_zoom(zoom)
  zoom=common.clamp(math.floor(zoom+0.5),ZOOM_MIN,ZOOM_MAX)
  if zoom==(self.zoom or 0)then return false end
  local font=self:load_font(zoom); if not font then return false end
  local bottom=self:at_bottom()
  self.zoom,self.font=zoom,font
  self.cw=math.max(1,math.floor(font:get_width('M')+0.5));self.lh=math.max(1,math.floor(font:get_height()+0.5))
  if self.render_context then
    getmetatable(self.render_context).__close(self.render_context)
    self.render_context=renderer.new_terminal(font,self.render_source,self.render_theme)
  end
  -- update() refits the grid on its next pass; a size of zero forces it
  self.last_size.x,self.last_size.y=0,0
  if bottom then self:scroll_to_bottom()end
  core.redraw=true
  return true
end
function TerminalView:resolve_colors(cell)
  local pen=cell.style; local bold=(pen.attrs&terminal.BOLD)~=0
  local fg=color(pen.fg,bold) or (bold and PALETTE[15] or COLORS.foreground or style.text); local bg=color(pen.bg,false)
  if (pen.attrs&terminal.INVERSE)~=0 then fg,bg=bg or COLORS.background or style.background,fg end
  if (pen.attrs&terminal.FAINT)~=0 then fg={math.floor(fg[1]/2),math.floor(fg[2]/2),math.floor(fg[3]/2),fg[4] or 255} end
  return fg,bg,color(pen.underline,false) or fg
end
-- The newest `max_lines` lines of the pane (scrollback included), trailing
-- blank lines dropped: what @terminal attaches.
function TerminalView:tail_text(max_lines)
  if not self.terminal then return nil end
  local total=self.history_rows+self.rows
  local first=math.max(1,total-(max_lines or 200)+1)
  local out={}
  for line=first,total do
    local ok,row=pcall(self.visible_row,self,line)
    local text=ok and row and Selection.line_string(row) or ''
    out[#out+1]=(text:gsub('%s+$',''))
  end
  while #out>0 and out[#out]=='' do out[#out]=nil end
  if #out==0 then return nil end
  return table.concat(out,'\n')
end
function TerminalView:visible_row(index)
  -- Inspection only; rendering captures and caches rows entirely in C.
  if index<=self.history_rows then return self.terminal:row(index,true) end
  return self.terminal:row(index-self.history_rows)
end
-- Inline images (kitty graphics, sixel, iTerm2; BMUX-330) are drawn over the
-- cells they were placed on, scaled from the cell size they were placed with
-- to the current one, so zoom keeps them in step with the text. Decoded
-- images are cached by serial, frame and version, which together change
-- whenever the pixels do; ones no longer drawn are let go. PNG/JPEG/GIF are
-- decoded at the drawn size, since draw_image uploads the whole image every
-- frame. An attached pane's images come over the attachment stream
-- (terminal.remote) through the same calls.
function TerminalView:image_texture(cache,seen,g,w,h)
  local key=g.serial..'#'..(g.frame or 1)..'.'..(g.version or 0)..'@'..w..'x'..h
  seen[key]=true
  local img=cache[key]
  if img==nil then
    local data=self.terminal:image_data(g.serial); local ok,decoded=false,nil
    if data and g.format=='rgba' then ok,decoded=pcall(renderer.image_from_rgba,data,g.width,g.height)
    elseif data then ok,decoded=pcall(renderer.image_from_bytes,data,w,h) end
    img=ok and decoded or false; cache[key]=img
  end
  return img
end
-- Kitty animations run on Studio's clock: each draw moves them to now, and
-- a thread wakes the loop when the next frame is due, so an idle window
-- still plays them without redrawing every turn.
function TerminalView:animate_images()
  local t=self.terminal
  if not t or not t.animate then return end
  local due=t:animate(math.floor(system.get_time()*1000))
  self.animation_due=due
  if due and not self.animation_thread then
    self.animation_thread=core.add_thread(function()
      while self.animation_due and self.terminal do
        local wait=self.animation_due/1000-system.get_time()
        if wait<=0 then core.redraw=true;wait=1/config.fps end
        coroutine.yield(wait)
      end
      self.animation_thread=nil
    end)
  end
end
function TerminalView:draw_images(ox,oy,first,last)
  local t=self.terminal
  if not t or not t.images then return end
  self:animate_images()
  local list=t:images()
  local runs=t.placeholders and t:placeholders(first-self.history_rows,last-self.history_rows) or {}
  if #list==0 and #runs==0 then self.image_cache=nil;return end
  local cache,seen=self.image_cache or {},{}
  for _,g in ipairs(list) do
    local w=math.max(1,math.floor(g.display_width*self.cw/math.max(1,g.cell_width)+0.5))
    local h=math.max(1,math.floor(g.display_height*self.lh/math.max(1,g.cell_height)+0.5))
    local line=self.history_rows+g.row
    if line<=last and line+math.ceil(h/self.lh)>first then
      local img=self:image_texture(cache,seen,g,w,h)
      if img then renderer.draw_image(img,ox+(g.col-1)*self.cw,oy+(line-1)*self.lh,w,h) end
    end
  end
  -- A placeholder run shows a slice of its virtual placement: the image is
  -- fitted into the placement's grid, keeping its aspect and centred, and
  -- clipped to the run's cells.
  local images={}
  for _,r in ipairs(runs) do
    local g=images[r.serial]
    if g==nil then g=t:image(r.serial) or false;images[r.serial]=g end
    if g then
      local gw,gh=r.grid_columns*self.cw,r.grid_rows*self.lh
      local scale=math.min(gw/math.max(1,g.width),gh/math.max(1,g.height))
      local w,h=math.max(1,math.floor(g.width*scale+0.5)),math.max(1,math.floor(g.height*scale+0.5))
      local img=self:image_texture(cache,seen,g,w,h)
      if img then
        local x=ox+(r.col-1)*self.cw;local y=oy+(self.history_rows+r.row-1)*self.lh
        core.push_clip_rect(x,y,r.columns*self.cw,self.lh)
        renderer.draw_image(img,x-(r.source_col-1)*self.cw+(gw-w)/2,y-(r.source_row-1)*self.lh+(gh-h)/2,w,h)
        core.pop_clip_rect()
      end
    end
  end
  for key in pairs(cache) do if not seen[key] then cache[key]=nil end end
  self.image_cache=cache
end
function TerminalView:draw()
  self:report_theme()
  local own=self.state and self.state.background_color
  self:draw_background(own and color(own) or COLORS.background or style.background); core.push_clip_rect(self.position.x,self.position.y,self.size.x,self.size.y)
  local header=self:header_height()
  if self.remote_header then self.remote_header:draw(self.position.x,self.position.y,self.size.x)end
  core.push_clip_rect(self.position.x,self.position.y+header,self.size.x,self:body_height())
  if self.terminal and self.state then
    local ox,oy=self:get_content_offset(); local count=self.history_rows+self.rows
    oy=oy+header
    local first=common.clamp(math.floor(self.scroll.y/self.lh)+1,1,count)
    local last=common.clamp(math.floor((self.scroll.y+self:body_height())/self.lh)+1,1,count)
    self.render_theme.foreground=COLORS.foreground or style.text
    self.render_theme.background=COLORS.background or style.background
    self.render_context:draw(ox,oy,self.cw,self.lh,first,last)
    self:draw_images(ox,oy,first,last)
    self:draw_selection(ox,oy,first,last)
    local state=self.state; local cursor=state and self.history_rows+state.row
    if state and (state.modes&terminal.CURSOR_VISIBLE)~=0 and not self.dead and cursor>=first and cursor<=last then
      local x=ox+(state.col-1)*self.cw; local y=oy+(cursor-1)*self.lh
      local base=state.cursor_color and color(state.cursor_color) or COLORS.cursor or style.caret
      local caret={base[1],base[2],base[3],core.active_view==self and 200 or 90}
      if state.cursor_style==3 or state.cursor_style==4 then renderer.draw_rect(x,y+self.lh-2,self.cw,2,caret)
      elseif state.cursor_style==5 or state.cursor_style==6 then renderer.draw_rect(x,y,2,self.lh,caret)
      else renderer.draw_rect(x,y,self.cw,self.lh,caret) end
    end
  end
  core.pop_clip_rect();core.pop_clip_rect(); self:draw_scrollbar()
  Attention.draw_ring(self)
  if self.spawn_error then common.draw_text(style.font,style.error,self.spawn_error,'left',self.position.x+style.padding.x,self.position.y+style.padding.y,self.size.x,self.font:get_height()) end
end
command.add(TerminalView,{
  ['terminal:previous-prompt']=function()core.active_view:jump_prompt(-1)end,
  ['terminal:next-prompt']=function()core.active_view:jump_prompt(1)end,
  ['terminal:find']=function()core.active_view:open_find()end,
  ['terminal:zoom-in']=function()local v=core.active_view;v:set_zoom((v.zoom or 0)+1)end,
  ['terminal:zoom-out']=function()local v=core.active_view;v:set_zoom((v.zoom or 0)-1)end,
  ['terminal:zoom-reset']=function()core.active_view:set_zoom(0)end,
})
-- Copy only claims the chord while there is something to copy, so Cmd-C
-- with no selection still reaches whatever else is bound to it.
command.add(function()
  local v=core.active_view;return v and v:is(TerminalView) and v.selection~=nil
end,{['terminal:copy']=function()core.active_view:copy_selection()end})
command.add(function()
  local v=core.active_view;return v and v:is(TerminalView) and v.search~=nil
end,{
  ['terminal:find-next']=function()core.active_view:find(nil,-1)end,
  ['terminal:find-previous']=function()core.active_view:find(nil,1)end,
})
-- cmd+ chords reach commands before the raw-key pane (keymap.lua), so these
-- never get typed into the shell.
keymap.add{['cmd+up']='terminal:previous-prompt',['cmd+down']='terminal:next-prompt',
  ['cmd+c']='terminal:copy',['cmd+f']='terminal:find',
  ['cmd+g']='terminal:find-next',['cmd+shift+g']='terminal:find-previous',
  ['cmd+=']='terminal:zoom-in',['cmd+shift+=']='terminal:zoom-in',
  ['cmd+-']='terminal:zoom-out',['cmd+0']='terminal:zoom-reset'}
-- colors: {foreground=,background=,cursor=,selection_background=,palette={[0..15]=}}
-- as RGBA tables. Panes read these every frame, so open ones change at once.
function TerminalView.set_colors(colors)
  COLORS=colors or {}
  for i=0,15 do PALETTE[i]=COLORS.palette and COLORS.palette[i] or DEFAULT_PALETTE[i] end
  core.redraw=true
end
return TerminalView
