-- control.lua -- the ROUTING half of the control surface.
--
-- Named apart from the C `serve` global on purpose: `serve` is the socket and
-- the rules that cannot move, `control` is the plane built on top of it. The socket, the HTTP
-- framing and the two non-negotiable rules (loopback-by-default, constant-time
-- token) live in C (src/lserve.c) because Lua has no sockets and because an
-- enforcement point the agent can rewrite is not an enforcement point. This
-- file is everything else, and it is deliberately ordinary Lua: which routes
-- exist, what they answer, and what they are allowed to touch.
--
-- That split is the whole design. Routes change every week; a listening socket
-- and an auth check must not change at all. So:
--
--   C   accept, parse, cap, authenticate, write, keep SSE streams alive
--   Lua route table, payload shapes, what each route may do, event bridging
--
-- The control plane is what makes boggart a *service* rather than a program you
-- start and watch: a webhook can wake it, a second client can attach to a
-- running fleet, a phone can drive it through the same door the studio does,
-- and none of that is coding-specific -- it is the same door a business process
-- or an assistant task comes through.
local M = {}

local json = require "json"
local function uv_cwd() return require("uv").cwd() end

M.server = nil
M.routes = {}
local client_token
local token_file               -- $BOGGART_HOME/serve/<port>.token while serving (BMUX-175)
local host_file                -- $BOGGART_HOME/serve/<port>.host: the bound host (BMUX-228)

-- ---------------------------------------------------------------------------
-- helpers
-- ---------------------------------------------------------------------------

local function ok(body, status)
  return status or 200, json.encode(body), { content_type = "application/json" }
end

local function err(status, message)
  return status, json.encode({ error = message }), { content_type = "application/json" }
end

-- Parse a urlencoded query string into a table. Small on purpose: a control
-- plane's query strings are `?n=20`, not a form post.
local function parse_query(q)
  local out = {}
  for pair in tostring(q or ""):gmatch("[^&]+") do
    local k, v = pair:match("^([^=]*)=?(.*)$")
    if k and k ~= "" then
      v = tostring(v):gsub("+", " "):gsub("%%(%x%x)", function(h)
        return string.char(tonumber(h, 16))
      end)
      out[k] = v
    end
  end
  return out
end
M.parse_query = parse_query

local function body_table(req)
  if not req.body or req.body == "" then return {} end
  local okj, t = pcall(json.decode, req.body)
  return (okj and type(t) == "table") and t or {}
end

-- ---------------------------------------------------------------------------
-- routes
-- ---------------------------------------------------------------------------
--
-- route(method, pattern, fn). The pattern is a Lua pattern anchored at both
-- ends, so captures work: "/agents/([%w_-]+)/cancel".
-- opts.sensitive: the route's response carries a secret shown once (a token
-- POST /pair mints, BMUX-217). Every route answers through a recorded
-- invocation (invoke.lua), and the terminal record keeps the result; a body
-- already encoded as JSON hides its keys from evidence's key-based redaction.
-- So a sensitive route's response is handed to the client past the record:
-- the record holds only the status and a "withheld" marker.
-- opts.burst_s: for a route a client calls many times a second (a hand on a
-- page). One record then stands for what the same token sends to the same path in
-- that many seconds, and the next one says how many came since (`unrecorded`).
-- Token and scope are still checked for every request.
function M.route(method, pattern, fn, desc, opts)
  opts = type(opts) == "table" and opts or {}
  M.routes[#M.routes + 1] = { method = method:upper(), pattern = "^" .. pattern .. "$", fn = fn,
    desc = desc, sensitive = opts.sensitive == true or nil, burst_s = opts.burst_s }
  return M
end

-- ---------------------------------------------------------------------------
-- static mounts
-- ---------------------------------------------------------------------------
--
-- control.static(prefix, dir, {public=, index=, page=}) serves the files under dir at
-- prefix. A public mount is reachable without the token, and only it: C lets a
-- tokenless GET/HEAD through for a public prefix and nothing else
-- (srv:set_public), and that request reaches no route. A file is served only
-- if its real path is inside the mount's real directory, so neither ".." nor a
-- symlink can lead out of it.
--
-- {page = "<name>"} says the mount is a page a person opens in a browser. The
-- serve's banner and Studio's copy-url name such pages and no other address
-- (M.pages). It must be public: a browser opening an address sends no token.
M.mounts = {}
local STATIC_MAX = 4 * 1024 * 1024   -- one response under C's write-queue cap
local TYPES = {
  html = "text/html; charset=utf-8", htm = "text/html; charset=utf-8",
  js = "text/javascript; charset=utf-8", mjs = "text/javascript; charset=utf-8",
  css = "text/css; charset=utf-8", json = "application/json", map = "application/json",
  txt = "text/plain; charset=utf-8", md = "text/plain; charset=utf-8",
  svg = "image/svg+xml", png = "image/png", jpg = "image/jpeg", jpeg = "image/jpeg",
  gif = "image/gif", webp = "image/webp", ico = "image/x-icon", wasm = "application/wasm",
  woff = "font/woff", woff2 = "font/woff2",
}

local function public_prefixes()
  local out = {}
  for _, m in ipairs(M.mounts) do if m.public then out[#out + 1] = m.prefix end end
  return out
end
local function sync_public()
  if M.server then M.server:set_public(public_prefixes()) end
end

function M.static(prefix, dir, opts)
  opts = opts or {}
  assert(type(prefix) == "string" and prefix:match("^/[%w_%-%./]*[%w_%-]$") and not prefix:find("..", 1, true)
    and not prefix:find("//", 1, true), "control.static: prefix must look like /name (no trailing slash, no ..)")
  assert(type(dir) == "string" and dir ~= "", "control.static: dir required")
  local real = require("uv").fs_realpath(dir)
  assert(real, "control.static: no such directory " .. dir)
  local index = opts.index == nil and "index.html" or opts.index
  assert(index == false or (type(index) == "string" and not index:find("[/\\]")), "control.static: index is a file name or false")
  local page = opts.page
  assert(page == nil or (type(page) == "string" and #page <= 32 and page:match("^%w[%w _%-]*$")), "control.static: page is a short name")
  assert(page == nil or (opts.public == true and index), "control.static: a page must be public and have an index")
  local m = { prefix = prefix, dir = real, public = opts.public == true, index = index, page = page }
  for i, old in ipairs(M.mounts) do
    if old.prefix == prefix then M.mounts[i] = m; sync_public(); return m end
  end
  if m.public and #public_prefixes() >= 16 then error("control.static: at most 16 public mounts", 2) end
  M.mounts[#M.mounts + 1] = m
  sync_public()
  return m
end

function M.unstatic(prefix)
  for i, m in ipairs(M.mounts) do
    if m.prefix == prefix then table.remove(M.mounts, i); sync_public(); return true end
  end
  return false
end

-- The mounted pages that open in a browser now, in mount order: { name, url }.
-- with_token puts the token in the address's fragment, for the page to read; a
-- browser never sends a fragment to the server. None on a Unix socket.
function M.pages(with_token)
  local out = {}
  if not (M.server and M.server:port()) then return out end
  local tok = with_token and client_token
  for _, m in ipairs(M.mounts) do
    if m.page and sys.stat(m.dir .. "/" .. m.index) == "file" then
      out[#out + 1] = { name = m.page, url = M.served_url .. m.prefix .. "/" .. (tok and "#token=" .. tok or "") }
    end
  end
  return out
end

local function mount_for(path)
  for _, m in ipairs(M.mounts) do
    if path == m.prefix or path:sub(1, #m.prefix + 1) == m.prefix .. "/" then return m end
  end
end

local function plain(status, text, headers)
  headers = headers or {}
  headers.content_type = "text/plain; charset=utf-8"
  return status, text, headers
end

local function serve_static(m, req)
  if req.method ~= "GET" and req.method ~= "HEAD" then return plain(405, "method not allowed\n") end
  if not req.authenticated and not m.public then return err(401, "authentication required") end
  if req.scope == "pair" then return err(403, "a pairing code can only be redeemed (POST /pair)") end
  -- a team key, a follower's token or an invitation reaches its own routes
  -- only, and a mounted page is none of them
  if req.scope == "invite" or req.scope == "team" or req.scope == "follow" then
    return err(403, "this token does not reach mounted pages")
  end
  local rest = req.path:sub(#m.prefix + 1)
  -- the bare prefix: redirect, so relative links in the index resolve under it
  if rest == "" then return plain(301, "", { location = m.prefix .. "/" }) end
  local decoded = rest:gsub("%%(%x%x)", function(h) return string.char(tonumber(h, 16)) end)
  for seg in decoded:gmatch("[^/]+") do
    if seg == ".." or seg == "." then return plain(404, "not found\n") end
  end
  if decoded:find("[%z\\]") then return plain(404, "not found\n") end
  local is_index = decoded:sub(-1) == "/"
  if is_index then
    if not m.index then return plain(404, "not found\n") end
    decoded = decoded .. m.index
  end
  local uv = require("uv")
  local real = uv.fs_realpath(m.dir .. decoded)
  if not real or real:sub(1, #m.dir + 1) ~= m.dir .. "/" then return plain(404, "not found\n") end
  local st = uv.fs_stat(real)
  if not st then return plain(404, "not found\n") end
  if st.type == "directory" then return plain(301, "", { location = req.path .. "/" }) end
  if st.type ~= "file" then return plain(404, "not found\n") end
  if st.size > STATIC_MAX then return plain(413, "file too large to serve\n") end
  local f = io.open(real, "rb")
  if not f then return plain(404, "not found\n") end
  local body = f:read("a") or ""
  f:close()
  local ext = real:match("%.([%w]+)$")
  local headers = { content_type = TYPES[ext and ext:lower() or ""] or "application/octet-stream",
    content_type_options = "nosniff" }
  -- the index names the current build's assets; a cached one pins a stale build
  if is_index or real:sub(-#("/" .. tostring(m.index))) == "/" .. tostring(m.index) then
    headers.cache_control = "no-store"
  end
  return 200, req.method == "HEAD" and "" or body, headers
end

local invocation = require "invoke"
local route_registry = {}
local route_by_id = {}
local client_context, scoped_client, client_binding
local deferred=require("trigger_authority")
-- A sensitive route's real response, kept out of the invocation record (see
-- M.route). invoke copies its arguments, so the runner cannot key it by the
-- request; dispatch names a slot per call and reads it back, so two sensitive
-- calls in flight at once (a handler that yields) never see each other's.
local withheld, withheld_seq = {}, 0
-- bursts[token and path] = { till =, more = }: a recorded call that stands for
-- the ones after it (burst_s)
local bursts = {}
invocation.bind(route_registry, function(id)
  local r=route_by_id[id]
  return r and {id=id,version="1",effect=r.method=="GET" and "read" or "write"}
end, function(id,a)
  local r=assert(route_by_id[id])
  local res=table.pack(r.fn(a.req,table.unpack(a.captures)))
  if not r.sensitive then return res end
  if withheld[a.slot] then withheld[a.slot].res=res end
  return table.pack(res[1],'{"withheld":"sensitive response"}',{content_type="application/json"})
end,nil,nil,true)

-- Does this request change a permission mode? POST /permissions, and the
-- thread routes that set a thread's own mode (BMUX-194): a thread's mode is
-- the mode authority for its turns (invoke.lua owns_mode), so for a scoped
-- client they are authority-changing control just as /permissions is. Plan
-- mode is entered through /threads/:id/plan; accept and reject only return a
-- thread to the mode it had, and are not refused.
function M.mode_changing(req)
  local method, path = req.method, req.path or ""
  if method == "GET" or method == "HEAD" then return false end
  if path == "/permissions" or path == "/permissions/tools" then return true end
  -- a process-wide deletion policy (BMUX-258), not a per-thread action
  if path == "/threads/auto_cleanup" then return true end
  if path:match("^/threads/[^/]+/mode$") or path:match("^/threads/[^/]+/plan$") then return true end
  -- "always" and "block" on an approval add a lasting permission rule
  -- (BMUX-217): a scoped client may allow or deny the one call, not that.
  if method == "POST" and (path:match("^/approvals/[^/]+$") or path:match("^/threads/[^/]+/approvals/[^/]+$")) then
    local d = body_table(req).decision
    return type(d) == "string" and (d:lower() == "always" or d:lower() == "block")
  end
  -- Approving a repository's .mcp.json server (BPROJ-12) lets that repo's
  -- command run now and on every later start: a lasting widening, like
  -- "always". Deny only narrows; reconnect only reaches what is approved.
  if method == "POST" and path:match("^/mcp/servers/[^/]+/approve$") then return true end
  -- Learned workflows (BRAIN-36): rolling back puts code back into service, and
  -- mode=auto lets promotions activate unreviewed. Both widen; disabling and
  -- review/off only narrow.
  if method == "POST" and path:match("^/learning/[^/]+/[^/]+/rollback$") then return true end
  -- Qualifying runs the candidate with the host's authority and real read
  -- adapters, and its record is what lets the version be activated: a widening.
  if method == "POST" and path:match("^/learning/[^/]+/[^/]+/qualify$") then return true end
  if method == "POST" and path:match("^/learning/[^/]+/[^/]+/mode$") then return body_table(req).mode == "auto" end
  -- Trusting a repository's project command (BMUX-53) lets that text run
  -- again without asking: the same lasting widening.
  if method == "POST" and path:match("^/threads/[^/]+/commands/run$") then return body_table(req).trust == true end
  -- A trigger that runs a command (lua/triggerrun.lua) carries that command
  -- into every later delivery, a build's verify command included.
  if method == "POST" and path == "/triggers" then return type(body_table(req).run) == "table" end
  if (method == "POST" and path == "/threads") or (method == "PATCH" and path:match("^/threads/[^/]+$")) then
    local b = body_table(req)
    return b.mode ~= nil
  end
  return false
end

local function dispatch(req)
  -- A mount owns every path under its prefix, so a tokenless request let
  -- through for a public one can never reach a route.
  local m = mount_for(req.path or "")
  if m then return serve_static(m, req) end
  if not req.authenticated then return err(401, "authentication required") end
  for _, r in ipairs(M.routes) do
    if r.method == req.method then
      local caps = { req.path:match(r.pattern) }
      if caps[1] ~= nil then
        if caps[1] == req.path then caps = {} end
        if not req.authenticated then return err(401,"authentication required") end
        -- A scoped token (BMUX-217, lua/servetokens.lua): read may only look,
        -- a pairing code may only redeem itself, and neither it nor a write
        -- token may change a permission mode.
        local scope = req.scope
        if scope ~= nil then
          -- a signed webhook (BTEAM-12) proved only that it knows one hook's
          -- secret: it may deliver to /hooks and nothing else
          if scope == "hook" then
            if not (req.method == "POST" and req.path:match("^/hooks/[^/]+$")) then
              return err(403, "a signed webhook can only deliver to POST /hooks/<name>")
            end
          elseif scope == "pair" then
            if not (req.method == "POST" and req.path == "/pair") then
              return err(403, "a pairing code can only be redeemed (POST /pair)")
            end
          elseif scope == "invite" then
            -- an invitation (lua/teamhub.lua) proves only that its holder was
            -- invited: it may be accepted, once, and do nothing else
            if not (req.method == "POST" and (req.path == "/team/join" or req.path == "/team/follow")) then
              return err(403, "an invitation can only be accepted (POST /team/join or /team/follow)")
            end
          elseif scope == "team" then
            -- a principal's own key: the team routes, which decide per route
            -- what that principal may see, and nothing else on this serve
            if not req.path:match("^/team/") then
              return err(403, "a team key reaches only /team/ routes")
            end
          elseif scope == "follow" then
            if not (req.method == "GET" and (req.path:match("^/team/shares/[^/]+/events$")
                or req.path:match("^/team/shares/[^/]+/stream$"))) then
              return err(403, "a follower's token can only read its share's events and stream")
            end
          elseif scope == "code" then
            -- an MCP client in a server pane (lua/bmux/codetokens.lua)
            if not (req.method == "POST" and req.path == "/mcp/code") then
              return err(403, "a pane's code-mode token reaches only POST /mcp/code")
            end
          elseif scope == "read" then
            if req.method ~= "GET" and req.method ~= "HEAD" then
              return err(403, "this token is read-only")
            end
          elseif scope ~= "write" or M.mode_changing(req) then
            return err(403, "scoped authority-changing control is unsupported")
          end
        end
        -- Draining (BSWARM-55): nothing new starts. Looking, cancelling,
        -- answering what already waits and shutting down still work.
        if M.draining and req.method ~= "GET" and req.method ~= "HEAD" and not M.drain_allowed(req) then
          return 503, json.encode({ error = "draining", draining = true }), { content_type = "application/json" }
        end
        if scoped_client and M.mode_changing(req) then
          return err(403,"scoped authority-changing control is unsupported")
        end
        -- a token bound to a principal acts as it, not as the serve's person
        local P=require("principals")
        local acts_as=req.token_id and P.resolve("token",req.token_id)
        local burst_key, burst, now
        if r.burst_s and not scoped_client then
          burst_key, now = tostring(req.token_id) .. " " .. r.method .. " " .. req.path, require("uv").hrtime() / 1e9
          burst = bursts[burst_key]
          if burst and now < burst.till then
            burst.more = burst.more + 1
            return P.with(acts_as, r.fn, req, table.unpack(caps))
          end
        end
        local id="control:"..r.method..":"..r.pattern:sub(2,-2)
        route_by_id[id]=r
        local slot, slot_id = {}, nil
        if r.sensitive then
          withheld_seq = withheld_seq + 1
          slot_id = withheld_seq
          withheld[slot_id] = slot
        end
        local route_was = M.in_route
        M.in_route = r.method .. " " .. r.pattern:sub(2, -2)
        local okc,result,why=pcall(P.with,acts_as,
          invocation.call,client_context,id,{req=req,captures=caps,slot=slot_id},{registry=route_registry,
          observed_input={method=req.method,path=req.path,bytes=req.body and #req.body or 0,
            unrecorded=burst and burst.more>0 and burst.more or nil}})
        M.in_route = route_was
        if slot_id then withheld[slot_id] = nil end
        if not okc then error(result, 0) end
        local held=slot.res
        if why then return err(why.code=="permission_error" and 403 or 500,why.message) end
        if held then result=held end
        if burst_key then
          for k,b in pairs(bursts) do if b.till<=now then bursts[k]=nil end end
          if type(result[1])~="number" or result[1]<400 then bursts[burst_key]={till=now+r.burst_s,more=0} end
        end
        return table.unpack(result,1,result.n)
      end
    end
  end
  return err(404, "no route for " .. req.method .. " " .. req.path)
end

M.dispatch = dispatch         -- tests: a request without the listener

-- The synchronous-git probe (BMUX-237): the C `git` capability runs git on
-- its own private loop, so a call to it from a route handler holds the whole
-- serve loop until git answers. With BOGGART_GIT_PROBE=<file> every such call
-- is appended to the file as "<route>\tgit.<fn>" (and calls made outside a
-- route as "-\tgit.<fn>"), so a test can assert that a route keeps its git
-- off the loop. Off by default; installed once per process.
local probe_installed = false
function M.install_git_probe(path)
  path = path or os.getenv("BOGGART_GIT_PROBE")
  if probe_installed or not path or path == "" or type(_G.git) ~= "table" then return false end
  probe_installed = true
  for name, fn in pairs(_G.git) do
    if type(fn) == "function" then
      _G.git[name] = function(...)
        local f = io.open(path, "a")
        if f then f:write((M.in_route or "-"), "\tgit.", name, "\n"); f:close() end
        return fn(...)
      end
    end
  end
  return true
end

-- What a draining serve still accepts (BSWARM-55): cancels, approval and
-- question answers (they settle what is parked, they start nothing new), and
-- the shutdown itself. Every other write answers 503 "draining".
function M.drain_allowed(req)
  local p = req.path or ""
  if p == "/shutdown" or p == "/cancel" then return true end
  if p:match("^/threads/[^/]+/cancel$") or p:match("^/runs/[^/]+/cancel$") then return true end
  if p:match("^/threads/[^/]+/approvals/[^/]+$") or p:match("^/approvals/[^/]+$") then return true end
  if p:match("^/threads/[^/]+/questions/[^/]+$") or p:match("^/questions/[^/]+$") then return true end
  return false
end

-- ---- introspection --------------------------------------------------------

M.route("GET", "/health", function()
  local S = bog.active_session()
  return ok({
    ok = true,
    version = boggart.version,
    build = boggart.build,
    mode = bog.mode,
    model = S and S.model or bog.cfg and bog.cfg.model,
    session = S and S.id,
    agents = bog.sched and bog.sched.actors and #(bog.sched.actors or {}) or 0,
    clients = M.server and M.server:clients() or 0,
    integrations = require("integrations").status(),
  })
end, "liveness, version, the active session and its model, fleet size and integration status")

-- The same integration status on its own, with the one-line summary the cTUI
-- shows. No env, header, token, command or URL values (lua/integrations.lua).
M.route("GET", "/integrations", function()
  local I = require("integrations")
  local s = I.status()
  s.line = I.line(s)
  return ok(s)
end, "integration status: MCP servers (name, source, state, tools), station link, tracker backend")

-- Every route, from the table itself: a control plane that cannot describe
-- itself is one you have to read the source of.
M.route("GET", "/routes", function()
  local out = {}
  for _, r in ipairs(M.routes) do
    out[#out + 1] = { method = r.method, path = r.pattern:sub(2, -2), desc = r.desc }
  end
  local mounts = {}
  for _, m in ipairs(M.mounts) do
    mounts[#mounts + 1] = { prefix = m.prefix, public = m.public, index = m.index or nil, page = m.page }
  end
  return ok({ routes = out, mounts = mounts })
end, "this list")

-- The OpenAPI document of this table, built from it on each call so it can
-- never describe routes this serve does not have (lua/openapi.lua, BTEAM-83).
M.route("GET", "/openapi.json", function()
  local api = require("openapi")
  return 200, api.render(api.spec(M.routes)), { content_type = "application/json" }
end, "the OpenAPI 3.1 document of these routes, generated from the route table")

M.route("GET", "/tools", function()
  local names = {}
  for name, def in pairs(bog.tools.registry or {}) do
    names[#names + 1] = { name = name, description = def.description }
  end
  table.sort(names, function(a, b) return a.name < b.name end)
  return ok({ tools = names })
end, "the live tool registry")

M.route("GET", "/sessions", function(req)
  local q = parse_query(req.query)
  local limit = tonumber(q.limit) or 20
  local list = bog.store.sess_list(limit)
  -- the caller's open handoffs ride along: what is waiting to be taken is
  -- the first thing a session list is read for
  local okh, inbox = pcall(function() local H = require "handoff"; return H.inbox(H.http_actor(req)) end)
  return ok({ sessions = #list == 0 and json.array or list,
              handoffs = (okh and #inbox > 0) and inbox or json.array })
end, "recent sessions, and the caller's open handoffs")

M.route("GET", "/sessions/search", function(req)
  local q = parse_query(req.query)
  if type(q.q) ~= "string" or not q.q:find("%S") then return err(400, "a search needs `q`") end
  local limit = math.max(1, math.min(math.tointeger(tonumber(q.limit)) or 20, 200))
  local list = bog.store.sess_search(q.q, limit)
  return ok({ sessions = #list == 0 and json.array or list })
end, "sessions whose title or transcript matches, best first: ?q=&limit=")

M.SESSION_BYTES, M.SESSION_BYTES_MAX = 1024 * 1024, 8 * 1024 * 1024

-- Pages forward: `since` is how many messages the caller has, `next` what to
-- pass for the rest. One message over max_bytes is answered by a stand-in that
-- says its size, so a page is bounded and paging always moves on.
M.route("GET", "/sessions/(%d+)", function(req, raw)
  local id = math.tointeger(tonumber(raw))
  local s = id and bog.store.sess_load(id)
  if not s then return err(404, "no session " .. raw) end
  local q = parse_query(req.query)
  local since = q.since == nil and 0 or math.tointeger(tonumber(q.since))
  if not since or since < 0 then return err(400, "`since` is a count of messages") end
  local cap = q.max_bytes == nil and M.SESSION_BYTES or math.tointeger(tonumber(q.max_bytes))
  if not cap or cap < 1 then return err(400, "`max_bytes` is a count of bytes") end
  cap = math.max(1024, math.min(cap, M.SESSION_BYTES_MAX))
  local S = bog.active_session()
  -- the live copy is newer than the last save
  local live = S and S.id == id and S or s
  local all = live.messages or {}
  local out, used, last = {}, 0, math.min(since, #all)
  for i = last + 1, #all do
    local m, n = all[i], #json.encode(all[i])
    if n > cap then
      m = { role = m.role, omitted = true, bytes = n }
      n = #json.encode(m)
    end
    if used + n > cap then break end
    out[#out + 1], used, last = m, used + n, i
  end
  return ok({ id = id, title = live.title, model = live.model, project = s.project,
    messages = #out == 0 and json.array or out, total = #all, next = last, more = last < #all })
end, "a session's messages, oldest first: ?since=<messages you have>&max_bytes=; pass `next` as since while `more`")

-- Is a turn running that this session's change would land in?
local function turn_running()
  return M.running_job ~= nil or require("threadops").busy()
end

M.route("POST", "/sessions/(%d+)/resume", function(_, raw)
  local id = math.tointeger(tonumber(raw))
  if not id or not bog.store.sess_exists(id) then return err(404, "no session " .. raw) end
  if turn_running() then return err(409, "a turn is running") end
  local held = bog.store.session_owner(id)
  if held then return err(409, held.why) end
  -- the same door a queued turn takes: a thread's session brings its worktree
  local bound, code, why = require("threadops").bind_session(id)
  if bound == nil then return err(code == "not_found" and 404 or code == "internal" and 500 or 409, tostring(why)) end
  local S = bog.active_session()
  return ok({ session = S.id, title = S.title, model = S.model, messages = #(S.messages or {}),
    thread = bound and bound.id or nil })
end, "make a stored session the active one; 409 while a turn runs")

-- A model someone here has named: in the catalog, a preset, one of a known
-- provider's, or what the serve already runs on.
local function known_model(m)
  return m == require("threadmodel").process_model() or require("route").known(m)
end

local function named_model(req)
  local m = body_table(req).model
  if type(m) ~= "string" or m == "" or #m > 200 or m:find("[%c%s]") then
    return nil, "a model needs a `model` field (an id, no spaces)"
  end
  if not known_model(m) then return nil, "unknown model " .. m .. " (GET /models lists them)" end
  return m
end

-- This session's model and no other's: the serve's default, new sessions and
-- threads keep theirs (POST /models/default and POST /model change those).
M.route("POST", "/sessions/(%d+)/model", function(req, raw)
  local id = math.tointeger(tonumber(raw))
  local s = id and bog.store.sess_load(id)
  if not s then return err(404, "no session " .. raw) end
  local m, why = named_model(req)
  if not m then return err(400, why) end
  local row = require("threadstore").by_session(id)
  if row then return err(409, "session " .. id .. " is thread " .. row.id .. "'s: POST /threads/" .. row.id .. "/model") end
  local held = bog.store.session_owner(id)
  if held then return err(409, held.why) end
  local S = bog.active_session()
  local active = S and S.id == id
  if active and turn_running() then return err(409, "a turn is running") end
  local was = active and S.model or s.model
  if active then
    s = S
    if bog.session and bog.session.id == id then bog.session.model = m end
  end
  s.model = m
  -- the old model's reasoning does not validate under another (bog.set_model)
  if was ~= m then
    s.messages = require("transcript").reload(s.messages or {})
    if active and bog.session and bog.session.id == id then bog.session.messages = s.messages end
  end
  bog.store.sess_save(id, s.title, m, s.messages)
  if bog.sessionlog then pcall(bog.sessionlog.sync, id, id, s.messages) end
  return ok({ session = id, model = m, was = was })
end, "set one session's model: {model}; the serve's default and other sessions keep theirs")

-- ---- permissions: read and set the policy over the wire -------------------

M.route("GET", "/permissions", function()
  local perm = require "perm"
  local st = perm.state()
  return ok({ mode = st.mode, tool_policy = st.tool_policy or {},
              rules = st.rules or perm.rules or {},
              sandbox = require("jail").effective(), modes = perm.MODES })
end, "the current permission mode and rules, and the sandbox commands run in")

M.route("POST", "/permissions", function(req)
  local perm = require "perm"
  local body = body_table(req)
  local st = perm.state()
  if body.mode ~= nil and not perm.valid_mode(body.mode) then return err(400, perm.bad_mode("mode", body.mode)) end
  if body.mode then perm.set_mode(body.mode) end
  if type(body.rules) == "table" then st.rules = body.rules end
  if type(body.tool_policy) == "table" then st.tool_policy = body.tool_policy end
  return ok({ mode = st.mode, rules = st.rules or {} })
end, "set the mode and/or the rule table")

-- The persisted per-tool table (lua/toolpolicy.lua, BBONE-142): GET reads it,
-- POST sets or clears one entry ({scope, provider, tool, verdict}; a verdict
-- of "default" or none clears), PUT replaces the whole table, all or nothing;
-- with `was` (the entries it was worked out from) only if that is still the
-- stored table, else 409.
-- Writing it changes what runs without asking, so for a scoped client these
-- are authority-changing like POST /permissions (mode_changing).
M.route("GET", "/permissions/tools", function()
  local tp = require "toolpolicy"
  local list = tp.list()
  return ok({ entries = #list == 0 and json.array or list })
end, "the persisted per-tool Allow/Ask/Block table")

M.route("POST", "/permissions/tools", function(req)
  local tp = require "toolpolicy"
  local body = body_table(req)
  local e, why = tp.set({ scope = body.scope, provider = body.provider, tool = body.tool, verdict = body.verdict })
  if not e then return err(400, tostring(why)) end
  local list = tp.list()
  return ok({ entry = e, entries = #list == 0 and json.array or list })
end, "set or clear one per-tool Allow/Ask/Block entry")

M.route("PUT", "/permissions/tools", function(req)
  local tp = require "toolpolicy"
  local body = body_table(req)
  local done, why, changed = tp.replace(body.entries or {}, body.was)
  if not done then return err(changed and 409 or 400, tostring(why)) end
  local list = tp.list()
  return ok({ entries = #list == 0 and json.array or list })
end, "replace the whole per-tool Allow/Ask/Block table")

-- ---- models ---------------------------------------------------------------

M.route("GET", "/models", function()
  local route = require "route"
  local catalog = require "catalog"
  local cur = route.current()
  local providers = {}
  for _, p in ipairs(catalog.providers()) do
    providers[#providers + 1] = {
      name = p.name, label = p.label, url = p.url, wire = p.wire, auth = p.auth,
      -- whether a key exists, never the key: the one thing a client needs to
      -- know to say "that provider is usable"
      keyed = auth.has_key and auth.has_key(p.key_slot or p.name) or false,
    }
  end
  local models = {}
  for _, m in ipairs(catalog.models{}) do
    models[#models + 1] = { id = m.id, provider = m.provider, label = m.label,
                            context = m.context, tools = m.tools,
                            vision = m.vision, effort = m.effort }
  end
  return ok({
    current = { model = cur.model, url = cur.url, wire = cur.wire },
    utility = (function() local u = route.utility(); return { model = u.model, name = u.name } end)(),
    roles = catalog.roles(),
    providers = providers,
    models = models,
    presets = route.list(),
  })
end, "the catalog: current destination, roles, providers (keyed or not), models")

M.route("GET", "/model", function()
  local S = bog.active_session()
  return ok({ model = S and S.model or json.null })
end, "the model this serve's turns use")

-- The serve's model for new turns (BTEAM-21: `boggart connect URL model ID`).
-- The same as /model in the REPL: the active session and new agents take it,
-- and so does every /threads thread without a model of its own. A thread with
-- its own model keeps it (lua/threadmodel.lua, BMUX-204).
M.route("POST", "/model", function(req)
  local body = body_table(req)
  local m = body.model
  if type(m) ~= "string" or m == "" or #m > 200 or m:find("[%c%s]") then
    return err(400, "a model needs a `model` field (an id, no spaces)")
  end
  bog.set_model(m)
  return ok({ model = bog.active_session().model })
end, "set the model for this serve's turns: {model}; a thread with its own model keeps it")

-- The default alone: what new sessions, agents and threads without a model of
-- their own start on, here and after a restart. The active session keeps its
-- model, which POST /model would change too.
M.route("POST", "/models/default", function(req)
  local m, why = named_model(req)
  if not m then return err(400, why) end
  auth.set("model", m)
  require("threadmodel").set_process_model(m)
  return ok({ default = m })
end, "set the default model for new sessions, agents and threads: {model}; the active session keeps its own")

M.route("POST", "/models/refresh", function(req)
  local body = body_table(req)
  local catalog = require "catalog"
  local n, why = catalog.refresh(body.provider or "openrouter")
  if not n then return err(400, tostring(why)) end
  return ok({ refreshed = body.provider or "openrouter", models = n.models })
end, "pull a provider's published catalog")

M.route("POST", "/models/role", function(req)
  local body = body_table(req)
  if type(body.name) ~= "string" or body.name == "" then
    return err(400, "a role needs a `name`")
  end
  local bound, why = require("catalog").bind_role(body.name, body.spec or body.model)
  if not bound then return err(400, tostring(why)) end
  return ok({ role = body.name, spec = bound })
end, "bind a role to a model (or an ordered fallback list)")

-- ---- projects -------------------------------------------------------------

M.route("GET", "/projects", function()
  local proj = require "project"
  local out = {}
  for _, p in ipairs(proj.list()) do
    out[#out + 1] = { name = p.name, label = p.label, roots = p.roots }
  end
  return ok({ current = proj.current(), projects = out })
end, "the projects, and which one is current")

M.route("POST", "/projects", function(req)
  local body = body_table(req)
  local proj = require "project"
  if type(body.name) ~= "string" or body.name == "" then
    return err(400, "a project needs a `name`")
  end
  local p, why = proj.create(body.name, body.roots or {}, body.label)
  if not p then return err(400, tostring(why)) end
  return ok({ project = { name = p.name, roots = p.roots } }, 201)
end, "create a project")

M.route("POST", "/projects/([%w_%-%.]+)/switch", function(req, name)
  local proj = require "project"
  local p, why = proj.switch(name)
  if not p then return err(404, tostring(why)) end
  return ok({ current = proj.current(), roots = p.roots })
end, "switch the current project")

-- Adopt a directory as one of the project's roots: the body's `path`, or the
-- serve's own working directory, which is the "this checkout belongs to that
-- project" a client means when it names no path. It does not switch: adopting
-- a root and changing what the running session is scoped to are separate asks.
M.route("POST", "/projects/([%w_%-%.]+)/adopt", function(req, name)
  local proj = require "project"
  local body = body_table(req)
  if body.path ~= nil and (type(body.path) ~= "string" or body.path == "") then
    return err(400, "`path` must be a directory path")
  end
  if not proj.get(name) then return err(404, "no project called '" .. name .. "'") end
  local roots, why = proj.add_root(name, body.path or sys.cwd())
  if not roots then return err(400, tostring(why)) end
  return ok({ project = name, roots = roots })
end, "adopt a directory (body `path`, default the serve's cwd) as a root of the project")

-- ---- the fleet ------------------------------------------------------------

-- The scheduler's agents: the swarm rows of the Fleet roster (GET /fleet,
-- lua/roster.lua, BMUX-161), under the same ids. Each row: id (the actor id),
-- fleet_id (its GET /fleet row), thread_id, parent_id (the parent's thread),
-- skills, and skill_sources: for those from a pack or a team, which version.
M.route("GET", "/agents", function()
  local out = {}
  local by = {}
  for _, a in ipairs((bog.sched and bog.sched.actors) or {}) do by["swarm:" .. tostring(a.id)] = a end
  local rows = {}
  local reg = M.fleet and M.fleet.registry
  local okr, recs = pcall(function() return reg and reg.sources.swarm and reg.sources.swarm() or {} end)
  if okr then rows = recs end
  local live = bog.thread and bog.thread.live_recs or {}
  for _, r in ipairs(rows) do
    local a = by[r.id] or {}
    local rec = live[a.id] or {}
    out[#out + 1] = {
      id = a.id, fleet_id = r.id, name = a.name or a.spec or r.name,
      state = r.state, thread_id = r.thread_id, parent_id = r.parent_id,
      skills = rec.skills and #rec.skills > 0 and rec.skills or nil,
      skill_sources = bog.skills and bog.skills.sources(rec.skill_provenance), turns = a.turns,
    }
  end
  return ok({ agents = #out > 0 and out or json.array })
end, "the live fleet roster: the scheduler's agents, as GET /fleet's swarm rows")

-- Cancelling a queued job. The serve loop (lua/serveloop.lua) asks cancel_requested
-- before it starts a job (a cancelled job is dropped, and still answered with
-- serve:done {cancelled=true}) and while its turn runs (the turn's actor is
-- killed and its transcript repaired). M.running_job is the job whose turn is
-- in flight, set by the serve loop.
M.cancelled = {}
M.running_job = nil
function M.cancel_job(id)
  if id == nil then return false end
  M.cancelled[tostring(id)] = true
  return true
end
function M.cancel_requested(id) return id ~= nil and M.cancelled[tostring(id)] == true end
function M.forget_job(id) if id ~= nil then M.cancelled[tostring(id)] = nil end end

-- Cancel the running turn: POST /cancel, and any other surface.
function M.cancel()
  if M.running_job then M.cancel_job(M.running_job) end
  bog.cancel = true
  return true
end

M.route("POST", "/cancel", function()
  M.cancel()
  return ok({ cancelled = true })
end, "cancel the running turn / fleet")

-- ---- work -----------------------------------------------------------------
--
-- A prompt over the wire is the same turn the REPL runs. It is queued onto the
-- bus rather than run inline: the handler is called from a uv callback, and a
-- model turn takes minutes -- blocking the loop inside it would stall the very
-- event stream the caller is watching.
--
-- enqueue_prompt is the one way in, shared by POST /prompt and any other
-- surface. opts.sid names the session the turn runs in: the serve loop binds
-- it when the job reaches the front of the queue (lua/threadops.lua), so a
-- prompt queued for one session never runs in whichever session is active by
-- then. Without a sid the turn runs in the active session, as before.
-- -> the job's id, or nil and why when there is no text to run.
function M.enqueue_prompt(text, source, opts)
  if type(text) ~= "string" or text == "" then return nil, "a prompt needs text" end
  opts = opts or {}
  local id = tostring(os.time()) .. "-" .. tostring(math.random(1e6))
  local sid = opts.sid ~= nil and tostring(opts.sid) or nil
  local ev = deferred.attach({ id = id, text = text, source = source or "http",
    sid = sid, thread_id = opts.thread_id, approvals = opts.approvals,
    resume = opts.resume == true or nil, interrupted = opts.interrupted == true or nil }, client_binding)
  -- a trigger's authority envelope rides on the job it queues (BMUX-214)
  if opts.decorate then opts.decorate(ev) end
  bog.events.emit("serve:prompt", ev)
  return id
end

-- enqueue_replay(row): queue the replay of an approved waitpoint (an ask a
-- previous serve process parked, lua/approvals.lua). It runs in turn, in the
-- thread's worktree, like any other job.
function M.enqueue_replay(row)
  local id = "replay-" .. tostring(os.time()) .. "-" .. tostring(math.random(1e6))
  bog.events.emit("serve:prompt", deferred.attach({ id = id, text = "", source = "approvals",
    thread_id = row.thread_id, replay = row }, client_binding))
  return id
end

M.route("POST", "/prompt", function(req)
  local body = body_table(req)
  local text = body.text or body.prompt
  if type(text) ~= "string" or text == "" then
    return err(400, "a prompt needs a `text` field")
  end
  -- A turn never runs in a directory the caller names: threads own their
  -- worktrees (BMUX-145). Refused rather than silently dropped.
  if body.cwd ~= nil then return err(400, "unsupported field `cwd`: open a thread (POST /threads)") end
  if body.thread ~= nil then
    if body.sid ~= nil then return err(400, "`thread` and `sid` are exclusive") end
    if type(body.thread) ~= "string" then return err(400, "`thread` must be a thread id") end
    local id = body.thread
    if not id:match("^t_[2-7a-z]+$") or #id > 40 then return err(400, "invalid thread id") end
    local row = require("threadstore").get(id)
    if not row then return err(404, "no thread " .. id) end
    return require("threadapi").prompt_thread(row, text, { source = "http", approvals = body.approvals })
  end
  if body.session ~= nil and body.sid ~= nil then return err(400, "`session` and `sid` are the same field: send one") end
  local sid = body.sid
  if sid == nil then sid = body.session end
  if sid == "new" then
    -- its row is made now, so the reply can name it; titled as its first turn
    -- would title it, which also keeps a start's empty-session prune off it
    local S = { title = "" }
    local okn, id = pcall(bog.store.sess_create, bog.title_session(S, text),
      -- the serve's, not one the active session was given for itself
      require("threadmodel").process_model())
    if not okn or not id then return err(500, "could not create a session: " .. tostring(id)) end
    bog.events.emit("session:created", { id = id })
    return ok({ accepted = true, id = M.enqueue_prompt(text, "http", { sid = id }), session_id = id })
  end
  if sid ~= nil then
    local n = (type(sid) == "string" and sid:match("^%d+$") or math.type(sid) == "integer") and math.tointeger(tonumber(sid))
    if not n or n < 1 then return err(400, "`sid` must be a session id or \"new\"") end
    -- refused here, not later in the job (BTEAM-63)
    if not bog.store.sess_exists(n) then return err(404, "no session " .. n) end
    sid = n
    -- a session that belongs to a thread is that thread: its turn goes through
    -- the same door (one active turn, no turn while a commit or push runs).
    -- A sid job always resolved asks headlessly; it still does unless the
    -- caller asks to park them.
    local okb, row = pcall(require("threadstore").by_session, sid)
    if okb and row then
      return require("threadapi").prompt_thread(row, text,
        { source = "http", approvals = body.approvals or "headless" })
    end
  end
  return ok({ accepted = true, id = M.enqueue_prompt(text, "http", { sid = sid }), session_id = sid })
end, "queue a prompt as a turn (async; watch /events for the result); `sid` picks the session (or \"new\"), `thread` a thread")

-- ---- pairing: redeem a one-time code for a scoped token (BMUX-217) --------
--
-- `boggart serve pair` prints a link carrying a one-time code. The client
-- sends that code as its bearer to POST /pair, once: it answers a scoped token
-- (shown this once) and the code is gone. Any other bearer gets 400.
M.route("POST", "/pair", function(req)
  if req.scope ~= "pair" or not req.token_id then
    return err(400, "POST /pair takes a pairing code as the bearer (boggart serve pair)")
  end
  local body = body_table(req)
  local label = type(body.label) == "string" and body.label:sub(1, 80) or nil
  local tok, rec = require("servetokens").redeem(req.token_id, label)
  if not tok then return err(410, tostring(rec)) end
  bog.events.emit("serve:paired", { id = rec.id, scope = rec.scope, paired_from = rec.paired_from,
    remote = req.remote })
  return ok({ token = tok, id = rec.id, scope = rec.scope }, 201)
end, "redeem a one-time pairing code (as the bearer) for a scoped token: {label?} -> {token, id, scope}",
  { sensitive = true })

-- ---- webhooks: the inbound trigger ----------------------------------------
--
-- The autonomy story starts here. `POST /hooks/<name>` turns an outside event
-- (a push, an issue, a chat message, a cron service, a home-automation button)
-- into an ordinary boggart event, which `on_event` handlers and the automation
-- table can act on. Coding agents call this a webhook; a business process calls
-- it the start of a flow. Same door.
--
-- Signed hooks (BTEAM-12). A hook with a secret only accepts a body signed
-- with it, GitHub's way: X-Hub-Signature-256: sha256=<hex HMAC-SHA256 of the
-- raw body>. A wrong or missing signature is refused before any event fires,
-- bearer or not, because the secret is the hook's own contract with its
-- sender. A signed request needs no bearer at all (a GitHub webhook cannot
-- send one): lserve.c asks M.hook_signed and lets it through as scope "hook".
-- The secret, first found wins:
--   $BOGGART_HOME/serve/hooks/<name>.secret   that hook only
--   BOGGART_HOOK_SECRET_FILE                  a file, every hook
--   BOGGART_HOOK_SECRET                       every hook
-- A file keeps the secret off command lines and out of unit files.
local function read_secret(path)
  local f = path and io.open(path, "r")
  if not f then return nil end
  local t = f:read("a"); f:close()
  t = t and t:match("^%s*(.-)%s*$")
  return t ~= "" and t or nil
end

function M.hook_secret(name)
  if M.hook_secrets and M.hook_secrets[name] then return M.hook_secrets[name] end
  local s = bog.userdir and read_secret(bog.userdir .. "/serve/hooks/" .. name .. ".secret")
  if s then return s end
  local fpath = os.getenv("BOGGART_HOOK_SECRET_FILE")
  s = fpath and fpath ~= "" and read_secret(fpath)
  if s then return s end
  s = os.getenv("BOGGART_HOOK_SECRET")
  return s ~= nil and s ~= "" and s or nil
end

-- -> true when the body carries a valid signature for this secret
function M.hook_signature_ok(req, secret)
  local sig = req.headers and req.headers["x-hub-signature-256"]
  local hex = type(sig) == "string" and sig:match("^sha256=(%x+)$")
  if not hex or #hex ~= 64 then return false end
  local h = require("hash_c")
  return h.equal(hex:lower(), h.hmac_sha256(secret, req.body or ""))
end

-- lserve.c's signed_hook: may this bearer-less POST /hooks/<name> in?
-- A hook a module owns (lua/slack.lua): its own verify and handler, for a
-- sender that signs some other way than GitHub's.
M.hook_handlers = M.hook_handlers or {}

function M.hook_signed(req)
  local name = type(req.path) == "string" and req.path:match("^/hooks/([%w_%-%.]+)$")
  local own = name and M.hook_handlers[name]
  if own then return (own.verify(req)) == true end
  local secret = name and M.hook_secret(name)
  return secret ~= nil and M.hook_signature_ok(req, secret)
end

-- GitHub names the event in X-GitHub-Event; it becomes hook:github.<event>
-- with the fields a trigger usually keys on lifted out of the payload.
local function github_event(req, body, name, verified)
  local ev = req.headers and req.headers["x-github-event"]
  if type(ev) ~= "string" or not ev:match("^[%w_%-%.]+$") or #ev > 64 then return nil end
  local function field(t, k) return type(t) == "table" and type(t[k]) ~= "table" and t[k] or nil end
  return "hook:github." .. ev, {
    name = name, event = ev, verified = verified,
    delivery = req.headers["x-github-delivery"],
    action = field(body, "action"), ref = field(body, "ref"),
    repository = field(body.repository, "full_name"),
    sender = field(body.sender, "login"),
    body = body, remote = req.remote,
  }
end

M.route("POST", "/hooks/([%w_%-%.]+)", function(req, name)
  local own = M.hook_handlers[name]
  if own then
    local good, why = own.verify(req)
    if not good then return err(401, "hook:" .. name .. ": " .. tostring(why)) end
    return own.handle(req)
  end
  local secret = M.hook_secret(name)
  if secret and not M.hook_signature_ok(req, secret) then
    return err(401, "hook:" .. name .. " needs a valid X-Hub-Signature-256")
  end
  if req.scope == "hook" and not secret then return err(401, "unsigned hook") end
  local body = body_table(req)
  bog.events.emit("hook:" .. name, deferred.attach({ name = name, body = body, raw = req.body,
                                     remote = req.remote, verified = secret ~= nil },client_binding))
  local delivered = { "hook:" .. name }
  local gname, gev = github_event(req, body, name, secret ~= nil)
  if gname then
    bog.events.emit(gname, deferred.attach(gev, client_binding))
    delivered[2] = gname
  end
  return ok({ delivered = "hook:" .. name, events = delivered })
end, "deliver an external event as hook:<name> (and hook:github.<event> for a GitHub delivery); a hook with a secret needs X-Hub-Signature-256")

-- ---- triggers: schedules and event bindings -------------------------------
--
-- The autonomy surface. A trigger names an occasion ("every 300s", "09:00",
-- "hook:push") and what to do about it; lua/triggers.lua owns the table and the
-- single uv timer that drives it.

M.route("GET", "/triggers", function()
  return ok({ triggers = require("triggers").status() })
end, "scheduled and event-bound triggers")

M.route("POST", "/triggers", function(req)
  local body = body_table(req)
  if type(body.name) ~= "string" or body.name == "" then
    return err(400, "a trigger needs a `name`")
  end
  if type(body.when) ~= "table" then
    return err(400, "a trigger needs a `when`: {every=n} | {at=\"09:00\"} | {on=\"hook:x\"}")
  end
  local T = require "triggers"
  -- where the prompt runs (BMUX-214): {thread=id} | {new_thread={repo,...}};
  -- none runs it in the trigger's own thread-less session
  if body.target ~= nil then
    local tg, why = T.check_target(body.target)
    if not tg then return err(400, why) end
    if tg.thread and not require("threadstore").get(tg.thread) then return err(404, "no thread " .. tg.thread) end
  end
  if type(body.run) == "table" then
    local spec, why = require("triggerrun").check(body.run, body.when)
    if not spec then return err(400, why) end
    if body.target ~= nil then return err(400, "a command runs in run.repo and takes no `target`") end
    if sys.stat(spec.repo) ~= "dir" then return err(400, "run.repo is not a directory on this machine") end
  end
  local t = T.add(body.name, body.when, body.run, { enabled = body.enabled ~= false,
    authority_binding=client_binding, restrictions=deferred.capture(client_binding), target = body.target })
  return ok({ trigger = { name = t.name, when = t.when, enabled = t.enabled,
                          next_at = t.next_at, target = t.target } }, 201)
end, "create or replace a trigger: {name, when, run, enabled?, target?={thread=id}|{new_thread={repo, title?, "
  .. "base?, model?}}}; no target runs in the trigger's own thread-less session; run={command=\"review\"|\"build\", "
  .. "repo, github=\"owner/name\", args?, label?, forks?, timeout_s?} starts that command on a signed GitHub delivery")

M.route("POST", "/triggers/([%w_%-%.]+)/fire", function(req, name)
  local T = require "triggers"
  if not T.list[name] then return err(404, "no trigger called " .. name) end
  local t = T.list[name]
  local fired, why = T.fire(name, deferred.attach({ manual = true },client_binding))
  if not fired and type(t.run) == "table" then return err(409, name .. ": " .. tostring(why or t.last_error or "it is turned off")) end
  return ok({ fired = name })
end, "fire a trigger now, by hand")

M.route("DELETE", "/triggers/([%w_%-%.]+)", function(req, name)
  local T = require "triggers"
  if not T.remove(name) then return err(404, "no trigger called " .. name) end
  return ok({ removed = name })
end, "delete a trigger")

-- Host-configured workflow names: clients select a binding, never submit code,
-- a registry, a provider closure or an authority object.
M.route("GET", "/workflows", function()
  local w=require("triggers").workflows
  return ok({workflows=w and w:status() or {},declared=require("workflow_bindings").list()})
end,"host workflow bindings, their declarations and durable occurrence status")
-- Declaring a binding (BRAIN-35): names and timing only. The host supplies the
-- project's open learning registry and this client's own live authority, so a
-- narrow token can only declare a binding that runs as narrowly as it could.
M.route("POST", "/workflows", function(req)
  if not client_binding then return err(503,"workflow bindings unavailable") end
  local b=body_table(req)
  b.authority_binding=client_binding
  local d,why=require("workflow_bindings").declare(b)
  if not d then
    local code=why and why.code or "binding_invalid"
    return err(code=="learning_registry_unavailable" and 404 or 400,code)
  end
  return ok({declared=d},201)
end,"declare a workflow binding: {id?, workflow, project, schedule?={every}|{at, weekdays?}|{cron}|{rrule}, "
  .."timezone?, on?=\"hook:x\", misfire?, overlap?, lease?, deadline_s?, context?={plain inputs}}; runs with this client's authority")
M.route("DELETE", "/workflows/([%w_%-%.]+)", function(req,name)
  local okv,why=require("workflow_bindings").forget(name)
  if not okv then return err(404,why and why.code or "binding_missing") end
  return ok({forgotten=name})
end,"forget a declared workflow binding; it is paused and not rebound at the next start")
M.route("POST", "/workflows/([%w_%-%.]+)/run", function(req,name)
  local w=require("triggers").workflows
  if not w then return err(503,"workflow bindings unavailable") end
  local event=deferred.attach({},client_binding)
  local job,why=w:enqueue(name,require("evidence").id("control-occasion"),"named",event)
  if not job then return err(409,why and why.code or "workflow unavailable") end
  return ok({accepted=true,occurrence=job.occurrence},202)
end,"queue a named workflow using current pinned registry admission")
M.route("GET", "/workflows/([%w_%-%.]+)/preview", function(req,name)
  local w=require("triggers").workflows
  local value=w and w:preview(name)
  if not value then return err(404,"workflow binding unavailable") end
  return ok(value)
end,"effect-free schedule preview")
M.route("POST", "/workflows/([%w_%-%.]+)/pause", function(req,name)
  local w=require("triggers").workflows
  local value=w and w:pause(name,body_table(req).paused~=false)
  if not value then return err(404,"workflow binding unavailable") end
  return ok({paused=body_table(req).paused~=false})
end,"pause or resume future workflow admissions")

M.route("POST", "/workflows/([%w_%-%.]+)/cancel", function(req,name)
  local w=require("triggers").workflows
  local body=body_table(req)
  if type(body.occurrence)~="string" then return err(400,"occurrence required") end
  local value=w and w:cancel(name,body.occurrence)
  if not value then return err(404,"occurrence unavailable") end
  return ok({cancel_requested=true})
end,"cancel a queued or executing workflow occurrence")

-- Learned workflows (BRAIN-36): the same read model the Library draws, so the
-- CLI and Studio agree on status and cost. Actions call registry methods, which
-- keep their own CAS, mode and authority checks; nothing here touches SQLite.
local function learning(project)
  local r=require("learning.inspect").find(project)
  if not r then return nil,err(404,"no learning registry open for project "..project) end
  return r
end
local function learning_result(value,why)
  if not value then return err(409,why and why.code or "refused") end
  return ok(value)
end
M.route("GET", "/learning", function()
  return ok({workflows=require("learning.inspect").list()})
end,"learned workflows: mode, active version, cost verdict")
M.route("GET", "/learning/([%w_%-%.]+)/([%w_%-%.]+)", function(req,project,id)
  local r,e=learning(project);if not r then return e end
  local okv,s=pcall(require("learning.inspect").summary,r,id)
  if not okv then return err(404,type(s)=="table" and s.code or tostring(s)) end
  local q=parse_query(req.query)
  if q.format=="text" then return 200,require("learning.inspect").render(s),{content_type="text/plain; charset=utf-8"} end
  return ok(s)
end,"one learned workflow: versions, costs, savings, pinned runs, history")
M.route("GET", "/learning/([%w_%-%.]+)/([%w_%-%.]+)/source", function(req,project,id)
  local r,e=learning(project);if not r then return e end
  local q=parse_query(req.query)
  local I=require("learning.inspect")
  local okv,v=pcall(function()
    if q.compare then return I.compare(r,id,q.compare,q.version) end
    return I.source(r,id,q.version)
  end)
  if not okv then return err(404,type(v)=="table" and v.code or tostring(v)) end
  return ok(v)
end,"a version's Lua source with its steps, or ?compare=<a>&version=<b> for a diff")
M.route("POST", "/learning/([%w_%-%.]+)/([%w_%-%.]+)/mode", function(req,project,id)
  local r,e=learning(project);if not r then return e end
  return learning_result(require("learning.inspect").set_mode(r,id,body_table(req).mode))
end,"set mining/promotion mode: auto, review or off")
M.route("POST", "/learning/([%w_%-%.]+)/([%w_%-%.]+)/disable", function(req,project,id)
  local r,e=learning(project);if not r then return e end
  local b=body_table(req)
  if type(b.version)~="string" then return err(400,"version required") end
  return learning_result(require("learning.inspect").disable(r,id,b.version,b.reason))
end,"disable a version; runs that would resolve to it are refused")
M.route("POST", "/learning/([%w_%-%.]+)/([%w_%-%.]+)/rollback", function(req,project,id)
  local r,e=learning(project);if not r then return e end
  local b=body_table(req)
  return learning_result(require("learning.inspect").rollback(r,id,b.version))
end,"roll back to a version (default: the previous one)")
M.route("POST", "/learning/([%w_%-%.]+)/([%w_%-%.]+)/qualify", function(req,project,id)
  local r,e=learning(project);if not r then return e end
  local b=body_table(req)
  if type(b.version)~="string" then return err(400,"version required") end
  if type(b.plan)~="string" then return err(400,"plan required: one of the host's registered qualification plans") end
  local record,why=require("learning.inspect").qualify(r,id,b.version,b.plan)
  if not record then
    local code=why and why.code or "refused"
    return err(code=="qualification_plan_unavailable" and 404 or 409,code)
  end
  return ok({qualification=record})
end,"run a host-registered production qualification plan on a version: {version, plan}")

-- ---- threads: the shared thread contract (docs/serve-threads-api.md) ------
require("threadapi").install(M)
require("approvals").install(M)
require("webpush").install(M)
require("waitpoint").install(M)
require("handoff").install(M)
require("teamhub").install(M)
-- the chat services, each on its /hooks/<name> (lua/chatsurface.lua)
for _, name in ipairs({ "slack", "telegram", "dingtalk" }) do require(name).install(M) end
-- token usage and estimated cost (BMUX-212, lua/usage.lua)
require("usage").install(M)
-- the browser verbs on the control socket (BMUX-50, lua/browser.lua)
require("browser").install(M)

-- ---- MCP over Streamable HTTP (lua/mcpserve.lua, BTEAM-58) ----------------
--
-- The same dispatcher as `boggart mcp`, one JSON-RPC message per POST, behind
-- this server's bearer token like every other route (dispatch above answers
-- 401 first). The allow-list is the read-only default plus
-- BOGGART_MCP_ALLOW and config.mcp_serve.allow; gated tools follow the
-- headless rules of this serve process. boggart_run queues a turn here
-- (the loop cannot run one inside a request) and the route below waits for
-- it off the loop; boggart_approve answers the inbox.
--
-- POST /mcp serves the profile BOGGART_MCP_PROFILE names (default: the
-- allow-list above); POST /mcp/code always serves the code profile (exec,
-- wait, cancel, end_task, show_required_actions; BBONE-108), so one serve
-- offers both without a restart. A code-mode run is an actor on this loop,
-- so it goes on between requests; an exec or wait whose run is still going
-- holds its reply up to wait_ms (lua/mcpcode.lua http_hold).
local mcp_ctx, mcp_code_ctx
local function mcp_context()
  if not mcp_ctx then
    local S = require("mcpserve")
    local env_allow = os.getenv("BOGGART_MCP_ALLOW")
    local o = { transport = "http", allow = (env_allow and env_allow ~= "") and { env_allow } or {} }
    local prof = os.getenv("BOGGART_MCP_PROFILE")
    if prof and prof ~= "" and not S.apply_profile(o, prof) then
      bog.log("BOGGART_MCP_PROFILE=" .. prof .. " is not a profile; serving the default on /mcp")
    end
    mcp_ctx = S.context(o)
  end
  return mcp_ctx
end
local function mcp_code_context()
  if not mcp_code_ctx then
    mcp_code_ctx = require("mcpserve").context(require("mcpserve").apply_profile({ transport = "http" }, "code"))
  end
  return mcp_code_ctx
end

-- boggart_run over HTTP answers with the turn's answer (BTEAM-67). The tool
-- queues the job (the loop cannot run a turn inside a request); this route
-- then holds the reply (src/lserve.c "defer") until serve:done names the job
-- (for a prompt queued behind an older one, the job of the turn that sends it),
-- or until the wait runs out, when it answers the queued result: the job id
-- and how to follow it. The default wait is under the 60 s an MCP client
-- (src/lmcp.c) gives one request, so a boggart delegating to another gets the
-- answer or the job id, never its own timeout. wait_s = 0 answers at once.
M.MCP_RUN_WAIT_S = tonumber(os.getenv("BOGGART_MCP_RUN_WAIT_S") or "") or 50
M.MCP_RUN_WAIT_MAX_S = 3600

local function run_wait_s(msg)
  if type(msg) ~= "table" or msg.method ~= "tools/call" or type(msg.params) ~= "table"
    or msg.params.name ~= "boggart_run" then return nil end
  local a = type(msg.params.arguments) == "table" and msg.params.arguments or {}
  local w = tonumber(a.wait_s) or M.MCP_RUN_WAIT_S
  return math.max(0, math.min(w, M.MCP_RUN_WAIT_MAX_S))
end

local function await_run(reply, r, sc, wait)
  local uv = require("uv")
  local sub, started, timer
  local function finish(msg)
    if sub then pcall(bog.events.off, sub); sub = nil end
    if started then pcall(bog.events.off, started); started = nil end
    if timer then pcall(uv.timer_stop, timer); pcall(uv.close, timer); timer = nil end
    pcall(reply.send, reply, 200, json.encode(msg), { content_type = "application/json" })
  end
  if not sc.job_id then
    started = bog.events.on("thread:turn_start", function(_, d)
      local t = type(d) == "table" and type(d.turn) == "table" and d.turn or {}
      if d.thread_id == sc.thread_id and t.item == sc.item_id then sc.job_id = t.id end
    end, { desc = "POST /mcp boggart_run waits for follow-up " .. tostring(sc.item_id), source = "control" })
  end
  sub = bog.events.on("serve:done", function(_, d)
    if type(d) ~= "table" or sc.job_id == nil or d.id ~= sc.job_id then return end
    local done = d.ok == true
    local answer = type(d.text) == "string" and d.text or ""
    local why = not done and (d.cancelled and "cancelled" or tostring(d.result or "the turn failed")) or nil
    local out = { ok = done, answer = answer, job_id = sc.job_id,
      session_id = d.session_id or sc.session_id or json.null, thread_id = sc.thread_id,
      cancelled = d.cancelled or nil, error = why }
    finish({ jsonrpc = "2.0", id = r.id, result = {
      content = { { type = "text", text = done and (answer ~= "" and answer or "(no text)") or ("Tool error: " .. why) } },
      structuredContent = out, isError = not done } })
  end, { desc = "POST /mcp boggart_run waits for " .. tostring(sc.job_id or sc.item_id), source = "control" })
  timer = uv.new_timer()
  uv.timer_start(timer, math.max(1, math.floor(wait * 1000)), 0, function()
    sc.still_running, sc.waited_s = true, wait
    r.result.content = { { type = "text", text = (sc.job_id and "still running" or "still queued") .. " after "
      .. tostring(wait) .. "s as " .. (sc.job_id and "job " or "follow-up ")
      .. tostring(sc.job_id or sc.item_id) .. "; follow it with boggart_sessions and boggart_transcript" } }
    finish(r)
  end)
  return "defer"
end

-- One code-mode POST: answered at once, or held while its run goes on.
local function mcp_code_post(req, ctx)
  ctx.caller = require("approvals").decider(req)   -- whose run an exec starts (lua/mcpcode.lua)
  ctx.client_session = req.headers and req.headers["mcp-session-id"] or nil   -- and which of their clients asks
  -- a client in a server pane works where it was started, not where we were
  local pane = M.panes and M.panes.code:of(req.token_id)
  ctx.workspace = pane and pane.cwd or nil
  local r = require("mcpserve").handle_line(req.body or "", ctx, nil)
  if r == nil then return 202, "", { content_type = "application/json" } end
  if type(req.reply) == "userdata" then
    local okm, msg = pcall(json.decode, req.body or "")
    local reply = req.reply
    if okm and require("mcpcode").http_hold(ctx, msg, r, function(held)
      pcall(reply.send, reply, 200, json.encode(held), { content_type = "application/json" })
    end) then return "defer" end
  end
  local hd = { content_type = "application/json" }
  if type(r.result) == "table" and r.result.protocolVersion then hd.mcp_session_id = serve.token(16) end   -- initialize
  return 200, json.encode(r), hd
end

M.route("POST", "/mcp/code", function(req)
  return mcp_code_post(req, mcp_code_context())
end, "MCP code mode (Streamable HTTP): exec, wait, cancel, end_task, show_required_actions")

for _, path in ipairs({ "/mcp/code", "/mcp" }) do
  M.route("DELETE", path, function()
    return err(405, "an MCP session here holds nothing to end; a run ends with end_task or cancel")
  end, "MCP: a session is not ended by its client (405, as the transport allows)")
end

-- those runs, listed, read and stopped: GET /runs, GET /runs/:id,
-- POST /runs/:id/cancel (BBONE-175)
require("mcpcode").install(M, function()
  local out = { mcp_code_ctx }
  if mcp_ctx and mcp_ctx.code_mode then out[#out + 1] = mcp_ctx end
  return out
end)

-- the tools agents saved, private and shared: GET /tools/saved, its revisions
-- and their diffs, POST .../publish (BBONE-180)
require("savedtools").install(M)

-- the invocation log, read-only: GET /trace, GET /trace/:id (BBONE-181)
require("invocation_log").install(M)

M.route("POST", "/mcp", function(req)
  local ctx = mcp_context()
  if ctx.code_mode then return mcp_code_post(req, ctx) end
  ctx.decided_by = require("approvals").decider(req)   -- for boggart_approve, which answers inside this call
  local r = require("mcpserve").handle_line(req.body or "", ctx, nil)
  if r == nil then return 202, "", { content_type = "application/json" } end
  local sc = type(r.result) == "table" and not r.result.isError and r.result.structuredContent
  if type(sc) == "table" and sc.accepted and (sc.job_id or sc.item_id) and type(req.reply) == "userdata" then
    local okm, msg = pcall(json.decode, req.body or "")
    local wait = okm and run_wait_s(msg)
    if wait and wait > 0 then return await_run(req.reply, r, sc, wait) end
  end
  return 200, json.encode(r), { content_type = "application/json" }
end, "MCP (Streamable HTTP): one JSON-RPC message per POST; the allow-listed tools and boggart_*")

M.route("GET", "/mcp", function()
  return err(405, "this MCP endpoint sends no server-initiated stream; POST JSON-RPC to /mcp")
end, "MCP: no server-initiated stream (405, as the transport allows)")

-- ---- the MCP servers this serve is a client of (BPROJ-11/12, BMUX-224) -----
-- GET /mcp itself belongs to the transport above (405: no server stream), so
-- the list lives one level down. Names, sources, state, transport and
-- command or URL (no query); never an env or header value.
M.route("GET", "/mcp/servers", function()
  local rows = bog.mcphost and bog.mcphost.servers() or {}
  return 200, json.encode({ servers = rows }), { content_type = "application/json" }
end, "MCP servers boggart is a client of: name, source, state, tools, reason (no env/header values)")

M.route("POST", "/mcp/servers/([%w_%-]+)/(%a+)", function(req, name, verb)
  if not bog.mcphost then return err(503, "the MCP host is not loaded") end
  -- A connect waits on the server and dropping one waits on its process, so
  -- these run off the loop: the answer is the same, held until it is known.
  if verb == "reconnect" then
    return require("threadapi").offloop_route(req, "mcp:reconnect", function()
      local names, why = bog.mcphost.reconnect(name)
      if not names then return err(502, tostring(why)) end
      return 200, json.encode({ name = name, state = "connected", tools = #names }),
        { content_type = "application/json" }
    end)
  elseif verb == "approve" or verb == "deny" then
    return require("threadapi").offloop_route(req, "mcp:" .. verb, function()
      local ok, names, why = bog.mcphost.decide(name, verb)
      if not ok then return err(404, tostring(names)) end
      local st = verb == "deny" and "denied" or (names and "connected" or "down")
      return 200, json.encode({ name = name, state = st, tools = names and #names or nil,
        reason = (not names and verb == "approve") and tostring(why) or nil }),
        { content_type = "application/json" }
    end)
  elseif verb == "auth" then
    -- OAuth sign-in (BBONE-151), answered at once: the URL to open, or with
    -- {"device": true} the code to enter. The loopback redirect reaches only a
    -- browser on the machine serve runs on; from elsewhere use the device
    -- grant. The event "mcp:auth" says when it finished and whether the
    -- server connected.
    local okb, b = pcall(json.decode, req.body ~= "" and req.body or "{}")
    b = okb and type(b) == "table" and b or {}
    local h, why = bog.mcphost.start_auth(name, { device = b.device == true })
    if not h then return err(400, tostring(why)) end
    return 202, json.encode({ name = name, state = "signing-in", authorize_url = h.authorize_url,
      user_code = h.user_code, verification_uri = h.verification_uri }),
      { content_type = "application/json" }
  elseif verb == "logout" then
    local cli = require("mcpcli")
    local spec, why = cli.oauth_server(name)
    if not spec then return err(404, tostring(why)) end
    local had, revoked, failed = require("mcpoauth").logout(spec.url)
    if had == nil then return err(500, tostring(revoked)) end
    pcall(bog.mcphost.signed_out, name)
    return 200, json.encode({ name = name, state = "signed-out", was_signed_in = had,
      revoked = revoked, revocation_failed = (#failed > 0) and failed or nil }),
      { content_type = "application/json" }
  end
  return err(404, "unknown verb: " .. verb .. " (reconnect, approve, deny, auth, logout)")
end, "POST /mcp/servers/:name/reconnect|approve|deny|auth|logout (approve: a repository's .mcp.json server;"
  .. " auth: OAuth sign-in, {\"device\":true} for a code)")

-- ---- the event stream -----------------------------------------------------

--
-- Every frame carries `id: <epoch>-<seq>`. The last RING frames are kept, so
-- a client that reconnects with Last-Event-ID (an EventSource does this on
-- its own; ?last_event_id= works too) gets what it missed. When the id is
-- older than the ring, or from an earlier serve (another epoch), it first
-- gets `event: gap` and then everything still held. ?topics=a:*,b:x keeps
-- only events matching one of the comma-separated globs (BTEAM-24).
--
-- A client with neither stays on the shared global channel. A client with
-- either, or with a read-scoped token, gets a channel of its own: the bridge sends to it separately, and
-- its replay runs one loop turn after the stream opens (it cannot be written
-- before C has upgraded the connection). Until then it is "pending": live
-- events only go to the ring, and the replay sends them in order.
M.RING, M.RING_BYTES = 1024, 8 * 1024 * 1024   -- frames, and bytes held at most
local ring, ring_seq, ring_bytes, epoch = {}, 0, 0, nil
local filtered = {}            -- channel -> { rx = {patterns}|nil, pending = bool, read = bool }
-- Events a read-scoped token never gets, live or replayed: a command's whole
-- output as it runs. It still gets tool:result with its preview (BMUX-306).
M.WITHHELD_READ = { ["tool:output"] = true, ["run:output"] = true }
local next_channel = 0

local function topics_rx(spec)
  if type(spec) ~= "string" or spec == "" then return nil end
  local rx = {}
  for raw in spec:gmatch("[^,]+") do
    local g = raw:match("^%s*(.-)%s*$")
    if g ~= "" then rx[#rx + 1] = bog.events.glob(g) end
  end
  return #rx > 0 and rx or nil
end

local function wanted(c, name)
  local rx = c.rx
  if c.read and M.WITHHELD_READ[name] then return false end
  if not rx then return true end
  for _, p in ipairs(rx) do if name:match(p) then return true end end
  return false
end

local function send(channel, rec)
  pcall(function() M.server:broadcast(rec.name, rec.payload, channel, epoch .. "-" .. rec.seq) end)
end

-- One loop turn after the stream opened: send what the client missed.
local function replay(channel, last)
  local c = filtered[channel]
  if not c or not M.server then return end
  if M.server:clients(channel) == 0 then filtered[channel] = nil; return end
  local oldest = ring[1] and ring[1].seq or ring_seq + 1
  local from = c.from_seq
  if last then
    local le, ls = last:match("^(%x+)%-(%d+)$")
    ls = tonumber(ls)
    if le ~= epoch or not ls or ls > ring_seq then
      local okg, gap = pcall(json.encode, { event = "gap", reason = "unknown or earlier-serve id",
        last_event_id = last, resumed_from = epoch .. "-" .. oldest })
      if okg then pcall(function() M.server:broadcast("gap", gap, channel) end) end
      from = oldest - 1
    elseif ls < oldest - 1 then
      local okg, gap = pcall(json.encode, { event = "gap", reason = "older than the replay ring",
        last_event_id = last, missed = oldest - 1 - ls, resumed_from = epoch .. "-" .. oldest })
      if okg then pcall(function() M.server:broadcast("gap", gap, channel) end) end
      from = oldest - 1
    else
      from = ls
    end
  end
  for _, rec in ipairs(ring) do
    if rec.seq > from and wanted(c, rec.name) then send(channel, rec) end
  end
  c.pending = false
end

M.route("GET", "/events", function(req)
  local q = parse_query(req.query)
  local rx = topics_rx(q.topics)
  local last = (req.headers and req.headers["last-event-id"]) or q.last_event_id
  if last == "" then last = nil end
  local read = req.scope == "read"
  if not rx and not last and not read then return "stream" end
  if type(last) == "string" and #last > 64 then return err(400, "Last-Event-ID too long") end
  next_channel = next_channel + 1
  local channel = "events:" .. next_channel
  filtered[channel] = { rx = rx, pending = true, from_seq = ring_seq, read = read }
  local t = require("uv").new_timer()
  t:start(0, 0, function() t:close(); replay(channel, last) end)
  return "stream", channel
end, "server-sent events: everything on the bus, live; ?topics=glob,glob filters, Last-Event-ID (or ?last_event_id=) replays")

-- ---------------------------------------------------------------------------
-- the bridge: bus/events -> SSE
-- ---------------------------------------------------------------------------
--
-- One subscription, forwarded to every attached client. Registered once and
-- kept for the life of the server so a reconnecting client does not multiply
-- handlers.
--
-- Control routes run as invocations named control:<METHOD>:<path>, so every
-- poll of /fleet or /health would put a tool:* frame on every stream. Those
-- stay off the stream unless start{trace_routes=true} or
-- BOGGART_SERVE_TRACE_ROUTES=1 asks for them (BTEAM-24).
local bridge_handle = nil

local function install_bridge()
  if bridge_handle then return end
  ring, ring_seq, ring_bytes, filtered = {}, 0, 0, {}
  epoch = serve.token(4)
  bridge_handle = bog.events.on("*", function(name, data)
    if not M.server then return end
    if not M.trace_routes and name:sub(1, 5) == "tool:" and type(data) == "table"
      and type(data.name) == "string" and data.name:sub(1, 8) == "control:" then return end
    local okj, payload = pcall(json.encode, {
      event = name,
      at = os.time(),
      data = (type(data) == "table") and bog.events.recorded(data) or { value = tostring(data) },
    })
    if not okj then return end
    ring_seq = ring_seq + 1
    local rec = { seq = ring_seq, name = name, payload = payload }
    ring[#ring + 1] = rec
    ring_bytes = ring_bytes + #payload
    while #ring > M.RING or (ring_bytes > M.RING_BYTES and #ring > 1) do
      ring_bytes = ring_bytes - #table.remove(ring, 1).payload
    end
    send("", rec)
    for channel, c in pairs(filtered) do
      if not c.pending then
        if M.server:clients(channel) == 0 then filtered[channel] = nil
        elseif wanted(c, name) then send(channel, rec) end
      end
    end
  end, { desc = "serve: mirror events to SSE clients", source = "serve.lua" })
end

local function remove_bridge()
  if bridge_handle then bog.events.off(bridge_handle); bridge_handle = nil end
end

-- ---------------------------------------------------------------------------
-- lifecycle
-- ---------------------------------------------------------------------------

-- start{ host=, port=, token= } -> server, url
-- Generate a token for every ordinary listener. Unauthenticated loopback
-- requires the explicit trusted_local profile, checked again in C.
require('terminal.routes').install(M)
require('bmux.server').install(M)
require('bmux.agentserver').install(M)

M.TOKEN_LOOK_MS = 2000       -- how often an open connection's token is looked at again

function M.start(opts)
  opts = opts or {}
  if M.server then return M.server end
  assert(not opts.session or type(opts.session)=='string'and #opts.session>0 and #opts.session<=4096
    and utf8.len(opts.session)and not opts.session:find('[%z\1-\31\127]'),'invalid saved session name')
  local host = opts.host or os.getenv("BOGGART_SERVE_HOST") or "127.0.0.1"
  local port = tonumber(opts.port or os.getenv("BOGGART_SERVE_PORT")) or 0
  local token = opts.token or os.getenv("BOGGART_SERVE_TOKEN")
  -- a fixed token kept in a file (`boggart service`, BMUX-218): read here so
  -- it is never on a command line or in a unit file. A named file that cannot
  -- be read stops the start rather than falling back to a random token.
  local token_path = os.getenv("BOGGART_SERVE_TOKEN_FILE")
  if token == nil and token_path and token_path ~= "" and not opts.socket then
    local f = io.open(token_path, "r")
    local t = f and f:read("l"); if f then f:close() end
    t = t and t:match("^%s*(%S+)%s*$")
    if not t or #t < 16 then return nil, "BOGGART_SERVE_TOKEN_FILE " .. token_path .. " holds no token (16+ characters)" end
    token = t
  end
  if token == nil and not opts.socket and opts.profile ~= "trusted_local" then
    token = serve.token(24)   -- C: real entropy, not math.random
  end

  M.hook_secrets = opts.hook_secrets
  M.trace_routes = opts.trace_routes == true or os.getenv("BOGGART_SERVE_TRACE_ROUTES") == "1"
  local capabilities=opts.capabilities or {"*"}
  local policy,policy_error=require("policy").compile{{id="control-client",revision=1,
    capabilities={allow=capabilities}}}
  if not policy then return nil,policy_error end
  scoped_client=not (#capabilities==1 and capabilities[1]=="*")
  client_binding=opts.binding_id or "control:default"
  local client_state={mode="auto",guards=false,policy=policy}
  deferred.register(client_binding,client_state)
  client_context=invocation.context({state=client_state})
  local terminals=require('terminal.registry').new(opts.terminal_limits)
  M.starting=true
  local srv, why = serve.listen{
    host = host, port = port, socket=opts.socket, token = token, profile=opts.profile,
    -- a socket's peer is its owner unless it is in the sandbox (src/ljail.c)
    owner_dir = opts.socket and bog.userdir and (require("uv").fs_realpath(bog.userdir) or bog.userdir) .. "/serve" or nil,
    -- scoped, revocable tokens and pairing codes (BMUX-217); their hashes live
    -- in $BOGGART_HOME/serve/tokens.json. A socket needs no token, but one
    -- that is shown there still says whose request it is and what it may do.
    verify = (token or opts.socket) and opts.scoped_tokens ~= false and function(bearer)
      local okv, id, scope = pcall(require("servetokens").verify, bearer)
      if okv and id then return id, scope end
      return nil
    end or nil,
    signed_hook = token and function(req)
      local okv, yes = pcall(M.hook_signed, req)
      return okv and yes == true
    end or nil,
    handler = function(req)
      if M.starting or M.stopping then return 503,json.encode{error='server session is starting or stopping'},{content_type='application/json'}end
      local okd, a, b, c = pcall(dispatch, req)
      if not okd then
        return 500, json.encode({ error = tostring(a) }),
               { content_type = "application/json" }
      end
      return a, b, c
    end,
  }
  if not srv then M.starting=false;return nil, why end
  local url = opts.socket and 'http://localhost' or string.format("http://%s:%d", host, srv:port())
  M.revoked, M.served_url = nil, url
  M.socket_path = opts.socket and (opts.socket:sub(1, 1) == "/" and opts.socket or uv_cwd() .. "/" .. opts.socket) or nil
  -- Before any request is answered (the handler still refuses with 503 while
  -- M.starting is set), so an extension can add its routes or mounts and know
  -- they exist for the first request. The payload carries live objects, not
  -- data: it is for in-process handlers, and the SSE bridge is not up yet.
  bog.events.emit("serve:starting", { control = M, server = srv, url = url })
  -- after serve:starting, which may have added mounts
  srv:set_public(public_prefixes())
  M.terminals=terminals
  M.layout=require('bmux.server').new(terminals,srv)
  M.server, client_token = srv, token
  require('terminal.push').new(terminals,srv,(opts.terminal_limits or {}).push)
  M.fleet=require('bmux.agents').new(terminals,srv,M.layout.host_id,{executable=opts.agent_executable,max_clients=opts.agent_clients})
  -- agent ids stay in one space per saved session or endpoint across restarts
  -- (BMUX-143), before the journal restores agents under their old ids. An
  -- ephemeral port names no endpoint: two such servers would share a space
  -- and mint the same ids, so they keep a random prefix.
  local identity=opts.session and 'session:'..opts.session or opts.socket and 'socket:'..opts.socket
    or port~=0 and ('tcp:'..host..':'..port)or nil
  if identity then pcall(M.fleet.registry.persist,M.fleet.registry,'bmux.fleet.identity.v1:'..identity)
  else M.fleet.registry.identity_key=nil end
  -- the serve session and the scheduler's actors on the same roster (BMUX-161)
  require('roster').install(M,M.fleet.registry)
  -- OS notifications when an agent starts needing you, and attention cleared
  -- once its pane is in front of you (BMUX-42); BOGGART_NOTIFY=off silences
  M.attention=require('bmux.attention').install(M,{sink=opts.notify_sink or require('notifier').default_sink(),inbox_after=opts.notify_inbox_after})
  -- the same asks to a browser whose page is closed, once one has subscribed
  require("webpush").start{at=M.socket_path and "socket:"..M.socket_path or "port:"..srv:port(),after=opts.notify_inbox_after}
  if opts.session then M.journal=require('bmux.journal').new(M,opts.session)end
  M.starting=false
  M.cancelled, M.running_job = {}, nil
  M.install_git_probe()
  require("threadapi").start({ auto_cleanup = opts.auto_cleanup })
  install_bridge()
  require("approvals").start()
  -- A socket or an event stream outlives the request that was checked. When its
  -- token is revoked, or is a principal's that may no longer act, it ends too.
  local looks = require("uv").new_timer()
  looks:unref()
  looks:start(M.TOKEN_LOOK_MS, M.TOKEN_LOOK_MS, function()
    pcall(function()
      for _, id in ipairs(srv:open_tokens()) do
        local okl, live = pcall(require("servetokens").live, id)
        if not (okl and live) and not require("teamhub").streams_to(id) then srv:ws_revoke(id) end
      end
    end)
  end)
  M.token_looks = looks
  -- A generated TCP token is the only key to this listener: write it where a
  -- local client can read it (0600 in a 0700 directory) and remove it on stop.
  -- A token the caller supplied is theirs to keep, and a unix socket needs none.
  -- Beside it, <port>.host records the host it is bound to, so a client
  -- attaches the token only to the listener that wrote it (host AND port,
  -- BMUX-228). The token file stays the bare token: scripts read it as is.
  if token and not opts.token and not os.getenv("BOGGART_SERVE_TOKEN") and not opts.socket and bog.userdir then
    local dir = bog.userdir .. "/serve"
    pcall(sys.mkdir_p, dir)
    pcall(sys.chmod, dir, 448)            -- 0700
    local path = dir .. "/" .. tostring(srv:port()) .. ".token"
    os.remove(path)
    local f = io.open(path, "w")
    if f then
      pcall(sys.chmod, path, 384)         -- 0600, before the token is written
      f:write(token, "\n"); f:close()
      token_file = path
      local hpath = dir .. "/" .. tostring(srv:port()) .. ".host"
      os.remove(hpath)
      local hf = io.open(hpath, "w")
      if hf then
        pcall(sys.chmod, hpath, 384)
        hf:write(tostring(host), "\n"); hf:close()
        host_file = hpath
      end
    end
  end
  -- Pane context for server terminals (BMUX-179): `boggart ctl` and
  -- `boggart thread` work inside a serve pane. Optional: a host that cannot
  -- make its private socket still serves terminals, just without ctl.
  if opts.panes ~= false then
    local sock = opts.socket
    if sock and sock:sub(1,1) ~= "/" then sock = uv_cwd() .. "/" .. sock end
    local panes, perr = require('bmux.panes').new{terminals=terminals,
      serve_socket=sock, serve_url=not sock and url or nil,
      layout=function() return M.layout end,
      -- a Fleet launch's own terminal is listed already (BMUX-337): by which id
      owned=function(entry)
        local fleet = M.fleet
        if not fleet then return false end
        for _, s in pairs(fleet.sessions) do if s.entry == entry then return s.rec.id end end
        return false
      end,
      jailed=function(entry)
        for _, s in pairs(M.fleet and M.fleet.sessions or {}) do
          if s.entry == entry then return s.sandbox ~= nil and s.sandbox.mode ~= "off" end
        end
        return false
      end,
      code_client=function(entry, pid) return M.fleet ~= nil and M.fleet:code_client(entry, pid) end,
      code_ended=function(id) if M.stop_caller_runs then M.stop_caller_runs(id) end end}
    M.panes = panes
    M.fleet.pane_socket = panes and panes.socket
    if not panes then bog.events.emit("serve:panes_unavailable", { error = tostring(perr) }) end
  end
  -- presets.json is read on every GET /models, so an edit (by hand, or an
  -- /endpoint save in another boggart) is already live; what a client cannot
  -- know is when to ask again. models:changed tells attached clients, from a
  -- watcher on the file rather than a timer that stats it (BSWARM-51).
  if sys.watch and not M.presets_watch then
    local okp, ppath = pcall(function() return require("presets").path() end)
    if okp and ppath then
      M.presets_watch = sys.watch(ppath, function()
        bog.events.emit("models:changed", { source = "presets.json" })
      end)
    end
  end
  bog.events.emit("serve:started", { url = url, authenticated=token~=nil })
  return srv, url
end

function M.stop()
  if not M.server then return false end
  -- While routes, the bridge and the token still exist: a handler can flush
  -- what it holds, and SSE clients see the server going rather than a dropped
  -- stream. New requests are already refused (M.stopping).
  M.stopping=true
  bog.events.emit("serve:stopping", { url = M.served_url })
  remove_bridge()
  pcall(require("threadapi").stop)
  pcall(require("fleetops").shutdown)
  pcall(require("approvals").stop)
  if token_file then os.remove(token_file); token_file = nil end
  if host_file then os.remove(host_file); host_file = nil end
  if M.journal then M.journal:close();M.journal=nil end
  deferred.revoke(client_binding)
  if M.attention then M.attention:close();M.attention=nil end
  pcall(require("webpush").stop)
  if M.fleet then pcall(require('roster').uninstall,M.fleet.registry);M.fleet:close();M.fleet=nil end
  if M.panes then M.panes:close();M.panes=nil end
  if M.terminals then M.terminals:shutdown();M.terminals=nil end
  M.layout=nil
  if M.presets_watch then M.presets_watch:close(); M.presets_watch = nil end
  if M.token_looks then M.token_looks:close(); M.token_looks = nil end
  M.server:stop()
  M.server, client_token, client_context = nil, nil, nil
  M.stopping, M.served_url, M.socket_path = false, nil, nil
  bog.events.emit("serve:stopped", {})
  return true
end

function M.revoke()
  if client_binding then deferred.revoke(client_binding)end
  if M.server then M.server:close_streams()end
  -- Once per serving session: revoke is idempotent and callers repeat it, but
  -- a subscriber tearing down client state should do that once.
  if not M.revoked then
    M.revoked = true
    bog.events.emit("serve:revoked", { binding = client_binding })
  end
end

-- Trusted host-only retrieval; never exposed by routes or event payloads.
function M.client_token() return client_token end
function M.credential_file() return token_file end
-- where this process listens, for the sandbox to keep commands away from
function M.listening()
  return M.server and { port = M.server:port(), socket = M.socket_path } or nil
end

function M.url()
  if not M.server then return nil end
  return string.format("http://127.0.0.1:%d", M.server:port())
end

return M
