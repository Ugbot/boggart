-- What names a browser pane (BMUX-49): the session it shows and the page that
-- session opens. The layout host, the wire validator and the address bar share
-- these rules, so an address one accepts is never refused by another.
local M = {}
M.MAX = 2048

-- A session is named in the path of /browser/<session>/<action>.
function M.session(s)
  return type(s) == 'string' and #s >= 1 and #s <= 64 and s:match('^[%w_.-]+$') ~= nil
end

-- A web page, or the blank one. javascript: and data: would run in whatever
-- page is showing; user:password@ would sit in every layout snapshot and
-- saved checkpoint.
function M.valid(url)
  if type(url) ~= 'string' or #url > M.MAX or not utf8.len(url)
    or url:find('[%z\1-\32\127]') or url:find('\194[\128-\160]') then return false end
  if url == 'about:blank' then return true end
  local host = url:match('^[Hh][Tt][Tt][Pp][Ss]?://([^/?#\\]+)')
  return host ~= nil and not host:find('@', 1, true)
end

local function loopback(host)
  return host == 'localhost' or host:match('%.localhost$') ~= nil or host:match('^127%.') ~= nil
    or host == '0.0.0.0' or host == '[::1]'
end

-- parse(typed) -> url | nil, why. What a person types: a scheme is optional,
-- http for this machine (dev servers rarely speak TLS) and https elsewhere.
-- Text that is not an address is refused rather than sent to a search engine
-- nobody chose.
function M.parse(text)
  text = tostring(text or ''):gsub('^%s+', ''):gsub('%s+$', '')
  if text == '' then return nil, 'Type an address' end
  local url = text
  if text ~= 'about:blank' and not text:match('^%a[%w+.-]*://') then
    local host, rest = text:match('^(%[[%x:.]+%])(.*)$')
    if not host then host, rest = text:match('^([^/?#:]+)(.*)$') end
    -- "name:123" is a host and port; "name:other" is some other scheme
    if not host or rest:sub(1, 1) == ':' and not rest:match('^:%d+$') and not rest:match('^:%d+[/?#]') then
      return nil, 'Only http and https addresses open in a browser pane'
    end
    url = (loopback(host:lower()) and 'http://' or 'https://') .. text
  end
  if M.valid(url) then return url end
  if url:find('^[Hh][Tt][Tt][Pp][Ss]?://[^/?#]*@') then return nil, 'Leave the user name and password out of the address' end
  if not url:find('^[Hh][Tt][Tt][Pp][Ss]?://') then return nil, 'Only http and https addresses open in a browser pane' end
  return nil, 'Not an address: ' .. text:gsub('[%z\1-\31\127]', '?'):sub(1, 80)
end

return M
