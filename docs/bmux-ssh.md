# SSH workspaces: `boggart ssh HOST`

`boggart ssh HOST` attaches the Bmux workspace of a `boggart serve` running on
another machine. It is the manual route (start a socket serve on the host,
forward its socket with `ssh -L`, run `boggart bmux --socket`) done in one
command, with the cleanup a person forgets.

```
boggart ssh HOST [--session NAME] [--print-only] [--check]
                 [--remote-bin PATH] [--ssh PROGRAM]
```

## What it runs

`--print-only` prints these and runs nothing:

1. **Ensure.** `ssh HOST /bin/sh -c '<script>' boggart-ssh NAME [BIN]`. The
   script finds the remote binary (`--remote-bin`, then `PATH`, then
   `~/.local/opt/boggart/current/bin/boggart`, then `~/.local/bin/boggart`; a
   non-interactive ssh shell often has a short `PATH`), makes `~/boggart-run` (0700) and asks
   `boggart ctl --socket ~/boggart-run/NAME.sock health`. Only when nothing
   answers does it start
   `nohup boggart serve --socket ~/boggart-run/NAME.sock --bmux-session NAME`
   (output in `~/boggart-run/NAME.log`) and wait up to 30 s for it. It prints
   `socket=<absolute path>`, which step 2 needs because ssh does not expand
   `~` in a forwarded path.
2. **Forward.** `ssh -N -o ExitOnForwardFailure=yes -o StreamLocalBindUnlink=yes
   -L LOCAL:REMOTE HOST`, where LOCAL is
   `$BOGGART_HOME/remote/<host>-<name>.sock`. `boggart ssh` waits until
   `ctl health` answers through it.
3. **Attach.** `boggart bmux --socket LOCAL`. With `--check` it runs
   `boggart ctl --socket LOCAL health` instead and exits with its status, which
   is a quick way to test the route.

When the attach exits, the forward is stopped and LOCAL is removed.

## Rules

- **A running serve is never restarted.** It holds the session's terminals
  and agents. A second `boggart ssh` to the same host and session reuses it.
- **The local directory is 0700.** A socket serve has no token: whoever can
  open the socket controls the workspace. `boggart ssh` makes
  `$BOGGART_HOME/remote/` and resets it to 0700 on every run, and
  `boggart ctl` refuses a socket that other users can open.
- **One forward per host and session.** If LOCAL already answers, another
  `boggart ssh` owns it, and `boggart ssh` says so instead of taking the path
  from under it. Attach that one with `boggart bmux --socket LOCAL`.
- ssh runs with the terminal's stdin and stderr, so password and host-key
  prompts work. The ensure step and the forward are two ssh connections; with
  password logins, a `ControlMaster` entry in `~/.ssh/config` makes the second
  one reuse the first.

`BOGGART_SSH` (or `--ssh`) names another ssh client. The test suite uses it to
run the whole route against `tests/fixtures/fake_ssh.py`, which treats this
machine with another `HOME` as the host (`ctest -R ssh_route`).

By hand, on 2026-12-30, from one Mac to another over real ssh: with boggart in
`~/.local/bin` there and no `--remote-bin`, the serve was started, the client
attached, Fleet listed the two agents running on the host, and after a detach
the serve and its agents were still there for the second attach.

## Not done yet

- Image drag-and-drop upload to the remote workspace.
- Attaching a remote tmux or zellij session.
- A plain-ssh fallback for a host with no boggart installed.
