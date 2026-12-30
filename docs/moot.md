# Moot: team artifacts

A moot artifact is a thing one principal makes available to others: a
skill, a role, an agent spec, an MCP server, a handoff, a memory, a note.
This page is the format, and the first way to carry it, the **file/git
binding**: a `.boggart/team/` folder in a repository, moved between people by
git. Who may see an artifact is the access rule in [team](team.md#teams).

Code: `lua/moot.lua` (artifacts and the binding), `lua/access.lua` (teams and
the rule). Tests: `tests/moot.lua`, `tests/access.lua`.

## The artifact

One JSON object per version:

```json
{
  "v": 1,
  "kind": "skill",
  "id": "review_notes",
  "from": "human:ana",
  "to": null,
  "hlc": "001797915050000.000003",
  "site": "3f9a0c11d2e4",
  "prev": "001797915049000.000000-3f9a0c11d2e4",
  "merged": null,
  "deleted": null,
  "body": { "description": "how we review", "instructions": "...", "tools": ["read"] },
  "sig": null
}
```

| field | |
|---|---|
| `v` | format version, `1` |
| `kind` | `skill`, `role`, `agent`, `mcp`, `handoff`, `memory`, `note`, `project` (a team project, [projects](projects.md#sync-and-team-projects)), `domainpack` (a [domain-pack](#domain-packs)) or `review` (a `boggart review` result, [review](review.md)) |
| `id` | the artifact's name within its kind: letters, digits, `_ . -`, at most 128. Versions with the same kind and id are one artifact |
| `from` | the principal that wrote this version (`human:<name>`, `agent:<name>`; see [principals](team.md#principals)) |
| `to` | who it is addressed to: a principal, `"*"` for anyone, or absent when it is not addressed (a skill) |
| `hlc` | hybrid logical clock: wall milliseconds (15 digits) `.` a counter (6 digits). Sorts as a string |
| `site` | the writing store's site id, hex. Made once per store (kv `moot.site`) |
| `prev` | the version this one replaces, as `<hlc>-<site>`; absent for the first |
| `merged` | other versions this one also replaces: how a conflict is settled |
| `deleted` | `true` makes this version a tombstone, which has no body |
| `body` | the content, an object. Its shape is the kind's |
| `sig` | the author's signature over the rest, `p256:<public key hex>:<signature hex>` ([signatures](#signatures)); absent when unsigned |

### Signatures

A version is signed by its author (`from`) when the build has ECDSA (all but
Windows): P-256 over SHA-256 of `boggart-moot/1\n` and the version's JSON
without `sig`, keys sorted. The key is the principal's signing key, the same
one [signed skill packs](extensions.md) use, kept sealed in the credential
store; `sig` carries the public key and the signature.

At read, when a hub takes a push, and again before it hands a version out:

- a `sig` that does not verify (the version changed after signing) is
  refused, and the file is reported like any malformed one;
- a `sig` that verifies with a key other than the one recorded for its
  author (kv `signing_key:<principal>`) is refused: it claims an author it
  cannot prove;
- a good `sig` by a key nobody recorded is read, as `signed` rather than
  `trusted`;
- a version without `sig` is read as `unsigned`, so files from older writers
  still load. Setting kv `team.require_signed` to `1` refuses unsigned
  versions from any author whose key is recorded.

`boggart team artifacts` marks unsigned versions and keys not recorded;
`--json` has a `signed` field (`trusted`, `signed` or `unsigned`).

A version's **ref** is `<hlc>-<site>`. Refs order versions: by clock, then
by site, which settles a tie the same way on every machine.

The clock only moves forward. A site raises it past every `hlc` it reads, so
an edit made after pulling someone's version sorts after it even when the
two machines' clocks disagree.

### Bodies are data

A body is JSON and is read as data, never run. A `skill` body has
`description`, `instructions` (a string), `tools` (names the skill grants) and
`verify` (a tool name). A skill whose instructions are a function, which
provides tools with code, or whose verify is code cannot be shared this way
(a [domain-pack](#domain-packs) can carry tools):
`boggart team share` refuses it rather than dropping the parts that are code.

| kind | body | loaded by |
|---|---|---|
| `skill` | `description`, `instructions`, `tools`, `verify` | the skill loader, by name, after local skills |
| `role` | `members` (`kind:name` strings), `model`, `agent` | `boggart role`, `--role`, `/role`, after stored roles ([roles](roles.md#roles-from-the-team-binding)) |
| `agent` | `system`, `model`, `description`, `skills` | agent specs by name, after the built-in ones |
| `review` | the `boggart.review` artifact | read with `boggart team artifacts`; written by `boggart review --team` |
| `domainpack` | `manifest`, `sig` | nothing; installed by name with `boggart pack install domain:NAME` ([below](#domain-packs)) |
| `project` | see [projects](projects.md#sync-and-team-projects) | team projects |

Each is read through the same access rule: a loader only ever sees what the
acting principal may see.

### Domain-packs

A `domainpack` body is the one kind that carries tool bodies: a domain-pack's
manifest ([compounding](compounding.md#modeling-a-new-domain)) and its author's
signature over it. It is never loaded by being there. A person installs it:

```sh
boggart team share domainpack orders --team eng --project shop   # ana
boggart pack install domain:orders --project shop                # bo
boggart pack review domain:orders
boggart pack bless domain:orders [--reviewed TOKEN]
boggart pack uninstall domain:orders --project shop
```

Install refuses a pack that is unsigned, that changed after it was signed, that
is shared under another name than its own, or that claims an author whose
recorded key is a different one. The signature is the pack's own, beside the
version's: someone who moves or shares it on signs a new version, and the pack
is still its author's.

Installed, its actions and verifiers run at its author's trust tier, held to the
manifest's `capabilities` until blessed, exactly as a pack's tools are
([trust](extensions.md#trust-what-a-pack-may-do)). That stays with the pack
through a restart, `BOGGART_SKILL_TRUST=full`, and exporting and reinstalling
the same manifest: an export carries its author's signature (`sig`), and is
refused if it was edited since. Installing the manifest straight out of the team
folder, from any version still in it, superseded or deleted, is installing the
shared pack, with the same checks. A shared pack and a different one of the same name cannot be
installed in two projects at once, since skill names are global. A new version in
the folder changes nothing until it is installed, and starts unblessed.

## The file/git binding

The binding is `<repo>/.boggart/team/` (the project root; `BOGGART_TEAM_DIR`
points elsewhere). Every version is its own file:

```
.boggart/team/<scope>/<kind>/<id>/<hlc>-<site>.json
```

`<scope>` is a team name, or `_private`. A site only ever adds files and
never rewrites one, so two clones that both changed things add different
files and `git pull` merges them with nothing for git to call a conflict.
What the artifact is gets decided at read:

- **Teams come from folders.** A scope holds the artifact when its newest
  version there is not a tombstone. The scopes that hold it are its teams;
  `_private` gives none, so the artifact is its author's alone. Moving one
  (`boggart team move`) writes the new version in the target folder and a
  tombstone in each old one. A file whose kind, id, or `<hlc>-<site>` name
  disagrees with its contents or its folder is ignored and listed as an
  error: a file cannot claim a team it was not put in.
- **Heads, not overwrites.** The heads are the live versions that no other
  version names as `prev` or in `merged`. The newest head is the artifact.
  Any other head is listed as a **conflict**, not dropped: two people who
  edited the same skill at once both still have their edit in the history,
  and the next edit that names them in `merged` settles it.

A file over 1 MiB is ignored. Reads are cached for two seconds per root, so a
`git pull` between two turns shows up in the next turn.

## Commands

```sh
boggart team join eng                       # the local principal joins eng
boggart team share skill review_notes --team eng
boggart team share role reviewer --team eng     # a stored role's members, model and agent
boggart team share note runbook --team ops --file runbook.json
boggart team share memory "deploy steps" --team eng   # by title (docs/memory.md)
boggart team move skill review_notes --private
boggart team withdraw note runbook          # out of your teams; its versions stay in the history
boggart team artifacts [--json]             # what you may see, with conflicts and ignored files
boggart team list | mine | leave TEAM
```

`share` without `--team` writes to `_private`. That only decides who Boggart
shows the artifact to. The file itself is plain JSON in the repository, so
`git add .boggart/team` commits it and anyone who can read the repository can
read it. Leave `.boggart/team/_private/` out of the commit, or out of git, for
anything they should not see. A skill shared from the
binding loads by name like any other (`source` `team:<teams>` in the skill
list); a local skill of the same name comes first.

## Quickstart: two people, one repository

```sh
# ana, in her clone
boggart team join eng
boggart team share skill review_notes --team eng
git add .boggart/team/eng && git commit -m "team: review_notes" && git push

# bo, in his clone (bo is in eng too)
git pull
boggart team artifacts          # skill  review_notes  eng  human:ana
```

From then on bo's sessions load `review_notes` by name (the skill list shows
its source as `team:eng`).

Had both edited `review_notes` before pulling, both versions would survive
the merge: `boggart team artifacts` shows `conflicts: 1` until
`boggart team move` records one version as the merge of both.
`tests/moot.lua` runs this drill with two clones of one
bare repository, including the conflict, a move between folders, and roles
and agent specs.

## Not yet

- MCP servers are in the format but have no loader from the
  binding. An MCP server body would be a command to run, so it waits for
  signed artifacts. Handoffs do load: a handoff created with a team is
  written here and read back into each machine's handoff table
  ([between machines](team.md#between-machines)).
- A shared `skill` still cannot carry tool bodies; export it as a signed pack
  ([packs](extensions.md)) or put it in a domain-pack.
- A serve can be a hub for these artifacts over HTTP: push and pull by
  watermark, with the same files and the same rule
  ([the hub](team.md#the-hub)).
