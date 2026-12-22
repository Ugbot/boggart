# Differential testing against libghostty-vt (BMUX-23)

The native terminal core is ported from Ghostty, so the pinned upstream VT
library is its reference. The differential suite feeds identical byte streams
to both and compares the final grids cell by cell: text and clusters, widths and
wide-pair flags, protection, resolved colours and attributes, hyperlink URIs,
row soft-wrap, scrollback, cursor position, pending wrap and active screen.

## Pieces

| File | Role |
| --- | --- |
| `tools/ghostty/differential_cases.py` | Generates the corpus: conformance transcripts, recorded sessions, seeded fuzz |
| `tools/ghostty/capture_sessions.py` | Records real programs on an 80x24 PTY into `tests/fixtures/vt-sessions/*.bin` |
| `tools/ghostty/capture_differential.py` | Runs the corpus through the oracle; writes, checks, or fuzzes live |
| `tests/fixtures/ghostty-differential.json` | Oracle grids for the corpus (compacted: default blank cells are `0`, trailing blanks dropped) |
| `tests/fixtures/ghostty-differential-known.json` | The divergence ratchet, below |
| `tests/terminal_differential.lua` | CTest suite `terminal_differential`: replays the fixture through the native core |

The corpus has three families:

- **conformance**: 93 esctest-style transcripts, one escape family each (cursor
  movement and clamping, ED/EL/ECH, ICH/DCH/IL/DL, SU/SD and margins, DECOM,
  DECSLRM, tabs, autowrap, save/restore, RIS/DECSTR/DECALN, SGR forms, DECSCA,
  alternate screens, REP, character sets, Unicode width and clusters, invalid
  UTF-8, OSC 8, string and control-sequence recovery). A divergence names the
  sequence family that caused it.
- **session**: byte transcripts from real programs driven by scripted keys:
  vim (scroll, edit, substitute; and a split), less (paging, search), tmux
  (splits, colour, a status line) and htop (one process, restricted columns).
  The recorder uses a scratch HOME and synthetic files, and refuses to save
  output that contains the operator's user, home or host name.
- **fuzz**: 120 seeded streams of text, UTF-8 clusters, C0 controls, CSI, ESC
  and OSC sequences and truncated escapes, cut into random chunks so parser
  state crosses feed boundaries, on small screens so scrolling and wrapping
  happen often.

The CTest suite needs no Zig or oracle; it only reads the fixture. It also
checks that the fixture was captured from the current generator.

## The ratchet

The native core does not yet match the oracle on every case. Rather than skip
those, `ghostty-differential-known.json` records each divergent case with its
first differing path and both values. The suite fails when:

- a case diverges and is not recorded, or diverges differently from the record
  (a regression, or a new difference exposed by a change);
- a recorded case now matches (a fix landed: drop it from the record).

`BOGGART_DIFFERENTIAL_UPDATE=1` rewrites the record from the current core.
Review that diff: in a change that is not a recapture it should only remove
lines.

```sh
BOGGART_HOME=build/testhome/td ./boggart --eval tests/terminal_differential.lua
BOGGART_DIFFERENTIAL_UPDATE=1 BOGGART_HOME=build/testhome/td ./boggart --eval tests/terminal_differential.lua
```

## Capturing and fuzzing

```sh
cmake --build build --target ghostty-oracle      # builds the oracle, then --check's both fixtures
python3 tools/ghostty/capture_sessions.py        # re-record sessions (optional)
python3 tools/ghostty/capture_differential.py --binary build/ghostty-oracle/resize-oracle
python3 tools/ghostty/capture_differential.py --binary build/ghostty-oracle/resize-oracle --fuzz SEED --count 500
```

`--fuzz` generates fresh streams from SEED, runs them through the oracle and
the native core at once with no recorded exceptions, and keeps the streams in
the temporary directory when they diverge. After editing the generator,
recapture the fixture and update the record in the same change.

## State on 2026-12-22

218 cases: 93 conformance, 5 sessions, 120 fuzz. 151 match the oracle exactly,
including every conformance case and all five recorded sessions (vim twice,
less, tmux, htop). 67 diverge and are recorded, all of them fuzz streams.

This suite's first run found, and that change fixed, two rules where the
native core kept a row's soft wrap and Ghostty drops it: an erase to the right
edge (EL 0/2, ECH, ED 0 on the cursor row), and lines moved inside a region
(IL, DL, SD, RI at the top margin, and an SU that cannot scroll into history).
The tmux session diverged only because of the first.

A second pass fixed six more, which cleared the four conformance entries and
13 fuzz streams:

| Rule now matching Ghostty | Case |
| --- | --- |
| DECALN (`ESC # 8`): margins and origin reset, screen filled with `E`, cursor home | `decaln` |
| A C1 control written as UTF-8 (U+0080..U+009F) is dropped, not printed (text measurement agrees) | `c1_8bit_ignored_as_utf8` |
| `CSI ? 7 h/l` leaves a pending wrap alone | `decawm_off` |
| ICH keeps the row's soft wrap (DCH still drops it) | `ich` |
| `CSI <n> u` restores the cursor whatever its parameters (SCORC) | fuzz |
| A print over the top row's continuation does not clear the spacer head of the row already in scrollback | fuzz |

A third pass gave the spacer head left at the right edge, when a wide
character (or a cluster that widens) wraps, the open hyperlink, as Ghostty
does. Eight fuzz streams now match; two moved on to a later divergence (one
of them DEL).

Causes identified so far for the remaining divergences (not all classified):

| Cause | Example case |
| --- | --- |
| DEL (0x7f) in ground state: Ghostty prints it as a cell, native ignores it (as xterm does); matching it is a decision, not a fix | many fuzz streams |

## Not done yet

- **Zero divergence.** The P1 gate requires an empty record; 67 entries remain.
- **vttest and esctest.** Neither is run. vttest is interactive and needs a
  terminal that answers its reports, and esctest drives a live terminal over a
  PTY. Running either against the core needs a PTY host that answers DA, DSR and
  DECRQSS from the core's replies. The conformance family above is written in
  esctest's per-feature style, but it is not esctest.
- **fzf and the Claude Code TUI.** fzf is not installed here, and a recorded
  Claude Code session would carry account and project text into a public
  fixture; both need a recording with scrubbed content.
- **Throughput.** The gate also requires parse throughput at least Ghostty's;
  see [the BMUX-11 baseline](termbench.md#same-machine-ghostty-parse-baseline-bmux-11),
  where the native core is at 0.08–0.48 of it.
