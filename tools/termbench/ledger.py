#!/usr/bin/env python3
"""Turn saved termbench reports into docs/termbench.md rows (BMUX-11).

    python3 tools/termbench/ledger.py REPORT.json...            # print the rows
    python3 tools/termbench/ledger.py --write REPORT.json...    # update the ledger

Reads reports from cmux_baseline.py, gui_baseline.py, system.lua and
studio_latency.lua (with or without floods). --write replaces the rows an
earlier run made from the same report and keeps the others, between the ledger
markers in the document. A report must be committed under docs/ first, since
each row links to its evidence.

A capture that cannot count is refused, not footnoted: one from a dummy display,
or one taken on a loaded machine. --allow-loaded keeps the latter and says so in
the row. Targets are not touched: setting one is a decision, not arithmetic.
"""
from __future__ import annotations
import argparse
import json
import os
from pathlib import Path
import re

BEGIN = '<!-- termbench-ledger:begin (written by tools/termbench/ledger.py) -->'
END = '<!-- termbench-ledger:end -->'
HEADER = ['| Subject | Measure | Result | Samples | Boundary | Captured | Load | Report |',
          '| --- | --- | --- | ---: | --- | --- | --- | --- |']
DOC = Path(__file__).resolve().parents[2] / 'docs/termbench.md'
# Other work on a quarter of the cores already moves millisecond timings.
IDLE_LOAD_PER_CPU = 0.25


class Refused(Exception):
    pass


def ms(ns, *names):
    return ', '.join('%s %.3f ms' % (n, ns[n] / 1e6) for n in names if ns.get(n) is not None)


def cmux_rows(r):
    subject = 'cmux %s' % (re.search(r'\d+(\.\d+)+', r['cmux_version']) or [r['cmux_version']])[0]
    starts = r['starts_ms']
    yield subject, 'Cold start', 'p50 %.1f ms, max %.1f ms' % (r['start_ms']['p50'], r['start_ms']['max']), len(starts), \
        '`open` to first `cmux ping` answer'
    for p in r['panes']:
        panes = '%d pane%s' % (p['panes'], '' if p['panes'] == 1 else 's')
        yield subject, 'Idle RSS, ' + panes, '%.1f MiB' % p['tree_rss_mib'], 3, 'app process tree with pane shells'
        ping = p['cli_ping_ms']
        yield subject, 'Control round trip, ' + panes, 'p50 %.3f ms' % ping['p50'] + (
            ', p99 %.3f ms' % ping['p99'] if p.get('pings', 0) >= 100 else ''), p.get('pings', '-'), '`cmux ping` with CLI process start: an upper bound'


def gui_rows(r):
    subject = ' '.join(filter(None, [{'ghostty': 'Ghostty'}.get(r['app'], r['app']), r.get('version')]))
    window = r['start']['window_ns']
    yield subject, 'Launch to first window', ms(window, 'p50', 'p95', 'max'), window['count'], \
        'launch to on-screen window, seen from outside'
    if r.get('keys'):
        keys = r['keys']['latency_ns']
        yield subject, 'Keypress to pixel, idle pane', ms(keys, 'p50', 'p95', 'p99', 'max'), keys['count'], \
            'posted key to captured frame display time'


def system_rows(r):
    full = r['startup']['full_start_ns']
    yield 'Boggart', 'Cold start', ms(full, 'p50', 'p95', 'max'), full['count'], \
        'server spawn to first validated terminal present'
    for scenario in r['resources']:
        panes = '%d pane%s' % (scenario['panes'], '' if scenario['panes'] == 1 else 's')
        rss = sorted(sum(role['rss_end_bytes'] for role in s['usage']['roles'].values()) for s in scenario['raw'])
        yield 'Boggart', 'Idle RSS, ' + panes, '%.1f MiB' % (rss[len(rss) // 2] / 2**20), len(rss), \
            'server, Studio and fixture processes'
        rtt = scenario['rtt']['ns']
        yield 'Boggart', 'Control round trip, ' + panes, ms(rtt, 'p50', 'p99'), rtt['count'], \
            '`/health` on a new socket connection'


def latency_rows(r):
    subject = 'Boggart at %d fps cap' % r['fps']
    boundary = 'injected key to present return'
    yield subject, 'Keypress to pixel, idle pane', ms(r['latency_ns'], 'p50', 'p95', 'p99', 'max'), \
        r['latency_ns']['count'], boundary
    for flood in r.get('floods', []):
        gate = flood['gate']
        yield subject, 'Keypress to pixel, `%s` flood' % flood['name'], ms(gate['latency_ns'], 'p50', 'p95', 'p99', 'max'), \
            gate['latency_ns']['count'], boundary
        yield subject, 'Scroll under `%s` flood' % flood['name'], \
            '%.1f fps, longest loop gap %.1f ms; gate: **%s**' % (
                gate['presented_fps'], gate['longest_loop_gap_ns'] / 1e6, gate['verdict']), \
            flood['run']['presents'], 'presented frames and turns of the UI loop'


def reader(r):
    if 'cmux_version' in r and 'panes' in r:
        return cmux_rows
    if r.get('kind') == 'gui-baseline':
        return gui_rows
    if 'startup' in r and 'resources' in r:
        return system_rows
    if 'latency_ns' in r and 'fps' in r:
        return latency_rows
    raise Refused('not a termbench report this ledger knows')


def load_cell(r, allow_loaded):
    env = r.get('environment', {})
    load = r.get('load_average_start') or env.get('load_average')
    cpus = r.get('host', {}).get('cpu_count') or env.get('cpu_count')
    if not load or not cpus:
        return 'not recorded'
    # A machine that got busy part way through is as loaded as one that began so.
    worst = max([load[0]] + (r.get('load_average_end') or [])[:1])
    cell = '%.1f on %d CPUs' % (worst, cpus)
    if worst > cpus * IDLE_LOAD_PER_CPU:
        if not allow_loaded:
            raise Refused('captured under load %s: the timings would describe the other work '
                          '(--allow-loaded to record them marked)' % cell)
        return '**loaded:** ' + cell
    return cell


def rows(report, link, allow_loaded=False):
    make = reader(report)
    if report.get('environment', {}).get('video_driver') in ('dummy', 'offscreen'):
        raise Refused('captured on a %s display' % report['environment']['video_driver'])
    load = load_cell(report, allow_loaded)
    day = (report.get('created_utc') or report.get('environment', {}).get('utc') or 'unknown')[:10]
    return ['| ' + ' | '.join(str(c).replace('|', '\\|') for c in [*row, day, load, '[report](%s)' % link]) + ' |'
            for row in make(report)]


def update(document, new):
    """The document with each link's rows replaced; `new` maps link to rows."""
    if document.count(BEGIN) != 1 or document.count(END) != 1 or document.index(BEGIN) > document.index(END):
        raise SystemExit('the document needs one pair of termbench-ledger markers')
    head, rest = document.split(BEGIN)
    body, tail = rest.split(END)
    kept = [line for line in body.splitlines() if line.startswith('| ') and line not in HEADER
            and not any(line.endswith('[report](%s) |' % link) for link in new)]
    lines = kept + [line for made in new.values() for line in made]
    # One subject's measures sit next to the same measures of the others.
    def order(line):
        cells = line.split(' | ')
        return cells[1], cells[0], line.rsplit(' | ', 1)[1]
    lines.sort(key=order)
    return head + BEGIN + '\n' + '\n'.join(HEADER + lines) + '\n' + END + tail


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument('reports', type=Path, nargs='+')
    parser.add_argument('--write', action='store_true', help='update the document instead of printing')
    parser.add_argument('--doc', type=Path, default=DOC)
    parser.add_argument('--allow-loaded', action='store_true')
    args = parser.parse_args()
    new = {}
    for path in args.reports:
        link = os.path.relpath(path.resolve(), args.doc.resolve().parent).replace(os.sep, '/')
        if args.write and link.startswith('..'):
            raise SystemExit('%s: save the report under %s first; its rows link to it' % (path, args.doc.parent))
        try:
            new[link] = rows(json.loads(path.read_text()), link, args.allow_loaded)
        except Refused as why:
            raise SystemExit('%s: refused: %s' % (path, why))
        except (KeyError, TypeError, IndexError) as why:
            raise SystemExit('%s: incomplete report: %r' % (path, why))
    if args.write:
        args.doc.write_text(update(args.doc.read_text(), new))
    else:
        print('\n'.join(HEADER + [line for made in new.values() for line in made]))


if __name__ == '__main__':
    main()
