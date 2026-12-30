-- lifecycle.lua -- install, first run, and diagnosis.
--
-- Everything else in the harness assumes its world exists: a data directory it
-- can write, a store it can open, a credential it can send. This module is
-- where that assumption is *made* true on a new machine and where it is
-- explained when it is false. Two rules shape it:
--
--   Missing is normal. A directory that is not there, a database that has
--   never been created, a schema one version behind -- none of those are
--   errors on a fresh install, they are the ordinary state of a program that
--   has not run yet. They get created, quietly, on every start.
--
--   Broken is a sentence, not a traceback. `embedded:store:149: db exec: file
--   is not a database` plus eleven lines of stack tells a user nothing they
--   can act on. Every failure here names the path, says what is wrong with it,
--   and says what to do about it.
--
-- Path policy is not decided here. It lives in C (src/lsys.c, sys.paths()),
-- next to sys.caps(), for the reason given in src/bogpaths.h: Lua asks.
local M = {}

-- Same error shape as api.lua's fail(): bog.try passes a table carrying
-- boggart_error straight through without attaching a traceback, and the REPL
-- prints tostring() of it. Duplicated rather than imported because this module
-- has to work before api.lua (and http, and the store) are wired.
local ERRMT = {
  __tostring = function(e)
    if e.hint and e.hint ~= "" then return e.message .. "\n" .. e.hint end
    return e.message
  end,
}

function M.fail(message, hint)
  error(setmetatable({
    boggart_error = true, kind = "install", message = message, hint = hint,
    fatal = true,
  }, ERRMT), 0)
end

-- ---- paths -----------------------------------------------------------------
-- Resolved once per process. boot.lua calls this before anything else exists,
-- so it deliberately depends on nothing but sys.
function M.paths()
  if bog.paths then return bog.paths end
  local p, err = sys.paths()
  if not p then return nil, err end
  p.db = p.data .. "/boggart.db"
  p.overlay = p.data .. "/lua"
  p.history = p.data .. "/history"
  bog.paths = p
  return p
end

-- ---- directory: create it, or explain why we cannot -------------------------
-- Returns true, or raises a diagnosed error. Idempotent: the common case is an
-- existing directory and this does one stat.
--
-- The writability probe is a real file, not a permission bit: the bits lie on
-- NFS, on a read-only mount, when a container maps the uid differently, and on
-- Windows where the ACL is what matters and the mode is decorative.
function M.ensure_dir(dir)
  local kind = sys.stat(dir)
  if kind == "file" or kind == "other" then
    M.fail(dir .. " already exists and is not a directory.",
      "boggart keeps its store, credentials and editable Lua in that directory.\n" ..
      "Move or rename that file, or set BOGGART_HOME to a different path.")
  end
  if kind ~= "dir" then
    local ok, err = sys.mkdir_p(dir)
    if not ok then
      M.fail("cannot create " .. dir .. ": " .. tostring(err) .. ".",
        "Check that its parent directory exists and is writable,\n" ..
        "or set BOGGART_HOME to a directory boggart may use.")
    end
    -- 0700: the credential file lives in here, and a 0600 file inside a
    -- world-listable directory still leaks its existence and its mtime.
    pcall(sys.chmod, dir, 0x1C0)
  end
  local probe = dir .. "/.write-probe-" .. tostring(sys.pid())
  local f = io.open(probe, "wb")
  if not f then
    M.fail(dir .. " is not writable.",
      "boggart has to write its store and credentials there.\n" ..
      "Fix the permissions on that directory, or set BOGGART_HOME to one you own.")
  end
  f:close()
  os.remove(probe)
  return true
end

-- ---- first run --------------------------------------------------------------
-- Short on purpose. A new user needs three facts -- what this is, where it put
-- its files, and the one thing standing between them and a working agent --
-- and a wall of text at first launch is how none of them get read. Printed on
-- stderr so it never lands in the middle of piped output, and only when the
-- store was created by this very start (see store.state.first_run).
function M.welcome()
  local p = bog.paths or {}
  local out = {
    "",
    "Welcome to boggart " .. tostring(bog.version) .. " -- a coding agent that can rewrite itself.",
    "",
    "Its files are in " .. tostring(p.data) .. ":",
    "  boggart.db   sessions, memory and tool history",
    "  auth         credentials, owner-readable only",
    "  lua/         your edits to the harness; anything here overrides the built-in",
    "",
  }
  if auth.has_key() or auth.base_url() then
    out[#out + 1] = "You have credentials set, so you are ready to go. Try: boggart \"hello\""
  else
    out[#out + 1] = "One thing left -- point it at a model:"
    out[#out + 1] = "  /auth key sk-ant-...             store an Anthropic API key, or"
    out[#out + 1] = "  /auth url http://127.0.0.1:8000  a local Anthropic-shaped server (e.g. ds4)"
    out[#out + 1] = "  /auth url http://127.0.0.1:8080 + /auth wire openai   a local OpenAI server"
    out[#out + 1] = "                                    (llama.cpp / vLLM / LM Studio), then /model <id>"
    out[#out + 1] = "(ANTHROPIC_API_KEY in the environment works too, and wins over both.)"
  end
  out[#out + 1] = ""
  out[#out + 1] = "`boggart doctor` checks all of this. `boggart --help` lists the rest."
  out[#out + 1] = ""
  return table.concat(out, "\n")
end

-- ---- formatting helpers -----------------------------------------------------
local function human_bytes(n)
  if not n then return "?" end
  local units = { "B", "KB", "MB", "GB", "TB" }
  local i, v = 1, n
  while v >= 1024 and i < #units do v = v / 1024; i = i + 1 end
  if i == 1 then return string.format("%d B", v) end
  return string.format("%.1f %s", v, units[i])
end

local function plural(n, word, many)
  return string.format("%d %s", n, n == 1 and word or (many or (word .. "s")))
end

local function walk(dir, prefix, out)
  for _, name in ipairs(sys.listdir(dir) or {}) do
    local path = dir .. "/" .. name
    local kind = sys.stat(path)
    if kind == "dir" then walk(path, prefix .. name .. "/", out)
    elseif kind == "file" then out[#out + 1] = prefix .. name end
  end
  return out
end

-- ---- overlay base -----------------------------------------------------------
-- A built-in that no file in the overlay can take the place of: it is loaded
-- before that directory is on the path (bog.early, lua/boot.lua), or it is
-- data and is never loaded as a module.
function M.fixed(name)
  return name:find(".", 1, true) ~= nil or (bog.early ~= nil and bog.early[name] == true)
end

-- `boggart init` copies built-in modules into the overlay. Which core it copied
-- them from is recorded here (relative to the overlay dir), with each module's
-- SHA-256 at the time, so doctor can later tell an overlay copied from an
-- older core -- one whose built-in has changed since -- from one that merely
-- overrides the current built-in. In the overlay dir so `--reset` drops it too.
M.OVERLAY_BASE = ".overlay-base.json"

local function sha256(s)
  local ok, h = pcall(require, "hash_c")
  if ok and type(h) == "table" and h.sha256 then return h.sha256(s) end
end

local function read_file(path)
  local f = io.open(path, "rb")
  if not f then return nil end
  local s = f:read("a"); f:close()
  return s
end

function M.read_overlay_base(dir)
  local raw = read_file(dir .. "/" .. M.OVERLAY_BASE)
  if not raw then return nil end
  local ok, t = pcall(require("json").decode, raw)
  if ok and type(t) == "table" and type(t.modules) == "table" then return t end
end

-- record_overlay_base(dir, names): note that `names` were just copied from
-- this core. Merges into an existing record; a module copied again is
-- re-based on the current core.
function M.record_overlay_base(dir, names)
  local base = M.read_overlay_base(dir) or { modules = {} }
  local b = boggart and boggart.build
  local core = tostring(bog.version) .. ((type(b) == "table" and b.core) and (" " .. b.core) or "")
  for _, name in ipairs(names) do
    local src = boggart.embedded(name)
    local h = src and sha256(src)
    if h then base.modules[name] = { sha256 = h, core = core } end
  end
  local f = io.open(dir .. "/" .. M.OVERLAY_BASE, "wb")
  if not f then return false end
  f:write(require("json").encode(base)); f:close()
  return true
end

-- Drop one module's record (`boggart --reset <mod>`), so a later hand-made
-- copy is not judged against a base it was never copied from.
function M.forget_overlay_base(dir, name)
  local base = M.read_overlay_base(dir)
  if not base or base.modules[name] == nil then return end
  base.modules[name] = nil
  local f = io.open(dir .. "/" .. M.OVERLAY_BASE, "wb")
  if f then f:write(require("json").encode(base)); f:close() end
end

-- Is the overlay's copy of built-in `name` one that `boggart init` wrote and
-- nobody edited? The built-in's own text, or, after an upgrade, the text it had
-- when it was copied. Such a copy changes nothing: boot loads the built-in.
-- `base` is the record, for a caller that has read it.
function M.untouched(dir, name, base)
  local src = boggart.embedded(name)
  local body = src and read_file(dir .. "/" .. name .. ".lua")
  if not body or body == src then return body ~= nil end
  base = base or M.read_overlay_base(dir)
  local rec = base and base.modules[name]
  return type(rec) == "table" and rec.sha256 ~= nil and rec.sha256 == sha256(body)
end

-- Is built-in `name` overridden in this run?
function M.overridden(name)
  local dir = bog.userdir .. "/lua"
  return not bog.safe_mode and not M.fixed(name) and sys.stat(dir .. "/" .. name .. ".lua") == "file"
    and not M.untouched(dir, name)
end

-- stale_overlays(dir, modules) -> { {module=, path=, core=}, ... }
-- An overlay is stale when it was copied from a built-in whose text has changed
-- in this binary, and edited since (an unedited copy is not used). One with no
-- record (written by hand, or by an init that predates the record) has no known
-- base and is not judged.
function M.stale_overlays(dir, modules)
  local base = M.read_overlay_base(dir)
  local out = {}
  if not base then return out end
  for _, name in ipairs(modules) do
    local rec = base.modules[name]
    local src = boggart.embedded(name)
    if type(rec) == "table" and rec.sha256 and src then
      local now = sha256(src)
      if now and now ~= rec.sha256 and not M.untouched(dir, name, base) then
        out[#out + 1] = { module = name, path = dir .. "/" .. name .. ".lua", core = tostring(rec.core or "?") }
      end
    end
  end
  return out
end

-- ---- doctor -----------------------------------------------------------------
-- Deliberately read-only. Someone runs this *because* the program will not
-- start, so it must not depend on a healthy install and must not try to repair
-- one behind their back -- a repair that happens during a diagnosis is a
-- diagnosis you cannot trust. It opens its own connection to the store rather
-- than using bog.db, so it works whether or not boot got that far.
--
-- Returns (report_text, ok, problems) so the GUI can render it as well as the
-- CLI printing it. `ok` is false only when something is broken;
-- advisory findings come back as warnings inside the text.
function M.doctor()
  local L, problems, warnings = {}, {}, {}
  local function line(s) L[#L + 1] = s or "" end
  local function head(s) line(""); line(s); end
  local function kv(k, v) line(string.format("  %-12s %s", k, tostring(v))) end
  local function problem(s) problems[#problems + 1] = s end
  local function warn(s) warnings[#warnings + 1] = s end

  line("boggart " .. tostring(bog.version) .. " doctor")

  -- build identity (BMUX-169): which core commit this binary was built from
  local b = boggart and boggart.build
  if type(b) == "table" then
    head("build")
    kv("version", b.version or bog.version)
    kv("core", b.core or "(unknown: built outside a git checkout)")
    kv("dirty", b.dirty and "yes (tracked files differed from the commit)" or "no")
    kv("schema", b.schema_version)
  end

  -- The OS jail for commands (lua/jail.lua): what this machine can hold a
  -- command to, said once so a refused --sandbox is not a mystery.
  do
    local okc, caps = pcall(sys.caps)
    caps = okc and type(caps) == "table" and caps or {}
    if caps.jail == "landlock" then
      line("jail: landlock abi " .. tostring(caps.jail_abi or "?"))
      if (tonumber(caps.jail_abi) or 0) < 9 and os.getenv("BOGGART_SANDBOX_SOCKETS") ~= "none" then
        line("  a sandboxed command can connect to Docker's or systemd's socket; BOGGART_SANDBOX_SOCKETS=none stops it")
      end
    elseif caps.jail then line("jail: " .. tostring(caps.jail))
    else line("jail: unavailable") end
  end

  -- data directory ----------------------------------------------------------
  local p, perr = M.paths()
  head("data directory")
  if not p then
    kv("path", "(cannot resolve)")
    problem(perr)
    line("")
    line(perr)
    return table.concat(L, "\n"), false, problems
  end
  -- What the harness is actually using, which is bog.userdir. Normally that is
  -- what the policy chose; a test or the studio can repoint it, and a doctor
  -- that reported the policy's answer instead would be describing a directory
  -- nothing is reading.
  local data = bog.userdir or p.data
  -- The store can be moved on its own (store.path: BOGGART_STORE), and doctor
  -- must look at the file the harness opens, not where it usually is.
  local okp, spath = pcall(function() return bog.userdir and bog.store and bog.store.path() end)
  local dbpath = (okp and spath) or (data .. "/boggart.db")
  local overlay = data .. "/lua"
  kv("path", data)
  kv("chosen by", data == p.data and p.source or "bog.userdir, set at run time")
  local kind, _, _, dmode = sys.stat(data)
  if kind == "dir" then
    kv("exists", "yes")
    -- bmux recovery refuses a data directory with any group/other bit, and
    -- a BOGGART_HOME made by a plain mkdir is 0755: say so here, not as a 503
    -- in the middle of a recovery. Not on Windows, where the mode is decorative.
    if dmode and package.config:sub(1, 1) ~= "\\" then
      kv("mode", string.format("%04o", dmode))
      if (dmode & 0x3F) ~= 0 then
        warn(data .. string.format(" is mode %04o.", dmode) .. " bmux session recovery " ..
          "needs a private data directory; run `chmod 700 " .. data .. "`.")
      end
    end
    local probe = data .. "/.write-probe-" .. tostring(sys.pid())
    local f = io.open(probe, "wb")
    if f then
      f:close(); os.remove(probe)
      kv("writable", "yes")
    else
      kv("writable", "NO")
      problem(data .. " is not writable. Fix its permissions, or set BOGGART_HOME " ..
        "to a directory you own.")
    end
  elseif kind == nil then
    kv("exists", "no -- it will be created on the next run")
  else
    kv("exists", "NO -- that path is a " .. kind .. ", not a directory")
    problem(data .. " exists and is not a directory. Move it aside, or set " ..
      "BOGGART_HOME to a different path.")
  end
  local freeb, totalb = sys.diskfree(kind == "dir" and data or (p.home or "."))
  if freeb then
    kv("disk", human_bytes(freeb) .. " free of " .. human_bytes(totalb))
    -- 20 MB is not a threshold with theory behind it; it is roughly the point
    -- at which a WAL checkpoint of a working store starts failing.
    if freeb < 20 * 1024 * 1024 then
      problem("Only " .. human_bytes(freeb) .. " free on the volume holding " .. data ..
        ". SQLite will start failing writes; free some space.")
    end
  end
  if p.legacy and p.legacy ~= data and sys.stat(p.legacy) == "dir" then
    kv("note", "an older " .. p.legacy .. " also exists and is NOT being used")
    warn("Two data directories exist: " .. data .. " (in use) and " .. p.legacy ..
      ". Set BOGGART_HOME=" .. p.legacy .. " to go back to the older one.")
  end

  -- workspace: which checkpoint backend undo uses here (lua/snapshot.lua) --
  -- git refs in a repo, boggart's own store elsewhere, or none and why, so a
  -- missing undo is explained before anyone needs it
  do
    head("workspace")
    local okc, cwd = pcall(sys.cwd)
    kv("root", okc and cwd or ".")
    local okd, desc = pcall(function() return require("snapshot").describe(".") end)
    kv("checkpoints", okd and desc or ("unknown: " .. tostring(desc)))
  end

  -- database ----------------------------------------------------------------
  head("database")
  kv("path", dbpath)
  local dbkind, _, dbsize = sys.stat(dbpath)
  if dbkind ~= "file" then
    kv("present", "no -- it will be created on the next run")
  else
    local total = dbsize or 0
    for _, sfx in ipairs({ "-wal", "-shm" }) do
      local k, _, sz = sys.stat(dbpath .. sfx)
      if k == "file" then total = total + (sz or 0) end
    end
    kv("size", human_bytes(dbsize) .. " (" .. human_bytes(total) .. " including wal/shm)")
    local conn, oerr = db.open(dbpath)
    if not conn then
      kv("opens", "NO -- " .. tostring(oerr))
      problem("The store at " .. dbpath .. " cannot be opened: " .. tostring(oerr) ..
        ". Check the permissions on the file and its directory.")
    else
      local rows, qerr = conn:query("PRAGMA integrity_check")
      local verdict = rows and rows[1] and (rows[1].integrity_check or rows[1][1])
      if verdict == "ok" then
        kv("integrity", "ok")
      else
        kv("integrity", "FAILED -- " .. tostring(verdict or qerr))
        problem("The store at " .. dbpath .. " is damaged. Starting boggart will move it " ..
          "aside and create a fresh one; sessions and memory in it will be lost. " ..
          "Nothing is deleted -- the damaged file is kept.")
      end
      local want = bog.store and bog.store.SCHEMA_VERSION or 2
      local sv = bog.store and bog.store.schema_version(conn)
      if sv then
        if sv > want then
          kv("schema", "version " .. sv .. " -- NEWER than this build understands (" .. want .. ")")
          problem("The store was written by a newer boggart (schema " .. sv .. "; this " ..
            "build knows " .. want .. "). Upgrade boggart, or point BOGGART_HOME at a " ..
            "different directory. It will not be opened as it is.")
        else
          kv("schema", "version " .. sv .. " (this build: " .. want .. ")")
        end
      else
        kv("schema", "not recorded yet (pre-schema_version store, or brand new)")
      end
      local function count(sql)
        local r = conn:query(sql)
        return (r and r[1] and (r[1].n or r[1][1])) or 0
      end
      if verdict == "ok" then
        kv("contents", table.concat({
          plural(count("SELECT count(*) AS n FROM sessions"), "session"),
          plural(count("SELECT count(*) AS n FROM memory"), "memory", "memories"),
          plural(count("SELECT count(*) AS n FROM journal"), "journal row"),
          plural(count("SELECT count(*) AS n FROM tools"), "recorded tool"),
        }, ", "))
        local jm = conn:query("PRAGMA journal_mode")
        kv("journal", (jm and jm[1] and (jm[1].journal_mode or jm[1][1])) or "?")
      end
      conn:close()
    end
  end
  -- Quarantined stores from an earlier repair. Reported rather than cleaned:
  -- they are the user's data, and only they can say when it stops mattering.
  local quarantined = {}
  for _, name in ipairs(sys.listdir(data) or {}) do
    if name:match("^boggart%.db%.corrupt%-") and not name:match("%-wal$") and not name:match("%-shm$") then
      quarantined[#quarantined + 1] = name
    end
  end
  if #quarantined > 0 then
    table.sort(quarantined)
    kv("quarantined", plural(#quarantined, "damaged store") .. " kept from earlier repairs:")
    for i = 1, math.min(#quarantined, 5) do line("               " .. quarantined[i]) end
    if #quarantined > 5 then
      line(string.format("               ... and %d more", #quarantined - 5))
    end
    warn(plural(#quarantined, "damaged store file") .. " still occupying space in " ..
      data .. ". Delete them yourself once you are sure you do not want them.")
  end

  -- credentials --------------------------------------------------------------
  head("credentials")
  local apath = auth.path()
  local akind, _, _, amode = sys.stat(apath)
  kv("file", apath .. (akind == "file"
    and string.format("  (mode %04o)", amode or 0) or "  (not created yet)"))
  if akind == "file" and amode and (amode & 0x3F) ~= 0 then
    -- Any group or other bit set on a file holding an API key.
    warn("The credential file " .. apath .. string.format(" is mode %04o.", amode) ..
      " It should be 0600; run `chmod 600 " .. apath .. "`.")
  end
  -- The endpoint presets sit beside it. No keys, but the URLs and models map
  -- out the private endpoints a user talks to, and a build before presets
  -- were written 0600 left them at the umask's 0644.
  local ppath = (apath:match("^(.*)/[^/]*$") or ".") .. "/presets.json"
  local pkind, _, _, pmode = sys.stat(ppath)
  if pkind == "file" then
    kv("presets", ppath .. string.format("  (mode %04o)", pmode or 0))
    if pmode and (pmode & 0x3F) ~= 0 then
      warn("The endpoint presets file " .. ppath .. string.format(" is mode %04o.", pmode) ..
        " It should be 0600; run `chmod 600 " .. ppath .. "` (the next preset save also fixes it).")
    end
  end
  -- Credentials are per provider now, and so is this: reporting "the key"
  -- when there are several would answer a question nobody asked. The provider
  -- is derived from the endpoint, so this is the key that would actually be
  -- sent by the next request.
  -- BBONE-148: whether the values in that file are sealed, where the key is,
  -- and -- the case that needs a person -- a store locked by a lost key.
  if auth.storage then
    local st = auth.storage()
    if st.format == "encrypted" then
      kv("store", "sealed (AES-256-GCM), key in " .. st.key)
    elseif st.format ~= "none" then
      kv("store", st.format .. " (values in the clear)")
      if st.format == "legacy" and st.crypto then
        warn("The credential file is not sealed yet; it will be on the next start or /auth write.")
      end
    end
    if st.locked then
      problem("The credential store is locked: " .. tostring(st.reason) .. ".\n" ..
        "  No stored key is used until the master key (" .. st.key .. ") is back.\n" ..
        "  If it is gone for good, `/auth clear` starts over (every stored key is lost).")
    end
  end
  local masked, source, provider = auth.masked()
  kv("provider", tostring(provider) .. "  (from the endpoint)")
  if masked == "(unset)" then
    kv("api key", "not set for " .. tostring(provider))
  elseif source and source ~= "stored" then
    kv("api key", masked .. "  from " .. source .. " in the environment")
    -- The confusion this exists to end: the environment silently wins, so a
    -- key set with /auth appears to be ignored.
    line("               this OVERRIDES anything stored in the file above")
  else
    kv("api key", masked .. "  from " .. apath)
  end
  -- Keys for other providers, named but never shown: "I set that key, where
  -- did it go" is otherwise unanswerable once more than one exists.
  local others = {}
  for _, name in ipairs({ "anthropic", "deepseek", "local", "custom" }) do
    if name ~= provider then
      local m2 = auth.masked(name)
      if m2 ~= "(unset)" then others[#others + 1] = name end
    end
  end
  if #others > 0 then
    kv("other keys", table.concat(others, ", ") .. "  (not in use here)")
  end
  -- GitHub (BTEAM-55): the stored token's login, else what gh-driven work
  -- falls back to. The login comes from the record `boggart auth github`
  -- wrote; the token itself is never read.
  do
    local okg, gs = pcall(function() return require("githubauth").status() end)
    kv("github", okg and gs or "unknown")
  end
  -- MCP OAuth (BBONE-151): how many http servers hold a token; which ones
  -- and until when is `boggart mcp servers`. Never a token.
  do
    local oko, os_ = pcall(function() return require("mcpoauth").summary() end)
    kv("mcp oauth", oko and os_ or "unknown")
  end
  local base = auth.base_url()
  local envbase = os.getenv("ANTHROPIC_BASE_URL")
  kv("endpoint", (bog.api and bog.api.endpoint() or (base or "https://api.anthropic.com/v1/messages"))
    .. (envbase and "  from ANTHROPIC_BASE_URL" or (base and "  from " .. apath or "  (default)")))
  kv("model", (auth.model() or bog.session.model) ..
    (auth.model() and "  from " .. apath or "  (default)"))
  -- Which model a compaction would summarise on, and why (route.compaction).
  -- That logic reads the store through the harness, so the line is shown only
  -- when boot got far enough to open it.
  do
    local okc, cl = pcall(function()
      return bog.db and bog.session and require("route").compaction_line(bog.session)
    end)
    if okc and cl then line("  " .. cl) end
    -- and how large the model's window is taken to be, and who says so
    local okw, win, from = pcall(function()
      if bog.db and bog.session then return bog.api.context_window(bog.session) end
    end)
    if okw and win then
      kv("context", string.format("%d tokens  (%s), compacts at %d", win, from,
        math.floor(bog.api.compact_threshold(bog.session))))
    end
  end
  if masked == "(unset)" and not base then
    problem("No credentials and no endpoint: boggart cannot reach a model at all.\n" ..
      "  Set one with `/auth key sk-ant-...`, or export ANTHROPIC_API_KEY,\n" ..
      "  or point it at a local server with `/auth url http://127.0.0.1:8000`.")
  end
  if source and source ~= "stored" and akind == "file" then
    warn(source .. " is set, so the key stored in " .. apath
      .. " is not being used for " .. tostring(provider) .. ".")
  end

  -- the model catalog ---------------------------------------------------------
  -- Which providers exist and which are actually usable. "Usable" is the whole
  -- point: sixteen catalogued providers and no keys is a different situation
  -- from sixteen and three, and doctor is where a person looks to find out.
  -- Read through doctor's OWN connection, the way every other section here
  -- does: doctor reports on a store rather than running against it, so it must
  -- not depend on the harness having opened one.
  do
    local conn = select(1, db.open(dbpath))
    if conn then
      local function count(tbl)
        local rows = conn:query("SELECT COUNT(*) AS c FROM " .. tbl)
        return rows and rows[1] and rows[1].c or nil
      end
      local nprov = count("providers")
      if nprov then
        head("model catalog")
        local usable = {}
        for _, pr in ipairs(conn:query("SELECT name,key_slot FROM providers ORDER BY name") or {}) do
          if auth.has_key and auth.has_key(pr.key_slot or pr.name) then
            usable[#usable + 1] = pr.name
          end
        end
        kv("providers", nprov == 0 and "none yet (seeded on first run)"
          or string.format("%d known, %d with a key%s", nprov, #usable,
               #usable > 0 and ("  (" .. table.concat(usable, ", ") .. ")") or ""))
        kv("models", tostring(count("models") or 0) .. "  (`boggart models` lists them)")
        local parts = {}
        for _, r in ipairs(conn:query("SELECT name,spec FROM roles ORDER BY name") or {}) do
          parts[#parts + 1] = r.name .. " = " .. tostring(r.spec):gsub('"', "")
        end
        kv("roles", #parts > 0 and table.concat(parts, ", ") or "none bound")
        if nprov > 0 and #usable == 0 then
          warn("No provider has a credential, so no model can be reached yet.\n"
            .. "  `boggart models` shows them; `/auth key <key> <provider>` sets one.")
        end
      end
      conn:close()
    end
  end

  -- mcp ----------------------------------------------------------------------
  head("mcp servers")
  -- Every source lua/mcpconfig.lua reads: the overlay, a repository's
  -- .mcp.json (never spawned here: approval lives in the store, which doctor
  -- does not open), ~/.claude.json and installed Claude plugins. A server that
  -- may connect is connected, within mcp.connect_timeout_s: "configured" and
  -- "working" are different facts and the second is why anybody runs this.
  -- Never an env or header value.
  local okc, C = pcall(require, "mcpconfig")
  local entries = okc and C.collect() or {}
  if #entries == 0 then
    kv("configured", "none  (" .. overlay .. "/mcp_servers.lua, ~/.claude.json, Claude plugins)")
  else
    local settings = C.settings()
    kv("configured", string.format("%d  (import %s)", #entries, settings.import and "on" or "off"))
    for _, e in ipairs(entries) do
      local name = e.name or "(unnamed)"
      local where = C.describe(e) or ""
      local src = e.source == "claude" and "~/.claude.json"
        or e.source == "claude-project" and "~/.claude.json (project)"
        or e.source == "project" and ".mcp.json" or e.source
      local connected = bog.mcphost and e.name and bog.mcphost.conns[e.name]
      if connected then
        line(string.format("  %-22s %-24s connected, %d tools  [%s]", name, src,
          #((bog.mcphost.tools or {})[name] or {}), bog.mcphost.generation(name)))
      elseif e.state == "ready" then
        local spec = {}
        for k, v in pairs(e.spec) do spec[k] = v end
        spec.timeout_s = spec.timeout_s or settings.timeout_s
        local names, err
        if bog.mcphost then names, err = bog.mcphost.add(spec)
        else err = "the MCP host is not loaded" end
        if names then
          line(string.format("  %-22s %-24s connects, %d tools  %s", name, src, #names, where))
        else
          line(string.format("  %-22s %-24s DOWN: %s", name, src, C.clean(err)))
          if e.source == "overlay" then
            problem("MCP server '" .. name .. "' is configured but will not connect: " ..
              C.clean(err) .. ".\n  Fix or remove it in " .. overlay .. "/mcp_servers.lua.")
          end
        end
      else
        line(string.format("  %-22s %-24s %s%s", name, src, e.state,
          e.reason and (": " .. e.reason) or ""))
      end
    end
  end

  -- overlays -----------------------------------------------------------------
  head("overlay files")
  if bog.safe_mode then
    kv("safe mode", "ON -- overlay Lua and extensions are not loaded this run")
    warn("safe mode is on (--safe or BOGGART_SAFE): nothing under " .. overlay ..
      " is loaded, and no extensions. Start without it to use them again.")
  end
  if sys.stat(overlay) ~= "dir" then
    kv("files", "none  (" .. overlay .. " does not exist)")
  else
    local builtin = {}
    for _, name in ipairs(boggart.embedded_names()) do builtin[name] = true end
    local files, shadows = walk(overlay, "", {}), {}
    local nfiles, unedited, ignored = 0, 0, {}
    local base = M.read_overlay_base(overlay)
    for _, rel in ipairs(files) do
      if rel ~= M.OVERLAY_BASE then nfiles = nfiles + 1 end
      local mod = rel:gsub("%.lua$", "")
      if builtin[mod] and mod ~= rel then
        if M.fixed(mod) then ignored[#ignored + 1] = mod
        elseif M.untouched(overlay, mod, base) then unedited = unedited + 1
        else shadows[#shadows + 1] = mod end
      end
    end
    kv("files", plural(nfiles, "file") .. " under " .. overlay)
    if unedited > 0 then
      kv("unedited", unedited .. " as `boggart init` wrote them; the built-in ones are used until they are edited")
    end
    if #ignored > 0 then
      table.sort(ignored)
      local paths = {}
      for i, mod in ipairs(ignored) do paths[i] = overlay .. "/" .. mod .. ".lua" end
      warn(plural(#ignored, "file") .. " that cannot override a built-in and has no effect:\n  " ..
        table.concat(paths, "\n  ") .. "\n  `boggart --reset <module>` drops one.")
    end
    if #shadows > 0 then
      table.sort(shadows)
      kv("shadowing", plural(#shadows, "built-in module") ..
        " -- these are used instead of the baked-in copy:")
      -- Capped: a long list is not a diagnosis, it is a haystack.
      local SHOWN = 12
      for i = 1, math.min(#shadows, SHOWN) do line("               " .. shadows[i]) end
      if #shadows > SHOWN then
        line(string.format("               ... and %d more", #shadows - SHOWN))
      end
      -- Not a problem: shadowing is the entire point of the overlay. It is a
      -- warning because a stale overlay of a module that has since changed in
      -- the binary is the most confusing failure this program has.
      warn(plural(#shadows, "built-in module") .. " overridden by files in " .. overlay ..
        ".\n  If boggart misbehaves after an upgrade, `boggart --reset` drops them.")
      -- Stale: the overlay was copied from a built-in that has changed since,
      -- so it carries the old code plus whatever was edited. Each is named with
      -- its path, since the fix is per file (diff, merge or `--reset <mod>`).
      local stale = M.stale_overlays(overlay, shadows)
      if #stale > 0 then
        kv("stale", plural(#stale, "overlay") .. " copied from an older core and edited since:")
        for _, st in ipairs(stale) do
          line(string.format("               %s  (from core %s)", st.path, st.core))
          warn("stale overlay " .. st.path .. ": copied from the built-in " .. st.module ..
            " of core " .. st.core .. ", which has changed in this core (" .. tostring(bog.version) ..
            ").\n  Merge your edits into the current module, or `boggart --reset " .. st.module .. "` drops it.")
        end
      end
    end
  end

  -- skills -------------------------------------------------------------------
  head("skills")
  local trust = (bog.skill_trust == "full") and "full" or "sandboxed"
  kv("code trust", trust .. (trust == "full"
    and "  (model-authored skill code runs with FULL io/os/network)"
    or "  (model-authored skill code is sandboxed + budgeted)"))
  local nskills, nprov = 0, 0
  local oks, sk = pcall(require, "skills")
  if oks and sk and sk.list then
    for _, r in ipairs(sk.list()) do
      nskills = nskills + 1
      local s = sk.load(r.name)
      if s and type(s.provides) == "table" then nprov = nprov + #s.provides end
    end
  end
  kv("available", plural(nskills, "skill") .. ", " .. plural(nprov, "provided tool"))
  if trust == "full" then
    warn("skill code trust is FULL: any Lua the model writes into a skill runs with full "
      .. "authority. `/trust sandboxed` (or unset BOGGART_SKILL_TRUST) to sandbox it.")
  end

  -- code search --------------------------------------------------------------
  -- Which backend `code_search` will use right now: a code-intelligence server
  -- if connected, else boggart's own bm25 index, else grep.
  head("code search")
  local stn = bog.station
  local zmq_up = stn and stn.up and stn.up()
  local station = bog.tools and bog.tools.registry
    and bog.tools.registry["mcp__llm-station__code_search"] ~= nil
  local nidx = (bog.store and bog.store.code_index_count and bog.store.code_index_count()) or 0
  kv("backend", zmq_up and "llm-station (native ZMQ, ranked, AST-aware)"
    or (station and "llm-station (MCP, ranked, AST-aware)"
    or (nidx > 0 and "native bm25 index" or "grep (native index not built yet)")))
  kv("llm-station", zmq_up and ("ZMQ " .. (stn.conn and stn.conn:endpoint() or ""))
    or (station and "connected (MCP)" or "not connected"))
  kv("native index", nidx > 0 and (nidx .. " files indexed") or "empty (builds on first code_search)")
  -- Which llm-station binary would be launched, where it was found, and
  -- whose daemon is serving this workspace (boggart never stops an external one).
  local okr, rows = pcall(function() return (require("llmstation").report((sys.cwd and sys.cwd()) or ".")) end)
  if okr and type(rows) == "table" then
    for _, r in ipairs(rows) do kv("station " .. r[1], r[2]) end
  end

  -- The native ZMQ transport gets its own section when the binary carries it;
  -- built-but-down is worth explaining, not-built is not worth mentioning
  -- (the voice rule).
  local stlib = rawget(_G, "station")
  if stlib and stlib.built and stlib.built() then
    head("station transport")
    if zmq_up then
      kv("status", "up (" .. (stn.conn and stn.conn:endpoint() or "?") .. ")")
    else
      kv("status", "down: " .. tostring(stn and stn.why or "?"))
      local ep = stlib.endpoint(".")
      kv("endpoint", ep or "workspace not registered with llm-station")
    end
    kv("rule", "ZMQ when up; native tiers when down; MCP only for unbuilt binaries "
      .. "or BOGGART_STATION_FORCE_MCP=1")
    if stn and stn.pending then
      local st = stn.stats or {}
      kv("requests", string.format("%d in flight, %d cancelled, %d uncertain, %d reconciled after reconnect",
        #stn.pending(), st.cancelled or 0, st.uncertain or 0, st.reconciled or 0))
      if (st.uncertain or 0) > 0 then
        warn("some station requests ended without a reply; their effects are not proven absent")
      end
    end
  end

  -- ZMQ plugins: only when some endpoint is configured (opt-in, like voice).
  local okz, zrows = pcall(function() return require("zplugin").status() end)
  local okc, zconf = pcall(function() return require("zplugin").configured() end)
  if okz and #zrows == 0 and okc and #zconf > 0 then
    -- `boggart doctor` runs in its own process, which serves nothing
    head("zmq plugins")
    for _, ep in ipairs(zconf) do kv(ep, "configured; served by interactive sessions") end
    local z = rawget(_G, "zmq")
    if not (z and z.built and z.built()) then
      warn("plugin endpoints are configured but this build has no ZMQ (-DBOGGART_ZMQ=ON)")
    end
  elseif okz and #zrows > 0 then
    head("zmq plugins")
    for _, r in ipairs(zrows) do
      if r.up then
        kv(r.endpoint, #r.plugins > 0
          and (table.concat(r.plugins, ", ") .. " (" .. r.tools .. " tools)")
          or "listening, no plugin connected")
      else
        kv(r.endpoint, "not served")
        warn("plugin endpoint " .. r.endpoint .. " is not served: " .. tostring(r.why))
      end
    end
  end

  -- voice --------------------------------------------------------------------
  -- Only worth a section when the binary was built with voice; otherwise it is
  -- an off-by-default feature nobody asked doctor about.
  if voice and voice.built and voice.built() then
    head("voice")
    local model = voice.model_path and voice.model_path() or nil
    if voice.available and voice.available() then
      kv("status", "ready")
      kv("model", model or "(resolved)")
    else
      kv("status", "no model")
      kv("model", (model or "?") .. "  (missing)")
      warn("voice is built but has no whisper model. Download ggml-base.en.bin to "
        .. tostring(model) .. " (Hugging Face: ggerganov/whisper.cpp), or set "
        .. "BOGGART_WHISPER_MODEL. Then dictate with Ctrl-V (cTUI) or the mic button (studio).")
    end
    local sil = os.getenv("BOGGART_VOICE_SILENCE_MS")
    kv("auto-stop", (sil and tonumber(sil) and tonumber(sil) > 0)
      and (sil .. " ms of silence") or "off (toggle to stop; set BOGGART_VOICE_SILENCE_MS to enable)")
    local okp, prefs = pcall(require, "voiceprefs")
    local dev = okp and prefs.settings().device or os.getenv("BOGGART_VOICE_DEVICE")
    kv("microphone", dev or "system default (choose with /voice device)")
    if voice.sources then
      for _, src in ipairs(voice.sources()) do
        if src.name == "system" then
          kv("system audio", src.available and "available (/voice source system)" or tostring(src.why))
        end
      end
    end
  end

  -- extensions (lua/ext.lua) ------------------------------------------------
  -- What this run loaded and from where, so "my extension is not there" has
  -- an answer: not named anywhere, or named and failing.
  head("extensions")
  local exts = bog.extensions or {}
  if #exts == 0 then
    line("  none")
  end
  for _, e in ipairs(exts) do
    local where = e.source .. (e.path and (", " .. e.path) or "")
    if e.ok then
      local okx, extm = pcall(require, "ext")
      local owns = okx and extm.summary and extm.summary(e.name)
      kv(e.name, (e.unloaded and "unloaded" or "loaded") ..
        (e.pack and (" pack " .. e.pack .. " " .. tostring(e.version)) or "") .. " (" .. where .. ")" ..
        (owns and not e.unloaded and (": " .. owns) or ""))
    else
      kv(e.name, "FAILED (" .. where .. "): " .. tostring(e.error))
      warn("extension " .. e.name .. " failed to load: " .. tostring(e.error))
    end
  end
  for _, n in ipairs(bog.extension_notes or {}) do kv("note", n) end
  local ok_modes, modes = pcall(require, "modes")
  if ok_modes then
    for _, m in ipairs(modes.list()) do kv("mode", m.name .. (m.help and ("  " .. m.help) or "")) end
  end

  -- verdict ------------------------------------------------------------------
  local function numbered(i, s)
    -- Continuation lines line up under the text, not under the number.
    line("  " .. i .. ". " .. tostring(s):gsub("\n%s*", "\n     "))
  end
  head(#problems == 0 and "verdict" or "problems")
  if #problems == 0 then
    line("  Everything checks out.")
  end
  for i, s in ipairs(problems) do numbered(i, s) end
  if #warnings > 0 then
    head("worth knowing")
    for i, s in ipairs(warnings) do numbered(i, s) end
  end
  line("")
  return table.concat(L, "\n"), #problems == 0, problems
end

-- CLI entry: `boggart doctor`. Non-zero exit when something is actually
-- broken, so a script can gate on it.
function M.main()
  local text, ok = M.doctor()
  io.write(text)
  io.flush()
  return ok and 0 or 1
end

return M
