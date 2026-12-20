-- imagegen.lua -- generate_image / /imagine: the OpenAI and ComfyUI adapters
-- against a scripted HTTP layer, and where images are kept.
local ig = require("imagegen")
local json = require("json")
local b64 = require("b64")
local passed, failed = 0, 0
local function ok(c, what) if c then passed = passed + 1 else failed = failed + 1; io.write("FAIL: ", what, "\n") end end
local function eq(a, b, what) ok(a == b, what .. " (" .. tostring(a) .. " ~= " .. tostring(b) .. ")") end

local root = (sys.tmpdir and sys.tmpdir() or "/tmp"):gsub("/$", "") .. "/imagegen-test-" .. os.time() .. "-" .. math.random(1, 1e9)
ig.root = function() return root end
ig.sleep_ms = function() end
local proj = require("project")
local saved_current = proj.current
proj.current = function() return "adventure" end
-- settings persist in the store; start each run from the defaults
if bog.store and bog.store.kv_set then bog.store.kv_set("imagegen:adventure", "") end

-- A scripted http.begin: routes(url, spec) -> status, body.
local real_begin, real_pump = http.begin, http.pump
local calls = {}
local function script(routes)
  calls = {}
  http.begin = function(spec)
    calls[#calls + 1] = spec
    local status, body = routes(spec.url, spec)
    local done = false
    return {
      take = function() if done then return "" end; done = true; return body or "" end,
      status = function() return "done", status end,
      close = function() end,
    }
  end
  http.pump = function() end
end

local PNG = "\137PNG\r\n\26\n" .. ("x"):rep(64)

-- ---- OpenAI ----------------------------------------------------------------------
script(function(url) return 200, json.encode({ data = { { b64_json = b64.encode(PNG), revised_prompt = "a misty gate, revised" } } }) end)
local r, err = ig.generate({ prompt = "A misty iron gate at dawn", topic = "scenes", area = "last light" })
ok(r ~= nil, "openai generate succeeds (" .. tostring(err) .. ")")
local c1 = calls[1]
eq(c1.url, "https://api.openai.com/v1/images/generations", "openai endpoint")
eq(c1.auth, true, "openai key attached in C")
eq(c1.key_slot, "openai", "openai slot")
eq(c1.auth_style, "bearer", "bearer style")
local body = json.decode(c1.body)
eq(body.model, "gpt-image-1", "default model")
eq(body.size, "1024x1024", "default size")
eq(body.prompt, "A misty iron gate at dawn", "prompt sent")
if r then
  local p = r.paths[1]
  ok(p:find(root .. "/adventure/last-light/scenes/" .. os.date("%Y-%m-%d") .. "-a-misty-iron-gate-at-dawn/", 1, true),
     "saved under ConceptArt/<project>/<area>/<topic>/<date>-<slug>/: " .. p)
  local f = io.open(p, "rb"); local data = f and f:read("a"); if f then f:close() end
  eq(data, PNG, "decoded image bytes written")
  local nf = io.open(r.dir .. "/prompt.md", "r"); local notes = nf and nf:read("a"); if nf then nf:close() end
  ok(notes and notes:find("A misty iron gate at dawn", 1, true) and notes:find("provider: openai", 1, true)
     and notes:find("a misty gate, revised", 1, true), "prompt.md records prompt, provider and revision")
  local r2 = ig.generate({ prompt = "A misty iron gate at dawn", topic = "scenes", area = "last light" })
  ok(r2 and r2.paths[1]:match("%-2%.png$"), "a second image in the batch does not overwrite the first")
end

script(function() return 401, json.encode({ error = { message = "Incorrect API key provided" } }) end)
local bad, berr = ig.generate({ prompt = "x" })
ok(bad == nil and tostring(berr):find("401", 1, true) and tostring(berr):find("Incorrect API key", 1, true),
   "openai error surfaces its message: " .. tostring(berr))

-- an OpenAI-compatible local server gets no key
script(function() return 200, json.encode({ data = { { b64_json = b64.encode(PNG) } } }) end)
local rl = ig.generate({ prompt = "local thing", url = "http://127.0.0.1:7860/v1" })
ok(rl and rl.provider == "openai-compatible", "local openai-compatible server used")
eq(calls[1].url, "http://127.0.0.1:7860/v1/images/generations", "local url normalised")
ok(not calls[1].auth and calls[1].key_slot == nil, "no key sent to a loopback server")

-- ---- ComfyUI --------------------------------------------------------------------
ig.set("provider", "comfyui")
local polled = 0
script(function(url, spec)
  if url:find("/object_info/CheckpointLoaderSimple", 1, true) then
    return 200, json.encode({ CheckpointLoaderSimple = { input = { required = { ckpt_name = { { "sdxl.safetensors", "other.ckpt" } } } } } })
  elseif url:find("/prompt$") then
    return 200, json.encode({ prompt_id = "abc-1" })
  elseif url:find("/history/abc%-1") then
    polled = polled + 1
    if polled < 2 then return 200, "{}" end
    return 200, json.encode({ ["abc-1"] = { status = { status_str = "success" },
      outputs = { ["9"] = { images = { { filename = "boggart_00001_.png", subfolder = "", type = "output" } } } } } })
  elseif url:find("/view?", 1, true) then
    return 200, PNG
  end
  return 404, "nope"
end)
local rc, cerr = ig.generate({ prompt = "The narrator's lantern", size = "768x512" })
ok(rc ~= nil, "comfyui generate succeeds (" .. tostring(cerr) .. ")")
if rc then
  eq(rc.provider, "comfyui", "comfyui provider")
  eq(rc.model, "sdxl.safetensors", "first installed checkpoint used")
end
local queued
for _, c in ipairs(calls) do if c.url:find("/prompt$") then queued = json.decode(c.body) end end
ok(queued and queued.prompt["4"].inputs.ckpt_name == "sdxl.safetensors", "graph loads the checkpoint")
ok(queued and queued.prompt["5"].inputs.width == 768 and queued.prompt["5"].inputs.height == 512, "graph size from WxH")
ok(queued and queued.prompt["6"].inputs.text == "The narrator's lantern", "graph carries the prompt")
ok(polled >= 2, "history polled until outputs appear")
for _, c in ipairs(calls) do ok(not c.auth, "no credential sent to comfyui: " .. c.url) end

script(function() return nil, nil end)
http.begin = function() error("connection refused", 0) end
local down, derr = ig.generate({ prompt = "x" })
ok(down == nil and tostring(derr):find("comfyui not reachable", 1, true), "an unreachable comfyui says so: " .. tostring(derr))

-- ---- the tool and /imagine ------------------------------------------------------
ok(ig.tool.input_schema.required[1] == "prompt", "tool requires a prompt")
ok(ig.tool.run({}):find("needs a prompt", 1, true), "tool without prompt errors")
ok(ig.command("provider nonsense"):find("usage", 1, true), "bad provider rejected")
ig.command("provider openai")
eq(ig.settings().provider, "openai", "/imagine provider sets it")
ig.command("size 1536x1024")
eq(ig.settings().size, "1536x1024", "/imagine size sets it")
ok(ig.command("status"):find("provider openai", 1, true), "/imagine status")

http.begin, http.pump = real_begin, real_pump
proj.current = saved_current
pcall(sys.rmtree, root)
io.write(string.format("imagegen: %d passed, %d failed\n", passed, failed))
if failed > 0 then os.exit(1) end
