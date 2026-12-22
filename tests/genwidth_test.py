"""Generator validation; no downloads and no third-party Python packages."""
import importlib.util
import json
from pathlib import Path
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[1]
spec = importlib.util.spec_from_file_location("genwidth", ROOT / "tools/genwidth.py")
gen = importlib.util.module_from_spec(spec)
spec.loader.exec_module(gen)


class GeneratorTests(unittest.TestCase):
    def test_pinned_output(self):
        self.assertEqual(gen.generate(), (ROOT / "src/bunicode_data.h").read_text())
        self.assertEqual(gen.generate_word(), (ROOT / "src/bunicode_word_data.h").read_text())
        self.assertEqual(gen.generate_norm(), (ROOT / "src/bunicode_norm_data.h").read_text())
        self.assertEqual(gen.generate_bidi(), (ROOT / "src/bunicode_bidi_data.h").read_text())

    def test_bidi(self):
        classes, brackets, mirrors = gen.bidi(ROOT / "THIRD_PARTY/unicode")
        self.assertEqual(classes[ord("a")], gen.BIDI["L"])
        self.assertEqual(classes[0x05D0], gen.BIDI["R"])
        self.assertEqual(classes[0x0627], gen.BIDI["AL"])
        self.assertEqual(classes[0x05FF], gen.BIDI["R"])   # unassigned, @missing in Hebrew
        self.assertEqual(classes[0x20CF], gen.BIDI["ET"])  # unassigned currency symbol
        self.assertEqual(classes[0x2067], gen.BIDI["RLI"])
        by_cp = {cp: (key, kind) for cp, key, kind in brackets}
        self.assertEqual(by_cp[0x29], (0x28, 2))
        self.assertEqual(by_cp[0x2329][0], by_cp[0x3009][0])  # canonically equivalent pair
        self.assertIn((0x28, 0x29), mirrors)

    def test_normalization(self):
        ccc, decompositions, compositions = gen.normalization(ROOT / "THIRD_PARTY/unicode")
        self.assertEqual(ccc[0x0301], 230)
        self.assertEqual(decompositions[0x00E9], (False, [0x65, 0x301]))
        self.assertEqual(decompositions[0xFB01], (True, [0x66, 0x69]))
        firsts = {(a, b): c for a, b, c in compositions}
        self.assertEqual(firsts[(0x65, 0x301)], 0xE9)
        self.assertNotIn((0x915, 0x93C), firsts)  # U+0958 is a composition exclusion

    def test_word_properties(self):
        values = gen.word_properties(ROOT / "THIRD_PARTY/unicode")
        self.assertEqual(len(values), gen.LIMIT)
        self.assertEqual(values[ord("a")], gen.WB["ALetter"] | gen.WB_ALNUM)
        self.assertEqual(values[ord("'")], gen.WB["Single_Quote"])
        self.assertEqual(values[0x65E5], gen.WB_ALNUM)  # ideograph: WB Other, Lo
        self.assertEqual(values[0x200D], gen.WB["ZWJ"])

    def test_ranges_reject_invalid_data(self):
        self.assertEqual(list(gen.span("0010..0012")), [16, 17, 18])
        self.assertEqual(list(gen.span("10FFFF")), [0x10FFFF])
        for value in ("110000", "FFFF..0000", "-1", "0..1..2"):
            with self.subTest(value=value), self.assertRaises(ValueError):
                gen.span(value)

    def test_unmatched_category_ranges(self):
        def row(cp, name, category):
            return f"{cp};{name};{category};0;L;;;;;N;;;;;\n"
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / "UnicodeData.txt"
            path.write_text(row("3400", "<Ideograph, First>", "Mn") + row("3402", "<Ideograph, Last>", "Mn"))
            self.assertEqual(gen.categories(path)[0x3400:0x3404], bytearray([1, 1, 1, 0]))
            for text in (row("3400", "<Ideograph, First>", "Mn"),
                         row("3402", "<Ideograph, Last>", "Mn"),
                         row("3400", "<Ideograph, First>", "Mn") + row("3402", "<Other, Last>", "Mn")):
                path.write_text(text)
                with self.assertRaises(ValueError):
                    gen.categories(path)

    def test_manifest_rejects_omissions_duplicates_and_wrong_sources(self):
        original = json.loads((ROOT / "THIRD_PARTY/unicode/manifest.json").read_text())
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            for mutation in ("missing", "duplicate", "source", "version"):
                manifest = json.loads(json.dumps(original))
                if mutation == "missing": manifest["files"].pop()
                if mutation == "duplicate": manifest["files"].append(manifest["files"][0])
                if mutation == "source": manifest["files"][0]["source"] = "https://example.com/other.txt"
                if mutation == "version": manifest["version"] = "17.0.0"
                (root / "manifest.json").write_text(json.dumps(manifest))
                with self.subTest(mutation=mutation), self.assertRaises(ValueError):
                    gen.verify(root)
            # Keep valid sources but corrupt the first file. The generator
            # must detect drift before trying to classify any input.
            (root / "manifest.json").write_text(json.dumps(original))
            first = root / original["files"][0]["path"]
            first.parent.mkdir(parents=True); first.write_text("modified data\n")
            with self.assertRaisesRegex(ValueError, "input hash mismatch"):
                gen.verify(root)


if __name__ == "__main__":
    unittest.main()
