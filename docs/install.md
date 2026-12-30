# Installing, updating and removing boggart

`boggart update` installs a release from a feed, checks it, and switches to it
in one atomic step; `--rollback` switches back; `boggart uninstall` removes the
install and keeps your data. The code is `lua/update.lua`; the end-to-end test
is `tests/update_e2e.lua`. macOS and Linux only: on Windows, unpack the
release's zip.

## Layout

```
<prefix>/releases/<version>/bin/boggart[-studio]   one directory per release, never edited in place
<prefix>/current -> releases/<version>              the release that runs
<prefix>/update.json                                feed, channel, signer settings (optional)
<prefix>/allowed_signers                            release keys, ssh-keygen format (optional)
<prefix>/state.json                                 every switch, newest last
<bin-dir>/boggart -> <prefix>/current/bin/boggart   what PATH finds
```

`<prefix>` defaults to `~/.local/opt/boggart` (`--prefix`, `BOGGART_PREFIX`);
`<bin-dir>` to `~/.local/bin` (`--bin-dir`, `BOGGART_BIN_DIR`). Your data —
sessions, keys, overlays, the store — stays in `BOGGART_HOME` (`~/.boggart`)
and belongs to no release.

`current` moves with `rename(2)`, so it always names a complete release. A
boggart that is already running keeps the binary it started from and finishes
on it; the next launch gets the new one. Three releases are kept (the current
one and the one a rollback would return to always among them); older ones go
to the trash.

## Commands

```sh
boggart update --check [--json]      # is there a newer release on the channel?
boggart update                       # install it and switch (first install too)
boggart update --list                # installed releases, * marks current
boggart update --rollback            # back to the release before this one
boggart update --rollback --restore-snapshot
boggart uninstall                    # PATH links and releases to the trash; BOGGART_HOME kept
boggart uninstall --purge --yes      # BOGGART_HOME to the trash as well
```

`boggart update --help` lists every option. Exit codes: 0 done, 1 refused or
failed (nothing changed), 2 a usage error.

## What an update does, in order

1. Reads the feed and picks the newest release on the channel for this
   platform (`macos-arm64`, `linux-x86_64`, ...; a `-static` artifact serves a
   Linux machine with no other match). It refuses an older release unless
   `--force`.
2. Downloads the artifact and checks its SHA-256 against the feed.
3. Checks the signature with `ssh-keygen -Y verify`, namespace
   `boggart-release`, against `allowed_signers`. With no signers configured the
   install is refused unless `--no-signature` says the checksum is enough.
4. Unpacks into `<prefix>/.staging/` and shapes it as a release (`bin/`).
5. Preflight: the new binary's `--version --json` must name the version the
   feed promised, and the new binary must open a *copy* of your store.
6. If the new release's store schema is newer than your store's, snapshots the
   store to `BOGGART_HOME/backups/boggart.db.<old-version>.<time>` first. A
   release whose schema is older than the store is refused.
7. Moves the release into `releases/`, switches `current`, makes the PATH links
   if they are not there, and records the switch in `state.json`.

A failure at any step leaves `current` where it was.

## Rollback and the store

`--rollback` switches to the release `current` was switched from. If that
release cannot read the store as it is now (the newer release migrated it), the
rollback stops and names the snapshot taken at the upgrade.
`--restore-snapshot` restores it; the store it replaces is moved to
`BOGGART_HOME/backups/boggart.db.<version>.rolled-back.<time>`, so what was
written since the upgrade is kept, not lost.

## Store snapshots without `update`

A binary started some other way (a hand-unpacked release, a source build)
also migrates an older store in place on its first start. Before it writes
anything, `store.open()` copies the store to
`<store dir>/snapshots/boggart.db.v<old schema>.<UTC time>.<build>` (0600; the
newest five are kept). If the copy fails, the store is not opened and nothing
is changed. A new store or one already at the current schema is not copied.

```sh
boggart store snapshots [--json]     # the copies, newest first, with their schema
boggart store restore <snapshot>     # a name from that list, or a path
```

`restore` checks the snapshot is a sound database, refuses while another
process has the store open (quit boggart, `boggart serve` and the studio
first), and moves the store it replaces to
`snapshots/boggart.db.replaced.<time>`. Exit codes: 0 done, 1 refused or
failed, 2 a usage error.

## The feed

A JSON file, served over HTTPS or read from `file://` or a path:

```json
{
  "format": 1,
  "channels": {
    "stable": [
      {
        "version": "0.3.0+1a2b3c4",
        "schema_version": 2,
        "notes": "what changed",
        "artifacts": [
          { "platform": "macos-arm64",
            "url": "boggart-v0.3.0-macos-arm64.tar.gz",
            "sha256": "<64 hex>",
            "sig": "boggart-v0.3.0-macos-arm64.tar.gz.sig" }
        ]
      }
    ],
    "edge": []
  }
}
```

Releases are listed newest first. URLs may be relative to the feed's own. An
artifact is a `.tar.gz` holding one directory with `boggart` (and
`boggart-studio`) at its root or under `bin/` — the shape `release.yml`
produces.

Configure it once in `<prefix>/update.json`:

```json
{ "feed": "https://example.org/boggart/feed.json", "channel": "stable",
  "token_env": "MY_FEED_TOKEN" }
```

or per run with `--feed`/`--channel` (`BOGGART_UPDATE_FEED`,
`BOGGART_UPDATE_CHANNEL`). A private feed's token is read from the variable
`token_env` names (default `BOGGART_UPDATE_TOKEN`) and sent as a bearer header
from a private temporary file, never on a command line.

## Checking for updates at launch

Off unless you turn it on. In `<prefix>/update.json`:

```json
{ "feed": "https://example.org/boggart/feed.json", "check": "daily" }
```

`"daily"` or `"launch"`; `"never"` (the default) makes no network call. When a
check is due, an interactive `boggart` start runs `boggart update --check
--json` in the background into `<prefix>/last-check.json` and carries on; the
next start prints `boggart X is available (you have Y): boggart update` when
there is something newer. Nothing installs itself. Only an install made by
`boggart update` checks: a build from a checkout has no release to move.

## Packaging a release

`release.yml` builds the archives; its publish job then runs
`tools/release_pack.lua` over them:

```sh
DIST=dist TAG=v0.3.0 REPO=owner/boggart [CHANNEL=stable] [BASE_URL=...] \
  [PREVIOUS_FEED=old/feed.json] [SIGNING_KEY=/path/to/key] \
  boggart --eval tools/release_pack.lua
```

which writes, beside the archives:

- `SHA256SUMS` — `sha256sum -c` / `shasum -a 256 -c` format.
- `feed.json` — this release first on the channel, with each archive's
  checksum, its `.sig` when there is one, and the version its binary reported
  (`<archive>.version.json`, written by `release.yml`). `PREVIOUS_FEED` keeps
  the releases of an earlier feed after it.
- `boggart.rb` — a Homebrew cask for the macOS archives: it installs
  `Boggart Studio.app` and links `boggart` and `boggart-studio`. Brew owns a
  copy it installed (`auto_updates false`); `boggart update` manages only its
  own prefix.

An archive whose binary reports a dirty build (`"dirty": true` or a
`-dirty` version suffix in its `<archive>.version.json`) is refused and no
feed is written: no tag could rebuild it. `ALLOW_DIRTY=1` packs it anyway,
for a local trial only.

The macOS archives carry `Boggart Studio.app`, made by `tools/make_app.sh`:
the self-contained studio in `Contents/MacOS`, an `Info.plist` with the
microphone and system-audio usage strings and the `bmux://` link scheme
([bmux-ctui](bmux-ctui.md)), and the icon. It is signed with a fixed identifier
(`dev.boggart.studio`), ad hoc unless `CODESIGN_IDENTITY` names an identity in
the building machine's keychain. Notarization and the signing key are not in
this repository or its CI: whoever holds them signs (`SIGNING_KEY`,
`CODESIGN_IDENTITY`) and serves the feed.

With no `BASE_URL`, the feed's URLs are relative, so a feed attached to a
GitHub release resolves its archives from the same release:
`--feed https://github.com/<owner>/<repo>/releases/latest/download/feed.json`.

## Signing a release

Any ssh key works; the private half never goes near the repository:

```sh
ssh-keygen -Y sign -f release_key -n boggart-release boggart-v0.3.0-macos-arm64.tar.gz
# -> boggart-v0.3.0-macos-arm64.tar.gz.sig
```

and users trust it with one line in `<prefix>/allowed_signers`:

```
release@example.org ssh-ed25519 AAAA...
```
