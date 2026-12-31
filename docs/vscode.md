# VS Code extension

`editors/vscode` is a VS Code extension that is an ACP client of
`boggart acp` ([acp.md](acp.md)). It starts Boggart as a child process in
the first workspace folder, shows the session's chat in a sidebar view (or an
editor panel), opens every
proposed change in a diff editor, and asks you to approve gated calls from a
pick list (BTEAM-82).

## Install from the source tree

```
cd editors/vscode
npx @vscode/vsce package        # makes boggart-0.1.0.vsix
code --install-extension boggart-0.1.0.vsix
```

Or open `editors/vscode` in VS Code and press F5 to run it in an Extension
Development Host. The extension has no dependencies and no build step.

Settings:

| setting | default | |
|---|---|---|
| `boggart.path` | `boggart` | the executable |
| `boggart.args` | `[]` | extra arguments after `acp`, such as `["--model", "<id>"]` |
| `boggart.showDiffBeforeApproval` | `true` | open a write's or edit's diff while asking |

The agent needs what any `boggart` run needs: a model key and its
`BOGGART_HOME`.

## Commands

| command | |
|---|---|
| Boggart: Open Chat | the chat in the Boggart sidebar view, and a session in the workspace folder |
| Boggart: Open Chat in Editor | the same chat in an editor panel beside the code |
| Boggart: Open Session... | pick one of the folder's sessions (`session/list`) and load it; its transcript is replayed into the chat |
| Boggart: Send Prompt | a prompt from an input box |
| Boggart: Ask About Selection | a prompt with the selection (or the file) attached as a resource |
| Boggart: Cancel Turn | `session/cancel` |
| Boggart: New Session | a fresh session (a new thread) in the same agent |
| Boggart: Show Last Change | the newest diff the session proposed |
| Boggart: Stop Agent | ends the `boggart acp` process |

## How it maps

- **Sessions are threads.** Each session is a Boggart thread working in the
  workspace folder. It shows up in `boggart thread list` and in bmux, as
  every ACP session does.
- **Chat.** `session/update` notifications are folded into the panel:
  message chunks, thoughts, and tool calls with their status.
- **Diffs.** A write or edit carries its change as an ACP `diff`. The
  extension shows it in VS Code's diff editor, before the approval when the
  call is gated. From the chat, a `diff` link reopens it.
- **Approvals.** `session/request_permission` becomes a pick list with
  Boggart's options (allow once, always allow, reject, always reject). If
  you dismiss the list, the answer is `cancelled`, which Boggart treats as
  a deny. Nothing is ever approved by default.
- **Unsaved buffers.** The extension advertises `fs.readTextFile`, so a
  `read` sees an open editor's unsaved text.

## Tests

`editors/vscode/test/run.js` (ctest `vscode_extension`, which needs node)
runs the extension against a stand-in `vscode` module and the real
`boggart acp`. It checks the chat, the diff shown before an approval, that
Allow writes the file, that dismissing the ask writes nothing, that the chat
opens in the sidebar view and an editor panel, and that Open Session lists
and loads an earlier session with its transcript.

## Not yet

A JetBrains plugin; those IDEs [run `boggart acp` themselves](acp.md). Attaching to a running `boggart serve` instead of
starting a child process: sessions are threads in the shared store, so Open
Session lists and loads threads any client made in the folder, but a turn
running in another process is not joined live.
