-- web.lua -- the `web_fetch` and `web_search` tools and /websearch.
--
-- web_fetch reads one URL a model chose, so it is built to be safe to point
-- anywhere: http/https only; the session's egress policy (lua/egress.lua): no
-- loopback, private or link-local address unless allowed (checked in C on the
-- address curl actually connects to, so a public name that resolves to
-- 127.0.0.1 is refused too), proxy variables ignored, an optional run header;
-- redirects followed here, one hop at a time, each hop re-checked, at most
-- five; a 20 s limit; a download cap (2 MB by default). HTML comes back as
-- text with its links kept; binary content is refused; a long page is cut to a
-- head with the rest saved to a file.
--
-- web_search sends a query to a configured provider (/websearch):
--   brave    the Brave Search API; key in the credential store (slot `brave`)
--   searxng  a SearXNG instance's JSON API at the configured base url
--   http     any JSON search API from a URL template with {query} and {n}
--   anthropic  the model's own server-side search: on an Anthropic-wire
--            Claude model the request carries the server tool in place of
--            this one, and the results come back in the reply
--            (lua/servertools.lua). Elsewhere the tool says it cannot search.
--   none     the default: no provider, and the tool is not offered
-- The search URL is the user's configuration, not the model's choice, so a
-- self-hosted instance on the LAN is fine and no private-address rule applies.
-- The key is attached in C (src/lauth.c) and never stored in config.
local json = require("json")
local util = require("util")
local egress = require("egress")

local M = {}

M.TIMEOUT = 20
M.CONNECT_TIMEOUT = 10
M.MAX_REDIRECTS = 5
M.DEFAULT_BYTES = 2 * 1024 * 1024
M.MAX_BYTES = 10 * 1024 * 1024
M.OUTPUT_BYTES = 40000          -- text handed back before the rest is spilled
M.ALLOW_PRIVATE_KEY = egress.ALLOW_PRIVATE_KEY
M.SEARCH_KEY = "config.web.search"

M.PRESETS = {
  brave = { url = "https://api.search.brave.com/res/v1/web/search?q={query}&count={n}",
            key_slot = "brave", auth_style = "header:X-Subscription-Token" },
  searxng = { path = "/search?q={query}&format=json" },
  http = {},
  anthropic = { server = true },
}

-- ---- config -------------------------------------------------------------------
local function kv_get(k)
  local ok, v = pcall(function() return bog.store and bog.store.kv_get and bog.store.kv_get(k) end)
  return ok and v or nil
end
local function kv_set(k, v)
  if bog and bog.store and bog.store.kv_set then bog.store.kv_set(k, v) end
end

function M.allow_private()
  local p = egress.settings()
  return p ~= nil and p.private == "allow"
end

function M.search_config()
  local raw = kv_get(M.SEARCH_KEY)
  local cfg
  if type(raw) == "string" and raw ~= "" then
    local ok, t = pcall(json.decode, raw)
    if ok and type(t) == "table" then cfg = t end
  end
  cfg = cfg or {}
  cfg.provider = cfg.provider or "none"
  return cfg
end

function M.set_search_config(cfg)
  -- Never a key: those live in the credential store only.
  local saved = { provider = cfg.provider, url = cfg.url, key_slot = cfg.key_slot,
                  auth_style = cfg.auth_style }
  kv_set(M.SEARCH_KEY, json.encode(saved))
  return M.search_config()
end

function M.search_enabled()
  local p = M.search_config().provider
  return p ~= "none" and M.PRESETS[p] ~= nil
end

-- ---- urls -----------------------------------------------------------------------
-- -> scheme, host, port|nil, rest  (host lower-cased, brackets dropped)
function M.parse_url(url)
  local scheme, auth_host, rest = tostring(url or ""):match("^(%a[%w+.-]*)://([^/?#]*)(.*)$")
  if not scheme then return nil end
  local hostport = auth_host:gsub("^.*@", "")
  local host, port = hostport:match("^%[([^%]]+)%]:?(%d*)$")
  if not host then host, port = hostport:match("^([^:]*):?(%d*)$") end
  if not host or host == "" then return nil end
  return scheme:lower(), host:lower(), tonumber(port), rest
end

local function v4_private(h)
  local a, b = h:match("^(%d+)%.(%d+)%.%d+%.%d+$")
  if not a then return nil end
  a, b = tonumber(a), tonumber(b)
  return a == 0 or a == 10 or a == 127 or (a == 100 and b >= 64 and b < 128)
    or (a == 169 and b == 254) or (a == 172 and b >= 16 and b < 32)
    or (a == 192 and b == 168) or (a == 198 and (b == 18 or b == 19)) or a >= 224
end

-- A quick answer from the URL text alone, so the obvious cases get a clear
-- message without a connection. Not the guard: names are checked in C, after
-- DNS, on the address actually used.
function M.literal_private(host)
  if host == "localhost" or host:match("%.localhost$") then return true end
  local v4 = v4_private(host)
  if v4 ~= nil then return v4 end
  if host:find(":", 1, true) then
    local h = host:gsub("%%.*$", "")
    if h == "::" or h == "::1" or h:match("^f[cd]") or h:match("^fe[89ab]") or h:match("^ff")
       or h:match("^::ffff:") then return true end
  end
  return false
end

-- check_url(url, policy) -> egress request options | nil, err
-- Every hop is judged on its own host, so a redirect from an allowed dev
-- server to another LAN address is still refused.
local function check_url(url, policy)
  local scheme, host, port = M.parse_url(url)
  if not scheme then return nil, "not an absolute URL: " .. tostring(url) end
  if scheme ~= "http" and scheme ~= "https" then
    return nil, "only http and https URLs can be fetched (got " .. scheme .. ")"
  end
  local ro, err = egress.request_opts(scheme, host, port, policy)
  if not ro then return nil, err end
  if ro.check_private and M.literal_private(host) then return nil, egress.refusal(host) end
  ro.host = host
  return ro
end

-- Resolve href against the page it appeared on.
function M.resolve(base, href)
  href = tostring(href or "")
  if href:match("^%a[%w+.-]*:") then return href end
  local scheme, rest = tostring(base or ""):match("^(%a[%w+.-]*):(.*)$")
  if not scheme then return href end
  if href:sub(1, 2) == "//" then return scheme .. ":" .. href end
  local origin = base:match("^(%a[%w+.-]*://[^/?#]*)") or base
  if href:sub(1, 1) == "/" then return origin .. href end
  local nofrag = base:gsub("#.*$", "")
  if href:sub(1, 1) == "#" then return nofrag .. href end
  local noquery = nofrag:gsub("%?.*$", "")
  if href:sub(1, 1) == "?" then return noquery .. href end
  local path = noquery:sub(#origin + 1)
  local dir = path:match("^(.*/)") or "/"
  -- fold "." and ".." so the model sees one canonical URL per page
  local out = {}
  local full = dir .. href
  for seg in full:gmatch("([^/]*)/") do
    if seg == ".." then if #out > 0 then out[#out] = nil end
    elseif seg ~= "." and seg ~= "" then out[#out + 1] = seg end
  end
  local last = full:match("([^/]*)$")
  if last == ".." then if #out > 0 then out[#out] = nil end; last = ""
  elseif last == "." then last = "" end
  local joined = "/" .. table.concat(out, "/")
  if #out > 0 then joined = joined .. "/" end
  return origin .. joined .. last
end

-- ---- HTML to text -------------------------------------------------------------------
local ENTITIES = { amp = "&", lt = "<", gt = ">", quot = '"', apos = "'", nbsp = " ",
  mdash = "—", ndash = "–", hellip = "…", copy = "©", reg = "®", trade = "™",
  lsquo = "‘", rsquo = "’", ldquo = "“", rdquo = "”", laquo = "«", raquo = "»",
  middot = "·", bull = "•", times = "×", euro = "€", pound = "£", deg = "°" }
-- The accented Latin-1 letters, by their HTML names (eacute, Uuml, ...).
do
  local marks = { grave = { 0xC0, 0xC8, 0xCC, 0xD2, 0xD9 }, acute = { 0xC1, 0xC9, 0xCD, 0xD3, 0xDA },
    circ = { 0xC2, 0xCA, 0xCE, 0xD4, 0xDB }, uml = { 0xC4, 0xCB, 0xCF, 0xD6, 0xDC } }
  local vowels = { "A", "E", "I", "O", "U" }
  for mark, cps in pairs(marks) do
    for i, v in ipairs(vowels) do
      ENTITIES[v .. mark] = utf8.char(cps[i])
      ENTITIES[v:lower() .. mark] = utf8.char(cps[i] + 0x20)
    end
  end
  for name, cp in pairs({ Atilde = 0xC3, Ntilde = 0xD1, Otilde = 0xD5, Aring = 0xC5, AElig = 0xC6,
      Ccedil = 0xC7, Oslash = 0xD8, Yacute = 0xDD }) do
    ENTITIES[name] = utf8.char(cp)
    ENTITIES[name:sub(1, 1):lower() .. name:sub(2):lower()] = utf8.char(cp + 0x20)
  end
  ENTITIES.szlig = "ß"; ENTITIES.yuml = "ÿ"; ENTITIES.aelig = "æ"
end

function M.decode_entities(s)
  return (s:gsub("&(#?[%w]+);", function(e)
    local n
    if e:match("^#[xX]%x+$") then n = tonumber(e:sub(3), 16)
    elseif e:match("^#%d+$") then n = tonumber(e:sub(2)) end
    if n then
      if n > 0 and n < 0x110000 and not (n >= 0xD800 and n < 0xE000) then return utf8.char(n) end
      return "\u{FFFD}"
    end
    return ENTITIES[e] or ENTITIES[e:lower()]
  end))
end

-- Elements whose content is never reading matter.
local DROP = { script = true, style = true, noscript = true, template = true, svg = true,
  iframe = true, object = true, head = true, canvas = true, select = true }
local BLOCK = { div = 1, section = 1, article = 1, header = 1, footer = 1, nav = 1, main = 1,
  aside = 1, table = 1, tr = 1, ul = 1, ol = 1, dl = 1, form = 1, figure = 1, figcaption = 1,
  address = 1, dt = 1, dd = 1, tbody = 1, thead = 1,
  p = 2, blockquote = 2, pre = 2, hr = 2 }

-- html_to_text(html, base_url) -> text. Headings become #, list items "- ",
-- links [text](absolute url); script, style and other non-content is dropped.
function M.html_to_text(html, base)
  html = tostring(html or "")
  local low = html:lower()
  local out = {}
  local function emit(s) out[#out + 1] = s end
  local title = html:match("<[Tt][Ii][Tt][Ll][Ee][^>]*>(.-)</[Tt][Ii][Tt][Ll][Ee]")
  if title then
    title = M.decode_entities(title):gsub("%s+", " "):gsub("^ ", ""):gsub(" $", "")
    if title ~= "" then emit("Title: " .. title .. "\n\n") end
  end
  local links = {}       -- stack of { slot = index of the "[" piece, href = }
  local pre = 0
  local pos, n = 1, #html
  while pos <= n do
    local lt = html:find("<", pos, true)
    local text = html:sub(pos, (lt or n + 1) - 1)
    if text ~= "" then
      -- <pre> keeps its spacing: hide it from the whitespace folding below
      if pre > 0 then emit((M.decode_entities(text):gsub(" ", "\1"):gsub("\t", "\2")))
      else emit((M.decode_entities(text:gsub("%s+", " ")))) end
    end
    if not lt then break end
    if low:sub(lt, lt + 3) == "<!--" then
      local e = low:find("-->", lt + 4, true)
      pos = e and e + 3 or n + 1
    else
      local gt = html:find(">", lt + 1, true)
      if not gt then emit(M.decode_entities(html:sub(lt))); break end
      local tag = html:sub(lt + 1, gt - 1)
      local closing, name = tag:match("^%s*(/?)%s*([%a][%w-]*)")
      name = name and name:lower()
      pos = gt + 1
      if not name then
        -- "<" that opens no tag ("a < b") or a doctype/processing instruction
        if not tag:match("^[!?]") then emit("<") ; pos = lt + 1 end
      elseif DROP[name] and closing == "" and not tag:match("/%s*$") then
        local e = low:find("</" .. name, gt + 1, true)
        local e2 = e and low:find(">", e, true)
        pos = e2 and e2 + 1 or n + 1
      elseif name == "a" then
        if closing == "" then
          local href = tag:match('[Hh][Rr][Ee][Ff]%s*=%s*"([^"]*)"') or tag:match("[Hh][Rr][Ee][Ff]%s*=%s*'([^']*)'")
            or tag:match("[Hh][Rr][Ee][Ff]%s*=%s*([^%s>]+)")
          emit("")
          links[#links + 1] = { slot = #out, href = href and M.decode_entities(href) }
        else
          local l = table.remove(links)
          if l then
            local href = l.href
            local label = table.concat(out, "", l.slot + 1):gsub("^%s+", ""):gsub("%s+$", "")
            if href and href ~= "" and not href:match("^#") and not href:lower():match("^javascript:")
               and label ~= "" then
              out[l.slot] = "["
              emit("](" .. M.resolve(base, href) .. ")")
            end
          end
        end
      elseif name:match("^h[1-6]$") then
        if closing == "" then emit("\n\n" .. ("#"):rep(tonumber(name:sub(2))) .. " ")
        else emit("\n\n") end
      elseif name == "li" then
        if closing == "" then emit("\n- ") end
      elseif name == "br" then
        emit("\n")
      elseif name == "td" or name == "th" then
        if closing == "" then emit(" | ") end
      elseif name == "img" and closing == "" then
        local alt = tag:match('[Aa][Ll][Tt]%s*=%s*"([^"]*)"')
        if alt and alt ~= "" then emit("[image: " .. M.decode_entities(alt) .. "]") end
      elseif BLOCK[name] then
        if name == "pre" then pre = math.max(0, pre + (closing == "" and 1 or -1)) end
        emit(BLOCK[name] == 2 and "\n\n" or "\n")
      end
    end
  end
  local text = table.concat(out)
  local lines = {}
  for raw_line in (text .. "\n"):gmatch("(.-)\n") do
    local line = raw_line:gsub("[ \t]+$", "")
    line = line:gsub("^[ \t]+", ""):gsub("[ \t][ \t]+", " ")
    lines[#lines + 1] = line
  end
  text = table.concat(lines, "\n"):gsub("\n\n\n+", "\n\n"):gsub("^\n+", ""):gsub("\n+$", "")
    :gsub("\1", " "):gsub("\2", "\t")
  return text
end

-- ---- transport --------------------------------------------------------------------
local function wait(req)
  local raw = {}
  while true do
    if coroutine.isyieldable() then coroutine.yield("io", req) else http.pump(50) end
    local chunk = req:take()
    if chunk ~= "" then raw[#raw + 1] = chunk end
    local st, extra = req:status()
    if st == "done" then return extra, table.concat(raw)
    elseif st == "error" then return nil, extra end
  end
end

-- One request, no redirects followed. -> status, body, info | nil, err
function M.request(spec)
  if not (http and http.begin) then return nil, "http unavailable" end
  local oka, awhy = require("provideraccounts").attach(spec)
  if not oka then return nil, awhy end
  local ok, req = pcall(http.begin, spec)
  if not ok then return nil, tostring(req) end
  local status, body = wait(req)
  local info = {}
  if req.info then
    local oki, i = pcall(req.info, req)
    if oki and type(i) == "table" then info = i end
  end
  pcall(function() req:close() end)
  if not status then return nil, tostring(body) end
  return status, body, info
end

local REDIRECT = { [301] = true, [302] = true, [303] = true, [307] = true, [308] = true }

-- get(url, opts) -> { url = final, status, body, content_type, truncated } | nil, err
function M.get(url, opts)
  opts = opts or {}
  local policy, perr = egress.settings()
  if not policy then return nil, perr end
  if opts.allow_private ~= nil then policy.private = opts.allow_private and "allow" or "deny" end
  local max_bytes = math.floor(tonumber(opts.max_bytes) or M.DEFAULT_BYTES)
  if max_bytes < 1 then max_bytes = M.DEFAULT_BYTES end
  if max_bytes > M.MAX_BYTES then max_bytes = M.MAX_BYTES end
  local hops = 0
  while true do
    local ro, why = check_url(url, policy)
    if not ro then return nil, why end
    local headers = { "accept: text/html,application/xhtml+xml,text/plain;q=0.9,*/*;q=0.5",
                      "user-agent: boggart-web_fetch/1" }
    for _, h in ipairs(ro.headers) do headers[#headers + 1] = h end
    local status, body, info = M.request{
      url = url, method = "GET", timeout = M.TIMEOUT, connect_timeout = M.CONNECT_TIMEOUT,
      max_bytes = max_bytes, public_only = ro.spec.public_only, proxy = ro.spec.proxy,
      headers = headers,
    }
    if not status then
      if tostring(body):find("private address", 1, true) then return nil, egress.refusal(ro.host) end
      return nil, body
    end
    if REDIRECT[status] and info.redirect_url and info.redirect_url ~= "" then
      hops = hops + 1
      if hops > M.MAX_REDIRECTS then
        return nil, string.format("too many redirects (more than %d), last to %s", M.MAX_REDIRECTS, info.redirect_url)
      end
      url = M.resolve(url, info.redirect_url)
    else
      return { url = url, status = status, body = body or "", truncated = info.truncated == true,
               content_type = (info.content_type or ""):lower(), redirects = hops }
    end
  end
end

local function textual(ctype, body)
  if ctype == "" then return not body:sub(1, 4096):find("\0", 1, true) end
  return ctype:match("^text/") or ctype:match("json") or ctype:match("xml")
    or ctype:match("javascript") or ctype:match("ecmascript") or ctype:match("x%-www%-form")
end

-- fetch(args) -> text | nil, err  (the web_fetch tool's body)
function M.fetch(a)
  a = type(a) == "table" and a or {}
  if type(a.url) ~= "string" or a.url == "" then return nil, "url is required" end
  local r, err = M.get(a.url, { max_bytes = a.max_bytes })
  if not r then return nil, err end
  if not textual(r.content_type, r.body) then
    return nil, string.format("binary content refused (%s, %d bytes): web_fetch returns text only",
      r.content_type ~= "" and r.content_type or "no content-type", #r.body)
  end
  local html = r.content_type:match("html") or (r.content_type == "" and r.body:sub(1, 1024):lower():find("<html", 1, true))
  local text = (html and not a.raw) and M.html_to_text(r.body, r.url) or r.body
  local head = { "URL: " .. r.url, "Status: " .. tostring(r.status) }
  if r.content_type ~= "" then head[#head + 1] = "Content-Type: " .. r.content_type end
  if r.truncated then
    head[#head + 1] = string.format("[download stopped at the %d byte cap; the page is longer. "
      .. "Pass max_bytes (up to %d) for more.]", #r.body, M.MAX_BYTES)
  end
  local out = table.concat(head, "\n") .. "\n\n" .. text
  return util.shape_result(out, { max_bytes = M.OUTPUT_BYTES, head_lines = 1000 })
end

-- ---- search ---------------------------------------------------------------------------
local function urlencode(s)
  return (tostring(s):gsub("[^%w%-%._~]", function(c) return string.format("%%%02X", c:byte()) end))
end

local function strip_tags(s)
  return (M.decode_entities(tostring(s or ""):gsub("<[^>]*>", "")):gsub("%s+", " "):gsub("^ ", ""):gsub(" $", ""))
end

-- The list of hits in a search API's JSON, whichever common shape it uses.
local function hits_of(t)
  if type(t) ~= "table" then return nil end
  if type(t.web) == "table" and type(t.web.results) == "table" then return t.web.results end
  for _, k in ipairs({ "results", "items", "organic_results", "data", "hits" }) do
    if type(t[k]) == "table" then return t[k] end
  end
  if #t > 0 then return t end
  return nil
end

-- search_url(cfg, query, n) -> url | nil, err
function M.search_url(cfg, query, n)
  local preset = M.PRESETS[cfg.provider]
  if not preset or cfg.provider == "none" then return nil, "web search is off: set a provider with /websearch" end
  local tmpl
  if cfg.provider == "searxng" then
    if not cfg.url or cfg.url == "" then return nil, "searxng needs its base url: /websearch searxng <url>" end
    tmpl = cfg.url:gsub("/+$", "") .. preset.path
  else
    tmpl = cfg.url or preset.url
    if not tmpl or tmpl == "" then return nil, "no search URL template: /websearch http <url with {query}>" end
  end
  if not tmpl:find("{query}", 1, true) then return nil, "search URL template has no {query}: " .. tmpl end
  return (tmpl:gsub("{query}", function() return urlencode(query) end):gsub("{n}", tostring(n)))
end

-- search(query, n) -> { {title, url, snippet}, ... } | nil, err
function M.search(query, n)
  if type(query) ~= "string" or query:match("^%s*$") then return nil, "query is required" end
  n = math.floor(tonumber(n) or 5)
  if n < 1 then n = 1 elseif n > 20 then n = 20 end
  local cfg = M.search_config()
  -- Reached only where the server tool could not be sent (another wire, a
  -- model without server tools): say so rather than fail on a missing URL.
  if cfg.provider == "anthropic" then
    return nil, "the anthropic search provider runs on the model's servers and needs a "
      .. "Claude model on the Anthropic wire; this model cannot use it (/websearch to change)"
  end
  local url, err = M.search_url(cfg, query, n)
  if not url then return nil, err end
  local preset = M.PRESETS[cfg.provider]
  local slot = cfg.key_slot or preset.key_slot
  local style = cfg.auth_style or preset.auth_style
  if slot and auth and auth.has_key and not auth.has_key(slot) then
    return nil, "no key for " .. cfg.provider .. " search: /websearch key <key>"
  end
  local status, body = M.request{
    url = url, method = "GET", timeout = M.TIMEOUT, connect_timeout = M.CONNECT_TIMEOUT,
    max_bytes = M.DEFAULT_BYTES, headers = { "accept: application/json" },
    auth = slot and true or nil, key_slot = slot, auth_style = style,
  }
  if not status then return nil, cfg.provider .. " search failed: " .. tostring(body) end
  if status < 200 or status >= 300 then
    return nil, string.format("%s search: HTTP %d: %s", cfg.provider, status, strip_tags(body):sub(1, 200))
  end
  local ok, t = pcall(json.decode, body)
  local hits = ok and hits_of(t)
  if not hits then return nil, cfg.provider .. " search: no results list in the response" end
  local out = {}
  for _, h in ipairs(hits) do
    if type(h) == "table" then
      local u = h.url or h.link or h.href
      if type(u) == "string" and u ~= "" then
        out[#out + 1] = { title = strip_tags(h.title or h.name or u), url = u,
          snippet = strip_tags(h.description or h.snippet or h.content or h.body or "") }
        if #out >= n then break end
      end
    end
  end
  return out
end

function M.format_results(query, hits)
  if #hits == 0 then return "No results for: " .. query end
  local lines = { string.format("%d result%s for: %s", #hits, #hits == 1 and "" or "s", query), "" }
  for i, h in ipairs(hits) do
    lines[#lines + 1] = string.format("%d. %s\n   %s", i, h.title, h.url)
    if h.snippet ~= "" then lines[#lines + 1] = "   " .. h.snippet end
  end
  return table.concat(lines, "\n")
end

-- ---- tools ----------------------------------------------------------------------------
M.fetch_tool = {
  description = "Fetch a web page or other text resource over http(s) and return it as readable "
    .. "text: HTML is converted to text with headings, lists and links kept as [text](url). "
    .. "Redirects are followed (up to 5). Downloads stop at max_bytes (2 MB by default); long "
    .. "pages return a head and save the rest to a file you can read. Binary content is refused, "
    .. "and local or private-network addresses are refused unless the user allowed them.",
  input_schema = {
    type = "object",
    properties = {
      url = { type = "string", description = "Absolute http:// or https:// URL." },
      max_bytes = { type = "integer", description = "Download cap in bytes (default 2097152, at most 10485760)." },
      raw = { type = "boolean", description = "Return HTML source as is, not converted to text." },
    },
    required = { "url" },
  },
  -- Reading the web changes nothing here, so smart approval does not stop for it.
  effect = "read",
  run = function(a)
    local r, err = M.fetch(a)
    if not r then return "Tool error: " .. tostring(err) end
    return r
  end,
}

M.search_tool = {
  description = "Search the web with the configured search provider. Returns up to n results "
    .. "(title, URL, snippet); use web_fetch to read a result.",
  input_schema = {
    type = "object",
    properties = {
      query = { type = "string", description = "What to search for." },
      n = { type = "integer", description = "How many results (default 5, at most 20)." },
    },
    required = { "query" },
  },
  effect = "read",
  -- Offered only once a provider is set, so a model never sees a search tool
  -- that can only fail.
  available = function() return M.search_enabled() end,
  -- The server-side search is a declaration, not a schema, and the model can
  -- only call it when it is in the request, so it is never left behind
  -- tool_search.
  defer = function()
    if M.search_config().provider == "anthropic" then return false end
    return nil
  end,
  run = function(a)
    a = type(a) == "table" and a or {}
    local hits, err = M.search(a.query, a.n)
    if not hits then return "Tool error: " .. tostring(err) end
    return M.format_results(a.query, hits)
  end,
}

-- ---- /websearch -----------------------------------------------------------------------
M.USAGE = "/websearch status | anthropic | brave | searxng <url> | http <url with {query} and {n}> "
  .. "| key <key> | auth <bearer|x-api-key|header:Name> | none | private on|off"

function M.command(rest)
  rest = tostring(rest or ""):gsub("^%s+", ""):gsub("%s+$", "")
  local sub, arg = rest:match("^(%S*)%s*(.*)$")
  local cfg = M.search_config()
  if sub == "" or sub == "status" then
    local preset = M.PRESETS[cfg.provider] or {}
    local slot = cfg.key_slot or preset.key_slot
    local key = "none needed"
    if slot then
      key = (auth and auth.has_key and auth.has_key(slot)) and ("set (slot " .. slot .. ")")
        or ("missing: /websearch key <key>")
    end
    local lines = {
      "web search provider: " .. cfg.provider .. (cfg.provider == "none" and "  (web_search not offered)" or ""),
    }
    if cfg.provider == "anthropic" then
      lines[#lines + 1] = "  server-side (" .. require("servertools").SEARCH_TYPE
        .. ") on Anthropic-wire Claude models; no key beyond the model's"
    elseif cfg.provider ~= "none" then
      local u = M.search_url(cfg, "QUERY", 5)
      lines[#lines + 1] = "  url: " .. tostring(u or cfg.url or "(unset)")
      lines[#lines + 1] = "  key: " .. key
    end
    lines[#lines + 1] = "web_fetch private/LAN addresses: " .. (M.allow_private() and "allowed" or "refused")
      .. "  (/egress for the full policy)"
    lines[#lines + 1] = M.USAGE
    return table.concat(lines, "\n")
  elseif sub == "none" or sub == "off" then
    M.set_search_config({ provider = "none" })
    return "web search off; web_search is no longer offered"
  elseif sub == "brave" then
    M.set_search_config({ provider = "brave" })
    return "web search: brave" .. ((auth and auth.has_key and auth.has_key("brave")) and ""
      or "  (now store the key: /websearch key <key>, or set BRAVE_API_KEY)")
  elseif sub == "anthropic" then
    M.set_search_config({ provider = "anthropic" })
    return "web search: anthropic (server-side, on Anthropic-wire Claude models)"
  elseif sub == "searxng" then
    if arg == "" then return "usage: /websearch searxng <base url>" end
    M.set_search_config({ provider = "searxng", url = arg })
    return "web search: searxng at " .. arg
  elseif sub == "http" then
    if not arg:find("{query}", 1, true) then return "usage: /websearch http <url containing {query}>" end
    M.set_search_config({ provider = "http", url = arg, key_slot = cfg.key_slot, auth_style = cfg.auth_style })
    return "web search: http template " .. arg
  elseif sub == "auth" then
    if not (arg == "bearer" or arg == "x-api-key" or arg:match("^header:[%w_-]+$")) then
      return "usage: /websearch auth bearer|x-api-key|header:<Header-Name>"
    end
    cfg.auth_style = arg
    cfg.key_slot = cfg.key_slot or (M.PRESETS[cfg.provider] or {}).key_slot or "websearch"
    M.set_search_config(cfg)
    return "web search key sent as " .. arg
  elseif sub == "key" then
    if arg == "" then return "usage: /websearch key <key>" end
    local preset = M.PRESETS[cfg.provider] or {}
    local slot = cfg.key_slot or preset.key_slot
    if not slot then
      slot = "websearch"
      cfg.key_slot = slot
      cfg.auth_style = cfg.auth_style or "bearer"
      M.set_search_config(cfg)
    end
    if not (auth and auth.set) then return "credential store unavailable" end
    local ok, err = auth.set("api_key", arg, slot)
    if not ok then return "could not store the key: " .. tostring(err) end
    return "stored the web search key in the credential store (slot " .. slot .. ")"
  elseif sub == "private" then
    if arg ~= "on" and arg ~= "off" then return "usage: /websearch private on|off" end
    kv_set(M.ALLOW_PRIVATE_KEY, arg)
    return "web_fetch private/LAN addresses: " .. (arg == "on" and "allowed" or "refused")
  end
  return "usage: " .. M.USAGE
end

return M
