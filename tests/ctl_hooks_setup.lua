-- `boggart ctl hooks setup|remove` (BMUX-47): the persistent agent wrapper set,
-- run through the real binary. Setup twice leaves byte-identical files, writes
-- nothing under the provider's own config, refuses to replace a file it did
-- not write, and remove takes back exactly what setup wrote.
if package.config:sub(1,1)=='\\' then return 0 end
local uv=require 'uv';local proc=require 'proc';local hooks=require 'agenthooks'
local function q(s)return "'"..s:gsub("'","'\\''").."'"end
local function read(path)local f=io.open(path,'rb');if not f then return nil end;local s=f:read('a');f:close();return s end
local function write(path,text,mode)
  local f=assert(io.open(path,'w'));assert(f:write(text));assert(f:close());if mode then assert(uv.fs_chmod(path,mode))end
end
local function listing(dir,out,prefix)
  out=out or {};prefix=prefix or ''
  local h=uv.fs_scandir(dir);if not h then return out end
  while true do
    local name,kind=uv.fs_scandir_next(h);if not name then break end
    out[#out+1]=prefix..name..'='..kind..':'..tostring(read(dir..'/'..name))
    if kind=='directory' then listing(dir..'/'..name,out,prefix..name..'/')end
  end
  table.sort(out);return out
end
local tmp=assert(uv.fs_mkdtemp(sys.tmpdir()..'/bmux-ctl-hooks-XXXXXX'))
local home,data,real=tmp..'/home',tmp..'/data',tmp..'/real bin'
for _,d in ipairs{home,home..'/.claude',data,real}do assert(uv.fs_mkdir(d,448))end
write(home..'/.claude/settings.json','{"user":"owned"}\n',384)
write(real..'/codex','#!/bin/sh\nprintf "REAL-CODEX:%s\\n" "$*"\n',448)
write(real..'/claude','#!/bin/sh\nprintf "REAL-CLAUDE:%s\\n" "$*"\n',448)
local claude_before=table.concat(listing(home..'/.claude'),'\n')
local exe=uv.exepath()
-- Only the fixture agents and the shell are on PATH: discovery must not find
-- a developer's real claude/codex, and boggart resolves through its fallback.
local env='env -i HOME='..q(home)..' BOGGART_HOME='..q(data)..' PATH='..q(real..':/usr/bin:/bin')..' '
local function ctl(args)return proc.run(env..q(exe)..' ctl '..args..' 2>&1',60)end

local help=ctl('--help')
assert(help.out:find('hooks setup',1,true),'ctl --help lists hooks setup: '..help.out)

local first=ctl('hooks setup')
assert(first.code==0,first.out)
local bin=data..'/bin'
assert(first.out:find('export PATH='..q(bin)..':"$PATH"',1,true),'prints the PATH line: '..first.out)
assert(first.out:find('codex',1,true) and first.out:find('claude',1,true),first.out)
-- Only what setup writes: the data dir also holds the store each boot touches.
local function written()return table.concat(listing(bin),'\n')..'\n'..table.concat(listing(data..'/claude-fleet'),'\n')end
local snapshot=written()
assert(read(bin..'/codex'):find('Persistent BMUX command wrapper',1,true))
assert(read(bin..'/codex'):find(q(real..'/codex'),1,true),'wrapper execs the agent it found on PATH')
assert(uv.fs_stat(bin..'/codex').mode%512==448 and uv.fs_stat(bin..'/claude').mode%512==448)
assert(read(data..'/claude-fleet/hooks/hooks.json'):find('ctl notify --provider claude',1,true))
assert(not uv.fs_stat(bin..'/gemini'),'no wrapper for an agent that is not installed')

-- Twice: byte-identical, nothing rewritten, provider config untouched.
local second=ctl('hooks setup')
assert(second.code==0 and second.out:find('0 written',1,true),second.out)
assert(written()==snapshot,'a rerun leaves byte-identical files')
assert(table.concat(listing(home..'/.claude'),'\n')==claude_before,'~/.claude is untouched')

-- Outside a BMUX pane the wrapper is the real command, silently; inside one it
-- goes through `ctl run` (here with no Fleet to reach, so best-effort).
local r=proc.run('env -i PATH='..q(bin..':'..real..':/usr/bin:/bin')..' codex hello 2>&1',60)
assert(r.code==0 and r.out=='REAL-CODEX:hello\n',tostring(r.code)..' '..tostring(r.out))
r=proc.run('env -i BOGGART_PANE_ID=p BOGGART_SOCKET=/not-a-socket PATH='..q(bin..':'..real..':/usr/bin:/bin')..' codex hi 2>&1',60)
assert(r.out:find('without registration',1,true) and r.out:find('REAL-CODEX:hi',1,true),r.out)

-- A Studio's ephemeral set started from such a shell resolves the real agent,
-- not the persistent wrapper ahead of it on PATH.
local studio=assert(uv.fs_mkdtemp(sys.tmpdir()..'/bmux-ctl-hooks-studio-XXXXXX'))
local set=assert(hooks.install{directory=studio,executable=exe,path=bin..':'..real..':/usr/bin:/bin',cwd=tmp})
assert(set.commands.codex==real..'/codex','ephemeral discovery skips persistent wrappers: '..tostring(set.commands.codex))
set:cleanup();assert(uv.fs_rmdir(studio))

-- An explicit --dir, and a file there that setup did not write.
local other=tmp..'/other'
assert(uv.fs_mkdir(other,448));assert(uv.fs_mkdir(other..'/bin',448))
write(other..'/bin/codex','#!/bin/sh\n# mine\n',448)
local refused=ctl('hooks setup --dir '..q(other))
assert(refused.code==1 and refused.out:find('not replacing',1,true),refused.out)
assert(read(other..'/bin/codex')=='#!/bin/sh\n# mine\n','a user file is never replaced')
assert(ctl('hooks setup --bogus').code==2)

-- Remove takes back what setup wrote and keeps anything else.
write(bin..'/mine','keep',384)
local removed=ctl('hooks remove')
assert(removed.code==0,removed.out)
assert(not uv.fs_stat(bin..'/codex') and not uv.fs_stat(bin..'/claude') and not uv.fs_stat(data..'/claude-fleet'),removed.out)
assert(read(bin..'/mine')=='keep','remove leaves files it did not write')
assert(table.concat(listing(home..'/.claude'),'\n')==claude_before)
assert(ctl('hooks remove').code==0,'remove is idempotent')

proc.run('/bin/rm -rf '..q(tmp),10)
print('ctl hooks setup: idempotent byte-identical files, PATH line, provider config untouched, wrapper bypass outside panes, nested discovery, refusal and remove pass')
return 0
