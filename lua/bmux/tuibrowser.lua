-- Browser panes in the native cTUI (BMUX-49): which bmux.browserpane shows
-- which layout view, their transport to the serve's /browser routes, and
-- opening one. The pane itself is lua/bmux/browserpane.lua.
local Pane=require 'bmux.browserpane';local Address=require 'bmux.browseraddress'
local Native=require 'terminal.client'
local M={};local UI={};UI.__index=UI
-- A page load waits up to 30 s on the server, after a browser that may have to
-- start first: the longest wait the transport allows.
local TIMEOUT_MS=60000

function M.new(app)return setmetatable({app=app,panes={},opening={}},UI)end

function UI:_send(session,action,args,callback)
  if not self.client then
    self.client=Native.new{socket=self.app.opts.socket,token=self.app.opts.token,timeout_ms=TIMEOUT_MS}
  end
  self.client:request('POST','/browser/'..session..'/'..action,args,function(why,value)
    if self.closed then return end
    if why then
      local r=type(why.response)=='table'and why.response or {}
      why={message=type(r.error)=='string'and r.error or why.message,code=type(r.code)=='string'and r.code or nil}
    end
    callback(why,value)
  end)
end
-- Panes follow the layout's views, not what is on screen: a hidden tab keeps
-- its place in the page.
function UI:sync(leaves,refs)
  for id,pane in pairs(self.panes)do if not refs[id]then pane:close();self.panes[id]=nil end end
  for _,p in ipairs(leaves)do
    local v=p.view
    if v and v.kind=='browser'and not self.panes[v.id]then
      local pane=Pane.new{session=v.session,url=v.url,changed=function()self.app.dirty=true end,
        send=function(action,args,callback)self:_send(v.session,action,args,callback)end}
      self.panes[v.id]=pane
      -- the person who opened it asked for the page; anyone else only looks
      local url=self.opening[v.session];self.opening[v.session]=nil
      if url then pane:go(url)else pane:load()end
    end
  end
end
function UI:of(view)return view and self.panes[view.id]end

-- "web-1" and on: a name to read in `ctl browser list` and give an agent,
-- not one already on a pane here.
local function fresh(refs)
  local used={};for _,v in pairs(refs or {})do if v.session then used[v.session]=true end end
  local n=1;while used['web-'..n]do n=n+1 end
  return 'web-'..n
end
function UI:open(text)
  local app=self.app
  local session,url=text:match('^%s*@(.-)%s*$'),nil
  if session then
    if not Address.session(session)then app.message='Not a session name: '..text;return end
  else
    local why;url,why=Address.parse(text)
    if not url then app.message=why;return end
  end
  local scene=app.scene
  if not scene or not scene.surface then
    app:command('workspace_create',{title='Workspace'},function(why)
      if not why then app:arrange(app.width or 80,app.height or 24);self:open(text)end
    end);return
  end
  session=session or fresh(app.client.refs)
  self.opening[session]=url
  local empty=#(scene.focused.views or {})==0
  app:command(empty and 'view_add'or 'pane_split',app:where{pane_id=scene.focused.remote_id,
    direction=not empty and 'right'or nil,view={kind='browser',session=session,url=url,title='Web '..session}},
    function(why)if why then self.opening[session]=nil end end)
end
-- Ends the browser itself, unlike closing its tab.
function UI:stop(view,done)self:_send(view.session,'close',nil,done)end

function UI:close()
  if self.closed then return end;self.closed=true
  for _,pane in pairs(self.panes)do pane:close()end;self.panes={}
  if self.client then self.client:close()end
end
return M
