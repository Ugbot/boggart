-- tests/openapi_spec.lua -- serve's published OpenAPI document (BTEAM-83).
--
--   * docs/openapi.json is what `boggart --eval tools/openapi.lua` prints for
--     the route table now: a route added or changed without regenerating fails
--   * every route in the table is an operation in the document and every
--     operation is a route (the method and the path, parameters as one slot)
--   * every {param} in a path is declared, operationIds are unique, every
--     operation has a summary and the bearer scheme applies to all of them
--   * a running serve answers GET /openapi.json with the same document
--   * sdk/python/boggart_serve.py drives /health, /prompt, /threads and a
--     thread's turn against that serve
--
-- Uses tests/serve_fixture.lua for the live half (python3, curl, git).
local json = require("json")
local api = require("openapi")
local F = dofile("tests/serve_fixture.lua")("openapi_spec")
local ck, eq, q = F.ck, F.eq, F.q

local function norm(path) return (path:gsub("{[^}]*}", "{}")) end

local function body()
  local routes = require("control").routes
  local text = F.read("docs/openapi.json")
  ck(text ~= nil, "docs/openapi.json exists")
  local generated = api.render(api.spec(routes))
  ck(text == generated, "docs/openapi.json matches the route table; regenerate it with "
    .. "`boggart --eval tools/openapi.lua > docs/openapi.json`")
  local okd, doc = pcall(json.decode, text or "")
  ck(okd and type(doc) == "table", "docs/openapi.json is JSON")
  doc = okd and type(doc) == "table" and doc or { paths = {} }
  eq(doc.openapi, "3.1.0", "an OpenAPI 3.1 document")
  ck(type(doc.components) == "table" and type(doc.components.securitySchemes) == "table"
     and doc.components.securitySchemes.bearer and doc.components.securitySchemes.bearer.scheme == "bearer",
     "the bearer scheme is declared")
  ck(type(doc.security) == "table" and doc.security[1] and doc.security[1].bearer ~= nil,
     "the bearer scheme applies to every operation")

  -- both directions, independent of the generator: the table against the file
  local in_doc, in_table = {}, {}
  local ids = {}
  for path, item in pairs(doc.paths or {}) do
    for method, op in pairs(item) do
      in_doc[method:upper() .. " " .. norm(path)] = true
      ck(type(op.summary) == "string" and op.summary ~= "", "a summary on " .. method .. " " .. path)
      ck(op.operationId and not ids[op.operationId], "a unique operationId on " .. method .. " " .. path)
      if op.operationId then ids[op.operationId] = true end
      local declared = {}
      for _, p in ipairs(op.parameters or {}) do
        if p["in"] == "path" then declared[p.name] = true; ck(p.required == true, "path parameter " .. p.name .. " is required") end
      end
      for name in path:gmatch("{([^}]+)}") do
        ck(declared[name], "{" .. name .. "} is declared on " .. method .. " " .. path)
      end
    end
  end
  for _, r in ipairs(routes) do
    local path = api.template(r.pattern:sub(2, -2))
    local key = r.method .. " " .. norm(path)
    in_table[key] = true
    ck(in_doc[key], "route " .. key .. " is in docs/openapi.json")
  end
  for key in pairs(in_doc) do ck(in_table[key], "docs/openapi.json's " .. key .. " is a route") end
  local nroutes = #routes
  ck(nroutes > 50, "the route table is loaded (" .. nroutes .. " routes)")

  -- the template mapping on the awkward shapes
  local p, ps = api.template("/threads/([^/]+)/queue/([%w_]+)/send%-now")
  eq(p, "/threads/{thread_id}/queue/{item_id}/send-now", "captures and %-escapes map to a template")
  eq(#ps, 2, "two path parameters")
  p, ps = api.template("/threads/([^/]+)/turns/(%d+)/diff")
  eq(p, "/threads/{thread_id}/turns/{turn}/diff", "a numeric capture")
  ck(ps[2] and ps[2].integer, "a %d+ capture is an integer")

  -- the live serve publishes the same document
  F.start_model({ { text = "sdk answer" } })
  ck(F.start_serve(), "serve started")
  local s, live = F.http("GET", "/openapi.json")
  eq(s, 200, "GET /openapi.json")
  ck(type(live) == "table" and live.openapi == "3.1.0" and type(live.paths) == "table"
     and live.paths["/threads/{thread_id}/prompt"] ~= nil, "the live document names the thread routes")
  local raw = F.sh(string.format("curl -s --max-time 10 -H %s %s",
    q("Authorization: Bearer " .. tostring(F.token)), q(F.base .. "/openapi.json")))
  eq(raw, generated, "the live document is the generated one, byte for byte")

  -- the SDK, against the live serve
  local script = F.root .. "/drive.py"
  F.write(script, [[
import json, os, sys
sys.path.insert(0, os.environ["SDK_DIR"])
from boggart_serve import Serve, ServeError
s = Serve(os.environ["SERVE_URL"], timeout=20)
out = {}
out["health"] = s.health().get("ok")
out["prompt"] = s.prompt("hello from the sdk").get("accepted")
t = s.open_thread(repo=os.environ["REPO"], title="sdk thread", prompt="first", run=True, approvals="headless")
out["thread"] = t.get("id")
t = s.wait_idle(t["id"], timeout=60)
out["listed"] = any(x.get("id") == t["id"] for x in s.threads(view="all"))
s.thread_prompt(t["id"], "second", approvals="headless")
s.wait_idle(t["id"], timeout=60)
h = s.history(t["id"])
out["history"] = len(h.get("items") or [])
try:
    s.thread("t_nosuchthread")
except ServeError as e:
    out["missing"] = e.status
out["openapi"] = s.openapi().get("openapi")
print(json.dumps(out))
]])
  local env = string.format("SDK_DIR=%s SERVE_URL=%s REPO=%s BOGGART_SERVE_TOKEN=%s",
    q(F.cwd .. "/sdk/python"), q(F.base), q(F.repo), q(F.token))
  local out, code = F.shc("env " .. env .. " python3 -I -B " .. q(script))
  eq(code, 0, "the SDK script ran [" .. F.oneline(out) .. "]")
  local okj, r = pcall(json.decode, (out:gsub("%s+$", "")):match("[^\n]*$") or "")
  r = okj and type(r) == "table" and r or {}
  eq(r.health, true, "sdk: health")
  eq(r.prompt, true, "sdk: prompt is accepted")
  ck(type(r.thread) == "string" and r.thread:match("^t_"), "sdk: a thread opened")
  eq(r.listed, true, "sdk: the thread is listed")
  ck((tonumber(r.history) or 0) >= 4, "sdk: two turns in the history (" .. tostring(r.history) .. ")")
  eq(r.missing, 404, "sdk: a missing thread is a ServeError 404")
  eq(r.openapi, "3.1.0", "sdk: openapi()")
end

F.finish(xpcall(body, debug.traceback))
