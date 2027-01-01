# The story model — design

Status: **design, revision 2, partly built**. It takes in a survey of
research, commercial tools and practitioners (see "What the field says").
Built so far: the file index, the style checks and the line-by-line drafting
from the P1/P2 work, M1, the model core (2026-09-27), and parts of M2 to M7
(2026-12-22). "Build order" says, per milestone, what is built and what is
still open.

**Code:** the `story` module, `lua/story/`. It is pure Lua, with no C of its
own, and uses only what the core offers everyone: SQLite with FTS5, `sys.*`,
`git.checkpoint` and the model transport. The rest of boggart reaches it only
through `require("story")`, which exposes `register` (the tool), `command`
(`/story`) and `cli` (`boggart story`). Boot loads it under `pcall`, so a
broken or removed module costs `/story` and nothing else. It can be overlaid
file by file from `~/.boggart/lua/story/`.

**Which books.** `/story` and `story book list` show the book in the working
directory (a folder with `.boggart/story.json`, which `/story book init` writes)
and every project whose root holds a book. A book you want listed from anywhere
needs a project: `/project new <name> <folder>`. A book goes by its project's
name, else its folder's, and everything stored about it is kept under that name.
Of two folders called the same, the first one opened has the plain name and the
other its parent folder's in front (`drafts-novel`). A book keeps its name when
its folder is moved.

**Who is the author.** A write is applied as canon only when a person made
it: `/story` typed at the prompt, or `boggart story` run from a person's
shell. The `story` tool always proposes. So does `boggart story` when the
model runs it from its own shell. The `bash` tool (and a generated tool's
`sys.exec`) sets `BOGGART_AGENT_SHELL=1` in the shell it starts. A wrapped
agent in a bmux pane carries a non-empty `BOGGART_AGENT_ID`. When either is
set, the CLI and the slash command write proposals and refuse
`proposal accept|reject`. The marker shuts the accidental path, not a
determined one: a shell that unsets it, or edits the book's files directly,
is not stopped here.

## Why this exists

Writing a book with boggart is a multi-step process:

1. invent the story together;
2. lay out the beats and events;
3. write the prose;
4. edit and lengthen it;
5. fix plot holes.

The thing that breaks, at every step, is **consistency and lore**: facts that
drift, characters who know things too early, threads that go nowhere,
revisions that quietly lose events.

This design takes what four generations of story engines learned and turns it
into one model that every step reads from and writes to.

| Engine | What it contributes |
|---|---|
| Story Engine 1 (2024, Python) | events as world-state deltas; timelines built from actions |
| Story Engine 2 (Python, SQLite + FTS5) | the write → extract round-trip; FTS5 with sync triggers; context budgets; the *HPMOR* extraction lessons |
| web-serial (2025, FastAPI) | relationships as values changed by events; scenes as prose over an explicit list of events; plot twists with setup and payoff; enrichment that asks for "facts, not prose" |
| Story Engine 3 (Java, Postgres) | scene-ordered structure; typed beats that advance plots and arcs; knowledge fragments; state as of a scene; the prioritised context pack; author invariants; the interview ledger; the proposal gate; deterministic detectors with deduplicated findings |

Each engine also failed somewhere, and those failures are design inputs too:

- **SE2 had no entity resolution.** The *HPMOR* parse produced three Harrys
  and three Quirrells.
- **SE2 had no epistemic status.** A joke line was stored as the fact "Draco
  is carrying his baby".
- **SE2 lost updates.** It merged new state with `else: pass`, so changes were
  thrown away.
- **SE3's extractor never saw its own earlier output.** The known-entity list
  was always empty, and 156 characters came out of Dracula.
- **SE3 never wrote generated prose back into the model**, so each character's
  state went stale.
- **SE3's scenes in a chapter never saw each other's prose.**
- **SE3 had no canon / proposed / retconned status** on anything.

## Principles

1. **Two clocks.** Everything that happens has a **story time** (`t`: when
   it happens in the world; an ordinal, with an optional calendar such as
   "Day 3") and a **narrative position** (`pos`: where the book tells it;
   chapter, scene and line order).
   - What a *character* knows and what state the world is in are asked as of
     `t`.
   - What the *reader* knows, and what context is safe to show the drafter,
     are asked as of `pos`.
   - In a book told in order the two coincide, and in practice the second is
     just "as of chapter 7".
2. **Event-sourced world.** Entities and relationships are not rows we
   overwrite. Their state is the replay of **deltas** carried by events up to
   `ord`. There are no lost updates, and "what was true at chapter 7" is a
   query rather than a memory.
3. **Everything has a status and a source.** Every fact, delta and piece of
   knowledge is `proposed`, `canon`, `retconned` or `open_by_design`, and says
   where it came from:
   - the author;
   - the interview;
   - extraction from a file and line;
   - generation.

   It also carries a **modality**: true, claimed by someone, rumoured, a
   character's belief, or a joke. **Canon changes only when a person writes it
   or accepts a proposal** (see "Who is the author").
4. **Write → extract, always.** Any prose, whether the AI wrote it or you
   edited it, goes back through the same extractor. The result is compared
   with the plan and with canon, and every difference becomes a proposal or a
   finding. Prose and model can't silently diverge.
5. **Bounded context, assembled as of a point.** Every generation step gets a
   prioritised packet built from the model, never a growing chat and never
   whole-file rereads.
6. **Prose stays Markdown in the book's git repo.** The model lives in SQLite
   (FTS5/BM25 over everything textual) and is **mirrored to committed JSONL**
   in the book (`.boggart/story/*.jsonl`, canonical and diffable, the
   tracker's pattern). Deleting `boggart.db` loses only the undo history
   (`st_change`), which is not mirrored. Readable views (a
   story bible, character sheets as of chapter N, a timeline) are *generated*
   from it.

## What the field says (surveyed September 2026)

Three surveys fed this revision: the research literature, the commercial
tools, and practitioners who ship books with AI. On the big questions they
agree.

**Well supported. Keep these:**

- **Explicit, time-indexed story state, not a long context window.** The
  closest published systems (DOME, ConWriter, the Narrative World Model
  preprint) all keep explicit state. The best shipped practice does too:
  Claude-Book's fixed bible, per-chapter snapshots and append-only timeline,
  and NovelCrafter's "progressions".
  - Long context fails at novel length. On NoCha (true/false claims about
    whole novels) the best model scored 55.8% against about 97% for humans.
    Fiction.LiveBench shows comprehension dropping well before the maximum
    window.
  - "Lost in the middle" argues for a small, deliberately ordered packet.
- **Per-character knowledge, tracked symbolically.**
  - SymbolicToM: explicit belief graphs beat asking the model.
  - ConStory-Bench lists knowledge inconsistency as its own error type.
  - Practitioners name the knowledge leak (a character acting on something
    they haven't been told) as the single most valuable continuity check.
- **Deterministic checks over structured state, not an LLM reading the
  book.**
  - FlawedFictions: LLMs do poorly at finding plot holes however hard they
    reason, and worse as stories get longer. LLM-written stories have twice
    as many plot holes as human ones.
  - The commercial "manuscript analysers" invent plot points or contradict
    themselves.
  - The one tool that reliably catches errors (story-skills) runs
    deterministic checks over state files.
- **Extract, pair, show the evidence.** ConStory's checker extracts facts,
  pairs contradictions and builds an evidence chain. It reached precision
  0.88, but **recall only 0.55**.
- **Detailed outlines help** (DOC).
- **Replace form-filling with extraction.** NovelCrafter's Codex is
  "powerful but a time sink". The tools that fixed this (Sudowrite's
  braindump, AI Dungeon's auto Story Cards, webnovel-harness's upsert after
  acceptance) generate or extract the entries.

**Warnings that change this design:**

1. **Nobody writes one paragraph per call.** Shipping tools and practitioners
   settle on a beat or a few beats per call, about 400–800 words.
   - Rhythm, pace variation and the scene's arc live above the paragraph.
   - "AI doesn't vary pace" is a top complaint.
   - There is no evidence either way at paragraph level. → Keep the
     one-line-per-paragraph *plan*, but by default **write a beat per call**
     with its lines as the brief, and use paragraph-level calls for fixes.
     Measure both (below).
2. **Extraction is itself an LLM, and it misses things** (ConStory recall
   0.55). → Extracted items always land as `proposed`, with a confidence and
   an evidence quote. Detectors are only as good as extraction, so their
   recall must be measured, not assumed.
3. **Revision passes drift and cut.**
   - "LLM as a Broken Telephone": distortion builds up with each pass.
   - Four professional editors watched ChatGPT strip imagery, spell out
     subtext and make the key image literal.
   - A team's 6,000-word scenes came back at 1,500 words.

   → Revisions are **named operations that produce diffs** (never "improve
   this"). They carry the plan and canon as hard constraints. Words and
   events are counted on every output. A revision that drops a confirmed
   event is **auto-rejected**, and loops are capped at 3.
4. **Structure belongs in the state and the checkers, not the prose
   prompt.**
   - Over-detailed style guides make prose stilted.
   - JSON output shortens responses.

   → The drafter gets prose-shaped input: a short brief, a sample passage,
   a voice anchor per character, and the knowledge slice for this POV and
   point. It never gets a schema dump.
5. **The maintenance tax kills story bibles.** If canon only advances by
   manual confirmation, authors stop confirming. → Proposals come in batches
   and are cheap to accept. You chose always-ask, so the design makes
   confirming cheap instead: grouped batches, with plan matches marked.
6. **Don't judge quality with an LLM, and don't let the drafter mark its own
   homework.**
   - LLM judges don't correlate with experts on literary quality (TTCW).
   - Self-review is biased.

   → LLM checks ask only specific, answerable questions ("is this claim
   contradicted by these facts?"), in a separate fresh context.
7. **Multi-agent is mostly hype as a *cause* of consistency.** What helps is
   decomposition plus explicit state. Agents are optional; the store is not.

**What we were missing (now added below):**

- **Two clocks.** When an event happens in the story (story time) is not
  when the book reveals it (narrative position). Flashbacks, frame stories
  and reveal order need both. This comes from Aeon Timeline and the
  Narrative World Model.
- **The reader as a knowledge holder**, for dramatic irony, foreshadowing and
  payoff, and to stop a twist leaking.
- **Promises, questions and clues as entities** (story-skills), plus an
  **exemptions ledger** for deliberate breaks.
- **Withheld canon.** A twist can be canon and still be kept out of drafting
  context until it's time (NovelCrafter "Never include", World Anvil
  secrets).
- **Deterministic, tiered context selection with an inspector.** Every item
  in the packet shows why it's there and what it cost (NovelAI's Context
  Viewer is the most-praised debugging aid). The tools also learned to match
  aliases with exclusion lists, to cap each item's budget, and to include
  less rather than more.
- **A cache-friendly prompt layout.** Stable style, voice and bible go first,
  byte-identical on every call; the append-only recent prose next; the brief
  last. webnovel-harness reports about 10% of the uncached cost by chapter
  30.
- **Dynamic anti-slop.** Mine the model's own repeated phrases from each
  chapter into the ban list for the next (HN pipeline, EQ-Bench slop score),
  plus the LAMP quality categories: cliché, over-exposition, spelled-out
  subtext.
- **Where to look hardest.** Errors cluster at 40–60% of a story and in
  high-entropy spans (ConStory): check the middle more, and use logprobs
  where the wire gives them.
- **Measurement.** Run a ConStory-Bench harness and FlawedFictions-style
  injected contradictions to measure detector recall, and EQ-Bench-style
  slop and degradation metrics to settle the paragraph-vs-beat question on
  evidence.
- **Voice.** Fine-tuning on the author's own prose is the one proven fix for
  voice drift and AI tells: prompted imitation was flagged as AI 97% of the
  time, fine-tuned 3%. It stays on the roadmap as the alternative to ever
  more prompting.
- **Long context for reading, not remembering.** Whole-draft reads (a
  developmental pass, a beta read) are a legitimate use. Memory for drafting
  is not.

## The model

### Structure: how the story is broken down

| Table | Holds |
|---|---|
| `st_story` | title, premise, genre, narration (person/tense), style file, status |
| `st_thread` | a plot, subplot, character arc, mystery or romance. Fields: kind, title, owner character, conflict, stakes, objective, status, phase |
| `st_chapter` | ord, title, card (one line), summary, status (card, outlined, drafted, revised, done), file path |
| `st_scene` | chapter, **pos** (narrative order), **t** (story time; differs for flashbacks), title, summary, POV character, cast present, place, time label or calendar, POV goal, entry and exit hooks, tone, status |
| `st_beat` | scene, ord, kind, importance, text (one line) |
| `st_beat_thread` | beat × thread: what the beat does to it (establishes, complicates, reveals, reverses, resolves…) and its significance for that thread |
| `st_line` | beat, ord, text (one line per paragraph), done, prose anchor |

**Beat kinds** are SE3's list: hook, inciting, midpoint, crisis, climax,
revelation, reversal, foreshadowing, callback, decision, transition, and so on.

**Importance** runs from minor to climactic, and scales the target length.

**Prose anchors.** Every paragraph has one anchor record (`lua/story/anchor.lua`,
`.boggart/story/anchors.json`): a stable id (`A7`), the hash of its text, the
plan line and model beat it was written from, the events that happen in it,
and the hash it was last extracted at. Drafting writes an invisible tag after
each paragraph (`<!-- l:3.2 B4 -->`, stripped from word counts and reads); the
tag is only how a write tells the store where the paragraph came from. An
edit that rewrites the paragraph without the tag keeps its id, and with it the
line and beat. So any paragraph can be re-expanded, edited or checked against
the line it was written from.

### World, events and state

| Table | Holds |
|---|---|
| `st_entity` | kind (character, place, item, faction, group), canonical name, parent (the place tree, faction tree), discoverability (public, local, hidden, secret), profile text, attributes (voice samples, psychology, tropes) |
| `st_alias` | alias → entity, and how it was learned. **Resolution happens before any insert.** |
| `st_event` | t (story time), pos (where it is told), scene, beat, kind, one-line summary, is_secret, source span (file and line), confidence |
| `st_delta` | event → entity: `create`, `set field=value`, `move to place`, `acquire`/`lose item`, `relation a↔b field ±value`, `end` (death, destruction) |
| `st_event_link` | cause → effect (**not built**) |
| `st_rule` | world rules: magic system limits, technology level, social structure. Checkable, and in every prompt. |

**State as of `ord`** is the fold of the deltas up to that point: where each
character is, whether they're alive, what they carry, their relationships as
numbers and their history. Presence becomes checkable, e.g. "who is where"
answers "can X be here then?"

### Facts and knowledge: what is true, and who knows it

| Table | Holds |
|---|---|
| `st_fact` | kind (lore, history, rule, invariant), subject entity, body, visibility (public or secret), **status** (proposed, canon, retconned, open_by_design), **modality** (true, claimed, rumour, belief, joke), holder (for claims and beliefs), valid from/to ord, superseded_by, source, importance |
| `st_knows` | holder × fact: learned at `t` (for a character) or `pos` (for **the reader**, a holder in its own right), how (witnessed, told, read, inferred, rumour), from whom, confidence, **their version** (which may be wrong), superseded_by |

- **Invariants** are how-to-write rules ("close third, past tense", "no
  modern diction"). They go into every prompt.
- **`open_by_design`** marks mysteries you deliberately leave open. They are
  never "resolved" by the model.
- **`withhold_until`** (a `pos`) keeps a canon fact, such as the twist, out of
  every drafting packet until the book reaches that point, even though it is
  canon.

Two queries do most of the work:
- **Knowledge as of `ord`**: what the POV character knows, *and what they do
  not yet know*. That's the leak guard.
- **Who knows a given fact, and since when.**

### Promises, findings and the process

| Table | Holds |
|---|---|
| `st_promise` | kind (promise, question, clue, Chekhov item), setup (beat or fact), payoff (beat, null while open), thread, status (open, paid, open_by_design), due by (pos) |
| `st_exemption` | a deliberate break the detectors must accept (a flashback, an unreliable narrator's lie), with the reason |
| `st_finding` | **Not built as a table**: findings are worked out when a check runs, and the last extraction's are kept in `.boggart/story/anchors.json`. The design: kind (leak, contradiction, plothole, unpaid promise, Chekhov, arc plateau, lost event, hygiene), severity, status, anchor (scene, line or entity), dedup key. It auto-resolves when the cause goes away, and a dismissal survives rebuilds. |
| `st_proposal` | a pending change to canon (fact, delta, entity, alias, knowledge, structure). Fields: payload, **evidence** (file:line quote; a quote that can't be found auto-rejects), origin, status |
| `st_dimension` / `st_assumption` | the interview ledger (premise, tone, cast, world, structure, stakes) → unknown, vague, solid, locked, open_by_design; plus assumptions awaiting confirmation |
| `st_summary` | **Not built as a table**: a chapter's summary is a column of `st_chapter`. The design: per scene and per chapter, cached by content hash. They build up hierarchically: scenes → chapter → act. They never overwrite (SE2's compression bug). |
| `st_change` | before/after for every confirmed change, for undo |

**Context selection is deterministic and tiered**, and every item records
why it was picked:

1. always (invariants, style, voice);
2. pinned to this scene;
3. this scene's cast and place;
4. detected by alias, with exclusion lists and case rules;
5. one hop of relations;
6. BM25 retrieval over event and fact summaries, for recall.

Each tier has a budget. `/story context <scene>` is the **inspector**: every
item, its reason, its cost, and what was trimmed.

**FTS5 with BM25** runs over prose (per paragraph, with anchors), entity
profiles, facts, knowledge, events and summaries, kept in sync by triggers
(SE2's pattern).

## The process, step by step, and what keeps each step consistent

### 1. Invent

The interview asks one question at a time, always aimed at the weakest
dimension that isn't locked. It never re-asks a locked or open-by-design
dimension. Answers become **proposals** you confirm: entities, facts, rules,
invariants and threads.

Vague answers become explicit assumptions ("I assumed X"), not silent
inventions. **Canon import** does the same from existing docs (your numbered
planning files and character sheets), using "extract only what the document
states, never invent", with a file:line reference for each item.

Built: `story canon import path=<doc> [dry_run=true]` (`lua/story/canon.lua`,
`tests/story_canon.lua`). The doc's `##` sections say what their items are
(Characters/Cast, Places/Locations, Items, Factions, and Facts/Lore/Rules/World);
an entity is a `### Name (aka A, B)` heading with its profile paragraph,
`- Aliases:` bullet and fact bullets, or a `- **Name** (aka A): profile`
bullet. `Secret:` marks a secret fact. Any other section is skipped and named
in the report. Every entity and fact carries `source = path:line`. Re-import is
idempotent: what already resolves (an entity by name and kind, a fact by
subject and body) is counted as present. A fact the doc no longer states is
listed and kept, because removing canon is a retcon. The author's import is
canon; the model's is one proposal group (`canon:<path>`) with the doc line as
evidence.

### 2. Structure

The structure is built in this order:
1. threads and arcs;
2. chapter cards, one line each;
3. scenes: POV, place, time and a summary;
4. beats: typed, with what each does to each thread;
5. **planned events** per scene, with their deltas ("Vera gets the key";
   "Moth learns of the debt").

Setup beats register promises.

Checks at this stage:
- **Planned deltas** are checked against state as of that point: moving a
  dead character, giving an item someone else holds, a character in two
  places at once.
- **Planned learning** is checked against knowledge: telling Moth something
  before anyone who could have told him knows it.

Plot holes get caught while they are still only lines.

### 3. Expand into prose

The plan goes beat → paragraph lines; **the default writing unit is a beat**
(about 400–800 words), with its paragraph lines as the brief and a fresh
call per beat, or per planned event when a beat holds several. Paragraph-level calls (what P2 built) stay for targeted fixes
and as an option. Which works better for you gets **measured** (slop,
degradation, events covered), not assumed.

Built: a beat whose paragraph lines show two or more of its planned items is
drafted one item per call. The outline of a model beat lists what it plans
and asks for the line where each happens to start with the item's id
(`[E3] Moth takes the key.`); `next_task` then takes the run of lines up to and
including one item (lines before the first tag lead into it, lines after the
last trail it), and the task names the item, spells out what it changes, and
says which item comes next so the call stops short of it. A beat with fewer
than two tagged items is one call, as before; `unit: line` still writes one
paragraph per call.

The prompt is laid out for caching, stable first. Built: every packet block
belongs to a tier by how long it stays the same, and the blocks come in tier
order: the book (settled rules, the voice card), the chapter (its title, card
and POV), the scene (the model's selected context, chosen for the scene, not
the beat), the beat (the author's exemplars, the cast and canon retrieval,
chosen from the whole beat), and last the step (where the chapter stands, the
manuscript's tail, the task). Two steps of one beat share everything up to
the step tier byte for byte; the next beat of a scene shares up to the scene.
The packet reports its stable prefix, and on a destination that honours
`cache_control` the call sends the packet as text blocks split at the tier
ends with a breakpoint on each (three at most), so the prefix is read from
the cache; joined, the blocks are the packet, so other wires get the same
text. The drafter gets prose-shaped input and can **look up** the bible
with tools, never a schema dump. The packet is now assembled from the model as of
that point, in priority order:

1. The task and the line.
2. Invariants and hard rules.
3. The chapter's beats: done beats as the summary, later beats as the "don't
   get ahead" list.
4. This scene's **planned events**: the paragraph must cover them and invent
   none.
5. The last ~450 words, verbatim, including earlier scenes in the chapter
   (SE3 missed this).
6. **Cast state as of now**: where everyone is, what they hold, their
   relationships.
7. **POV knowledge, including an explicit "does NOT yet know" list.**
8. Rules and facts relevant to the line, found by BM25.
9. Promises due soon.
10. Summaries of earlier scenes and chapters.
11. The style guide.

Blocks are trimmed lowest-priority first, and the packet reports what was cut.

### 4. Write back

After each beat, the prose is extracted back into the model, by a separate
call in a fresh context: the drafter never checks its own work.
The extraction is **anchored**:
- an alias pre-sweep;
- known entities passed **by id**;
- new ones as `_new_`;
- known entities upserted per chunk, so they're known for the next chunk.

It produces events, deltas, facts and knowledge **as proposals with
evidence**, each with its modality ("Moth *claims* the debt was paid").

That output is then diffed against the plan and canon:
- **Planned event missing** → finding.
- **Unplanned new entity or event** → proposal.
- **Contradicts canon** → finding (a fact that conflicts with a canon fact on
  the same subject, which gets an LLM check).
- **POV used a fact they don't know yet** → leak finding.

Built (M4, part): `story extract run|status|import` (`lua/story/extract.lua`).
Only paragraphs changed since they were last read go to the model, which
answers one JSON object per item with the paragraph's anchor and an exact
quote; an item whose quote is not in that paragraph is dropped. Names known to
the book, canon and pending proposals alike, go into every chunk, so a name
is proposed once. An event whose deltas the paragraph's beat planned is marked
"in plan"; accepted, it is linked to its anchor and the planned event becomes
`written`. Findings (planned delta or learning not on the page, contradicts
canon, a retconned fact on the page, the reader told a withheld fact too
early, learning before a fact is true, an ambiguous name) sit on the anchor
and surface through `story detect run` until the paragraph changes. A draft
write runs it on the new paragraphs when the manifest says
`"extract": "after_write"`, and otherwise says how many wait.

**Word counts and events covered are checked on every output.** A beat
that comes back with fewer events than its brief is a failed step, the
"summarised instead of dramatised" failure.

**Confirmation policy (decided):** nothing enters canon without you.
- Everything extracted arrives as proposals, grouped by scene and kind.
- Proposals that match the plan are marked, so they're quick to accept.
- A batch can be accepted or rejected in one step, keeping the maintenance
  tax low.

### 5. Edit and lengthen

Revisions are **named operations that produce a diff you approve**, never
"improve this chapter". Each keeps the original. Operations act on a span of
anchored paragraphs:
- expand (develop the beat, add texture);
- tighten;
- voice;
- style-match;
- fix a finding.

Each carries **constraints from the model**:
- keep the events this span covers;
- keep knowledge as of this point, so no hindsight.

After the edit the span is re-extracted and diffed. **A revision that
drops a confirmed event is auto-rejected**, and self-critique loops are
capped at 3. That catches, at the level of meaning, the "revision shortened the
chapter" failure that ~/novel suffered. Lengthening then becomes planned: add
lines under a beat, or add a beat, and expand only those.

Built (M5, part): `story anchor list|link`, `story edit run|apply|list|show|log`
(`lua/story/edit.lua`). Inside the edit loop, "re-extracted and diffed" is a
deterministic check plus one fresh model call per event that must quote the
passage; the events a span covers are the ones linked to its anchors. After
an edit is applied, `story extract run` (M4) reads the changed paragraphs back.

A reply that stopped at the token limit is half a reply, however finished it
reads. An edit rejects one at once, with that reason, and never offers it. The
rest of the story tool does the same (`decode.cut` in `lua/story/decode.lua`,
`tests/story_cut.lua`): a drafted beat, a repair and a pass rewrite are not
used, a played turn and a session's draft are not kept, an extraction takes
nothing and leaves its paragraphs unread (`chunk=` reads fewer at a time), and
a check that was cut off is reported as unfinished, never as a pass.

**A longer chapter** ("make chapter 3 longer") is many of these edits with a
plan in front (`lua/story/lengthen.lua`, `tests/story_lengthen.lua`). There is
no second way to change the text:

1. `story lengthen plan n=3 [target=4000 | add=800 | by=30%] [text=what the
   author wants more of]` asks the model once (a second time only when nothing
   in the reply can be used) where the chapter should grow. It is given the
   chapter by paragraph anchor, its scenes and beats, the open threads, the
   book's rules and what the POV does not know. It answers with **beats to
   add**: after which paragraph, in which scene, which thread it moves, one
   line per new paragraph, how many words. Each is checked like `beat add`; one
   that does not hold, or sits on a scene break or outside the manuscript, is
   left out and named. A planned beat has no deltas, so the world after the
   chapter is the same. Without an amount the target is a quarter more.
2. The plan is shown with the words each passage gains and **what it costs**:
   words, the usual number of model calls, and the number a run stops at
   (`max_calls=` sets less). Nothing is written before a yes. `lengthen run` by
   the model is refused until the author has said yes to this plan: their last
   message is a plain yes ("yes, go on", "ok, write it") or the plan's id
   ("L2", which works in any language), and what the model said just before it
   names the plan. Another subject, a question, a no or a yes with a change in
   it is not that yes; the refusal says why, and the model asks again. The
   author's own `/story lengthen run` needs no question.
3. `lengthen run n=3 [items=1,3]` writes each passage with `edit run
   op=lengthen`: the paragraph it follows stays as it is, the new ones are
   checked and wait as edits. A try is started only when the limit has room for
   all of it, so a limit never cuts a check short. Where each passage stands is
   read from the edits, so a run that was stopped goes on where it was. One
   that was rejected is tried again only when named.
4. `lengthen show n=3` gives the words kept and waiting against the target.
   `lengthen keep|drop n=3 items=1,3` decide them, for the author only;
   `edit apply` and the studio's edits view do the same and count too. Keeping
   one puts its beat in the model, after the beat it follows, and last in the
   chapter's plan (plan ids are positions, and written paragraphs point at
   them). A chapter with no scenes gets its lines in the plan file only.
5. When the last one is decided, **the result is checked**: extraction reads
   the added paragraphs back (at most nine calls for each twelve paragraphs)
   and the detectors run. What was not there when the plan was made is
   reported. `lengthen check n=3` does it again, or after edits kept elsewhere.

At the prompt `/story lengthen 3 +800`, `/story lengthen 3 4000` and `/story
lengthen 3 30%` plan; `/story lengthen 3` shows how far it got. A plan adds at
most 16 passages of 500 words, to a chapter of at most 25,000 words.

### 6. Fix plot holes

**Deterministic detectors** (SE3's, run on the model, fast):
- knowledge leak;
- contradiction (two owners of one item, one character in two places, a
  value changing with no delta);
- effect without cause;
- a character on stage before being introduced;
- unpaid promise (warns after N scenes);
- Chekhov item;
- arc plateau;
- thread stalled;
- timeline cycle;
- hygiene (TBDs, unparsable ledger lines).

Built (M5, part): `story detect run|fix` (`lua/story/detect.lua`) has the
contradiction, effect-without-cause, before-introduced, knowledge and reader
leak, unpaid promise and hygiene detectors, plus stale knowledge after a
retcon and event links to anchors that are gone, Chekhov items (an item in
one canon event and never used again), stalled threads (an open thread no
beat advances for three scenes in a row, at the end or in a gap between two
of its beats) and arc plateaus (an open `arc` thread whose last three beats
all just "advance" it: nothing establishes, complicates, escalates, reveals,
reverses or resolves). On the prose, anchored to paragraphs:
clichés (narration only), the book's own repeated four-word runs (three or
more paragraphs), and exposition dumps (a long paragraph run on the past
perfect, or "as you know"). Timeline cycles
cannot arise in this model: story time is a number on each event, not a set
of before/after links, so there is no cycle to find.

**One LLM check SE3 never had**: new prose against the canon facts about the
entities it names. It is asked as a specific question with the facts
attached, in a fresh context, and must quote its evidence.

Built (`lua/story/canoncheck.lua`), run by `story edit run` on every rewrite
that passes the other checks, before it is kept: the canon facts in force about
each entity the new prose names (true ones; a claim or a belief can be wrong)
go into one fresh call. A contradiction counts only with a quote that is in the
new prose, and goes back to the writer as critique. A quote that was already in
the original is pointed out, not blamed on the edit, unless the edit is a `fix`
for that fact. A check that failed or could not be read is noted on the edit,
never taken as a pass. No facts about anyone named means no call. Drafted
prose gets its canon check when `story extract run` reads it back.

The middle of the book (40–60%) and high-uncertainty spans are checked more
heavily. Built for the structure detectors: a quiet scene or a flat beat
between 40% and 60% of the planned scenes' positions weighs 1.5, so two in a
row in the middle stall a thread or plateau an arc where three are needed
elsewhere, and the finding says so. Built for the canon check: when the wire
returns token log-probabilities for the rewrite, up to three sentences whose
tokens averaged 1.2 nats of surprise or more are asked about again one at a
time, with the facts their own words match added. A local OpenAI-wire server is
asked for them by default; `logprobs=true` asks any OpenAI-wire route and
`logprobs=false` none. Without them the check is the single call.

**Quality detectors**, separate from continuity, catch:
- the model's own repeated phrases, mined per chapter into a growing ban
  list;
- cliché;
- over-exposition;
- spelled-out subtext.

Every finding is anchored to a line or an entity. **Remediation** proposes
before and after text (or a model change) for you to approve.

### 7. Bring in the books you already have

Import is the same anchored extraction over existing chapters and planning
docs, with:
- chunking by chapter, then paragraph;
- known entities upserted per chunk (the SE3 bug fixed);
- alias resolution confirmed by BM25 plus a model yes/no;
- modality recorded;
- source spans kept.

Everything arrives as proposals, confirmed in bulk by category. The Six's
LOCKED memory rows and the quiet move's truth/knowledge ledger (`07-…`) map
straight onto facts and knowledge.

### 8. Export

`story book export format=epub|docx` writes the manuscript as one file for
people who do not read Markdown (`lua/story/export.lua`,
`lua/story/markdown.lua`, `tests/story_export.lua`). It goes to the book's
`build/`, or for the author to `to=` a file or directory. `chapters=1-5,7`
takes a part. Title, author and language come from the manifest (`"title"`,
`"author"`, `"language": "en-GB"`), or from `title=`, `author=`, `lang=`.

- **What goes in:** each chapter the manifest names, in its preferred variant,
  as typed: headings, scene breaks, emphasis, block quotes, list items, code,
  links, hard line breaks and footnotes (`[^1]` with `[^1]: ...`, and
  `^[inline]`). Quotation marks are not changed. Lines of dialogue that open
  with an em or en dash are paragraphs of their own; a line that opens with a
  hyphen is a list item, as in Markdown.
- **What stays out:** `drop_sections`, and in any book the sections headed
  Tension map, Canon flags, Style audit or Meta; HTML comments, paragraph
  anchors and YAML headers; pictures; files without a chapter number. The
  answer names each, so nothing is lost quietly. Plans, proposals and notes
  are never read.
- **EPUB 3:** a title page, a table of contents, one part for each chapter,
  footnotes as pop-up notes. The identifier comes from the title and author, so
  a later export is the same book to a reading app.
- **Word:** real styles (Title, Heading 1 for a chapter, which starts a page,
  Body Text, Quote, Scene Break) and real footnotes.

Both are zip files of XML parts, stored without compression. The test unpacks
them, parses every part and follows every reference. They have not been run
through `epubcheck` or opened in Word.

## How it surfaces

- **One `story` tool** with these nouns:
  - `book` (`book export` for an EPUB or a Word file), `chapter`, `scene`, `beat`, `line`
  - `thread`, `entity`, `fact`, `event`, `knows`
  - `promise`, `proposal`, `finding`, `rule`, `invariant`
  - `interview`, `draft`, `edit`, `lengthen`, `extract`, `search`
  - `geo` and `check`: code-only world lookups (where is X, is X inside Y, can they
    get there in time, is this claim true) — see [story-world-tools.md](story-world-tools.md)
  - `kb`: the optional, read-only shared knowledge base — see [story-kb.md](story-kb.md)
  - `play`: play a planned scene as one character while the model plays the rest;
    its world changes reach canon only as a proposal. See [story-play.md](story-play.md)

  Queries take `as_of=` (a chapter, scene or ord).
- **TUI `/story` views** (`lua/story/view.lua`; built M6 except where the
  build order says otherwise):
  - bible
  - `char vera @7`
  - timeline
  - chapter navigator
  - findings
  - proposals (confirm or reject inline in the studio; `/story proposal accept|reject` in the TUI)
  - edits (span edits and redos as a review queue with their diffs; apply or discard inline in the studio,
    `/story edit apply|discard` in the TUI)
  - `context S7` (what the model would see for a scene)
- **Studio**: the same models on a Story tab.

## What stays from what is built

- **Stays:** the book manifest, the file index, the style engine, and the
  line-by-line expansion loop.
- **Moves into the model:** today's `.boggart/plans/chNN.md` becomes
  `st_scene`/`st_beat`/`st_line` rows, keeping a Markdown import/export so
  plans remain hand-editable.

## Measuring it

A `story bench` harness (`story bench run`, `lua/story/bench.lua`) keeps the
design honest:

- **Consistency errors per thousand words**, in the manner of ConStory-Bench
  (`suite=consistency prompts=<file.jsonl>`, `lua/story/consistency.lua`, only
  when asked). For each `{"id", "prompt"}` in the file the model writes a story
  and `judge_model=` lists its contradictions by type (timeline, character,
  knowledge, world, detail, premise). An error counts only with two quotes that
  are really in the story or the prompt; the rest are reported as not counted.
  `max_calls=` (default 20) caps a run, and the same command resumes it from
  its record, `bench/consistency/<name>.jsonl` in the user directory, with the
  totals in `<name>.summary.json`. No published prompt set ships with it, and
  the types are its own: compare its numbers with each other only.
- **FlawedFictions-style injected contradictions** in a fixture book measure
  detector recall (`suite=detect`), and the same slips written as prose and
  read back by extraction measure the write-back path (`suite=prose`).
- **The canon check of new prose** (`lua/story/canoncheck.lua`) on fixed
  passages, half of which break exactly one fact (`suite=canon [model=]`, a
  call a passage, only when asked): what it finds and what it wrongly stops.
- **A judged quality score** on a fixed rubric (`suite=judge`, a model call
  per text, only when asked) sits beside the deterministic numbers.
- **EQ-Bench-style slop and chapter-over-chapter degradation** compare
  beat-level and paragraph-level writing, and one model against another.

### What a real model scored

deepseek-v4-pro, 2027-01-01. Small suites and few runs: they show that the
tool works with a real model, and do not rank models.

| Suite | Result |
|---|---|
| `canon`, 24 passages, one run | found 12 of 12 contradictions, stopped none of the 12 clean passages |
| `prose`, cases v2, three runs | found 6 of 6 in each, no false alarms |
| `consistency`, 9 stories from ConStory-Bench's English prompts, 55,830 words | 32 errors, 0.57 per 1000 words: 16 in details, 6 in time, 5 against the prompt, 4 in the world, 1 in what someone knows; 6 more claims had no usable evidence |
| `judge`, 5 of those stories, scored twice | 5.9 and 6.0 of 10; no story's two scores differ by more than 1.3. Specificity highest (8.0), restraint lowest (3.4 and 3.6) |

The same model wrote, read and judged, so the last two rows say how it sees
its own work. Going by the quotes it gave, about 21 of the 32 errors hold up
(a cast that was never put on, a window in a windowless room); the rest are
quibbles, or complain about the story's length.

The `prose` cases were v1 before that, and recall was 2 or 3 of 6. The prompt,
the matching and two cases that could be read either way were changed after
looking at those answers, so the three runs are on the cases the prompt was
tuned on.

## Build order

| Phase | Delivers |
|---|---|
| M1 ✓ | **Built 2026-09-27** (`lua/story/model.lua`, `lua/story/world.lua`, `tests/story_model.lua`, 84 checks). Model core (two clocks, reader as a knowledge holder, promises, exemptions): the tables, alias resolution, deltas and state as of `ord`, facts/knowledge with status and modality, FTS5, the JSONL mirror, and the `story` nouns for them. Tests port SE3's state-as-of and knowledge tests plus SE2's lost-update and duplicate-alias cases. |
| M2 (part) | **Built 2026-12-22** (`lua/story/model.lua`, `lua/story/world.lua`, `tests/story_model.lua`). The interview ledger: `st_dimension` (premise, tone, cast, world, structure, stakes, or your own → unknown, vague, solid, locked, open_by_design), `st_ledger` (every answer, kept), `st_assumption` (pending until the author confirms or refuses). `story interview next` asks one question: a pending assumption first, then the weakest unsettled dimension; a locked or open-by-design one is never re-asked or answered over. Rules and invariants: `st_rule` (kind rule or invariant, an optional test `forbid w1, w2` / `field F in a\|b` / `field F range lo..hi`, and the state rules `relation F range lo..hi` (a `relate` leaves the pair in range, replayed over the world as of the write's time) and `holds max N` (nobody holds more than N things after an acquire), severity error or warning). Every model write is checked at write time: the author's write that breaks an error rule is refused (an exemption with `target=<rule id>`, or `force=true`, lets it through); the model's is proposed with the breach on the proposal, and accepting it is blocked the same way. Invariants and rules go into every drafting packet as plain statements, and a drafted or redone paragraph is checked against the forbid rules (reported as `RULE:`). The model's answers, rules and invariants arrive as proposals like everything else. `story interview harvest [id=Ln \| dimension=]` turns settled answers into proposals (group `interview`, origin `interview:Ln`, once per answer): a cast segment led by `Name:` becomes a character (and "wants X" a fact about them), a world `Name:` segment a place, other segments facts, the premise the main plot thread, tone and structure segments invariants; vague answers are skipped and names already in the model are not proposed again. Canon import from planning docs is built separately (`lua/story/canon.lua`). **Still open:** nothing structural; the harvest reads only `Name: profile` segments, so free prose in an answer becomes facts, not entities. |
| M3 (part) | **Built 2026-12-22** (`lua/story/structure.lua`, `tests/story_structure.lua`). `st_scene` (chapter, pos, t, title, summary, POV, place, cast, goal) and `st_beat` (scene, ord, kind, importance, text, pays), mirrored as `scenes.jsonl`/`beats.jsonl`. A beat plans deltas (`st_event` rows with status `planned`), learning (`st_knows` rows with status `planned`) and promises (`promise=` sets one up, `pays=` pays one). Canon queries never see the plan; the checks replay canon plus everything planned so far, and refuse (with the reason) a character who has ended acting or appearing, an item taken from someone else or lost by someone who does not hold it, one person in two places at the same story time, telling a fact the teller does not yet know, and a payoff placed before its setup. `force=true` lets a deliberate break through and says so; the model's contradictory beat is refused before it queues as a proposal. `story context scene=S1 [beat=B2] [text=true]` is the inspector: the six tiers in order, each item with its reason, cost and fate (kept, dropped over its tier budget, or withheld until a later pos), and the POV's "does NOT yet know" leak guard. Tier 1 (invariants and rules) comes first and is identical for every scene. `story scene plan chapter=N` writes the chapter's plan file from its beats, each tagged `[B4]`; drafting a tagged beat adds the scene's selected context to the packet. Prose anchors: each written paragraph ends with `<!-- l:3.2 B4 -->` (or `<!-- l:3 B4 -->` when a beat's paragraphs do not map one per line); word counts, chapter reads and the packet drop them; `redo` keeps them; `story line list|get n= id=` finds the paragraphs written from a line or beat. Threads: `st_thread` (title, kind plot\|subplot\|arc\|mystery\|romance\|theme, status, opened and closed pos) and `st_beat_thread`, mirrored as `threads.jsonl`/`beat_threads.jsonl`; `beat add threads=T1,T2` links a beat (an unknown thread, or one closed before the scene, is refused at plan time) and the beat's promise goes on its first thread; `thread add|list|get|close` (close refuses a pos before a beat on it). A thread also has an owner (a character), conflict and stakes (`thread add owner= conflict= stakes=`), and a beat says what it does to each thread: `threads=T1:complicates,T2` (establishes\|advances\|complicates\|escalates\|reveals\|reverses\|resolves, default advances), stored on `st_beat_thread.effect`. Plan time refuses an unknown effect, `establishes` on a thread already under way, `resolves` before a later beat on it, and any beat after the beat that resolves it. Added the same day: a beat's importance (1–5) scales its room on the page: the outline asks for 1-2, 2-4, 4-8 (the default, importance 3), 6-10 or 8-12 paragraph lines, and the outline and write tasks say when a beat is minor or a turning point (an explicit `paragraphs=` still wins; a plan beat not tied to the model keeps the default). `draft redo n= span=A3[-A5] text=` replaces any anchored paragraphs, not only the last step: it goes through the edit store and `edit apply`, so the anchors and their event links stay, and the edit checks hold (a lost event, hindsight, a broken rule refuse it; the author can `force=true`). The author's redo is applied at once and logged as a preference; the model's waits for the author's `edit apply`. Chapters: `st_chapter` (ord, title, one-line card, summary, status card\|outlined\|drafted\|revised\|done, file), mirrored as `chapters.jsonl`; `chapter card n= title= card= status= file=` makes or updates the row (the model's is a proposal) and `chapter cards` lists them with a tally. A status past `card` needs scenes or a plan, `drafted` and later need the chapter's prose, and a `done` chapter refuses a new scene at plan time (`force=true` lets one through). `scene plan` names the plan from the chapter's card (title, card line, file) and moves a `card` chapter to `outlined`. Lines: `st_line` (chapter, plan id like `3.2`, plan beat and order, model beat, text, done, the A-ids of the paragraphs written from it), mirrored as `lines.jsonl`. The plan file stays what the author edits; every plan save rebuilds the chapter's rows from it and the anchor store, and `line list`/`line get`/`scene get` refresh them first, so a hand edit shows up. A paragraph tagged with a line belongs to that line; one tagged only with its beat (`l:3`) belongs to each line of the beat. `line list` adds the plan's lines with done/todo, a tally, and warnings for a line marked done with no paragraph anchored to it and a paragraph anchored to a line the plan no longer has; `scene get` shows each beat's lines. Drafting per planned event: a model beat's outline tags the line where each planned event or learning happens (`[E3]`), and a beat whose lines show two or more is written one item per call, the task naming the item and holding back the next. The whole drafting packet is ordered stable first (book, chapter, scene, beat, then the step), reports its stable prefix, and on a `cache_control` destination is sent split at the tier ends with a cache breakpoint on each. **Still open:** nothing structural for M3. |
| M4 (part) | **Built 2026-12-22** (`lua/story/anchor.lua`, `lua/story/extract.lua`, `tests/story_extract.lua`). One anchor store: edit's paragraph ids and drafting's `<!-- l:3.2 B4 -->` tags are one record per paragraph (id, text hash, plan line, beat, event links, last-extracted hash), so `line list|get` and edits agree, and an edited paragraph keeps its line and beat. `story extract run n= [span=] [all=true]` reads changed paragraphs back with quoted, anchored evidence; everything arrives as proposals grouped by chapter (`ch07`), marked "in plan" when the beat planned it; accepting links the event to its paragraph and marks the planned event `written`. Deterministic diff: plan-missing, contradicts-canon (held by someone else, lose unheld, acting after an end), retconned-on-page, reader-early, knows-early, ambiguous-name, surfaced by `story detect run`. `story extract import [from= to= chunk=]` runs it over every chapter with names known across chunks. After each write when `"extract": "after_write"` is set. Added the same day: the alias pre-sweep (each capitalised name in a chunk that resolves to nothing is looked up by BM25 over the entities, and each hit is put to the model as a yes/no; a yes is proposed as an alias and the name counts as that entity for the rest of the run); the model check of a new fact about a canon entity against the canon facts on that subject (`contradicts-fact`); the POV-leak check (`pov-leak`: three content words of a secret the scene's POV does not hold yet, with no model call, then one model question per POV and time); every model check asks in a fresh context and its quote must be on the page, and `checks=false` turns them off. Proposals are grouped by chapter and scene (`ch07/S3`), and `group=ch07` still takes the chapter. Each anchor keeps what of the plan its paragraph showed, so a beat drafted over several calls is judged on all its paragraphs; a write that finishes a model beat that does not show everything it planned says `STEP FAILED`, and `draft run` stops there (with extraction after writes on). **Still open:** running import over the three existing books (an author step on their own repos). |
| M5 (part) | **Built 2026-12-22** (`lua/story/edit.lua`, `lua/story/detect.lua`, `tests/story_edit.lua`). Prose anchors: every paragraph of a chapter gets an id (`story anchor list`), kept in `.boggart/story/anchors.json` by text hash and re-aligned after hand edits, so an id stays on its paragraph; `anchor link id=A3 event=E2` says where an event happens on the page. `story edit run op=expand\|tighten\|voice\|style\|fix\|lengthen span=A3-A5` asks the model for the change with the span's linked events, the POV's unknown secrets as of then, and the book's rules as constraints; the result is checked again (the event's people and things still named, no new three-word run from an unknown secret, no forbidden word, and a fresh model call that must quote where each event still happens). A failure goes back as critique, three tries at most, then the edit is recorded as rejected. `lengthen` keeps the span verbatim and writes one new paragraph per `brief=` line after it, recording them under `beat=` in the plan; `story lengthen` plans many of them for a whole chapter (**built 2026-12-30**, section 5). Nothing changes until the author's `edit apply`, which refuses a stale span and keeps every anchor outside the span (and the replaced ones, in order) unchanged. Detectors (`story detect run`): two holders, lose without holding, acting after an end, two places at once, used before created, a character or the reader learning too early, knowledge of a retconned fact, unpaid promises, TBDs, links to anchors that are gone; exemptions silence them, and `detect fix key=` queues the mechanical remedies as proposals. Also: Chekhov items and stalled threads on the model, and clichés, repeated phrases and exposition dumps on the prose (`chekhov`, `stalled-thread`, `cliche`, `repeated-phrase`, `exposition`). Before a rewrite is kept, another fresh call checks it against the canon facts about whatever it names, and uncertain sentences again where the wire gives token log-probabilities (`lua/story/canoncheck.lua`). `arc-plateau`: an open arc whose last beats change nothing (all plain `advances`). The middle of the book (40–60% of the scenes' positions) is checked harder: there a quiet scene or flat beat weighs 1.5, so a stalled thread (now any quiet run, including a gap between two of its beats) or a plateau fires after two. **Still open:** tuning the uncertainty threshold, which needs a model server that returns log-probabilities; the canon check itself is measured ("What a real model scored"). Timeline cycles are not applicable (story time is a number per event). An edited paragraph is re-read by `story extract run` (M4). |
| M6 (part) | **Built 2026-12-22** (`lua/story/view.lua`, `studio/data/core/storyview.lua`, `tests/story_views.lua`, `tests/studio_story.lua`). One view model per screen, rendered by `/story` and drawn by the studio's Story tab (Project menu → Story, `story:open`): `/story bible [@t]` (every entity by kind with its aliases and its state at story time t), `/story char <name> [@t]` (state, relations, what they know and the secrets they do NOT yet know, history to t), `/story timeline` (canon by story time, then the plan), `/story scenes` (scenes and beats by chapter), `/story findings` (the detectors), `/story proposals` (pending, grouped), beside the books and the chapter navigator. In the studio a name in the bible opens its character, and the time control replays the world as of t. Added the same day: `/story context S3` (or a beat, `B4`) is the context inspector as a view, every tier with each item's reason, cost and fate, and in the studio a scene row opens it; `@` takes a scene (`@S3`, its story time) or a chapter (`@ch7`, the time of its last scene, so the world as the chapter leaves it) as well as a story time, in `/story` and the studio's time control; the studio's proposals view has accept and reject on every pending row, decided as the author (the person at the window) with the result shown above the list. The TUI's proposals view still prints the `/story proposal accept` command. `/story edits` (and the studio's Edits tab) is the review queue for span edits and redos: pending first with their diffs, then stale and rejected (with why), then applied (with their anchors) and discarded; the studio has apply and discard on every pending edit (discard on a stale one), and `/story edit discard id=` sets one aside in the TUI. |
| M7 (part) | **Built 2026-12-22** (`lua/story/bench.lua`, `tests/story_bench.lua`). `story bench run [suite=detect|slop|degrade|all] [paths=] [compare="beat=a.md;para=b.md"]`, deterministic, no model call. `detect` builds a fixed fixture world in a scratch book (never a real one), checks it gives no findings, then injects one FlawedFictions-style contradiction per detector (two holders, a loss without holding, acting after an end, two places at once, used before introduced, a character or the reader learning too early, stale knowledge after a retcon, an unpaid promise, a TBD), alone and all at once, and reports recall and false alarms. `slop` counts tells per 1k words (the slop pack plus the book's bans) per chapter; `degrade` gives the chapter-over-chapter slope of the slop and repeated-phrase rates, the second half against the first, and chapters that shrank against the ones before. `compare=` scores named groups of files side by side, which is how beat-level and paragraph-level drafts (or two models) are compared. Added the same day: `suite=prose` writes the same kind of slips as prose (a key taken from whoever holds it, a dead woman walking, the reader and a character told a secret too early, prose that contradicts a canon fact, a POV acting on what he does not know, and a clean chapter) and reads each back through extraction and its model checks; the reader is an oracle (what a perfect reader would answer) by default, so `all` stays deterministic and the run tests everything after the reading, and `model=` puts a real model in its place to measure the reading. `suite=judge [model=]` is a model's score on a fixed six-criterion rubric (coherence, specificity, voice, pacing, dialogue, restraint) per text or per `compare=` group, with the weakest sentence quoted; it runs only when asked. `suite=consistency prompts=` writes a story per prompt and counts consistency errors per 1k words by type, with quoted evidence (`lua/story/consistency.lua`). A first set of numbers from a real model is under "What a real model scored". **Still open:** beat-level against paragraph-level drafts, and one model against another. |
| later | Fine-tuning on the author's prose for voice. |

## Decisions (made 2026-09-27)

1. **Truth lives in SQLite, mirrored to committed JSONL** in each book
   (`.boggart/story/*.jsonl`). Readable bibles and sheets are generated
   views, and prose stays Markdown.
2. **The drafting unit is a beat or a planned event per call.** The beat's
   one-line-per-paragraph plan is the brief. Paragraph calls are kept for
   fixes, and the bench compares the options.
3. **Nothing is confirmed without asking.** Every extracted fact, event,
   delta and piece of knowledge, planned or not, arrives as a proposal.
   - To keep the maintenance tax low, proposals are grouped (by scene, then
     kind), show their evidence, and can be accepted or rejected **in
     batches**.
   - Items that match the approved plan are marked as such, so they're the
     quick ones to accept.
4. **Spies (~/novel) is the first real book imported**, after the model is
   proven on fixture books.
