#!/usr/bin/env python3
"""Outside-in baseline of a GUI terminal for the BMUX-11 ledger (macOS).

Runs tools/termbench/screen_probe.m against an installed app, so it is opt-in
(--launch) and must run on an idle desktop the operator has set aside: it opens
windows, takes the focus, types into them and quits them. Measures:

- launch to the first window the window server shows;
- a posted key to the display time of the captured frame that shows it, with
  termbench_pty running in the terminal.

Both boundaries lie outside the app, so any terminal can be measured the same
way; neither is the boundary Studio's own reports use. Key timing needs the
Screen Recording and Accessibility permissions for the terminal running this.
"""
from __future__ import annotations
import argparse
import datetime
import json
import os
from pathlib import Path
import platform
import plistlib
import shlex
import subprocess
import sys

APPS = {'ghostty': '/Applications/Ghostty.app', 'cmux': '/Applications/cmux.app'}
UNAVAILABLE = 77


def key_setup(name, app, fixture):
    """How this app is made to run the fixture: (app arguments, probe options)."""
    if name == 'cmux':
        # cmux takes no command to run, so its first shell is told to become one.
        text = 'exec ' + shlex.quote(str(fixture)) + '\\n'
        return [], ['--prepare', 'cmux send ' + shlex.quote(text)]
    return ['-e', str(fixture)], []


def app_version(app):
    try:
        with open(Path(app) / 'Contents/Info.plist', 'rb') as f:
            return plistlib.load(f).get('CFBundleShortVersionString')
    except OSError:
        return None


def running(app):
    """Whether an instance is up: it would share caches and make a start warm."""
    rows = subprocess.run(['ps', '-axo', 'command='], capture_output=True, text=True, check=True).stdout
    return any(line.startswith(str(app) + '/Contents/MacOS/') for line in rows.splitlines())


def quantile(values, q):
    """Nearest rank, as measure.lua."""
    values = sorted(values)
    return values[max(0, -int(-len(values) * q // 1) - 1)]


def summary(ns):
    out = {'count': len(ns), 'min': min(ns), 'max': max(ns), 'p50': quantile(ns, .5)}
    if len(ns) >= 20:
        out['p95'] = quantile(ns, .95)
    if len(ns) >= 100:
        out['p99'] = quantile(ns, .99)
    return out


def probe(command):
    done = subprocess.run([str(c) for c in command], stdout=subprocess.PIPE, text=True)
    if done.returncode == UNAVAILABLE:
        sys.exit(UNAVAILABLE)
    if done.returncode:
        raise SystemExit('screen_probe failed (exit %d)' % done.returncode)
    return json.loads(done.stdout)


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument('app', choices=sorted(APPS))
    parser.add_argument('--launch', action='store_true', help='required: allow launching and quitting the app')
    parser.add_argument('--path', type=Path, help='the app bundle, if not in /Applications')
    parser.add_argument('--probe', type=Path, default=Path('build/screen_probe'))
    parser.add_argument('--fixture', type=Path, default=Path('build/termbench_pty'))
    parser.add_argument('--output', type=Path, required=True)
    parser.add_argument('--starts', type=int, default=20)
    parser.add_argument('--keys', type=int, default=200, help='key samples; 0 measures starts only')
    parser.add_argument('--no-activate', action='store_true', help=argparse.SUPPRESS)
    args = parser.parse_args()
    if not args.launch:
        parser.error('this launches a GUI app on the current desktop; pass --launch to confirm')
    app = args.path or Path(APPS[args.app])
    for needed in [app, args.probe] + ([args.fixture] if args.keys else []):
        if not needed.exists():
            raise SystemExit('not found: %s' % needed)
    if running(app.resolve()):
        raise SystemExit('%s is already running; quit it first so the start is cold' % args.app)
    options = ['--no-activate'] if args.no_activate else []
    report = {'schema': 1, 'kind': 'gui-baseline', 'app': args.app, 'version': app_version(app),
              'created_utc': datetime.datetime.now(datetime.timezone.utc).isoformat(),
              'host': {'release': platform.release(), 'machine': platform.machine(), 'cpu_count': os.cpu_count()},
              'load_average_start': os.getloadavg(),
              'boundary': {'start': 'before launch to the first on-screen window in the window list, polled about '
                                    'every millisecond; the window may not have terminal content yet',
                           'keys': 'CGEventPostToPid to the ScreenCaptureKit display time of the first frame showing it'}}
    starts = probe([args.probe, 'start', '--samples', args.starts, *options, '--', app.resolve()])
    report['start'] = {'launch': starts['launch'], 'raw': starts['raw'],
                       'window_ns': summary([s['elapsed_ns'] for s in starts['raw']])}
    if args.keys:
        app_args, setup = key_setup(args.app, app, args.fixture.resolve())
        keys = probe([args.probe, 'keys', '--samples', args.keys, *options, *setup, '--', app.resolve(), *app_args])
        report['keys'] = {'capture': keys['capture'], 'pixel': keys['pixel'], 'warmups': keys['warmups'],
                          'raw': keys['raw'], 'latency_ns': summary([s['latency_ns'] for s in keys['raw']])}
    report['load_average_end'] = os.getloadavg()
    args.output.write_text(json.dumps(report, indent=1) + '\n')
    print('window p50 %.1f ms%s; report %s' % (
        report['start']['window_ns']['p50'] / 1e6,
        '; key to pixel p50 %.1f ms' % (report['keys']['latency_ns']['p50'] / 1e6) if args.keys else '', args.output))


if __name__ == '__main__':
    main()
