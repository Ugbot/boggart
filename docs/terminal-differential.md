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
| `tools/ghostty/capture_claude.py` | Records the Claude Code TUI there, offline and with invented content |
| `tools/ghostty/capture_differential.py` | Runs the corpus through the oracle; writes, checks, or fuzzes live |
| `tools/ghostty/minimize_divergence.py` | Shrinks a divergent case to the shortest stream that still diverges; `--strip-del` sorts out the DEL class |
| `tests/fixtures/ghostty-differential.json` | Oracle grids for the corpus (compacted: default blank cells are `0`, trailing blanks dropped) |
| `tests/fixtures/ghostty-differential-known.json` | The divergence ratchet, below |
| `tests/terminal_differential.lua` | CTest suite `terminal_differential`: replays the fixture through the native core |

The corpus has three families:

- **conformance**: 172 esctest-style transcripts, one escape family each (cursor
  movement and clamping, ED/EL/ECH, ICH/DCH/IL/DL, SU/SD and margins, DECOM,
  DECSLRM, tabs, autowrap, save/restore, RIS/DECSTR/DECALN, SGR forms, DECSCA,
  alternate screens, REP, character sets, Unicode width and clusters, invalid
  UTF-8, OSC 8, string and control-sequence recovery), the later ones one
  rule each that a fuzz stream exposed or a change added. A divergence names the sequence family
  that caused it.
- **session**: byte transcripts from real programs driven by scripted keys:
  vim (scroll, edit, substitute; and a split), less (paging, search), tmux
  (splits, colour, a status line), htop (one process, restricted columns), fzf
  (filter, multi-select, preview, paging) and the Claude Code TUI (a prompt, two
  file reads, an edit with its diff, a streamed answer with a list, a table and
  code, the command menu).
  The recorder uses a scratch HOME and synthetic files, and refuses to save
  output that contains the operator's user, home or host name.
- **fuzz**: 120 seeded streams of text, UTF-8 clusters, C0 controls, CSI, ESC
  and OSC sequences and truncated escapes, cut into random chunks so parser
  state crosses feed boundaries, on small screens so scrolling and wrapping
  happen often.

The Claude Code session has a recorder of its own. The program talks to a
stand-in for the Messages API inside the recorder, which plays fixed answers, with
a made-up key, a scratch HOME and two invented files; macOS's sandbox keeps it
from the network beyond the machine, the operator's home and the keychain. The
recorder stops before the exit message, which names the session, and refuses
output with a path, a user, home or host name, or a session id in it. Read a new
recording in full before committing it all the same (`--print`).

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
python3 tools/ghostty/capture_claude.py          # the Claude Code one (macOS)
python3 tools/ghostty/capture_differential.py --binary build/ghostty-oracle/resize-oracle
python3 tools/ghostty/capture_differential.py --binary build/ghostty-oracle/resize-oracle --fuzz SEED --count 500
```

`--fuzz` generates fresh streams from SEED, runs them through the oracle and
the native core at once with no recorded exceptions, and keeps the streams in
the temporary directory when they diverge. Its vocabulary is wider than the
committed corpus's (reverse wrap, margins, clusters that widen) and leaves out
DEL, which is known to differ (below) and would end every search. After editing the generator,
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

## State on 2026-12-31

317 cases: 190 conformance, 7 sessions, 120 fuzz. 288 match the oracle exactly,
including every conformance case and all seven recorded sessions (vim twice,
less, tmux, htop, fzf 0.77.0, Claude Code 2.1.358). 29 diverge and are recorded,
all of them fuzz streams, and all of them for one reason: DEL (below).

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
| CUU/CUD stop at a margin only from its side; CUB and BS stop only at column 0 (without reverse wrap) | `cursor_motion_margin_sides` |
| CHA, HPA, HPR, VPR go through setCursorPos (origin offset applies again; HPR/VPR clamp to the screen) | `cha_hpr_vpr_origin_offset` |
| Insert mode makes room only when the glyph ends before the last column, and before a wide glyph wraps | `insert_mode_wide_at_edge` |

A fifth pass ported reverse wrap and gave the two halves of a wide glyph their
own pen:

| Rule now matching Ghostty | Conformance case |
| --- | --- |
| A cluster that widens (VS16, a second regional indicator) writes its new spacer tail, a head moved by the wrap, and the spacer head it leaves with the cursor's pen, link and protection; copies, scrolls and reflow keep the halves apart | `widen_*` |
| A cluster that narrows (VS15) leaves the tail as a blank with its own pen and link, and the previous row's spacer head alone | `narrow_*` |
| Reverse wrap: `CSI ? 45 h` takes CUB and BS back over soft wraps, `CSI ? 1045 h` over any row and round to the bottom; both need DECAWM, answer DECRQM and are reset by RIS and DECSTR | `reverse_wrap_*` |
| Every EL and ED ends a pending wrap | `el_left_clears_pending_wrap`, `ed_above_clears_pending_wrap`, `ed_all_clears_pending_wrap` |
| EL 1 and ED 1 from the last column keep the row's soft wrap | `el_left_full_row_keeps_wrap`, `ed_above_full_row_keeps_wrap` |
| CNL and CPL return to the left margin, as CR does | `cnl_cpl_left_margin` |
| At column 0 a mark joins nothing, even with a pending wrap that CBT carried there | `cbt_to_column_0_joins_nothing` |

A sixth pass fuzzed 180,000 fresh streams of the live generator and settled what
they found. The function is the one in Ghostty's source that has the rule:

| Rule now matching Ghostty | Ghostty function | Conformance case |
| --- | --- | --- |
| Lines that move inside side margins and take half of a wide glyph along: both halves become blanks that keep their own style, link and protection. A spacer head at the right edge stays only while its row is outside the move | `Terminal.rowWillBeShifted` | `margin_*` |
| A print, ECH or DCH in columns 0 and 1 clears the spacer head above only when its row really continues that one. Rows now know that (`continued`), and lose it when they are moved or cleared | `Screen.splitCellBoundary`, `Terminal.printWrap`, `Screen.cursorResetWrap` | `ech_keeps_stray_spacer_head`, `dch_keeps_stray_spacer_head`, `ech_after_el_clears_spacer_head` |
| `CSI 3 J` on the alternate screen leaves the primary screen's scrollback alone | `Terminal.eraseDisplay` | `alt_ed_scrollback_keeps_primary` |
| The clear that comes with `CSI ? 1047 l`, and with `CSI ? 1049 h` on a screen already shown, ends a pending wrap, as ED 2 does | `Terminal.switchScreenMode` | `alt_1049_again_ends_pending_wrap`, `alt_1047_reset_ends_pending_wrap`, `alt_1049_carries_pending_wrap` |
| An ED that spares protected cells keeps the soft wrap of the rows it empties | `Screen.clearRows` | `ed_protected_keeps_wrap`, `ed_above_protected_keeps_wrap`, `ed_home_protected_ends_wrap` |
| A glyph that widens keeps a pending wrap that CBT carried to it | `Terminal.print` | `widen_keeps_carried_pending_wrap` |

The last 50,000 of those streams (seeds 31125001 to 31125020, 2,500 each) ran on
the core as it is now and found nothing but the decisions below, which the live
generator does not make.

## Differences that are decisions

The recorded class is DEL (0x7f) in ground state: Ghostty prints it as a cell,
native ignores it, as xterm does. It is behind all 29 entries. Every recorded
stream matches once its DEL bytes are removed (`minimize_divergence.py --all
--strip-del`), and a trial build that prints DEL in ground matched all 244 cases
of the corpus of the day. The core ignores DEL on purpose (decided 2026-12-28), so
these entries stay in the record.

The others are not in the corpus. The live generator leaves them out, or every
search would end on them:

| Difference | Why it stays |
| --- | --- |
| OSC 8 URIs: Ghostty keeps any non-empty string, native only RFC 3986 URIs, as in 8x3 `OSC 8;;h BEL x` | BMUX-17's validation |
| `CSI 22 J` on the alternate screen: Ghostty's `PageList.scrollClear` puts the text in that screen's scrollback, native keeps none | That screen is made with no scrollback, and `Terminal.index` says of such rows that they are never visible and are pruned later. Nobody could scroll to them |
| `CSI ? 1049 r` on an alternate screen that `CSI ? 47 h` or `1047 h` entered: Ghostty goes back to the primary screen, native stays | Ghostty keeps one flag for each mode number, so it restores a 1049 that was never set. The three numbers show one screen; xterm keeps one state for them, and so does native |
| The background of a first `CSI ? 1049 h`: Ghostty clears with the pen the alternate screen had when it was last left, native without a background | The colour is some other program's. A program that sets none would start on it |
| ECH that starts on the second half of a wide glyph protected by SPA: Ghostty erases the glyph, native leaves protected text whole | A TODO in `Terminal.eraseChars` says its own result "isn't actually correct" with protected cells |
| A wide glyph that wraps from right of the side margins into a region two columns wide: Ghostty still goes by the edge it had before the wrap, so the next glyph is printed outside the region | xterm looks at the margins again after a wrap, and so does native |

## esctest and vttest

`tools/conformance/host.lua` runs a program on a PTY whose other end is the
native core: its output is parsed in C and the core's own answers (DA, DSR,
DECRQSS, DECRQM, XTWINOPS, DECRQCRA) go back to it as input. The suite
`conformance_host` checks that with a shell script and always runs. The two
programs are not in this repository, so the suites that run them are opt-in and
exit 77 (skipped) without a checkout:

```sh
tools/conformance/fetch.sh /some/dir     # pinned commits (pins.txt); builds vttest
BOGGART_CONFORMANCE_DIR=/some/dir ctest --test-dir build -R conformance_
```

`cmake -DBOGGART_CONFORMANCE_DIR=...` makes that permanent for a build
directory. A checkout at another commit is skipped too.

- **esctest** (`conformance_esctest`) reads the screen with DECRQCRA, which a
  program may use only when the host allows it (`terminal:checksum_policy`).
  Its ideal is xterm at VT level 4, and `tests/fixtures/esctest-known.txt`
  records every test that fails (`fail`) or waits for an answer that never comes
  (`silent`, not run). The suite fails when a test joins or leaves the record.
  At this pin 415 of 640 tests pass or are xterm's own known bugs, 111 fail and
  114 are silent. The record falls into: controls Ghostty does not have either
  (the rectangle operations DECCRA, DECFRA, DECERA, DECSERA, DECCARA and
  DECRARA, columns DECIC and DECDC, DECBI and DECFI, the DEC-only DSRs and
  XTREPORTSGR, which many SGR tests read with); window operations and title
  reports, refused on purpose; answers that name another
  terminal (DA1, DA2, modes DECRQM reports as unknown); Ghostty's rules (CUB
  and BS pass a left margin, CHA, HPR and VPR honour origin mode, `#fff` in OSC 4
  and 10-12 is scaled to white where xterm pads it with zeros); colour spaces
  (CIE, TekHVC, `rgbi:`) and the special colours of OSC 5 and 105, which the core
  does not have; and DECCOLM (modes 3 and 40), which Ghostty has and the core does
  not.
- **vttest** (`conformance_vttest`) is driven by a script that waits for each
  prompt and presses RETURN. Its cursor movement, screen feature and
  insert/delete pages are compared with `tests/fixtures/vttest-screens.txt`,
  which was read against what each page says it should look like. Its DSR, DA,
  secondary DA and DECRQSS (SGR, DECSTBM) pages must show the answer and
  vttest's own approval. vttest reads answers with 100 ms sleeps, so the script
  asks again when a busy machine missed one. The character set, double size,
  keyboard, VT52 and colour menus are not scripted.

`BOGGART_CONFORMANCE_UPDATE=1` rewrites either record. Review that diff: a line
may leave the esctest record freely, but one that joins it is a regression or
needs a reason, and a changed vttest page has to be read again.

## Throughput

The gate also requires parse throughput at least Ghostty's. The native core is at
1.08 to 1.36 times it on Apple silicon; see
[the BMUX-11 baseline](termbench.md#same-machine-ghostty-parse-baseline-bmux-11).

## Not done yet

- **Zero divergence.** The P1 gate asks for an empty record. 29 entries remain,
  all of them the deliberate DEL difference (above), so the record will not
  become empty; no other recorded stream diverges.
- **DECCOLM** (modes 3 and 40, 80/132 columns): Ghostty has it and the core does
  not. It resizes the grid, which here belongs to the host's layout.
