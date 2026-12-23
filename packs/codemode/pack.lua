-- packs/codemode: code mode for MCP clients (docs/code-mode-clients.md).
-- Data only: the loader reads this with no globals before any code runs.
return {
  format = 1,
  id = "codemode",
  version = "0.1.2",
  host = "^1.0",
  -- `boggart mcp --code-mode` (exec, wait, cancel, end_task, show_required_actions) is what this
  -- pack registers clients against; an older core has no such server.
  core = "0.2.0",
  description = "Code mode for MCP clients: register `boggart mcp --code-mode` with "
    .. "Claude Code, Codex and other clients, check the server answers, and a skill "
    .. "that batches tool calls into one program.",
  entry = "init",
  files = { "clients.lua", "check.lua" },
  skills = { codemode = "skills/codemode.lua" },
  -- the skill drives the lua tool, which can reach whatever its caller may
  capabilities = { tools = { "lua" }, exec = true },
}
