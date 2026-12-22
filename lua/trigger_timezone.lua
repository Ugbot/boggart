-- TZif v1/v2/v3 transition reader (RFC 8536). Calendar matching uses UTC
-- arithmetic, never process-local TZ. After the final explicit transition the
-- POSIX TZ footer rule (RFC 8536 section 3.3) governs, DST included, so a
-- slim database or a date past 2037 still resolves.
--
-- Where no database holds the zone (Windows, slim containers) the bundled
-- rule table (lua/trigger_timezone_rules.lua) supplies each IANA zone's
-- current rule. Triggers only ever ask about the near future, which is what
-- that rule describes; a name in neither place is refused.
local M={}
local cache={}
local configured_root
local default_roots={'/usr/share/zoneinfo','/usr/lib/zoneinfo','/usr/share/lib/zoneinfo','/etc/zoneinfo'}
function M.configure(directory)
 assert(directory==nil or type(directory)=='string','timezone_directory_invalid')
 configured_root=directory;cache={}
end

-- ---- POSIX TZ rules ("GMT0BST,M3.5.0/1,M10.5.0") ----------------------------

local function days_from_civil(y,m,d)
 y=m<=2 and y-1 or y
 local era=(y>=0 and y or y-399)//400
 local yoe=y-era*400
 local doy=(153*(m+(m>2 and -3 or 9))+2)//5+d-1
 local doe=yoe*365+yoe//4-yoe//100+doy
 return era*146097+doe-719468
end
local function leap(y) return y%4==0 and (y%100~=0 or y%400==0) end
local month_days={31,28,31,30,31,30,31,31,30,31,30,31}

-- hh[:mm[:ss]] with optional sign; hours up to 167 (RFC 8536 3.3.1 extension)
local function parse_clock(s,i)
 local sign,h,rest=s:match('^([+-]?)(%d%d?%d?)()',i)
 if not h then return nil end
 local v=tonumber(h)*3600;i=rest
 local m,r2=s:match('^:(%d%d?)()',i)
 if m then v=v+tonumber(m)*60;i=r2
  local sec,r3=s:match('^:(%d%d?)()',i)
  if sec then v=v+tonumber(sec);i=r3 end
 end
 if v>167*3600 then return nil end
 return sign=='-' and -v or v,i
end
local function parse_name(s,i)
 local quoted,r=s:match('^<([%w+-]+)>()',i)
 if quoted then return quoted,r end
 local plain,r2=s:match('^(%a%a%a+)()',i)
 return plain,r2
end
-- Mm.w.d | Jn | n, then optional /time (default 02:00)
local function parse_date(s,i)
 local d
 local m,w,wd,r=s:match('^M(%d%d?)%.(%d)%.(%d)()',i)
 if m then
  m,w,wd=tonumber(m),tonumber(w),tonumber(wd)
  if m<1 or m>12 or w<1 or w>5 or wd>6 then return nil end
  d={kind='M',month=m,week=w,wday=wd};i=r
 else
  local j,rj=s:match('^J(%d+)()',i)
  if j then j=tonumber(j);if j<1 or j>365 then return nil end;d={kind='J',n=j};i=rj
  else
   local n,rn=s:match('^(%d+)()',i)
   if not n then return nil end
   n=tonumber(n);if n>365 then return nil end;d={kind='n',n=n};i=rn
  end
 end
 d.time=7200
 if s:sub(i,i)=='/' then
  local t,rt=parse_clock(s,i+1);if not t then return nil end
  d.time=t;i=rt
 end
 return d,i
end
-- Day number (days since 1970-01-01) of a rule date in year y.
local function rule_day(d,y)
 if d.kind=='J' then
  -- Jn counts 1..365 and never names 29 February.
  local n=d.n
  if leap(y) and n>=60 then n=n+1 end
  return days_from_civil(y,1,1)+n-1
 elseif d.kind=='n' then
  return days_from_civil(y,1,1)+d.n
 end
 local first=days_from_civil(y,d.month,1)
 local first_wday=(first+4)%7 -- 1970-01-01 was a Thursday
 local day=1+(d.wday-first_wday)%7+(d.week-1)*7
 local len=month_days[d.month]+((d.month==2 and leap(y)) and 1 or 0)
 while day>len do day=day-7 end
 return first+day-1
end

-- parse_posix(rule) -> {std, dst?, offset(t)} | nil, why
-- Offsets are returned east-positive seconds (local = UTC + offset); POSIX
-- writes them west-positive, hence the negation.
function M.parse_posix(rule)
 if type(rule)~='string' or rule=='' then return nil,'timezone_rule_invalid' end
 local _,i=parse_name(rule,1);if not i then return nil,'timezone_rule_invalid' end
 local std,ri=parse_clock(rule,i);if not std then return nil,'timezone_rule_invalid' end
 std=-std;i=ri
 if i>#rule then return {std=std,offset=function()return std end} end
 local dname,di=parse_name(rule,i);if not dname then return nil,'timezone_rule_invalid' end
 i=di
 local dst=std+3600
 if i<=#rule and rule:sub(i,i)~=',' then
  local v,vi=parse_clock(rule,i);if not v then return nil,'timezone_rule_invalid' end
  dst=-v;i=vi
 end
 -- A DST zone without a rule would need the implementation-defined default;
 -- RFC 8536 footers always carry one, so refuse rather than guess.
 if rule:sub(i,i)~=',' then return nil,'timezone_rule_unsupported' end
 local start,si=parse_date(rule,i+1);if not start or rule:sub(si,si)~=',' then return nil,'timezone_rule_invalid' end
 local stop,ei=parse_date(rule,si+1);if not stop or ei<=#rule then return nil,'timezone_rule_invalid' end
 local function bounds(y)
  -- The start time is read on the standard clock, the end on the DST clock.
  return rule_day(start,y)*86400+start.time-std,rule_day(stop,y)*86400+stop.time-dst
 end
 local function offset(t)
  local y=os.date('!*t',t+std).year
  local s,e=bounds(y)
  if s<e then return (t>=s and t<e) and dst or std end
  -- Southern hemisphere: DST spans the new year.
  return (t<e or t>=s) and dst or std
 end
 return {std=std,dst=dst,offset=offset}
end

-- ---- TZif files -------------------------------------------------------------

local function header(s,p)
 assert(s:sub(p,p+3)=='TZif','timezone_invalid')
 local v=s:sub(p+4,p+4)
 local a,b,c,d,e,f=string.unpack('>I4I4I4I4I4I4',s,p+20)
 return {gmt=a,std=b,leap=c,time=d,types=e,chars=f},v
end
local function size(h,w)return h.time*(w+1)+h.types*6+h.chars+h.leap*(w+4)+h.std+h.gmt end
local function distinct_of(values)
 local out,seen={},{}
 for _,v in ipairs(values) do if not seen[v] then seen[v]=true;out[#out+1]=v end end
 return out
end
local function from_tzif(s)
 local h,v=header(s,1);local p,w=45,4
 if v=='2' or v=='3' then local start=45+size(h,4);h=header(s,start);p=start+44;w=8 end
 local data_end=p+size(h,w)
 assert(h.leap==0,"timezone_leap_seconds_unsupported")
 local footer=s:sub(data_end):match("^\n([^\n]*)\n")
 local rule
 if footer and footer~='' then
  local why;rule,why=M.parse_posix(footer)
  -- A footer we cannot read is not ignored: past the last transition the
  -- zone would be unknown, so those instants fail closed below.
  if not rule and why=='timezone_rule_invalid' then error('timezone_invalid',0) end
 end
 local transitions={};for i=1,h.time do transitions[i],p=string.unpack(w==8 and '>i8' or '>i4',s,p)end
 local indexes={};for i=1,h.time do indexes[i]=s:byte(p)+1;p=p+1 end
 local offsets={};for i=1,h.types do offsets[i],p=string.unpack('>i4',s,p);p=p+2 end
 local last=transitions[#transitions]
 local function offset(t)
  if last==nil or t>last then
   if rule then return rule.offset(t) end
   if last~=nil then error('timezone_horizon_exceeded',0) end
  end
  local lo,hi=1,#transitions;local n=0
  while lo<=hi do local mid=(lo+hi)//2;if transitions[mid]<=t then n=mid;lo=mid+1 else hi=mid-1 end end
  return offsets[n==0 and 1 or indexes[n]]
 end
 local all={table.unpack(offsets)}
 if rule then all[#all+1]=rule.std;all[#all+1]=rule.dst or rule.std end
 return offset,all
end
local function from_rule(rule)
 local r=assert(M.parse_posix(rule))
 return r.offset,{r.std,r.dst or r.std}
end

local function roots()
 if configured_root then return {configured_root} end
 local list={}
 local env=os.getenv('TZDIR');if env and env~='' then list[1]=env end
 for _,r in ipairs(default_roots) do list[#list+1]=r end
 return list
end

-- load(name) -> {offset(t), offsets, fold_window, source}
function M.load(name)
 if cache[name]then return cache[name]end
 assert(type(name)=='string' and (name=='UTC' or name:match('^[%w_+-]+/[%w_+/-]+$')) and not name:find('..',1,true),'timezone_unsupported')
 if name=='UTC'then cache[name]={offset=function()return 0 end,offsets={0},fold_window=0,source='builtin'};return cache[name]end
 local offset,all,source
 for _,root in ipairs(roots()) do
  local f=io.open(root..'/'..name,'rb')
  if f then
   local s=f:read('*a');f:close()
   offset,all=from_tzif(s);source='tzif'
   break
  end
 end
 if not offset then
  local rules=require('trigger_timezone_rules')
  local rule=rules[name]
  if not rule then error('timezone_unknown: '..name..' is not an IANA zone this host or the bundled rules know',0) end
  offset,all=from_rule(rule);source='builtin'
 end
 local distinct=distinct_of(all)
 local min,max=distinct[1],distinct[1];for _,value in ipairs(distinct) do min=math.min(min,value);max=math.max(max,value) end
 -- Distinct offsets let calendar schedules map a civil minute back to UTC.
 cache[name]={offset=offset,fold_window=max-min,offsets=distinct,source=source};return cache[name]
end
-- First physical occurrence of a civil minute wins during folds; gaps skip.
function M.next(at,zone,after)
 local h,m=at:match('^(%d%d):(%d%d)$');h,m=tonumber(h),tonumber(m)
 assert(h and h<24 and m<60,'schedule_clock_invalid')
 local tz=M.load(zone)
 local start=(math.floor(after/60)+1)*60
 for t=start,start+3*86400,60 do
  local civil=t+tz.offset(t);local d=os.date('!*t',civil)
  if d.hour==h and d.min==m then
   local first=true
   for previous=t-math.ceil((tz.fold_window or 0)/60)*60,t-60,60 do
    if previous+tz.offset(previous)==civil then first=false;break end
   end
   if first then return t end
  end
 end
 error('schedule_next_unavailable')
end
return M
