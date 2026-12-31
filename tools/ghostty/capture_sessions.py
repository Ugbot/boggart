#!/usr/bin/env python3
"""Record real full-screen program output for the differential corpus.

Each program runs on an 80x24 pseudo-terminal with TERM=xterm-256color, a
scratch HOME and synthetic input files, while scripted keys drive it. Only the
bytes the program writes are kept (tests/fixtures/vt-sessions/NAME.bin). The
recorder refuses to save output containing the operator's user name, home
directory or host name, because fixtures are published with the source.
"""
from __future__ import annotations
import argparse
import fcntl
import getpass
import os
from pathlib import Path
import pty
import select
import shutil
import signal
import socket
import struct
import subprocess
import tempfile
import termios
import time

ROOT = Path(__file__).resolve().parents[2]
OUT = ROOT / 'tests/fixtures/vt-sessions'
COLUMNS, ROWS = 80, 24

TEXT = ''.join(f'{i:03d} the quick brown fox jumps over the lazy dog — café 日本語 {"x" * (i % 30)}\n'
               for i in range(200))
CODE = ''.join(f'static int f{i}(int x) {{ return x * {i} + {i % 7}; }}  /* line {i} */\n' for i in range(120))


def sessions(scratch):
    (scratch / 'notes.txt').write_text(TEXT)
    (scratch / 'demo.c').write_text(CODE)
    (scratch / 'tmux.conf').write_text('set -g status-right ""\nset -g status-left "[demo] "\n'
                                       'set -g default-shell /bin/sh\n'
                                       # Not a login shell: the system profile would put the host and user
                                       # name in the prompt.
                                       'set -g default-command "exec /bin/sh"\n')
    htop = scratch / 'home/.config/htop'
    htop.mkdir(parents=True)
    # PID, state, CPU and command only: no user names in the fixture.
    (htop / 'htoprc').write_text('fields=0 2 46 1\nhide_userland_threads=1\nshow_program_path=0\n'
                                 'header_margin=0\ncolor_scheme=0\n')
    vim = ['vim', '-u', 'NONE', '-i', 'NONE', '-N', '-n', '+syntax on', '+set number', 'demo.c']
    return {
        'vim_scroll_edit': (vim, [(1.0, b'50G'), (0.3, b'\x06\x06'), (0.3, b'\x02'), (0.3, b'Oinserted line\x1b'),
                                  (0.3, b'/return\r'), (0.3, b'n'), (0.3, b':%s/static/STATIC/\r'), (0.5, b':q!\r')]),
        'vim_split': (['vim', '-u', 'NONE', '-i', 'NONE', '-N', '-n', '-o', 'demo.c', 'notes.txt'],
                      [(1.0, b'\x17j'), (0.3, b'G'), (0.3, b'\x17k'), (0.3, b'30j'), (0.5, b':qa!\r')]),
        'less_page': (['less', '-R', 'notes.txt'], [(1.0, b' '), (0.3, b' '), (0.3, b'b'), (0.3, b'/fox\r'),
                                                    (0.3, b'G'), (0.3, b'g'), (0.5, b'q')]),
        # A relative socket keeps the path under the Unix socket length limit.
        'tmux_split': (['tmux', '-f', 'tmux.conf', '-S', 'tmux.sock',
                        'new-session', 'cat notes.txt; exec /bin/sh'],
                       [(1.5, b'\x02%'), (0.8, b'printf "\\033[1;32mgreen\\033[0m right pane\\n"\r'), (0.8, b'\x02"'),
                        (0.8, b'seq 1 40\r'), (0.8, b'\x02o'), (0.5, b'\x02:kill-server\r')]),
        # FZF_DEFAULT_COMMAND in the environment supplies the list.
        'fzf_filter': (['fzf', '--multi', '--border', '--preview', 'sed -n {n}p demo.c; echo {}'],
                       [(1.5, b'fox'), (0.4, b' 1'), (0.4, b'\x1b[A\x1b[A'), (0.4, b'\t\t'), (0.4, b'\x15'), (0.4, b'\x1b[5~'),
                        (0.4, b'zebra'), (0.4, b'\x15'), (0.4, '日本'.encode()), (0.4, b'\t'), (0.6, b'\r')]),
        'htop_one_process': (['htop', '-d', '10', '-p', '{pid}'], [(1.5, b''), (1.2, b'\x1b[B'), (0.6, b'q')]),
    }


def record(argv, keys, cwd, env):
    pid, fd = pty.fork()
    if pid == 0:
        os.chdir(cwd)
        os.execvpe(argv[0], argv, env)
    fcntl.ioctl(fd, termios.TIOCSWINSZ, struct.pack('HHHH', ROWS, COLUMNS, 0, 0))
    out = bytearray()

    def drain(seconds):
        end = time.monotonic() + seconds
        while time.monotonic() < end:
            ready, _, _ = select.select([fd], [], [], 0.05)
            if ready:
                try:
                    chunk = os.read(fd, 65536)
                except OSError:
                    return False
                if not chunk:
                    return False
                out.extend(chunk)
        return True

    for delay, data in keys:
        if not drain(delay):
            break
        if data:
            os.write(fd, data)
    drain(1.0)
    try:
        os.kill(pid, signal.SIGTERM)
    except ProcessLookupError:
        pass
    os.waitpid(pid, 0)
    os.close(fd)
    return bytes(out)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('names', nargs='*', help='sessions to record (default: all whose program is installed)')
    args = parser.parse_args()
    OUT.mkdir(parents=True, exist_ok=True)
    private = {s.encode() for s in (getpass.getuser(), str(Path.home()), socket.gethostname().split('.')[0]) if len(s) > 2}
    sleeper = subprocess.Popen(['sleep', '300'])
    try:
        with tempfile.TemporaryDirectory(prefix='bmux-sessions-') as name:
            scratch = Path(name)
            table = sessions(scratch)
            env = {'TERM': 'xterm-256color', 'HOME': str(scratch / 'home'), 'PATH': os.environ['PATH'],
                   'LANG': 'en_US.UTF-8', 'LC_ALL': 'en_US.UTF-8', 'LESSHISTFILE': '-', 'PS1': '$ ',
                   'FZF_DEFAULT_COMMAND': 'cat notes.txt',
                   'COLUMNS': str(COLUMNS), 'LINES': str(ROWS)}
            for session, (argv, keys) in table.items():
                if args.names and session not in args.names:
                    continue
                if not shutil.which(argv[0]):
                    print(f'{session}: {argv[0]} not installed, skipped')
                    continue
                argv = [a.replace('{pid}', str(sleeper.pid)) for a in argv]
                data = record(argv, keys, scratch, env)
                leaked = [p.decode() for p in private if p in data]
                if leaked:
                    raise SystemExit(f'{session}: output contains private identifiers; not saved')
                (OUT / (session + '.bin')).write_bytes(data)
                print(f'{session}: {len(data)} bytes')
    finally:
        sleeper.kill()


if __name__ == '__main__':
    main()
