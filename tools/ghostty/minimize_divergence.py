#!/usr/bin/env python3
"""Shrink a divergent differential case to the shortest stream that still diverges.

A fuzz case that differs from the pinned oracle is hundreds of bytes of noise;
the rule it breaks is usually a handful of them. This joins the case's feeds
into one stream, checks it still diverges, then greedily drops byte ranges
(halves down to single bytes) while any divergence remains, running every
candidate of a round through the oracle and through one native batch at once.

--strip-del first removes every 0x7f byte: a case that then matches is
explained by the open DEL-in-ground difference alone, and one that still
diverges is minimised without DEL so it cannot drift back into that class.

  python3 tools/ghostty/minimize_divergence.py --binary ORACLE fuzz_20261222_003 ...
  python3 tools/ghostty/minimize_divergence.py --binary ORACLE --all --strip-del
"""
from __future__ import annotations
import argparse
import json
import os
from pathlib import Path
import re
import subprocess
import tempfile
from capture_differential import DEFAULT, oracle_snapshot

ROOT = Path(__file__).resolve().parents[2]
KNOWN = ROOT / 'tests/fixtures/ghostty-differential-known.json'
DIVERGED = re.compile(r'^\s+(cand_\d+)[.:] ?(.*)$')


class Runner:
    def __init__(self, oracle, boggart, scratch):
        self.oracle, self.boggart, self.scratch = oracle, boggart, Path(scratch)

    def diverging(self, columns, rows, streams):
        """Return {index: first difference} for the streams that diverge."""
        cases = [{'name': f'cand_{i}', 'family': 'min', 'columns': columns, 'rows': rows,
                  'feeds': [s.hex()]} for i, s in enumerate(streams)]
        for c in cases:
            c['expected'] = oracle_snapshot(self.oracle, c)
        path = self.scratch / 'candidates.json'
        path.write_text(json.dumps({'schema': 1, 'grapheme_mode': True, 'history_limit': 2000,
                                    'cases': cases}))
        env = dict(os.environ, BOGGART_DIFFERENTIAL_FIXTURE=str(path), BOGGART_DIFFERENTIAL_STRICT='1',
                   BOGGART_HOME=str(self.scratch / 'home'))
        result = subprocess.run([str(self.boggart), '--eval', str(ROOT / 'tests/terminal_differential.lua')],
                                cwd=ROOT, env=env, capture_output=True, text=True, timeout=600)
        out = {}
        for line in (result.stdout + result.stderr).splitlines():
            m = DIVERGED.match(line)
            if m:
                out[int(m.group(1)[5:])] = m.group(2)
        if result.returncode and not out:
            raise RuntimeError('native run failed without a divergence list:\n' + result.stderr[-2000:])
        return out


def minimise(runner, columns, rows, stream):
    n = max(1, len(stream) // 2)
    while True:
        candidates = [stream[:i] + stream[i + n:] for i in range(0, len(stream), n)]
        hits = runner.diverging(columns, rows, candidates)
        if hits:
            stream = candidates[min(hits)]
            n = min(n, max(1, len(stream) // 2))
            continue
        if n == 1:
            return stream, runner.diverging(columns, rows, [stream])[0]
        n //= 2


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument('--binary', type=Path, required=True, help='resize-oracle built by build_oracle.py')
    parser.add_argument('--boggart', type=Path, default=ROOT / 'boggart')
    parser.add_argument('--fixture', type=Path, default=DEFAULT)
    parser.add_argument('--all', action='store_true', help='every case in the divergence record')
    parser.add_argument('--strip-del', action='store_true')
    parser.add_argument('cases', nargs='*')
    args = parser.parse_args()
    fixture = {c['name']: c for c in json.loads(args.fixture.read_text())['cases']}
    names = sorted(json.loads(KNOWN.read_text())['divergences']) if args.all else args.cases
    with tempfile.TemporaryDirectory(prefix='bmux-minimise-') as scratch:
        runner = Runner(args.binary.resolve(), args.boggart.resolve(), scratch)
        for name in names:
            case = fixture[name]
            stream = b''.join(bytes.fromhex(f) for f in case['feeds'])
            if args.strip_del:
                stream = stream.replace(b'\x7f', b'')
            if not runner.diverging(case['columns'], case['rows'], [stream]):
                why = 'matches without DEL' if args.strip_del else 'matches when fed in one chunk'
                print(json.dumps({'case': name, 'class': why}))
                continue
            small, difference = minimise(runner, case['columns'], case['rows'], stream)
            print(json.dumps({'case': name, 'columns': case['columns'], 'rows': case['rows'],
                              'stream': small.decode('latin-1'), 'difference': difference}), flush=True)


if __name__ == '__main__':
    main()
