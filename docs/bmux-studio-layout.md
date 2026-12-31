# Join a server layout in Studio

Studio's Bmux mode can join the server's workspace/surface hierarchy, receive
live layout updates and send pane controls through the same server commands.
Terminal views and attachments retain their identities through rearrangement,
surface selection and Studio mode changes. This uses the existing private Unix
socket transport on POSIX hosts.

## Start and join

Entering **BMUX** starts or reconnects to the persistent Bmux session for the
current project. Studio derives a private socket and saved-session name from
the canonical project path, starts the matching `boggart serve` process only
when that endpoint is absent, and joins after verifying the session identity.
The server stays alive when Studio closes, so reopening the project restores
the same layout, PTYs and running agents. Use **+ New terminal** or **+ New
agent** to create the first workspace in a new project session.

Set `require('core.config').bmux_server = false` to use the legacy local-only
workspace. A `bmux_server` table keeps an explicit configured server as the
automatic target; it is not replaced by the project-managed server.

To join another server manually, start it with an owned private socket
directory, for example:

```sh
session_dir=$(mktemp -d /tmp/bmux.XXXXXX)
printf '%s\n' "$session_dir/control.sock"
./boggart serve --socket "$session_dir/control.sock"
```

In Studio, select **BMUX → Join layout** and enter that socket path. The Bmux
menu also exposes Join server layout. The toolbar shows the selected server
workspace, surface and connection state. A project-server connection failure
offers **Retry project server** and leaves local Bmux available.

- **Workspaces** creates/selects server workspaces; **Surfaces** creates/selects
  a surface within the workspace. These selections are shared server state.
- **+ New terminal**, **Split right** and **Split down** create server-owned
  shells and add their views. On an empty server, New terminal first creates a
  workspace. **+ Browser** adds a [browser pane](browser.md#in-studio). Joined terminals initially observe read-only; use **Take control**
  in a terminal header to acquire input/resize rights.
- Tabs, close buttons, directional/cycle focus, zoom, balance and divider
  dragging send layout commands. Closing a named background tab is one command
  and preserves the foreground selection. Drag deltas coalesce while a command
  is in flight; failed/conflicting commands discard queued intent.
- **Refresh / reconnect** recovers layout observation. Existing terminal
  attachments and input leases remain independent of the layout stream.
- **Disconnect layout** restores the local Bmux tree, terminal objects and
  focused content that were present before joining.

Local terminal Close ends its owned process. Joined layout Close removes a view;
the server terminal remains available under **Attach**. Disconnecting Studio
also leaves server processes alive. Ending a shell from inside its terminal is
still a normal process action after taking control.
If placement of a newly created shell cannot be confirmed, Studio reports its
server terminal ID. Reconnect and inspect the layout/Attach list; creation is
not replayed automatically.

The **+ New agent** chooser launches server-owned Boggart, Codex, Claude or custom
TUIs. Their published terminal references attach in the joined layout. Common
Fleet actions focus the pane and route supported controls to the server. See
[server agents in Studio](bmux-studio-agents.md).

The **+ Local agent** chooser retains the existing native agent launcher and
Fleet registration. Selecting a profile returns to the preserved local Bmux
layout and launches there; cancelling the chooser leaves the joined layout in
place. Agent references without a published terminal show an unavailable-view
notice. Capabilities come from the Fleet publication, not layout references.

## Ownership and presentation

`core.bmuxlayout` owns the joined client, staged projection, retained local tree
and view pool. `core.bmuxlayoutnodes` derives a replica class from RootView's
presentation/shared geometry and sends edits to the server. Local nodes keep
their original class. Snapshot node IDs are host-namespaced; numeric `remote_id`
values address server commands. The client changes the displayed tree only
after validated server publication.

Mode switching preserves the replica class and full zoom tree in the Bmux
stash. Updates to an inactive Bmux layout do not replace EDIT/AGENT/FLEET content.
Open dialogs retain focus; deferred joins/updates resume on an existing UI frame
without a polling timer. Hidden local/mode/zoom trees keep document references
in unsaved-change tracking. Failed projection keeps the previous display and
can be retried with Refresh.

See [native client](bmux-layout-client.md), [host protocol](bmux-layout-host.md)
and [verification](benchmarks/2026-10-16-studio-layout-verification.md).
The [native cTUI](bmux-ctui.md) consumes the same hierarchy and attachment policy;
cross-client focus/zoom/swap is covered by the actual SDL/PTY integration test.
Both front ends resolve agent references through their published native
terminals. [SQLite restart restore](bmux-journal.md) and the
[Sessions toolbar/menu](bmux-session-transfer.md) now provide persistence status,
new-file export, inactive named imports and saved-data inspection. Disconnect
closes pending session actions and preserves server PTYs. Sessions also offers
[explicit recovery](bmux-recovery.md), with preserved originals and unchanged
live process identities. Actual SDL/native import, recovery and restart checks
complete BMUX-33/97.
