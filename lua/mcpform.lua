-- mcpform.lua -- the form an MCP server asks a person to fill in (elicitation,
-- form mode): its schema made into a list of fields a front end can show, and
-- what was entered checked against them.
--
-- The schema is the server's and a person is about to read it, so everything
-- shown is stripped of control bytes and bounded, and a form that asks for
-- something the specification does not allow, or for too much, is refused
-- whole: showing part of it would hide what is being agreed to.
--
-- A form is { server, message, fields }. A field:
--   key       the property's name, as the server gave it
--   label     what to call it; help is its description, or nil
--   kind      text | number | integer | boolean | choice | choices
--   required  true when it must be answered
--   default   a value that is valid for it, or nil
--   options   choice, choices: { { value, label }, ... }
--   min, max  a number's range, a text's length, or how many choices
--   format    text: email | uri | date | date-time, or nil
local F = {}

F.MAX_FIELDS = 32
F.MAX_OPTIONS = 100
F.MAX_VALUE = 4096 -- bytes in one text answer

-- Untrusted text as one line (`lines`: line breaks stay), at most max bytes.
function F.clean(s, max, lines)
  s = type(s) == "string" and s or ""
  s = require("perm").printable((s:gsub("\r\n?", "\n"):gsub("\t", " ")))
  if not utf8.len(s) then s = s:gsub("[\128-\255]", "?") end
  if not lines then s = s:gsub("%s+", " ") end
  if #s <= max then return s end
  while max > 0 and (s:byte(max + 1) or 0) & 0xC0 == 0x80 do max = max - 1 end
  return s:sub(1, max) .. "..."
end

local function options(list, titled, names)
  if type(list) ~= "table" or #list == 0 then return nil, "has nothing to choose from" end
  if #list > F.MAX_OPTIONS then return nil, "has more than " .. F.MAX_OPTIONS .. " choices" end
  local out = {}
  for i, o in ipairs(list) do
    local value, title = o, type(names) == "table" and names[i] or nil
    if titled then
      if type(o) ~= "table" then return nil, "has a choice that is not one" end
      value, title = o.const, o.title
    end
    if type(value) ~= "string" then return nil, "has a choice that is not text" end
    out[i] = { value = value, label = F.clean(type(title) == "string" and title or value, 120) }
  end
  return out
end

local function field(key, def)
  local f = { key = key, label = F.clean(type(def.title) == "string" and def.title or key, 120),
    help = type(def.description) == "string" and F.clean(def.description, 400) or nil }
  local t, why = def.type, nil
  if t == "array" then
    local items = type(def.items) == "table" and def.items or {}
    f.kind, f.min, f.max = "choices", tonumber(def.minItems), tonumber(def.maxItems)
    f.options, why = options(items.enum or items.anyOf, items.enum == nil)
  elseif (t == "string" or t == nil) and (def.enum or def.oneOf) then
    f.kind = "choice"
    f.options, why = options(def.enum or def.oneOf, def.enum == nil, def.enumNames)
  elseif t == "string" then
    f.kind, f.min, f.max = "text", tonumber(def.minLength), tonumber(def.maxLength)
    f.format = type(def.format) == "string" and def.format or nil
  elseif t == "number" or t == "integer" then
    f.kind, f.min, f.max = t, tonumber(def.minimum), tonumber(def.maximum)
  elseif t == "boolean" then
    f.kind = "boolean"
  else
    why = "is of a kind a form may not have"
  end
  if why then return nil, "'" .. f.label .. "' " .. why end
  if def.default ~= nil then
    local ok, v = F.check(f, def.default)
    if ok then f.default = v end
  end
  return f
end

-- new(server, params) -> form | nil, why it cannot be shown
function F.new(server, p)
  local schema = type(p.requestedSchema) == "table" and p.requestedSchema or {}
  local props = schema.properties or {}
  if type(props) ~= "table" then return nil, "its fields are not an object" end
  local form = { server = tostring(server), fields = {},
    message = F.clean(p.message, 2000, true) }
  if not form.message:match("%S") then form.message = "The server asks for your input." end
  local need = {}
  for _, k in ipairs(type(schema.required) == "table" and schema.required or {}) do
    if props[k] == nil then return nil, "it requires a field it does not describe" end
    need[k] = true
  end
  for key, def in pairs(props) do
    if type(key) ~= "string" or type(def) ~= "table" then return nil, "a field is not described" end
    if #form.fields == F.MAX_FIELDS then return nil, "it has more than " .. F.MAX_FIELDS .. " fields" end
    local f, why = field(key, def)
    if not f then return nil, why end
    f.required = need[key] or false
    form.fields[#form.fields + 1] = f
  end
  -- an object's order is not kept, so theirs is ours
  table.sort(form.fields, function(a, b) return a.key < b.key end)
  return form
end

local MONTH = { 31, 28, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31 }
local function date(s)
  local y, m, d = s:match("^(%d%d%d%d)%-(%d%d)%-(%d%d)")
  y, m, d = tonumber(y), tonumber(m), tonumber(d)
  if not y or not MONTH[m] then return false end
  local leap = m == 2 and y % 4 == 0 and (y % 100 ~= 0 or y % 400 == 0)
  return d >= 1 and d <= MONTH[m] + (leap and 1 or 0)
end
local FORMATS = {
  email = { "an email address", function(s) return s:match("^[^%s@]+@[^%s@]+%.[^%s@]+$") ~= nil end },
  uri = { "a full address, such as https://example.com", function(s) return s:match("^%a[%w+.-]*:%S+$") ~= nil end },
  date = { "a date, such as 2026-07-28", function(s) return #s == 10 and date(s) end },
  ["date-time"] = { "a date and time, such as 2026-07-28T09:30:00Z", function(s)
    if not date(s) then return false end
    local h, m, sec, rest = s:sub(11):match("^[Tt](%d%d):(%d%d):(%d%d)(.*)$")
    if not h or tonumber(h) > 23 or tonumber(m) > 59 or tonumber(sec) > 60 then return false end
    rest = rest:gsub("^%.%d+", "")
    return rest:match("^[Zz]$") ~= nil or rest:match("^[+-]%d%d:%d%d$") ~= nil
  end },
}

local YES = { yes = true, y = true, ["true"] = true }
local NO = { no = true, n = true, ["false"] = true }

local function pick(f, v)
  if type(v) ~= "string" then return nil end
  for _, o in ipairs(f.options) do if o.value == v then return o.value end end
  for _, o in ipairs(f.options) do if o.label == v then return o.value end end
end

local function range(f, n, unit)
  if f.min and n < f.min then return false, string.format("at least %.14g%s", f.min, unit) end
  if f.max and n > f.max then return false, string.format("at most %.14g%s", f.max, unit) end
  return true
end

-- check(field, v) -> true, the value to send | false, what is wrong with it.
-- v is a value of the field's own type, or what a person typed: a choice by its
-- value or label, several of them with commas between.
function F.check(f, v)
  if f.kind == "text" then
    if type(v) ~= "string" then return false, "text" end
    if #v > F.MAX_VALUE then return false, "at most " .. F.MAX_VALUE .. " bytes" end
    local ok, why = range(f, utf8.len(v) or #v, " characters")
    if not ok then return false, why end
    local fmt = FORMATS[f.format]
    if fmt and not fmt[2](v) then return false, fmt[1] end
    return true, v
  elseif f.kind == "number" or f.kind == "integer" then
    local n = tonumber(v)
    if n and f.kind == "integer" then n = math.tointeger(n) end
    if not n or n ~= n or math.abs(n) == math.huge then
      return false, f.kind == "integer" and "a whole number" or "a number"
    end
    local ok, why = range(f, n, "")
    if not ok then return false, why end
    return true, n
  elseif f.kind == "boolean" then
    if type(v) == "boolean" then return true, v end
    local s = type(v) == "string" and v:lower():match("^%s*(.-)%s*$") or ""
    if YES[s] then return true, true elseif NO[s] then return true, false end
    return false, "yes or no"
  elseif f.kind == "choice" then
    local value = pick(f, v)
    if value == nil then return false, "one of the choices" end
    return true, value
  end
  local given, out, seen = v, {}, {}
  if type(v) == "string" then
    given = {}
    for s in v:gmatch("[^,]+") do given[#given + 1] = s:match("^%s*(.-)%s*$") end
  end
  for _, s in ipairs(type(given) == "table" and given or {}) do
    local value = pick(f, s)
    if value == nil then return false, "some of the choices" end
    if not seen[value] then seen[value] = true; out[#out + 1] = value end
  end
  -- an empty list has no spelling in lua/json.lua: it is no answer
  if #out == 0 then return false, "at least one choice" end
  local ok, why = range(f, #out, " choices")
  if not ok then return false, why end
  return true, out
end

local function blank(v) return v == nil or v == "" or (type(v) == "table" and next(v) == nil) end

-- content(form, values) -> what goes back to the server | nil, { [key] = what is
-- wanted }. values: { [key] = as F.check takes it }. A field left blank is left
-- out; what the form did not ask for is dropped.
function F.content(form, values)
  local out, bad = {}, {}
  for _, f in ipairs(form.fields) do
    local v = values[f.key]
    if not blank(v) then
      local ok, got = F.check(f, v)
      if ok then out[f.key] = got else bad[f.key] = got end
    elseif f.required then
      bad[f.key] = "an answer"
    end
  end
  if next(bad) then return nil, bad end
  return out
end

-- shown(field, value) -> a value as a person would type it
function F.shown(f, v)
  if v == nil then return "" end
  if f.kind == "boolean" then return v and "yes" or "no" end
  if f.kind == "choices" then return table.concat(v, ", ") end
  return tostring(v)
end

-- One line to ask for a field with, for a front end that asks line by line.
function F.prompt(f)
  local notes = {}
  if f.help then notes[#notes + 1] = f.help end
  if f.options then
    local l = {}
    for i, o in ipairs(f.options) do l[i] = o.label end
    notes[#notes + 1] = (f.kind == "choice" and "one of: " or "any of: ") .. table.concat(l, ", ")
  elseif f.kind == "boolean" then notes[#notes + 1] = "yes or no" end
  if f.default ~= nil then notes[#notes + 1] = "blank for " .. F.clean(F.shown(f, f.default), 120)
  elseif not f.required then notes[#notes + 1] = "optional" end
  return f.label .. (#notes > 0 and " (" .. F.clean(table.concat(notes, "; "), 1000) .. ")" or "") .. ": "
end

return F
