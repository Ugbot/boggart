-- Calendar schedules for workflow triggers (BSWARM-73): five-field cron, an
-- RRULE subset and daily-at-weekday rules, matched in civil time of an
-- explicit zone. Matching walks civil time with whole-field skips, then maps
-- the civil minute back to UTC with the same gap/fold rules as `at`: a civil
-- minute that does not exist is skipped, a repeated one fires on its first
-- instant only. Nothing here reads the process timezone.
local M={}
local Z=require('trigger_timezone')

local DOW={sun=0,mon=1,tue=2,wed=3,thu=4,fri=5,sat=6}
local RDOW={SU=0,MO=1,TU=2,WE=3,TH=4,FR=5,SA=6}
local MON={jan=1,feb=2,mar=3,apr=4,may=5,jun=6,jul=7,aug=8,sep=9,oct=10,nov=11,dec=12}
-- Leap days under a Feb-29 cron recur every 4 years but skip 2100; 9 years
-- covers any satisfiable spec, so anything not found by then never fires.
local HORIZON=9*366*86400

-- Days since 1970-01-01 of a proleptic Gregorian date (Hinnant's algorithm),
-- so civil arithmetic never goes through os.time and the local zone.
local function days(y,m,d)
  if m<=2 then y=y-1 end
  local era=(y>=0 and y or y-399)//400
  local yoe=y-era*400
  local doy=(153*(m+(m>2 and -3 or 9))+2)//5+d-1
  return era*146097+yoe*365+yoe//4-yoe//100+doy-719468
end
local function month_length(y,m)
  return days(m==12 and y+1 or y,m==12 and 1 or m+1,1)-days(y,m,1)
end

local function fail(kind,why) error('schedule_'..kind..'_invalid: '..why,0) end

-- A cron field: lists, ranges, steps and names. Returns the value set and
-- whether it was unrestricted (cron's day-of-month/day-of-week rule needs it).
local function cron_field(text,lo,hi,names,what)
  if type(text)~='string' or text=='' then fail('cron','empty '..what..' field') end
  local set,star={},text:sub(1,1)=='*'
  local function value(x)
    local v=tonumber(x) or (names and names[x:lower()])
    if not v or v%1~=0 then fail('cron',what..' value "'..x..'" not understood') end
    return v
  end
  for part in (text..','):gmatch('([^,]*),') do
    if part=='' then fail('cron','empty item in '..what..' field') end
    local range,step=part:match('^([^/]+)/(%d+)$')
    if not range then
      if part:find('/',1,true) then fail('cron','bad step in '..what..' field "'..part..'"') end
      range=part
    end
    step=step and tonumber(step) or 1
    if step<1 then fail('cron','zero step in '..what..' field') end
    local a,b
    if range=='*' then a,b=lo,hi
    else
      local x,y=range:match('^(%w+)%-(%w+)$')
      if x then a,b=value(x),value(y) else a=value(range);b=part:find('/',1,true) and hi or a end
    end
    if a<lo or b>hi or a>b then fail('cron',what..' field "'..part..'" outside '..lo..'-'..hi) end
    for v=a,b,step do set[v]=true end
  end
  return set,star
end

local function all(lo,hi) local s={};for v=lo,hi do s[v]=true end;return s end

local MACROS={['@yearly']='0 0 1 1 *',['@annually']='0 0 1 1 *',['@monthly']='0 0 1 * *',
  ['@weekly']='0 0 * * 0',['@daily']='0 0 * * *',['@midnight']='0 0 * * *',['@hourly']='0 * * * *'}

local function compile_cron(spec)
  if type(spec)~='string' then fail('cron','expression must be a string') end
  spec=MACROS[spec:lower()] or spec
  local f={};for w in spec:gmatch('%S+') do f[#f+1]=w end
  if #f~=5 then fail('cron','need 5 fields (minute hour day-of-month month day-of-week), got '..#f) end
  local minute=cron_field(f[1],0,59,nil,'minute')
  local hour=cron_field(f[2],0,23,nil,'hour')
  local dom,dom_star=cron_field(f[3],1,31,nil,'day-of-month')
  local month=cron_field(f[4],1,12,MON,'month')
  local dow,dow_star=cron_field(f[5],0,7,DOW,'day-of-week')
  if dow[7] then dow[0]=true end
  -- Cron's rule: when both day fields are restricted, either may match.
  local day
  if dom_star and dow_star then day=function() return true end
  elseif dom_star then day=function(_,_,_,w) return dow[w] end
  elseif dow_star then day=function(_,_,d) return dom[d] end
  else day=function(_,_,d,w) return dom[d] or dow[w] end end
  return {minute=minute,hour=hour,month=month,day=day}
end

local function int_list(text,lo,hi,key,allow_negative)
  local out={}
  for item in (text..','):gmatch('([^,]*),') do
    local v=tonumber(item)
    if not v or v%1~=0 or v==0 and lo>0 then fail('rrule',key..' value "'..item..'" not understood') end
    local ok=(v>=lo and v<=hi) or (allow_negative and v<0 and -v>=lo and -v<=hi)
    if not ok then fail('rrule',key..' value '..v..' outside '..lo..'-'..hi) end
    out[#out+1]=v
  end
  return out
end
local function to_set(list) local s={};for _,v in ipairs(list) do s[v]=true end;return s end

local RRULE_SUPPORTED={FREQ=true,INTERVAL=true,BYMONTH=true,BYMONTHDAY=true,BYDAY=true,BYHOUR=true,BYMINUTE=true,BYSECOND=true,WKST=true}

-- The RRULE (RFC 5545 section 3.3.10) subset that needs no DTSTART: every
-- field DTSTART would otherwise supply must be given explicitly, INTERVAL is 1,
-- and COUNT/UNTIL/BYSETPOS/BYWEEKNO/BYYEARDAY are refused rather than ignored.
local function compile_rrule(spec)
  if type(spec)~='string' then fail('rrule','rule must be a string') end
  spec=spec:gsub('^RRULE:','')
  local parts={}
  for item in (spec..';'):gmatch('([^;]*);') do
    local k,v=item:match('^(%u+)=([%w,+-]+)$')
    if not k then fail('rrule','part "'..item..'" not understood') end
    if not RRULE_SUPPORTED[k] then error('schedule_rrule_unsupported: '..k,0) end
    if parts[k] then fail('rrule',k..' repeated') end
    parts[k]=v
  end
  local freq=parts.FREQ
  if not ({HOURLY=true,DAILY=true,WEEKLY=true,MONTHLY=true,YEARLY=true})[freq or ''] then
    if freq=='MINUTELY' or freq=='SECONDLY' then error('schedule_rrule_unsupported: FREQ='..freq,0) end
    fail('rrule','FREQ must be HOURLY, DAILY, WEEKLY, MONTHLY or YEARLY')
  end
  if parts.INTERVAL and parts.INTERVAL~='1' then error('schedule_rrule_unsupported: INTERVAL>1 needs DTSTART',0) end
  if parts.BYSECOND and parts.BYSECOND~='0' then error('schedule_rrule_unsupported: BYSECOND other than 0',0) end
  if parts.WKST and not RDOW[parts.WKST] then fail('rrule','WKST must be a weekday') end
  if not parts.BYMINUTE and freq=='HOURLY' then fail('rrule','HOURLY needs BYMINUTE') end
  if not parts.BYHOUR and freq~='HOURLY' then fail('rrule',freq..' needs BYHOUR') end
  if freq=='WEEKLY' and not parts.BYDAY then fail('rrule','WEEKLY needs BYDAY') end
  if freq=='MONTHLY' and not (parts.BYDAY or parts.BYMONTHDAY) then fail('rrule','MONTHLY needs BYDAY or BYMONTHDAY') end
  if freq=='YEARLY' and not (parts.BYMONTH and (parts.BYDAY or parts.BYMONTHDAY)) then fail('rrule','YEARLY needs BYMONTH and BYDAY or BYMONTHDAY') end
  local minute=parts.BYMINUTE and to_set(int_list(parts.BYMINUTE,0,59,'BYMINUTE')) or {[0]=true}
  local hour=parts.BYHOUR and to_set(int_list(parts.BYHOUR,0,23,'BYHOUR')) or all(0,23)
  local month=parts.BYMONTH and to_set(int_list(parts.BYMONTH,1,12,'BYMONTH')) or all(1,12)
  local monthdays=parts.BYMONTHDAY and int_list(parts.BYMONTHDAY,1,31,'BYMONTHDAY',true)
  local weekdays
  if parts.BYDAY then
    weekdays={}
    for item in (parts.BYDAY..','):gmatch('([^,]*),') do
      local n,wd=item:match('^([+-]?%d*)(%u%u)$')
      if not wd or not RDOW[wd] then fail('rrule','BYDAY value "'..item..'" not understood') end
      n=tonumber(n)
      if n and (n==0 or n>5 or n<-5) then fail('rrule','BYDAY ordinal '..n..' outside 1-5') end
      -- An ordinal counts within the month, which needs a month to count in.
      if n and not (freq=='MONTHLY' or freq=='YEARLY') then fail('rrule','BYDAY ordinal needs FREQ=MONTHLY or YEARLY') end
      weekdays[#weekdays+1]={w=RDOW[wd],n=n}
    end
  end
  local function day(y,m,d,w)
    if monthdays then
      local len,hit=month_length(y,m),false
      for _,v in ipairs(monthdays) do if v==d or v<0 and len+v+1==d then hit=true;break end end
      if not hit then return false end
    end
    if weekdays then
      local len=month_length(y,m)
      for _,r in ipairs(weekdays) do
        if r.w==w then
          if not r.n then return true end
          if r.n>0 and (d-1)//7+1==r.n then return true end
          if r.n<0 and (len-d)//7+1==-r.n then return true end
        end
      end
      return false
    end
    return true
  end
  return {minute=minute,hour=hour,month=month,day=day}
end

local function compile_weekdays(at,list)
  local h,m
  if type(at)=='string' then h,m=at:match('^(%d%d):(%d%d)$') end
  h,m=tonumber(h),tonumber(m)
  if not (h and h<24 and m<60) then error('schedule_clock_invalid',0) end
  if type(list)~='table' or #list==0 then fail('weekdays','need a non-empty list such as {"mon","fri"}') end
  local set={}
  for _,v in ipairs(list) do
    local w=type(v)=='string' and DOW[v:lower():sub(1,3)]
    if not w or #v<3 then fail('weekdays','"'..tostring(v)..'" is not a weekday') end
    set[w]=true
  end
  return {minute={[m]=true},hour={[h]=true},month=all(1,12),day=function(_,_,_,w) return set[w] end}
end

function M.compile(schedule)
  if schedule.cron~=nil then return compile_cron(schedule.cron) end
  if schedule.rrule~=nil then return compile_rrule(schedule.rrule) end
  if schedule.weekdays~=nil then return compile_weekdays(schedule.at,schedule.weekdays) end
  error('trigger_schedule_invalid',0)
end

-- The first civil minute >= c (civil seconds: UTC arithmetic on wall time)
-- that the matcher accepts. Skips whole months, days and hours at a time.
local function next_civil(m,c,limit)
  while c<=limit do
    local d=os.date('!*t',c)
    if not m.month[d.month] then
      c=(days(d.month==12 and d.year+1 or d.year,d.month==12 and 1 or d.month+1,1))*86400
    elseif not m.day(d.year,d.month,d.day,d.wday-1) then
      c=(days(d.year,d.month,d.day)+1)*86400
    elseif not m.hour[d.hour] then
      c=c-d.min*60-d.sec+3600
    elseif not m.minute[d.min] then
      c=c-d.sec+60
    else return c end
  end
end

-- The first UTC second strictly after `after` at which `schedule` fires in
-- `zone`. Raises on an unsatisfiable rule rather than returning nothing.
function M.next(schedule,zone,after)
  if schedule.at~=nil and schedule.weekdays==nil then return Z.next(schedule.at,zone,after) end
  local m=M.compile(schedule)
  local tz=Z.load(zone)
  local offsets=tz.offsets or {0}
  -- Start early enough that a folded hour's first instant is not missed.
  local c=(math.floor((after+tz.offset(after)-(tz.fold_window or 0))/60)+1)*60
  local limit=c+HORIZON
  while true do
    local civil=next_civil(m,c,limit)
    if not civil then error('schedule_next_unavailable',0) end
    local first
    for _,o in ipairs(offsets) do
      local t=civil-o
      if tz.offset(t)==o and (not first or t<first) then first=t end
    end
    if first and first>after then return first end
    c=civil+60
  end
end

return M
