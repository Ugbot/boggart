-- toolbrief.lua -- the short texts the core tools are offered with.
--
-- Every request carries the schema of every offered tool, so what a new session
-- is offered is paid for on each one. A tool's registry entry keeps the whole
-- explanation; lua/toolsearch.lua offers the texts below in its place, and
-- `tool_search "select:NAME"` answers with the entry as it is written. Only
-- texts differ: every parameter, type, enum and required name is the entry's
-- own.
--
-- A text is for one definition, named by `of`. A tool that says anything else (one
-- of the user's own under the same name, a definition edited since) is offered
-- as it is written, so the model is never told about a tool that is not there.
-- After changing a core tool's definition, bring its text here up to date and
-- take the new `of` from the failure in tests/toolsearch.lua.
--
-- What belongs here is what a first call needs: what the tool is for, what each
-- parameter takes, its default, and what it cannot be combined with. When to
-- prefer it, how it works and the rarer cases are the entry's
-- (tests/toolsearch.lua holds the total to a cap).
local json = require("json")
local M = {}

-- name -> { of, description, params = { [parameter] = text } }. "a.b" is the field
-- b of parameter a (of its items, when a is a list).
M.TEXT = {
  spawn = { of = "29c0f084",
    "Spawn a sub-agent to work on `task` in parallel; returns its id, and `await` collects its result. It knows only "
      .. "what `task` says, unless fork=true. Say what success is with deliverables, verify or schema: a child that "
      .. "misses it is reported failed. Full notes: tool_search \"select:spawn\".",
    params = {
      task = "all it needs to know",
      agent = "researcher, coder, critic, planner or coordinator",
      pack = "an active pack whose model, policy and MCP servers it runs under",
      model = "a model id, an endpoint preset's name, or preset/model-id (default: yours)",
      skills = "skills to carry out; their code checks gate the result",
      deliverables = "absolute paths it must create",
      verify = "the check it must pass: a checker tool's name; {tool, args}; {cmd, cwd, timeout_sec}, a command that must "
        .. "exit 0 (cmd 'auto': the project's tests); testrun:gate or testrun:quick, the project's declared tests",
      task_key = "the tracker task it closes; runs its tests in gate mode",
      effort = "minimal|low|medium|high, or none to send no setting (default: yours)",
      schema = "JSON Schema its answer must match; for a result you will branch on",
      sandbox = "OS jail for its commands; can only narrow yours",
      perms = "can only narrow your permissions: {bash={[\"git *\"]=\"allow\",[\"*\"]=\"deny\"}, edit={[\"src/**\"]=\"allow\"}}",
      budget = "most output tokens; over it the child fails",
      fork = "start from a copy of your conversation, when it needs your context; not with agent or skills, nor in a fork",
      worktree = "its own git worktree and branch, its changes committed there (in a thread's turn); for children that edit in parallel",
      name = "shown on its thread and approvals",
      backend = "default boggart. claude and codex use their own tools, outside per-call approval; not with fork, agent or skills",
      deadline_s = "seconds until it is stopped and fails; at most your time left",
      timeout_s = "claude and codex: the same (default 1800)",
      budget_usd = "most it and its children may spend (estimated); at least 0.5 for claude, not with codex",
      budget_usd_unpriced = "let budget_usd take a model with no price",
    },
  },
  define_tool = { of = "7f9f5f40",
    "Create a tool by writing its Lua: the body gets a table `args` and returns a string. In scope: sys (exec, listdir, "
      .. "stat, mkdir_p, rmtree, home, shell), json, gold.re, gold.fs.read/write/glob, tools.call(name, args), "
      .. "events.notify(msg, level) and pure Lua; no io, os, require or uv.",
    params = {
      cpu = "true if it computes for long",
      expected_revision = "the revision you read, refused if it has changed; \"none\" = must not exist yet",
      input_schema = "JSON Schema of args",
      lua = "the body",
      scope = "this process, this repository (default) or every project",
    },
  },
  remember = { of = "d4e27d8f",
    "Save a durable fact to long-term memory, kept across sessions: preferences, project facts, decisions. Re-using a "
      .. "title overwrites that memory.",
    params = {
      body = "the note",
      importance = "0..1 (default 0.5); 0.8 or more is never forgotten",
      scope = "who recalls it: this project (default), a team (crew) or everyone",
      team = "which crew, when in several",
      tier = "working (fades in days), episodic (what happened), semantic (a fact, default) or procedural (how to)",
      title = "short and unique: the key",
    },
  },
  choose = { of = "1ca62d6e",
    "Ask the user to pick from a small menu, or type an answer, and continue THIS turn on it, when the next step is "
      .. "their call. Each option has a label and one of `prompt` or `run`.",
    params = {
      input = "allow a typed answer too (default true)",
      prompt = "the question",
      ["options.key"] = "override the a/b/c letter",
      ["options.label"] = "",
      ["options.prompt"] = "text handed back to you",
      ["options.run"] = "its result is handed back: {tool, args} | {lua=\"return ...\"} | {cmd=\"/slash\"}",
    },
  },
  history = { of = "b2aa3871",
    "List checkpoints, newest first: the automatic per-turn ones and those made with `checkpoint`. Each has its sha (for "
      .. "`restore` or `git_diff`), time, turn and the files changed.",
    params = { path = "only those that changed it", session = "only this session id" },
  },
  lua = { of = "f81c2813",
    "Run Lua in-process and return its value or printed output. PREFER THIS over python/awk/sed for file and text work. "
      .. "In scope: gold.re (regex: match/gmatch/all/gsub/find/test), gold.fs.read/write/glob, sys, json, the Lua libraries.",
    params = { code = "an expression or statements", timeout_ms = "default and most: 30000" },
  },
  find_references = { of = "b8c9f964",
    "Find every use of a symbol (callers, reads, imports). Prefer this over grep before renaming or changing a signature.",
    params = { include_definition = "default true", limit = "default 50",
               path = "directory or file to search", symbol = "the exact name" },
  },
  code_search = { of = "f660f50d",
    "Find where something is defined or used in the codebase, RANKED: prefer this over grep.",
    params = { query = "plain words or an identifier", limit = "default 12" },
  },
  symbol_search = { of = "f64dde5d",
    "Find where a function, class, method or variable is DEFINED. Prefer this over grep.",
    params = { query = "its name, or part of it", symbol_type = "function | class | method | variable" },
  },
  restore = { of = "441a9cb0",
    "Undo: return the working tree to a checkpoint. History, branch and index stay; files added since are removed. The "
      .. "tree before is checkpointed first, so this can be undone.",
  },
  checkpoint = { of = "bead0e65",
    "Snapshot the whole working tree, new files included, so it can be restored; returns a sha. Touches no branch or "
      .. "index. Take one before a risky edit.",
    params = { label = "a name for it" },
  },
  await = { of = "45df11f6",
    "Wait for spawned sub-agents and return their results; after timeout_s, those in so far and who is still running.",
    params = { ids = "from spawn", timeout_s = "default 1800" },
  },
  read = { of = "44363ac4",
    "Read a file in chunks of lines. Reports continue_offset: pass it as start_line for the next.",
    params = { max_lines = "default 120", path = "an image (png, jpeg, gif, webp) is returned as one",
               start_line = "1-based (default 1)", whole = "the entire file" },
  },
  bash = { of = "dc2332df",
    "Run a shell command (/bin/sh); returns stdout+stderr and the exit code. Large output is saved to a file and summarised.",
    params = { cwd = "default: the project's", timeout_sec = "default 120" },
  },
  recall = { of = "92c156a1",
    "Search stored memories; with no query, all of them.",
    params = { query = "", scope = "" },
  },
  git_diff = { of = "42cbfad4",
    "Show what changed in the working tree since a checkpoint or ref.",
    params = { ref = "sha, ref or checkpoint label (default HEAD)" },
  },
}

-- The schema node a parameter path names, or nil.
local function at(schema, path)
  local node = schema
  for part in path:gmatch("[^.]+") do
    if type(node) ~= "table" then return nil end
    if type(node.items) == "table" then node = node.items end
    node = type(node.properties) == "table" and node.properties[part] or nil
  end
  return node
end
M.at = at

local function copy(v)
  if type(v) ~= "table" or v == json.array then return v end
  local r = setmetatable({}, getmetatable(v))
  for k, x in pairs(v) do r[k] = copy(x) end
  return r
end

-- of(t) -> which definition t is.
function M.of(t)
  return require("hash_c").sha256(json.encode{ t.description or "", t.input_schema }):sub(1, 8)
end

-- schema(t) -> t as it is offered: the same table when there is no text here for
-- it. Kept while t's own schema table lives, since an offer is made per request.
local made = setmetatable({}, { __mode = "k" })
function M.schema(t)
  local brief = M.TEXT[t.name]
  if not brief or type(t.input_schema) ~= "table" then return t end
  local kept = made[t.input_schema]
  if kept and kept.from == t.description then return kept.offered end
  if brief.of ~= M.of(t) then
    made[t.input_schema] = { from = t.description, offered = t }
    return t
  end
  local out = copy(t)
  out.description = brief[1]
  for path, text in pairs(brief.params or {}) do
    local node = at(out.input_schema, path)
    if node then node.description = text ~= "" and text or nil end
  end
  made[t.input_schema] = { from = t.description, offered = out }
  return out
end

return M
