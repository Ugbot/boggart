# Shared Unicode data (BMUX-19)

`src/bunicode.c/h` provides scalar widths, streaming extended grapheme boundaries,
and terminal grapheme widths. The immutable property table is compiled once into
`boggart_unicode`; lookup and segmentation allocate no memory. The table has
122 unique 256-scalar pages and occupies 71,168 bytes.

CLI, Studio and termctl string helpers share this library through CMake.
The native terminal printer uses the separate pinned SDK profile described below.
`src/utf8width.h` retains compatibility names without embedding another table;
`tc_wcwidth` delegates to the same lookup. Terminal build identity includes the
kernel, interface, generated table and cell grapheme pool (57 compiled source/header hashes).

The version is deliberately Unicode **16.0.0**, matching the existing Boggart
width table. `THIRD_PARTY/unicode/manifest.json` records the official source URL
and SHA-256 for every input and conformance fixture. `THIRD_PARTY/unicode-LICENSE`
contains Unicode License V3. Git attributes preserve these exact bytes on Windows.
The generator reads vendored inputs, verifies hashes and reconstructs the
compressed table for every code point before emitting it. Compile-only builds
need neither Python, network access, nor Zig.

```sh
python3 tools/genwidth.py           # regenerate src/bunicode_data.h offline
python3 tools/genwidth.py --check   # verify hashes and reproducible output
python3 tests/genwidth_test.py      # malformed ranges, missing inputs, hash drift
ctest --test-dir build -R '^unicode$' --output-on-failure
```

The native test reads all 1,093 official GraphemeBreakTest cases and checks 2,774
boundaries. It also checks the width of every scalar, invalid values, emoji
selectors/modifiers/flags/ZWJ sequences, Hangul, Indic conjuncts, controls, and
10,000 regional indicators without state overflow. The normal and ASan/UBSan
tests passed. A migration comparison across all 1,114,112 code points found no
width differences from the old shared table.

`bunicode_grapheme_break` implements Unicode 16 UAX #29 GB3–GB13, including InCB
consonant/linker prefixes, extended-pictographic Extend/ZWJ prefixes, and RI parity.
Zero-initialize its state and pass each scalar exactly once; it reports the
boundary before the scalar. A logical end of text is always a boundary. Invalid
scalars force boundaries and occupy one replacement cell. Standard segmentation
does not discard variation selectors.

## Word boundaries (BMUX-332)

`bunicode_word_next` implements Unicode 16 UAX #29 word boundaries, WB1–WB999,
including the WB4 Extend/Format/ZWJ skip, the MidLetter/MidNum lookahead and
lookbehind rules (WB6/7/11/12), the Hebrew quote rules, and RI pairing. It works
on a scalar array: give it a boundary (0 or an earlier result) and it returns
the next one. RI parity restarts at each boundary, so a long run of flags is
linear. Invalid scalars are segments of their own.

Word_Break has 19 classes, more than the packed grapheme table has room for, so
`tools/genwidth.py` also emits `src/bunicode_word_data.h`: one byte per scalar,
with the Word_Break class in the low five bits and an L*/N* General_Category
bit (`BU_WB_ALNUM`). That bit exists because ideographs and many scripts have
Word_Break Other, so the class alone cannot tell a word from punctuation.
`bunicode_word_like` uses it to mark the segments an editor's word motions stop on.

The `unicode` test runs all 1,826 official WordBreakTest cases (8,030
positions) alongside the grapheme cases. Lua gets `sys.word_bounds(s)`, which
returns the 1-based byte start of each segment plus `#s+1`, and a word flag per
segment. Malformed UTF-8 bytes stand alone. The cTUI composer's Alt-B/Alt-F/
Alt-D, Alt-Left/Right and Ctrl-W use it, so "naïve", "can't", "3.5" and
Cyrillic words move as one word, and each ideograph is a word of its own as
UAX #29 specifies.

The vim grammar (`lua/vim.lua`) compares vim's character classes rather than
segments, because `w`/`b`/`e` stop wherever the class changes:
`bunicode_word_class` (Lua `sys.word_class(cp)`) gives 0 for blanks (including
NBSP and the ideographic space), 1 punctuation, 2 word (L*/N*, marks, joiners,
`_`), 3 emoji, and a class each for Hiragana, Katakana, CJK ideographs and
Hangul, as vim's `utf_class` does. So `dw` on "café über" deletes "café ", and
"日本語テキスト" is two words.

## Normalization (BMUX-332)

`src/bunorm.c` implements UAX #15: `bunicode_normalize` produces NFD, NFC, NFKD
or NFKC (full decomposition, canonical ordering, canonical composition, Hangul
arithmetic), and `bunicode_ccc` gives Canonical_Combining_Class.
`tools/genwidth.py` generates `src/bunicode_norm_data.h` from UnicodeData.txt
and CompositionExclusions.txt: a paged class table, one-level decompositions
and the primary composites. The `unicode` test runs every line of
NormalizationTest.txt (all 20 invariants per line) and checks that each scalar
outside its Part 1 is unchanged by all four forms. Lua gets
`sys.normalize(s[, form])` (NFC by default); malformed UTF-8 is an error rather
than being replaced.

## Bidirectional text (BMUX-332)

`src/bubidi.c` implements the Unicode Bidirectional Algorithm (UAX #9) through
rule L2: `bunicode_bidi_levels` resolves paragraphs (P1-P3, each paragraph
separator starts one), explicit embeddings, overrides and isolates to depth
125 (X1-X10), weak and neutral types (W1-W7, N1-N2), paired brackets with
canonical equivalence and the 63-entry BD16 stack (N0), implicit levels
(I1-I2) and L1's separator and trailing-whitespace reset, treating each
paragraph as one line. `bunicode_bidi_reorder` is L2. `bunicode_bidi_class`
and `bunicode_bidi_mirror` (Bidi_Mirroring_Glyph, for L4) read
`src/bunicode_bidi_data.h`, which `tools/genwidth.py` generates from the
pinned DerivedBidiClass.txt (with its `@missing` defaults for unassigned
right-to-left and currency blocks), BidiBrackets.txt and BidiMirroring.txt.
The `unicode` test runs all 770,241 BidiTest.txt cases (every listed paragraph
direction) and all 91,707 BidiCharacterTest.txt cases, comparing levels and
visual order. Lua gets `sys.bidi(s[, "auto"|"ltr"|"rtl"])`, which returns the
level of each scalar, the drawing order and the paragraph level.

The renderers do not call it yet: text is still drawn in logical order, line
breaking does not re-run L1 per wrapped line, and glyphs are not mirrored.
COLRv1 colour glyphs are drawn by `studio/src/fontcolr.c`, which runs the
paint graph FreeType decodes but does not rasterise (every paint format and
composite mode, palette 0, foreground black as FreeType draws COLRv0); see
[colour emoji](terminal-color-emoji.md#colrv1).

The separate terminal width-effect kernel ports selected behavior from the pinned
Ghostty `src/unicode/grapheme.zig`: valid VS16/VS15 request two/one cells; invalid
selectors are consumed but ignored and preserve the prior break state and scalar.
Other nonzero contributions request two cells. Boggart generates the contribution
flag from scalar-zero width, Mc, and the Extend/ZWJ/SpacingMark/V/T break classes.
The scalar policy uses Mn/Me/Cf (except U+00AD), medial/final Jamo and controls as
zero; EAW W/F and default emoji presentation as two; ambiguous characters as one.
This is an explicit Boggart policy, not an assertion that the pinned uucode data
or every Ghostty width matches. An oracle must align Unicode versions and policy
before claiming parity. No uucode source or tables are copied.

`bunicode_grapheme_width` measures the first complete cluster in a scalar slice
and returns its consumed scalar count. It supports unbounded cluster length
without storing the text. A streaming terminal still needs cell ownership for
that text. Native grid wide-pair repair and bounded grapheme storage are now
implemented and used by the native printer and copied Lua snapshots. Mode 2027
defaults on; its legacy mode retains scalar printing and zero-width attachment.
Resize/reflow is BMUX-20. Renderer and string measurement
must switch to cluster units together so text layout agrees with painting.

The shared UTF-8 decoder accepts an explicit end pointer or a NUL-terminated
string. It rejects overlong encodings, surrogates, values beyond U+10FFFF and
truncated sequences, returning U+FFFD with one byte of progress per bad byte.
Explicitly sized strings preserve embedded NUL scalars. This intentionally
replaces the previous decoder's partial-codepoint/opaque-byte fallback.
Scalar string widths saturate at INT_MAX, prefix arithmetic cannot overflow,
and Lua column budgets clamp before conversion to C int. Existing `sys.width`
and `sys.wtake` continue to measure scalar units, matching the current Studio
renderer. A ZWJ emoji still measures four cells there; the explicit grapheme API
measures two. The renderer, native cells and consumers must migrate together.

Initial Unicode integration verification: full serial CTest passed 116/116 (110.93 s); focused normal and ASan/UBSan tests passed 18/18; CLI/Studio parity passed with 31 identical fields, including width and prefix vectors. Generator reproducibility, malformed-input checks and pinned Ghostty attribution passed. (BMUX-19 was then in progress for printer and renderer integration; it has since closed.)

Page ownership integration verification: full serial CTest passed 118/118 (111.43 s), focused normal and ASan/UBSan checks passed 20/20, CLI/Studio parity passed with 31 identical fields, and pinned attribution passed for 40 modules / 26 ported files. Tests exercise copy-on-write, the 64-suffix cap, exact refs after 30,000 mutations and steady memory through history recycling. This checkpoint preceded native printing and copied cluster text.

Native printer and copied-text integration verification: full serial CTest
passed 120/120 (113.95 s); focused normal checks passed 21/21 before the final
REP boundary correction, which the full suite covers; final ASan/UBSan checks
passed 21/21 (15.59 s). CLI/Studio parity passed with 32 identical fields.
Generator reproducibility and four validation tests passed; attribution passed
for 40 modules / 26 ported files; strict C99 warning and diff checks passed.
The original GC-close snapshot probe failed under ASan before the immutable
image change and passed afterward. Compiled identity remains 29 files.
BMUX-19 was then in progress for renderer/measurement agreement; it has since
closed.

## Pinned terminal profile (BMUX-20, 2026-10-13)

`src/btunicode.c/h` now supplies the native printer's widths, grapheme boundaries
and width effects. Its immutable data comes from the actual pinned SDK property
lookup and all 1,620 reachable class/state transitions. The exporter captures
all 1,114,112 code points, then the offline generator checks complete ranges,
class/state encodings and pin/probe identities before compressing the data.
The compiled profile uses 124 unique pages and 80,384 bytes, including indices
and the 8 KiB transition table. Printing allocates nothing for Unicode lookup.

The SDK's locked uucode dependency contains Unicode 18 draft data dated
2026-06-29. This differs from the Unicode 16 policy of `bunicode` and the current
string/rendering helpers. In particular, U+05C8/U+05C9 are combining marks in
the SDK; treating them as new cells caused mixed-script feed snapshots to
diverge before any resize. The profile follows the pinned dependency rather
than claiming a released Unicode 18 standard. Renderer/measurement alignment
landed with BMUX-19. Existing Unicode 16 APIs and their official test vectors
remain unchanged.

`tools/ghostty/probe_unicode_profile.py` builds in an isolated source copy after
verifying all 5,915 SDK archive files. It recomputes the uucode package hash with
`zig fetch` into a separate verification cache and records every dependency-file
SHA256. The dependency lock selects uucode commit
`9d55524551411b493cca41ca06363625d90aff1e`. Normal product builds use checked-in
C data and do not require Zig, Python or network access. The Ghostty, uucode MIT
and Unicode notices accompany the data in `THIRD_PARTY`.

```sh
python3 tools/ghostty/probe_unicode_profile.py \
  --work-root /private/tmp/bmux-unicode-profile \
  --archive /private/tmp/bmux-ghostty-source.tar.gz \
  --global-cache-dir /private/tmp/bmux-zig-global \
  --output tests/fixtures/ghostty-unicode-profile.json
python3 tools/ghostty/unicode_fixture.py --check
python3 tests/ghostty_unicode_profile_test.py
```

The small C-ABI SDK corpus adds combining-mark, legacy attachment and
Indic-linker regressions: 46 cases / 215 snapshots pass. Byte-split tests include
the new marks and linker. The unchanged large corpus matched 76 of 79
snapshots at this checkpoint (the three failures were the final
managed-page-capacity growth step); `terminal_resize_large` now matches all 79. This is a narrower compatibility result, not complete terminal,
renderer or application parity.

Checkpoint verification: normal CLI/Studio builds pass; full serial CTest passes
127/129 in 115.22 s. Failures are the three large compatibility mismatches and
`mining_jobs` foreground_max 135.424 ms against its unchanged 100 ms bound;
an isolated mining rerun passes (0.84 s). The final ASan/UBSan focused run passes
five tests and reproduces the three compatibility mismatches without sanitizer
diagnostics (11.11 s). The profile's four offline guards, unchanged Unicode 16
generator/four guards, six SDK fixture guards, seven compiled harness checks,
four benchmark identity guards, SDK fixture recaptures and strict C11 warning
checks pass. CI and release workflows run the new offline profile checks.
Attribution verifies 44 SDK modules / 32 ported files. This is no timing or
memory improvement claim; the previous benchmark reports describe their own
frozen source identities.
