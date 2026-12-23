-- Agent command wrappers; provider activity still requires native hooks.
-- install: the ephemeral set a Studio writes per launch and removes on exit.
-- setup/remove: the same set kept in a directory of the user's choosing, for
-- shells Studio did not start (`boggart ctl hooks setup`, BMUX-47).
local uv=require 'uv'
local M={};local Set={};Set.__index=Set
local Persist=setmetatable({},{__index=Set});Persist.__index=Persist
-- Every wrapper carries this text in its first lines. Discovery skips such
-- files, so a wrapper set never resolves an agent to another wrapper (a
-- persistent set on PATH under a Studio's ephemeral one, or a rerun of setup).
local MARK='BMUX command wrapper'
local profiles={
  {command='codex',provider='codex',name='Codex',utilities={'help','completion','login','logout','mcp','mcp-server','debug','features',
    'agents','plugin','app-server','remote-control','app','update','doctor','sandbox','apply','a','queue','archive','delete','migrate-rollouts','unarchive','cloud','exec-server'}},
  {command='claude',provider='claude',name='Claude Code',utilities={'-v','doctor','install','update','upgrade','mcp','plugin','plugins','auth',
    'agents','auto-mode','gateway','import','logs','purge','respawn','rm','setup-token','stop','kill'}},
  {command='opencode',provider='opencode',name='OpenCode',utilities={'-v','auth','upgrade','uninstall','completion','debug','models','mcp'}},
  {command='gemini',provider='gemini',name='Gemini CLI',utilities={'-v','extensions','mcp'}},
  {command='boggart',provider='boggart',name='Boggart',utilities={'ctl','init','doctor','models','tracker','story','serve','--eval','--reset'}},
}
local function quote(s)return "'"..s:gsub("'","'\\''").."'"end
local function executable(path)
  local info=uv.fs_stat(path)
  return info and info.type=='file' and uv.fs_access(path,'X') and path or nil
end
local function absolute(path,cwd)return path:sub(1,1)=='/' and path or cwd..'/'..path end
-- Linux hands a freed inode number straight to the next file, so a file the
-- user put where a deleted wrapper was can carry the wrapper's own number. The
-- write time tells them apart; a directory's moves with its contents.
local function same(a,b)
  return a and b and a.dev==b.dev and a.ino==b.ino and a.type==b.type
    and (a.type=='directory' or a.size==b.size and a.mtime.sec==b.mtime.sec and a.mtime.nsec==b.mtime.nsec) or false
end
local function head(path,n)
  local fd=uv.fs_open(path,'r',0);if not fd then return nil end
  local data=uv.fs_read(fd,n,0);uv.fs_close(fd);return data
end
local function wrapper(path)local data=head(path,256);return data~=nil and data:find(MARK,1,true)~=nil end
local function find(search,command)
  for _,dir in ipairs(search)do
    local path=executable(dir..'/'..command)
    if path and not wrapper(path)then return path end
  end
end
function Set:cleanup()
  for _,entry in ipairs(self.files)do
    if same(uv.fs_lstat(entry.path),entry.identity)then uv.fs_unlink(entry.path)end
  end
  self.files={}
  for i=#self.directories,1,-1 do local entry=self.directories[i]
    if same(uv.fs_lstat(entry.path),entry.identity)then uv.fs_rmdir(entry.path)end
  end
  self.directories={}
end
function Set:directory(path)
  local ok,why=uv.fs_mkdir(path,448);if not ok then return nil,why end
  self.directories[#self.directories+1]={path=path,identity=uv.fs_lstat(path)};return true
end
function Set:write(path,text,mode)
  local fd,why=uv.fs_open(path,'wx',mode or 384);if not fd then return nil,why end
  local entry={path=path,identity=uv.fs_fstat(fd)};self.files[#self.files+1]=entry
  local written,error=uv.fs_write(fd,text,-1);entry.identity=uv.fs_fstat(fd);uv.fs_close(fd)
  if written~=#text then return nil,error or 'incomplete wrapper write'end
  return true
end
function Set:arguments(provider,args)
  local out={}
  if provider=='claude' and self.claude_plugin then out[1]='--plugin-dir='..self.claude_plugin end
  for _,arg in ipairs(args or {})do out[#out+1]=arg end;return out
end
-- The wrapper text for one set. `persistent` scripts also exec the agent
-- directly outside a BMUX pane: a shell Studio did not start has no Fleet to
-- register with, and should not print a warning on every launch.
local function script(set,profile,target,cli,persistent)
  local patterns={quote('--help'),quote('-h'),quote('--version'),quote('-V')}
  for _,name in ipairs(profile.utilities)do patterns[#patterns+1]=quote(name)end
  local exec='exec '..quote(target)..' "$@"\n'
  local options='';for _,arg in ipairs(set:arguments(profile.provider))do options=options..' '..quote(arg)end
  return '#!/bin/sh\n# '..(persistent and 'Persistent ' or 'Temporary ')..MARK..'.\n'
    ..(persistent and '# Written by `boggart ctl hooks setup`; `boggart ctl hooks remove` deletes it.\n' or '')
    ..'if [ "${BOGGART_AGENT_HOOKS-}" = 0 ]; then '..exec..'fi\n'
    ..(persistent and 'if [ -z "${BOGGART_PANE_ID-}" ]; then '..exec..'fi\n' or '')
    ..'case "${1-}" in '..table.concat(patterns,'|')..') '..exec..';;\nesac\n'
    ..'exec '..quote(cli)..' ctl run --best-effort --provider '..quote(profile.provider)..' --name '..quote(profile.name)..' -- '..quote(target)..options..' "$@"\n'
end
-- PATH minus the directories a new set must not resolve through: the
-- inherited wrapper bin (`previous_bin`) and the set's own bin.
local function searchpath(opts,own)
  local cwd=opts.cwd or uv.cwd()
  local path=opts.path or '/usr/bin:/bin';if #path>60000 or path:find('\0',1,true)then return nil,'invalid wrapper PATH'end
  local skip={opts.previous_bin and uv.fs_stat(opts.previous_bin),own and uv.fs_stat(own)}
  local parts,search={},{}
  for part in (path..':'):gmatch('(.-):')do
    local dir=absolute(part=='' and '.' or part,cwd)
    local info=uv.fs_stat(dir)
    if not same(info,skip[1]) and not same(info,skip[2])then parts[#parts+1]=part;search[#search+1]=dir end
  end
  local cli
  if opts.executable:find('/',1,true)then cli=executable(absolute(opts.executable,cwd))
  else cli=find(search,opts.executable)end
  if not cli and opts.fallback then cli=executable(opts.fallback)end
  if not cli then return nil,'native boggart executable unavailable'end
  return parts,search,cli
end
local function populate(set,search,cli,persistent)
  -- Resolve first so the optional plugin exists before its command is written.
  for _,profile in ipairs(profiles)do
    set.commands[profile.command]=profile.command=='boggart' and cli or find(search,profile.command)
  end
  if set.commands.claude then
    local installed,error=require('providerhooks').install(set,cli)
    if not installed then return nil,error end
  end
  for _,profile in ipairs(profiles)do
    local target=set.commands[profile.command]
    if target then
      local written,error=set:write(set.bin..'/'..profile.command,script(set,profile,target,cli,persistent),448)
      if not written then return nil,error end
    end
  end
  return true
end
function M.install(opts)
  if opts.disabled or package.config:sub(1,1)=='\\' then return nil,'automatic wrappers disabled'end
  local info=uv.fs_lstat(opts.directory)
  if not info or info.type~='directory' or info.mode&63~=0 or info.uid~=uv.os_get_passwd().uid then return nil,'wrapper parent must be private and owned'end
  local parts,search,cli=searchpath(opts);if not parts then return nil,search end
  local set=setmetatable({bin=opts.directory..'/bin',root=opts.directory,files={},directories={},commands={}},Set)
  local created,why=set:directory(set.bin);if not created then return nil,why end
  local ok,error=populate(set,search,cli,false)
  if not ok then set:cleanup();return nil,error end
  set.path=set.bin..':'..table.concat(parts,':');return set
end

-- Persistent sets. Writes are idempotent: an unchanged file is left alone, a
-- changed one is replaced by rename, so a rerun of setup leaves byte-identical
-- files and a running shell never execs a half-written wrapper. A file at a
-- wrapper path that is not ours (no marker, not our plugin) is never replaced.
local PLUGIN_FILES={['claude-fleet/.claude-plugin/plugin.json']=true,['claude-fleet/hooks/hooks.json']=true}
local function owned_dir(path,create)
  local info=uv.fs_lstat(path)
  if not info and create then
    local ok,why=uv.fs_mkdir(path,448);if not ok then return nil,why end
    info=uv.fs_lstat(path)
  end
  if not info then return nil,path..': no such directory'end
  if info.type~='directory' or info.uid~=uv.os_get_passwd().uid or info.mode&18~=0 then
    return nil,path..': must be a directory you own that no one else can write'
  end
  return true
end
function Persist:directory(path)return owned_dir(path,true)end
function Persist:ours(path)
  local info=uv.fs_lstat(path);if not info then return true end
  if info.type~='file' then return false end
  local rel=path:sub(#self.root+2)
  return PLUGIN_FILES[rel] or wrapper(path) or false
end
function Persist:write(path,text,mode)
  mode=mode or 384
  local info=uv.fs_lstat(path)
  if info and not self:ours(path)then return nil,path..': exists and was not written by hooks setup; not replacing it'end
  self.files[#self.files+1]=path
  if info and info.mode&511==mode and info.size==#text and head(path,#text)==text then self.unchanged=self.unchanged+1;return true end
  local tmp=path..'.tmp'..uv.os_getpid()
  local fd,why=uv.fs_open(tmp,'wx',mode);if not fd then return nil,why end
  local written,error=uv.fs_write(fd,text,-1);uv.fs_close(fd)
  -- open() honours the umask; the wrapper modes are exact.
  if written==#text then written=uv.fs_chmod(tmp,mode) and written end
  if written~=#text or not uv.fs_rename(tmp,path)then uv.fs_unlink(tmp);return nil,error or 'incomplete wrapper write'end
  self.changed=self.changed+1;return true
end
local function persist_dir(directory,create)
  local root=directory:gsub('/+$','');if root==''then root='/'end
  local ok,why=owned_dir(root,create);if not ok then return nil,why end
  return root
end
-- setup{directory=, executable=, fallback=, path=, cwd=, previous_bin=}
-- -> set{bin, root, commands, files, changed, unchanged, path_line}
function M.setup(opts)
  if package.config:sub(1,1)=='\\' then return nil,'agent wrappers need a POSIX shell'end
  local root,why=persist_dir(opts.directory,true);if not root then return nil,why end
  local set=setmetatable({bin=root..'/bin',root=root,files={},commands={},changed=0,unchanged=0},Persist)
  local parts,search,cli=searchpath(opts,set.bin);if not parts then return nil,search end
  local created,error=set:directory(set.bin);if not created then return nil,error end
  local ok,err=populate(set,search,cli,true);if not ok then return nil,err end
  set.path_line='export PATH='..quote(set.bin)..':"$PATH"'
  return set
end
-- remove{directory=} -> {removed=n}: deletes only what setup writes (marked
-- wrappers, the plugin's two JSON files), then the directories it made if
-- they are empty. Anything else in them stays.
function M.remove(opts)
  if not uv.fs_lstat(opts.directory)then return {removed=0,root=opts.directory}end
  local root,why=persist_dir(opts.directory,false);if not root then return nil,why end
  local removed=0
  local bin=root..'/bin'
  for _,profile in ipairs(profiles)do
    local path=bin..'/'..profile.command;local info=uv.fs_lstat(path)
    if info and info.type=='file' and wrapper(path)then assert(uv.fs_unlink(path));removed=removed+1 end
  end
  for rel in pairs(PLUGIN_FILES)do
    local path=root..'/'..rel;local info=uv.fs_lstat(path)
    if info and info.type=='file' then assert(uv.fs_unlink(path));removed=removed+1 end
  end
  for _,dir in ipairs{root..'/claude-fleet/hooks',root..'/claude-fleet/.claude-plugin',root..'/claude-fleet',bin}do
    uv.fs_rmdir(dir) -- fails, harmlessly, when the user keeps other files there
  end
  return {removed=removed,root=root}
end

local USAGE='usage: boggart ctl hooks setup [--dir DIR]\n       boggart ctl hooks remove [--dir DIR]'
-- `boggart ctl hooks setup|remove [--dir DIR]` -> text, exit code. DIR
-- defaults to the boggart data directory; wrappers go to DIR/bin.
function M.cli(args,env)
  env=env or {}
  local verb=args[1];local dir=env.home
  local i=2
  while args[i]do
    if args[i]=='--dir' and args[i+1]then dir=args[i+1];i=i+2
    elseif args[i]=='--help' or args[i]=='-h' then return USAGE,0
    else return USAGE,2 end
  end
  if verb=='--help' or verb=='-h' or verb=='help' then return USAGE,0 end
  if not dir then return 'hooks: no directory (pass --dir DIR)',1 end
  if verb=='setup' then
    local set,why=M.setup{directory=dir,executable='boggart',fallback=env.exe,path=env.path,cwd=env.cwd,previous_bin=env.previous_bin}
    if not set then return 'hooks setup: '..tostring(why),1 end
    local names={};for _,p in ipairs(profiles)do if set.commands[p.command]then names[#names+1]=p.command end end
    return table.concat({
      string.format('wrappers in %s for: %s (%d written, %d unchanged)',set.bin,table.concat(names,', '),set.changed,set.unchanged),
      'No provider configuration was changed. Put the wrappers first on PATH, e.g. in your shell profile:',
      '  '..set.path_line,
      'Undo with: boggart ctl hooks remove'..(dir~=env.home and (' --dir '..quote(dir)) or ''),
    },'\n'),0
  elseif verb=='remove' then
    local r,why=M.remove{directory=dir}
    if not r then return 'hooks remove: '..tostring(why),1 end
    return string.format('removed %d file(s) from %s; take its bin directory off PATH',r.removed,r.root),0
  end
  return USAGE,2
end
return M
