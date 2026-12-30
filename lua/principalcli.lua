-- principalcli.lua -- `boggart team principal ...`: who may act here, until
-- when, and an agent's keys (BBONE-150). lua/principals.lua does the work;
-- docs/team.md#suspend-and-expiry is the user's page.
--
-- A key is written to a file made for it, 0600, and never to the terminal: what
-- a terminal shows is kept in its scrollback, and in a transcript when an agent
-- reads it.
local json = require("json")
local M = {}

M.USAGE = [[
usage: boggart team principal [list] [--json]
       boggart team principal add ID [--name NAME] [--email EMAIL]
       boggart team principal suspend ID
       boggart team principal resume ID
       boggart team principal expire ID WHEN|never
       boggart team principal key AGENT --out FILE [--scope read|write|team] [--ttl WHEN] [--label TEXT]

  ID is human:NAME or agent:NAME. WHEN is a time from now (90m, 12h, 30d) or, for
  expire, a date (2027-01-31, its first moment in UTC). One that is suspended or
  expired is refused everywhere until it is resumed or given a later end.
  key writes a new key of `boggart serve` for the agent to FILE, which must not
  exist; `boggart serve tokens` lists keys and `boggart serve tokens rm ID` ends
  one.]]

local UNIT = { s = 1, m = 60, h = 3600, d = 86400 }
-- "30d" -> seconds
local function span(s)
  local n, u = tostring(s):match("^(%d+)([smhd])$")
  n = n and #n <= 6 and math.tointeger(tonumber(n))
  return n and n > 0 and n * UNIT[u] or nil
end
-- "30d" | "2027-01-31" -> epoch seconds
local function moment(s)
  local d = span(s)
  if d then return os.time() + d end
  local y, m, day = tostring(s):match("^(%d%d%d%d)%-(%d%d)%-(%d%d)$")
  if not y then return nil end
  local want = { year = math.tointeger(tonumber(y)), month = math.tointeger(tonumber(m)), day = math.tointeger(tonumber(day)) }
  local noon = os.time({ year = want.year, month = want.month, day = want.day, hour = 12, isdst = false })
  local t = os.date("!*t", noon)
  local at = noon - (t.hour * 3600 + t.min * 60 + t.sec)
  t = os.date("!*t", at)
  -- 2027-02-31 is no date; a zone 12 h or more from UTC moves the day
  for step = -1, 1 do
    t = os.date("!*t", at + step * 86400)
    if t.year == want.year and t.month == want.month and t.day == want.day then return at + step * 86400 end
  end
  return nil
end
M.moment = moment

local function stamp(t) return os.date("!%Y-%m-%dT%H:%M:%SZ", t) end

local function write_key(path, secret)
  local uv = require("uv")
  local fd, why = uv.fs_open(path, "wx", 384) -- 0600, and only a new file
  if not fd then return nil, tostring(why) end
  local n, werr = uv.fs_write(fd, secret .. "\n")
  local okc = uv.fs_close(fd)
  if n ~= #secret + 1 or not okc then uv.fs_unlink(path); return nil, tostring(werr or "the file could not be written") end
  return true
end

function M.main(args)
  local opts, pos, i = {}, {}, 1
  while i <= #args do
    local a = args[i]
    if a == "--json" then opts.json = true
    elseif (a == "--name" or a == "--email" or a == "--out" or a == "--scope" or a == "--ttl" or a == "--label")
      and args[i + 1] then opts[a:sub(3)] = args[i + 1]; i = i + 1
    elseif a:sub(1, 1) == "-" then return M.USAGE, (a == "--help" or a == "-h") and 0 or 2
    else pos[#pos + 1] = a end
    i = i + 1
  end
  if not (bog and bog.db) then return "team principal: the store is not open", 1 end
  local P = require("principals")
  local verb, id = pos[1] or "list", pos[2]
  if verb == "list" and #pos <= 1 then
    P.local_id()
    local out, list = {}, P.list()
    for _, p in ipairs(list) do
      p.refused, p.sponsor = P.refused(p.id), P.sponsor_of(p.id)
      out[#out + 1] = string.format("%-28s %s%s", p.id, p.refused and "refused: " .. p.refused
        or p.expires_at and "until " .. stamp(p.expires_at) or "may act", p.sponsor and "  (" .. p.sponsor .. " answers for it)" or "")
    end
    if opts.json then return json.encode({ principals = #list > 0 and list or json.array }), 0 end
    return table.concat(out, "\n"), 0
  end
  local arity = { add = 2, suspend = 2, resume = 2, key = 2, expire = 3 }
  if arity[verb] ~= #pos then return M.USAGE, 2 end
  local function no(why) return "team principal: " .. tostring(why), 1 end
  -- an agent may not lift its own suspension, or make itself a key
  local person, pwhy = require("packtrust").person()
  if not person then return no(pwhy) end
  local pid = P.normalize(id)
  if not pid then return no("not a principal id: " .. id) end
  if verb == "add" then
    if P.kind_of(pid) == "agent" then
      local made, why = P.agent(pid, person)
      if not made then return no(why) end
    end
    local row, why = P.put({ id = pid, name = opts.name, email = opts.email })
    if not row then return no(why) end
    return row.id .. (P.sponsor_of(pid) and ": " .. P.sponsor_of(pid) .. " answers for it" or ": recorded"), 0
  elseif verb == "suspend" or verb == "resume" then
    local row, why = P[verb](pid)
    if not row then return no(why) end
    return row.id .. ": " .. (P.refused(pid) and "refused: " .. P.refused(pid) or "may act"), 0
  elseif verb == "expire" then
    local at
    if pos[3] ~= "never" then
      at = moment(pos[3])
      if not at then return M.USAGE, 2 end
    end
    local row, why = P.expire(pid, at)
    if not row then return no(why) end
    return row.id .. ": " .. (P.refused(pid) and "refused: " .. P.refused(pid) or at and "until " .. stamp(at) or "may act"), 0
  end
  if not opts.out then return "team principal key: --out FILE says where the key goes; it is not shown here", 2 end
  local ttl = opts.ttl and span(opts.ttl)
  if opts.ttl and not ttl then return M.USAGE, 2 end
  if sys.stat(opts.out) then return no(opts.out .. " exists") end
  local secret, rec = P.key(pid, { scope = opts.scope, ttl_s = ttl, label = opts.label })
  if not secret then return no(rec) end
  local ok, why = write_key(opts.out, secret)
  if not ok then
    require("servetokens").rm(rec.id)
    return no("the key was not kept: " .. why)
  end
  return string.format("%s: key %s (%s%s) in %s", pid, rec.id, rec.scope,
    rec.expires_at and ", until " .. stamp(rec.expires_at) or "", opts.out), 0
end

return M
