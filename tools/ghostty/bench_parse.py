#!/usr/bin/env python3
"""Same-machine parse/grid throughput: native core vs pinned libghostty-vt (BMUX-11).

Both backends are compiled from tools/ghostty/parse_bench.c and fed the exact
termbench corpora (dumped by tools/termbench/dump_corpus.lua) at the same
geometry, chunk size and history limit. Backend order alternates per round.
Thread CPU time is the headline clock; wall time is kept alongside, with the
load average, so a contended run is visible in the report.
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
import sys
import tempfile
from build_oracle import sha
from capture_resize import validate_metadata

ROOT = Path(__file__).resolve().parents[2]
HARNESS = Path(__file__).with_name('parse_bench.c')
SCENARIOS = ['plain', 'dense-sgr', 'unicode', 'scroll', 'alt-screen']


def run(command, **kw):
    return subprocess.run(list(map(str, command)), cwd=ROOT, check=True, capture_output=True,
                          text=True, timeout=1800, **kw).stdout


def mbps(nbytes, nanos):
    return nbytes / 1e6 / (nanos / 1e9)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--build-dir', type=Path, default=ROOT / 'build')
    parser.add_argument('--boggart', type=Path, default=ROOT / 'boggart')
    parser.add_argument('--oracle-work-root', type=Path, required=True)
    parser.add_argument('--simd-prefix', type=Path,
                        help='optional second libghostty-vt install built with -Dsimd=true, as Ghostty ships')
    parser.add_argument('--output', type=Path, required=True)
    parser.add_argument('--bytes', type=int, default=1048576)
    parser.add_argument('--samples', type=int, default=5)
    parser.add_argument('--warmups', type=int, default=1)
    parser.add_argument('--rounds', type=int, default=4)
    parser.add_argument('--chunk', type=int, default=4096)
    args = parser.parse_args()
    if sys.platform not in ('darwin', 'linux'):
        parser.error('the optional benchmark requires native macOS or Linux')
    work = args.oracle_work_root.resolve()
    metadata = validate_metadata(work / 'resize-oracle', work / 'oracle.json')
    library = work / 'install/lib/libghostty-vt.a'
    if sha(library) != metadata['library_sha256']:
        raise ValueError('SDK static library differs from verified manifest')
    build = args.build_dir.resolve()
    if 'BOGGART_SANITIZER:STRING=none' not in (build / 'CMakeCache.txt').read_text():
        raise ValueError('benchmark needs an unsanitized native build')
    run(['cmake', '--build', build, '--target', 'boggart_vt'])
    compiler = shutil.which('clang') or shutil.which('cc')
    flags = ['-std=c99', '-O2', '-Wall', '-Wextra', '-Werror']
    report = {'schema': 1, 'ticket': 'BMUX-11', 'created_utc': datetime.datetime.now(datetime.timezone.utc).isoformat(),
              'host': {'system': platform.system(), 'release': platform.release(), 'machine': platform.machine(),
                       'cpu_count': os.cpu_count()},
              'load_average_start': os.getloadavg(), 'compiler': run([compiler, '--version']).splitlines()[0],
              'harness_sha256': sha(HARNESS), 'driver_sha256': sha(__file__), 'oracle': metadata,
              'native_libraries': {n: sha(build / n) for n in ['libboggart_vt.a', 'libboggart_unicode.a']},
              'cols': 80, 'rows': 24, 'history_limit': 2000, 'chunk_bytes': args.chunk,
              'samples_per_round': args.samples, 'warmups_per_round': args.warmups, 'rounds': args.rounds,
              'clock': 'CLOCK_THREAD_CPUTIME_ID (headline), CLOCK_MONOTONIC (recorded)',
              'scope': 'Parser plus grid/scrollback writes through each library C API; no PTY, rendering or '
                       'application. Construction and the verification digest are outside the timed loop.',
              'scenarios': []}
    with tempfile.TemporaryDirectory(prefix='bmux-parse-bench-') as scratch_name:
        scratch = Path(scratch_name)
        corpora = scratch / 'corpora'
        corpora.mkdir()
        env = dict(os.environ, BOGGART_HOME=str(scratch / 'home'))
        run([args.boggart, '--eval', ROOT / 'tools/termbench/dump_corpus.lua', '--', corpora, args.bytes], env=env)
        binaries = {'native': scratch / 'native', 'ghostty': scratch / 'ghostty'}
        commands = {
            'native': [compiler, *flags, '-I' + str(ROOT / 'src'), HARNESS, build / 'libboggart_vt.a',
                       build / 'libboggart_unicode.a', '-o', binaries['native']],
            'ghostty': [compiler, *flags, '-DBMUX_GHOSTTY', '-I' + str(work / 'source/include'), HARNESS, library,
                        '-o', binaries['ghostty']]}
        if args.simd_prefix:
            simd = args.simd_prefix.resolve() / 'lib/libghostty-vt.a'
            binaries['ghostty-simd'] = scratch / 'ghostty-simd'
            commands['ghostty-simd'] = [compiler, *flags, '-DBMUX_GHOSTTY', '-I' + str(work / 'source/include'),
                                        HARNESS, simd, '-o', binaries['ghostty-simd']]
            report['ghostty_simd_library_sha256'] = sha(simd)
        for command in commands.values():
            run(command)
        # Reports are committed: name the machine-local roots, not their paths.
        roots = [(str(scratch), '<scratch>'), (str(work), '<oracle>'), (str(ROOT), '<repo>'), (str(Path.home()), '~')]

        def portable(value):
            value = str(value)
            for path, name in roots:
                value = value.replace(path, name)
            return value
        report['harness_compile_commands'] = {k: [portable(a) for a in v] for k, v in commands.items()}
        names = list(binaries)
        for scenario in SCENARIOS:
            corpus = corpora / (scenario + '.bin')
            entry = {'name': scenario, 'bytes': corpus.stat().st_size, 'corpus_sha256': sha(corpus), 'runs': []}
            for round_index in range(args.rounds):
                order = names[round_index % len(names):] + names[:round_index % len(names)]
                for backend in order:
                    out = json.loads(run([binaries[backend], args.samples, args.warmups, 80, 24, args.chunk,
                                          corpus, backend]))
                    entry['runs'].append({'round': round_index, 'backend': backend, **out})
            entry['summary'] = {}
            for backend in names:
                samples = [s for r in entry['runs'] if r['backend'] == backend for s in r['samples']]
                cpu = statistics.median(s['cpu_ns'] for s in samples)
                wall = statistics.median(s['wall_ns'] for s in samples)
                states = {r['state'] for r in entry['runs'] if r['backend'] == backend}
                entry['summary'][backend] = {'median_cpu_ns': cpu, 'cpu_mbps': round(mbps(entry['bytes'], cpu), 3),
                                             'median_wall_ns': wall, 'wall_mbps': round(mbps(entry['bytes'], wall), 3),
                                             'states': sorted(states)}
            entry['end_state_parity'] = len({s for b in names for s in entry['summary'][b]['states']}) == 1
            report['scenarios'].append(entry)
            line = ', '.join(f"{b} {entry['summary'][b]['cpu_mbps']:.1f}" for b in names)
            print(f"{scenario}: CPU MB/s {line}; end-state parity {'yes' if entry['end_state_parity'] else 'NO'}",
                  flush=True)
    report['load_average_end'] = os.getloadavg()
    args.output.parent.mkdir(parents=True, exist_ok=True)
    args.output.write_text(json.dumps(report, separators=(',', ':')) + '\n')


if __name__ == '__main__':
    main()
