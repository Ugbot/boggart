# Boggart for VS Code

Chat, diffs and approvals for Boggart inside VS Code, over the Agent Client
Protocol (`boggart acp`). See [docs/vscode.md](../../docs/vscode.md).

- `src/acp.js`: the ACP client (JSON-RPC over the child's stdio)
- `src/session.js`: the chat transcript and the approval mapping
- `src/extension.js`: the VS Code side (commands, sidebar chat view and panel, diff editor, session picker)
- `test/run.js`: `node test/run.js`, with `BOGGART_TEST_BIN` pointing at a
  built `boggart` for the end-to-end part
