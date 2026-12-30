# Scoped memory and evidence indexing

The existing `memory.list`, `index_text`, `remember`, `recall`, `forget`, and
`promote` APIs retain their SQLite project/global behavior. They do not upload
stored notes or private histories. The scoped index is a separate, explicit
host-installed port over the same local database; local rows remain authoritative.

## Recall scoring

`recall` ranks what full-text search finds by a composite score
(`lua/recall.lua`; tests: `tests/recall_scoring.lua`):

    score = 0.5 * relevance + 0.3 * recency + 0.2 * importance

- **relevance**: the FTS5 bm25 rank against the best match of the same recall
  (0..1); every row scores 1 when there is no query.
- **recency**: `0.5 ^ (age / half_life)`, age from the later of the last write
  and the last recall that showed the memory.
- **importance**: what `remember` was told (0..1, default 0.5).

Each memory has a tier, which sets its half-life:

| tier | half-life | for |
|---|---|---|
| working | 1 day | the task at hand |
| episodic | 7 days | what happened |
| semantic | 90 days | durable facts; the default, and every memory written before tiers |
| procedural | 365 days | how things are done |

A recall that shows a memory in full counts a hit (a skill's own probe passes
`peek` and counts none). Three hits in working move a memory to episodic,
three in episodic to semantic. The own-project-first rule still holds:
scores order rows within the project, within crews and within global, never
global above the project's own.

### Consolidation

Working and episodic memories whose recency has fallen under 0.01 (about 6.6
half-lives) are forgotten unless their importance is 0.8 or more. Semantic and
procedural memories never are. This runs on each `remember`, and on a timer in
`boggart serve`: ten minutes after it starts, then hourly.

The serve first has the utility model condense a project's expired working
memories into one episodic memory, "Working notes to DATE", and deletes them in
the same transaction (`lua/consolidate.lua`). A run makes at most three calls,
each of at most 20 memories from one project or crew, never a mix. If one of
the notes was edited, recalled or forgotten while the model wrote, that summary
is dropped and the notes wait for the next run.

A `remember` leaves expired working memories a week longer when a utility model
is set, so a serve can get to them. Past that, whether the model failed or no
serve ran, they are forgotten without a summary. With no utility model (the
`utility` role bound to `none`) they are forgotten at once and nothing is sent.
Test: `tests/memory_consolidate.lua`.

## Scopes

`remember` files a memory in one of three scopes, and `recall` can be asked for
one of them:

| scope | who recalls it |
|---|---|
| project | work in this project; the default, and every project memory written before scopes |
| crew | the members of `team`, in any project ([teams](team.md#teams)) |
| org | everyone who uses this store, in any project; the same as global |

Only a member can write, recall or forget a crew memory; a principal in one
team need not name it. A crew has its own titles, so its memory never
overwrites a project's. Results come in the order project, crew, org. Scope is
read from where a memory is filed (a crew's under the project `crew:<team>`),
so no old row changes. A crew memory stays in this store until it is shared.
Test: `tests/recall_scoring.lua` (section 9).

### Shared memories

A memory reaches a team's other machines when someone shares it:

```sh
boggart team share memory "deploy steps" --team eng     # this project's, else the crew's, else global
boggart team withdraw memory "deploy steps"             # from every team of yours that has it
```

`share` writes it as a [team artifact](moot.md) (kind `memory`, the id made
from the title, so everyone who shares one title edits one memory). It travels
as the others do, in a git commit or by `boggart team sync`. On the next recall
or prompt, each machine copies what the current repository's team folder holds
into its store, where only the team's members recall it, headed
`(crew eng, from human:ana)`.

- A new version replaces the copy and names its author; a withdrawn one goes.
  Your own memory of the same title is a separate row: neither overwrites the
  other, and an identical one is shown once.
- The copies belong to the team folder. `forget` and consolidation leave them
  alone, and work in another repository does not recall them.
- Limits: a title is one line of at most 200 bytes, a body at most 64 KiB,
  control bytes are dropped. A machine keeps the newest 500 per team, and the
  prompt's index lists 40 of them with a count of the rest.

Test: `tests/team_memory.lua`, over git and over a hub.

**The vector arm.** Full text finds a memory only by the words it shares
with the query. An extension can register a vector arm,
`require("recall").set_arm(function(query, project, limit) ... end, name)`,
answering `{ {id, similarity}, ... }` by meaning. Its hits join the full-text
candidates, fetched by id within the same project scope, and a row's
relevance becomes the larger of its bm25 relevance and its similarity. An arm
that errors or answers nothing leaves recall as full text alone. Test:
`tests/recall_scoring.lua` (section 8).

### Finding by meaning

Boggart registers an arm of its own, and gives tool search the same help, when
`<BOGGART_HOME>/config.json` names where vectors come from
(`lua/embedsource.lua`):

```json
{ "embeddings": {
    "url": "http://127.0.0.1:8080/v1",
    "model": "bge-small-en-v1.5",
    "gguf": "/models/bge-small-en-v1.5-f16.gguf"
} }
```

- `url` is an embedding server you run on this machine that answers
  `POST <url>/embeddings` in the OpenAI shape (llama.cpp's server, LM Studio,
  vLLM). An address that is not this machine's is not used, since what is
  embedded is your memories. No key is sent.
- `gguf` is an embedding model file, used while the server does not answer, or
  by itself. llama.cpp's `llama-embedding` program must be installed; it runs
  once for each batch and ends. `command` names another path to it.
- With neither, or while neither works, both searches are by words, as before.

Boggart downloads nothing and starts no server. `BOGGART_EMBED_URL`, `_MODEL`,
`_GGUF` and `_COMMAND` win over the file.

`boggart serve` fills the index in the background: every 15 seconds, at most 8
batches of 16 texts, until each memory and tool has a vector. The vectors are
in the store, so after a restart it goes on from where it was. Until a text has
one, it is found by its words. Each text is known by its hash, so a memory you
change or forget stops answering with the old one at once, and each source has
its own vectors. If you put another model behind the same `url`, change `model`
too, or the old vectors stay in use. A text is embedded up to 1,200 bytes, and
a recall compares the 2,000 newest memories.

A server that stops answering is asked again after a minute. A search waits at
most two seconds for an answer from the server, or 15 for the program, which
loads the model each time. The
`embeddings:indexed` event says what a step did. Test: `tests/embedsource.lua`,
with a stand-in server and a stand-in for the program.

LLM Station's `semantic_search` indexes a workspace's code, not memory rows, so
it is not a source here.

## Host integration

```lua
local memory = require('memory')
local port = memory.open {
  db = bog.db,
  scope = project_scope,                    -- host-derived ownership
  authorize = function(scope, operation)    -- current local source authority
    return host_source_policy(scope, operation)
  end,
  context = invocation_context,             -- existing invoke/policy/quota gates
  export = true,                           -- omit for entirely local operation
  base_url = 'http://127.0.0.1:8080',         -- explicit, trusted deployment
  confirm_stopped = host_proves_owner_stopped,
}
memory.install(port)
port:put {
  source_id = 'character:ada', source_ref = 'novel:chapter:3',
  source_span = {start=12, finish=45}, text = 'Ada meets Bo.',
  kind = 'character', relation = 'knows', target = 'Bo',
  code_version = 'sha256:...', step = 'scene', context_ref = 'cast@4',
  ast_features = {calls={'scene'}},
  source_refs = {'novel:chapter:3', 'process:scene@2'},
}
local hits = memory.search('Ada', {
  scope=project_scope, filters={kind='character', relation='knows'}, limit=10,
})
local checkpoint = memory.sync()
```

`open`, `install`, adapter construction, and recovery are privileged host APIs.
Do not expose these modules, the database, authority callbacks, or a capability
registry to generated Lua. Inject only the narrow port functions it needs.
A caller-supplied scope can only match the bound host scope; it grants no access.
An inherited invocation scope must also match, even for entirely local lookup.
The required `authorize(scope,operation)` checks current source authority for
`read`, `write`, `sync`, and `recover`; it must incorporate applicable current
local restrictions. It is additional admission, not a replacement for invoke.
Remote calls always pass through versioned capabilities and invoke's current
policy, approvals, quotas and evidence gates. Denied remote permission can leave
an independently authorized local lookup available. Denied local source access
never becomes fallback access.

Construct one adapter per endpoint/store/scope per host process; duplicate
capability registration is rejected. Separate stores get random persistent
namespaces. A complete SHA-256 namespace/scope identity encoded as base64url gives
a 46-byte index name, within Gestalt's actual 48-byte limit. This partitions
candidate retrieval before ranking. It is not server tenant authorization:
only deploy to an endpoint whose administrators/credentials are authorized for
all explicitly exported data. No public-service or cross-tenant security claim
is made.

## Local source contract

`put(document)` returns a monotonically increasing local revision. Repeating
identical canonical content does not create a revision. `source_id`, `source_ref`
and `text` are required; `source_span`, code versions, AST features, steps,
context references and relationship metadata remain attached to returned hits.
`run_id`, if present, must already belong to the bound retention scope. Unknown
observations must remain explicit in supplied metadata; indexing does not infer
unobserved branches, missing evidence, or promotion qualification.

Evidence redaction runs before local persistence or transmission. Sensitive
identity fields are rejected, not silently relabelled. Text is bounded to 64KiB,
serialized documents to 128KiB, metadata nesting to 16, additional source
references to 64. Persisting a row does not export it until `sync` is called with
export enabled. There is no automatic history importer.

`remove(source_id)` writes an idempotent local deletion tombstone.
`remove_source(source_ref)` invalidates every indexed document whose primary or
additional source reference names that source, and prevents re-importing it.
A host must call this when a source is removed independently of scope retention.
Scope deletion/import tombstones clear indexed payloads transactionally via
SQLite triggers, deny later admission, and preserve dirty deletion work.
These are logical deletion guarantees; physical disk erasure is not claimed.

## Retrieval and coverage

`search(query,{scope,filters,limit})` returns
`{hits,provenance,backend,coverage}`. Hits are hydrated from current local rows,
with source IDs/references/spans, scope and revision; remote text is never trusted.
The adapter rejects foreign-index/scope replies before they reach invocation
evidence and passes only validated identity/revision/score metadata upward.
Stale revisions and tombstones are rejected again against authoritative rows.
Data-bearing remote invocation evidence belongs to the source retention scope.

Supported filters are exact scalar `kind`, `code_version`, `step`, `dependency`,
`context_ref`, `relation`, `target`, and `source_ref`. Relationship lookup is
one-hop metadata filtering; it is useful for steps/dependencies/character links,
not an arbitrary graph language. Gestalt's actual ES compatibility implementation
supports named-index BM25 and boolean term predicates. BM25 analyzes the whole
JSON document, not just the `text` field, with the current engine's 4,096-token
per-document and 64-byte per-token bounds.

### Local search modes

`opts.mode` selects the question. `text` (the default) is the path above. The
others never go to Gestalt, whose ES layer cannot answer them; they run over the
same authoritative local rows (at most 256 candidates after `filters`, ordered
by `source_id`, with `coverage.local_truncated` when the bound cut the set) and
report `coverage.mode`, `coverage.matched` and `coverage.reason='local_only_mode'`.

- `field` (alias `bm25`): Okapi BM25 (k1=1.2, b=0.75) over one string field,
  `opts.field` (default `text`), with corpus statistics from the candidate set.
  Hits carry `score`; non-string values never match.
- `vector` (alias `semantic`): cosine similarity using a host embedder passed
  as `open{embed=fn, embed_model='name'}`, where `fn(texts)` returns one numeric
  vector per text. Vectors are cached per source revision and model in
  `scoped_memory_vectors`; a revision bump, deletion, or scope tombstone drops
  them by trigger. They are derived local data and are never exported. The
  embedder sees document text, so a host that points it at a remote model is
  choosing to send that text there. The port has no embedder of its own.
- `graph` (alias `multi_hop`): breadth-first over relationship fields. A
  document's `target` or `dependency` naming another document's `source_id`
  is an edge (`opts.via` limits which fields). Seeds are literal matches for
  the query, or `opts.from` source ids; `opts.hops` is 1-4 (default 2) and
  `opts.direction` is `out` (default), `in` or `both`. Hits come seeds first,
  each with `hop`, `path` (source ids from its seed) and `via`. Fan-out per
  node is 32 and the visited set 256; `coverage.graph_truncated` says when
  either bound cut the walk.

An unknown mode, `vector` without an embedder, or an embedder that fails or
returns malformed vectors raises an error naming `unsupported_search_mode` or
`search_mode_unavailable`. None returns an empty page that would read as "no
matches". `port:features().modes` lists which modes this port can answer.

A successful validated search response establishes live availability; no
fictional discovery endpoint or Elasticsearch engine version is inferred.
Outage, denied transport, or disabled export leaves bounded local literal
substring lookup plus scalar filters (at most 256 local candidates). Coverage
reports pending rows, rejected stale hits, backend/mode, fallback truncation and
advanced availability. Results never claim complete recall. The ranked remote
page can shrink when local revision checks reject stale candidates; index lag
is visible rather than hidden by an unbounded refill.

## Sync and recovery

`sync(cursor)` returns `{scope,namespace,status,pending,acknowledged,...}` and
processes at most 32 dirty rows. A checkpoint is advisory: local revision/ack
state determines work, so a fabricated or stale cursor cannot skip deletions.
Calls use real `PUT /{index}/_doc/{stable_id}`, `DELETE` on that path, and
`POST /{index}/_search`. IDs are full SHA-256 of source IDs. No expiring HTTP
idempotency cache or fictional conditional-version support is assumed.

Only one synchronizer owns a scope at a time. Ownership is durable and has no
unsafe TTL. Database transactions stay short; none spans invoke/network work.
Updates made during a remote request remain dirty unless the exact revision
was acknowledged. Lost replies are uncertain and retain ownership: a late remote request must
not race a newer revision or deletion. After quiescence is proven, retry sends
current local state with the stable ID. A crashed synchronizer leaves `status='busy'` and an
owner token. After the trusted host proves that process/worker has stopped **and all its remote requests are
quiescent** (for example, both client and daemon have been stopped/restarted),
`port:recover_sync(owner)` releases it through the configured `confirm_stopped`
predicate. Then ordinary `sync` resumes from newest rows/tombstones. A caller's token, local PID exit, or elapsed time alone does not prove ownership is abandoned.

Deletion invocation evidence uses opaque document IDs in a separate maintenance
scope so source deletion can complete without recreating source payload. Run
cleanup outside an incompatible active source-scoped invocation; inherited
scope restrictions are never widened for cleanup.

Gestalt deployment qualification must include restart identity reconstruction.
The originally installed daemon forgets its ES projection on restart despite
keeping durable source rows, so it does **not** satisfy permanent dedup/deletion.
BRAIN-24 qualifies an isolated sibling repair with fresh native daemon restart,
client restart, lost-ack recovery, current-revision replacement, deletion,
retention cleanup and outage fallback. Use that repaired Gestalt source; the
previously installed binary remains unmodified. Recovery explicitly refuses
more than 65,536 total shared DocStore rows or duplicate durable ES identities.
Explicit mapping definitions and empty index persistence are outside this repair;
inferred mappings reconstruct from durable documents.
