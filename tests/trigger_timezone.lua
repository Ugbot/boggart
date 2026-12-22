-- BSWARM-99: DST past the last explicit TZif transition (the POSIX footer
-- rule) and zones on hosts with no zoneinfo database. Expected epochs were
-- computed independently (Python zoneinfo), not by this code.
package.path='lua/?.lua;lua/?/init.lua;'..package.path
local Z=require('trigger_timezone')
local n=0
local function check(v,m)assert(v,m);n=n+1 end
local function eq(at,zone,after,want,m)
  local ok,got=pcall(Z.next,at,zone,after)
  check(ok and got==want,m..': want '..tostring(want)..' got '..tostring(got))
end

-- 2041 is past every explicit transition in a fat (2037) or slim database,
-- so these instants are decided by the footer GMT0BST,M3.5.0/1,M10.5.0.
local L='Europe/London'
local function london(label)
  eq('09:00',L,2248246800,2248329600,label..' spring-forward: 09:00 BST the morning after GMT')
  eq('09:00',L,2266387200,2266477200,label..' fall-back: 09:00 GMT the morning after BST')
  eq('01:30',L,2248219800,2248389000,label..' gap: 01:30 on spring-forward day does not exist')
  eq('01:30',L,2266387200,2266446600,label..' fold: first 01:30 (BST) fires')
  eq('01:30',L,2266446600,2266536600,label..' fold: the second 01:30 (GMT) does not fire again')
end
london('tzif footer')
eq('09:00','Australia/Sydney',2374610400,2374700400,'southern footer: DST ends in April')
eq('09:00','Australia/Sydney',2390338800,2390421600,'southern footer: DST starts in October')
check(Z.load(L).source=='tzif','the installed database is used when present')

-- No database (a Windows host): the bundled rules resolve IANA names.
Z.configure((os.getenv('HOME') or '.')..'/no-such-zoneinfo')
check(Z.load(L).source=='builtin','without a database the bundled rule is used')
london('bundled rule')
eq('09:00',L,1806138000,1806220800,'bundled rule: 2027 spring-forward')
eq('09:00',L,1824883200,1824973200,'bundled rule: 2027 fall-back')
eq('09:00','Australia/Sydney',2374610400,2374700400,'bundled southern rule')
eq('09:00','Asia/Kathmandu',2366853300-86400,2366853300,'bundled fixed :45 offset')
local ok,why=pcall(Z.load,'Mars/Olympus_Mons')
check(not ok and tostring(why):find('timezone_unknown',1,true) and tostring(why):find('Mars/Olympus_Mons',1,true),
  'an unknown zone is refused by name: '..tostring(why))
ok,why=pcall(Z.load,'../etc/passwd')
check(not ok and tostring(why):find('timezone_unsupported',1,true),'path-like names are refused')
Z.configure(nil)

-- The POSIX rule parser on its own: negative and >24h transition times.
local nuuk=assert(Z.parse_posix('<-02>2<-01>,M3.5.0/-1,M10.5.0/0'))
check(nuuk.std==-7200 and nuuk.dst==-3600,'quoted names and implied offsets')
local r=assert(Z.parse_posix('EST5EDT,M3.2.0,M11.1.0'))
check(r.offset(1772953200)==-14400 and r.offset(1772953199)==-18000,'US rule around 2026-03-08 07:00Z')
check(Z.parse_posix('EST5EDT')==nil,'DST without a rule is refused, not guessed')
check(Z.parse_posix('GMT0BST,M13.1.0,M10.5.0')==nil,'month 13 is invalid')
print('trigger_timezone: '..n..' checks passed')
