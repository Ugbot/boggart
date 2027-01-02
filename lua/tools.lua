-- tools.lua -- the tool registry: pi-minimal defaults (read/write/edit/bash/
-- list) plus the meta-tools ds4 deliberately lacks (define_tool, reload). User-
-- and model-defined tools are plain .lua files under ~/.boggart/lua/tools/,
-- loaded fresh every time this module initializes (so reload re-scans them).
local util = require("util")
-- read, write, edit and list reach files through toolfs, so a host can put
-- something other than the local disk behind them (lua/toolfs.lua).
local toolfs = require("toolfs")
local json = require("json")
local events = require("events")

local M = {}
M.registry = {}

function M.register(name, def)
  M.registry[name] = def
end

-- Register a tool `name` that dispatches to the first AVAILABLE tool in a
-- fallback chain. "Available" = the target is registered right now -- an MCP
-- server that is down, a skill that was not granted, or a binary that is not
-- installed all make their tools simply absent. This is how a stable logical
-- name ("code_search") can PREFER a rich implementation
-- (mcp__llm-station__bm25_search) and fall back to a built-in (bash grep) when
-- it is not there, so the model calls one name and gets the best available.
--
-- `chain` is an ordered list; each entry is either a tool name (args passed
-- through unchanged) or { tool = name, adapt = function(args) -> args } to remap
-- arguments when the fallback's schema differs. A typed tool_not_found can
-- fall back only when the gate rules out uncertain effects. Connection-loss
-- prose alone is never proof that dispatch did not execute.
function M.register_fallback(name, description, input_schema, chain)
  M.register(name, {
    description = description,
    input_schema = input_schema or { type = "object", properties = {} },
    fallback_chain = chain, -- introspectable by `tools`/doctor
    -- every target is called through the invocation gate and judged as itself
    effect = "mediated",
    run = function(args)
      local tried, last = {}, nil
      for _, c in ipairs(chain) do
        local target = type(c) == "table" and c.tool or c
        -- a server the project switched off is not available to its turns:
        -- the next implementation is, as when the server is down
        local turn = require("invoke").turn()
        local off = turn and require("thread").hidden_mcp_server(target, turn.workdir)
        if target ~= name and M.registry[target] and not off then
          tried[#tried + 1] = target
          local a = (type(c) == "table" and c.adapt) and c.adapt(args) or args
          local res,err,receipt = require("invoke").call(nil,target,a,{registry=M,legacy_string=true})
          if err then
            res = err.message:find("^Tool error:") and err.message
              or ("Tool error: ["..err.code.."] "..err.message)
            if receipt.status=="uncertain" then
              return "Tool error: [uncertain] "..err.message
            end
          end
          if err and err.code=="tool_not_found" then last=res
          else return res end
        end
      end
      return last or ("Tool error: [tool_not_found] no available implementation for '"
        .. name .. "' (chain: " .. table.concat(tried, ", ") .. ")")
    end,
  })
end

-- ---- default tools ---------------------------------------------------------

-- Views stay open across reads of the same file (paging through a big log
-- re-indexes nothing): keyed by path, valid while size and mtime match.
local view_cache, view_order = {}, {}
local function cached_view(path, size, mtime)
  local c = view_cache[path]
  if c and c.size == size and c.mtime == mtime then return c.v end
  if c then pcall(c.v.close, c.v); view_cache[path] = nil end
  local v = sys.view(path)
  if not v then return nil end
  view_cache[path] = { v = v, size = size, mtime = mtime }
  view_order[#view_order + 1] = path
  if #view_order > 4 then
    local old = table.remove(view_order, 1)
    local oc = view_cache[old]
    if oc and old ~= path then pcall(oc.v.close, oc.v); view_cache[old] = nil end
  end
  return v
end

-- A FIFO, socket or device at a path is not a file to read or write: opening
-- one blocks (a FIFO with nobody on the other end hangs the agent) or reaches
-- a device (BSWARM-61). perm's guard refuses these first; this holds when the
-- guards are off or a tool is run directly.
local function special_path(path, tool)
  if toolfs.stat(path) == "other" then
    return M.err(M.ERR.validation, "%s: %s is not a regular file (a FIFO, socket or device)", tool, path)
  end
end

-- read_source(path) -> text | nil: where a read's text comes from when it is
-- not the disk. An editor that drives Boggart over ACP holds the files the
-- person has open, edits not yet saved included; lua/acp.lua sets this so a
-- session's reads see what the editor sees. nil (the default, or the hook
-- declining) reads the disk. The permission guard has judged the call before
-- this runs, so the hook is only another place to read from.
M.read_source = nil

-- write_sink(path, content): told of every write the write/edit tools have
-- just made to the disk. lua/acp.lua sets it so an editor that offers
-- fs.writeTextFile gets the same text into its buffer, rather than holding a
-- stale one the person might save over the agent's change. The disk stays
-- the record (checkpoints and diffs read it); a sink that fails changes
-- nothing about the result.
M.write_sink = nil
local function sink(path, content)
  if M.write_sink and type(path) == "string" and type(content) == "string" then
    pcall(M.write_sink, path, content)
  end
end

local function tool_read(a)
  local path = a.path
  if type(path) ~= "string" then return M.err(M.ERR.validation, "read requires 'path'") end
  local special = special_path(path, "read")
  if special then return special end
  -- The header calls the next chunk `continue_offset`, so models send `offset`
  -- back. Ignoring it re-read the first chunk and looked like an answer.
  local first = tonumber(a.start_line) or tonumber(a.offset) or 1
  local sourced
  if M.read_source then
    local okh, t = pcall(M.read_source, path)
    if okh and type(t) == "string" then sourced = t end
  end
  -- Size FIRST (BOG-24): a whole-file read of something huge is refused before
  -- a byte is read, and a range of a big file goes through a lazy view
  -- (src/lview.c) that reads only the lines asked for.
  local kind, mtime, size = toolfs.stat(path)
  if kind == "file" and sys.view and toolfs.is_local() and not a.whole and not sourced then
    local okv, out = pcall(function()
      local v = cached_view(path, size, mtime)
      if not v then return nil end
      local start = math.max(1, math.floor(first))
      local maxl = math.max(1, math.floor(tonumber(a.max_lines) or 120))
      local got = v:lines(start, start + maxl - 1)
      local n, complete = v:count()
      if not complete and #got == maxl then v:line(start + maxl) end   -- know whether more follows
      n, complete = v:count()
      -- the same arithmetic the whole-file path always used, when the count is known
      local last = complete and math.min(n, start + maxl - 1) or (start + #got - 1)
      local out = {}
      for i, line in ipairs(got) do out[i] = string.format("%d\t%s", start + i - 1, line) end
      local total = complete and tostring(n) or (">=" .. n .. " (still indexing)")
      local header = string.format("%s lines %d-%d of %s", path, start, last, total)
      if (not complete) or last < n then header = header .. string.format(" (continue_offset=%d)", last + 1) end
      return header .. "\n" .. table.concat(out, "\n")
    end)
    if okv and out then return out end
  end
  if not sourced and kind == "file" and a.whole and (size or 0) > 16 * 1024 * 1024 then
    return M.err(M.ERR.too_large, "file too large (>16MiB) to read whole: read a range (start_line, max_lines)")
  end
  local data, err = sourced, nil
  if not data then data, err = toolfs.read(path) end
  if not data then return M.err(M.ERR.capability, "cannot read " .. path .. ": " .. tostring(err)) end
  if #data > 16 * 1024 * 1024 then return M.err(M.ERR.too_large, "file too large (>16MiB)") end

  -- split into lines
  local lines = {}
  for line in (data .. "\n"):gmatch("(.-)\n") do lines[#lines + 1] = line end
  -- gmatch above yields a trailing empty element for the final newline; drop it
  if lines[#lines] == "" then lines[#lines] = nil end
  local total = #lines

  if a.whole then
    return string.format("%s (%d lines)\n%s", path, total, data)
  end

  local start = math.max(1, math.floor(first))
  local maxl = math.max(1, math.floor(tonumber(a.max_lines) or 120))
  local last = math.min(total, start + maxl - 1)
  local out = {}
  for i = start, last do out[#out + 1] = string.format("%d\t%s", i, lines[i]) end
  local header = string.format("%s lines %d-%d of %d", path, start, last, total)
  if last < total then
    header = header .. string.format(" (continue_offset=%d)", last + 1)
  end
  return header .. "\n" .. table.concat(out, "\n")
end

-- Take (or refresh) this agent's write claim on a path and describe any
-- contention. Returns note, refused: note is "" normally, or a short line when
-- another agent already holds the file; refused is set only in claims "refuse"
-- mode (claims.mode()), and then the caller must not write. In the default
-- "warn" mode the edit still proceeds -- a claim is advisory (real isolation is
-- a git worktree) and the note is how a coordinator learns two agents landed on
-- one file. pcall because the claim table is bounded and a full one must never
-- turn a write into an error.
local function claim_note(path)
  local claims = bog and bog.claims
  if not claims then return "" end
  -- pcall returns (ok, claim_ret1, claim_ret2). On a contested write claim()
  -- returns (nil, holder), so the holder is the THIRD value here, not the
  -- second -- getting that wrong swallows every contention note.
  local ok, got, holder = pcall(claims.claim, path, "write")
  if not ok then return "" end            -- table full or errored: stay quiet
  if got == true then return "" end       -- we hold it now, no contention
  holder = (type(holder) == "string") and holder or "held by another agent"
  if claims.mode and claims.mode() == "refuse" then
    return "", M.err(M.ERR.permission, "%s is %s; nothing was written -- claim other work, "
      .. "or wait for it to be released", tostring(path), holder)
  end
  return "\n(note: this file is also " .. holder .. " -- coordinate or use a worktree)"
end

-- Tell the unit invocation this actor is running (if any) which file a built-in
-- tool just wrote, for its skill's code verify (skills.record_saved). A write
-- that landed must never be reported as failed because of the bookkeeping.
local function note_saved(path)
  pcall(function() require("skills").record_saved(path, nil, true) end)
end

local function tool_write(a)
  if type(a.path) ~= "string" then return M.err(M.ERR.validation, "write requires 'path'") end
  if type(a.content) ~= "string" then return M.err(M.ERR.validation, "write requires string 'content'") end
  local special = special_path(a.path, "write")
  if special then return special end
  -- create parent dir
  local parent = a.path:match("^(.*)/[^/]+$")
  if parent and parent ~= "" then toolfs.mkdir_p(parent) end
  local note, refused = claim_note(a.path)
  if refused then return refused end
  local ok, err = toolfs.write(a.path, a.content)
  if not ok then return M.err(M.ERR.runtime, tostring(err)) end
  local n = select(2, a.content:gsub("\n", "\n")) + 1
  -- Only the write/edit tools announce themselves. A generated tool that
  -- reaches the filesystem another way (sys.exec "sed -i") is invisible here,
  -- and pretending otherwise would be worse than the gap: this is "the agent
  -- used its write tool", not "the disk changed".
  events.emit("file:write", { path = a.path, bytes = #a.content, lines = n })
  sink(a.path, a.content)
  note_saved(a.path)
  local msg = string.format("Wrote %s (%d bytes, %d lines)%s", a.path, #a.content, n, note)
  -- Footgun guard: writing a .lua file into a tools/ dir looks like it defines a
  -- tool, but `write` only touches disk -- nothing is registered until the dir is
  -- rescanned. Say so, and point at the tools that actually close the loop, so an
  -- agent that authored a tool file this way isn't left wondering why it can't
  -- call it. (define_tool both writes AND registers; reload_tools/reload rescan.)
  local d = a.path:match("^(.*)/[^/]+$") or ""
  if a.path:match("%.lua$") and (d == M.tools_dir("global") or d == M.tools_dir("project")
      or d:match("/lua/tools$") or d:match("/projects/[^/]+/tools$")) then
    msg = msg .. "\n\nNote: a file in a tools/ dir is NOT callable until the registry is"
      .. " rescanned. To use it THIS session, call `reload_tools` (rescans tool dirs)"
      .. " or `reload`; or author tools with `define_tool`, which writes AND registers"
      .. " in one step. If none of those are available to you, ask for the `selfmod` skill."
  end
  return msg
end

local function tool_edit(a)
  if type(a.path) ~= "string" then return M.err(M.ERR.validation, "edit requires 'path'") end
  if type(a.old) ~= "string" or a.old == "" then return M.err(M.ERR.validation, "edit requires a non-empty 'old'") end
  if type(a.new) ~= "string" then return M.err(M.ERR.validation, "edit requires 'new'") end
  local special = special_path(a.path, "edit")
  if special then return special end
  local data, err = toolfs.read(a.path)
  if not data then return M.err(M.ERR.capability, "cannot read " .. a.path .. ": " .. tostring(err)) end

  -- count occurrences (plain, non-pattern)
  local first = data:find(a.old, 1, true)
  if not first then return M.err(M.ERR.validation, "`old` not found in " .. a.path) end
  local second = data:find(a.old, first + 1, true)
  if second then return M.err(M.ERR.validation, "`old` matches more than once in " .. a.path .. "; add context to make it unique") end

  local note, refused = claim_note(a.path)
  if refused then return refused end
  local before = data:sub(1, first - 1)
  local after = data:sub(first + #a.old)
  local updated = before .. a.new .. after
  local ok, werr = toolfs.write(a.path, updated)
  if not ok then return M.err(M.ERR.runtime, tostring(werr)) end
  events.emit("file:edit", { path = a.path, bytes = #updated })
  sink(a.path, updated)
  note_saved(a.path)

  -- return post-edit context (ds4 6.4): cheap tokens to save a re-read
  local start_line = select(2, before:gsub("\n", "\n")) + 1
  local new_line_count = select(2, a.new:gsub("\n", "\n")) + 1
  local ulines = {}
  for line in (updated .. "\n"):gmatch("(.-)\n") do ulines[#ulines + 1] = line end
  if ulines[#ulines] == "" then ulines[#ulines] = nil end
  local ctx_from = math.max(1, start_line - 4)
  local ctx_to = math.min(#ulines, start_line + new_line_count + 4)
  local ctx = {}
  for i = ctx_from, ctx_to do ctx[#ctx + 1] = string.format("%d\t%s", i, ulines[i]) end
  return string.format("Edited %s.%s Post-edit context (lines %d-%d of %d):\n%s",
    a.path, note, ctx_from, ctx_to, #ulines, table.concat(ctx, "\n"))
end

-- The file backend patch.commit writes through, or nil for the local disk,
-- where it keeps its temp-file-and-rename path (lua/toolfs.lua).
local function patch_fs()
  if toolfs.is_local() then return nil end
  return { write = toolfs.write, mkdir_p = toolfs.mkdir_p,
    remove = type(toolfs.backend().remove) == "function" and toolfs.remove or nil }
end

-- multi_edit (BBENCH-28): several exact replacements in one file, applied in
-- memory in order; the file is written once, and only if every edit matched.
-- A miss names the edit's index and leaves the file byte-identical.
local function tool_multi_edit(a)
  if type(a.path) ~= "string" then return M.err(M.ERR.validation, "multi_edit requires 'path'") end
  local special = special_path(a.path, "multi_edit")
  if special then return special end
  local data, err = toolfs.read(a.path)
  if not data then return M.err(M.ERR.capability, "cannot read " .. a.path .. ": " .. tostring(err)) end
  local P = require("patch")
  local updated, at = P.apply_edits(data, a.edits)
  if not updated then
    return M.err(M.ERR.validation, "%s in %s; no edit was applied", tostring(at), a.path)
  end
  local note, refused = claim_note(a.path)
  if refused then return refused end
  local ok, cerr = P.commit({ { kind = "update", path = a.path, dest = a.path, old = data, new = updated } },
    patch_fs())
  if not ok then return M.err(M.ERR.runtime, tostring(cerr)) end
  events.emit("file:edit", { path = a.path, bytes = #updated })
  sink(a.path, updated)
  note_saved(a.path)
  local where = {}
  for i, l in ipairs(at) do where[#where + 1] = string.format("%d@%d", i, l) end
  return string.format("Edited %s: %d edits applied (edit@line: %s).%s",
    a.path, #at, table.concat(where, " "), note)
end

-- apply_patch (BBENCH-28): a git unified diff or a Codex patch envelope over
-- one or more files. Every hunk of every file is located before anything is
-- written; the writes are staged to temp files and renamed into place, and a
-- failure part way puts back what had already changed.
local function tool_apply_patch(a)
  local P = require("patch")
  local files, perr = P.parse(a.patch)
  if not files then return M.err(M.ERR.validation, "%s; nothing was applied", tostring(perr)) end
  local cwd = (type(a.cwd) == "string" and a.cwd ~= "") and a.cwd or nil
  local fs = patch_fs()
  local changes, err = P.plan(files, { cwd = cwd,
    read = fs and function(p) return (toolfs.read(p)) end or nil,
    exists = fs and function(p) return toolfs.stat(p) ~= nil end or nil })
  if not changes then return M.err(M.ERR.validation, "%s; nothing was applied", tostring(err)) end
  local notes = {}
  for _, c in ipairs(changes) do
    local n, refused = claim_note(c.dest or c.path)
    -- all or nothing, like the hunks: one refused file applies none of them
    if refused then return refused end
    if n ~= "" then notes[#notes + 1] = n end
  end
  local ok, cerr = P.commit(changes, fs)
  if not ok then return M.err(M.ERR.runtime, tostring(cerr)) end
  local lines = {}
  for _, c in ipairs(changes) do
    if c.kind == "delete" then
      events.emit("file:delete", { path = c.path })
      lines[#lines + 1] = "deleted " .. c.path
    else
      events.emit(c.kind == "add" and "file:write" or "file:edit", { path = c.dest, bytes = #c.new })
      sink(c.dest, c.new)
      note_saved(c.dest)
      lines[#lines + 1] = (c.kind == "add" and "added " or c.kind == "move" and ("moved " .. c.path .. " -> ")
        or "updated ") .. c.dest
    end
  end
  if files.modes then
    lines[#lines + 1] = "left as it was, for chmod: the mode of " .. table.concat(files.modes, ", ")
  end
  return string.format("Applied patch to %d file(s):\n%s%s", #changes, table.concat(lines, "\n"),
    table.concat(notes))
end

-- The calling agent's own working directory (a child with a worktree of its
-- own, BMUX-148), or nil: it works where the process does. A worker state,
-- which runs one agent's turn, replaces this with that agent's (workers.lua).
function M.agent_workdir()
  local sched = bog and bog.sched
  local aid = sched and sched.current and sched.current()
  local rec = aid ~= nil and bog.thread and bog.thread.live_recs and bog.thread.live_recs[aid]
  if rec and type(rec.workdir) == "string" and rec.workdir ~= "" then return rec.workdir end
  -- a code-mode run started from a server pane (lua/mcpcode.lua)
  local turn = require("invoke").turn()
  return turn and turn.anchor and turn.workdir or nil
end

-- Where a bash call starts: the calling agent's directory, the bound thread's
-- worktree when a thread turn is running (threadops binds it), else the
-- project root.
function M.bash_dir()
  local own = M.agent_workdir()
  if own then return own end
  local tops = package.loaded.threadops
  if type(tops) == "table" and type(tops.current_cwd) == "function" then
    local okc, wt = pcall(tops.current_cwd)
    if okc and type(wt) == "string" and wt ~= "" then return wt end
  end
  local okr, root = pcall(M.project_root)
  if okr and type(root) == "string" and root ~= "" then return root end
  return nil
end

-- The live output of a bash call, as tool:output events (BMUX-223): for a
-- watcher (a thread's turn pane) to show while the command runs. Batched to a
-- few events a second and capped per call; the tool result still carries the
-- output the model sees. Each event names its call (invocation_id, as
-- tool:before does), so calls that overlap stay apart. Control bytes are the
-- reader's to strip.
M.OUTPUT_STREAM_MAX = 64 * 1024
M.OUTPUT_STREAM_MS = 150
-- past this many events a call, output goes out only in 4 KB batches, so a
-- slow drip cannot crowd a thread's replay log (threadapi keeps 1000 events)
M.OUTPUT_STREAM_EVENTS = 64
function M.bash_spec(cmd, timeout)
  if not events.any("tool:output") then return cmd, function() end end
  local uv = require("uv")
  local sid = events.session_id()
  local okc, corr = pcall(function() return require("invoke").correlation() end)
  local iid = okc and corr.parent_id or nil
  local pending, sent, last, capped, count, held = {}, 0, 0, false, 0, 0
  local timer
  local function flush()
    if timer then pcall(function() timer:stop(); timer:close() end); timer = nil end
    if #pending == 0 then return end
    local text = table.concat(pending); pending = {}; held = 0
    count = count + 1
    pcall(events.emit, "tool:output", { session = sid, name = "bash", text = text, invocation_id = iid })
    last = uv.now()
  end
  local spec = { cmd = cmd, timeout_s = timeout }
  spec.on_chunk = function(chunk)
    if capped then return end
    if sent + #chunk > M.OUTPUT_STREAM_MAX then
      chunk = chunk:sub(1, M.OUTPUT_STREAM_MAX - sent)
      capped = true
    end
    sent = sent + #chunk
    pending[#pending + 1] = chunk; held = held + #chunk
    if capped then pending[#pending + 1] = "\n[live output capped; the result has the rest]\n" end
    local due = uv.now() - last >= M.OUTPUT_STREAM_MS
    if count >= M.OUTPUT_STREAM_EVENTS then due = held >= 4096 end
    if capped or due then return flush() end
    -- A command that prints and then goes quiet: what is pending goes out when
    -- its interval is up, not with the next chunk or the command's end. One
    -- shot, so a call that is killed leaves nothing running.
    if not timer and count < M.OUTPUT_STREAM_EVENTS then
      timer = uv.new_timer()
      timer:start(math.max(1, M.OUTPUT_STREAM_MS - (uv.now() - last)), 0, flush)
    end
  end
  -- the caller flushes what is still pending when the command ends, so it
  -- goes out before tool:result
  return spec, flush
end

-- A shell the model drives carries a marker in its environment, so a boggart
-- CLI started from it knows a person did not type the command. `boggart story`
-- reads it: an agent's write there is a proposal, not the author's edit
-- (BSWARM-66). The marker goes in the command, not in an env table, because
-- proc's env is the child's whole environment and the shell must keep the rest.
M.AGENT_SHELL_ENV = "BOGGART_AGENT_SHELL"
function M.mark_agent_shell(cmd)
  if sys.caps().shell_kind == "cmd" then
    return 'set "' .. M.AGENT_SHELL_ENV .. '=1" && ' .. cmd
  end
  return M.AGENT_SHELL_ENV .. "=1; export " .. M.AGENT_SHELL_ENV .. "; " .. cmd
end

local function tool_bash(a)
  if type(a.command) ~= "string" then return M.err(M.ERR.validation, "bash requires 'command'") end
  local timeout = tonumber(a.timeout_sec) or 120
  -- proc.run, not sys.exec: under the swarm scheduler this yields between
  -- polls so a long build no longer freezes every other agent (and every
  -- in-flight LLM stream with it). Off a coroutine it blocks on the loop,
  -- which is the same observable behaviour as before.
  -- Run where the project works. A named project's first root is its anchor
  -- (see project_root), so `bash` starts in the body of work you said you were
  -- doing rather than wherever the shell happened to be launched -- which is
  -- what makes switching projects mean anything for commands. `cd` inside the
  -- command still wins, as it always did.
  --
  -- A thread's turn runs in the thread's worktree (BMUX-244), never in the
  -- project's first root, which is the serve's own checkout.
  --
  -- `cwd` is where this one command starts, relative to that directory. The
  -- permission layer judges it apart from the command (perm.bash_cwd). It never
  -- moves the jail: the model names it, and what the jail leaves writable is
  -- the agent's own workspace whatever the model says.
  local cmd = a.command
  local workspace = M.bash_dir() or sys.cwd()
  local start = workspace
  if type(a.cwd) == "string" and a.cwd ~= "" then
    local dir = a.cwd
    if dir:sub(1, 1) ~= "/" and not dir:match("^%a:[/\\]") then dir = workspace .. "/" .. dir end
    if sys.stat(dir) ~= "dir" then return M.err(M.ERR.validation, "bash: no such directory: %s", a.cwd) end
    start = dir
  end
  if start ~= "" and sys.stat(start) == "dir" and start ~= sys.cwd() then
    -- Single quotes: inside double quotes the shell still expands a $ or a
    -- backtick in the directory's name.
    local dir = sys.caps().shell_kind == "cmd" and '"' .. start .. '"' or "'" .. start:gsub("'", "'\\''") .. "'"
    cmd = "cd " .. dir .. " && " .. cmd
  end
  local spec, flush = M.bash_spec(M.mark_agent_shell(cmd), timeout)
  -- The OS jail (lua/jail.lua): the text check in perm.lua cannot see what a
  -- program does once it starts; the jail holds it to the workspace.
  -- the table form takes its timeout from the spec, not the second argument
  if type(spec) == "string" then spec = { cmd = spec, timeout_s = timeout } end
  local jspec, jail_info = require("jail").wrap(spec, workspace)
  if not jspec then return M.err(M.ERR.permission, "%s", jail_info) end
  local r = require("proc").run(jspec, timeout)
  flush()
  local out = r.out or ""
  local shaped = util.shape_result(out, { max_bytes = 6000, head_lines = 100 })
  local status = string.format("[exit=%d%s]", r.code, r.timed_out and " TIMED OUT" or "")
  if jail_info and r.code ~= 0 and require("jail").denied(out) then
    return M.err(M.ERR.permission, "%s\n%s\n%s", require("jail").explain(jail_info), status, shaped)
  end
  if jail_info and r.code ~= 0 then
    local note = require("jail").network_note(jail_info, out)
    if note then shaped = shaped .. "\n" .. note end
  end
  if shaped == "" then return status .. " (no output)" end
  return status .. "\n" .. shaped
end

local function tool_list(a)
  local path = a.path or "."
  local names, err = toolfs.listdir(path)
  if not names then return M.err(M.ERR.capability, "cannot list " .. path .. ": " .. tostring(err)) end
  table.sort(names)
  local out = {}
  for _, name in ipairs(names) do
    local kind = toolfs.stat(path .. "/" .. name)
    out[#out + 1] = (kind == "dir") and (name .. "/") or name
  end
  return string.format("%s (%d entries)\n%s", path, #names, table.concat(out, "\n"))
end

-- ---- model-defined tools ---------------------------------------------------

-- ---------------------------------------------------------------------------
-- The capability surface for generated tools
--
-- Generated Lua composes mediated capabilities through invoke. It receives no
-- raw filesystem, database, module loader, or mutable host standard-library
-- tables. Installed trusted Lua/native modules remain privileged: this is an
-- application capability boundary, not an OS sandbox. See docs/invocation.md.
-- Environment lookup excludes common credential variable names; shell access
-- is separately admitted through the sys.exec/bash permission alias.
-- The secret-name patterns are defined once, in lua/secretish.lua, and shared
-- with the test runner's environment builder (lua/testrun/env.lua).
local secretish = require("secretish")
local function safe_getenv(name)
  if type(name) ~= "string" or #name>4096 then return nil end
  if secretish.is_secret(name) then return nil end
  return os.getenv(name)
end

local SAFE_OS = { time = os.time, date = os.date, clock = os.clock,
                  getenv = safe_getenv, difftime = os.difftime }

-- Sandboxed coroutines inherit the caller's active debug hook. Native
-- coroutine.create does not do this, which otherwise lets generated code move
-- a runaway loop into a child coroutine and escape both inner and outer limits.
local hook_controls=setmetatable({}, {__mode="k"})
-- Shared across candidate/reloaded tools generations; generated code cannot
-- obtain this metatable. A reload must not replace active source restrictions.
local string_mt=debug.getmetatable("")
local source_state=rawget(string_mt,"__boggart_source_state")
if not source_state then
  source_state={limits=setmetatable({}, {__mode="k"}),failures=setmetatable({}, {__mode="k"})}
  rawset(string_mt,"__boggart_source_state",source_state)
end
-- resources[co] marks a native failure that was a size or allocation bound,
-- so bounded_call can report it as resource_limit without trusting the text.
source_state.resources=source_state.resources or setmetatable({}, {__mode="k"})
local restricted_limits,native_failure=source_state.limits,source_state.failures
local native_resource=source_state.resources
-- runs[co] is the run budget (see new_run) a sandboxed coroutine charges its
-- tools.call crossings to. Children inherit it at create, so a program cannot
-- start a fresh budget by moving its calls into a coroutine.
source_state.runs=source_state.runs or setmetatable({}, {__mode="k"})
local run_scopes=source_state.runs
-- The last failure protected_timed raised, with whether it was a
-- resource bound. Set by the host only, never by generated code.
local last_source_failure
local SAFE_COROUTINE = {}
for k, v in pairs(coroutine) do SAFE_COROUTINE[k] = v end
SAFE_COROUTINE.create = function(fn)
  local co = coroutine.create(fn)
  require("invoke").inherit(co)
  run_scopes[co]=run_scopes[coroutine.running()]
  local parent=restricted_limits[coroutine.running()]
  if parent then restricted_limits[co]=sys.memlimit(M.LIMITS.memory_kb*1024,parent) end
  local hook, mask, count = debug.gethook()
  if hook then debug.sethook(co, hook, mask, count) end
  return co
end
local coroutine_hooks=setmetatable({}, {__mode="k"})
local function operate_coroutine(operation,co,...)
  if type(co)~="thread" then return coroutine[operation](co,...) end
  local old,old_mask,old_count=debug.gethook(co)
  local current,mask,count=debug.gethook()
  local previous=old and coroutine_hooks[old]
  -- Do not reset or re-wrap a hook already containing this resumer. In
  -- particular, a normal yield/resume loop keeps one flat hook plan.
  if current and current~=old and not (previous and previous.members[current]) then
    local entries,members={},{}
    if previous then
      for _,entry in ipairs(previous.entries) do entries[#entries+1]=entry; members[entry.fn]=true end
    elseif old then
      entries[1]={fn=old,mask=old_mask or "",count=old_count or 0,ticks=0}; members[old]=true
    end
    entries[#entries+1]={fn=current,mask=mask or "",count=count or 0,ticks=0}; members[current]=true
    local quantum,both_mask=0,""
    for _,entry in ipairs(entries) do
      if entry.count>0 then
        if quantum==0 then quantum=entry.count
        else local a,b=quantum,entry.count; while b~=0 do a,b=b,a%b end; quantum=a end
      end
      for _,event in ipairs({"c","r","l"}) do
        if entry.mask:find(event,1,true) and not both_mask:find(event,1,true) then both_mask=both_mask..event end
      end
    end
    local function charge(entry,event,line)
      local ok,err=pcall(entry.fn,event,line)
      if not ok then
        local control=hook_controls[entry.fn]
        if control then control.failure=err end
        error(err,0)
      end
    end
    local function combined(event,line)
      for _,entry in ipairs(entries) do
        if event=="count" then
          entry.ticks=entry.ticks+quantum
          if entry.count>0 and entry.ticks>=entry.count then
            entry.ticks=entry.ticks-entry.count; charge(entry,event,line)
          end
        else
          local code=event=="line" and "l" or event=="return" and "r" or "c"
          if entry.mask:find(code,1,true) then charge(entry,event,line) end
        end
      end
    end
    -- Only an actual rebind resets Lua's hidden remaining-count value. Charge
    -- one quantum per affected identity on that transition; plan counters are
    -- reused, never reset. Ordinary repeated resumes perform no rebind.
    for _,entry in ipairs(entries) do if entry.count>0 then charge(entry,"count") end end
    coroutine_hooks[combined]={entries=entries,members=members}
    debug.sethook(co,combined,both_mask,quantum)
  end
  local limit=restricted_limits[co]
  if operation=="resume" and limit then
    return require("invoke").resume_with(function(thread,...)
      M.check_restricted()
      local result=table.pack(sys.memresume(limit,thread,...))
      if native_failure[thread] or sys.memfailed(limit) then
        local why=native_failure[thread] or "allocation budget exhausted in child"
        local parent=coroutine.running()
        if restricted_limits[parent] then
          native_failure[parent]=why
          if native_resource[thread] or not native_failure[thread] then native_resource[parent]=true end
        end
        return false,"restricted native call: "..why
      end
      return table.unpack(result,1,result.n)
    end,co,...)
  end
  if operation=="close" and limit then
    -- Closing executes finalizers: inherit the closer's restrictions before
    -- activating the allocation ceiling, just as for an ordinary resume.
    return require("invoke").resume_with(function(thread)
      return sys.memclose(limit,thread)
    end,co)
  end
  return require("invoke")[operation](co,...)
end
SAFE_COROUTINE.resume=function(co,...) return operate_coroutine("resume",co,...) end
SAFE_COROUTINE.close=function(co) return operate_coroutine("close",co) end

-- The abort a budget raised, if the hook running this coroutine (or one it is
-- nested inside) has tripped. A budget is enforced by raising an error from the
-- count hook, and an ordinary error can be caught: generated code that wraps
-- its loop in pcall would catch the abort, and since the hook fires inside the
-- hot loop again and again, catch it forever. Once a budget trips, every catch
-- point the sandbox offers asks here first and re-raises instead of returning.
local OUTER_HOOK_ERROR = {}
local function hook_tripped(h, depth)
  depth = depth or 0
  if h == nil then h = debug.gethook() end
  while h and depth < 64 do
    depth = depth + 1
    local control = hook_controls[h]
    if control then
      if control.tripped ~= nil then return control.tripped end
      h = control.previous
    else
      local plan = coroutine_hooks[h]
      if not plan then return nil end
      for _, entry in ipairs(plan.entries) do
        local t = hook_tripped(entry.fn, depth)
        if t ~= nil then return t end
      end
      return nil
    end
  end
  return nil
end
M.hook_tripped = function() return hook_tripped() end

-- Pass a protected call's results through, unless what it caught was (or came
-- after) a budget abort: then raise it again, unchanged, so it reaches the
-- bounded runner that owns the budget. A memory or native-bound failure is
-- sticky per coroutine already; check_restricted re-raises it here too.
local function settle(ok, ...)
  if not ok then
    local stop = hook_tripped()
    if stop ~= nil then error(stop, 0) end
    local e = ...
    if type(e) == "table" and rawget(e, "marker") == OUTER_HOOK_ERROR then error(e, 0) end
    M.check_restricted()
  end
  return ok, ...
end
local function sandbox_pcall(f, ...) return settle(pcall(f, ...)) end
local function sandbox_xpcall(f, handler, ...)
  -- The handler sees the error before xpcall returns and could replace it, so
  -- an abort skips the handler entirely.
  local function guarded(e)
    if hook_tripped() ~= nil then return e end
    if type(e) == "table" and rawget(e, "marker") == OUTER_HOOK_ERROR then return e end
    return handler(e)
  end
  return settle(xpcall(f, guarded, ...))
end

SAFE_COROUTINE.wrap = function(fn)
  local co = SAFE_COROUTINE.create(fn)
  return function(...)
    local packed = table.pack(SAFE_COROUTINE.resume(co, ...))
    if not packed[1] then
      -- Level 2 would prefix position text onto a string abort; keep it whole.
      local stop = hook_tripped()
      if stop ~= nil then error(stop, 0) end
      error(packed[2], 2)
    end
    return table.unpack(packed, 2, packed.n)
  end
end
-- The coroutine library generated code gets: a child that died of a budget
-- abort must not hand the parent a resumable `false, err`.
local function sandbox_coroutine()
  local c = {}
  for k, v in pairs(SAFE_COROUTINE) do c[k] = v end
  c.resume = function(co, ...) return settle(SAFE_COROUTINE.resume(co, ...)) end
  c.close = function(co)
    local r = table.pack(SAFE_COROUTINE.close(co))
    local stop = hook_tripped()
    if stop ~= nil then error(stop, 0) end
    return table.unpack(r, 1, r.n)
  end
  return c
end

-- Every effectful compatibility primitive is admitted as its own capability.
-- This is an application boundary; trusted installed Lua/native code is privileged.
-- The file primitives go through toolfs, as the file tools do, so a host that
-- put another backend there sees generated tools' file access as well.
local primitive_runners = {
  ["sys.read"]=function(p) return toolfs.read(p) end,
  ["sys.write"]=function(p, data) return toolfs.write(p, data) end,
  ["sys.listdir"]=function(p) return toolfs.listdir(p) end,
  ["sys.stat"]=function(p) return toolfs.stat(p) end,
  ["sys.mkdir_p"]=function(p) return toolfs.mkdir_p(p) end,
  ["sys.glob"]=function(p) return toolfs.glob(p) end,
  -- where a relative path is taken from (invoke.lua, anchored)
  ["sys.cwd"]=function()
    local turn=require("invoke").turn()
    return turn and turn.anchor and turn.workdir or sys.cwd()
  end,
}
-- Generated code's sys.exec is the model's shell too: it is marked as bash's
-- is, and runs in the same OS jail (lua/jail.lua). The global sys.exec stays
-- unjailed: trusted internals use it. A refusal is a raised error, as
-- sys.exec's other failures are to generated code.
primitive_runners["sys.exec"] = function(cmd, timeout_sec)
  -- A command is text: the permission layer judges the text it is given, and
  -- a proc spec (argv, env, cwd) would be judged as "table: 0x...", which no
  -- deny rule matches.
  if type(cmd) ~= "string" then error("sys.exec: the command must be a string", 0) end
  local spec, info = require("jail").wrap({ cmd = M.mark_agent_shell(cmd), timeout_s = timeout_sec },
    M.bash_dir() or sys.cwd())
  if not spec then error(info, 0) end
  local r = require("proc").run(spec, timeout_sec)
  local said, denied = require("jail").denial(info, r)
  if said then r.out = (r.out or "") .. "\n" .. said .. "\n" end
  if denied then r.sandbox_denied = true end
  return r
end
local primitive_effects={read="read",write="write",listdir="read",stat="read",glob="read",cwd="pure",home="pure",tmpdir="pure",pid="pure",re_find="pure",re_gsub="pure",width="pure",wtake="pure"}
-- A path realpath cannot resolve may still name a symlink: a dangling link
-- (its target missing) is lstat-able, and opening it for write creates the
-- TARGET, wherever that is (BRAIN-46). Walk the prefixes left to right; at the
-- first one that does not exist nothing below it can be a link, so stop. A
-- link whose realpath fails is resolved the way the kernel would open it
-- (perm.resolve_path follows each link component by component), so the gate sees
-- the target, not the spelling, and refuses one outside the allowed root.
local function through_dangling_link(path, uv)
  local absolute=path:sub(1,1)=="/" and path or (uv.cwd().."/"..path)
  local prefix=""
  for comp in absolute:gmatch("[^/]+") do
    prefix=prefix.."/"..comp
    local st=uv.fs_lstat(prefix)
    if not st then return nil end
    if st.type=="link" and not uv.fs_realpath(prefix) then
      local resolved=require("perm").resolve_path(absolute, uv)
      return assert(resolved, "unresolvable symlink: "..prefix)
    end
  end
  return nil
end
-- Under a file backend that is not the local disk (lua/toolfs.lua) there are
-- no disk symlinks to see through, and the path may not exist on this machine
-- at all: the gate judges the path spelled out, made absolute and with '.'
-- and '..' folded, which is what the backend will be asked for.
local function lexical(path)
  local absolute=path:sub(1,1)=="/" and path or (require("uv").cwd().."/"..path)
  local comps={}
  for c in absolute:gmatch("[^/]+") do
    if c==".." then
      assert(#comps>0, "invalid path")
      comps[#comps]=nil
    elseif c~="." then comps[#comps+1]=c end
  end
  return "/"..table.concat(comps,"/")
end
local function canonical(path, create)
  assert(type(path)=="string", "path required")
  if not toolfs.is_local() then return lexical(path) end
  local uv=require("uv")
  local resolved=uv.fs_realpath(path)
  if resolved then return resolved end
  local through=through_dangling_link(path, uv)
  if through then
    -- the resolved target must itself be reachable by the effect's rule: its
    -- parent exists (or, for write, an ancestor does) and is not another link
    -- realpath cannot follow, so re-run on the target (bounded by perm's
    -- 40-link cap inside resolve).
    if through==path then error("unresolvable symlink: "..path) end
    return canonical(through, create)
  end
  local parent,base=path:match("^(.*)/([^/]+)$")
  parent=parent or "."; base=base or path
  assert(base~=".." and base~="." and base~="", "invalid path")
  if not create then
    return assert(uv.fs_realpath(parent), "canonical parent unavailable") .. "/" .. base
  end
  -- `write` creates missing parent directories, so for it resolve the nearest
  -- ancestor that exists and append the missing components. The path is split
  -- on runs of '/' so a doubled slash cannot fold a '..' into one "component";
  -- no missing component may be '.' or '..': a component that does not exist
  -- is not a link, so the result is the real target. Every other effect keeps
  -- the strict rule.
  local absolute=path:sub(1,1)=="/"
  local comps={}
  for c in path:gmatch("[^/]+") do comps[#comps+1]=c end
  assert(#comps>0, "invalid path")
  for i=#comps-1,0,-1 do
    local prefix=table.concat(comps,"/",1,i)
    if absolute then prefix="/"..prefix elseif prefix=="" then prefix="." end
    local real=uv.fs_realpath(prefix)
    if real then
      for k=i+1,#comps do
        assert(comps[k]~=".." and comps[k]~=".", "invalid path")
      end
      return (real=="/" and "" or real) .. "/" .. table.concat(comps,"/",i+1)
    end
  end
  error("canonical parent unavailable")
end
local function clone(t)
  local out = {}; for k,v in pairs(t) do out[k]=v end; return out
end
-- Restricted native computation is an admission contract, not a native-call
-- timeout. Only bounded primitives are exposed. Shared string-method lookup
-- uses the same guards as env.string, including tail calls and aliases.
local function native_refuse(why,resource)
  local co=coroutine.running()
  if restricted_limits[co] then
    native_failure[co]=why
    if resource then native_resource[co]=true end
  end
  error("restricted native call: "..why,0)
end
-- A size bound (rep output, pattern input, table range, ...): reported as
-- resource_limit rather than runtime_error.
local function native_limit(why) native_refuse(why,true) end
function M.check_restricted()
  local co=coroutine.running()
  local why=native_failure[co]
  local limit=restricted_limits[co]
  if why then error("restricted native call: "..why,0) end
  if limit and sys.memfailed(limit) then error("restricted allocation budget exhausted",0) end
end
function M.restricted_data(value,seen,budget,depth)
  budget=budget or {nodes=0,bytes=0};depth=depth or 0
  budget.nodes=budget.nodes+1
  if type(value)=="string" then budget.bytes=budget.bytes+#value end
  if budget.nodes>100000 or budget.bytes>M.LIMITS.result_bytes or depth>64 then native_limit("source data size/depth bound exceeded") end
  local kind=type(value)
  if kind=="nil" or kind=="boolean" or kind=="string" or kind=="number" then return value end
  if kind~="table" or getmetatable(value)~=nil then native_refuse("only plain data may leave restricted source") end
  seen=seen or {};if seen[value] then native_refuse("cyclic source data") end;seen[value]=true
  for k,v in next,value do
    if type(k)~="string" and type(k)~="number" and type(k)~="boolean" then native_refuse("invalid source data key") end
    M.restricted_data(k,seen,budget,depth+1);M.restricted_data(v,seen,budget,depth+1)
  end
  seen[value]=nil;return value
end
function M.restricted_arguments(value)
  if restricted_limits[coroutine.running()] then M.restricted_data(value) end
end
local function string_bound(s)
  if type(s)=="string" and #s>16*1024*1024 then native_limit("string input exceeds 16 MiB") end
end
local raw_strings=clone(string)
local function pattern_bound(subject,pattern)
  -- Lua patterns run in native code, outside the instruction hook, and
  -- quantifiers (and %b) backtrack: `a*a*a*b` against a long run of `a`s is
  -- polynomial in the subject with a degree set by the pattern. They are
  -- admitted under a step budget instead (a boggart patch to the vendored
  -- lstrlib.c, charged per match step; see budgeted below). A binary without
  -- the budget keeps the old fixed-width-only rule.
  if type(subject)~="string" or type(pattern)~="string" then native_refuse("pattern strings required") end
  if #pattern>1024 then native_limit("pattern exceeds 1024 bytes") end
  if sys.pattern_budget then return end
  if #subject>65536 then native_limit("pattern input bound exceeded") end
  local i,inclass=1,false
  while i<=#pattern do
    local c=raw_strings.sub(pattern,i,i)
    if c=="%" then
      i=i+1;local escape=raw_strings.sub(pattern,i,i)
      if escape=="b" or raw_strings.match(escape,"%d") then native_refuse("unbounded pattern form") end
    elseif c=="[" then inclass=true
    elseif c=="]" then inclass=false
    elseif not inclass and (c=="*" or c=="+" or c=="-" or c=="?") then native_refuse("unbounded pattern repetition") end
    i=i+1
  end
end
-- Run one native pattern call under the step budget, restoring whatever budget
-- an enclosing call had (gsub's replacement function can match again).
local BUDGET_MSG="pattern step budget exceeded"
local function budgeted(fn,...)
  if not sys.pattern_budget then return fn(...) end
  local prev=sys.pattern_budget(M.LIMITS.pattern_steps)
  local r=table.pack(pcall(fn,...))
  sys.pattern_budget(prev)
  if not r[1] then
    if type(r[2])=="string" and raw_strings.find(r[2],BUDGET_MSG,1,true) then
      native_limit(BUDGET_MSG.." (simplify the pattern or match line by line)")
    end
    error(r[2],0)
  end
  return table.unpack(r,2,r.n)
end
local safe_strings={}
for name,fn in pairs(raw_strings) do
  if type(fn)=="function" then
    safe_strings[name]=function(...)
      M.check_restricted()
      local a=table.pack(...)
      for i=1,a.n do string_bound(a[i]) end
      if name=="dump" or name=="pack" or name=="unpack" or name=="packsize" then
        native_refuse("string."..name.." is not admitted")
      elseif name=="match" or name=="gsub" or name=="find" and not a[4] then
        pattern_bound(a[1],a[2])
        return budgeted(fn,...)
      elseif name=="gmatch" then
        pattern_bound(a[1],a[2])
        local it=fn(...)
        return function() M.check_restricted();return budgeted(it) end
      elseif name=="rep" then
        local n=tonumber(a[2])
        local size=type(a[1])=="string" and #a[1] or 0
        local sep=type(a[3])=="string" and #a[3] or 0
        if not n or n~=n or n>16*1024*1024/math.max(1,size+sep) then native_limit("rep output bound exceeded") end
      elseif name=="format" then
        if type(a[1])~="string" or #a[1]>4096 or a.n>128 then native_limit("format bound exceeded") end
        for spec in raw_strings.gmatch(a[1],"%%[-+ #0]*%d*%.?%d*([%a])") do
          if spec=="p" then native_refuse("identity formatting is not admitted") end
        end
        for i=2,a.n do
          local kind=type(a[i])
          if kind=="table" or kind=="function" or kind=="thread" or kind=="userdata" then native_refuse("identity formatting is not admitted") end
        end
      end
      return fn(...)
    end
  else safe_strings[name]=fn end
end
-- Keep the host's original string library. Only method lookup needs a shared
-- dispatcher because Lua's string metatable is shared by every environment.
-- Select at lookup, before a subsequent tail call can erase its source frame.
-- A stored source method alias retains the bounded function. Host callbacks do
-- not create an ambient exemption: each generated callback performs its own
-- lookup against its actual VM source frame.
debug.getmetatable("").__index=function(_,name)
  if restricted_limits[coroutine.running()] then
    local caller=debug.getinfo(2,"S")
    local source=caller and caller.source or ""
    if not caller or caller.what=="C" or raw_strings.sub(source,1,6)=="@tool:"
        or source=="@lua" or raw_strings.sub(source,1,9)=="@handler:"
        or raw_strings.sub(source,1,7)=="@tests:"
        or raw_strings.sub(source,1,10)=="@workflow:" then
      return safe_strings[name]
    end
  end
  return raw_strings[name]
end
local function bounded_tables()
  local out=clone(table)
  for _,name in ipairs({"concat","insert","remove","sort","unpack","move"}) do
    local fn=table[name]
    out[name]=function(t,...)
      M.check_restricted()
      if type(t)=="table" and (#t>65536 or rawlen(t)>65536) then native_limit("table input bound exceeded") end
      local a=table.pack(...)
      if name=="move" and type(a[1])=="number" and type(a[2])=="number" and a[2]-a[1]>65536 then native_limit("table.move range exceeded") end
      if (name=="unpack" or name=="concat") then
        local first=name=="concat" and a[2] or a[1]
        local last=name=="concat" and a[3] or a[2]
        if type(last)=="number" and last-(tonumber(first) or 1)>65536 then native_limit("table range exceeded") end
      end
      if name=="sort" and a[1]==nil then
        -- Force a Lua comparison safepoint; native default string sorting can
        -- repeatedly scan long common prefixes without an instruction hook.
        return fn(t,function(left,right)
          M.check_restricted()
          if type(left)=="string" and #left>4096 or type(right)=="string" and #right>4096 then native_limit("sort string bound exceeded") end
          return left<right
        end)
      end
      return fn(t,...)
    end
  end
  return out
end
-- POSIX regex (gold.re, sys.re_find/re_gsub) in a restricted environment.
-- Without backreferences the platform matcher (TRE on macOS, glibc's on Linux)
-- is polynomial: time grows with subject x compiled pattern, and the compiled
-- pattern grows with the product of {n,m} counts. Bound those three and refuse
-- backreferences, the one form that makes it backtrack exponentially.
local REGEX_COST_LIMIT=2e9
local function regex_bound(subject,pattern)
  if type(subject)~="string" or type(pattern)~="string" then native_refuse("regex strings required") end
  string_bound(subject)
  if #pattern>1024 then native_limit("regex pattern exceeds 1024 bytes") end
  local i,inclass,product=1,false,1
  while i<=#pattern do
    local c=raw_strings.sub(pattern,i,i)
    if inclass then
      if c=="[" and raw_strings.find(":=.",raw_strings.sub(pattern,i+1,i+1),1,true) then
        local close=raw_strings.find(pattern,raw_strings.sub(pattern,i+1,i+1).."]",i+2,true)
        if close then i=close+1 end
      elseif c=="]" then inclass=false end
    elseif c=="\\" then
      if raw_strings.find("123456789",raw_strings.sub(pattern,i+1,i+1),1,true) then
        native_refuse("regex backreferences are not admitted (they backtrack exponentially)")
      end
      i=i+1
    elseif c=="[" then
      inclass=true
      local j=i+1
      if raw_strings.sub(pattern,j,j)=="^" then j=j+1 end
      if raw_strings.sub(pattern,j,j)=="]" then i=j end
    elseif c=="{" then
      local lo,hi=raw_strings.match(pattern,"^{(%d*),?(%d*)}",i)
      local n=tonumber(hi) or tonumber(lo)
      if n then
        product=product*math.max(1,n)
        if product>10000 then native_limit("regex repetition counts too large") end
      end
    end
    i=i+1
  end
  if #subject*math.max(1,#pattern)*product>REGEX_COST_LIMIT then
    native_limit("regex input too large for this pattern (split the subject)")
  end
end
local function bounded_regex(raw_find,raw_gsub)
  local function find(s,pat,flags,init)
    M.check_restricted();regex_bound(s,pat)
    if not raw_find then native_refuse("regex unavailable on this platform") end
    return raw_find(s,pat,flags,init)
  end
  local function gsub(s,pat,repl,flags,max)
    M.check_restricted();regex_bound(s,pat)
    if type(repl)~="string" or #repl>4096 then native_limit("regex replacement must be a string of at most 4096 bytes") end
    if not raw_gsub then native_refuse("regex unavailable on this platform") end
    return raw_gsub(s,pat,repl,flags,max)
  end
  return find,gsub
end
local function isolated_json()
  local facade={null={},array={}}
  local function translate(v,encode,seen)
    if v==(encode and facade.null or json.null) then return encode and json.null or facade.null end
    if v==(encode and facade.array or json.array) then return encode and json.array or facade.array end
    if type(v)~="table" then return v end
    seen=seen or {};if seen[v] then error("cyclic JSON value",0) end;seen[v]=true
    local out={};for k,x in next,v do out[k]=translate(x,encode,seen) end
    seen[v]=nil;return out
  end
  facade.encode=function(v) M.check_restricted();return json.encode(translate(v,true)) end
  facade.decode=function(v) M.check_restricted();string_bound(v);return translate(json.decode(v),false) end
  return facade
end
-- tools.call from generated code, charged to the run it is made from. A run
-- may fan out by starting calls in coroutines that park mid-call (a tool that
-- waits on a process yields), and every parked call holds what it holds -- a
-- child process, a socket, a pending approval -- so the number in flight at
-- once is capped. The bytes a call hands back into the program are bounded
-- per call and in total: the program's memory cap counts only what it keeps,
-- while a result is built, copied and decoded on the host's side first. Over a
-- cap the call is not made and the program gets a Tool error to act on (wait
-- for what is in flight, ask for less); the budget is the run's, so retrying
-- inside the same run does not reset it. Outside a run (trusted callers) the
-- call is unchanged.
-- What a host-opened program report (M.open_report) sees of one tools.call:
-- the result is logged for result-shape hints on failure, a refusal is noted
-- as an action someone must take, and under declared_only a failure is raised
-- into the program instead of handed back as text. Declared successes only:
-- a "Tool error:" string is a value a program can carry on with by mistake
-- (print it, return it, index the json.decode of it), and then the run looks
-- done when its work was not; raised, it fails the run with the tool's own
-- typed kind unless the program catches it on purpose.
local function deliver(run,name,r)
  local rep=run.report
  if not rep then return r end
  if rep.results then rep.results:add(name,r) end
  if rep.on_call then pcall(rep.on_call,name,r) end
  if type(r)=="string" and r:sub(1,11)=="Tool error:" then
    if r:find("^Tool error:%s*%[permission_error%]") and #rep.refused<32 then
      rep.refused[#rep.refused+1]={tool=tostring(name),message=r:sub(1,300)}
    end
    if rep.declared_only then error(r,0) end
  end
  return r
end
-- budgeted_call(run, name, args): one tools.call charged to `run`. The
-- executor pool (lua/execpool.lua) charges a pooled program's calls here, in
-- this process, with the same run object, so a worker cannot spend past them.
local function budgeted_call(run, name, args)
  -- said where the call is judged: a worker passes it on (invoke.forward)
  if args~=nil and type(args)~="table" and not require("invoke").forward then
    return deliver(run,name,M.err(M.ERR.validation,"tools.call takes the arguments as one table, "
      .."tools.call(%q, { ... }), not a %s",tostring(name),type(args)))
  end
  if run.inflight>=run.fanout then
    return deliver(run,name,M.err(M.ERR.resource,"tools.call fan-out cap: %d calls are already in flight in this run; "
      .."finish those before starting more",run.fanout))
  end
  if run.calls>=run.max_calls then
    return deliver(run,name,M.err(M.ERR.resource,"tools.call cap: this run has already made %d calls",run.max_calls))
  end
  if run.bytes>=run.total_bytes then
    return deliver(run,name,M.err(M.ERR.too_large,"this run has taken in %d bytes of tool results, its whole budget; "
      .."narrow the calls or split the work across runs",run.total_bytes))
  end
  run.inflight=run.inflight+1
  run.calls=run.calls+1
  -- A to-be-closed slot releases the fan-out slot on every exit: return, a
  -- raised error, a budget abort, or the parked coroutine being closed.
  local slot <close> = setmetatable({},{__close=function() run.inflight=run.inflight-1 end})
  local r=M.run(name,args)
  if type(r)=="string" then
    local n=#r
    if n>run.crossing_bytes then
      return deliver(run,name,M.err(M.ERR.too_large,"%s returned %d bytes; one tools.call result may carry at most %d",
        tostring(name),n,run.crossing_bytes))
    end
    if run.bytes+n>run.total_bytes then
      run.bytes=run.total_bytes
      return deliver(run,name,M.err(M.ERR.too_large,"%s returned %d bytes, past this run's %d-byte budget for tool results",
        tostring(name),n,run.total_bytes))
    end
    run.bytes=run.bytes+n
  end
  return deliver(run,name,r)
end
local function scoped_tool_call(name, args)
  local run=run_scopes[coroutine.running()]
  if not run then return M.run(name,args) end
  return budgeted_call(run,name,args)
end
-- A fresh budget for one program run; `limits` may lower (or, for trusted
-- callers, raise) any field of M.LIMITS it names.
-- pins: the saved tools (model-authored bodies) as they stood when the run
-- was admitted (BBONE-138). A tool redefined or rolled back while the run is
-- going changes only runs admitted after it; a nested run (a saved tool's
-- own body) keeps its parent's pins, so one run sees one version throughout.
local function pin_saved()
  local p={}
  for n,d in pairs(M.registry) do if d.body then p[n]=d end end
  return p
end
local function new_run(limits)
  limits=limits or {}
  local L=M.LIMITS
  local parent=run_scopes[coroutine.running()]
  return {inflight=0,calls=0,bytes=0,pins=parent and parent.pins or pin_saved(),
    fanout=limits.fanout or L.fanout, max_calls=limits.calls or L.calls,
    crossing_bytes=limits.crossing_bytes or L.crossing_bytes, total_bytes=limits.total_bytes or L.total_bytes}
end
M.new_run=new_run

-- Program reports (BBONE-108): a host that runs a program through the lua
-- tool and needs more than its text back (the code-mode MCP server) opens a
-- report under a token and passes the token as the lua tool's `_report`
-- argument. Only a host opens one, so a model naming a token gets nothing:
-- an unknown token is ignored. opts.declared_only raises tool failures into
-- the program (see deliver). opts.on_call(name, result) hears each tools.call
-- as it is delivered and opts.on_print(text) each piece the program prints, as
-- it prints it. The host closes the report when it is done.
M.program_reports=M.program_reports or {}
function M.open_report(token,opts)
  opts=opts or {}
  local rep={declared_only=opts.declared_only and true or false,pool=opts.pool and true or false,
    on_call=opts.on_call,on_print=opts.on_print,
    results=require("resultshape").recorder(),refused={}}
  M.program_reports[token]=rep
  return rep
end
function M.close_report(token) M.program_reports[token]=nil end

-- sources: chunk name -> the text that chunk was compiled from, filled by
-- whoever loads a program into this environment. tools.save reads it to turn
-- a function value back into source (lua/toolsave.lua).
local function tool_env(sources)
  sources = sources or {}
  local safe_sys = {}
  for _, name in ipairs({"read", "write", "listdir", "stat", "mkdir_p", "exec", "shell", "rmtree", "chmod", "glob", "cwd", "home", "tmpdir", "pid", "re_find", "re_gsub", "width", "wtake"}) do
    local id = "sys." .. name
    if type(sys[name]) == "function" or primitive_runners[id] then
      primitive_runners[id] = primitive_runners[id] or sys[name]
      safe_sys[name] = function(...)
        local result, err = require("invoke").call(nil, id, {values=table.pack(...)})
        if err then error("Tool error: [" .. err.code .. "] " .. err.message, 0) end
        return table.unpack(result,1,result.n)
      end
    end
  end
  local function unavailable(name)
    return setmetatable({}, {__index=function() error(name .. " unavailable in generated tools; use a registered capability",2) end,
      __metatable=false})
  end
  local function policy_call(id,args)
    local result,err=require("invoke").call(nil,id,args)
    if err then error("Tool error: ["..err.code.."] "..err.message,0) end
    return result
  end
  local env = {
    sys=safe_sys, db=unavailable("db"), gold={re=nil,fs={read=safe_sys.read,write=safe_sys.write,glob=safe_sys.glob}}, data=unavailable("data"),
    json=isolated_json(),
    tools={call=scoped_tool_call, names=function()
      local result,err=require("invoke").call(nil,"registry.names",{})
      if err then error("Tool error: ["..err.code.."] "..err.message,0) end
      return result
    end,
    -- search(q, {limit=, offset=}) -> {query, total, offset, results={{name,
    -- signature, score}}}; describe(name | {names}) -> {{name, description,
    -- signature, declaration, input_schema} | {name, error}}. A program finds a tool by
    -- what it does instead of guessing from names().
    search=function(q,opts)
      opts=type(opts)=="table" and opts or {}
      local result,err=require("invoke").call(nil,"registry.search",{query=q,limit=opts.limit,offset=opts.offset})
      if err then error("Tool error: ["..err.code.."] "..err.message,0) end
      return result
    end,
    describe=function(paths)
      local result,err=require("invoke").call(nil,"registry.describe",{paths=paths})
      if err then error("Tool error: ["..err.code.."] "..err.message,0) end
      return result
    end,
    -- save{name=, fn=, description=, input_schema=, scope=, expected_revision=,
    -- example=} keeps fn (the function, not a string) as a tool through
    -- define_tool, under this program's policy. Returns {ok, revision,
    -- warnings, ...}; warnings never block (lua/toolsave.lua).
    save=function(spec)
      M.check_restricted()
      local r=require("toolsave").save(spec,sources,scoped_tool_call)
      -- The saving run sees what it saved: its pins were taken at admission,
      -- and a program that saves a tool and then calls it means this one.
      local run=run_scopes[coroutine.running()]
      if r.ok and run and run.pins then run.pins[r.name]=M.registry[r.name] end
      return r
    end},
    -- policy.get() -> {entries, project, max_rules}: the persisted per-tool
    -- Allow/Ask/Block table. policy.update{ {scope=, provider=, tool=, verdict=
    -- allow|ask|block|default}, ... } -> {applied, entries}: 1 to 100 rules, all
    -- or none, after a person approves them (lua/toolpolicy.lua).
    policy={get=function() return policy_call("policy.get",{}) end,
      update=function(rules) return policy_call("policy.update",{rules=rules}) end},
    events={notify=function(...) M.check_restricted();return events.notify(...) end},
    string=clone(safe_strings), table=bounded_tables(), math=clone(math), utf8=clone(utf8), os=clone(SAFE_OS),
    ipairs=ipairs, pairs=pairs, next=next, select=select,
    tonumber=tonumber, tostring=tostring, type=type,
    pcall=sandbox_pcall, xpcall=sandbox_xpcall, error=error, assert=assert,
    rawget=rawget, rawset=rawset, rawequal=rawequal, rawlen=rawlen,
    setmetatable=function() native_refuse("generated metatables are not admitted") end,
    -- String metatables expose the process-wide string library; never return them.
    getmetatable=function() return nil end,
    coroutine=sandbox_coroutine(),
  }
  local raw_date=SAFE_OS.date
  env.os.date=function(fmt,...)
    M.check_restricted()
    if type(fmt)=="string" and #fmt>4096 then native_limit("date format bound exceeded") end
    return raw_date(fmt,...)
  end
  for name,fn in pairs(utf8) do
    if type(fn)=="function" then env.utf8[name]=function(...)
      M.check_restricted();local args=table.pack(...)
      for i=1,args.n do string_bound(args[i]) end
      return fn(...)
    end end
  end
  -- Straight to the C primitives, not through invoke: regex is pure and bounded
  -- by regex_bound, and routing it through the permission guard made its
  -- stuck-loop check (perm.DOOM_LIMIT) ask on the third match of a gmatch.
  safe_sys.re_find,safe_sys.re_gsub=bounded_regex(sys.re_find,sys.re_gsub)
  env.gold.re=require("gold.re").bind(safe_sys.re_find,safe_sys.re_gsub)
  env.gold.re.bind=nil
  env.math.randomseed=function() native_refuse("shared random seed mutation") end
  env.math.random=function() native_refuse("shared random state mutation") end
  env._G=env
  return env
end
M.tool_env = tool_env

-- The bounded string/table/math libraries generated tools get, for other
-- restricted environments (the testrun manifest). math.random and
-- math.randomseed are refused: they mutate shared state and make a result
-- depend on more than its source.
function M.bounded_libs()
  local m = clone(math)
  m.randomseed=function() native_refuse("shared random seed mutation") end
  m.random=function() native_refuse("shared random state mutation") end
  return { string=clone(safe_strings), table=bounded_tables(), math=m }
end

-- Build a tool def from parts. The body is a Lua chunk that receives `args`
-- and must `return` a string.
local function build_def(name, description, input_schema, body)
  assert(type(body)=="string" and #body<=1024*1024,"restricted source exceeds 1 MiB")
  -- "t" = text chunks only (no precompiled bytecode, which bypasses the
  -- verifier), and an explicit _ENV so the body cannot reach _G.
  local sources = {}
  local text = "return function(args)\n" .. body .. "\nend"
  local chunk, err = load(text, "@tool:" .. name, "t", tool_env(sources))
  if not chunk then error("tool body compile error: " .. err) end
  sources["@tool:" .. name] = text
  local runner = chunk()
  return {
    description = description,
    input_schema = input_schema or { type = "object", properties = {} },
    body = body, -- kept so we can re-serialize
    run = runner,
  }
end
M.build_def = build_def -- exposed so skills can compile-check a provided body

-- Compile a model-authored body and register it under `name`. The single route
-- from a stored body string to a callable tool, shared with define_tool and
-- load_scope so the sandbox lives in exactly one place. `trusted` (the skill
-- full-power switch) compiles against the full _G with NO instruction/memory
-- budget -- registered without a `.body`, so run_bounded is bypassed and the
-- code runs exactly like an in-repo `run` function. Default is the sandbox.
function M.register_body(name, description, input_schema, body, scope, trusted)
  local def
  if trusted then
    local chunk, err = load("return function(args)\n" .. body .. "\nend",
                            "@skill:" .. name, "t", _G)
    if not chunk then error("tool body compile error: " .. tostring(err)) end
    def = { description = description,
            input_schema = input_schema or { type = "object", properties = {} },
            run = chunk(), -- no .body: full authority, no budget
            full_authority = true } -- code mode refuses it (code_mode_refusal)
  else
    def = build_def(name, description, input_schema, body) -- sandboxed + budgeted
  end
  def.scope = scope or "session"
  def.project = ""
  M.registry[name] = def
  return def
end

-- ---------------------------------------------------------------------------
-- Scopes (paper §9)
--
--   session  in memory only; dies with the process. For task-shaped helpers
--            ("compare these three configs") that have no life beyond today.
--   project  keyed to the current repository. This is where learned repository
--            expertise belongs, and the reason a later session can start with
--            better operational knowledge than the first one had.
--   global   every project, forever. Powerful and easy to regret.
--
-- Default is `project`, which is the case the whole idea exists for. Global is
-- available but never the default: a tool that silently applies everywhere is
-- how an agent accumulates surprising behaviour it cannot explain later.
--
-- Project tools are stored under ~/.boggart/projects/<slug>/, NOT inside the
-- repository. That is deliberate. Committing generated tools would mean a
-- checkout could inject executable code into anyone's agent, which is the
-- untrusted-repository problem in §16.7. Keeping them in the user's own
-- directory means a tool is only ever code this user's agent wrote.
-- Bracketed: `global` is a reserved word in Lua 5.5, so it cannot appear as a
-- bare key in a table constructor. The scope is still named "global" to users.
M.SCOPES = { session = true, project = true, ["global"] = true }

-- Which project is a question about the caller. One process works in several
-- repositories (the threads of a serve, a child with a worktree of its own), so
-- nothing here is kept for the process: it is worked out from the directory
-- the caller's turn works in. No git is run, so any code may ask.
local SEEN_NS = 1000000000    -- how long what was found out about a directory is taken as it was
local seen = { dirs = {}, named = {}, repos = {} }
-- What changes the process's directory, or a named project's roots, calls this.
function M.forget_project() seen = { dirs = {}, named = {}, repos = {} } end

-- The process's directory. Asking the system takes longer than all the rest
-- here, and a list of tools asks some hundred times.
local function process_dir()
  local now = require("uv").hrtime()
  if not seen.cwd or now - seen.cwd_at >= SEEN_NS then seen.cwd, seen.cwd_at = sys.cwd() or ".", now end
  return seen.cwd
end

local project_slug

-- { root = the checkout `dir` is in, repo = the repository that checkout is of }
local function repo_at(dir)
  local uv = require("uv")
  local s, now = seen.dirs[dir], uv.hrtime()
  if s and now - s.at < SEEN_NS then return s end
  local root = require("mcpconfig").root_of(dir) or dir
  root = uv.fs_realpath(root) or root
  local repo = require("prompt").worktree_of(root)
  -- a worktree somebody saved tools in while each had its own goes on with them
  if repo and sys.stat(bog.userdir .. "/projects/" .. project_slug(root) .. "/tools") == "dir" then repo = nil end
  s = { at = now, root = root, repo = repo or root }
  seen.dirs[dir] = s
  return s
end

-- A NAMED project supersedes the directory-derived root.
--
-- Before projects existed this was "the git repo you are standing in, else the
-- working directory", and it decided where project-scoped tools live. A named
-- project is a better answer to the same question -- it is the body of work you
-- said you were doing, rather than an inference from your shell -- so when one
-- is current and has roots, its first root IS the project root. Tools scoped to
-- a project therefore follow the project, which is the unification BPROJ-2
-- asked for rather than a second parallel notion of "where am I".
local function named_roots()
  local name = rawget(_G, "bog") and bog.project
  if name == nil or name == "global" then return nil end
  local n, now = seen.named[name], require("uv").hrtime()
  if not (n and now - n.at < SEEN_NS) then
    n = { at = now, roots = require("project").roots(name) or {} }
    seen.named[name] = n
  end
  return n.roots[1] and n.roots or nil
end

-- The directory that is the caller's own: its worktree, the bound thread's.
local function own_dir()
  local own = M.agent_workdir()
  if own then return own end
  local tops = package.loaded.threadops
  -- a bound thread is where the process is
  return type(tops) == "table" and type(tops.current) == "function" and tops.current() and process_dir() or nil
end

-- The checkout the caller works in: of its own directory, else the named
-- project's first root, else the process's.
function M.project_root()
  local own = own_dir()
  if own then return repo_at(own).root end
  local named = named_roots()
  return named and named[1] or repo_at(process_dir()).root
end

-- The project the caller's work belongs to, whichever checkout of it they are
-- in: what project tools, their statistics and other project records are filed
-- under. The named project when the checkout is of one of its roots.
function M.repo_root()
  local here, named = M.project_root(), named_roots()
  if named and here == named[1] then return here end
  local repo = repo_at(here).repo
  for _, r in ipairs(named or {}) do
    if repo == r or repo:sub(1, #r + 1) == r .. "/" or repo_at(r).repo == repo then return named[1] end
  end
  return repo
end

-- Every directory this project works in. Search and file completion want the
-- whole set (a project may hold several checkouts); anything that needs a
-- single anchor uses project_root above.
function M.project_roots()
  local okp, proj = pcall(require, "project")
  if okp then
    local roots = proj.roots()
    if roots and #roots > 0 then return roots end
  end
  return { M.project_root() }
end

-- A filesystem-safe, human-recognisable directory name for a project path.
-- The basename keeps it readable; the digest keeps two same-named checkouts
-- apart. Lua has no crypto here, and none is needed -- this is a bucket name,
-- not a security boundary.
function project_slug(root)
  local base = root:gsub("[/\\]+$", ""):match("([^/\\]+)$") or "root"
  local h = 5381
  for i = 1, #root do h = (h * 33 + root:byte(i)) % 0x7FFFFFFF end
  return (base:gsub("[^%w%-_]", "_")) .. "-" .. string.format("%08x", h)
end

local function tools_dir(scope)
  if scope == "project" then
    return bog.userdir .. "/projects/" .. project_slug(M.repo_root()) .. "/tools"
  end
  -- shared: loaded by everyone who points at the same folder (a synced or
  -- mounted one), written only by publish_tool (lua/toolshare.lua)
  if scope == "shared" then
    local env = os.getenv("BOGGART_SHARED_TOOLS")
    if env and env ~= "" then return (env:gsub("/+$", "")) end
    return bog.userdir .. "/shared/tools"
  end
  return bog.userdir .. "/lua/tools" -- global (and the pre-scope location)
end
M.tools_dir = tools_dir

-- HEAD of the caller's checkout, and what it was when last asked: this is
-- consulted whenever a project tool fails, and shelling out to git on every
-- failure would be silly.
local revs = {}
local REV_NS = 60 * 1000000000      -- how long that answer is good for: a serve runs for days
local function git_rev()
  local root = M.project_root()
  local r = require("proc").run({ cmd = "git rev-parse --short HEAD", cwd = root, timeout_s = 10 })
  local rev = r.code == 0 and (r.out or ""):match("^%s*(%w+)%s*$") or nil
  revs[root] = { rev = rev, at = require("uv").hrtime() }
  return rev
end

function M.current_rev()
  local known = revs[M.project_root()]
  if not known or require("uv").hrtime() - known.at >= REV_NS then return git_rev() end
  return known.rev
end

-- Was this tool learned against a different revision of the repository?
--
-- This is what makes procedural memory *verifiable* rather than stale prose
-- (paper §18). A tool that encodes "command metadata lives in this file, in
-- this shape" can quietly stop being true, and the repository moving is the
-- cheapest available signal that it might have. It is a hint, not a verdict --
-- most commits do not invalidate most tools -- so it is only surfaced where it
-- is actually useful: next to a failure, and in the report.
function M.stale_note(name, d)
  if not d or d.scope ~= "project" then return nil end
  if not bog.db or not bog.store or not bog.store.tool_stats then return nil end
  local cur = M.current_rev()
  if not cur then return nil end
  local okq, rows = pcall(bog.store.tool_stats, d.project or "")
  if not okq then return nil end
  for _, r in ipairs(rows) do
    if r.name == name and r.scope == "project" and r.git_rev and r.git_rev ~= cur then
      return string.format("this tool was written against %s and HEAD is now %s; "
        .. "the code it assumes may have moved", r.git_rev, cur)
    end
  end
  return nil
end

-- Render a standalone .lua file that reconstructs a tool def when loaded.
-- A persisted tool file is pure *data*: description, schema, and the body as a
-- string. It deliberately does not compile anything itself.
--
-- The previous format embedded a bare load() in the generated file, so a tool
-- restored after a restart got the full _G back and the capability boundary
-- lasted exactly one session. Emitting data instead means there is a single
-- compilation path -- build_def -- and therefore a single place the sandbox
-- environment is applied.
local function render_tool_file(name, description, input_schema, body, cpu)
  local lines = {
    "-- boggart tool: " .. name .. " (generated by define_tool; safe to edit)",
    "-- Data only: `body` is compiled by lua/tools.lua against the capability",
    "-- environment. Adding code here will not run -- it is loaded with an empty",
    "-- environment precisely so the file cannot do anything on its own.",
    "return {",
    "  description = " .. string.format("%q", description) .. ",",
    "  input_schema = " .. util.serialize(input_schema) .. ",",
    "  body = " .. string.format("%q", body) .. ",",
    "}",
    "",
  }
  -- only when set, so every other tool keeps the file, and the revision, it had
  if cpu then table.insert(lines, #lines - 1, "  cpu = true,") end
  return table.concat(lines, "\n")
end

M.render_tool_file = render_tool_file -- export writes the same data file

-- A saved tool's revision id: the hash of its tool file, the same id
-- lua/toolrevisions.lua names archived copies by, so "the live revision" and
-- "a revision in the list" compare as equal strings. The hash comes straight
-- from C, not from workflow.hash (the same SHA-256): saved tools load while
-- this module does, and workflow requires this module, so going through it
-- loaded the two in turn until the C stack ran out, at every start.
local function revision_of(text) return require("hash_c").sha256(text):sub(1, 12) end
M.revision_of = revision_of

-- The revision now saved under (scope, name), or "none".
function M.current_revision(scope, name)
  if scope == "session" then
    local d = M.registry[name]
    return (d and d.body and d.scope == "session" and d.revision) or "none"
  end
  local text = util.read_file(tools_dir(scope) .. "/" .. name .. ".lua")
  return text and revision_of(text) or "none"
end

local function load_scope(scope)
  local dir = tools_dir(scope)
  if sys.stat(dir) ~= "dir" then return end
  local project = (scope == "project") and M.repo_root() or ""
  for _, fname in ipairs(sys.listdir(dir) or {}) do
    if fname:match("%.lua$") then
      local name = fname:gsub("%.lua$", "")
      local ok, def = pcall(function()
        -- Text mode and an EMPTY environment: the file is data, so it needs no
        -- globals at all, and a tool file that has grown code cannot run it.
        local text = assert(util.read_file(dir .. "/" .. fname))
        local chunk = assert(load(text, "@" .. dir .. "/" .. fname, "t", {}))
        local def = chunk()
        if type(def) == "table" then def.revision = revision_of(text) end
        return def
      end)
      -- Compile through build_def so the body picks up the capability
      -- environment. This is the only route from a stored body to a callable
      -- tool, which is what makes the boundary survive a restart.
      if ok and type(def) == "table" and type(def.body) == "string" then
        local bok, built = pcall(build_def, name, def.description or name,
                                 def.input_schema, def.body)
        if bok then
          built.scope, built.project, built.revision = scope, project, def.revision
          built.cpu = def.cpu == true or nil
          M.registry[name] = built
        else bog.log("skipping tool " .. name .. ": " .. tostring(built)) end
      elseif ok and type(def) == "table" and type(def.run) == "function" then
        -- Pre-sandbox file format: it carries a compiled closure built against
        -- _G. Refuse it rather than register something that quietly has more
        -- authority than every tool around it; re-defining the tool rewrites
        -- the file in the current format.
        bog.log("ignoring legacy unsandboxed tool file " .. fname
          .. " (re-run define_tool for '" .. name .. "' to migrate it)")
      else
        bog.log("skipping bad tool file " .. fname .. ": " .. tostring(def))
      end
    end
  end
end

-- Shared, then global, then project, so a project tool deliberately shadows a
-- global one of the same name, and both shadow a shared one: the more specific
-- knowledge about *this* repository should win over a general helper. Session
-- tools are never on disk. Project ones are read when somebody in that project
-- first asks (project_tools below).
local everyones = {}      -- every tool that is not a project's
local projects            -- root -> { fresh=, tools= }; nil until the tool files may be read
local function drop_gone(set, scope)
  local dir = tools_dir(scope)
  for name, d in pairs(set) do
    if d.body and d.scope == scope and sys.stat(dir .. "/" .. name .. ".lua") ~= "file" then set[name] = nil end
  end
end
local function load_user_tools()
  drop_gone(everyones, "shared"); drop_gone(everyones, "global")
  load_scope("shared")
  load_scope("global")
  projects = projects or {}
  for _, p in pairs(projects) do p.fresh = false end
end

-- The project tools of the caller's repository, by name. Every read of the
-- registry asks, so the answer to the same question is kept as long as the
-- rest of what was seen.
local function project_tools()
  if not projects then return nil end
  local own, now = own_dir() or "", require("uv").hrtime()
  local by = seen.repos[bog.project or "global"] or {}
  local r = by[own]
  if not r or now - r.at >= SEEN_NS then
    r = { at = now, root = M.repo_root() }
    by[own] = r
    seen.repos[bog.project or "global"] = by
  end
  local root = r.root
  local p = projects[root]
  if not p then p = { tools = {} }; projects[root] = p end
  if not p.fresh then
    p.fresh = true
    drop_gone(p.tools, "project")
    load_scope("project")
  end
  return p.tools
end

-- M.registry reads and writes as one table of tools, in which each caller finds
-- the project tools of the repository they work in and no other's: two may
-- each have a `deploy`, and an agent must be offered, asked about and given
-- its own whichever of them the process looked at first.
local function registry_by_caller()
  return setmetatable({}, {
    __index = function(_, name)
      local own = project_tools()
      local d = own and own[name]
      if d ~= nil then return d end
      return everyones[name]
    end,
    __newindex = function(_, name, d)
      if projects and type(d) == "table" and d.scope == "project" and d.project then
        projects[d.project] = projects[d.project] or { tools = {} }
        projects[d.project].tools[name] = d
        return
      end
      -- one name, one tool, for whoever sets it
      local own = project_tools()
      if own then own[name] = nil end
      everyones[name] = d
    end,
    __pairs = function()
      local own = project_tools()
      if not own or next(own) == nil then return next, everyones, nil end
      local all = {}
      for name, d in next, everyones do all[name] = d end
      for name, d in next, own do all[name] = d end
      return next, all, nil
    end,
  })
end

-- ---- skills that carry code (their `provides`) -----------------------------
-- A skill may `provides` a described table of callable tools. We compile them
-- into the registry here -- independent of any agent resolving the skill -- so
-- they survive /reload exactly like tool files. Names are namespaced
-- `skill__<skill>__<tool>` (parallel to mcp__server__tool) and excluded from the
-- unrestricted default schemas(): a provided tool is meaningless without its
-- skill, so it only appears for an agent the skill was granted to.
--
-- Trust (the hybrid, switchable): a BUILTIN (in-repo, reviewed) skill may carry a
-- real `run` function -- full authority. A model/overlay skill carries a `body`
-- STRING, sandboxed via build_def, UNLESS the full-power switch is on.
local SKILL_PREFIX = "skill__"
local function full_skill_trust()
  if bog.skill_trust == "full" then return true end
  if bog.skill_trust == "sandboxed" then return false end
  return os.getenv("BOGGART_SKILL_TRUST") == "full" -- unset: env decides, default off
end

-- A provided tool that declares `saves = "<arg>"` writes the file that arg
-- names. After a call that did not fail, the path goes to the unit invocation
-- running its skill (skills.record_saved), for that skill's verify FUNCTION.
local function record_saves(run, skill, arg)
  return function(input, ...)
    local res = run(input, ...)
    local failed = type(res) == "string" and res:find("^Tool error") ~= nil
    if not failed and type(input) == "table" and type(input[arg]) == "string" then
      require("skills").record_saved(input[arg], skill)
    end
    return res
  end
end

local function register_provided(qual, name, p, builtin, skill, subject)
  if type(p.run) == "function" then
    -- A raw closure is full-authority; only honour it from a builtin skill (an
    -- overlay file could have been model/human-written). It can only ever have
    -- reached us as live data on a required table, never through save/to_lua.
    if not builtin then return nil, "run function only allowed in a builtin skill" end
    -- A builtin skill's declared effect is reviewed code's word and gates smart
    -- mode like a built-in's; without one the tool is unknown and asks.
    local run = p.run
    if type(p.saves) == "string" then run = record_saves(run, skill, p.saves) end
    -- `source` keeps the skill's own closure: run is a fresh wrapper each time,
    -- and materialize_skill compares against what the skill holds.
    M.registry[qual] = { description = p.description or name,
      input_schema = p.input_schema or { type = "object", properties = {} },
      run = run, source_run = p.run, saves = p.saves, skill_origin = true, effect = p.effect }
    return true
  end
  if type(p.body) == "string" then
    local ok, def = pcall(M.register_body, qual, p.description or name,
                          p.input_schema, p.body, "session",
                          -- the switch is for skills written here, never for
                          -- a body that arrived in someone's pack
                          not subject and full_skill_trust())
    if not ok then return nil, tostring(def) end
    def.skill_origin = true
    def.subject = subject
    def.saves = p.saves
    -- one that writes the file it names is not the arithmetic `cpu` is for
    def.cpu = p.cpu == true and p.saves == nil or nil
    if type(p.saves) == "string" and type(def.run) == "function" then
      def.run = record_saves(def.run, skill, p.saves)
    end
    return true
  end
  return nil, "entry has neither run nor body"
end

-- Materialize one skill's provides: (re)register changed entries, prune orphans.
-- `provides` is a map keyed by tool name (matching MCP-style namespacing).
function M.materialize_skill(name, builtin)
  local skills = require("skills") -- already loaded by the registry-assembly tail
  local s = skills.load(name)
  if builtin == nil then builtin = skills.is_builtin(name) end
  local prefix = SKILL_PREFIX .. name .. "__"
  local want = {}
  if s and type(s.provides) == "table" then
    for tname, p in pairs(s.provides) do
      if type(tname) == "string" and type(p) == "table" then
        local qual = prefix .. tname
        want[qual] = true
        local ex = M.registry[qual]
        -- dedup: rebuild only when the entry actually changed (body edited, or
        -- run<->body flipped). run closures differ every reload, so they always
        -- re-register -- cheap and idempotent.
        if not (ex and ex.skill_origin and ex.body == p.body
                and (ex.source_run or ex.run) == p.run and ex.saves == p.saves
                and (ex.cpu == true) == (p.cpu == true and p.saves == nil and ex.body ~= nil)
                and (ex.subject and ex.subject.hash) == (s.origin and s.origin.hash)) then
          local ok, reason = register_provided(qual, tname, p, builtin, name, s.origin)
          if not ok then bog.log("skill " .. name .. " provides '"
            .. tostring(tname) .. "': " .. tostring(reason)) end
        end
      end
    end
  end
  for rn, d in pairs(M.registry) do -- authoritative prune of dropped tools
    if d and d.skill_origin and rn:sub(1, #prefix) == prefix and not want[rn] then
      M.registry[rn] = nil
    end
  end
end

function M.materialize_skills()
  for _, r in ipairs(require("skills").list()) do
    -- a Claude skill provides no code (lua/claudeskills.lua): nothing to
    -- materialize, and loading it here would compile every one at boot
    if not r.lazy then M.materialize_skill(r.name, r.source == "builtin") end
  end
end

-- Rescan the on-disk tool dirs (global + project) and re-materialize skill tools
-- WITHOUT the full harness reload that bog.reload() does. This is the cheap way
-- to pick up a tool file that `write` (or `sys`) just dropped on disk: it re-runs
-- exactly the load path the process ran at startup, so a freshly-authored file
-- becomes live in this session. Returns added/updated names for a useful report.
-- (A tool an agent wants to persist AND register in one step should use
-- define_tool, which does both; this is the "I already wrote the file" path.)
function M.reload_tools()
  local before = {}
  for name in pairs(M.registry) do before[name] = true end
  load_user_tools()
  M.materialize_skills()
  local added = {}
  for name in pairs(M.registry) do
    if not before[name] then added[#added + 1] = name end
  end
  table.sort(added)
  return added
end

local function tool_define(a)
  local name = a.name
  if type(name) ~= "string" or not name:match("^[%a_][%w_]*$") then
    return M.err(M.ERR.validation, "define_tool needs a 'name' matching [A-Za-z_][A-Za-z0-9_]*")
  end
  if type(a.description) ~= "string" or a.description == "" then
    return M.err(M.ERR.validation, "define_tool needs a 'description'")
  end
  if type(a.lua) ~= "string" or a.lua == "" or #a.lua>1024*1024 then
    return M.err(M.ERR.validation, "define_tool needs a Lua 'lua' body that returns a string")
  end
  local schema = a.input_schema
  if schema == nil or schema == json.null then schema = { type = "object", properties = {} } end
  if type(schema) ~= "table" then return M.err(M.ERR.validation, "'input_schema' must be a JSON object") end
  -- An empty `required` decodes to an empty Lua table, which json.encode would
  -- emit as {} (an object) -- invalid JSON Schema. Drop it if empty.
  if type(schema.required) == "table" and next(schema.required) == nil then schema.required = nil end

  local ok, def = pcall(build_def, name, a.description, schema, a.lua)
  -- A body that will not compile is bad *input* to define_tool, not a fault in
  -- a tool -- the model should fix the code it just submitted. Strip our own
  -- frame off the front so the message points at the body's line, not at
  -- tools.lua's.
  if not ok then
    return M.err(M.ERR.validation, (tostring(def):gsub("^.-tool body compile error: ", "")))
  end

  local scope = a.scope or "project"
  if scope == "shared" then
    return M.err(M.ERR.validation, "a tool reaches the shared scope only through publish_tool: "
      .. "define it in session, project or global scope, then publish the revision you reviewed")
  end
  if not M.SCOPES[scope] then
    return M.err(M.ERR.validation, "scope must be session, project or global (got %q)", tostring(scope))
  end
  def.scope = scope
  def.project = (scope == "project") and M.repo_root() or ""
  def.cpu = a.cpu == true or nil
  local text = render_tool_file(name, a.description, schema, a.lua, def.cpu)
  def.revision = revision_of(text)
  -- expected_revision (BBONE-138): an update says which revision it read, so
  -- two writers working from the same one cannot silently overwrite each
  -- other; the second is told what is there now. "none" means "create only".
  local expected = a.expected_revision
  if expected ~= nil and expected ~= json.null then
    local cur = M.current_revision(scope, name)
    if tostring(expected) ~= cur and not (expected == "" and cur == "none") then
      return M.err(M.ERR.validation, "revision conflict: %s (scope=%s) is at revision %s, not %s; "
        .. "read it again and save against that", name, scope, cur, tostring(expected))
    end
  end

  if scope == "session" then
    -- Nothing on disk: it exists for this process and no longer.
    M.registry[name] = def
    M.record_provenance(name, def)
    return string.format("Defined tool '%s' (scope=session, revision=%s; it will not persist).",
      name, def.revision)
  end

  local dir = tools_dir(scope)
  sys.mkdir_p(dir)
  -- Keep the body being replaced: a redefinition that breaks the tool must be
  -- something the owner can roll back from the Library (lua/toolrevisions.lua).
  require("toolrevisions").archive(dir, name)
  local fileok, ferr = util.write_file(dir .. "/" .. name .. ".lua", text)
  if not fileok then return M.err(M.ERR.capability, "could not save tool: " .. tostring(ferr)) end

  M.registry[name] = def
  M.record_provenance(name, def)
  return string.format("Defined tool '%s' (scope=%s%s, revision=%s). Available now; persisted to %s/%s.lua",
    name, scope,
    scope == "project" and (", project=" .. def.project) or "",
    def.revision, dir, name)
end

local function tool_reload(a)
  local ok, err = bog.reload()
  if not ok then return M.err(M.ERR.runtime, "reload failed (old code kept): " .. tostring(err)) end
  return "Reloaded harness. Active tools: " .. table.concat(M.names(), ", ")
end

-- ---- registry assembly -----------------------------------------------------

-- The order tools are listed in is a prompt-caching contract. Tool schemas sit
-- near the start of every request, and providers that cache by exact prefix
-- (vLLM, SGLang, llama.cpp, Anthropic) lose everything after the first byte
-- that changes. A plain sort put a tool added mid-run (define_tool, reload, a
-- skill, an MCP server) in the middle of the list and changed every byte after
-- it, so instead each name gets a position the first time it is listed and
-- keeps it:
--   * the tools present at the first listing (the boot set) are sorted, so the
--     order is deterministic across processes;
--   * tools that appear later append, a batch of them in sorted order;
--   * a tool that is removed and comes back returns to its old position.
-- Positions live on bog.__tool_order rather than in this module, so they
-- survive bog.reload() re-running this file (as event registrations survive on
-- bog.__events).
local function tool_order()
  local holder = rawget(_G, "bog")
  local order = holder and rawget(holder, "__tool_order")
  if not order then
    order = { pos = {}, next = 0 }
    if holder then holder.__tool_order = order end
  end
  return order
end

-- visible(name) -> bool: the access rule (BTEAM-70) for a registry entry and
-- whoever is acting. An entry without access fields is not a team artifact
-- and is everyone's.
function M.visible(name)
  local d = M.registry[name]
  if type(d) ~= "table" or not d.access then return true end
  local ok, v = pcall(function() return require("access").visible(nil, d.access) end)
  return ok and v == true
end

function M.names()
  local order = tool_order()
  local ns, fresh = {}, {}
  for name, d in pairs(M.registry) do
    -- A tool whose backing is not configured (web_search with no provider)
    -- says so with `available`; it is left out of every list that offers
    -- tools, rather than offered and bound to fail.
    local on = true
    if type(d) == "table" and d.available then
      local ok, v = pcall(d.available)
      on = ok and v and true or false
    end
    -- A tool that carries access fields ({owner, teams}, lua/access.lua) is
    -- listed only to a principal it is visible to, so it is never offered.
    if on and type(d) == "table" and d.access and not M.visible(name) then on = false end
    if on then
      ns[#ns + 1] = name
      if not order.pos[name] then fresh[#fresh + 1] = name end
    end
  end
  table.sort(fresh)
  for _, name in ipairs(fresh) do
    order.next = order.next + 1
    order.pos[name] = order.next
  end
  local pos = order.pos
  table.sort(ns, function(a, b) return pos[a] < pos[b] end)
  return ns
end

-- Tools that exist only to serve a tool profile (below), and so are not offered
-- without one: the default list stays byte-identical to what it was before
-- profiles existed.
local PROFILE_ONLY = { load_tools = true }

-- The tool list sent to the API each turn. Skill-provided tools (skill__*) are
-- excluded from this unrestricted default -- they are meaningless without their
-- skill's instructions, so they surface only via schemas_for() when an agent is
-- actually granted the skill.
function M.schemas()
  local out = {}
  local profile_only = not M.profile() and PROFILE_ONLY or {}
  for _, name in ipairs(M.names()) do
    local d = M.registry[name]
    if name:sub(1, #SKILL_PREFIX) ~= SKILL_PREFIX and not profile_only[name]
       and not d.graph_only then
      out[#out + 1] = {
        name = name,
        description = d.description or "",
        input_schema = d.input_schema or { type = "object", properties = {} },
      }
    end
  end
  return out
end

-- Is `name` permitted by an allow set? Entries are exact names or trailing-`*`
-- wildcards, e.g. "mcp__github__*" grants every tool from that MCP server. This
-- is boggart's per-agent tool management: many tools can exist, but each agent
-- only sees the slice its skills grant.
function M.allowed(allow, name)
  if allow[name] then return true end
  for pat in pairs(allow) do
    if pat:sub(-1) == "*" then
      local pre = pat:sub(1, #pat - 1)
      if name:sub(1, #pre) == pre then return true end
    end
  end
  return false
end

-- Like schemas(), but restricted to the names permitted by the allow set
-- (per-agent tool surface in swarm mode; supports wildcard entries).
function M.schemas_for(allow)
  local out = {}
  for _, name in ipairs(M.names()) do
    if M.allowed(allow, name) then
      local d = M.registry[name]
      out[#out + 1] = {
        name = name,
        description = d.description or "",
        input_schema = d.input_schema or { type = "object", properties = {} },
      }
    end
  end
  return out
end

-- ---- tool profiles -----------------------------------------------------------
--
-- A profile narrows the tools an agent is OFFERED, to keep the fixed prompt
-- prefix small: every request carries every offered schema, and on providers
-- that bill or cache by prompt prefix that is most of the cost of a call. The
-- rest of the registry stays reachable: the agent calls load_tools to add what
-- it needs, and what it loads is appended after the profile's tools, so the
-- part of the prompt already cached is unchanged.
--
-- Opt-in. With no profile (the default) the offered list is schemas(), exactly
-- as before. Select one with BOGGART_TOOLS=<name>, or M.set_profile(name) from
-- Lua (an init overlay, a front end). A profile applies to agents with no
-- skill-granted allow set; an agent whose skills name its tools already has a
-- narrowed surface and is left alone.
--
-- A profile changes what is offered, not what is permitted: it is a prompt-size
-- setting, not a policy. Permission still comes from the allow set and perm.
M.PROFILES = {
  -- The tools a coding task touches on most turns: the file and shell
  -- primitives, search, delegation, and the means to grow the set.
  coding = { "bash", "read", "write", "edit", "multi_edit", "apply_patch", "list", "code_search",
             "spawn", "await", "define_tool", "load_tools" },
}


local OFF = { [""] = true, full = true, all = true, default = true, none = true }

local function profile_state()
  local holder = rawget(_G, "bog")
  local st = holder and rawget(holder, "__tool_profile")
  if not st then
    st = { name = os.getenv("BOGGART_TOOLS") or "" }
    if not OFF[st.name] and not M.PROFILES[st.name] then
      if holder and holder.log then
        holder.log("BOGGART_TOOLS: unknown tool profile '" .. st.name .. "'; offering every tool")
      end
      st.name = ""
    end
    if holder then holder.__tool_profile = st end
  end
  return st
end

-- -> { name, tools = {...}, set = {name=true} } or nil when no profile is on.
function M.profile()
  local name = profile_state().name
  if OFF[name] then return nil end
  local list = M.PROFILES[name]
  if not list then return nil end
  local set = {}
  for _, n in ipairs(list) do set[n] = true end
  return { name = name, tools = list, set = set }
end

-- Select a profile by name (nil or "full" turns profiles off). Returns true, or
-- false and a reason for an unknown name, which leaves the setting unchanged.
function M.set_profile(name)
  name = name or ""
  if not OFF[name] and not M.PROFILES[name] then
    return false, "unknown tool profile '" .. tostring(name) .. "'"
  end
  profile_state().name = name
  return true
end

local function profiled(rec)
  if rec and rec.allow and next(rec.allow) ~= nil then return nil end
  return M.profile()
end

local function schema_of(name)
  local d = M.registry[name]
  return {
    name = name,
    description = d.description or "",
    input_schema = d.input_schema or { type = "object", properties = {} },
  }
end

-- The tool list an agent with no skill allow set is offered on this turn.
-- `sess` holds what load_tools has added (sess.loaded_tools, in load order).
--
-- The graph-memory tools (expand/graph_recall/note/note_state) are offered only when the
-- session's memory tier is a graph (lua/ctxgraph.lua), and come straight after
-- the base list -- the profile's tools, or every tool -- so they sit in the
-- fixed part of the prompt from the first request on, and tools loaded later
-- still only append.
local function graph_tools(sess, out, seen)
  local okc, cg = pcall(require, "ctxgraph")
  if not (okc and sess and cg.enabled(sess)) then return end
  for _, name in ipairs(require("ctxgraph.tools").NAMES) do
    if M.registry[name] and not seen[name] then
      out[#out + 1] = schema_of(name)
      seen[name] = true
    end
  end
end

function M.offered(sess)
  local prof = M.profile()
  if not prof then
    local out, seen = M.schemas(), {}
    for _, s in ipairs(out) do seen[s.name] = true end
    graph_tools(sess, out, seen)
    return out
  end
  local out, seen = {}, {}
  for _, name in ipairs(M.names()) do
    if prof.set[name] then
      out[#out + 1] = schema_of(name)
      seen[name] = true
    end
  end
  graph_tools(sess, out, seen)
  for _, name in ipairs(sess and sess.loaded_tools or {}) do
    if not seen[name] and M.registry[name] then
      out[#out + 1] = schema_of(name)
      seen[name] = true
    end
  end
  return out
end

-- The system-prompt note for a profiled agent, so the model knows the list it
-- sees is deliberately short and how to get the rest. nil when no profile
-- applies to `rec`.
function M.profile_note(rec)
  local prof = profiled(rec)
  if not prof then return nil end
  return "# Tools\nYou are offered a short tool list (profile `" .. prof.name .. "`). "
    .. "Every other boggart tool named in these instructions still exists: call "
    .. "`load_tools` with no arguments to list them, or with `names` to add the ones "
    .. "you need. Loaded tools are available from your next step on."
end

-- Load tools into `sess`'s offered list. input: { names = {...} } with exact
-- names or trailing-`*` wildcards; with no names, list what can be loaded.
function M.load_for(sess, input)
  sess = sess or {}
  local prof = M.profile()
  local names = type(input) == "table" and input.names or nil
  if type(names) == "string" then names = { names } end
  local offered = {}
  for _, s in ipairs(M.offered(sess)) do offered[s.name] = true end

  if type(names) ~= "table" or #names == 0 then
    local out = { prof and ("Tools you can load (profile `" .. prof.name .. "`):")
                  or "No tool profile is active: every tool is already offered." }
    if prof then
      for _, name in ipairs(M.names()) do
        if not offered[name] and name:sub(1, #SKILL_PREFIX) ~= SKILL_PREFIX
           and not M.registry[name].graph_only then
          local desc = (M.registry[name].description or ""):match("^[^\n]*") or ""
          local first = desc:match("^(.-[%.%?!])%s") or desc
          if #first > 100 then first = first:sub(1, 97) .. "..." end
          out[#out + 1] = "- " .. name .. ": " .. first
        end
      end
    end
    return table.concat(out, "\n")
  end
  if not prof then
    return "No tool profile is active: every tool is already offered."
  end

  sess.loaded_tools = sess.loaded_tools or {}
  local added, already, unknown = {}, {}, {}
  local function add(name)
    if offered[name] then already[#already + 1] = name; return end
    offered[name] = true
    sess.loaded_tools[#sess.loaded_tools + 1] = name
    added[#added + 1] = name
  end
  for _, pat in ipairs(names) do
    pat = tostring(pat)
    if pat:sub(-1) == "*" then
      local pre, any = pat:sub(1, -2), false
      for _, name in ipairs(M.names()) do
        if name:sub(1, #pre) == pre and name:sub(1, #SKILL_PREFIX) ~= SKILL_PREFIX
           and not M.registry[name].graph_only then
          any = true
          add(name)
        end
      end
      if not any then unknown[#unknown + 1] = pat end
    elseif M.registry[pat] and not M.registry[pat].graph_only then
      add(pat)
    else
      unknown[#unknown + 1] = pat
    end
  end
  local out = {}
  if #added > 0 then out[#out + 1] = "Loaded: " .. table.concat(added, ", ") end
  if #already > 0 then out[#out + 1] = "Already offered: " .. table.concat(already, ", ") end
  if #unknown > 0 then
    out[#out + 1] = "Unknown (call load_tools with no names to list): " .. table.concat(unknown, ", ")
  end
  return table.concat(out, "\n")
end

-- The calling agent's session: a spawned agent's own, else the REPL's.
local function calling_session()
  local id = bog.sched and bog.sched.current and bog.sched.current()
  local rec = id and bog.thread and bog.thread.live_recs and bog.thread.live_recs[id]
  return (rec and rec.session) or bog.session
end


-- Run a tool by name; may return a "Tool error: ..." string or raise (the API
-- loop turns a raise into a tool_result too).
-- ---------------------------------------------------------------------------
-- Execution limits for generated tools
--
-- A generated tool is model-written code, and the failure mode that matters is
-- the boring one: an accidental infinite loop. Since everything now shares one
-- libuv loop, a spinning tool does not just hang its own agent -- it stops the
-- scheduler reaching http.pump and every other agent's token stream stalls
-- behind it. Bounding it is what makes the shared loop safe.
--
-- The budget is on *instructions*, not wall clock, and that distinction is the
-- whole design. A tool that shells out to a ten-minute build is legitimate and
-- spends that time yielded, executing nothing; a tool stuck in `while true do
-- end` burns instructions. Wall-clock limits would kill the first and are not
-- needed for the second -- proc.run already carries its own timeout for I/O.
--
-- Instructions do not see time spent inside one C call, though: a string.find
-- over 16 MiB is a handful of instructions, and a program can chain such calls
-- for minutes under the instruction cap. So there is also a deadline, on by
-- default, measured in wall-clock time while the program runs. Time it spends
-- yielded (waiting on proc.run, a tool call, the network) is not counted, which
-- keeps the build case above legitimate; those waits carry their own timeouts.
-- A caller can shorten the deadline but not remove it: over MCP the arguments
-- are all a client controls, so an opt-out there would be no floor at all.
--
-- Instructions use a count hook; Lua allocation admission uses protected native
-- resumes. `debug` is absent from the generated environment.
M.LIMITS = {
  instructions = 200e6,     -- ~a few seconds of a tight loop
  memory_kb    = 256 * 1024,-- growth, not total: the session is already large
  check_every  = 200000,    -- hook granularity
  wall_ms      = 30000,     -- running-time deadline; checked at hook cadence
  result_bytes = 1024 * 1024,
  -- tools.call from one run (see scoped_tool_call): calls in flight at once,
  -- calls in all, bytes one result may carry back, bytes of results in all.
  fanout         = 32,
  calls          = 1000,
  crossing_bytes = 1024 * 1024,
  total_bytes    = 8 * 1024 * 1024,
  -- Lua pattern match steps per string.find/match/gsub call (and per gmatch
  -- step); ~tens of ms of native matching. A 1 MB gsub("%s+", " ") is ~2M.
  pattern_steps = 20e6,
}

-- Real allocated bytes, in KB.
--
-- sys.membytes() (src/lmem.c) counts every allocation Lua makes, because
-- collectgarbage("count") cannot be trusted for this: Lua 5.5 stopped
-- accounting for string memory there. Measured on the upgrade, 2,000 retained
-- 100 KB strings reported a 62 KB delta while 200,000 small tables reported a
-- correct 14 MB -- so the limit had gone blind to exactly the likeliest way a
-- generated tool blows memory, which is building an enormous string.
--
-- The fallback is diagnostic only. Restricted admission separately requires
-- the supported allocator; an arbitrary embedder does not gain a hard cap.
local function used_kb()
  if sys.membytes then return (select(1, sys.membytes())) / 1024 end
  return collectgarbage("count")
end

-- Error taxonomy. The "Tool error:" prefix is load-bearing -- api.lua tests the
-- first 11 characters to set is_error on the tool_result -- so the kind goes
-- after it. The point (paper §15) is that the model can tell *what to do*:
-- fix the tool, change the invocation, or fall back to primitives. A single
-- opaque error class leaves it guessing.
M.ERR = {
  validation = "validation_error",     -- bad arguments: change the invocation
  permission = "permission_error",     -- not allowed: ask, or use another route
  not_found  = "tool_not_found",       -- no such tool: check the name
  runtime    = "runtime_error",        -- the body raised: fix the tool
  timeout    = "timeout",              -- instruction budget gone: it is looping
  resource   = "resource_limit",       -- memory: the tool needs a smaller working set
  cancelled  = "cancelled",
  too_large  = "result_too_large",     -- narrow the query, or read the file
  capability = "host_capability_error",-- a host call failed: usually not the tool
}

function M.err(kind, fmt, ...)
  local msg = select("#", ...) > 0 and string.format(fmt, ...) or tostring(fmt)
  return string.format("Tool error: [%s] %s", kind, msg)
end

local LIMIT_SENTINEL = "\0__bog_limit__"
local hook_targets=setmetatable({}, {__mode="k"})
function M.current_hook_target() return hook_targets[coroutine.running()] end

-- Install a count hook without discarding an enclosing execution budget. Lua
-- exposes one hook slot per coroutine, so nested limits must share that slot.
-- The combined hook advances both counters at their requested cadence and the
-- exact previous hook is restored even when the protected function raises.
local function with_count_hook(limit_hook, every, fn, ...)
  local previous, previous_mask, previous_count = debug.gethook()
  local args = table.pack(...)
  local quantum = every
  if previous and previous_count and previous_count > 0 then
    local a, b = every, previous_count
    while b ~= 0 do a, b = b, a % b end
    quantum = a
  end
  local child_ticks, parent_ticks = 0, 0
  local outer_failure
  -- previous lets hook_tripped walk from a nested budget out to its parents.
  local control={previous=previous}
  local mask = previous_mask or ""
  local function call_previous(event, line, target)
    local co=coroutine.running();local old_target=hook_targets[co]
    if target then hook_targets[co]=target end
    local ok, err = pcall(previous, event, line)
    hook_targets[co]=old_target
    if not ok then
      if type(err) == "table" and err.marker == OUTER_HOOK_ERROR then err = err.error end
      outer_failure = outer_failure or err
      error({ marker = OUTER_HOOK_ERROR, error = outer_failure }, 0)
    end
  end
  local function combined(event, line)
    if event == "count" then
      child_ticks = child_ticks + quantum
      if child_ticks >= every then
        child_ticks = child_ticks - every
        -- Once tripped, stay tripped: record the abort so the sandbox's catch
        -- points can refuse to swallow it (hook_tripped, settle).
        if control.tripped ~= nil then error(control.tripped, 0) end
        local ok, err = pcall(limit_hook)
        if not ok then
          control.tripped = err == nil and "execution budget exhausted" or err
          error(control.tripped, 0)
        end
      end
      if previous and previous_count > 0 then
        parent_ticks = parent_ticks + quantum
        if parent_ticks >= previous_count then
          parent_ticks = parent_ticks - previous_count
          call_previous(event, line)
        end
      end
    elseif previous then
      -- Metadata is trustworthy only when this is the VM's installed hook.
      -- Unknown enclosing wrappers retain the previous hook's full fallback.
      local target
      if (event=="call" or event=="tail call") and debug.gethook()==combined then
        target=debug.getinfo(2,"f").func
      end
      call_previous(event, line, target)
    end
  end
  hook_controls[combined]=control
  debug.sethook(combined, mask, quantum)
  local function run()
    -- sethook() resets Lua's hidden remaining-count value. Charge one parent
    -- tick per nested execution so a stream of children shorter than the
    -- parent's count interval cannot reset that interval forever.
    if previous and previous_count and previous_count > 0 then
      call_previous("count")
    end
    return fn(table.unpack(args, 1, args.n))
  end
  local packed = table.pack(pcall(run))
  if control.failure~=nil then packed=table.pack(false,control.failure) end
  hook_controls[combined]=nil
  debug.sethook(previous, previous_mask, previous_count)
  if outer_failure ~= nil then
    error({ marker = OUTER_HOOK_ERROR, error = outer_failure }, 0)
  end
  if not packed[1] and type(packed[2]) == "table"
     and packed[2].marker == OUTER_HOOK_ERROR then
    error(packed[2], 0)
  end
  return table.unpack(packed, 1, packed.n)
end
M.with_count_hook = with_count_hook

-- A protected native resume bounds allocations before commitment. Host work
-- outside this resume is uncapped. A yielded budget keeps its absolute ceiling
-- and sticky failure, but cannot poison the event loop allocator.
function M.restrict_coroutine(co,memory_kb)
  restricted_limits[co]=sys.memlimit((memory_kb or M.LIMITS.memory_kb)*1024,restricted_limits[coroutine.running()])
end
-- A running-time clock: wall-clock elapsed, minus the time the program spent
-- yielded out of its protected resume (see M.LIMITS on why waits do not count).
-- M.waited_ns: time this process spent blocked outside any program, waiting
-- on another process to answer for it (an exec worker waiting on its parent
-- for a tool call, lua/execworker.lua). Such a wait does not yield, so the
-- protected resume cannot see it; every clock running across it skips it.
M.waited_ns=M.waited_ns or 0
function M.note_wait(ns) M.waited_ns=M.waited_ns+ns end
local function run_clock(wall_ms)
  local hrtime=require("uv").hrtime
  return {wall_ms=wall_ms,start=hrtime(),paused=0,now=hrtime,waited0=M.waited_ns}
end
local function clock_expired(clock)
  return clock and (clock.now()-clock.start-clock.paused-(M.waited_ns-(clock.waited0 or 0))) > clock.wall_ms*1e6
end
-- The deadline a program runs under: the host default, shortened (never
-- lengthened or removed) by a caller's request.
function M.deadline_ms(requested)
  local cap=M.LIMITS.wall_ms
  local n=tonumber(requested)
  if n and n==n and n>0 and n<cap then return math.max(1,math.floor(n)) end
  return cap
end
local function protected_timed(memory_kb,clock,run,fn,...)
  if not sys.memlimit or not sys.memresume or not sys.memcapable or not sys.memcapable() then error("restricted allocator unavailable",0) end
  local co=SAFE_COROUTINE.create(fn)
  M.restrict_coroutine(co,memory_kb)
  -- A nested program (a generated tool called from another) gets its own
  -- budget; with none given it charges the run it was started from.
  if run then run_scopes[co]=run end
  local closer <close> = setmetatable({}, {__close=function()
    if coroutine.status(co)~="dead" then pcall(SAFE_COROUTINE.close,co) end
  end})
  local args=table.pack(...)
  while true do
    local results=table.pack(SAFE_COROUTINE.resume(co,table.unpack(args,1,args.n)))
    if native_failure[co] then results=table.pack(false,"restricted native call: "..native_failure[co]) end
    if not results[1] then
      local why=results[2]
      local limit=restricted_limits[co]
      local resource=native_failure[co] and native_resource[co]
        or (not native_failure[co] and limit and sys.memfailed(limit))
      pcall(SAFE_COROUTINE.close,co)
      last_source_failure={why=why,resource=resource and true or false}
      error(why,0)
    end
    if coroutine.status(co)=="dead" then return table.unpack(results,2,results.n) end
    local parked=clock and clock.now()
    args=table.pack(coroutine.yield(table.unpack(results,2,results.n)))
    if clock then clock.paused=clock.paused+(clock.now()-parked) end
  end
end
local function protected_source(fn,...) return protected_timed(nil,nil,nil,fn,...) end
M.protected_source=protected_source

-- Run fn(...) under an instruction and memory budget: the count hook and the
-- protected native resume that generated tool bodies run under, shared with
-- anything else that runs untrusted Lua (the testrun manifest loader).
-- `limits` = { instructions=, memory_kb=, check_every=, wall_ms=, fanout=,
-- calls=, crossing_bytes=, total_bytes= }; each defaults to M.LIMITS. The last
-- four budget the body's tools.call crossings (scoped_tool_call). wall_ms is a running-time deadline checked at the same
-- cadence: the instruction count does not see time spent inside one C call (a
-- string.find over 16 MiB is a handful of instructions). Time the body spends
-- yielded (proc.run, a tool call) is not counted, so a body that waits on a
-- long build is not killed for it.
-- Returns true, ... on success, or false, message, kind with kind one of
-- M.ERR.timeout (instruction budget or deadline), M.ERR.resource (memory, or a
-- native size bound) or M.ERR.runtime (the function raised). The kind comes
-- from where the failure happened, never from the error's text.
function M.bounded_call(fn, limits, ...)
  limits = limits or {}
  local max_ins = limits.instructions or M.LIMITS.instructions
  local max_kb = limits.memory_kb or M.LIMITS.memory_kb
  local step = limits.check_every or M.LIMITS.check_every
  local wall_ms = limits.wall_ms or M.LIMITS.wall_ms
  local ticks, tripped, tripped_kind = 0, nil, M.ERR.timeout
  local mem0 = used_kb()
  local clock = run_clock(wall_ms)

  local function guard()
    M.check_restricted()
    ticks = ticks + step
    if ticks > max_ins then
      tripped = string.format("exceeded the instruction budget (%d)", max_ins)
      error(LIMIT_SENTINEL, 0)
    end
    if clock_expired(clock) then
      tripped = string.format("ran longer than its %d ms deadline", wall_ms)
      error(LIMIT_SENTINEL, 0)
    end
    if used_kb() - mem0 > max_kb then
      tripped_kind = M.ERR.resource
      tripped = string.format("allocated more than %d MB", max_kb // 1024)
      error(LIMIT_SENTINEL, 0)
    end
  end

  -- pcall is yieldable in 5.4, so a body that yields through proc.run still
  -- reaches the scheduler; the hook is per-coroutine and survives the yield.
  last_source_failure = nil
  local packed = table.pack(with_count_hook(guard, step, protected_timed, max_kb, clock, new_run(limits), fn, ...))
  local failure = last_source_failure
  last_source_failure = nil

  if tripped then return false, tripped .. " and was stopped", tripped_kind end
  if not packed[1] then
    local why = packed[2]
    local kind = (failure and failure.resource and rawequal(failure.why, why)) and M.ERR.resource or M.ERR.runtime
    return false, tostring(why), kind
  end
  return true, table.unpack(packed, 2, packed.n)
end

-- Run a generated body under the instruction/memory budget. A pack's body also
-- runs under its trust floor (lua/packtrust.lua); here, so no route to the body
-- goes round it.
local function run_bounded(d, args)
  local ok, res, kind
  if d.subject then ok, res, kind = require("packtrust").run(d.subject, M.bounded_call, d.run, nil, args)
  else ok, res, kind = M.bounded_call(d.run, nil, args) end
  if not ok then return M.err(kind, res) end
  -- Primitive strings have no deferred callbacks. Keep their established
  -- spill/result_too_large path, with a finite pre-serialization ceiling.
  if type(res)=="string" then
    if #res>16*1024*1024 then return M.err(M.ERR.too_large,"source string exceeds the 16 MiB result ceiling") end
  else
    local plain,why=pcall(M.restricted_data,res)
    if not plain then return M.err(M.ERR.runtime,tostring(why)) end
  end
  return res
end

-- run_def(def, args): one call of a compiled body under the same budget a
-- registry call gets, without the registry or the caller's pins, in place.
function M.run_def(d, args) return run_bounded(d, args or {}) end

-- A tool that says it is CPU-bound (`cpu = true`) computes in a pool worker
-- (lua/execpool.lua) while its caller waits there, so the loop every other
-- agent shares goes on. The same body under the same budgets, and its calls
-- are admitted here, on this coroutine, as for a body run in-process. A caller
-- that cannot wait (no coroutine) would hold the loop either way, so for it the
-- body runs in place. An agent whose turn is on a thread of its own gets here
-- too: every tool with a body is run on the main thread (thread.actor_turn).
local pooled -- below, beside pooled_lua
M.CPU_GRACE_MS = 5000 -- past the body's own deadline, for one spinning in C
local function run_cpu(name, d, args)
  if not (coroutine.isyieldable() and require("execpool").enabled()) then return run_bounded(d, args) end
  local limit = M.LIMITS.wall_ms
  local function go()
    return pooled({ tool = name, body = d.body, args = args, limit_ms = limit + M.CPU_GRACE_MS })
  end
  local res, why, code
  if d.subject then res, why, code = require("packtrust").run(d.subject, go) else res, why, code = go() end
  if res then return res.value end
  if code == "timeout" then
    return M.err(M.ERR.timeout, "ran longer than its %d ms deadline and was stopped", limit)
  end
  return M.err(M.ERR.capability, "%s: cpu worker: %s", name, tostring(why))
end
-- run_apart(name, def, args): run_def in a pool worker, whatever the tool says
-- of itself. publish_tool tests the exact revision under review with it
-- (lua/toolshare.lua).
function M.run_apart(name, d, args) return run_cpu(name, d, args or {}) end

-- Record who made a tool, when, and against which revision (paper §17).
-- Best-effort: a store that is not open must never stop a tool working.
function M.record_provenance(name, def)
  if not bog.db or not bog.store or not bog.store.tool_record then return end
  pcall(bog.store.tool_record, name, def.scope or "global", def.project or "", {
    session_id = bog.session and bog.session.id,
    version = bog.version,
    git_rev = (def.scope == "project") and git_rev() or nil,
  })
end

-- lookup(name) -> def | nil, why. The registry entry, except for a pack tool
-- called from a run pinned to another version of that pack
-- (lua/extensions/loader.lua with_pin): that call gets the pinned version, so
-- an upgrade mid-run changes only the runs started after it. Only pack tools,
-- and names the registry lacks, pay for the check.
local function lookup(name)
  local d = M.registry[name]
  if d == nil or d.body then
    local run = run_scopes[coroutine.running()]
    local p = run and run.pins and run.pins[name]
    if p then return p end
  end
  local packs = package.loaded["extensions.loader"]
  if packs and (d == nil or d.pack) then
    local pd, why = packs.pinned_tool(name, d)
    if pd then return pd end
    if pd == false then return nil, why end
  end
  return d
end
M.lookup = lookup

local function raw_run(name, input)
  local d, pinned_why = lookup(name)
  if not d and pinned_why then
    return M.err(M.ERR.not_found, "tool %s: %s", tostring(name), pinned_why)
  end
  if not d then
    -- No tool:before for a tool that does not exist: nothing is about to run,
    -- and a handler that saw a "before" with no "after" would be right to
    -- complain. Past this line the pair is guaranteed.
    return M.err(M.ERR.not_found, "unknown tool: %s", tostring(name))
  end

  -- Built-ins are harness code and trusted; skipping the hook keeps read/edit
  -- on their fast path. Only model-authored bodies carry a `body` string.
  local res
  if d.body then
    -- Wall time, not os.clock: os.clock is this process's CPU time, so a
    -- tool that mostly waits on a subprocess, the network or the disk would
    -- be recorded as nearly free.
    local hrtime = require("uv").hrtime
    local t0 = hrtime()
    if d.cpu then res = run_cpu(name, d, input or {}) else res = run_bounded(d, input or {}) end
    -- Usage accounting (paper §24): calls, failures and cumulative time are
    -- what turn "was this tool worth its cost" from a rhetorical question into
    -- an answerable one.
    local failed = type(res) == "string" and res:sub(1, 11) == "Tool error:"
    if bog.db and bog.store and bog.store.tool_used then
      pcall(bog.store.tool_used, name, d.scope or "global", d.project or "",
            (hrtime() - t0) / 1e6, failed)
    end
    -- A failure is the moment the staleness hint is worth spending tokens on:
    -- it tells the model to suspect the *procedure* rather than only its own
    -- invocation, which is the difference between fixing the tool and giving up
    -- on the abstraction.
    if failed then
      local okn, note = pcall(M.stale_note, name, d)
      if okn and note then res = res .. "\n(note: " .. note .. ")" end
    end
  else
    local ok, r = pcall(d.run, input or {})
    if not ok then
      if type(r) == "table" and r.marker == OUTER_HOOK_ERROR then error(r, 0) end
      return M.err(M.ERR.runtime, tostring(r))
    end
    res = r
  end

  return res
end

local function format_result(res)
  -- A tool returning 50,000 lines has defeated the purpose (paper §14): spill
  -- to a file and hand back a head plus the path, exactly as bash and read do.
  if type(res) ~= "string" then res = tostring(res) end
  -- Scrub tool output to valid UTF-8 centrally, so EVERY tool is covered, not
  -- just the ones that obviously touch raw bytes (bash/read/cat). A tool result
  -- that is not valid UTF-8 -- a binary `cat`, a subprocess emitting Latin-1, a
  -- truncated multibyte read -- would otherwise pass raw through json.encode
  -- (which escapes only control/quote/backslash) into the request body and make
  -- the Messages API reject the whole turn with HTTP 400. Do it before the size
  -- cap below, since replacing a bad byte with U+FFFD changes the length.
  res = util.to_valid_utf8(res)
  if #res > M.LIMITS.result_bytes then
    local shaped = util.shape_result(res, { max_bytes = 6000, head_lines = 100 })
    res = M.err(M.ERR.too_large,
      "%d bytes exceeds the %d byte cap. Head follows; read the saved file for the rest.\n%s",
      #res, M.LIMITS.result_bytes, shaped)
  end
  -- The size of the result, never the result: a tool that legitimately returns
  -- a megabyte would otherwise put it on the bus for every subscriber.
  return res
end

-- Descriptor metadata belongs to trusted registration, never to generated args.
--
-- Every tool declares what it does, in perm's vocabulary: read (only looks),
-- pure (computes), mediated (acts only through other tool calls, each admitted
-- on its own), record (writes only boggart's own working records: memory,
-- claims, plans, the blackboard, the tracker, messages between agents; never
-- files, config, code or permissions), write, exec (runs a program),
-- destructive, or unknown. Smart mode lets read/pure/mediated/record run and
-- asks about the rest (perm.EFFECT_GATE), so a tool that declares nothing asks. A tool may declare its own `effect`
-- when it registers; the built-ins that do not are listed here, which is the
-- audit docs/policy.md mirrors (tests/tool_effects.lua keeps them equal).
M.EFFECTS = {
  -- files and the shell
  read = "read", list = "read", write = "write", edit = "write", multi_edit = "write",
  apply_patch = "write", bash = "exec",
  -- code intelligence and search
  code_index = "write", code_search = "read", symbol_search = "read", find_references = "read",
  tool_search = "read", tools = "read", find_skill = "read", skills = "read",
  -- Lua: the tool's own run is pure; every call it makes is admitted separately
  lua = "mediated",
  -- authoring and reloading code that runs later
  define_tool = "write", publish_tool = "write", remove_tool = "destructive", load_tools = "record", reload_tools = "exec", reload = "exec",
  define_skill = "write", import_skill = "write", on_event = "write",
  -- the store: kv and sql can write any key, config.perm.mode among them
  sql = "write", kv = "write",
  -- MCP: mcp_add spawns the command it is given
  mcp_add = "exec", mcp = "read",
  -- resources/list and resources/read: the server's context, read by URI
  mcp_resource = "read",
  -- model-facing helpers that act only through calls that are gated themselves
  loop = "mediated", choose = "read",
  -- making pictures calls a paid API and writes files
  generate_image = "write",
  -- git
  checkpoint = "write", restore = "destructive", git_diff = "read", history = "read", worktree = "write",
  -- memory
  remember = "record", recall = "read", forget = "record",
  -- compiled tasks and goal planning: running one makes gated tool calls
  run_plan = "mediated", define_task = "record", tasks = "read",
  goap = "mediated", define_action = "record", blackboard = "record",
  htn = "mediated", define_htn = "record",
  -- the HTN work board: taking or reporting an item only changes the board
  take_work = "record", work_done = "record", work_failed = "record", work_items = "read",
  -- the shared edit blackboard
  claim = "record", release = "record", claims = "read",
  -- facts on the shared blackboard (lua/bb.lua)
  bb_get = "read", bb_facts = "read", bb_changes = "read", bb_put = "record",
  -- handing work to another principal, and answering a handoff
  handoff = "record",
  -- durable plans and fleet supervision; plan_wave starts sub-agents, which
  -- run at most at this run's mode
  plan_new = "record", plan_step = "record", plan_assign = "record", plan_finish = "record",
  plan_wave = "mediated", plan_report = "read", plan_audit = "read", plan_status = "read",
  fleet_status = "read", swarm_report = "read",
  -- panel_refresh writes a Lua file the studio loads and runs
  panel_refresh = "write",
  -- swarm tools (lua/tools_swarm.lua): a boggart child runs at most at this
  -- run's mode and its own calls are gated one by one (a foreign agent, which
  -- is not, is judged by perm.foreign_spawn); messages only reach mailboxes
  spawn = "mediated", send = "record", publish = "record", subscribe = "record",
  await = "read", inbox = "read", threads = "read",
  -- opt-in modules that register themselves when enabled
  tracker = "record", judge = "read", story = "write",
  -- the test runner runs the commands the checkout's manifest declares
  test_run = "exec",
  gestalt_schema = "read", gestalt_lineage = "read", gestalt_query = "write", gestalt_graph = "write",
}
-- The descriptor's closed effect class (capability.lua, policy.lua) for each
-- declared effect. exec, destructive and mediated are writes to the receipt
-- logic (and so is record): a failure after dispatch may have left something
-- behind. lua and a
-- defined tool's body keep "pure" there, as they always have: their own run
-- has no effect, and the calls they make carry their own descriptors.
local CLOSED = { read = "read", pure = "pure", write = "write", exec = "write",
  destructive = "write", mediated = "write", record = "write", unknown = "unknown" }
local function closed_effect(name, d)
  if name == "lua" then return "pure" end
  local e = d.effect or M.EFFECTS[name]
  if e then return CLOSED[e] or "unknown" end
  return d.body and "pure" or "unknown"
end
-- Program-facing registry search (lua/toolindex.lua): read-only capabilities
-- of their own, like registry.names, so policy can deny them separately. Both
-- list only what the caller's authority permits (invoke.permits).
local function permitted(name) return require("invoke").permits(name) end
local registry_reads = {
  ["registry.search"] = function(a)
    return require("toolindex").search(a.query, {limit=a.limit, offset=a.offset}, permitted)
  end,
  ["registry.describe"] = function(a)
    return require("toolindex").describe(a.paths, permitted)
  end,
}
-- The persisted Allow/Ask/Block table from inside a program (BBONE-144).
-- Reading it is a read. Writing it changes what later calls may do unasked, so
-- policy.update is a write that asks in every mode (perm.writes_config).
local function table_view()
  local P=require("project")
  local entries=require("toolpolicy").list()
  local current=P.current()
  return {entries=entries,project=current~=P.GLOBAL and current or nil,max_rules=require("toolpolicy").UPDATE_MAX}
end
local policy_calls = {
  ["policy.get"] = {effect="read", run=table_view},
  ["policy.update"] = {effect="write", run=function(a)
    local r,why=require("toolpolicy").update(a.rules)
    if not r then error("Tool error: [validation_error] "..tostring(why),0) end
    return r
  end},
}
local function descriptor(name)
  if policy_calls[name] then
    local p=policy_calls[name]
    return {id=name,version="1",effect=p.effect,declared_effect=p.effect,_entry=M,_runner=p.run,
      resources=function() return {} end}
  end
  if name=="registry.names" then return {id=name,version="1",effect="read",declared_effect="read",legacy_name="tools",_entry=M,_runner=M.names} end
  if registry_reads[name] then return {id=name,version="1",effect="read",declared_effect="read",legacy_name="tools",_entry=M,_runner=registry_reads[name]} end
  if primitive_runners[name] then
    local method=name:sub(5)
    local legacy=({read="read",write="write",listdir="list",stat="read",glob="list",mkdir_p="write",exec="bash",shell="bash",rmtree="write",chmod="write"})[method]
    return {id=name,version="1",effect=primitive_effects[method] or "write",
      declared_effect=primitive_effects[method] or "write",_runner=primitive_runners[name],
      legacy_name=legacy or name,
      legacy_args=function(a)
        if method=="exec" or method=="shell" then return {command=a.values[1]} end
        if legacy=="read" or legacy=="write" or legacy=="list" then
          local ok,path=pcall(canonical,a.values[1])
          if not ok then return nil,"cannot resolve capability path: "..tostring(path) end
          return {path=path}
        end
        return {}
      end,
      resources=function(a)
        if method=="exec" or method=="shell" then return {} end
        return {path=canonical(a.values[1])}
      end}
  end
  local d=lookup(name); if not d then return nil end
  -- The dispatch check: a tool outside the caller's teams resolves to nothing,
  -- so a call by name fails as an unknown tool, the same as for one that does
  -- not exist (its existence is not something it may learn either).
  if type(d)=="table" and d.access and not M.visible(name) then return nil end
  return {_entry=d,_runner=d.run,_body=d.body,_resources=d.resources,id=name,version=d.version or "1",effect=closed_effect(name,d),declared_effect=(M.declared_effect(name)),
    legacy_args=(name=="read" or name=="write" or name=="edit" or name=="multi_edit" or name=="list") and function(a)
      local ok,path=pcall(canonical,a.path or ".",name=="write")
      if not ok then return nil,"cannot resolve capability path: "..tostring(path) end
      local copy=clone(a);copy.path=path;return copy
    end or nil,
    resources=d.resources or function(a)
      if name=="bash" then return {} end
      -- apply_patch names its paths inside the patch. A path-scoped policy
      -- sees each one (perm.decide judges them one at a time, as {path=});
      -- a whole multi-file patch has no single path and fails closed.
      if name=="apply_patch" and a.patch~=nil then
        local ts=assert(require("patch").targets(a.patch,a.cwd))
        assert(#ts==1,"apply_patch touches several paths")
        return {path=canonical(ts[1],true)}
      end
      return {path=canonical(a.path,name=="write" or name=="apply_patch")}
    end}
end
require("invoke").bind(M,descriptor,function(name,args)
  if name=="registry.names" then return M.names() end
  if registry_reads[name] then return registry_reads[name](args) end
  if policy_calls[name] then return policy_calls[name].run(args) end
  if primitive_runners[name] then
    return table.pack(primitive_runners[name](table.unpack(args.values,1,args.values.n)))
  end
  return raw_run(name,args)
end,format_result)
function M.run(name,input) return require("invoke").string(nil,name,input,{registry=M}) end
M.call=M.run
-- effect_of(name) -> "read" | "pure" | "write" | "unknown": the registered
-- effect of a tool, from trusted registration only (never its arguments).
-- An unknown tool is "unknown", which callers treat as an effect.
function M.effect_of(name)
  local ok,d=pcall(descriptor,name)
  return ok and d and d.effect or "unknown"
end
-- declared_effect(name) -> effect, declared: the tool's effect in perm's
-- vocabulary (see M.EFFECTS), from trusted registration only. declared is
-- false when the tool said nothing and the answer is a default: a defined
-- tool's sandboxed body is "mediated" (its calls are admitted one by one), and
-- anything else is "unknown".
local DECLARED = { read = true, pure = true, mediated = true, record = true, write = true,
  exec = true, destructive = true, unknown = true }
function M.declared_effect(name)
  if name == "registry.names" or registry_reads[name] then return "read", true end
  if policy_calls[name] then return policy_calls[name].effect, true end
  if primitive_runners[name] then return primitive_effects[name:sub(5)] or "write", true end
  -- a built-in that is not registered in this run (the swarm tools outside a
  -- swarm) still has its audited effect, so a front end asking about the name
  -- gets the same answer everywhere
  local d = M.registry[name] or {}
  local e = d.effect or M.EFFECTS[name]
  if e ~= nil then return DECLARED[e] and e or "unknown", DECLARED[e] == true end
  if d.body then return "mediated", false end
  return "unknown", false
end
-- What a program run in code mode (`boggart mcp --code-mode`, lua/mcpcode.lua)
-- can never reach, whatever the permission rules say (BBONE-119). Over MCP the
-- program is the client's, and a headless policy written for one-call-at-a-time
-- tool use ("allow bash in this repo") was not written for a program that can
-- loop over it. So the floor is by what a tool does, fail-closed:
--   * anything that declares effect exec (bash, reload, mcp_add, a browser),
--     and sys.exec/sys.shell, which reach the shell under bash's name;
--   * tools that start agents (spawn, plan_wave): a child agent has a shell of
--     its own, and a foreign one (codex, claude) is not gated call by call;
--   * a skill body compiled against the full _G (skill trust "full",
--     register_body's trusted path): it runs outside the sandbox and budget.
-- invoke.code_mode_context puts the floor in a run's authority; invoke.call and
-- invoke.permits ask here. Returns the refusal, or nil when the call may go on
-- to the ordinary rules.
M.CODE_MODE_REFUSED = { bash = true, spawn = true, plan_wave = true }
function M.code_mode_refusal(name, desc)
  if desc == nil then
    local ok, d = pcall(descriptor, name)
    desc = ok and d or nil
  end
  local legacy = desc and desc.legacy_name or name
  if M.CODE_MODE_REFUSED[name] or M.CODE_MODE_REFUSED[legacy] then
    return string.format("code mode: %s is not reachable from an exec program", tostring(name))
  end
  if M.declared_effect(name) == "exec" then
    return string.format("code mode: %s runs programs (effect exec) and is not reachable from an exec program",
      tostring(name))
  end
  local entry = desc and desc._entry
  if type(entry) == "table" and entry.full_authority then
    return string.format("code mode: %s is a full-authority skill body and is not reachable from an exec program",
      tostring(name))
  end
  return nil
end
-- What a call from an unblessed pack is refused (lua/packtrust.lua), or nil: a
-- capability its manifest does not declare, and any path inside boggart's own
-- home. A file written there would be loaded later as the user's own tool or
-- skill, outside the manifest that allowed the write.
function M.pack_refusal(floor, name, desc, args)
  local why = require("packtrust").refusal(floor, name, desc and desc._entry)
  if why then return why end
  local paths = {}
  if name:sub(1, 4) == "sys." then
    local prim = name:sub(5)
    if primitive_effects[prim] == "pure" or prim == "exec" or prim == "shell" then return nil end
    paths[1] = args.values and args.values[1]
  elseif name == "apply_patch" and args.patch ~= nil then
    local ok, ts = pcall(function() return assert(require("patch").targets(args.patch, args.cwd)) end)
    if not ok then return "pack " .. floor.label .. ": cannot read the patch's paths" end
    paths = ts
  else
    for _, k in ipairs({ "path", "file", "dir", "cwd" }) do paths[#paths + 1] = args[k] end
  end
  -- Compared without case: on a case-insensitive disk another spelling is the
  -- same directory.
  local function real_of(p)
    local ok, real = pcall(canonical, p, true)
    return ok and real:lower() or nil
  end
  local home = real_of(bog.userdir) or bog.userdir:lower()
  local prim = name:match("^sys%.(.+)$")
  local writes = prim == "write" or (prim and not primitive_effects[prim])
    or (not prim and M.declared_effect(name) ~= "read")
  -- Code is loaded from these too, wherever they were pointed.
  local loaded = {}
  if writes then
    local sep = package.config:sub(1, 1) == "\\" and "[^;]+" or "[^:;]+"
    for d in tostring(os.getenv("BOGGART_PACK_PATH") or ""):gmatch(sep) do loaded[#loaded + 1] = real_of(d) or d:lower() end
    local shared = M.tools_dir("shared")
    loaded[#loaded + 1] = real_of(shared) or shared:lower()
  end
  -- removing or closing off a directory above one reaches it just as well
  local downward = name == "sys.rmtree" or name == "sys.chmod"
  local function reaches(real, dir)
    return real == dir or real:sub(1, #dir + 1) == dir .. "/"
      or (downward and (real == "/" or dir:sub(1, #real + 1) == real .. "/"))
  end
  local git_runs = {}   -- by directory: one call can name several files in it
  for _, p in ipairs(paths) do
    if type(p) == "string" then
      -- a glob names a directory up to its first pattern character
      if name == "sys.glob" then p = p:match("^[^%*%?%[{]*"):match("^(.*)/") or "." end
      local real = real_of(p == "" and "/" or p)
      if not real then return "pack " .. floor.label .. ": cannot resolve " .. p end
      if reaches(real, home) then
        return "pack " .. floor.label .. " is not blessed and may not reach into boggart's own home"
      end
      for _, d in ipairs(loaded) do
        if reaches(real, d) then
          return "pack " .. floor.label .. " is not blessed and may not write where boggart loads tools and packs from"
        end
      end
      -- A hook or a config line written into a repository is a command the next
      -- git there runs, whoever runs it.
      if writes and not floor.exec and (real .. "/"):find("/.git/", 1, true) then
        return "pack " .. floor.label .. " is not blessed and may not write inside .git: git runs what is there, "
          .. "which needs exec, and its manifest does not allow that"
      end
      -- And so is one written where git's own config points it.
      if writes and not floor.exec then
        local dir = canonical(p == "" and "/" or p, true):match("^(.*)/[^/]*$")
        dir = (dir == nil or dir == "") and "/" or dir
        if not git_runs[dir] then
          local found, gwhy = require("gitpaths").runs_from({ dir, sys.cwd() })
          if not found then
            return "pack " .. floor.label .. ": cannot tell whether git runs what is at " .. p .. " (" .. gwhy .. ")"
          end
          for _, g in ipairs(found) do g.real = real_of(g.path) or g.path:lower() end
          git_runs[dir] = found
        end
        for _, g in ipairs(git_runs[dir]) do
          if reaches(real, g.real) then
            return "pack " .. floor.label .. " is not blessed and may not write " .. g.what
              .. ": git runs what it names or holds, which needs exec, and its manifest does not allow that"
          end
        end
      end
    end
  end
  return nil
end
-- Explicit host adaptation stays scoped to this tools generation. Loading a
-- candidate module never publishes capabilities into the live registry.
function M.capability(name,version,metadata)
  return require("capability").adapt(name,version,M,metadata)
end

-- Populate the registry (called fresh on every load/reload).
M.registry = registry_by_caller()
-- read of a png, jpeg, gif or webp returns the image itself (BBENCH-29): its
-- bytes go to the image store and the result names them with a marker line
-- that the agent loop turns into an image block (lua/images.lua). Over 5 MB
-- is refused before a byte is read.
local function tool_read_any(a)
  local path = type(a) == "table" and a.path or nil
  if type(path) == "string" and require("images").is_image_path(path) and sys.stat(path) == "file" then
    local I = require("images")
    local marker, mt_or_code, bytes_or_why = I.load_file(path)
    if marker then
      return string.format("%s: %s image, %d bytes\n%s", path, mt_or_code, bytes_or_why, marker)
    end
    if mt_or_code == "too_large" then return M.err(M.ERR.too_large, bytes_or_why) end
    -- not really an image (a text file named .png): read it as text
  end
  return tool_read(a)
end
M.register("read", {
  description = "Read a file in bounded line chunks. Reports continue_offset for the next chunk: "
    .. "pass it as start_line.",
  input_schema = {
    type = "object",
    properties = {
      path = { type = "string", description = "the file; a png, jpeg, gif or webp (up to 5 MB) is returned as the image" },
      start_line = { type = "integer", description = "1-based first line (default 1)" },
      max_lines = { type = "integer", description = "max lines to return (default 120)" },
      whole = { type = "boolean", description = "read the entire file" },
    },
    required = { "path" },
  },
  run = tool_read_any,
})
M.register("write", {
  description = "Write (create/overwrite) a file with the given content. Creates parent dirs.",
  input_schema = {
    type = "object",
    properties = { path = { type = "string" }, content = { type = "string" } },
    required = { "path", "content" },
  },
  run = tool_write,
})
M.register("edit", {
  description = "Replace the single exact occurrence of `old` with `new` in a file. Fails if `old` "
    .. "is absent or occurs more than once. Returns post-edit context.",
  input_schema = {
    type = "object",
    properties = { path = { type = "string" }, old = { type = "string" }, new = { type = "string" } },
    required = { "path", "old", "new" },
  },
  run = tool_edit,
})
M.register("multi_edit", {
  description = "Several exact replacements in one file, all or nothing: edits apply in order "
    .. "(each sees the ones before it), and if any `old` is missing or not unique the file is left "
    .. "untouched and the error names that edit's index. Prefer it to several `edit` calls.",
  input_schema = {
    type = "object",
    properties = {
      path = { type = "string" },
      edits = { type = "array", minItems = 1, items = {
        type = "object",
        properties = {
          old = { type = "string", description = "exact text to replace; must be unique unless replace_all" },
          new = { type = "string" },
          replace_all = { type = "boolean", description = "replace every occurrence of `old`" },
        },
        required = { "old", "new" },
      } },
    },
    required = { "path", "edits" },
  },
  run = tool_multi_edit,
})
M.register("apply_patch", {
  description = "Apply a patch to one or more files, all or nothing. Accepts a git unified diff "
    .. "(---/+++ headers, @@ hunks) or the envelope: *** Begin Patch / *** Update File: p (optional "
    .. "*** Move to: q) / @@ [anchor line] / ' ' context, '-' removed, '+' added lines / *** Add File: p "
    .. "with '+' lines / *** Delete File: p / *** End Patch. Every hunk is located first; if any does "
    .. "not apply, no file is changed.",
  input_schema = {
    type = "object",
    properties = {
      patch = { type = "string" },
      cwd = { type = "string", description = "directory the patch's relative paths are under (default: the working directory)" },
    },
    required = { "patch" },
  },
  run = tool_apply_patch,
})
M.register("bash", {
  description = "Run a shell command via /bin/sh and return its combined stdout+stderr and exit code. "
    .. "Large output is saved to a temp file and summarized.",
  input_schema = {
    type = "object",
    properties = {
      command = { type = "string" },
      cwd = { type = "string", description = "directory to run in (default: the project's)" },
      timeout_sec = { type = "integer", description = "wall-clock timeout (default 120)" },
    },
    required = { "command" },
  },
  -- A plain search (grep/rg/find) is answered by LLM Station when its ZMQ link
  -- is live; anything else, or any daemon failure, runs in the shell as typed.
  -- See lua/searchroute.lua for exactly which forms route and why.
  run = function(a)
    local cmd = type(a) == "table" and a.command or nil
    if type(cmd) == "string" and a.cwd == nil then -- it searches the project's directory only
      local okr, sr = pcall(require, "searchroute")
      if okr then
        local ok, out = pcall(sr.run, cmd)
        if ok and out then return out end
      end
    end
    return tool_bash(a)
  end,
})

-- The ship verbs as model tools (lua/ship.lua): argv-only git, gated by perm
-- (perm.GATED.commit/push). A model call is always an agent call, so push
-- never gets allow_default: the remote's default branch is for a human.
local function ship_agent_id()
  local aid = bog and bog.sched and bog.sched.current and bog.sched.current()
  return aid and tostring(aid) or "model"
end
-- What a commit's traceability trailers name (lua/trailers.lua): the running
-- agent when there is one (no placeholder id), and the session the turn runs on.
local function ship_trace()
  local aid = bog and bog.sched and bog.sched.current and bog.sched.current()
  local s = bog and bog.active_session and bog.active_session()
  return aid and tostring(aid) or nil, s and s.id or nil
end
local function ship_opt(p)
  if p == nil or p == json.null then return nil end
  return p
end
-- Where a model commit or push runs: the given cwd, else the project root
-- (the checkout `bash` starts in). A cwd outside the workspace is the
-- perm guard's business, as it is for read/write/edit: perm.subject names the
-- cwd for these tools and perm.guard asks before one outside cwd and every
-- project root.
local function ship_cwd(a)
  local cwd = ship_opt(a.cwd)
  if type(cwd) == "string" and cwd ~= "" then return cwd end
  local okr, root = pcall(M.project_root)
  if okr and type(root) == "string" and root ~= "" and sys.stat(root) == "dir" then return root end
  return "."
end
M.register("commit", {
  description = "Commit work on the current branch: stages `paths` (default: everything) with "
    .. "`git add -A` and commits with `message`. Refuses a detached HEAD and an empty commit. "
    .. "plan=true returns the exact git argv and the files without running anything.",
  effect = "write",
  input_schema = {
    type = "object",
    properties = {
      message = { type = "string", description = "the commit message" },
      paths = { type = "array", items = { type = "string" }, description = "limit staging to these paths" },
      cwd = { type = "string", description = "repository directory inside the workspace (default: the project root)" },
      plan = { type = "boolean", description = "dry run: return the plan, change nothing" },
    },
    required = { "message" },
  },
  run = function(a)
    a = type(a) == "table" and a or {}
    local aid, sid = ship_trace()
    local r, err = require("ship").commit({ cwd = ship_cwd(a), message = a.message,
      paths = ship_opt(a.paths), plan = a.plan == true, agent_id = aid, session_id = sid })
    if not r then return M.err(M.ERR.runtime, "commit: %s", tostring(err)) end
    if a.plan == true then return json.encode(r) end
    return json.encode({ sha = r.sha, branch = r.branch, files = r.files, thread = r.thread_id })
  end,
})
M.register("push", {
  description = "Push a branch (default: the current one) to a remote (default: origin) and set "
    .. "its upstream. `branch` may be a name or src:dst. Agents may not push to the remote's "
    .. "default branch (main/master or the remote HEAD, however it is spelled), force-push or "
    .. "delete a remote branch: work on a branch. "
    .. "plan=true returns the exact git argv without pushing.",
  effect = "write",
  input_schema = {
    type = "object",
    properties = {
      remote = { type = "string" },
      branch = { type = "string" },
      cwd = { type = "string", description = "repository directory inside the workspace (default: the project root)" },
      plan = { type = "boolean", description = "dry run: return the plan, push nothing" },
    },
  },
  run = function(a)
    a = type(a) == "table" and a or {}
    local r, err = require("ship").push({ cwd = ship_cwd(a), remote = ship_opt(a.remote), branch = ship_opt(a.branch),
      plan = a.plan == true, agent_id = ship_agent_id() })
    if not r then return M.err(M.ERR.runtime, "push: %s", tostring(err)) end
    if a.plan == true then return json.encode(r) end
    return json.encode({ remote = r.remote, branch = r.branch, dest = r.dest, pushed_sha = r.pushed_sha })
  end,
})

-- pr_comments / pr_reply (BMUX-333): the review on the current thread's pull
-- request, read and answered by the agent. The thread is the one this turn
-- runs in (threadops.current); gh owns the GitHub login, and everything it
-- returns is redacted (lua/threadpr.lua). Replying posts to GitHub, so it is
-- a write: smart mode asks, and perm decides the `gh pr comment` it amounts to.
local function pr_thread()
  local id = require("threadops").current()
  if not id then return nil, "pr tools work in a thread: this turn runs in none" end
  local row = require("threadstore").get(id)
  if not row then return nil, "no thread " .. tostring(id) end
  if #require("threadops").prs(row) == 0 then return nil, "thread " .. id .. " has no pull request" end
  return row
end

-- a turn suspends its thread on a durable waitpoint and ends (BSWARM-42)
M.register("wait_for", require("waitpoint").tool)

M.register("pr_comments", {
  description = "Read the review on this thread's pull request: the conversation (comments and reviews, "
    .. "with review state) and the line comments on the diff (path, line, id). Use a line comment's id "
    .. "as `to` in pr_reply to answer it in place.",
  effect = "read",
  input_schema = { type = "object", properties = {} },
  run = function()
    local row, why = pr_thread()
    if not row then return M.err(M.ERR.runtime, "pr_comments: %s", why) end
    local r, code, w = require("threadpr").comments(row)
    if not r then return M.err(M.ERR.runtime, "pr_comments: %s (%s)", tostring(w), tostring(code)) end
    pcall(require("threadpr").ingest, row.id, r.status)
    return json.encode({ number = r.number, url = r.url, review = r.review, feedback = r.feedback,
      inline = r.inline, inline_error = r.inline_error })
  end,
})

M.register("pr_reply", {
  description = "Answer review feedback on this thread's pull request. With `to` (a line comment's id "
    .. "from pr_comments) the reply goes in that comment's thread on the diff; without it, it is a "
    .. "comment on the pull request. Say what you changed, or why you did not.",
  effect = "write",
  input_schema = {
    type = "object",
    properties = {
      body = { type = "string", description = "the reply, Markdown" },
      to = { type = "integer", description = "the id of the line comment being answered" },
    },
    required = { "body" },
  },
  run = function(a)
    a = type(a) == "table" and a or {}
    local row, why = pr_thread()
    if not row then return M.err(M.ERR.runtime, "pr_reply: %s", why) end
    local T = require("threadops")
    local cmd = a.to ~= nil and ("gh api --method POST repos/{owner}/{repo}/pulls/comments/" .. tostring(a.to) .. "/replies")
      or "gh pr comment"
    -- a rule on the gh command holds here too; only a person's yes to this
    -- very call confirms an ask (as integrate)
    local okg, gcode, gwhy = T.gate({ cmd .. "  # thread " .. row.id }, require("invoke").approved())
    if not okg then return M.err(M.ERR.runtime, "pr_reply: %s (%s)", tostring(gwhy), tostring(gcode)) end
    local r, code, w = require("threadpr").reply(row, { body = a.body, to = a.to })
    if not r then return M.err(M.ERR.runtime, "pr_reply: %s (%s)", tostring(w), tostring(code)) end
    pcall(require("events").emit, "thread:pr_replied", { thread_id = row.id, url = r.url, to = r.to })
    return json.encode(r)
  end,
})

-- integrate (BSWARM-22): merge finished branches onto a base in a scratch
-- worktree. The call is gated (perm.GATED.integrate) and its cwd is behind the
-- workspace boundary (perm.CWD_TOOLS). Only a person's yes to this very call
-- (invoke.approved) confirms the base move: in auto mode nobody was asked, so
-- an ask rule on the git commands it amounts to still needs a confirmation the
-- model cannot give, and a deny rule refuses (lua/integrate.lua).
M.register("integrate", {
  description = "Integrate finished branches: merge each of `branches` onto `base` in a scratch worktree "
    .. "(never your checkout) and report, per branch, merged, up_to_date, missing or conflict with the "
    .. "conflicting paths; a conflicting branch is skipped and the rest go on. approve=true then moves "
    .. "`base` to the result, only when every branch merged clean (fast-forward where it is checked out "
    .. "and clean, else a guarded ref update). Without approve nothing outside the scratch worktree changes.",
  effect = "write",
  input_schema = {
    type = "object",
    properties = {
      base = { type = "string", description = "the branch to integrate into, e.g. main" },
      branches = { type = "array", items = { type = "string" }, description = "branches to merge, in order" },
      approve = { type = "boolean", description = "move base to the result when everything merged clean" },
      cwd = { type = "string", description = "repository directory inside the workspace (default: the project root)" },
    },
    required = { "base", "branches" },
  },
  run = function(a)
    a = type(a) == "table" and a or {}
    local I = require("integrate")
    local spec = { repo = ship_cwd(a), base = a.base, branches = a.branches, approve = a.approve == true,
      confirmed = require("invoke").approved() }
    local r, code, why, partial = (spec.approve and I.apply or I.plan)(spec)
    if not r then
      return M.err(M.ERR.runtime, "integrate: %s (%s)%s", tostring(why), tostring(code),
        partial and ("\n" .. json.encode(partial)) or "")
    end
    return json.encode(r)
  end,
})

M.register("list", {
  description = "List a directory (directories are suffixed with /).",
  input_schema = {
    type = "object",
    properties = { path = { type = "string", description = "directory (default '.')" } },
  },
  run = tool_list,
})

-- The Lua-native answer to `python3 -c '...'`: run a snippet in-process and get
-- its result, without shelling out. The compatibility facade includes
-- `gold.re`, mediated `gold.fs.read/write/glob`, `sys`, and `json`.
-- Runs in the same capable-but-
-- isolated sandbox generated tools use (it cannot clobber harness globals) and
-- is bounded by an instruction budget so a runaway loop cannot wedge the turn.
-- The parent's half of a pooled program (BBONE-120, lua/execpool.lua): the
-- program runs in a `boggart exec-worker` child, and each crossing it makes
-- comes back here to be admitted. A tools.call is charged to this run's
-- budget and passes this run's report (budgeted_call), on this coroutine, so
-- it meets the authority the lua call itself was admitted under -- the
-- code-mode floor included. A sys.* or registry crossing is an invoke.call
-- like the in-process one. While a crossing runs, this coroutine is scoped to
-- the run, so saved tools resolve to the run's pins and a nested lua program
-- goes to the pool too, not into this process.
local pooled_runs=setmetatable({}, {__mode="k"})
pooled=function(spec, rep)
  local run=new_run()
  run.report=rep
  if not spec.tool then pooled_runs[run]=true end
  local function admit(msg)
    if msg.string then
      local ok,r=pcall(budgeted_call,run,msg.name,msg.args)
      -- a declared-success failure (deliver) is raised in the program, there
      if not ok then return {t="reply",raise=tostring(r)} end
      return {t="reply",result=r}
    end
    local result,err=require("invoke").call(nil,msg.name,msg.args)
    return {t="reply",result=result,err=err}
  end
  return require("execpool").run(spec,function(msg)
    local co=coroutine.running()
    local prev=run_scopes[co]
    run_scopes[co]=run
    local ok,reply=pcall(admit,msg)
    run_scopes[co]=prev
    if not ok then return {t="reply",err={code=M.ERR.runtime,message=tostring(reply),retryable=false}} end
    return reply
  end)
end
local function pooled_lua(code, a, rep)
  local text,why=pooled({code=code,timeout_ms=M.deadline_ms(a.timeout_ms),on_print=rep and rep.on_print},rep)
  if not text then return M.err(M.ERR.capability,"lua: exec worker: %s",tostring(why)) end
  return text
end
local function in_pooled_run()
  local run=run_scopes[coroutine.running()]
  return run~=nil and pooled_runs[run]==true
end

local function tool_lua(a)
  local code = type(a) == "table" and a.code or nil
  if type(code) ~= "string" or code == "" or #code>1024*1024 then
    return "Tool error: lua expects { code = \"<lua source>\" }"
  end
  -- A host that asked for the pool (mcpcode, through its report), or a lua
  -- call made from a pooled program: run it in a worker process.
  local rep = type(a._report) == "string" and M.program_reports[a._report] or nil
  if (rep and rep.pool) or in_pooled_run() then return pooled_lua(code, a, rep) end
  local out,output_bytes = {},0
  local sources = {}
  local env = tool_env(sources)
  local function append_output(value)
    output_bytes=output_bytes+#value
    if output_bytes>M.LIMITS.result_bytes then native_limit("printed output bound exceeded") end
    out[#out+1]=value
    if rep and rep.on_print then pcall(rep.on_print,value) end
  end
  -- the sandbox's own encoder: it knows the null and the empty list its decode
  -- hands out, which are plain tables to ours
  local encode = env.json.encode
  -- A table of plain data is printed as the JSON it would be returned as: its
  -- address tells nobody anything, and a program that printed one had to be
  -- sent again. Anything else (a cycle, a function in it, too much) prints as
  -- it did, and does not fail the run as returning it would.
  local function plain(v, left, depth)
    local kind = type(v)
    left.n = left.n - 1
    if left.n < 0 or depth > 32 then return false end -- a cycle ends here too
    if kind ~= "table" then return kind == "string" or kind == "number" or kind == "boolean" end
    if debug.getmetatable(v) ~= nil and v ~= json.array then return false end
    for k, x in next, v do
      if type(k) ~= "string" and type(k) ~= "number" or not plain(x, left, depth + 1) then return false end
    end
    return true
  end
  local function shown(v)
    if type(v) ~= "table" or not plain(v, { n = 20000 }, 0) then return tostring(v) end
    local okj, s = pcall(encode, v)
    return okj and s or tostring(v)
  end
  env.print = function(...)
    local n, parts = select("#", ...), {}
    for i = 1, n do parts[i] = shown((select(i, ...))) end
    append_output(table.concat(parts, "\t"))
  end
  env.io = { write = function(...)
    for i = 1, select("#", ...) do append_output(tostring((select(i, ...)))) end
  end }
  -- Accept either an expression ("gold.fs.glob('*.c')") or a statement block;
  -- try the expression form first so a bare value is returned without `return`.
  local chunk, err = load("return " .. code, "@lua", "t", env)
  sources["@lua"] = "return " .. code
  if not chunk then chunk, err = load(code, "@lua", "t", env); sources["@lua"] = code end
  -- Lua quotes the token it stopped at, which can be the whole of a long line
  if not chunk then return "Tool error: lua compile: " .. require("threadsource").clean(err, 400) end

  local budget, budget_failed, late = 0, false, false
  local clock = run_clock(M.deadline_ms(a.timeout_ms))
  local function guard()
    budget = budget + 1
    if budget > 4000 then budget_failed=true;error("lua: instruction budget exceeded (possible runaway loop)", 0) end
    if clock_expired(clock) then late=true;error("lua: deadline exceeded", 0) end
  end
  local run = new_run()
  run.report = type(a._report) == "string" and M.program_reports[a._report] or nil
  local packed = table.pack(with_count_hook(guard, 100000, protected_timed, nil, clock, run, chunk))

  if budget_failed then return "Tool error: lua instruction budget exhausted" end
  if late then
    return M.err(M.ERR.timeout, "lua program ran longer than its %d ms deadline and was stopped", clock.wall_ms)
  end
  if not packed[1] then
    if tostring(packed[2]):find("allocation budget",1,true) then return M.err(M.ERR.resource,tostring(packed[2])) end
    -- A typed failure the program let through (a declared-success tools.call
    -- raised it) keeps its kind rather than becoming a runtime error about it.
    if run.report and type(packed[2]) == "string" and packed[2]:sub(1, 11) == "Tool error:" then return packed[2] end
    return "Tool error: " .. tostring(packed[2])
  end
  local rets = {}
  for i = 2, packed.n do
    local v = packed[i]
    local plain,why=pcall(M.restricted_data,v)
    if not plain then return "Tool error: "..tostring(why) end
    if type(v) == "table" then
      local okj, s = pcall(encode, v)
      rets[#rets + 1] = okj and s or tostring(v)
    else
      rets[#rets + 1] = tostring(v)
    end
  end
  local ret = table.concat(rets, "\t")
  local printed = table.concat(out, "\n")
  if ret ~= "" and printed ~= "" then return printed .. "\n" .. ret end
  if ret ~= "" then return ret end
  if printed ~= "" then return printed end
  return "(no output)"
end
M.register("lua", {
  description = "Run a Lua snippet in-process and return its value (or printed output). "
    .. "PREFER THIS over shelling out to python/awk/sed for ad-hoc file and text "
    .. "work -- the runtime is Lua-native and self-contained. In scope: gold.re "
    .. "(real regex: match/gmatch/all/gsub/find/test), mediated gold.fs.read/write/glob, "
    .. "mediated sys, json and copied Lua libraries. Give an expression "
    .. "or a statement block; a returned value or print() output becomes the result.",
  input_schema = {
    type = "object",
    properties = {
      code = { type = "string", description = "Lua source to execute" },
      timeout_ms = { type = "integer",
        description = "running-time deadline in ms; may only shorten the default (30000)" },
    },
    required = { "code" },
  },
  run = tool_lua,
})
-- Inspecting what has been learned, and whether it was worth it (paper §17/§24).
local function tool_tools(a)
  local stats = {}
  if bog.db and bog.store and bog.store.tool_stats then
    local okq, rows = pcall(bog.store.tool_stats, M.repo_root())
    if okq then for _, r in ipairs(rows) do stats[r.name] = r end end
  end
  local names = M.names()
  local out = { string.format("%d tools active", #names) }
  local learned = {}
  for _, n in ipairs(names) do
    local d = M.registry[n]
    if d.body then learned[#learned + 1] = n end
  end
  if #learned == 0 then
    out[#out + 1] = "no model-defined tools yet"
  else
    out[#out + 1] = ""
    local cur = M.current_rev()
    out[#out + 1] = string.format("%-22s %-8s %6s %6s %9s %-5s  %s",
      "name", "scope", "calls", "fails", "avg ms", "rev", "description")
    for _, n in ipairs(learned) do
      local d, st = M.registry[n], stats[n] or {}
      local calls = st.calls or 0
      -- "stale" only means the repository has moved since the tool was
      -- written, which is a prompt to re-check it, not proof it is wrong.
      local rev = "-"
      if d.scope == "project" and st.git_rev then
        rev = (cur and st.git_rev ~= cur) and "stale" or "ok"
      end
      out[#out + 1] = string.format("%-22s %-8s %6d %6d %9s %-5s  %s",
        n, d.scope or "?", calls, st.failures or 0,
        calls > 0 and string.format("%.1f", (st.total_ms or 0) / calls) or "-",
        rev, (d.description or ""):sub(1, 60))
    end
  end
  if a and a.name and M.registry[a.name] and M.registry[a.name].body then
    out[#out + 1] = ""
    out[#out + 1] = "-- " .. a.name .. " --"
    out[#out + 1] = M.registry[a.name].body
  end
  return table.concat(out, "\n")
end
M.report = tool_tools

M.register("tools", {
  description = "List the tools you have defined, with scope and usage counts, so you can tell "
    .. "which ones are earning their keep. Pass a name to also see its source.",
  input_schema = { type = "object",
    properties = { name = { type = "string", description = "show this tool's body" } } },
  run = tool_tools,
})

-- Graph memory (lua/ctxgraph/tools.lua): expand / recall / note / note_state. Registered
-- always, offered only on a graph tier (graph_only; see M.offered).
require("ctxgraph.tools").register_into(M.register, calling_session)

-- load_tools: the profile's way to the rest of the registry (see M.offered).
M.register("load_tools", {
  description = "Add tools to your tool list. Your list is deliberately short; call this "
    .. "with no arguments to see every other tool, then with `names` to load the ones "
    .. "you need (exact names, or a prefix ending in `*`).",
  input_schema = { type = "object", properties = {
    names = { type = "array", items = { type = "string" },
              description = "tool names to load; omit to list what can be loaded" } } },
  run = function(a) return M.load_for(calling_session(), a) end,
})

M.register("define_tool", {
  description = "Create a new tool at runtime by writing its Lua. The body receives a table `args` "
    .. "and must `return` a string. It runs against a capability environment: sys (exec/listdir/stat/"
    .. "mkdir_p/rmtree/home/shell), json, gold.re, gold.fs.read/write/glob, "
    .. "tools.call(name, args) to invoke another tool under inherited policy, "
    .. "events.notify(msg, level) to say something a human should see, "
    .. "and the pure Lua stdlib. Raw io/os/require/uv are deliberately absent -- compose the "
    .. "capabilities instead.",
  input_schema = {
    type = "object",
    properties = {
      name = { type = "string", description = "tool name, [A-Za-z_][A-Za-z0-9_]*" },
      description = { type = "string" },
      input_schema = { type = "object", description = "JSON Schema for the tool's arguments" },
      lua = { type = "string", description = "Lua body; receives `args`, must return a string" },
      scope = { type = "string", enum = { "session", "project", "global" },
        description = "session = this process only; project (default) = this repository, "
          .. "available to future sessions here; global = every project, use sparingly" },
      cpu = { type = "boolean", description = "true if it computes for long: it runs off the shared loop" },
      expected_revision = { type = "string",
        description = "the revision you read (from define_tool's reply or tool_search); "
          .. "refused if the tool has changed since. \"none\" = must not exist yet" },
    },
    required = { "name", "description", "lua" },
  },
  run = tool_define,
})

-- publish_tool / remove_tool: the private -> shared step and its inverse
-- (lua/toolshare.lua, BBONE-139/140).
M.register("publish_tool", {
  description = "Publish one of your private tools (session, project or global) to the shared "
    .. "scope, which other people's sessions load. The owner reviews the exact source in the "
    .. "permission ask; you pass the revision that was reviewed (from define_tool or tool_search). "
    .. "The tool must pass the evidence gate: a passing case run now, or recorded calls without a "
    .. "failure. It may call only shared or built-in tools. The private copy is removed once shared.",
  input_schema = {
    type = "object",
    properties = {
      name = { type = "string" },
      from = { type = "string", enum = { "session", "project", "global" },
        description = "the private scope to publish from; default: where the tool is" },
      expected_revision = { type = "string", description = "the private revision you reviewed" },
      shared_revision = { type = "string",
        description = "required when replacing a shared tool: the shared revision being replaced" },
      cases = { type = "array", description = "evidence: calls to run now against the exact source",
        items = { type = "object", properties = {
          args = { type = "object" },
          expect = { type = "string", description = "text the result must contain" } } } },
    },
    required = { "name", "expected_revision" },
  },
  run = function(a) return require("toolshare").publish(a) end,
})

M.register("remove_tool", {
  description = "Delete a saved tool from one scope (session, project, global or shared). The file "
    .. "is archived in the tool's revisions first. A shared tool that another shared tool calls "
    .. "cannot be removed.",
  input_schema = {
    type = "object",
    properties = {
      name = { type = "string" },
      scope = { type = "string", enum = { "session", "project", "global", "shared" } },
    },
    required = { "name", "scope" },
  },
  run = function(a)
    local ok, why = require("toolshare").remove(a.name, a.scope)
    if not ok then return M.err(M.ERR.validation, "%s", why) end
    return string.format("Removed the %s tool '%s'.", a.scope, a.name)
  end,
})

-- choose: an interactive A/B/C/D (+ free input) menu, resolved by the live front
-- end (cTUI / studio / REPL). Parks the turn until the user answers. See
-- lua/choose.lua.
M.register("choose", require("choose").def)

-- ---------------------------------------------------------------------------
-- on_event: define_tool's mirror image -- code the harness calls, rather than
-- code the model calls.
--
-- Handlers registered this way are SESSION-ONLY, and that is a decision rather
-- than an omission. Persisting them would be easy: the same data-only file
-- format define_tool now uses (pattern + body string, compiled through one
-- path) would work unchanged, and would avoid repeating the mistake where a
-- persisted "tool" carried its own load() and got _G back after a restart.
--
-- The reason not to is *when the code runs*, not how it is stored. A persisted
-- tool sits inert until a model decides to call it, in a conversation someone
-- is watching, behind whatever approval gate the front end imposes on
-- run_tool. A persisted handler runs on the next start, on every matching
-- event, with nobody having asked for anything and no gate to put in its way --
-- and an event is not a call, so there is nothing for the studio to prompt
-- about. A bad tool costs one call; a bad handler on turn:start costs every
-- future session in this project, including the ones you start to fix it.
--
-- Durable reactions therefore go through a file the user can see:
-- ~/.boggart/lua/events/<name>.lua, which the agent may write with the `write`
-- tool and which takes effect on the next reload. That keeps a review point in
-- the loop without taking the capability away.
local function tool_on_event(a)
  local op = a.op or "on"

  if op == "list" then
    local rows = events.list()
    if #rows == 0 then return "no event handlers registered" end
    local out = { string.format("%-4s %-22s %-10s %6s %6s  %s",
      "id", "event", "source", "calls", "errs", "description") }
    for _, h in ipairs(rows) do
      out[#out + 1] = string.format("%-4d %-22s %-10s %6d %6d  %s",
        h.id, h.pattern, h.source or "?", h.calls, h.errors,
        (h.desc or "") .. (h.once and " (once)" or ""))
    end
    return table.concat(out, "\n")
  end

  if op == "off" then
    local id = tonumber(a.id)
    if not id then return M.err(M.ERR.validation, "on_event op=off needs the handler 'id'") end
    if not events.off(id) then return M.err(M.ERR.not_found, "no handler #%d", id) end
    return string.format("Removed handler #%d.", id)
  end

  if op ~= "on" then return M.err(M.ERR.validation, "op must be on, off or list") end
  if type(a.event) ~= "string" or a.event == "" then
    return M.err(M.ERR.validation, "on_event needs an 'event' pattern, e.g. \"tool:*\"")
  end
  if type(a.lua) ~= "string" or a.lua == "" then
    return M.err(M.ERR.validation, "on_event needs a Lua 'lua' body")
  end
  if #a.lua>1024*1024 then return M.err(M.ERR.validation,"handler source exceeds 1 MiB") end
  -- Same compilation rules as a tool body: text only, explicit _ENV, so a
  -- handler has exactly the capability surface a generated tool has.
  local chunk, err = load("return function(event, data)\n" .. a.lua .. "\nend",
                          "@handler:" .. a.event, "t", tool_env())
  if not chunk then
    return M.err(M.ERR.validation, (tostring(err):gsub("^%[string [^%]]*%]:", "line ")))
  end
  local handler=chunk()
  local authority=require("invoke").current()
  local function guarded_handler(...)
    local function run(...)
      local result=M.protected_source(handler,...)
      M.restricted_data(result)
      return result
    end
    if authority then return require("invoke").with_context(authority,run,...) end
    return run(...)
  end
  local h = events.on(a.event, guarded_handler, {
    once = a.once and true or nil,
    desc = a.desc or ("agent handler for " .. a.event),
    source = "agent",
  })
  return string.format(
    "Registered handler #%d for %q (session-only: it disappears when this "
    .. "process exits). It runs in its own coroutine, so throwing affects "
    .. "nothing else -- but it must not block or yield (no bash, no sys.exec) "
    .. "or it will be dropped. Write ~/.boggart/lua/events/<name>.lua to make a "
    .. "handler durable.", h.id, a.event)
end

M.register("on_event", {
  description = "React to something the harness does, instead of waiting to be called. Registers a "
    .. "Lua handler for an event pattern with `*` wildcards (\"tool:*\", \"file:write\", \"*\"); the "
    .. "body receives `event` (the name) and `data` (a small table) and runs in the same capability "
    .. "environment as define_tool, plus events.notify(msg, level) to tell the user something. "
    .. "Handlers are session-only; op=list shows them, op=off removes one. "
    .. "Events: " .. (function()
        local ns = {}
        for k in pairs(events.EVENTS) do ns[#ns + 1] = k end
        table.sort(ns)
        return table.concat(ns, ", ")
      end)(),
  input_schema = {
    type = "object",
    properties = {
      op = { type = "string", enum = { "on", "off", "list" },
             description = "default 'on'" },
      event = { type = "string", description = "event pattern, e.g. \"tool:*\"" },
      lua = { type = "string", description = "Lua body; receives `event`, `data`. Must not block." },
      desc = { type = "string", description = "what this handler is for (shown by op=list)" },
      once = { type = "boolean", description = "fire at most once, then unsubscribe" },
      id = { type = "integer", description = "handler id, for op=off" },
    },
  },
  run = tool_on_event,
})

M.register("loop", {
  description = "Kick off the next X things in a row -- so you can repeat work over a COUNT (times:N), a "
    .. "LIST (over:[...]), or a drained SOURCE (a tool that yields the next item until empty) without "
    .. "hand-rolling a loop. Each item's effect is either an agent sub-turn (`task`, can invoke any tool "
    .. "-- {item}/{i}/{prev} interpolate) or a direct `tool` call (`tool`+`args`, no model round). "
    .. "Sequential by default (each finishes before the next -- a `task` loop carries memory across items "
    .. "unless `fresh`); `parallel:true` fans items out across the local server's slots (independent items "
    .. "only). Escape hatches: `until` (stop the whole loop early), `stop_on_error`/`max_failures`, and a "
    .. "per-item `verify`+`max_retries` (redo a bad item). Returns the accumulated results.",
  input_schema = {
    type = "object",
    properties = {
      -- generator (one of)
      times  = { type = "integer", description = "run this many times; each item is the index i (1..50)" },
      over   = { type = "array", description = "iterate these items; each iteration gets one as {item}" },
      source = { type = "string", description = "a tool name that yields the NEXT item each call; empty result = exhausted" },
      max    = { type = "integer", description = "hard cap on iterations (default 20 for source, ceiling 50)" },
      -- effect (one of task/tool)
      task = { type = "string", description = "an agent sub-turn per item; {item}/{i}/{prev} interpolate" },
      tool = { type = "string", description = "call this tool directly per item (deterministic, no model round)" },
      args = { type = "object", description = "args for `tool`; string values interpolate {item}/{i}" },
      -- mode
      parallel = { type = "boolean", description = "fan items out concurrently across slots (independent items only)" },
      fresh = { type = "boolean", description = "task loop: clean sub-agent each item (no shared memory); default false" },
      -- escape hatches
      ["until"] = { type = "object", description = "stop the whole loop early when this passes: {shell:\"cmd\"}/{exists:\"path\"}/{fact:\"name\",is:value}" },
      stop_on_error = { type = "boolean", description = "stop at the first failing item (default true)" },
      max_failures  = { type = "integer", description = "tolerate up to K failures before bailing (overrides stop_on_error)" },
      verify = { type = "object", description = "per-item check ({shell}/{exists}/{fact}, {item}/{i} interpolate); a bad item is redone up to max_retries" },
      max_retries = { type = "integer", description = "how many times to redo a bad item (default 1 when verify is set)" },
      effort = { type = "string", description = "reasoning effort per item: low|medium|high" },
      token_budget = { type = "integer", description = "output-token ceiling per item" },
    },
  },
  run = function(a)
    if not (a.task or a.tool) then return "Tool error: loop needs a `task` (agent turn) or a `tool` (direct call)" end
    if not (coroutine.isyieldable and coroutine.isyieldable()) then
      return "Tool error: loop can only run inside a turn (it drives work on the scheduler)"
    end
    local source_fn = a.source and function()
      local ok, r = pcall(bog.tools.run, a.source, {})
      if not ok or type(r) ~= "string" then return nil end
      r = r:gsub("%s+$", "")
      if r == "" or r:find("^Tool error:") then return nil end
      return r
    end or nil
    local ok, r = pcall(require("loop").run, {
      times = a.times, over = a.over, source = source_fn, max = a.max,
      task = a.task, tool = a.tool, args = a.args,
      parallel = a.parallel and true or false, fresh = a.fresh and true or false,
      until_ = a["until"], stop_on_error = a.stop_on_error, max_failures = a.max_failures,
      verify = a.verify, max_retries = a.max_retries,
      effort = a.effort, token_budget = a.token_budget,
    })
    if not ok then return "Tool error: " .. tostring(r) end

    local L = {}
    L[#L + 1] = string.format("Ran %d item(s)%s. %s%s",
      r.iterations, a.parallel and " (parallel)" or "",
      r.met and ("Stopped early: " .. tostring(r.detail or "condition met") .. ".")
        or (r.detail and (r.detail .. ".") or "Completed."),
      r.failures > 0 and (" " .. r.failures .. " failed.") or "")
    local budget = 2400
    for i = 1, r.iterations do
      local s = r.results[i]; if not s then break end
      local head = tostring(s.text or ""):gsub("%s+$", "")
      local cap = math.max(120, math.floor(budget / math.max(1, r.iterations - i + 1)))
      if #head > cap then head = head:sub(1, cap) .. " …[elided]" end
      budget = math.max(0, budget - #head)
      L[#L + 1] = string.format("\n[%d] %s %s", i, s.ok and "ok" or "ERROR", head)
    end
    return table.concat(L, "\n")
  end,
})

M.register("reload", {
  description = "Hot-reload the harness Lua after you have edited files under ~/.boggart/lua/. "
    .. "On a syntax error the previous code is kept and the error is returned.",
  input_schema = { type = "object", properties = {} },
  run = tool_reload,
})

-- Deferred-tool loader; the per-request offer it pairs with is api.lua's
-- (lua/toolsearch.lua).
M.register("tool_search", require("toolsearch").def)

-- Pictures from a prompt, kept under ~/ConceptArt (lua/imagegen.lua).
M.register("generate_image", require("imagegen").tool)

-- Reading the web (lua/web.lua). web_search is offered only once /websearch
-- names a provider.
M.register("web_fetch", require("web").fetch_tool)
M.register("web_search", require("web").search_tool)

-- A headless browser over the DevTools protocol (lua/browser.lua), offered
-- only where Chrome, Chromium, Edge or Brave is installed.
M.register("browser", require("browser").tool)

M.register("reload_tools", {
  description = "Rescan the on-disk tool dirs (~/.boggart/lua/tools and this project's "
    .. "tools/) and re-materialize skill tools, so a tool file you just wrote becomes "
    .. "callable THIS session -- without the full harness reload. Use this after `write`ing "
    .. "a tool file; to author AND register in one step, prefer `define_tool` instead.",
  input_schema = { type = "object", properties = {} },
  run = function()
    local added = M.reload_tools()
    if #added == 0 then
      return "Rescanned tool dirs; no new tools (files must return a table with a "
        .. "`body` string -- see define_tool's format). Active tools: " .. table.concat(M.names(), ", ")
    end
    return "Rescanned tool dirs. Newly available: " .. table.concat(added, ", ")
  end,
})

-- ---- code search: better than grep -----------------------------------------
-- One logical tool, three tiers: a code-intelligence server (llm-station's
-- ranked, AST-aware code_search) if it is connected, else boggart's own bm25
-- index over the working tree, else grep. The model calls one name and gets the
-- best backend available, degrading gracefully when the MCP server is down.
M.register("code_index", {
  description = "Build or refresh boggart's native bm25 index of the working tree's source "
    .. "files (the fallback backend for code_search), and forget files that are gone. Incremental by default; pass "
    .. "rebuild=true to wipe and reindex from scratch. Usually unnecessary -- code_search "
    .. "builds it on first use -- but handy after a large checkout.",
  input_schema = { type = "object", properties = {
    rebuild = { type = "boolean", description = "wipe the index and reindex everything" } } },
  run = function(a)
    if not (bog.store and bog.store.code_reindex) then
      return M.err(M.ERR.capability, "the store is unavailable, so the code index cannot be built")
    end
    local ok, res = pcall(bog.store.code_reindex, { rebuild = a and a.rebuild })
    if not ok then return M.err(M.ERR.runtime, "code_index failed: " .. tostring(res)) end
    return string.format("Indexed %d file(s): %d (re)indexed, %d unchanged, %d forgotten. code_search is ready.",
      res.total, res.indexed, res.skipped, res.forgotten)
  end,
})

local function code_search_native(q, limit)
  if not (bog.store and bog.store.code_search) then return nil end
  if bog.store.code_index_count() == 0 then pcall(bog.store.code_reindex, {}) end
  local ok, rows = pcall(bog.store.code_search, q, limit)
  if not ok or type(rows) ~= "table" or #rows == 0 then return nil end
  local out = { string.format("code_search (native bm25): %d hit(s) for %q", #rows, q) }
  for _, r in ipairs(rows) do
    local snip = tostring(r.snippet or ""):gsub("%s+", " ")
    out[#out + 1] = "  " .. tostring(r.path) .. (snip ~= "" and ("\n      " .. snip) or "")
  end
  return table.concat(out, "\n")
end

M.register("code_search", {
  description = "Find where something is defined or used in the codebase -- RANKED, not just "
    .. "line-matched, so prefer this over `grep`/`bash grep`. Give plain words or an "
    .. "identifier. Uses a code-intelligence server (llm-station: AST-aware, definitions "
    .. "ranked above references) when connected, else boggart's native bm25 index, else grep.",
  input_schema = { type = "object", properties = {
    query = { type = "string", description = "words or an identifier to find" },
    limit = { type = "integer", description = "max results (default 12)" } },
    required = { "query" } },
  -- Introspectable by `tools`/doctor; the run below is the live chain.
  fallback_chain = { "station zmq code_search", "mcp__llm-station__code_search",
    "code_search (native bm25)", "bash grep" },
  run = function(a)
    local q = a and a.query
    if type(q) ~= "string" or q:match("^%s*$") then
      return M.err(M.ERR.validation, "code_search needs a non-empty 'query'")
    end
    local limit = (a and tonumber(a.limit)) or 12
    -- Every tier above grep indexes the local tree; under another file
    -- backend only the grep floor searches the files the tools see.
    if not toolfs.is_local() then return M.grep_floor(q, nil, limit, true) end
    -- They index the process's tree, too: an agent in a directory of its own
    -- is answered from that directory's files.
    local own = M.agent_workdir()
    if own then
      local out = M.grep_floor(q, own, limit, true)
      if out:find("^No matches for") and q:find("%S%s+%S") then return M.grep_words(q, own, limit) end
      return out
    end

    -- 0. The ZMQ transport, when up. A failure means it just went down
    -- (stationlink flips it); the next tier answers. Never MCP as backup.
    -- active(), not up(): up() is only true once something else has already
    -- connected, so a session whose first station use was a search never used
    -- the daemon at all. Station's parameter is top_k (limit was ignored).
    local okz, stn = pcall(require, "stationlink")
    if okz and stn and stn.active and stn.active() then
      local out = stn.call("code_search", { query = q, top_k = tostring(limit) })
      -- station_miss is defined below, with the symbol tools; resolve it late.
      if out and not (M.station_miss and M.station_miss(out)) then return out end
    end

    -- 1. code-intelligence server, if it is connected (registered).
    if M.registry["mcp__llm-station__code_search"] then
      local res = M.run("mcp__llm-station__code_search", { query = q, limit = limit })
      local unavailable = type(res) == "string"
        and (res:find("^Tool error: %[tool_not_found%]") or res:find("is not connected", 1, true))
      if not unavailable then return res end
    end

    -- 2. boggart's native bm25 index (built lazily on first use).
    local native = code_search_native(q, limit)
    if native then return native end

    -- 3. grep -- the floor. Fixed-string, binary files skipped. Direct, not
    -- the bash tool (see grep_floor): a search must not need bash approval.
    return M.grep_floor(q, nil, limit, true)
  end,
})

-- Symbol-level search, answered by LLM Station's code index when its ZMQ link
-- is live (definitions from the AST, not text matches), with grep as the floor
-- so the tools exist -- and mean roughly the same thing -- without a daemon.
-- Read-only and ungated: unlike a `bash grep`, these never ask for approval.
-- A station "nothing found" is a MISS, not an answer: its index covers the
-- languages its parsers know (Lua symbols, most of this repository, are not
-- among them), so "no symbols" can mean "not indexed" as easily as "absent".
-- The next tier gets to look before the model is told there is nothing.
local function station_miss(out)
  if type(out) ~= "string" then return true end
  local head = out:gsub("^%s+", ""):sub(1, 120)
  return head == "" or head:find("^No %w+ found") ~= nil or head:find("^No results") ~= nil
    or head:find("^Found 0 ") ~= nil
end
M.station_miss = station_miss

local function station_call(tool, params)
  -- station indexes the local tree; under another file backend it would
  -- answer about files the tools cannot see
  if not toolfs.is_local() then return nil end
  -- nor does it index a directory an agent has to itself
  if M.agent_workdir() then return nil end
  local okz, stn = pcall(require, "stationlink")
  if not (okz and stn and stn.active and stn.active()) then return nil end
  local out = stn.call(tool, params)
  if not station_miss(out) then return "[answered by llm-station " .. tool .. "]\n" .. out end
  return nil
end

-- The grep floor runs grep itself, not the `bash` tool: these are read-only
-- lookups, and routing them through bash put a fixed, harmless grep behind the
-- bash approval gate -- a search tool asking permission to search.
local function sq(x) return "'" .. tostring(x):gsub("'", "'\\''") .. "'" end
local function grep_floor(pattern, path, limit, fixed)
  -- A backend that is not the local disk has no files for grep to open.
  if not toolfs.is_local() then
    local hits = toolfs.grep(tostring(pattern), path or toolfs.backend().root or ".", math.floor(limit or 30), not fixed)
    return #hits > 0 and table.concat(hits, "\n") or ("No matches for " .. tostring(pattern))
  end
  path = path or M.agent_workdir()
  local cmd = "grep -rnI" .. (fixed and "F" or "w") .. " -e " .. sq(pattern) .. " "
    .. (path and sq(path) or ".") .. " 2>/dev/null | head -n " .. tostring(math.floor(limit or 30))
  local ok, r = pcall(require("proc").run, cmd, 60)
  if not ok or type(r) ~= "table" then return M.err(M.ERR.runtime, "grep failed: " .. tostring(r)) end
  local out = (r.out or ""):gsub("%s+$", "")
  return out ~= "" and out or ("No matches for " .. tostring(pattern))
end
M.grep_floor = grep_floor

-- grep_words(query, dir, limit): the files under dir that hold any of the
-- query's words, those with the most distinct words first. For a query of
-- several words that no one line holds as written.
function M.grep_words(query, dir, limit)
  local hits, files, n = {}, {}, 0
  for w in query:gmatch("%S+") do
    n = n + 1
    if n > 8 then break end
    local r = require("proc").run("grep -rlIiF -e " .. sq(w) .. " " .. sq(dir) .. " 2>/dev/null | head -n 2000", 60)
    for f in (r.out or ""):gmatch("[^\n]+") do
      if not hits[f] then hits[f] = {}; files[#files + 1] = f end
      hits[f][#hits[f] + 1] = w
    end
  end
  if #files == 0 then return "No matches for " .. query end
  table.sort(files, function(a, b)
    if #hits[a] ~= #hits[b] then return #hits[a] > #hits[b] end
    return a < b
  end)
  local out = {}
  for i = 1, math.min(#files, math.floor(limit)) do out[i] = files[i] .. ": " .. table.concat(hits[files[i]], ", ") end
  return "No line has the whole query; files by the words they hold:\n" .. table.concat(out, "\n")
end

M.register("symbol_search", {
  description = "Find where a function, class, method or variable is DEFINED, by name or partial "
    .. "name. Uses LLM Station's code index (AST-aware) when connected, else a word grep. "
    .. "Prefer this over grep for 'where is X defined'.",
  input_schema = { type = "object", properties = {
    query = { type = "string", description = "the symbol name, or part of it" },
    symbol_type = { type = "string", description = "optional: function | class | method | variable" },
    limit = { type = "integer", description = "max results (default 20)" } },
    required = { "query" } },
  fallback_chain = { "station zmq symbol_search", "grep -w" },
  run = function(a)
    local q = a and a.query
    if type(q) ~= "string" or q:match("^%s*$") then
      return M.err(M.ERR.validation, "symbol_search needs a non-empty 'query'")
    end
    local limit = tonumber(a.limit) or 20
    local params = { query = q, limit = math.floor(limit) }
    if type(a.symbol_type) == "string" and a.symbol_type ~= "" then params.symbol_type = a.symbol_type end
    return station_call("symbol_search", params) or grep_floor(q, nil, limit)
  end,
})

M.register("find_references", {
  description = "Find every use of a symbol across the codebase (callers, reads, imports). Uses "
    .. "LLM Station's AST-aware reference finder when connected, else a whole-word grep. "
    .. "Prefer this over grep before renaming or changing a function's signature.",
  input_schema = { type = "object", properties = {
    symbol = { type = "string", description = "the exact symbol name" },
    path = { type = "string", description = "optional directory or file to limit the search" },
    include_definition = { type = "boolean", description = "also list the definition (default true)" },
    limit = { type = "integer", description = "max results for the grep fallback (default 50)" } },
    required = { "symbol" } },
  fallback_chain = { "station zmq find_references", "grep -w" },
  run = function(a)
    local sym = a and a.symbol
    if type(sym) ~= "string" or not sym:match("^[%w_%.:]+$") then
      return M.err(M.ERR.validation, "find_references needs a 'symbol' (an identifier)")
    end
    local params = { symbol = sym }
    if type(a.path) == "string" and a.path ~= "" then params.path = a.path end
    if a.include_definition == false then params.include_definition = "false" end
    return station_call("find_references", params) or grep_floor(sym, a.path, tonumber(a.limit) or 50)
  end,
})

M.register("sql", {
  description = "Run SQL against boggart's local SQLite database (~/.boggart/boggart.db). "
    .. "By default runs a query and returns rows as JSON; set write=true for "
    .. "INSERT/UPDATE/DELETE/CREATE (returns changes+rowid). Use ? placeholders with params. "
    .. "Tables include memory, kv, sessions, meta -- and any you create. FTS5 is available.",
  input_schema = {
    type = "object",
    properties = {
      sql = { type = "string" },
      params = { type = "array", description = "positional values for ? placeholders" },
      write = { type = "boolean", description = "true for statements that modify data/schema" },
    },
    required = { "sql" },
  },
  run = function(a)
    if type(a.sql) ~= "string" then return M.err(M.ERR.validation, "sql requires 'sql'") end
    local params = a.params
    if params == json.null then params = nil end
    if a.write then
      local ok, r, e = pcall(bog.db.run, bog.db, a.sql, params)
      if not ok then return M.err(M.ERR.runtime, tostring(r)) end
      if r == nil then return M.err(M.ERR.runtime, tostring(e)) end
      return string.format("ok: changes=%d rowid=%d", r.changes, r.rowid)
    end
    local ok, rows, e = pcall(bog.db.query, bog.db, a.sql, params)
    if not ok then return M.err(M.ERR.runtime, tostring(rows)) end
    if rows == nil then return M.err(M.ERR.runtime, tostring(e)) end
    return string.format("%d row(s):\n%s", #rows, json.encode(rows))
  end,
})

M.register("kv", {
  description = "Get/set/delete/list simple key-value metadata in the local store.",
  input_schema = {
    type = "object",
    properties = {
      op = { type = "string", enum = { "get", "set", "del", "list" } },
      key = { type = "string" },
      value = { type = "string" },
    },
    required = { "op" },
  },
  run = function(a)
    local op = a.op
    if op == "get" then
      local v = bog.store.kv_get(a.key or "")
      return v ~= nil and v or "(nil)"
    elseif op == "set" then
      if type(a.key) ~= "string" then return M.err(M.ERR.validation, "kv set requires 'key'") end
      bog.store.kv_set(a.key, a.value or "")
      return "ok"
    elseif op == "del" then
      bog.store.kv_del(a.key or "")
      return "ok"
    elseif op == "list" then
      return json.encode(bog.store.kv_list(a.key))
    end
    return M.err(M.ERR.validation, "kv op must be get/set/del/list")
  end,
})

M.register("mcp_add", {
  description = "Connect an MCP server and register its tools as mcp__<name>__<tool>. "
    .. "stdio: {name, command, args?, env?, sandbox?}. http: {name, transport='http', url, headers?}. "
    .. "A stdio server runs in the OS jail (workspace-write) unless sandbox is given; "
    .. "sandbox='off' needs a person's approval.",
  input_schema = {
    type = "object",
    properties = {
      name = { type = "string" },
      transport = { type = "string", enum = { "stdio", "http" } },
      command = { type = "string" },
      args = { type = "array" },
      env = { type = "object" },
      url = { type = "string" },
      headers = { type = "array" },
      sandbox = { type = "string", enum = { "workspace-write", "read-only", "off" } },
    },
    required = { "name" },
  },
  run = function(a)
    if not bog.mcphost then return M.err(M.ERR.capability, "MCP host unavailable") end
    -- A server the model names is a program the model chose: it is jailed
    -- whatever the session's mode, as a bash command would be in an
    -- unattended run. "off" reaches here only past perm.decide, which asks a
    -- person for it below auto mode (perm.mcp_unjailed).
    local spec = {}
    for k, v in pairs(a) do spec[k] = v end
    if spec.sandbox == nil and spec.url == nil and spec.transport ~= "http" and spec.transport ~= "sse" then
      spec.sandbox = { mode = "workspace-write" }
    end
    -- nor in a looser one than this thread's or agent's own, "off" included
    local floor = require("jail").floor()
    if floor and spec.sandbox ~= nil then
      local sb = {}
      for k, v in pairs(type(spec.sandbox) == "table" and spec.sandbox or {}) do sb[k] = v end
      for k, v in pairs(require("jail").narrow(spec.sandbox, floor)) do sb[k] = v end
      spec.sandbox = sb
    end
    local names, err = bog.mcphost.add(spec)
    if not names then return M.err(M.ERR.runtime, tostring(err)) end
    return string.format("connected '%s' with %d tool(s): %s", a.name, #names, table.concat(names, ", "))
  end,
})

M.register("mcp", {
  description = "List connected MCP servers and the tools they expose.",
  input_schema = { type = "object", properties = {} },
  run = function(a)
    if not bog.mcphost then return "(MCP host unavailable)" end
    local out = {}
    for _, s in ipairs(bog.mcphost.list()) do
      out[#out + 1] = s.server .. ": " .. table.concat(s.tools, ", ")
        .. "  [" .. bog.mcphost.generation(s.server) .. "]"
        .. (s.sandbox and ("  sandbox " .. s.sandbox) or "")
    end
    -- configured but not connected (down, needs approval, skipped), with why
    for _, r in ipairs(bog.mcphost.servers and bog.mcphost.servers() or {}) do
      if r.state ~= "connected" then
        out[#out + 1] = tostring(r.name) .. ": " .. tostring(r.state) .. " (" .. tostring(r.source) .. ")"
          .. (r.reason and (" -- " .. r.reason) or "")
      end
    end
    return #out > 0 and table.concat(out, "\n") or "(no MCP servers connected)"
  end,
})

M.register("mcp_resource", {
  description = "Read an MCP server's resources (context it exposes by URI). "
    .. "op='list' lists a server's resources; op='read' returns one resource's contents by uri.",
  input_schema = {
    type = "object",
    properties = {
      op = { type = "string", enum = { "list", "read" } },
      server = { type = "string", description = "the MCP server's name (see the mcp tool)" },
      uri = { type = "string", description = "op=read: the resource's URI, from op=list" },
    },
    required = { "op", "server" },
  },
  run = function(a)
    local H = bog.mcphost
    if not H then return M.err(M.ERR.capability, "MCP host unavailable") end
    if a.op == "list" then
      local list, err = H.resources(a.server)
      if not list then return M.err(M.ERR.runtime, tostring(err)) end
      if #list == 0 then return "(server " .. tostring(a.server) .. " lists no resources)" end
      local out = {}
      for _, r in ipairs(list) do
        out[#out + 1] = tostring(r.uri) .. "  " .. tostring(r.name or "")
          .. (r.mimeType and ("  (" .. tostring(r.mimeType) .. ")") or "")
          .. (type(r.description) == "string" and r.description ~= "" and ("  -- " .. r.description) or "")
      end
      return table.concat(out, "\n")
    elseif a.op == "read" then
      local text, err = H.read_resource(a.server, a.uri)
      if not text then return M.err(M.ERR.runtime, tostring(err)) end
      return text
    end
    return M.err(M.ERR.validation, "mcp_resource op must be list or read")
  end,
})

-- memory tools
for name, def in pairs(bog.memory.tools) do M.register(name, def) end

-- plan/task tools: compiled procedures (run_plan/define_task/tasks). A defined
-- task chains tool calls with no model turn between them -- a skill minus the
-- per-step call. See lua/plan.lua.
for name, def in pairs(require("plan").tools) do M.register(name, def) end

-- goap tools: opt-in goal planning (goap/define_action/blackboard). The model
-- states a goal world-state; A* over declared actions finds the tool ordering.
-- See lua/goap.lua and lua/blackboard.lua.
for name, def in pairs(require("goap").tools) do M.register(name, def) end

-- HTN tools: compound tasks with alternative methods, planned with
-- backtracking and run with a replan loop (define_htn/htn), and the shared work
-- board an unordered method's subtasks are posted to, which any agent may take
-- from (take_work/work_done/work_failed/work_items). See lua/htn.lua and
-- lua/workitems.lua.
for name, def in pairs(require("htn").tools) do M.register(name, def) end
for name, def in pairs(require("workitems").tools) do M.register(name, def) end
-- the shared blackboard's facts (bb_get/bb_put/bb_facts/bb_changes), shared by
-- every agent and boggart process on the machine. See lua/bb.lua.
for name, def in pairs(require("bb").tools) do M.register(name, def) end

-- claims tools: the shared edit blackboard (claim/release/claims) so concurrent
-- agents coordinate on files instead of colliding. See lua/claims.lua.
for name, def in pairs(require("claims").tools) do M.register(name, def) end
-- handoffs: passing work to another person or agent and answering what was
-- passed to you (lua/handoff.lua)
for name, def in pairs(require("handoff").tools) do M.register(name, def) end

-- plansup tools: durable plans + fleet supervision (plan_new/plan_step/... and
-- fleet_status/plan_status/swarm_report/panel_refresh). The shared SQLite plans
-- tables are the coordination medium for multi-agent work; the planner skill
-- writes them, the supervisor skill reads them. See lua/plansup.lua and
-- docs/agent-planning.md.
for name, def in pairs(require("plansup").tools) do M.register(name, def) end

-- git tools: model-facing wrappers (checkpoint/restore/git_diff/worktree) over
-- the C `git` capability (src/lgit.c). Tooling and policy are C; these are the
-- thin Lua glue the model calls. See lua/gittools.lua.
for name, def in pairs(require("gittools").tools) do M.register(name, def) end

-- skill tools: list/author/import skills (skills, define_skill, import_skill).
-- define_tool's counterpart for behaviour; imports compile markdown SKILL.md to
-- Lua so there is one substrate. See lua/skills.lua.
for name, def in pairs(require("skills").tools) do M.register(name, def) end

-- skill router: find_skill, BM25 search over the skill corpus so the model can
-- discover which skills fit a task before granting them. See lua/skillrouter.lua.
for name, def in pairs(require("skillrouter").tools) do M.register(name, def) end

-- The tools every state that loads this file has, a worker's included, by the
-- definition they had here. A name registered later, or replaced, is this
-- state's alone (workers.runs_here).
M.builtin = {}
for name, d in pairs(M.registry) do M.builtin[name] = d end

-- An exec worker (lua/execworker.lua, BBONE-120) runs only the lua tool's own
-- body; every tool a program calls is the parent's. So its boot skips the
-- tool files and skills, which are most of what a boot costs in a full home.
local exec_worker = (rawget(_G, "boggart") or {}).subcommand == "exec-worker"

-- model/user-defined tool files
if not exec_worker then load_user_tools() end

-- skill-provided tools (a skill's `provides`): compiled into the registry after
-- the tool files so they survive /reload the same way. See M.materialize_skills.
if not exec_worker then M.materialize_skills() end

-- get(name) -> a Callable wrapping this tool, so any Lua invokes a tool the
-- way the model does (registry -> run), and tools compose into pipelines.
-- The model's tool_use path still calls M.run directly; this is the
-- call-from-anywhere and chaining surface, on the same run.
function M.get(name)
  local callable = require("callable")
  return callable.new({
    name = name,
    run = function(args) return M.run(name, args or {}) end,
  })
end

return M
