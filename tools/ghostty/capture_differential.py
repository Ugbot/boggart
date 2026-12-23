#!/usr/bin/env python3
"""Run the differential corpus through the pinned VT oracle.

Capture writes tests/fixtures/ghostty-differential.json, which the
terminal_differential suite replays against the native core with no Zig or
oracle present. --check recaptures and requires the fixture to be identical.
--fuzz runs fresh seeded streams through the oracle and the native core now,
for searching beyond the committed corpus; it needs a built boggart binary.
"""
from __future__ import annotations
import argparse
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
from capture_resize import sha, validate_metadata
import differential_cases

ROOT = Path(__file__).resolve().parents[2]
DEFAULT = ROOT / 'tests/fixtures/ghostty-differential.json'
# Snapshots are compacted: a default blank cell is 0 and trailing blanks are
# dropped, so the fixture stays small while still comparing every cell.
FORMAT = 'rows:[wrapped,cell...]; cell:0|[cps,width,head,protected,fg,bg,underline,attrs,uri_bytes]'


def compact_cell(cell):
    if (not cell['cps'] and cell['width'] == 1 and not cell['head'] and not cell['protected']
            and cell['style'] == [0, 0, 0, 0] and not cell['uri']):
        return 0
    return [cell['cps'], cell['width'], int(cell['head']), int(cell['protected']), *cell['style'], cell['uri']]


def compact_rows(rows):
    out = []
    for row in rows:
        cells = [compact_cell(c) for c in row['cells']]
        while cells and cells[-1] == 0:
            cells.pop()
        out.append([row['wrapped'], *cells])
    return out


def compact(snapshot):
    return {'cols': snapshot['cols'], 'rows': snapshot['rows'], 'x': snapshot['x'], 'y': snapshot['y'],
            'pending_wrap': snapshot['pending_wrap'], 'alternate': snapshot['alternate'],
            'screen': compact_rows(snapshot['screen']), 'scrollback': compact_rows(snapshot['scrollback'])}


def oracle_snapshot(binary, case):
    command = [str(binary), str(case['columns']), str(case['rows'])]
    for feed in case['feeds']:
        command += ['feed', feed]
    command.append('snapshot')
    process = subprocess.run(command, check=True, capture_output=True, text=True, timeout=60)
    lines = process.stdout.splitlines()
    if len(lines) != 1:
        raise ValueError(case['name'] + ': expected one oracle snapshot')
    return compact(json.loads(lines[0]))


def build(binary, cases, metadata):
    pin = json.loads((ROOT / 'tools/ghostty/oracle-pin.json').read_text())
    return {'schema': 1, 'upstream_revision': pin['revision'], 'grapheme_mode': True, 'history_limit': 2000,
            'source_archive_sha256': metadata['archive_sha256'],
            'adapter_sha256': sha(ROOT / 'tools/ghostty/resize_oracle.c'),
            'cases_sha256': sha(ROOT / 'tools/ghostty/differential_cases.py'),
            'format': FORMAT,
            'cases': [{**c, 'expected': oracle_snapshot(binary, c)} for c in cases]}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--binary', type=Path, required=True, help='resize-oracle built by build_oracle.py')
    parser.add_argument('--manifest', type=Path)
    parser.add_argument('--output', type=Path, default=DEFAULT)
    parser.add_argument('--check', action='store_true')
    parser.add_argument('--fuzz', type=int, metavar='SEED', help='run fresh fuzz streams instead of the corpus')
    parser.add_argument('--count', type=int, default=500)
    parser.add_argument('--boggart', type=Path, default=ROOT / 'boggart')
    args = parser.parse_args()
    binary = args.binary.resolve()
    metadata = validate_metadata(binary, args.manifest or binary.parent / 'oracle.json')
    if args.fuzz is not None:
        data = build(binary, differential_cases.fuzz(args.fuzz, args.count, differential_cases.live_token), metadata)
        with tempfile.TemporaryDirectory(prefix='bmux-differential-') as scratch:
            path = Path(scratch) / 'fuzz.json'
            path.write_text(json.dumps(data, ensure_ascii=False, separators=(',', ':')))
            env = dict(os.environ, BOGGART_DIFFERENTIAL_FIXTURE=str(path), BOGGART_DIFFERENTIAL_STRICT='1',
                       BOGGART_HOME=str(Path(scratch) / 'home'))
            result = subprocess.run([str(args.boggart), '--eval', str(ROOT / 'tests/terminal_differential.lua')],
                                    cwd=ROOT, env=env)
            if result.returncode:
                # Keep the failing streams: they are the reproduction.
                kept = Path(tempfile.gettempdir()) / f'bmux-differential-fuzz-{args.fuzz}.json'
                kept.write_text(path.read_text())
                sys.exit(f'divergence found; streams saved to {kept}')
        print(f'fuzz seed {args.fuzz}: {args.count} streams, no divergence')
        return
    data = build(binary, differential_cases.cases(), metadata)
    if args.check:
        if json.loads(args.output.read_text()) != data:
            raise SystemExit('differential fixture differs from oracle capture')
    else:
        args.output.write_text(json.dumps(data, ensure_ascii=False, separators=(',', ':')) + '\n')
    families = {}
    for c in data['cases']:
        families[c['family']] = families.get(c['family'], 0) + 1
    print('Ghostty differential fixture: ' + ', '.join(f'{n} {k}' for k, n in sorted(families.items())))


if __name__ == '__main__':
    main()
