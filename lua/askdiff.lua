-- What an approval on the Fleet channel shows of the call it asks about
-- (BMUX-157): the hunk a write or edit would make, or a shell command's text.
-- The model wrote both, so every text is made safe to paint (control bytes,
-- C1 and bidi overrides become "?"), and every size is capped in encoded
-- bytes, the unit the channel frame and the snapshot are bounded in.
local json=require 'json'
local M={}
M.FULL=16384     -- a diff on the agent channel and from GET /fleet/agents/:id/request
M.PREVIEW=4096   -- a diff in the /fleet snapshot and stream
M.INPUT=2048     -- the input_preview of a shell command
local LINE=400   -- one row's text

-- clean(s, max) -> display-safe text of at most max bytes, cut on a character
-- boundary, and whether it was cut. Newlines and tabs stay.
function M.clean(s,max)
  s=tostring(s)
  local cut=#s>max
  if cut then
    local stop=max+1
    while stop>1 and s:byte(stop)>=128 and s:byte(stop)<192 do stop=stop-1 end
    s=s:sub(1,stop-1)
  end
  if not utf8.len(s)then s=s:gsub('[\128-\255]','?')end
  s=s:gsub('[%z\1-\8\11-\31\127]','?'):gsub('\194[\128-\159]','?')
    :gsub('\226\128[\170-\174]','?'):gsub('\226\129[\166-\169]','?')
  return s,cut
end

-- input(command) -> the preview of a shell command. One that is cut ends by
-- saying so: its start must not be approved as if it were all of it.
local CUT='\n... cut short: this is not the whole command'
function M.input(s)
  local text,cut=M.clean(s,M.INPUT)
  if cut then text=M.clean(s,M.INPUT-#CUT)..CUT end
  return text
end

local function count(v)return math.tointeger(v)and v>=0 and v<=9007199254740991 and math.tointeger(v)or 0 end

-- cap(diff, limit) -> {path, target, added, removed, hunk={{kind,text},...},
-- truncated} whose JSON is at most limit bytes, or nil when there is no hunk
-- to show. added and removed stay the whole change's.
function M.cap(d,limit)
  if type(d)~='table'or type(d.hunk)~='table'or d.unchanged then return nil end
  local out={added=count(d.added),removed=count(d.removed),truncated=d.truncated==true}
  for _,k in ipairs{'path','target'}do
    if type(d[k])=='string'then
      local cut;out[k],cut=M.clean(d[k],math.min(1024,limit//8))
      out[k]=out[k]:gsub('[\t\n]','?');out.truncated=out.truncated or cut
    end
  end
  local rows={}
  -- truncated=false is the longer spelling: measure with room for either
  local used=#json.encode(out)+#',"hunk":[]'+8
  for _,row in ipairs(d.hunk)do
    if type(row)~='table'then break end
    local text,cut=M.clean(row[2]or'',LINE);text=text:gsub('\n',' ')
    local safe={(row[1]=='+'or row[1]=='-')and row[1]or ' ',text}
    local size=#json.encode(safe)+1
    if used+size>limit then break end
    used=used+size;rows[#rows+1]=safe;out.truncated=out.truncated or cut
  end
  if #rows==0 then return nil end
  out.truncated=out.truncated or #rows<#d.hunk;out.hunk=rows
  return out
end

-- attach(request, rec): the bounded detail of a perm.request record, on the
-- request an agent publishes
function M.attach(request,rec)
  if type(rec.diff)=='table'then
    request.diff=M.cap({path=rec.path,target=rec.target,added=rec.diff.added,removed=rec.diff.removed,
      hunk=rec.diff.hunk,unchanged=rec.diff.unchanged},M.FULL)
  end
  local input=type(rec.input)=='table'and rec.input or {}
  if rec.name=='bash'and type(input.command)=='string'then request.input_preview=M.input(input.command)end
  return request
end

local function plain(s,max,multiline)
  return type(s)=='string'and #s<=max and utf8.len(s)~=nil
    and not s:find(multiline and '[%z\1-\8\11-\31\127]'or '[%z\1-\8\10-\31\127]')
end
-- valid(diff, limit) -> whether a received diff is exactly what cap() makes
function M.valid(d,limit)
  if type(d)~='table'or getmetatable(d)~=nil then return false end
  for k in pairs(d)do
    if k~='path'and k~='target'and k~='added'and k~='removed'and k~='hunk'and k~='truncated'then return false end
  end
  if d.path~=nil and not plain(d.path,1024)or d.target~=nil and not plain(d.target,1024)
    or type(d.truncated)~='boolean'or type(d.hunk)~='table'or getmetatable(d.hunk)~=nil or #d.hunk==0 or #d.hunk>limit then return false end
  for _,k in ipairs{'added','removed'}do
    if not math.tointeger(d[k])or d[k]<0 or d[k]>9007199254740991 then return false end
  end
  local n=0
  for k,row in pairs(d.hunk)do
    n=n+1
    if not math.tointeger(k)or k<1 or k>#d.hunk or type(row)~='table'or #row~=2
      or row[1]~='+'and row[1]~='-'and row[1]~=' 'or not plain(row[2],LINE)then return false end
    for i in pairs(row)do if i~=1 and i~=2 then return false end end
  end
  return n==#d.hunk and #json.encode(d)<=limit
end
function M.valid_input(s)return plain(s,M.INPUT,true)end
return M
