#!/usr/bin/env python3
"""Generate the shared C Unicode table from hash-pinned official UCD inputs.

python3 tools/genwidth.py          # regenerate src/bunicode_data.h,
                                   # src/bunicode_word_data.h,
                                   # src/bunicode_norm_data.h and
                                   # src/bunicode_bidi_data.h offline
python3 tools/genwidth.py --check  # fail on data/license drift or stale output

Builds compile the checked-in result and never run Python or fetch data.
Data copyright Unicode, Inc.; see THIRD_PARTY/unicode-LICENSE (License V3).
"""
import argparse
from array import array
import hashlib
import json
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
VERSION = "16.0.0"
LIMIT = 0x110000
FILES = {
    "EastAsianWidth.txt", "DerivedCoreProperties.txt", "UnicodeData.txt",
    "CompositionExclusions.txt", "NormalizationTest.txt",
    "emoji/emoji-data.txt", "emoji/emoji-variation-sequences.txt",
    "auxiliary/GraphemeBreakProperty.txt", "auxiliary/GraphemeBreakTest.txt",
    "auxiliary/WordBreakProperty.txt", "auxiliary/WordBreakTest.txt",
    "extracted/DerivedBidiClass.txt", "BidiBrackets.txt", "BidiMirroring.txt",
    "BidiTest.txt", "BidiCharacterTest.txt",
}
# Public bit layout and enum order in src/bunicode.h.
GCB = {name: i for i, name in enumerate((
    "Other", "CR", "LF", "Control", "Extend", "ZWJ", "Regional_Indicator",
    "Prepend", "SpacingMark", "L", "V", "T", "LV", "LVT"))}
INCB = {"None": 0, "Consonant": 1, "Extend": 2, "Linker": 3}
# Word_Break enum order in src/bunicode.h (UAX #29 section 4.1).
WB = {name: i for i, name in enumerate((
    "Other", "CR", "LF", "Newline", "Extend", "ZWJ", "Regional_Indicator",
    "Format", "Katakana", "Hebrew_Letter", "ALetter", "Single_Quote",
    "Double_Quote", "MidNumLet", "MidLetter", "MidNum", "Numeric",
    "ExtendNumLet", "WSegSpace"))}
# Bidi_Class enum order in src/bunicode.h (UAX #9 table 4); short names as
# DerivedBidiClass.txt lists them, long names as its @missing lines do.
BIDI = {name: i for i, name in enumerate((
    "L", "R", "AL", "EN", "ES", "ET", "AN", "CS", "NSM", "BN", "B", "S", "WS", "ON",
    "LRE", "LRO", "RLE", "RLO", "PDF", "LRI", "RLI", "FSI", "PDI"))}
BIDI_LONG = dict(zip((
    "Left_To_Right", "Right_To_Left", "Arabic_Letter", "European_Number",
    "European_Separator", "European_Terminator", "Arabic_Number", "Common_Separator",
    "Nonspacing_Mark", "Boundary_Neutral", "Paragraph_Separator", "Segment_Separator",
    "White_Space", "Other_Neutral", "Left_To_Right_Embedding", "Left_To_Right_Override",
    "Right_To_Left_Embedding", "Right_To_Left_Override", "Pop_Directional_Format",
    "Left_To_Right_Isolate", "Right_To_Left_Isolate", "First_Strong_Isolate",
    "Pop_Directional_Isolate"), BIDI.values()))
# Above the 5-bit Word_Break value: General_Category L* or N*. Word
# navigation needs it because ideographs and many scripts are WB Other.
WB_ALNUM = 0x20


def sha256(path):
    return hashlib.sha256(path.read_bytes()).hexdigest()


def verify(data_root=ROOT / "THIRD_PARTY/unicode"):
    manifest = json.loads((data_root / "manifest.json").read_text())
    if manifest["version"] != VERSION:
        raise ValueError("Unicode version must be " + VERSION)
    expected = {VERSION + "/" + name for name in FILES}
    paths = [item["path"] for item in manifest["files"]]
    if set(paths) != expected or len(paths) != len(expected):
        raise ValueError("manifest must list each required Unicode input exactly once")
    for item in manifest["files"]:
        if item["source"] != "https://www.unicode.org/Public/" + item["path"].replace(VERSION + "/", VERSION + "/ucd/", 1):
            raise ValueError("unexpected Unicode source: " + item["path"])
        if sha256(data_root / item["path"]) != item["sha256"]:
            raise ValueError("Unicode input hash mismatch: " + item["path"])
    license_path = data_root.parent / "unicode-LICENSE"
    if manifest["license_file"] != "THIRD_PARTY/unicode-LICENSE" or sha256(license_path) != manifest["license_sha256"]:
        raise ValueError("Unicode license hash mismatch")
    return manifest


def records(path):
    for number, line in enumerate(path.read_text(encoding="utf-8").splitlines(), 1):
        line = line.split("#", 1)[0].strip()
        if line:
            yield number, [field.strip() for field in line.split(";")]


def span(field):
    ends = field.split("..")
    lo, hi = int(ends[0], 16), int(ends[-1], 16)
    if len(ends) > 2 or not 0 <= lo <= hi < LIMIT:
        raise ValueError("invalid Unicode range: " + field)
    return range(lo, hi + 1)


def categories(path, codes=None):
    result = bytearray(LIMIT)
    # By default only categories affecting width need to be retained.
    if codes is None:
        codes = {"Mn": 1, "Me": 1, "Cf": 1, "Mc": 2}
    pending = None
    for number, fields in records(path):
        cp = int(fields[0], 16)
        if not 0 <= cp < LIMIT:
            raise ValueError("UnicodeData scalar out of range")
        name, category = fields[1:3]
        value = codes.get(category, 0)
        if name.endswith(", First>"):
            if pending is not None:
                raise ValueError("nested UnicodeData First")
            pending = (cp, category, name[:-8])
        elif name.endswith(", Last>"):
            if pending is None or pending[1:] != (category, name[:-7]) or pending[0] > cp:
                raise ValueError("unmatched UnicodeData Last on line " + str(number))
            result[pending[0]:cp + 1] = bytes([value]) * (cp - pending[0] + 1)
            pending = None
        else:
            if pending is not None:
                raise ValueError("missing UnicodeData Last")
            result[cp] = value
    if pending is not None:
        raise ValueError("missing UnicodeData Last")
    return result


def properties(data_root):
    root = data_root / VERSION
    cat = categories(root / "UnicodeData.txt")
    gcb, incb, emoji = bytearray(LIMIT), bytearray(LIMIT), bytearray(LIMIT)
    wide, vs_base = bytearray(LIMIT), bytearray(LIMIT)
    for _, fields in records(root / "EastAsianWidth.txt"):
        if fields[1] in ("W", "F"):
            for cp in span(fields[0]):
                wide[cp] = 1
    for _, fields in records(root / "auxiliary/GraphemeBreakProperty.txt"):
        value = GCB[fields[1]]
        for cp in span(fields[0]):
            gcb[cp] = value
    for _, fields in records(root / "DerivedCoreProperties.txt"):
        if fields[1] == "InCB":
            value = INCB[fields[2]]
            for cp in span(fields[0]):
                incb[cp] = value
    for _, fields in records(root / "emoji/emoji-data.txt"):
        bit = {"Extended_Pictographic": 1, "Emoji_Presentation": 2}.get(fields[1], 0)
        if bit:
            for cp in span(fields[0]):
                emoji[cp] |= bit
    for _, fields in records(root / "emoji/emoji-variation-sequences.txt"):
        cps = [int(v, 16) for v in fields[0].split()]
        if len(cps) != 2 or cps[1] not in (0xFE0E, 0xFE0F) or not 0 <= cps[0] < LIMIT:
            raise ValueError("invalid emoji variation sequence")
        vs_base[cps[0]] = 1
    result = array("H")
    cluster_zero_classes = {GCB[name] for name in ("Extend", "ZWJ", "SpacingMark", "V", "T")}
    for cp in range(LIMIT):
        zero = (cat[cp] == 1 and cp != 0xAD) or 0x1160 <= cp < 0x1200 or cp < 0x20 or 0x7F <= cp < 0xA0
        width = 0 if zero else 2 if wide[cp] or emoji[cp] & 2 else 1
        # Invalid scalars are printable replacement cells, not table lookups.
        if 0xD800 <= cp <= 0xDFFF:
            width = 1
        zero_in_cluster = zero or cat[cp] == 2 or gcb[cp] in cluster_zero_classes
        value = width | gcb[cp] << 2 | incb[cp] << 6 | emoji[cp] << 8 | vs_base[cp] << 10 | int(zero_in_cluster) << 11
        result.append(value)
    return result


def word_properties(data_root):
    root = data_root / VERSION
    alnum = {c: 1 for c in ("Lu", "Ll", "Lt", "Lm", "Lo", "Nd", "Nl", "No")}
    cat = categories(root / "UnicodeData.txt", alnum)
    result = bytearray(LIMIT)
    for _, fields in records(root / "auxiliary/WordBreakProperty.txt"):
        value = WB[fields[1]]
        for cp in span(fields[0]):
            result[cp] = value
    for cp in range(LIMIT):
        if cat[cp]:
            result[cp] |= WB_ALNUM
    return result


def compress(values):
    page_map, pages, index = {}, [], []
    for start in range(0, LIMIT, 256):
        page = tuple(values[start:start + 256])
        if page not in page_map:
            page_map[page] = len(pages)
            pages.append(page)
        index.append(page_map[page])
    if len(pages) > 65536:
        raise ValueError("page index exceeds uint16_t")
    # Verify the compressed lookup exhaustively before writing any output.
    for cp, expected in enumerate(values):
        if pages[index[cp >> 8]][cp & 255] != expected:
            raise ValueError("table reconstruction mismatch")
    return pages, index


def header(data_root, guard, prefix, ctype, size, digits, pages, index, purpose):
    out = ["/* Generated by tools/genwidth.py; do not edit." + (" " + purpose if purpose else ""),
           " * Unicode " + VERSION + "; Copyright Unicode, Inc.",
           " * SPDX-License-Identifier: Unicode-3.0; see THIRD_PARTY/unicode-LICENSE.",
           " * Inputs and SHA-256 hashes: THIRD_PARTY/unicode/manifest.json.",
           " * " + str(len(pages)) + " unique 256-scalar pages; " + str(2 * len(index) + size * 256 * len(pages)) + " table bytes.",
           " */", "#ifndef " + guard, "#define " + guard, "#include <stdint.h>",
           "/* Manifest SHA-256: " + sha256(data_root / "manifest.json") + " */",
           "static const uint16_t " + prefix + "_page_index[] = {"]
    for start in range(0, len(index), 16):
        out.append("  " + ", ".join(str(v) for v in index[start:start + 16]) + ",")
    out += ["};", "static const " + ctype + " " + prefix + "_pages[][256] = {"]
    for page in pages:
        out.append("  {")
        for start in range(0, 256, 16):
            out.append("    " + ", ".join(("0x%0" + str(digits) + "x") % v for v in page[start:start + 16]) + ",")
        out.append("  },")
    out += ["};", "#endif", ""]
    return "\n".join(out)


def generate_word(data_root=ROOT / "THIRD_PARTY/unicode"):
    verify(data_root)
    pages, index = compress(word_properties(data_root))
    return header(data_root, "BOGGART_BUNICODE_WORD_DATA_H", "bunicode_word", "uint8_t", 1, 2,
                  pages, index, "Word_Break + alnum.")


def normalization(data_root):
    """Canonical_Combining_Class, one-level decompositions and the primary
    composites (UAX #15). Hangul syllables are algorithmic and not listed."""
    root = data_root / VERSION
    ccc = bytearray(LIMIT)
    decompositions = {}
    for number, fields in records(root / "UnicodeData.txt"):
        cp = int(fields[0], 16)
        ccc[cp] = int(fields[3])
        mapping = fields[5].split()
        if not mapping:
            continue
        compat = mapping[0].startswith("<")
        if compat:
            mapping = mapping[1:]
        if not mapping or len(mapping) > 31:
            raise ValueError("bad decomposition at UnicodeData.txt line %d" % number)
        decompositions[cp] = (compat, [int(m, 16) for m in mapping])
    excluded = set()
    for _, fields in records(root / "CompositionExclusions.txt"):
        excluded.update(span(fields[0]))
    compositions = []
    for cp, (compat, mapping) in decompositions.items():
        # Full_Composition_Exclusion: listed, singletons, non-starter decompositions
        if compat or len(mapping) != 2 or cp in excluded or ccc[cp] or ccc[mapping[0]]:
            continue
        compositions.append((mapping[0], mapping[1], cp))
    compositions.sort()
    pairs = [(a, b) for a, b, _ in compositions]
    if len(set(pairs)) != len(pairs):
        raise ValueError("ambiguous canonical composition")
    return ccc, decompositions, compositions


def generate_norm(data_root=ROOT / "THIRD_PARTY/unicode"):
    verify(data_root)
    ccc, decompositions, compositions = normalization(data_root)
    pages, index = compress(ccc)
    out = header(data_root, "BOGGART_BUNICODE_NORM_DATA_H", "bunicode_ccc", "uint8_t", 1, 2,
                 pages, index, "Canonical_Combining_Class and normalization mappings.")
    out = out[:-len("#endif\n")]
    pool, lines = [], []
    for cp in sorted(decompositions):
        compat, mapping = decompositions[cp]
        lines.append("  {0x%05x, %d, %d, %d}," % (cp, len(pool), len(mapping), compat))
        pool.extend(mapping)
    if len(pool) > 65535:
        raise ValueError("decomposition pool exceeds uint16_t")
    out += "/* One level of each decomposition, by scalar; a mapping may decompose further. */\n"
    out += "static const struct { uint32_t cp; uint16_t offset; uint8_t length, compat; } bunicode_decompositions[] = {\n"
    out += "\n".join(lines) + "\n};\n"
    out += "static const uint32_t bunicode_decomposition_pool[] = {\n"
    for start in range(0, len(pool), 8):
        out += "  " + ", ".join("0x%05x" % v for v in pool[start:start + 8]) + ",\n"
    out += "};\n"
    out += "/* Primary composites by (first, second). */\n"
    out += "static const struct { uint32_t first, second, composite; } bunicode_compositions[] = {\n"
    out += "\n".join("  {0x%05x, 0x%05x, 0x%05x}," % c for c in compositions) + "\n};\n"
    out += "#endif\n"
    return out


def bidi(data_root):
    """Bidi_Class for every scalar, the paired brackets with a matching key,
    and Bidi_Mirroring_Glyph."""
    root = data_root / VERSION
    path = root / "extracted/DerivedBidiClass.txt"
    classes = bytearray(LIMIT)
    # Unassigned scalars in right-to-left and currency blocks default to R,
    # AL or ET; the file states those defaults only as @missing comments,
    # later lines overriding earlier ones.
    for line in path.read_text(encoding="utf-8").splitlines():
        if line.startswith("# @missing:"):
            fields = [f.strip() for f in line[len("# @missing:"):].split(";")]
            value = BIDI_LONG[fields[1]]
            for cp in span(fields[0]):
                classes[cp] = value
    for _, fields in records(path):
        value = BIDI[fields[1]]
        for cp in span(fields[0]):
            classes[cp] = value
    brackets = {}
    for _, fields in records(root / "BidiBrackets.txt"):
        cp, pair, kind = int(fields[0], 16), int(fields[1], 16), fields[2]
        if kind not in ("o", "c") or classes[cp] != BIDI["ON"]:
            raise ValueError("bad paired bracket U+%04X" % cp)
        brackets[cp] = (pair, kind)
    # BD16 matches brackets up to canonical equivalence (U+2329 and U+3008
    # both open the pair U+232A/U+3009), so each bracket carries the
    # canonical form of its opening bracket as the key to compare.
    _, decompositions, _ = normalization(data_root)
    def canonical(cp):
        compat, mapping = decompositions.get(cp, (True, None))
        return mapping[0] if not compat and len(mapping) == 1 else cp
    table = []
    for cp in sorted(brackets):
        pair, kind = brackets[cp]
        if brackets.get(pair, (None, None))[0] != cp:
            raise ValueError("unpaired bracket U+%04X" % cp)
        opener = cp if kind == "o" else pair
        table.append((cp, canonical(opener), 1 if kind == "o" else 2))
    mirrors = []
    for _, fields in records(root / "BidiMirroring.txt"):
        mirrors.append((int(fields[0], 16), int(fields[1], 16)))
    mirrors.sort()
    return classes, table, mirrors


def generate_bidi(data_root=ROOT / "THIRD_PARTY/unicode"):
    verify(data_root)
    classes, brackets, mirrors = bidi(data_root)
    pages, index = compress(classes)
    out = header(data_root, "BOGGART_BUNICODE_BIDI_DATA_H", "bunicode_bidi", "uint8_t", 1, 2,
                 pages, index, "Bidi_Class, paired brackets, mirroring.")
    out = out[:-len("#endif\n")]
    out += "/* Bidi_Paired_Bracket by scalar: key is the canonical opening bracket; type 1 open, 2 close. */\n"
    out += "static const struct { uint32_t cp, key; uint8_t type; } bunicode_bidi_brackets[] = {\n"
    out += "\n".join("  {0x%05x, 0x%05x, %d}," % b for b in brackets) + "\n};\n"
    out += "/* Bidi_Mirroring_Glyph by scalar. */\n"
    out += "static const struct { uint32_t cp, mirror; } bunicode_bidi_mirrors[] = {\n"
    out += "\n".join("  {0x%05x, 0x%05x}," % m for m in mirrors) + "\n};\n"
    out += "#endif\n"
    return out


def generate(data_root=ROOT / "THIRD_PARTY/unicode"):
    verify(data_root)
    values = properties(data_root)
    pages, index = compress(values)
    return header(data_root, "BOGGART_BUNICODE_DATA_H", "bunicode", "uint16_t", 2, 3, pages, index, "")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--check", action="store_true")
    parser.add_argument("--output", type=Path, default=ROOT / "src/bunicode_data.h")
    parser.add_argument("--word-output", type=Path, default=ROOT / "src/bunicode_word_data.h")
    parser.add_argument("--norm-output", type=Path, default=ROOT / "src/bunicode_norm_data.h")
    parser.add_argument("--bidi-output", type=Path, default=ROOT / "src/bunicode_bidi_data.h")
    parser.add_argument("--data-dir", type=Path, default=ROOT / "THIRD_PARTY/unicode")
    args = parser.parse_args()
    try:
        outputs = ((args.output, generate(args.data_dir)),
                   (args.word_output, generate_word(args.data_dir)),
                   (args.norm_output, generate_norm(args.data_dir)),
                   (args.bidi_output, generate_bidi(args.data_dir)))
        for path, output in outputs:
            if args.check:
                if not path.exists() or path.read_text() != output:
                    raise ValueError("stale generated Unicode table: " + str(path))
            else:
                path.write_text(output)
                print("Generated " + str(path))
        if args.check:
            print("Unicode " + VERSION + " inputs, license, and generated tables verified")
    except (ValueError, KeyError, OSError) as error:
        parser.exit(1, str(error) + "\n")


if __name__ == "__main__":
    main()
