-- BSTUD-83: the studio's control-plane commands hand over something a client
-- can actually use. service:copy-url copies the console link with the
-- listener's token in its fragment (a bare URL is refused by every
-- non-public route), service:copy-token copies the token alone, and
-- service:status says a token is set. Clipboard and log are captured, so the
-- test needs no real pasteboard.
local ok,err=xpcall(function()
  local core=require 'core'; local command=require 'core.command'
  local control=require 'control'
  local clip,logs={},{}
  local real_clip,real_log=system.set_clipboard,core.log
  system.set_clipboard=function(s) clip[#clip+1]=s end
  core.log=function(fmt,...) logs[#logs+1]=string.format(fmt,...); return real_log(fmt,...) end
  local function last_log() return logs[#logs] or '' end

  command.perform('service:copy-url')
  assert(#clip==0 and last_log():find('service is off',1,true),'copy-url with no service copies nothing')

  command.perform('service:start')
  assert(control.server,'service:start serves: '..last_log())
  local tok=control.client_token()
  assert(tok and #tok>=16,'a TCP listener gets a generated token')

  command.perform('service:copy-url')
  local copied=clip[#clip] or ''
  assert(copied:match('^http://127%.0%.0%.1:%d+/console/#token=.+$'),'copy-url copies the tokened console link: '..copied)
  assert(copied:sub(-#tok)==tok,'the link carries the live token')
  assert(not last_log():find(tok,1,true),'the log line never shows the token: '..last_log())

  command.perform('service:copy-token')
  assert(clip[#clip]==tok,'copy-token copies the token alone')

  command.perform('service:status')
  assert(last_log():find('[token set]',1,true),'status reports the token: '..last_log())

  command.perform('service:stop')
  assert(not control.server,'service:stop stops')
  system.set_clipboard,core.log=real_clip,real_log
  print('Studio service: copy-url carries the token, copy-token, status [token set] pass')
end,debug.traceback)
if not ok then io.stderr:write(tostring(err),'\n'); rawset(_G,'STUDIO_BOOT_FAILED',true) end
require('core').quit(true)
