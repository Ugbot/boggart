# `boggart acp`: Boggart as an Agent Client Protocol agent

`boggart acp` runs Boggart as an [Agent Client Protocol](https://agentclientprotocol.com)
agent: JSON-RPC 2.0 over stdin and stdout, one message per line, protocol
version 1. ACP clients such as Zed and t3code start it as a child process and
drive it. (BTEAM-59, BTEAM-60; lua/acp.lua.)

```
boggart acp [--model ID]
```

`--model` sets the model that sessions use when they have not chosen one. The
default is the one `boggart` would use.

## Setting it up in a client

**Zed** (`settings.json`):

```json
{
  "agent_servers": {
    "Boggart": { "command": "boggart", "args": ["acp"] }
  }
}
```

**JetBrains IDEs** (AI Assistant): choose Add Custom Agent in the AI Chat, or edit
`~/.jetbrains/acp.json`, and give the full path of the program:

```json
{
  "agent_servers": {
    "Boggart": { "command": "/usr/local/bin/boggart", "args": ["acp"], "env": {} }
  }
}
```

Boggart is then in the chat's list of agents. This follows
[JetBrains' page](https://www.jetbrains.com/help/ai-assistant/acp.html), which says
that agents set up this way do not work in WSL. It has not been tried in an IDE.

**VS Code**: the extension in `editors/vscode` ([vscode.md](vscode.md)).

**t3code**: Settings, Providers, Show more, Local ACP command. Set the
executable to `boggart`, add one argument row `acp`, and pick a display name
(t3code `docs/user/providers-acp.md`).

The process needs whatever a normal `boggart` run needs: a model key in the
environment or stored with `/auth`, and its `BOGGART_HOME`.

## How it maps onto Boggart

No second agent loop is involved. Each ACP session is a **thread**, and the
adapter drives it through the same `/threads` contract
([serve-threads-api.md](serve-threads-api.md)). That contract is served by
the in-process serve core that `boggart thread` uses.

| ACP | Boggart |
|---|---|
| `initialize` | Answers `protocolVersion: 1`. A client that asks for 2 (t3code does) gets 1, as the spec's negotiation rule requires. Advertises `loadSession`, `sessionCapabilities` `list`, `resume`, `fork` and `delete`, `image`, `audio` and `embeddedContext` prompts, and `http` and `sse` MCP servers. |
| `session/new {cwd}` | `POST /threads/attach {cwd}`: an unmanaged thread working in `cwd`. The session id is the thread id (`t_…`). |
| `session/prompt` | `POST /threads/:id/prompt {approvals: "park"}`. This is a turn on the serve loop, in the thread's session and directory. An `image` block, an `audio` block and a binary embedded resource go on the prompt as attachments (`attachments`, [serve-threads-api.md](serve-threads-api.md)): an image reaches the model as an image block; audio and other binary data are stored with the thread and the model is told their path (no model Boggart drives takes audio). |
| `session/update` | Mapped from the thread's events (`GET /threads/:id/events`): `turn:text` becomes `agent_message_chunk`, `turn:thinking` becomes `agent_thought_chunk`, `tool:before` becomes `tool_call` (with `kind`, `locations`, `rawInput`, and the change as a `diff` for write and edit; see [What a diff shows](#what-a-diff-shows)), and `tool:result` and `tool:refused` become `tool_call_update`. |
| `session/request_permission` | A gated call parks as an approval ask, and the client's choice is posted to `POST /threads/:id/approvals/:rid`. `allow_once` approves the call. `allow_always` is the thread's `always`, which covers this tool inside the workspace for this thread. `reject_once` denies the call. `reject_always` denies this call, and the adapter then denies that tool's later asks in this session without asking. A `cancelled` outcome, or any outcome the adapter does not recognise, is a deny. |
| `session/cancel` | `POST /threads/:id/cancel`. The prompt answers `stopReason: "cancelled"` once the turn has ended, or 1.5 s after the cancel, whichever comes first. |
| `session/load {sessionId, cwd}` | Replays the thread's transcript (`GET /threads/:id/history`) as `user_message_chunk`, `agent_message_chunk`, `agent_thought_chunk`, `tool_call` and `tool_call_update`, then answers. `cwd` must be the thread's directory. Any thread with that directory loads, including one bmux or `boggart thread` made (a worktree thread, whose directory is its worktree): the client then drives that thread, as `session/list` offers it. A replayed `tool_call` carries no diff. |
| `session/resume {sessionId, cwd}` | As `session/load` without the replay: for a client that keeps its own copy of the conversation. |
| `session/fork {sessionId, cwd}` | `POST /threads/:id/fork`: a new session that starts with a copy of the conversation. An ACP session is an attached thread, so the fork is attached to the same `cwd` and shares its files; the source is not changed. A managed thread (one bmux made) forks at its last turn into a worktree of its own. Answers `sessionId`, `modes`, `models` and `configOptions`. |
| `session/delete {sessionId}` | `DELETE /threads/:id`: the session leaves `session/list` and `boggart thread list`. Files in `cwd` are not touched. A managed thread is refused: its worktree and branch are removed with `boggart thread remove`. |
| `mcpServers` on `session/new`, `load`, `resume` and `fork` | Connected in the agent process (stdio, `http` and `sse`), with their tools registered as `mcp__<name>__<tool>` and gated like any tool. The process serves one client, so a server one session names is there for that client's other sessions too. A name Boggart's own MCP configuration already connects keeps that connection. They close when the client goes. At most 16 per connection; a server that fails to connect is logged on stderr and the session goes on. |
| `fs/read_text_file` | When the client's `clientCapabilities.fs.readTextFile` is true, a `read` in one of its sessions' turns asks the client for the file (so the model sees unsaved editor buffers). A client error, or no answer in 10 s, reads the disk. |
| `fs/write_text_file` | When `clientCapabilities.fs.writeTextFile` is true, every `write`, `edit`, `multi_edit` and `apply_patch` in one of its sessions' turns writes the disk first, then sends the client the file's new text, so an open buffer holds the agent's change rather than a stale copy. The disk stays the record: checkpoints and diffs read it. A client error, or no answer in 10 s, leaves the disk's copy. |
| `choose` questions | Go to the client as `session/request_permission`: the question is the tool call's title and content, each choice an option (`question:<key>`), and a last option (`skip_question`) skips it. The pick is the question's answer and the turn goes on. A cancelled outcome or an unknown option cancels the question, and the model is told so. A question that also takes typed text offers only its choices here. |
| `session/list {cwd?, cursor?}` | Lists the active threads that have a directory, filtered by `cwd`, 50 per page. |
| `models` on `session/new` and `session/load` | `{currentModelId, availableModels}`: the thread's model first, then presets, then the catalog (at most 100). This is the shape t3code reads. The same list also goes out as a `model` config option. |
| `session/set_model {modelId}` and `session/set_config_option {configId: "model", value}` | `POST /threads/:id/model`. |
| `modes`, `session/set_mode` | The permission modes `smart`, `edits`, `manual`, `auto`, `plan` and `chat` (`POST /threads/:id/mode`). |
| `available_commands_update` | Sent after `session/new` and `session/load`: `/mode`, `/model` and `/diff`. The adapter handles these itself. `/mode` alone also says which [sandbox](sandbox.md#a-threads-own-sandbox) the thread runs in. They work as the whole prompt, or as t3code's `<user_request>`. |

Because sessions are threads, they show up in `boggart thread list` and in
bmux, and `boggart thread diff <id>` shows what a session changed.

## The working directory and permissions

ACP says a session's `cwd` must be an absolute path. That path is the
session's root: relative paths resolve from it, whatever directory the agent
was started in. The `cwd` is the thread's workspace:

- The session's tools work in it: `bash` starts there and relative paths
  resolve from it.
- It is the workspace that the permission guards judge against. A write
  outside it asks even under `always`. A credentials file is refused.
- A `.boggart/project.json` `perm_mode` in the repository narrows the
  session's mode.

`cwd` is stored with symlinks resolved. Refused values: a relative path, a
missing directory, and `/`.

In a git checkout, each turn's end writes a checkpoint ref
`refs/boggart/<thread>/turn-N` into that repository, as it does for every
thread. That ref is what thread revert and the per-turn diffs use.

Turns run one at a time across all sessions, as the serve loop does. A
second session's prompt waits behind the first. An unanswered permission
request is withdrawn (`$/cancel_request`) and counts as a deny when its ask
expires. That happens after `BOGGART_SERVE_PARK_TIMEOUT` seconds (default
600), or after `BOGGART_SERVE_PARK_CONTENDED` seconds (default 60) once other
work is queued. Every wait has a deadline.

## What a diff shows

A write's `tool_call` goes out when the call is about to run, before the
permission guards have judged it, and a permission request goes to a client
that has approved nothing yet. So the old text of the file is read only when
the file is the session's own: its real path (links followed, as the guard
resolves a write's target) is under the session's `cwd`, it is not a file the
credential guard protects (`.env`, `.ssh/`, `id_rsa` and the rest of
`perm.SECRETS`), and it is a regular file of at most 256 KB. Then the call
carries an ACP `diff` with `oldText`; a file that does not exist yet gets
`oldText: null`. Any other write (outside `cwd`, through a link that leads
out, a credential, a file too big) is never opened: the call carries the new
text as plain content, marked as not showing the current content, and not a
`diff`, which would claim a new file. An edit's diff is the model's own
`old`/`new` strings.

The checks run on paths, and the file is opened after them. So the open file
is checked again: its path is resolved again and must still land under `cwd`,
and the file it names must be the one that was opened (same device and
inode). A parent directory swapped for a link out of `cwd` between the checks
and the open is therefore not followed. These reads are synchronous on the
loop, bounded at 256 KB.

A permission request comes after the guard has judged the call and decided to
ask. By then the guard has read the target and computed a bounded hunk (40
rows of at most 400 bytes; `perm.ask_diff`). The TUI, Studio and the serve's
approvals show every approver that hunk. For a write whose old text the
`tool_call` could not show (outside `cwd`, through a link), the request adds
the hunk as a fenced `diff` text block after the new text. Then the person
approving can see what the write replaces, not just what it writes. A
credential file never gets a hunk, whether by its name or by where it lands.
The guard refuses those writes before asking anyway.

## stdout

stdout carries JSON-RPC messages and nothing else. Before any Lua runs, the
C entry point moves the real stdout to a private descriptor that child
processes do not inherit, and points fd 1 at stderr. A stray print therefore
cannot corrupt the stream. Logs go to stderr. When stdin closes, the agent
cancels what is running and exits 0.

## Not supported

- **Client terminals** (`terminal/*`). The agent runs commands itself:
  `bash` keeps its OS jail (docs/sandbox.md), its own timeouts and its output
  handling, none of which a client terminal would honour. This is on
  purpose (decided 2026-12-28): commands never run in the editor's terminal.
