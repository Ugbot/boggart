#!/usr/bin/env python3
"""Application-level cmux baseline for the BMUX-11 ledger (macOS).

Launches the installed cmux app, so it is opt-in (--launch) and must run on an
idle desktop session the operator has set aside: it opens a window, creates
panes and quits the app at the end. Measures, per run:

- cold start: process spawn until the control socket answers `cmux ping`;
- idle RSS of the app process tree (app plus pane shells) with 1, 10 and 100
  terminal panes, after a settle period, sampled with ps;
- control round trip: `cmux ping` wall time. This includes CLI process spawn,
  so it is an upper bound and not the raw-socket RTT the boggart ledger
  reports; label it that way wherever it is quoted.

Ghostty has no control socket or pane API to drive. gui_baseline.py measures
what can be matched from outside either app: launch to first window, and
keypress to pixel. ledger.py turns both reports into docs/termbench.md rows.
"""
from __future__ import annotations
import argparse
import datetime
import json
import os
from pathlib import Path
import platform
import shutil
import statistics
import subprocess
import time

APP = '/Applications/cmux.app'


def cli(*args, timeout=10):
    return subprocess.run(['cmux', *args], capture_output=True, text=True, timeout=timeout)


def ready():
    try:
        return cli('ping', timeout=2).returncode == 0
    except subprocess.TimeoutExpired:
        return False


def app_pid():
    out = subprocess.run(['pgrep', '-f', APP + '/Contents/MacOS/'], capture_output=True, text=True).stdout.split()
    return int(out[0]) if out else None


def tree_rss_kib(root):
    """Resident KiB of root and every descendant, from one ps snapshot."""
    rows = subprocess.run(['ps', '-axo', 'pid=,ppid=,rss='], capture_output=True, text=True, check=True).stdout
    children, rss = {}, {}
    for line in rows.splitlines():
        pid, ppid, kib = map(int, line.split())
        children.setdefault(ppid, []).append(pid)
        rss[pid] = kib
    total, stack = 0, [root]
    while stack:
        pid = stack.pop()
        total += rss.get(pid, 0)
        stack.extend(children.get(pid, []))
    return total


def quantile(values, q):
    values = sorted(values)
    return values[max(0, min(len(values) - 1, int(len(values) * q + 0.999999) - 1))]


def quit_app():
    subprocess.run(['osascript', '-e', 'quit app "cmux"'], capture_output=True, timeout=30)
    for _ in range(100):
        if app_pid() is None:
            return
        time.sleep(0.1)
    raise SystemExit('cmux did not quit; stop it by hand before the next run')


def main():
    global APP
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--launch', action='store_true', help='required: allow launching and quitting the cmux app')
    parser.add_argument('--output', type=Path, required=True)
    parser.add_argument('--app', default=APP, help='cmux bundle to launch (default: %(default)s)')
    parser.add_argument('--starts', type=int, default=5)
    parser.add_argument('--panes', default='1,10,100')
    parser.add_argument('--settle', type=float, default=5.0)
    parser.add_argument('--pings', type=int, default=100)
    args = parser.parse_args()
    APP = args.app
    if not args.launch:
        parser.error('this launches a GUI app on the current desktop; pass --launch to confirm')
    if platform.system() != 'Darwin' or not Path(APP).is_dir() or not shutil.which('cmux'):
        raise SystemExit('needs macOS with the cmux app and its CLI installed')
    if app_pid() is not None:
        raise SystemExit('cmux is already running; quit it first so the start is cold')
    report = {'schema': 1, 'ticket': 'BMUX-11', 'created_utc': datetime.datetime.now(datetime.timezone.utc).isoformat(),
              'host': {'release': platform.release(), 'machine': platform.machine(), 'cpu_count': os.cpu_count()},
              'load_average_start': os.getloadavg(), 'cmux_version': cli('version').stdout.strip(),
              'starts_ms': [], 'panes': []}
    for _ in range(args.starts):
        start = time.monotonic()
        subprocess.run(['open', '-n', '-a', APP], check=True)
        while not ready():
            if time.monotonic() - start > 60:
                raise SystemExit('cmux control socket never answered')
            time.sleep(0.005)
        report['starts_ms'].append((time.monotonic() - start) * 1000)
        quit_app()
    subprocess.run(['open', '-n', '-a', APP], check=True)
    while not ready():
        time.sleep(0.05)
    try:
        current = 1
        for target in sorted(int(n) for n in args.panes.split(',')):
            while current < target:
                if cli('new-pane', '--type', 'terminal', '--focus', 'false').returncode:
                    raise SystemExit('cmux new-pane failed at %d panes' % current)
                current += 1
            time.sleep(args.settle)
            pid = app_pid()
            samples = []
            for _ in range(3):
                samples.append(tree_rss_kib(pid))
                time.sleep(1)
            pings = []
            for _ in range(args.pings):
                t0 = time.monotonic()
                if cli('ping').returncode:
                    raise SystemExit('ping failed')
                pings.append((time.monotonic() - t0) * 1000)
            report['panes'].append({'panes': target, 'tree_rss_mib': statistics.median(samples) / 1024,
                                    'pings': len(pings),
                                    'cli_ping_ms': {'p50': quantile(pings, .5), 'p95': quantile(pings, .95),
                                                    'p99': quantile(pings, .99), 'max': max(pings)}})
            print(json.dumps(report['panes'][-1]), flush=True)
    finally:
        quit_app()
    report['start_ms'] = {'p50': quantile(report['starts_ms'], .5), 'max': max(report['starts_ms'])}
    report['load_average_end'] = os.getloadavg()
    args.output.write_text(json.dumps(report, indent=1) + '\n')


if __name__ == '__main__':
    main()
