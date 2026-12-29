# The data directory

One directory holds everything: the SQLite store (`boggart.db`), the credential
file (`auth`, 0600), your overlay Lua (`lua/`) and the REPL history. It is
chosen once, in C (`src/bogpaths.h`, `sys.paths()`), by this order:

1. **`$BOGGART_HOME`**, verbatim. It moves the store, the credentials and the
   overlay together, for a second install, a test or a shared home.
2. **An existing `~/.boggart`**, if you already have one. Boggart never
   relocates a directory you are already using.
3. Otherwise the platform location, for a new install:
   - **Linux** `$XDG_DATA_HOME/boggart`, defaulting to `~/.local/share/boggart`
   - **Windows** `%LOCALAPPDATA%\boggart` (not `%APPDATA%`: a multi-megabyte
     store with a WAL sidecar should not roam)
   - **macOS** `~/.boggart`, deliberately not `~/Library/Application Support`:
     this directory is the agent's own editable source and a credential file,
     i.e. things people grep, diff and back up, and a Finder-hidden path with a
     space in it is hostile to all three.

The database alone can be put elsewhere with **`$BOGGART_STORE`** (a full
path to the `.db` file), or by an embedder setting `bog.store_path` before boot;
credentials and overlay stay in the directory above. Hosts with no lasting disk
of their own can also snapshot the store with `conn:serialize()` and load it
back with `db.deserialize(bytes)`, and can put their own file backend behind
the file tools with `require("toolfs").use(backend)`: read, write, edit,
multi_edit, apply_patch and list, generated tools' `sys.read`/`sys.write`/
`sys.glob` and friends, and the grep that code_search and symbol_search fall
back to (lua/toolfs.lua lists what a backend provides).

Directories, database and schema are created on demand, on every start. Missing pieces are the normal state of a new machine, not an error.
A database that fails `PRAGMA integrity_check` is moved aside to a timestamped
`boggart.db.corrupt-<stamp>` and recreated, loudly: sessions and memories in it
are gone, and boggart says so rather than pretending it recovered them. Nothing
is ever deleted. A store written by a *newer* boggart is refused, untouched,
with an explanation.

The API keys and named secrets in `auth` are sealed with AES-256-GCM, each bound
to its record name, so a copy of the file carries no usable key. The master key
is kept apart from it: in `auth.key` beside it (0600; `$BOGGART_AUTH_KEYFILE`
moves it), or on macOS in the login Keychain if you ask for that with
`auth.migrate("encrypted", "keychain")` or `BOGGART_AUTH_KEYSTORE=keychain`
when the store is first sealed. It is not the macOS default because a locally
built binary is re-signed on every build, and the Keychain would prompt each
time. A file written by an older boggart is sealed on the first start that
sees it; `auth.migrate("plaintext")` reverses that and keeps it that way. If
the master key is lost, or a sealed value has been edited or moved to another
record, the store **locks**: no stored key is used, writes are refused, and
`boggart doctor` says why. Put the key back to unlock it, or `/auth clear` to
start over. This protects copies of the file, not a running session: an agent
with a shell can read the key file as easily as the store.

`boggart doctor` reports all of it: which directory and why, whether it is
writable, database size/integrity/schema, whether a credential is set **and
where it came from** (`ANTHROPIC_API_KEY` in the environment silently beats the
stored file), the endpoint, MCP servers configured versus actually connecting,
overlay files shadowing built-in modules, and free disk. It exits non-zero when
something is genuinely broken, so `boggart doctor >/dev/null || ...` works in a
script. `/doctor` prints the same report inside the REPL.
