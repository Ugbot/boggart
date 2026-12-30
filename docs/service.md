# `boggart service`: serve as a user service

`boggart service install` runs `boggart serve` in the background as the
logged-in user: a launchd user agent on macOS
(`~/Library/LaunchAgents/boggart.serve.plist`), a systemd user unit on Linux
(`~/.config/systemd/user/boggart-serve.service`). It is for standalone,
open-core use; a machine run by a control plane starts serve its own way.
(BMUX-218, lua/service.lua.)

```
boggart service install   [--port 7733] [--host 127.0.0.1] [--home DIR] [--name NAME]
                          [--bin PATH] [--dry-run] [--no-load] [--platform macos|linux]
boggart service status    [--name NAME] [--json]
boggart service uninstall [--name NAME] [--purge-token] [--dry-run]
```

- The unit runs `boggart serve --host H --port P` with a fixed home
  (`BOGGART_HOME`, default the current one) and a fixed token kept in
  `<home>/serve/service.token` (0600, directory 0700), passed as
  `BOGGART_SERVE_TOKEN_FILE`, and with `BOGGART_SERVE_RESUME_ON_START=1`, so
  a restart continues the threads its drain cut off. The token is created once and never written into
  the unit, a command line or the output. While it runs, the serve also writes
  the usual `<home>/serve/<port>.token`, so `boggart thread` with the same
  `BOGGART_HOME` finds it; from elsewhere use
  `--url http://127.0.0.1:7733 --token "$(cat <home>/serve/service.token)"`.
- A serve whose `BOGGART_SERVE_TOKEN_FILE` is unreadable or empty does not
  start (it does not fall back to a random token), and its banner names the
  file instead of printing the token.
- The unit keeps the `PATH` of the shell that installed it (serve runs git and
  gh), less any relative, empty or repeated entry; install again after changing
  it. It restarts serve when it fails, logs to `<home>/logs/serve.log` (launchd)
  or the journal (systemd: `journalctl --user -u boggart-serve.service`), and
  gives a stop 40 s, the serve's SIGTERM drain.
  Model keys are not put in the unit: serve reads them as it always does.
- Installing again replaces the unit and restarts serve, so a new port or home
  holds at once. If the service manager does not start it, `install` says why
  and exits 1.
- Paths may hold spaces, `$` and `%`. systemd runs no program whose own path
  has a quote or a backslash, so `install` refuses such a `--bin` on Linux.
- `--dry-run` prints the unit and what would be done, and changes nothing
  (it does not create a store in `BOGGART_HOME` either).
  `--no-load` writes the files without starting the service. `--name NAME`
  installs a second service (`boggart.serve.NAME`, its own token file), for
  example for a second home.
- `status` says whether the unit is installed, whether launchd/systemd has it
  loaded (`launchctl print`, `systemctl --user is-active`), and whether a serve
  answers `GET /health` on its port with its token.
- `uninstall` stops it (`launchctl bootout`, `systemctl --user disable --now`)
  and removes the unit. The token file stays unless `--purge-token`.

`BOGGART_LAUNCHCTL` and `BOGGART_SYSTEMCTL` name other binaries for the
service managers; the tests (tests/service_cli.lua) use stand-ins and a
scratch `HOME`, and never load a real unit. `scripts/qualify/service.sh` does, by
hand, in a container whose first process is systemd
([qualification](research/qualification/README.md#a-real-systemd-unit)).
