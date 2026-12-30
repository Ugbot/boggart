# Play this scene

Status: built: sessions, choices, checked world changes, knowledge changes,
branching and replay, a prose draft from a session, and an opt-in voice per
cast member (`lua/story/play.lua`, `lua/story/actors.lua`,
`tests/story_play.lua`).

The author opens a planned scene, takes one character's part, and a model
plays everyone else. The session can be read back as prose or as a
visual-novel script. It is saved after every turn and can be resumed. When
it ends, the changes it made to the world are offered as proposals, the same
way any other model write is.

## Why it is shaped this way

- **Canon stays isolated.** Live play in other story engines writes item
  ownership and location straight into the world (take/drop). Here a session
  keeps its own copy of the world: who is where, who holds what, and fields
  set during play. Canon changes only when the author accepts the proposal
  the session makes at the end.
- **Code decides what is possible, the model decides what happens.** Each
  model turn is a JSON reply. Code checks it before anything is kept:
  - a speaker must be in the scene's cast, and no line may be spoken for the
    player's character;
  - a change must use the story model's delta grammar (`move X to Y`,
    `X acquires Y`, `X loses Y`, `X field=value`) and name entities that
    exist;
  - a change must fit the session's world (an item someone else holds
    cannot simply be taken).

  - a learning (`X learns F3`, `X learns F3 from Y`) must name a fact that
    exists and someone present, and the learner must not know it already,
    in canon by the scene's time or earlier in the session.

  A refused change is kept on the turn with the reason, so the review shows
  it.
- **One session, two renderings.** Text mode reads as a transcript in prose.
  VN mode is a script (`show`, `say`, `state`, `learn`, `menu`) that a
  visual-novel front end can play. Both are rendered from the same saved
  turns.
- **A branch is replayed, not re-asked.** `play branch` copies turns 1..N
  into a new session and rebuilds its world by running those turns' changes
  and learnings through the same checks from the scene's opening world. No
  model call, so the kept turns read exactly as they did. Canon may have
  moved since the parent was played (an accepted proposal, say); a kept
  change that no longer fits is refused on its turn, marked "on replay". The
  parent session is left as it was.
- **A draft from play is a working file, not manuscript.** `play draft`
  sends the whole transcript (kept lines and changes only: refused and
  dropped ones did not happen) with the scene's context and asks for the
  scene told once as prose from the played character's point of view. The
  prose is saved beside the session as `<id>.draft.md`. It never goes into
  the manuscript by itself; the author places it. A turn taken while the
  draft is being written is kept, and the answer says the draft lacks it.
- **The scene's context is the drafter's context.** The model gets
  `story context show` for the scene (tiers 1-6, leak guard included). So
  play can't reveal a secret that the POV hasn't learned, for the same
  reason a draft can't.

## One voice each

By default one model call plays the whole cast. It has read every secret in
the scene and can only be asked not to use them. `play start voices=each`
gives every character who is with the player a call of their own, in cast
order, each hearing the ones before. It costs a call per character per turn.

- **An actor is told what the character knows, and nothing else:** their own
  profile, what they hold, who is with them, the facts they have learned (in
  canon, in the plan before the scene, or in this session), public facts about
  what is in front of them, and what they have seen and heard since the scene
  opened. The scene's summary, goal and beats, other characters' profiles and
  secrets, and the drafter's leak guard (which spells out the secrets it
  forbids) are left out. The book's rules are left out too, because they can
  give the plot away.
- **An actor answers for one character.** Lines for anyone else are dropped,
  and so are changes, except the player's character moving, taking or giving
  something as the player just said.
- **Knowledge moves by telling.** An actor who tells someone a fact names it
  (`F3 to Y`); it must be one they know and the listener must be there. The
  listener has it from their next call on. A fact the *player* reveals reaches
  the others as words, not as a learned fact.
- **The scene is one room until someone leaves it.** After a move made in
  play, a character elsewhere is not asked, and does not hear what is said.
- **One actor failing does not stop the turn.** The others play on and the
  turn records who gave no answer. If nobody answers, the turn fails and the
  session stays as it was.

A character's own profile goes to that character whole. A secret kept from
them belongs in a secret fact, not in the profile.

## Commands

```
story play start scene=S1 as=vera [model=]   open a session; the scene opens with choices
                 [voices=each]               a model call per character present, told only what they know
story play turn id=P1 choice=2               take an offered choice
story play turn id=P1 say="I keep the key."  or act freely
story play show id=P1 [mode=text|vn]         the transcript, as prose or a VN script
story play list                              sessions, with their status
story play review id=P1                      what changed in the session's world, and what was refused
story play end id=P1                         stop taking turns
story play branch id=P1 turn=2               a new session keeping turns 1..2, to play another future
story play draft id=P1 [model=] [max_tokens=] the transcript as manuscript prose, saved to P1.draft.md
story play propose id=P1                     the session's changes as ONE event proposal, plus one
                                             knowledge proposal per learning, in group play-P1
```

Sessions are files under `<book>/.boggart/story/play/<id>.json`. They're in
the book's repo, so they can be committed or ignored like any other working
file.

## In Studio

The Story tab has a Play view. It lists the book's sessions and starts one:
pick a scene, then who you are in it. A session shows the exchange so far, who
is on stage and what they hold, and the choices. Click a choice, or press Enter
to say or do something else. While the others answer, the window goes on as
usual. When a scene has ended, the view shows what would change in the book, and
one click puts it forward as proposals, to be decided in the Proposals view.

Each of these is the command above with the same name. The view keeps nothing of
its own.

## Not built yet

- A different model per character: `voices=each` uses one model for all.
- A graphical VN player. The VN script is the contract it would read.
- A view for play in the terminal. There it is the `story` tool's text.
