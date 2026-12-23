#!/usr/bin/env python3
"""screen_probe against a stub window with known delays (BMUX-11, macOS).

Opt-in with BOGGART_GUI_TESTS=1, since it shows a small window on the current
desktop for a few seconds; it takes no focus. Exits 77 (skipped) otherwise, or
where the session has no display or lacks the privacy grants.
"""
import json
import os
from pathlib import Path
import plistlib
import shutil
import subprocess
import sys
import tempfile
import unittest

PROBE, STUB = map(Path, sys.argv[1:3]) if len(sys.argv) > 2 else (None, None)
# Long enough that a delay the probe missed could not pass for scheduling noise.
DELAY_MS = 150


def run(mode, *options, target):
    return subprocess.run([str(PROBE), mode, '--no-activate', *map(str, options), '--', *map(str, target)],
                          capture_output=True, text=True, timeout=120)


class ScreenProbe(unittest.TestCase):
    def measure(self, *args, **kwargs):
        done = run(*args, **kwargs)
        self.assertEqual(done.returncode, 0, done.stderr)
        return json.loads(done.stdout)

    def starts(self, target):
        report = self.measure('start', '--samples', 2, target=[*target, '--window-delay', DELAY_MS])
        self.assertEqual(len(report['raw']), 2)
        for sample in report['raw']:
            self.assertGreaterEqual(sample['elapsed_ns'], DELAY_MS * 1e6)
            self.assertEqual(sample['elapsed_ns'], sample['window_ns'] - sample['launched_ns'])
        return report

    def keys(self, target):
        report = self.measure('keys', '--samples', 5, '--settle', 0.5, target=[*target, '--key-delay', DELAY_MS])
        self.assertEqual(len(report['raw']), 5)
        for sample in report['raw']:
            self.assertGreaterEqual(sample['latency_ns'], DELAY_MS * 1e6)
        return report

    def test_executable(self):
        self.assertEqual(self.starts([STUB])['launch'], 'spawn')
        # The stub paints the corner cell only, so calibration must land there.
        report = self.keys([STUB])
        scale = report['capture']['scale']
        self.assertTrue(20 * scale <= report['pixel']['x'] < 36 * scale, report['pixel'])
        self.assertEqual(self.leftovers(STUB), [])

    def test_bundle(self):
        with tempfile.TemporaryDirectory(prefix='termbench-probe-') as scratch:
            app = Path(os.path.realpath(scratch)) / 'Termbench Stub.app'
            (app / 'Contents/MacOS').mkdir(parents=True)
            shutil.copy2(STUB, app / 'Contents/MacOS/stub')
            with open(app / 'Contents/Info.plist', 'wb') as f:
                plistlib.dump({'CFBundleExecutable': 'stub', 'CFBundleIdentifier': 'test.termbench.stub',
                               'CFBundlePackageType': 'APPL', 'LSUIElement': True}, f)
            self.assertEqual(self.starts([app])['launch'], 'launchservices')
            self.keys([app])
            self.assertEqual(self.leftovers(app), [])

    def leftovers(self, path):
        rows = subprocess.run(['ps', '-axo', 'command='], capture_output=True, text=True, check=True).stdout
        return [row for row in rows.splitlines() if row.startswith(str(path))]

    def test_failures_measure_nothing(self):
        for target, why in [(['/usr/bin/true'], 'exited before'), (['/no/such/terminal'], 'cannot start')]:
            done = run('start', '--samples', 1, target=target)
            self.assertEqual((done.returncode, done.stdout), (1, ''))
            self.assertIn(why, done.stderr)


if __name__ == '__main__':
    if os.environ.get('BOGGART_GUI_TESTS') != '1':
        print('skipped: set BOGGART_GUI_TESTS=1 to show a stub window on this desktop')
        sys.exit(77)
    if run('keys', '--samples', 1, '--settle', 0, target=[STUB]).returncode == 77:
        print('skipped: no display or privacy grants')
        sys.exit(77)
    unittest.main(argv=sys.argv[:1])
