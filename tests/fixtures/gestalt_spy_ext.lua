-- gestalt_spy_ext.lua -- an extension for tests/gestalt_optin_live.lua.
-- Extensions load before boot registers the Gestalt client, so wrapping
-- http.request and bog.log here sees every request and log line the real
-- boot makes from then on. Each one is appended to GESTALT_SPY_FILE.
return function(bog)
  local path = os.getenv("GESTALT_SPY_FILE")
  if not path then return end
  local function note(kind, s)
    local f = io.open(path, "a")
    if f then f:write(kind, " ", tostring(s):gsub("\n", " "), "\n"); f:close() end
  end
  note("loaded", bog.mode)
  local real_request = http.request
  http.request = function(req) -- luacheck: ignore
    note("request", type(req) == "table" and req.url or req)
    return real_request(req)
  end
  local real_log = bog.log
  bog.log = function(msg, ...)
    note("log", msg)
    return real_log(msg, ...)
  end
end
