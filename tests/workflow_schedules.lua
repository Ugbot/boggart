-- BSWARM-73: cron, RRULE and weekday trigger schedules. Expected epochs were
-- computed independently (Python zoneinfo), not by this code.
package.path='lua/?.lua;lua/?/init.lua;'..package.path
local S=require('trigger_schedule')
local n=0
local function check(v,m)assert(v,m);n=n+1 end
local function nxt(schedule,zone,after)
  local ok,v=pcall(S.next,schedule,zone,after)
  return ok and v or nil,not ok and v or nil
end
local function eq(schedule,zone,after,want,m)
  local got,why=nxt(schedule,zone,after)
  check(got==want,m..': want '..tostring(want)..' got '..tostring(got)..' '..tostring(why))
end
local function refused(schedule,pattern,m)
  local got,why=nxt(schedule,'UTC',1735689600)
  check(got==nil and type(why)=='string' and why:find(pattern,1,true),m..': '..tostring(why))
end

-- Cron in UTC, including the year and month rollovers.
eq({cron='0 0 * * *'},'UTC',1735689570,1735689600,'daily midnight rolls into the new year')
eq({cron='@daily'},'UTC',1735689570,1735689600,'@daily macro')
eq({cron='15 */6 * * *'},'UTC',1738350000,1738368900,'step hours roll into the next month')
eq({cron='0 0 29 2 *'},'UTC',1740787200,1835395200,'Feb 29 waits for the next leap year')
eq({cron='0 12 13 * fri'},'UTC',1748736000,1749211200,'restricted day-of-month OR day-of-week: Friday first')
eq({cron='0 12 13 * fri'},'UTC',1749211200,1749816000,'then the 13th')
eq({cron='0 12 13 * fri'},'UTC',1749816000,1750420800,'then the next Friday')
eq({cron='30 9 * * mon-fri'},'UTC',1735898400,1736155800,'weekdays skip the weekend')
eq({cron='30 9 * * 1-5'},'UTC',1735898400,1736155800,'numeric weekday range')
eq({cron='0 0 * * 7'},'UTC',1735898400,1736035200,'7 is Sunday')
eq({cron='0 0 1 jan *'},'UTC',1735689600,1767225600,'month names; strictly after the current minute')

-- Weekday rule: daily-at limited to listed weekdays.
eq({at='09:30',weekdays={'mon','tue','wed','thu','fri'}},'UTC',1735898400,1736155800,'weekday rule skips the weekend')

-- RRULE subset.
eq({rrule='FREQ=MONTHLY;BYDAY=-1FR;BYHOUR=17'},'UTC',1735689600,1738342800,'last Friday of January')
eq({rrule='RRULE:FREQ=MONTHLY;BYDAY=-1FR;BYHOUR=17;BYMINUTE=0'},'UTC',1738342800,1740762000,'last Friday of February')
eq({rrule='FREQ=MONTHLY;BYMONTHDAY=-1;BYHOUR=12'},'UTC',1707523200,1709208000,'last day of a leap February')
eq({rrule='FREQ=YEARLY;BYMONTH=11;BYDAY=4TH;BYHOUR=10'},'UTC',1735689600,1764237600,'fourth Thursday of November')
eq({rrule='FREQ=YEARLY;BYMONTH=11;BYDAY=4TH;BYHOUR=10'},'UTC',1764237600,1795687200,'and the next year')
eq({rrule='FREQ=HOURLY;BYMINUTE=45'},'UTC',1767225000,1767228300,'hourly rolls into the new year')

-- In a zone: DST gap skipped, fold fires on its first instant only.
eq({cron='30 2 * * *'},'America/New_York',1741453200,1741588200,'gap minute is skipped, next day fires')
eq({cron='30 1 * * *'},'America/New_York',1762012800,1762061400,'fold fires on the first instant')
eq({cron='30 1 * * *'},'America/New_York',1762061400,1762151400,'the repeated minute does not fire again')
eq({rrule='FREQ=WEEKLY;BYDAY=MO;BYHOUR=9'},'America/New_York',1741453200,1741611600,'weekly rule across the DST change')

-- Invalid specs are refused with a reason.
refused({cron='61 * * * *'},'schedule_cron_invalid','minute out of range')
refused({cron='* * *'},'need 5 fields','wrong field count')
refused({cron='0 0 * * funday'},'schedule_cron_invalid','unknown weekday name')
refused({cron='0 0 30 2 *'},'schedule_next_unavailable','February 30 never fires')
refused({cron='*/0 * * * *'},'schedule_cron_invalid','zero step')
refused({rrule='FREQ=DAILY;BYHOUR=9;COUNT=3'},'schedule_rrule_unsupported: COUNT','COUNT refused, not ignored')
refused({rrule='FREQ=WEEKLY;INTERVAL=2;BYDAY=MO;BYHOUR=9'},'schedule_rrule_unsupported','INTERVAL>1 refused')
refused({rrule='FREQ=WEEKLY;BYHOUR=9'},'WEEKLY needs BYDAY','WEEKLY without BYDAY')
refused({rrule='FREQ=DAILY;BYDAY=1MO;BYHOUR=9'},'ordinal','ordinal BYDAY outside MONTHLY')
refused({rrule='FREQ=DAILY'},'needs BYHOUR','DAILY without BYHOUR')
refused({rrule='FREQ=SOMETIMES;BYHOUR=1'},'schedule_rrule_invalid','unknown FREQ')
refused({at='09:00',weekdays={'mon','someday'}},'schedule_weekdays_invalid','unknown weekday')
refused({at='09:00',weekdays={}},'schedule_weekdays_invalid','empty weekday list')

-- Bind refuses invalid schedules before anything is stored.
local T=require('workflow_triggers')
local db=assert(require('db').open(os.tmpname()))
local coordinator=T.open{db=db,now=function()return 1735689600 end}
local registry={start=function()end}
local function bind(schedule,zone)
  return coordinator:bind{id='s',workflow='w',project='p',registry=registry,
    authority=function()return require('invoke').context{state={mode='auto',guards=false}}end,
    schedule=schedule,timezone=zone}
end
local ok,why=bind({cron='0 0 31 4 *'},'UTC')
check(not ok and tostring(why.code):find('schedule_next_unavailable',1,true),'bind refuses April 31')
ok,why=bind({cron='0 9 * * *',every=60},'UTC')
check(not ok and tostring(why.code):find('trigger_schedule_invalid',1,true),'bind refuses two schedule kinds')
ok,why=bind({cron='0 9 * * *',bogus=1},'UTC')
check(not ok and tostring(why.code):find('trigger_schedule_invalid',1,true),'bind refuses unknown schedule keys')
ok,why=bind({cron='0 9 * * *'})
check(not ok and tostring(why.code):find('timezone_required',1,true),'calendar schedules need an explicit zone')
check(#coordinator:status()==0,'nothing stored for refused bindings')
local status=assert(bind({cron='0 9 * * mon'},'UTC'))
check(status.next_at==1736154000,'bound cron stores its first fire time (Mon 6 Jan 09:00)')
io.write('workflow_schedules: ',n,' passed\n')
