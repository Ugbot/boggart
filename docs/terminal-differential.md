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
| `tools/ghostty/minimize_divergence.py` | Shrinks a divergent case to the shortest stream that still diverges; `--strip-del` sorts out the DEL class |
| `tests/fixtures/ghostty-differential.json` | Oracle grids for the corpus (compacted: default blank cells are `0`, trailing blanks dropped) |
| `tests/fixtures/ghostty-differential-known.json` | The divergence ratchet, below |
| `tests/terminal_differential.lua` | CTest suite `terminal_differential`: replays the fixture through the native core |

The corpus has three families:

- **conformance**: 119 esctest-style transcripts, one escape family each (cursor
  movement and clamping, ED/EL/ECH, ICH/DCH/IL/DL, SU/SD and margins, DECOM,
  DECSLRM, tabs, autowrap, save/restore, RIS/DECSTR/DECALN, SGR forms, DECSCA,
  alternate screens, REP, character sets, Unicode width and clusters, invalid
  UTF-8, OSC 8, string and control-sequence recovery), the last 26 of them one
  rule each that a fuzz stream exposed. A divergence names the sequence family
  that caused it.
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

A fuzz stream that diverges is a few hundred bytes of noise. Shrink it first:

```sh
python3 tools/ghostty/minimize_divergence.py --binary build/ghostty-oracle/resize-oracle fuzz_20261222_003
python3 tools/ghostty/minimize_divergence.py --binary build/ghostty-oracle/resize-oracle --all --strip-del
```

It joins the feeds, then drops byte ranges (halves down to single bytes)
while any divergence remains, batching each round's candidates through the
oracle and one native run. With `--strip-del` a case that matches once its
0x7f bytes are gone is reported as the DEL class, and the others are
minimised without DEL so they cannot drift back into it. The minimiser keeps
any divergence, not the recorded one, so a short result may show a different
rule from the one first recorded; check it with the oracle before acting on it.

## State on 2026-12-22

244 cases: 119 conformance, 5 sessions, 120 fuzz. 215 match the oracle exactly,
including every conformance case and all five recorded sessions (vim twice,
less, tmux, htop). 29 diverge and are recorded, all of them fuzz streams, and
all of them for one reason: DEL (below).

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

A fourth pass (BMUX-23 wave 10) minimised every remaining stream and fixed
each rule that was not DEL. 38 fuzz streams now match; each rule also has its
own conformance case, which fails on the previous core:

| Rule now matching Ghostty | Conformance case |
| --- | --- |
| `CSI ; n u` (any parameters) is SCORC | `scorc_ignores_params` |
| An explicit 0 makes IL, DL, SU, SD, DCH, CHT, CBT, HPR and VPR do nothing (ICH and ECH still treat it as 1) | `*_zero_count` |
| SU, SD, HT, CHT, CBT and RI at the top margin keep a pending wrap | `su_sd_keep_pending_wrap`, `tab_keeps_pending_wrap`, `cbt_keeps_pending_wrap`, `ri_at_top_keeps_pending_wrap` |
| An autowrap marks the row wrapped only from the last column, and lands on the left margin | `pending_wrap_off_edge_no_row_wrap` |
| A raw C1 byte outside ground runs as ESC + (byte - 0x40): `ESC 0x96` is SPA, `0x8d` is RI | `c1_byte_after_esc` |
| DECRC/SCORC leave an open OSC 8 link open | `osc8_survives_decrc` |
| The half of a wide glyph a print breaks is blanked with the pen's background only | `wide_overwrite_blank_has_bg_only` |
| The previous row's spacer head goes only when a print breaks the wide glyph under it (not wide over wide), and keeps its style | `wide_over_wide_keeps_spacer_head` |
| A spacer head carries the cursor's protection | `spacer_head_protected` |
| EL, ED, ICH and DECALN stay in their row; only ECH and DCH clear the previous row's spacer head | `el_keeps_previous_spacer_head`, `ich_keeps_previous_spacer_head`, `decaln_keeps_scrollback_spacer_head` |
| ECH, EL and DCH that end a soft wrap erase the spacer head at the edge, not just unflag it | `ech_clears_spacer_head`, `dch_clears_spacer_head` |
| A scroll region starting at the top row feeds scrollback on the primary screen even with a bottom margin | `region_from_top_feeds_scrollback` |
| `CSI ? 1049 l` restores the cursor even from the primary screen; `h` saves and clears every time, and a first switch clears without the pen's background | `alt_1049_reset_restores_on_primary`, `alt_1049_clear_without_pen_bg` |
| CUU/CUD stop at a margin only from its side; CUB and BS stop only at column 0 (no reverse wrap) | `cursor_motion_margin_sides` |
| CHA, HPA, HPR, VPR go through setCursorPos (origin offset applies again; HPR/VPR clamp to the screen) | `cha_hpr_vpr_origin_offset` |
| Insert mode makes room only when the glyph ends before the last column, and before a wide glyph wraps | `insert_mode_wide_at_edge` |

The one class left:

| Cause | Cases |
| --- | --- |
| DEL (0x7f) in ground state: Ghostty prints it as a cell, native ignores it (as xterm does) | all 29 recorded |

Every recorded stream matches once its DEL bytes are removed
(`minimize_divergence.py --all --strip-del`), and a trial build that prints
DEL in ground matched all 244 cases. Whether to do that is a product decision,
not a fix, so the core still ignores DEL.

Fresh seeds of the same generator (1,200 streams, DEL removed, run through
the oracle and the core) still find differences outside the committed corpus:

| Difference | Example (columns x rows, stream) |
| --- | --- |
| A cluster that widens (VS16, a second regional indicator) writes its new spacer tail, and a head moved by the wrap, with the cursor's pen and link; native keeps the glyph's own | 8x3 `0 CSI 7m U+FE0F` |
| OSC 8 URIs: Ghostty keeps any non-empty string, native accepts only RFC 3986 URIs (BMUX-17's validation) | 8x3 `OSC 8;;h BEL x` |
| Reverse wrap (modes 45 and 1045) is not implemented | not in the generator |

The first is code work (the page keeps a tail's style equal to its head's).
The second is a decision: grid parity against keeping validated links.

## Not done yet

- **Zero divergence.** The P1 gate requires an empty record; 29 entries remain,
  all of them DEL (above).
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
