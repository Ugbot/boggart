local uv=require 'uv'
local Terminal=require 'terminal'
local fixture=assert(os.getenv('BMUX_BENCH_FIXTURE'))
local t <close> =assert(Terminal.open{cmd=fixture,cols=80,rows=24,history=0})
local function pixel(red)
  local until_at=uv.hrtime()+30000000000
  repeat
    uv.run('nowait')
    local cell=t:row(1).cells[1]
    if cell and cell.style.bg==(Terminal.COLOR_RGB|(red<<16)|(64<<8)|192)then return end
    uv.sleep(1)
  until uv.hrtime()>until_at
  error('PTY fixture did not paint expected RGB '..red)
end
pixel(0)
for _,byte in ipairs{65,90,1,255,0,32}do
  assert(t:write(string.char(byte)));pixel(byte)
end
assert(not t:process_state().exited)
print('termbench fixture: raw PTY bytes, distinct native RGB and liveness passed')

-- Flood mode (BMUX-28): the marker answers keys from the last row while a real
-- command scrolls above it into history, a command that ends is restarted, and
-- '0' gives the idle marker back.
local rows=24
local flood <close> =assert(Terminal.open{cmd=fixture,args={'exec yes','printf "one\\ntwo\\n"'},cols=80,rows=rows,history=200})
local function await(check,label)
  local until_at=uv.hrtime()+10e9
  repeat uv.run('nowait');if check()then return end;uv.sleep(1)until uv.hrtime()>until_at
  error('PTY flood fixture: '..label)
end
local function marker(row,red)
  local cell=flood:row(row).cells[1]
  return cell and cell.style.bg==(Terminal.COLOR_RGB|(red<<16)|(64<<8)|192)
end
local function text(row)
  local out={};for _,cell in ipairs(flood:row(row).cells or {})do out[#out+1]=cell.text or ''end
  return (table.concat(out):gsub('%s+$',''))
end
await(function()return marker(1,0)end,'idle marker')
assert(flood:write('1'))
await(function()return marker(rows,0)and text(1)=='y'and text(rows-2)=='y'end,'yes above the marker')
local before=flood:process_state().bytes_read
for _,red in ipairs{65,90,66}do assert(flood:write(string.char(red)));await(function()return marker(rows,red)end,'key '..red..' under yes')end
await(function()return flood:process_state().bytes_read>before+1000000 end,'yes keeps flowing')
assert(select(3,flood:geometry())==200,'flooded lines enter history')
assert(flood:write('2'))
await(function()return text(1)=='one'or text(1)=='two'end,'second command')
before=flood:process_state().bytes_read
await(function()return flood:process_state().bytes_read>before+1000 end,'a command that ends is restarted')
assert(flood:write('0'))
await(function()return marker(1,66)and text(2)==''and not marker(rows,66)end,'idle marker again')
assert(not flood:process_state().exited)
print('termbench fixture: flood marker, restart and stop passed')
