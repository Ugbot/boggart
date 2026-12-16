#!/usr/bin/env python3
"""Check the BOGGART_EXTRA_TESTS / BOGGART_EXTRA_LUA_PATH CMake hooks.

Run against a configured and built tree (the boggart target must exist):

    python3 tests/extra_tests_hook_test.py --build-dir build

It reconfigures that tree with the fixture directories, checks registration,
skip mapping and the Lua path, then reconfigures with both hooks cleared and
checks the extra suites are gone. See docs/extending.md.
"""
import argparse
from pathlib import Path
import re
import subprocess
import sys
import unittest

ROOT = Path(__file__).resolve().parents[1]
PROBE_DIR = ROOT / "tests/fixtures/extra_tests"
SKIP_DIR = ROOT / "tests/fixtures/extra_tests_skip"
BUILD = None


def run(*args):
    return subprocess.run(args, cwd=ROOT, text=True, capture_output=True)


def configure(**cache):
    args = ["cmake", "-S", str(ROOT), "-B", str(BUILD)]
    args += [f"-D{k}={v}" for k, v in cache.items()]
    res = run(*args)
    if res.returncode != 0:
        raise AssertionError(f"configure failed:\n{res.stdout}\n{res.stderr}")


def names():
    res = run("ctest", "--test-dir", str(BUILD), "-N")
    return set(re.findall(r"Test +#\d+: (\S+)", res.stdout))


class ExtraTestsHook(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        configure(BOGGART_EXTRA_TESTS=f"{PROBE_DIR};{SKIP_DIR}",
                  BOGGART_EXTRA_LUA_PATH=str(PROBE_DIR / "lib"))

    @classmethod
    def tearDownClass(cls):
        configure(BOGGART_EXTRA_TESTS="", BOGGART_EXTRA_LUA_PATH="")

    def test_registers_glob_and_listed_names(self):
        got = names()
        self.assertIn("extra_probe", got)
        self.assertIn("extra_skip", got)
        # suites.cmake limits extra_tests_skip/ to the names it lists
        self.assertNotIn("skip_helper", got)

    def test_probe_passes_with_lua_path(self):
        res = run("ctest", "--test-dir", str(BUILD), "-R", "^extra_probe$",
                  "-V", "--output-on-failure")
        self.assertEqual(res.returncode, 0, res.stdout + res.stderr)
        self.assertIn("extra_probe_lib loaded", res.stdout)
        self.assertIn("100% tests passed", res.stdout)

    def test_skip_return_code_from_tests_cmake(self):
        res = run("ctest", "--test-dir", str(BUILD), "-R", "^extra_skip$")
        self.assertEqual(res.returncode, 0, res.stdout + res.stderr)
        self.assertRegex(res.stdout, r"extra_skip \.+\s*\*+Skipped")

    def test_zz_cleared_hooks_register_nothing(self):
        configure(BOGGART_EXTRA_TESTS="", BOGGART_EXTRA_LUA_PATH="")
        try:
            got = names()
            self.assertFalse({n for n in got if n.startswith("extra_")}, got)
        finally:
            configure(BOGGART_EXTRA_TESTS=f"{PROBE_DIR};{SKIP_DIR}",
                      BOGGART_EXTRA_LUA_PATH=str(PROBE_DIR / "lib"))


class SuiteListShape(unittest.TestCase):
    def test_no_monolithic_foreach(self):
        text = (ROOT / "CMakeLists.txt").read_text()
        self.assertNotIn("foreach(suite test integration", text)
        self.assertIn("list(APPEND BOGGART_LUA_SUITES", text)
        self.assertIn("list(APPEND BOGGART_BMUX_SUITES", text)


if __name__ == "__main__":
    ap = argparse.ArgumentParser()
    ap.add_argument("--build-dir", default=str(ROOT / "build"))
    opts, rest = ap.parse_known_args()
    BUILD = Path(opts.build_dir).resolve()
    unittest.main(argv=[sys.argv[0]] + rest, verbosity=2)
