-- voice_download.lua -- fetch the whisper model for `/voice download`.
--
-- The model is ~142 MB, so the fetch must never block a front end's frame:
-- start() only queues an async request (src/lhttp.c http.begin), and the
-- caller calls job:step() from its own loop -- a studio thread, a cTUI timer --
-- after pumping the uv loop. Each step moves whatever has arrived into a
-- ".part" file beside the target, so memory stays flat however big the model.
--
-- The model only appears at its real path once it is whole and looks like a
-- whisper model: the HTTP status was 200, every byte the server announced
-- arrived, and the file starts with ggml's magic. voice.available() checks the
-- path on every call, so voice works the moment the rename lands, without a
-- restart. A failed or cancelled fetch removes its ".part" and leaves any
-- existing model alone.
local M = {}

M.URL = "https://huggingface.co/ggerganov/whisper.cpp/resolve/main/ggml-base.en.bin"
-- ggml writes its magic 0x67676d6c as a little-endian uint32 at offset 0.
M.MAGIC = "lmgg"

local Job = {}
Job.__index = Job

local function dirname(p) return p:match("^(.*)[/\\][^/\\]*$") end

-- start{ path = <target file>, url = <optional>, http = <optional, for tests> }
-- -> job | nil, err
function M.start(opts)
  local path = opts and opts.path
  if type(path) ~= "string" or path == "" then return nil, "no model path" end
  local h = opts.http or http
  if not (h and h.begin) then return nil, "http is not available" end
  local dir = dirname(path)
  if dir and dir ~= "" and sys and sys.mkdir_p then
    local ok, err = sys.mkdir_p(dir)
    if not ok then return nil, "cannot create " .. dir .. ": " .. tostring(err) end
  end
  local part = path .. ".part"
  local f, ferr = io.open(part, "wb")
  if not f then return nil, "cannot write " .. part .. ": " .. tostring(ferr) end
  -- No total timeout: a slow link may need many minutes for 142 MB. A link
  -- that goes silent still ends, through the idle timeout.
  local ok, req = pcall(h.begin, { url = opts.url or M.URL, follow = true, timeout = 0,
                                   idle_timeout = 60, connect_timeout = 30 })
  if not ok or not req then
    f:close(); os.remove(part)
    return nil, "could not start the download: " .. tostring(req)
  end
  return setmetatable({ path = path, part = part, url = opts.url or M.URL, f = f, req = req,
                        bytes = 0, head = "", state = "running" }, Job)
end

function Job:fail(msg)
  if self.f then self.f:close(); self.f = nil end
  os.remove(self.part)
  if self.req then pcall(self.req.close, self.req); self.req = nil end
  self.state, self.err = "error", msg
  return self.state, msg
end

function Job:drain()
  local chunk = self.req:take()
  if chunk and #chunk > 0 then
    if #self.head < #M.MAGIC then self.head = (self.head .. chunk):sub(1, #M.MAGIC) end
    local ok, err = self.f:write(chunk)
    if not ok then return false, "write failed: " .. tostring(err) end
    self.bytes = self.bytes + #chunk
  end
  return true
end

-- Advance without blocking. Returns "running" | "done" | "error", plus the
-- error message on "error". job.bytes and job.total (nil until the server
-- says) are there for a progress line.
function Job:step()
  if self.state ~= "running" then return self.state, self.err end
  local ok, werr = self:drain()
  if not ok then return self:fail(werr) end
  if not self.total then
    local info = self.req:info()
    if info and info.content_length and info.content_length > 0 then self.total = info.content_length end
  end
  local st, extra = self.req:status()
  if st == "running" then return "running" end
  ok, werr = self:drain()                   -- bytes that landed with the completion
  if not ok then return self:fail(werr) end
  if st ~= "done" then return self:fail("download failed: " .. tostring(extra)) end
  if extra ~= 200 then return self:fail("download failed: HTTP " .. tostring(extra) .. " from " .. self.url) end
  if self.total and self.bytes ~= self.total then
    return self:fail(string.format("download incomplete: %d of %d bytes", self.bytes, self.total))
  end
  if self.head ~= M.MAGIC then
    return self:fail("the download is not a whisper ggml model (wrong magic) -- check the URL")
  end
  self.f:close(); self.f = nil
  self.req:close(); self.req = nil
  local renamed, rerr = os.rename(self.part, self.path)
  if not renamed then return self:fail("cannot move the model into place: " .. tostring(rerr)) end
  self.state = "done"
  return "done"
end

function Job:cancel()
  if self.state == "running" then self:fail("cancelled") end
end

-- "12.3 of 141.1 MB (9%)", or "12.3 MB" while the size is unknown.
function Job:progress()
  local mb = self.bytes / 1048576
  if self.total then
    return string.format("%.1f of %.1f MB (%d%%)", mb, self.total / 1048576,
      math.floor(self.bytes * 100 / self.total))
  end
  return string.format("%.1f MB", mb)
end

return M
