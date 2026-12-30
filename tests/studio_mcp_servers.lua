-- BMUX-224, the Studio row: the Library's MCP section lists every server the
-- host knows with its state (not only connected ones) and switches one off
-- or on for this project, writing .boggart/project.json mcp.servers, which
-- turns in that project then honour (lua/thread.lua via disabled_for).
local ok,err=xpcall(function()
  local core=require 'core'; local LibraryView=require 'core.libraryview'; local json=require 'json'
  local uv=require 'uv'
  local root=assert(uv.fs_realpath(assert(uv.fs_mkdtemp(sys.tmpdir()..'/t15-mcprow-XXXXXX'))))
  assert(uv.fs_mkdir(root..'/.git',448))
  local old_cwd=system.absolute_path('.')
  system.chdir(root)
  local host=assert(bog and bog.mcphost,'the MCP host is loaded in Studio')
  local C=require 'mcpconfig'
  -- a configured server that is down, and a runtime one that is connected
  local saved_status,saved_tools=host.status,host.tools
  host.status={mock={name='mock',source='user',state='down',reason='connect timed out',where='runs: mock-server --stdio'}}
  host.tools={rt={'mcp__rt__ping'}}
  local view=LibraryView();core.root_view:get_active_node():add_view(view);core.set_active_view(view)
  local function frame() core.redraw=true; core.frame_start=system.get_time(); core.step() end
  view:set_section('mcp');view.last_refresh=0;view:refresh();frame()
  local rows={};for _,e in ipairs(view:list())do rows[e.key]=e end
  assert(rows.mock and rows.mock.state=='down' and rows.mock.reason=='connect timed out','a down server is listed with its state')
  assert(rows.rt and rows.rt.state=='connected' and #rows.rt.tools==1,'a connected one with its tools')
  assert(not rows.mock.off and rows.mock.root==root,'on in this project at first')
  -- in this small window the button can be below the fold: scroll to it
  local function hit(id)
    view.scroll.y,view.scroll.to.y=0,0;frame()
    for _=1,20 do
      for _,h in ipairs(view.hits)do if h.item and h.item.id==id then return h end end
      view.scroll.to.y=view.scroll.to.y+40;view.scroll.y=view.scroll.to.y;frame()
    end
  end
  view:select('mock');frame()
  local h=assert(hit('mcp-toggle'),'the detail offers Disable in this project')
  h.item.action();frame()
  local doc=json.decode(assert(io.open(root..'/.boggart/project.json')):read('a'))
  assert(doc.mcp.servers.mock.enabled==false,'project.json switches it off')
  assert(C.disabled_for(root).mock==true,'turns in this project see it off')
  rows={};for _,e in ipairs(view:list())do rows[e.key]=e end
  assert(rows.mock.off,'the row says off here');view:select('mock');frame()
  -- other keys survive; switching on removes the entry again
  local f=assert(io.open(root..'/.boggart/project.json','w'));f:write('{"perm_mode":"smart","mcp":{"servers":{"mock":{"enabled":false},"other":{"enabled":false}}}}');f:close()
  view.last_refresh=0;view:refresh();view:select('mock');frame()
  assert(hit('mcp-toggle'),'Enable in this project');hit('mcp-toggle').item.action();frame()
  doc=json.decode(assert(io.open(root..'/.boggart/project.json')):read('a'))
  assert(doc.perm_mode=='smart' and doc.mcp.servers.mock==nil and doc.mcp.servers.other.enabled==false,'only that entry changed: '..json.encode(doc))
  assert(not C.disabled_for(root).mock and C.disabled_for(root).other,'mock on again, other still off')
  rows={};for _,e in ipairs(view:list())do rows[e.key]=e end
  assert(rows.other and rows.other.off and rows.other.state=='not loaded','a server off here that this process never loaded is listed')
  -- a file this codec would damage is refused, not rewritten
  f=assert(io.open(root..'/.boggart/project.json','w'));f:write('{"commands":[],"mcp":{"servers":{}}}');f:close()
  view.last_refresh=0;view:refresh();view:select('mock');frame();hit('mcp-toggle').item.action()
  assert(view.notice and view.notice.bad and view.notice.text:find('empty list',1,true),'an empty list is refused')
  assert(assert(io.open(root..'/.boggart/project.json')):read('a')=='{"commands":[],"mcp":{"servers":{}}}','and the file is untouched')
  host.status,host.tools=saved_status,saved_tools
  system.chdir(old_cwd)
  os.execute("rm -rf '"..root.."'")
  print('Studio MCP row: every server with its state, switched off and on per project in project.json')
end,debug.traceback)
if not ok then io.stderr:write(tostring(err),'\n'); rawset(_G,'STUDIO_BOOT_FAILED',true) end
require('core').quit(true)
