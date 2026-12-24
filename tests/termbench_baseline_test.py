#!/usr/bin/env python3
"""The cmux/Ghostty baseline tools against stand-ins (BMUX-11).

No real terminal app is ever started: every bundle, CLI and launcher here is a
script in a scratch directory.
"""
import importlib.util
import json
import os
from pathlib import Path
import signal
import subprocess
import sys
import tempfile
import unittest
from unittest import mock

ROOT = Path(__file__).resolve().parents[1]
sys.dont_write_bytecode = True


def load(name):
    spec = importlib.util.spec_from_file_location(name, ROOT / 'tools/termbench' / (name + '.py'))
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


ledger = load('ledger')

# The app: answers once its "socket" file exists, and keeps one child process
# per pane so that its process tree grows as a terminal's does. The children are
# listed by hand: `jobs -p` in a substitution prints nothing in dash, and the
# ones left behind held ctest's pipe open for ten minutes.
APP = '''#!/bin/sh
state={state}
kids=
trap 'kill $kids 2>/dev/null; exit 0' TERM
echo $$ > $state/pid
echo start >> $state/launches
sleep 600 & have=1; kids=$!
echo 1 > $state/panes; : > $state/socket
while :; do
  want=$(cat $state/panes)
  while [ "$have" -lt "${{want:-0}}" ]; do sleep 600 & have=$((have+1)); kids="$kids $!"; done
  sleep 0.05 & wait $!
done
'''
CLI = '''#!/bin/sh
state={state}
echo "$*" >> $state/calls
case "$1" in
  version) echo "cmux 9.8.7 (stub)" ;;
  ping) [ -e $state/socket ] ;;
  new-pane) [ -e $state/socket ] || exit 1; n=$(cat $state/panes); echo $((n+1)) > $state/next; mv $state/next $state/panes ;;
  *) exit 2 ;;
esac
'''
OPEN = '''#!/bin/sh
[ "$1 $2 $3" = "-n -a {app}" ] || exit 1
"$3/Contents/MacOS/cmux" >/dev/null 2>&1 &
'''
QUIT = '''#!/bin/sh
state={state}
kill $(cat $state/pid); mv $state/socket $state/closed
'''


class Scratch(unittest.TestCase):
    def setUp(self):
        scratch = tempfile.TemporaryDirectory(prefix='termbench-baseline-')
        self.addCleanup(scratch.cleanup)
        self.dir = Path(os.path.realpath(scratch.name))

    def script(self, path, text, **values):
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(text.format(**values) if values else text)
        path.chmod(0o755)
        return path


class CmuxBaseline(Scratch):
    def setUp(self):
        super().setUp()
        self.state = self.dir / 'state'
        self.state.mkdir()
        self.app = self.dir / 'cmux.app'
        binary = self.script(self.app / 'Contents/MacOS/cmux', APP, state=self.state)
        self.assertTrue(binary.exists())
        self.script(self.dir / 'bin/cmux', CLI, state=self.state)
        self.script(self.dir / 'bin/open', OPEN, app=self.app)
        self.script(self.dir / 'bin/osascript', QUIT, state=self.state)
        self.output = self.dir / 'report.json'
        self.addCleanup(self.kill_app)

    def kill_app(self):
        try:
            os.kill(int((self.state / 'pid').read_text()), signal.SIGTERM)
        except (OSError, ValueError):
            pass

    def run_tool(self, *args):
        module = load('cmux_baseline')
        argv = ['cmux_baseline.py', '--app', str(self.app), '--output', str(self.output), *args]
        # Only the stubs and the system tools: a real cmux on PATH is out of reach.
        with mock.patch.object(sys, 'argv', argv), mock.patch.object(module.platform, 'system', lambda: 'Darwin'), \
                mock.patch.dict(os.environ, PATH='%s:/usr/bin:/bin' % (self.dir / 'bin')):
            module.main()

    def test_measures_starts_panes_and_pings(self):
        self.run_tool('--launch', '--starts', '2', '--panes', '3,1', '--settle', '1', '--pings', '4')
        report = json.loads(self.output.read_text())
        self.assertEqual(report['cmux_version'], 'cmux 9.8.7 (stub)')
        self.assertEqual(len(report['starts_ms']), 2)
        self.assertTrue(all(t > 0 for t in report['starts_ms']))
        self.assertEqual([p['panes'] for p in report['panes']], [1, 3])
        one, three = report['panes']
        self.assertGreater(three['tree_rss_mib'], one['tree_rss_mib'], 'pane processes count towards the tree')
        self.assertEqual(one['pings'], 4)
        self.assertGreater(one['cli_ping_ms']['p50'], 0)
        calls = (self.state / 'calls').read_text().splitlines()
        self.assertEqual(calls.count('new-pane --type terminal --focus false'), 2)
        # Two cold starts and the measured instance, each quit in turn.
        self.assertEqual((self.state / 'launches').read_text().split(), ['start'] * 3)
        with self.assertRaises(OSError):
            os.kill(int((self.state / 'pid').read_text()), 0)
        table = ledger.rows(report, 'benchmarks/cmux.json', allow_loaded=True)
        self.assertEqual(len(table), 5)
        self.assertTrue(table[0].startswith('| cmux 9.8.7 | Cold start | p50 '), table[0])

    def test_never_launches_without_consent(self):
        with self.assertRaises(SystemExit), mock.patch('sys.stderr'):
            self.run_tool()
        self.assertFalse((self.state / 'launches').exists())

    def test_refuses_a_warm_start(self):
        app = subprocess.Popen([str(self.app / 'Contents/MacOS/cmux')])
        self.addCleanup(app.wait)
        self.addCleanup(app.terminate)
        while not (self.state / 'socket').exists():
            self.assertIsNone(app.poll())
        with self.assertRaisesRegex(SystemExit, 'already running'):
            self.run_tool('--launch')


PROBE = '''#!{python}
import json, sys
args = sys.argv[1:]
with open({log!r}, 'a') as f: f.write(json.dumps(args) + '\\n')
n = int(args[args.index('--samples') + 1])
out = dict(schema=1, mode=args[0], launch='launchservices')
if args[0] == 'start':
    out['raw'] = [dict(launched_ns=0, window_ns=(i + 1) * 1000000, elapsed_ns=(i + 1) * 1000000) for i in range(n)]
else:
    out.update(raw=[dict(sent_ns=0, displayed_ns=(i + 1) * 100000, latency_ns=(i + 1) * 100000) for i in range(n)],
               capture=dict(width=10, height=10, scale=2), pixel=dict(x=1, y=1), warmups=6)
print(json.dumps(out))
sys.exit({code})
'''


class GuiBaseline(Scratch):
    def run_tool(self, *args, code=0):
        self.log = self.dir / 'probe.log'
        probe = self.script(self.dir / 'probe', PROBE, python=sys.executable, log=str(self.log), code=code)
        self.app = self.dir / 'Some.app'
        self.app.mkdir(exist_ok=True)
        self.output = self.dir / 'report.json'
        return subprocess.run([sys.executable, str(ROOT / 'tools/termbench/gui_baseline.py'), *args,
                               '--path', str(self.app), '--probe', str(probe), '--fixture', str(probe),
                               '--output', str(self.output)], capture_output=True, text=True, timeout=60)

    def calls(self):
        return [json.loads(line) for line in self.log.read_text().splitlines()]

    def test_report_and_rows(self):
        done = self.run_tool('ghostty', '--launch', '--starts', '20', '--keys', '100')
        self.assertEqual(done.returncode, 0, done.stderr)
        report = json.loads(self.output.read_text())
        self.assertEqual(report['start']['window_ns'],
                         {'count': 20, 'min': 1000000, 'max': 20000000, 'p50': 10000000, 'p95': 19000000})
        self.assertEqual(report['keys']['latency_ns']['p99'], 9900000)
        start, keys = self.calls()
        self.assertEqual(start[start.index('--') + 1:], [str(self.app)])
        self.assertEqual(keys[keys.index('--') + 1:], [str(self.app), '-e', str(self.dir / 'probe')])
        table = ledger.rows(report, 'benchmarks/ghostty.json', allow_loaded=True)
        self.assertEqual(len(table), 2)
        self.assertIn('| Ghostty | Keypress to pixel, idle pane | p50 5.000 ms, p95 9.500 ms, p99 9.900 ms, max 10.000 ms | 100 |',
                      table[1])

    def test_cmux_runs_the_fixture_through_its_cli(self):
        self.assertEqual(self.run_tool('cmux', '--launch', '--starts', '1', '--keys', '1').returncode, 0)
        keys = self.calls()[1]
        self.assertIn('cmux send ', keys[keys.index('--prepare') + 1])
        self.assertEqual(keys[-1], str(self.app))

    def test_consent_and_failures(self):
        done = self.run_tool('ghostty')
        self.assertNotEqual(done.returncode, 0)
        self.assertIn('--launch', done.stderr)
        self.assertFalse(self.log.exists())
        for code, expected in [(77, 77), (1, 1)]:
            self.assertEqual(self.run_tool('ghostty', '--launch', code=code).returncode, expected)
            self.assertFalse(self.output.exists(), 'a failed probe leaves no report')


class Ledger(Scratch):
    def report(self, **change):
        summary = {'count': 200, 'p50': 2000000, 'p95': 3000000, 'p99': 4000000, 'max': 5000000}
        gate = {'latency_ns': summary, 'presented_fps': 118.04, 'longest_loop_gap_ns': 12000000, 'verdict': 'pass'}
        report = {'fps': 120, 'latency_ns': summary, 'floods': [{'name': 'yes', 'gate': gate, 'run': {'presents': 1180}}],
                  'environment': {'utc': '2026-12-23T00:00:00Z', 'load_average': [1.5, 1, 1], 'cpu_count': 18}}
        report['environment'].update(change)
        return report

    def test_flood_rows(self):
        table = ledger.rows(self.report(), 'benchmarks/a.json')
        self.assertEqual(len(table), 3)
        self.assertIn('| 118.0 fps, longest loop gap 12.0 ms; gate: **pass** | 1180 |', table[2])
        self.assertIn('| 2026-12-23 | 1.5 on 18 CPUs | [report](benchmarks/a.json) |', table[2])

    def test_captures_that_cannot_count(self):
        busy = self.report(load_average=[40, 30, 30])
        with self.assertRaisesRegex(ledger.Refused, '40.0 on 18 CPUs'):
            ledger.rows(busy, 'a.json')
        self.assertIn('**loaded:** 40.0', ledger.rows(busy, 'a.json', allow_loaded=True)[0])
        with self.assertRaisesRegex(ledger.Refused, 'dummy'):
            ledger.rows(self.report(video_driver='dummy'), 'a.json', allow_loaded=True)
        with self.assertRaises(ledger.Refused):
            ledger.rows({'something': 'else'}, 'a.json')
        later = self.report()
        later['load_average_end'] = [30, 1, 1]
        with self.assertRaises(ledger.Refused):
            ledger.rows(later, 'a.json')

    def cli(self, *args):
        return subprocess.run([sys.executable, str(ROOT / 'tools/termbench/ledger.py'), *map(str, args)],
                              capture_output=True, text=True, timeout=60)

    def test_write_replaces_only_its_own_rows(self):
        doc = self.dir / 'docs/ledger.md'
        doc.parent.mkdir()
        doc.write_text('before\n%s\n%s\nafter\n' % (ledger.BEGIN, ledger.END))
        a, b = doc.parent / 'a.json', doc.parent / 'b.json'
        a.write_text(json.dumps(self.report()))
        b.write_text(json.dumps(self.report(utc='2026-12-24T00:00:00Z')))
        self.assertEqual(self.cli('--doc', doc, '--write', a, b).returncode, 0)
        first = doc.read_text()
        self.assertEqual(first.count('](a.json)'), 3)
        self.assertEqual(self.cli('--doc', doc, '--write', a).returncode, 0)
        self.assertEqual(doc.read_text(), first, 'the same report writes the same rows')
        changed = self.report()
        del changed['floods']
        a.write_text(json.dumps(changed))
        self.assertEqual(self.cli('--doc', doc, '--write', a).returncode, 0)
        text = doc.read_text()
        self.assertEqual((text.count('](a.json)'), text.count('](b.json)')), (1, 3))
        self.assertTrue(text.startswith('before\n') and text.endswith('\nafter\n'))
        outside = self.dir / 'outside.json'
        outside.write_text(a.read_text())
        self.assertIn('save the report under', self.cli('--doc', doc, '--write', outside).stderr)
        self.assertEqual(doc.read_text(), text)

    def test_the_document_matches_its_reports(self):
        text = ledger.DOC.read_text()
        links = set(ledger.re.findall(r'\[report\]\(([^)]+)\) \|', text.split(ledger.BEGIN)[1].split(ledger.END)[0]))
        self.assertTrue(links)
        new = {link: ledger.rows(json.loads((ledger.DOC.parent / link).read_text()), link, True) for link in sorted(links)}
        self.assertEqual(ledger.update(text, new), text, 'rows edited by hand, or a report changed: run ledger.py --write')


if __name__ == '__main__':
    unittest.main()
