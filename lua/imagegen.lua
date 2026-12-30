-- imagegen.lua -- picture generation: the `generate_image` tool and /imagine.
--
-- Pluggable, like the model catalog: a project picks a provider and each
-- provider is a small adapter.
--   openai   POST <url>/v1/images/generations (gpt-image-1 by default). The
--            key rides the existing `openai` slot and is attached in C. Any
--            local server that speaks the same API (LocalAI, sd-server) works
--            by pointing `url` at it; a loopback url sends no key.
--   comfyui  a local ComfyUI (http://127.0.0.1:8188): a plain txt2img graph
--            on the chosen checkpoint (the first installed one by default),
--            queued, polled and fetched from /view.
--
-- Every image is kept, never left in a temp dir:
--   ~/ConceptArt/<project>/<area>/<topic>/YYYY-MM-DD-<slug>/<slug>-<n>.png
-- with a prompt.md beside it recording each prompt, provider and model.
local json = require("json")

local M = {}

M.DEFAULTS = {
  provider = "openai",
  openai_url = "https://api.openai.com",
  openai_model = "gpt-image-1",
  size = "1024x1024",
  comfy_url = "http://127.0.0.1:8188",
  checkpoint = nil,          -- nil = the first checkpoint ComfyUI lists
  steps = 25,
  cfg = 7,
  negative = "blurry, low quality, watermark, text",
  area = "general",
  topic = "images",
}
M.TIMEOUT = 300

-- ---- settings, per project ---------------------------------------------------
local function project()
  local ok, p = pcall(function() return require("project").current() end)
  return (ok and p) or "global"
end
local function key() return "imagegen:" .. tostring(project()) end

function M.settings()
  local s = {}
  for k, v in pairs(M.DEFAULTS) do s[k] = v end
  local ok, raw = pcall(function() return bog.store and bog.store.kv_get(key()) end)
  if ok and type(raw) == "string" and raw ~= "" then
    local okd, t = pcall(json.decode, raw)
    if okd and type(t) == "table" then for k, v in pairs(t) do s[k] = v end end
  end
  return s
end

function M.set(field, value)
  local s = M.settings()
  s[field] = value
  local saved = {}
  for k, v in pairs(s) do if v ~= M.DEFAULTS[k] then saved[k] = v end end
  if bog.store and bog.store.kv_set then bog.store.kv_set(key(), json.encode(saved)) end
  return s
end

-- ---- transport ---------------------------------------------------------------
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

local function sleep_ms(ms)
  local uv = require("uv")
  if not coroutine.isyieldable() then uv.sleep(ms); return end
  local t = uv.new_timer()
  local done = false
  uv.timer_start(t, ms, 0, function() done = true end)
  while not done do coroutine.yield("proc", t) end
  pcall(uv.close, t)
end
M.sleep_ms = sleep_ms

local function is_local(url)
  local host = tostring(url or ""):match("^%a+://%[?([^/%]:]+)") or ""
  return host == "localhost" or host == "::1" or host:match("^127%.") ~= nil
end

-- request{method, url, body?, accept?, auth?} -> status, body | nil, err
function M.request(spec)
  if not (http and http.begin) then return nil, "http unavailable" end
  local headers = { "accept: " .. (spec.accept or "application/json") }
  if spec.body then headers[#headers + 1] = "content-type: application/json" end
  local r = {
    url = spec.url, method = spec.method or "GET", headers = headers, body = spec.body,
    auth = spec.auth or nil, key_slot = spec.key_slot, auth_style = spec.auth_style,
    timeout = spec.timeout or M.TIMEOUT,
  }
  local oka, awhy = require("provideraccounts").attach(r)
  if not oka then return nil, awhy end
  local ok, req = pcall(http.begin, r)
  if not ok then return nil, tostring(req) end
  local status, raw = wait(req)
  pcall(function() req:close() end)
  if not status then return nil, tostring(raw) end
  return status, raw
end

local function api_error(status, raw)
  local ok, t = pcall(json.decode, raw or "")
  local e = ok and type(t) == "table" and (t.error or t.detail)
  local msg = type(e) == "table" and (e.message or e.type) or e or (raw or ""):sub(1, 200)
  return string.format("HTTP %d: %s", status, tostring(msg))
end

-- ---- adapters: each returns { {bytes=, ext=} ... }, meta | nil, err -------------
M.adapters = {}

M.adapters.openai = function(prompt, s, opts)
  local url = (opts.url or s.openai_url):gsub("/+$", ""):gsub("/v1$", "")
  local model = opts.model or s.openai_model
  local body = { model = model, prompt = prompt, size = opts.size or s.size, n = 1 }
  if model:match("^dall%-e") then body.response_format = "b64_json" end
  local local_server = is_local(url)
  local status, raw = M.request{
    method = "POST", url = url .. "/v1/images/generations", body = json.encode(body),
    auth = not local_server, key_slot = (not local_server) and "openai" or nil,
    auth_style = (not local_server) and "bearer" or nil,
  }
  if not status then return nil, raw end
  if status < 200 or status >= 300 then return nil, "openai " .. api_error(status, raw) end
  local ok, t = pcall(json.decode, raw)
  if not ok or type(t) ~= "table" or type(t.data) ~= "table" then return nil, "openai: unreadable response" end
  local out = {}
  for _, d in ipairs(t.data) do
    if d.b64_json then
      local bytes = require("b64").decode(d.b64_json)
      if bytes then out[#out + 1] = { bytes = bytes, ext = "png", revised = d.revised_prompt } end
    elseif d.url then
      local st, img = M.request{ url = d.url, accept = "image/*" }
      if st and st >= 200 and st < 300 then out[#out + 1] = { bytes = img, ext = "png", revised = d.revised_prompt } end
    end
  end
  if #out == 0 then return nil, "openai: no image in the response" end
  return out, { provider = local_server and "openai-compatible" or "openai", model = model }
end

local function comfy_get(base, path)
  local st, raw = M.request{ url = base .. path, timeout = 30 }
  if not st then return nil, raw end
  if st < 200 or st >= 300 then return nil, "comfyui " .. api_error(st, raw) end
  return raw
end

function M.comfy_checkpoints(base)
  local raw, err = comfy_get(base, "/object_info/CheckpointLoaderSimple")
  if not raw then return nil, err end
  local ok, t = pcall(json.decode, raw)
  local list = ok and type(t) == "table" and t.CheckpointLoaderSimple
    and t.CheckpointLoaderSimple.input and t.CheckpointLoaderSimple.input.required
    and t.CheckpointLoaderSimple.input.required.ckpt_name
    and t.CheckpointLoaderSimple.input.required.ckpt_name[1]
  if type(list) ~= "table" then return nil, "comfyui: cannot read the checkpoint list" end
  return list
end

-- The txt2img graph in ComfyUI's API format.
function M.comfy_graph(prompt, s, ckpt, w, h, seed)
  return {
    ["4"] = { class_type = "CheckpointLoaderSimple", inputs = { ckpt_name = ckpt } },
    ["5"] = { class_type = "EmptyLatentImage", inputs = { width = w, height = h, batch_size = 1 } },
    ["6"] = { class_type = "CLIPTextEncode", inputs = { text = prompt, clip = { "4", 1 } } },
    ["7"] = { class_type = "CLIPTextEncode", inputs = { text = s.negative or "", clip = { "4", 1 } } },
    ["3"] = { class_type = "KSampler", inputs = {
      seed = seed, steps = s.steps, cfg = s.cfg, sampler_name = "euler", scheduler = "normal",
      denoise = 1, model = { "4", 0 }, positive = { "6", 0 }, negative = { "7", 0 }, latent_image = { "5", 0 } } },
    ["8"] = { class_type = "VAEDecode", inputs = { samples = { "3", 0 }, vae = { "4", 2 } } },
    ["9"] = { class_type = "SaveImage", inputs = { filename_prefix = "boggart", images = { "8", 0 } } },
  }
end

local function urlenc(v)
  return (tostring(v):gsub("[^%w%-%._~]", function(c) return string.format("%%%02X", c:byte()) end))
end

M.adapters.comfyui = function(prompt, s, opts)
  local base = (opts.url or s.comfy_url):gsub("/+$", "")
  local ckpt = opts.model or s.checkpoint
  if not ckpt then
    local list, err = M.comfy_checkpoints(base)
    if not list then return nil, "comfyui not reachable at " .. base .. " (" .. tostring(err) .. ")" end
    ckpt = list[1]
    if not ckpt then return nil, "comfyui has no checkpoints installed" end
  end
  local w, h = tostring(opts.size or s.size):match("^(%d+)x(%d+)$")
  w, h = tonumber(w) or 1024, tonumber(h) or 1024
  local graph = M.comfy_graph(prompt, s, ckpt, w, h, math.random(1, 2^31 - 1))
  local st, raw = M.request{ method = "POST", url = base .. "/prompt",
    body = json.encode({ prompt = graph, client_id = "boggart" }), timeout = 30 }
  if not st then return nil, "comfyui not reachable at " .. base .. " (" .. tostring(raw) .. ")" end
  if st < 200 or st >= 300 then return nil, "comfyui " .. api_error(st, raw) end
  local okq, q = pcall(json.decode, raw)
  local id = okq and type(q) == "table" and q.prompt_id
  if not id then return nil, "comfyui: no prompt id" end
  local deadline = os.time() + M.TIMEOUT
  while os.time() < deadline do
    sleep_ms(1000)
    local hist = comfy_get(base, "/history/" .. urlenc(id))
    local okh, ht = pcall(json.decode, hist or "")
    local entry = okh and type(ht) == "table" and ht[id]
    if entry then
      local st_info = entry.status
      if type(st_info) == "table" and st_info.status_str == "error" then
        return nil, "comfyui: the graph failed (check the ComfyUI console)"
      end
      local out = {}
      for _, node in pairs(entry.outputs or {}) do
        for _, im in ipairs(node.images or {}) do
          local bytes = comfy_get(base, "/view?filename=" .. urlenc(im.filename)
            .. "&subfolder=" .. urlenc(im.subfolder or "") .. "&type=" .. urlenc(im.type or "output"))
          if bytes then out[#out + 1] = { bytes = bytes, ext = (im.filename:match("%.(%w+)$") or "png"):lower() } end
        end
      end
      if #out > 0 then return out, { provider = "comfyui", model = ckpt } end
    end
  end
  return nil, "comfyui: timed out after " .. M.TIMEOUT .. "s"
end

-- ---- where images live ---------------------------------------------------------
local function slug(s, max)
  s = tostring(s or ""):lower():gsub("[^%w]+", "-"):gsub("^%-+", ""):gsub("%-+$", "")
  if #s > (max or 40) then s = s:sub(1, max or 40):gsub("%-+$", "") end
  return s ~= "" and s or "image"
end
M.slug = slug

function M.root()
  return (os.getenv("BOGGART_CONCEPT_ART") or ((os.getenv("HOME") or ".") .. "/ConceptArt"))
end

function M.batch_dir(s, opts)
  local name = opts.name or opts.prompt
  return string.format("%s/%s/%s/%s/%s-%s", M.root(), slug(project(), 60),
    slug(opts.area or s.area, 60), slug(opts.topic or s.topic, 60), os.date("%Y-%m-%d"), slug(name))
end

local function write_file(path, bytes)
  local f = io.open(path, "wb")
  if not f then return nil, "cannot write " .. path end
  f:write(bytes); f:close()
  return path
end

-- ---- generate ------------------------------------------------------------------
-- generate{prompt, size?, provider?, model?, url?, area?, topic?, name?}
--   -> { paths = {...}, dir =, provider =, model = } | nil, err
function M.generate(opts)
  if type(opts) ~= "table" or type(opts.prompt) ~= "string" or opts.prompt:match("^%s*$") then
    return nil, "generate_image needs a prompt"
  end
  local s = M.settings()
  local provider = opts.provider or s.provider
  local adapter = M.adapters[provider]
  if not adapter then return nil, "unknown image provider '" .. tostring(provider) .. "' (openai | comfyui)" end
  local images, meta = adapter(opts.prompt, s, opts)
  if not images then return nil, meta end
  local dir = M.batch_dir(s, opts)
  local okm, merr = pcall(sys.mkdir_p, dir)
  if not okm then return nil, "cannot create " .. dir .. ": " .. tostring(merr) end
  local base = slug(opts.name or opts.prompt)
  local paths = {}
  for _, im in ipairs(images) do
    local n = 1
    local path
    repeat
      path = string.format("%s/%s-%d.%s", dir, base, n, im.ext or "png")
      local f = io.open(path, "rb")
      if f then f:close(); n = n + 1 else break end
    until false
    local ok, err = write_file(path, im.bytes)
    if not ok then return nil, err end
    paths[#paths + 1] = path
  end
  local notes = io.open(dir .. "/prompt.md", "a")
  if notes then
    notes:write(string.format("## %s\n\n- provider: %s\n- model: %s\n- size: %s\n- files: %s\n\n%s\n",
      os.date("%Y-%m-%d %H:%M"), meta.provider, tostring(meta.model), tostring(opts.size or s.size),
      table.concat(paths, ", "), opts.prompt))
    if images[1].revised and images[1].revised ~= opts.prompt then
      notes:write("\nRevised by the provider:\n\n", images[1].revised, "\n")
    end
    notes:write("\n")
    notes:close()
  end
  if bog.events then pcall(bog.events.emit, "imagegen:done", { paths = paths, dir = dir }) end
  return { paths = paths, dir = dir, provider = meta.provider, model = meta.model }
end

-- ---- the tool ------------------------------------------------------------------
M.tool = {
  description = "Generate a picture from a text prompt and save it under ~/ConceptArt/<project>/"
    .. "<area>/<topic>/ (with the prompt recorded beside it). Returns the saved file path. "
    .. "Use for illustrations, scenes, characters, concept art. The provider (OpenAI or a local "
    .. "ComfyUI) is the project's /imagine setting; hosted providers cost money per image.",
  input_schema = {
    type = "object",
    properties = {
      prompt = { type = "string", description = "What to draw: subject, setting, style, lighting, composition." },
      size = { type = "string", description = "WIDTHxHEIGHT, e.g. 1024x1024, 1536x1024 (landscape), 1024x1536 (portrait)." },
      topic = { type = "string", description = "Folder for this batch's subject, e.g. 'scenes' or 'characters'." },
      area = { type = "string", description = "Folder for the game or area, e.g. the story's name." },
      name = { type = "string", description = "Short file name; defaults to the prompt's first words." },
    },
    required = { "prompt" },
  },
  run = function(a)
    local r, err = M.generate(type(a) == "table" and a or {})
    if not r then return "Tool error: " .. tostring(err) end
    return string.format("Saved %s (%s, %s)", table.concat(r.paths, ", "), r.provider, tostring(r.model))
  end,
}

function M.register()
  if bog and bog.tools and bog.tools.register then bog.tools.register("generate_image", M.tool) end
end

-- ---- /imagine -------------------------------------------------------------------
M.USAGE = "/imagine <prompt> | provider openai|comfyui | model <id> | size WxH | url <openai-compatible url> "
  .. "| comfy <url> | checkpoint <name> | checkpoints | area <name> | topic <name> | status"

local SETTINGS = { model = true, size = true, url = true, comfy = true, checkpoint = true, area = true, topic = true }
local FIELD = { model = nil, url = "openai_url", comfy = "comfy_url" }

local seq = 0
function M.command(rest)
  rest = tostring(rest or ""):gsub("^%s+", ""):gsub("%s+$", "")
  local sub, arg = rest:match("^(%S*)%s*(.*)$")
  local s = M.settings()
  if sub == "" or sub == "status" then
    local lines = {
      "imagine: provider " .. s.provider .. " for project '" .. tostring(project()) .. "'",
      "  openai  " .. s.openai_url .. "  model " .. s.openai_model .. "  (key: "
        .. ((pcall(function() return auth.has_key("openai") end) and auth.has_key("openai")) and "set" or "not set") .. ")",
      "  comfyui " .. s.comfy_url .. "  checkpoint " .. tostring(s.checkpoint or "(first installed)"),
      "  size " .. s.size .. "  saves to " .. M.batch_dir(s, { prompt = "<prompt>" }),
    }
    return table.concat(lines, "\n")
  elseif sub == "provider" then
    if not M.adapters[arg] then return "usage: /imagine provider openai|comfyui" end
    M.set("provider", arg); return "imagine: provider " .. arg
  elseif sub == "checkpoints" then
    local list, err = M.comfy_checkpoints(s.comfy_url:gsub("/+$", ""))
    if not list then return "imagine: " .. tostring(err) end
    return #list > 0 and table.concat(list, "\n") or "imagine: no checkpoints installed"
  elseif SETTINGS[sub] and arg ~= "" and not arg:find("%s") then
    local field = FIELD[sub] or sub
    if sub == "model" then field = (s.provider == "comfyui") and "checkpoint" or "openai_model" end
    M.set(field, arg); return "imagine: " .. field .. " " .. arg
  end
  -- anything else is a prompt: generate in the background
  seq = seq + 1
  local prompt = rest
  local co = coroutine.create(function()
    local r, err = M.generate({ prompt = prompt })
    local msg = r and ("imagine: saved " .. table.concat(r.paths, ", ")) or ("imagine: " .. tostring(err))
    io.stderr:write(msg, "\n")
    if bog.events then pcall(bog.events.emit, "imagegen:notice", { text = msg }) end
  end)
  if bog.sched and bog.sched.add then bog.sched.add("imagine:" .. seq, co, { background = true })
  else coroutine.resume(co) end
  return "imagine: generating with " .. s.provider .. " ..."
end

return M
