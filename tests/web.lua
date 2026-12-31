-- web.lua -- web_fetch and web_search (lua/web.lua, src/lhttp.c) against a
-- local test server: HTML to text, the download cap, redirects, the private
-- address guard (in Lua and in C), binary refusal, and the search providers
-- with the key held in the credential store. No outside network. Skipped
-- without python3 (the test server).
local web = require("web")
local json = require("json")
local passed, failed = 0, 0
local function ok(c, what) if c then passed = passed + 1 else failed = failed + 1; io.write("FAIL: ", what, "\n") end end
local function has(s, needle, what) ok(type(s) == "string" and s:find(needle, 1, true) ~= nil, what .. " -- got: " .. tostring(s):sub(1, 400)) end
local function lacks(s, needle, what) ok(type(s) == "string" and s:find(needle, 1, true) == nil, what) end

local p = io.popen("command -v python3")
local py = p and p:read("l")
if p then p:close() end
if not py or py == "" then io.write("web: skipped (no python3)\n"); os.exit(77) end

local srv = io.popen("python3 tests/fixtures/http/web_server.py 2>/dev/null", "r")
local port = tonumber(srv:read("l"))
ok(port ~= nil, "test server started")
local base = "http://127.0.0.1:" .. tostring(port)

local saved_private = bog.store.kv_get(web.ALLOW_PRIVATE_KEY)
local saved_search = bog.store.kv_get(web.SEARCH_KEY)
local function set_private(on) bog.store.kv_set(web.ALLOW_PRIVATE_KEY, on and "on" or "off") end

-- ---- the private-address guard (allow_private off) -----------------------------
set_private(false)
local r, err = web.fetch{ url = base .. "/page" }
ok(r == nil, "127.0.0.1 refused with allow_private off")
has(err, "private address", "the refusal names a private address")

-- The Lua check reads URL text only; the guard that matters is in C, on the
-- address curl connects to. With the text check out of the way, a NAME that
-- resolves to loopback must still be refused.
local real_literal = web.literal_private
web.literal_private = function() return false end
r, err = web.get("http://localhost:" .. port .. "/page")
web.literal_private = real_literal
ok(r == nil, "a host resolving to 127.0.0.1 is refused in C")
has(err, "private address", "C refusal surfaces as a private address")

-- C directly: public_only refuses loopback, and without it the same URL works.
local function raw(spec)
  local req = http.begin(spec)
  local body = {}
  while true do
    http.pump(50)
    body[#body + 1] = req:take()
    local st, extra = req:status()
    if st ~= "running" then
      local info = req:info()
      req:close()
      return st, extra, table.concat(body), info
    end
  end
end
local st, extra = raw{ url = base .. "/page", public_only = true, timeout = 10 }
ok(st == "error" and tostring(extra):find("private address", 1, true), "public_only refuses 127.0.0.1: " .. tostring(extra))
st, extra = raw{ url = "http://[::1]:" .. port .. "/page", public_only = true, timeout = 10 }
ok(st == "error", "public_only refuses ::1")
st, extra = raw{ url = base .. "/page", timeout = 10 }
ok(st == "done" and extra == 200, "without public_only the local server answers")

-- ...nor may it go out on a connection an unguarded request left open: no
-- address is checked when nothing connects.
do
  local uv = require("uv")
  local alive, served = uv.new_tcp(), 0
  alive:bind("127.0.0.1", 0)
  alive:listen(4, function()
    local c = uv.new_tcp()
    alive:accept(c)
    c:read_start(function(rerr, chunk)
      if rerr or not chunk then if not c:is_closing() then c:close() end; return end
      served = served + 1
      c:write("HTTP/1.1 200 OK\r\ncontent-length: 2\r\n\r\nok")
    end)
  end)
  local url = "http://127.0.0.1:" .. alive:getsockname().port .. "/"
  st, extra = raw{ url = url, timeout = 10 }
  ok(st == "done" and extra == 200 and served == 1, "a kept-alive connection to 127.0.0.1")
  st, extra = raw{ url = url, public_only = true, timeout = 10 }
  ok(st == "error" and tostring(extra):find("private address", 1, true) and served == 1,
    "public_only does not reuse it: " .. tostring(st) .. " " .. tostring(extra))
  alive:close()
end

-- IPv6 forms that carry an IPv4 address, and the local NAT64 range.
for _, ip in ipairs({ "2002:7f00:1::1", "2002:a9fe:a9fe::1", "2001:0:7f00:1::1", "64:ff9b:1::7f00:1", "64:ff9b::7f00:1", "::ffff:127.0.0.1" }) do
  st, extra = raw{ url = "http://[" .. ip .. "]:" .. port .. "/page", public_only = true, connect_timeout = 2, timeout = 2 }
  ok(st == "error" and tostring(extra):find("private address", 1, true), "public_only refuses " .. ip .. ": " .. tostring(extra))
end

-- max_bytes stops the transfer at the cap and still reports done.
local body, info
st, extra, body, info = raw{ url = base .. "/big", max_bytes = 1000, timeout = 10 }
ok(st == "done" and extra == 200, "a capped download ends done, not as a write error: " .. tostring(st) .. " " .. tostring(extra))
ok(#body == 1000 and info.truncated == true and info.bytes == 1000, "exactly max_bytes kept and truncated flagged (" .. #body .. ")")
ok(info.content_type == "text/html", "content type reported: " .. tostring(info.content_type))

-- A redirect to a private address is re-checked on the hop, not followed.
local real_begin = http.begin
local calls = {}
http.begin = function(spec)
  calls[#calls + 1] = spec
  return {
    take = function() return "" end,
    status = function() return "done", 302 end,
    info = function() return { redirect_url = "http://127.0.0.1/admin", content_type = "text/html" } end,
    close = function() end,
  }
end
r, err = web.get("https://public.example/start")
http.begin = real_begin
ok(r == nil and #calls == 1, "redirect to 127.0.0.1 not followed (" .. #calls .. " requests)")
has(err, "private address", "redirect refusal names a private address")
ok(calls[1] and calls[1].public_only == true, "the first hop was itself guarded in C")

-- ---- fetching (allow_private on for the local server) ------------------------------
set_private(true)
local out = web.fetch_tool.run{ url = base .. "/page" }
has(out, "Title: Fixture & Page", "title kept, entity decoded")
has(out, "# Main heading", "h1 becomes a heading, whitespace collapsed")
has(out, "Fish & chips <tasty> — café!", "named and numeric entities decoded")
has(out, "- first\n- second", "list items")
has(out, "[the intro](" .. base .. "/docs/intro.html)", "relative link kept and made absolute")
has(out, "[elsewhere](https://example.org/x)", "absolute link kept")
lacks(out, "SCRIPT-SHOULD-VANISH", "script dropped")
lacks(out, "ALSO-GONE", "second script dropped")
lacks(out, "color: red", "style dropped")
lacks(out, "COMMENT-SHOULD-VANISH", "comment dropped")
lacks(out, "NOSCRIPT-SHOULD-VANISH", "noscript dropped")
has(out, "Status: 200", "status shown")

local rawout = web.fetch_tool.run{ url = base .. "/page", raw = true }
has(rawout, "<script>", "raw=true returns the source")

-- 3 MiB page: stopped at the 2 MB cap, and the long text spilled to a file.
out = web.fetch_tool.run{ url = base .. "/big" }
has(out, "download stopped at the 2097152 byte cap", "3 MB page truncated at 2 MB")
has(out, "Full output saved to", "long output saved to a file")
local path = out:match("Full output saved to (%S+) %-%-")
local f = path and io.open(path, "r")
local saved = f and f:read("a")
if f then f:close() end
ok(saved and #saved > web.OUTPUT_BYTES and saved:find("line 0050000", 1, true), "the saved file holds the rest of the page")

-- Redirects: five are followed, six are refused.
out = web.fetch_tool.run{ url = base .. "/redir/5" }
has(out, "arrived after redirects", "5 redirects followed")
has(out, "URL: " .. base .. "/redir/0", "final URL reported")
out = web.fetch_tool.run{ url = base .. "/redir/6" }
has(out, "Tool error: too many redirects", "6 redirects refused")

out = web.fetch_tool.run{ url = base .. "/bin" }
has(out, "binary content refused", "binary refused")
out = web.fetch_tool.run{ url = "ftp://example.org/file" }
has(out, "only http and https", "non-http scheme refused")
out = web.fetch_tool.run{ url = base .. "/missing" }
has(out, "Status: 404", "an error status is reported, with the body")

-- ---- relative link resolution -----------------------------------------------------
ok(web.resolve("https://a.example/x/y/z.html?q=1", "../b.html") == "https://a.example/x/b.html", "../ resolved")
ok(web.resolve("https://a.example/x/y/", "c") == "https://a.example/x/y/c", "relative resolved")
ok(web.resolve("https://a.example/x", "//cdn.example/s") == "https://cdn.example/s", "scheme-relative resolved")
ok(web.resolve("https://a.example/x?q", "?p=2") == "https://a.example/x?p=2", "query-only resolved")

-- ---- effects and permission -------------------------------------------------------------
local tools = require("tools")
ok(tools.effect_of("web_fetch") == "read", "web_fetch is a read effect")
ok(tools.effect_of("web_search") == "read", "web_search is a read effect")
ok(not require("perm").GATED.web_fetch, "smart approval does not ask about web_fetch")

-- ---- web_search ---------------------------------------------------------------------------
local function offered(name)
  for _, n in ipairs(tools.names()) do if n == name then return true end end
  return false
end
bog.store.kv_set(web.SEARCH_KEY, "")
ok(web.search_config().provider == "none", "no provider by default")
ok(not offered("web_search"), "provider none: web_search is not offered")
ok(offered("web_fetch"), "web_fetch is offered")
has(web.search_tool.run{ query = "x" }, "web search is off", "searching with no provider says how to turn it on")

-- Brave: the key header comes from the credential store, attached in C.
if auth and auth.clear then pcall(auth.clear) end
web.set_search_config{ provider = "brave", url = base .. "/brave?q={query}&count={n}" }
ok(offered("web_search"), "a provider set: web_search is offered")
has(web.search_tool.run{ query = "lua" }, "no key for brave", "a missing key is named")
has(web.command("key k-test-123"), "credential store", "/websearch key stores the key")
local raw_cfg = bog.store.kv_get(web.SEARCH_KEY) or ""
lacks(raw_cfg, "k-test-123", "the key is not in the config")
out = web.search_tool.run{ query = "boggart agents", n = 3 }
has(out, "3 results for: boggart agents", "n results returned")
has(out, "1. Result 1\n   https://r1.example/", "title (tags stripped) and url")
has(out, "token=k-test-123", "the key reached the provider as X-Subscription-Token")
has(out, "about boggart agents", "the query was url-encoded and decoded intact")
lacks(out, "4. ", "no more than n")

-- SearXNG: no key, results capped at n.
has(web.command("searxng " .. base .. "/searx"), "searxng", "/websearch searxng sets the provider")
out = web.search_tool.run{ query = "q", n = 4 }
has(out, "4 results for: q", "searxng returns n of its results")
has(out, "4. Searx 4\n   https://s4.example/\n   hit 4", "searxng content is the snippet")

has(web.command("none"), "no longer offered", "/websearch none")
ok(not offered("web_search"), "back to none: web_search hidden again")
has(web.command("status"), "provider: none", "/websearch status")

-- ---- done -------------------------------------------------------------------------------
pcall(http.request, { url = base .. "/quit", timeout = 5 })
srv:close()
if saved_private then bog.store.kv_set(web.ALLOW_PRIVATE_KEY, saved_private) else bog.store.kv_set(web.ALLOW_PRIVATE_KEY, "") end
bog.store.kv_set(web.SEARCH_KEY, saved_search or "")
if auth and auth.clear then pcall(auth.clear) end

io.write(string.format("web: %d passed, %d failed\n", passed, failed))
if failed > 0 then os.exit(1) end
