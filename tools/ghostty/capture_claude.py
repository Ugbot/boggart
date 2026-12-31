#!/usr/bin/env python3
"""Record the Claude Code TUI for the differential corpus, with invented content.

The installed Claude Code talks to a stand-in for the Messages API that runs in
this process and plays the fixed answers below. It has a scratch HOME with a made-up
key and a project of two invented files, and macOS's sandbox keeps it from the
network beyond this machine, the operator's home and the keychain. The recording
is refused when it holds the operator's user name, home, host name or any path of
the scratch folder. Read it before committing it all the same: see --print.
"""
from __future__ import annotations
import argparse
import fcntl
import getpass
import http.server
import json
import os
from pathlib import Path
import pty
import re
import select
import shutil
import signal
import socket
import struct
import sys
import tempfile
import termios
import threading
import time

from capture_sessions import COLUMNS, OUT, ROWS

NAME = 'claude_code'
KEY = 'stand-in-key-not-real-0000000000000000'
GREETING = '#include <stdio.h>\n\nint main(void) {\n  puts("hello");\n  return 0;\n}\n'
NOTES = 'Greeting\n- say hello in two languages\n- keep it short\n'
PROMPT = 'Add a second language to the greeting'
MARKDOWN = '''Done. The greeting now has **two lines**:

1. `hello`, as before
2. `こんにちは`, the new one 🎉

| Language | Text | Columns |
| --- | --- | --- |
| English | hello | 5 |
| Japanese | こんにちは | 10 |

```c
puts("hello");
puts("こんにちは");
```

> Nothing else changed, and *notes.txt* is as it was.
'''


def steps(project):
    """What the model answers, one list of content blocks per request."""
    greeting = str(project / 'greeting.c')
    return [
        [{'type': 'text', 'text': 'I will read the two files first.'},
         {'type': 'tool_use', 'id': 'toolu_01', 'name': 'Read', 'input': {'file_path': greeting}},
         {'type': 'tool_use', 'id': 'toolu_02', 'name': 'Read', 'input': {'file_path': str(project / 'notes.txt')}}],
        [{'type': 'tool_use', 'id': 'toolu_03', 'name': 'Edit',
          'input': {'file_path': greeting, 'old_string': '  puts("hello");\n',
                    'new_string': '  puts("hello");\n  puts("こんにちは");\n'}}],
        [{'type': 'text', 'text': MARKDOWN}],
    ]


class Model(http.server.BaseHTTPRequestHandler):
    protocol_version = 'HTTP/1.1'
    answers, lock = [], threading.Lock()

    def log_message(self, *args):
        pass

    def reply(self, code, body=b'{}', kind='application/json'):
        self.send_response(code)
        self.send_header('content-type', kind)
        self.send_header('content-length', str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def do_GET(self):
        self.reply(404)

    def do_HEAD(self):
        self.reply(200, b'')

    def do_POST(self):
        request = json.loads(self.rfile.read(int(self.headers.get('content-length') or 0)) or b'{}')
        if 'count_tokens' in self.path:
            return self.reply(200, b'{"input_tokens":10}')
        blocks = [{'type': 'text', 'text': 'ok'}]
        # Side requests (a title, a topic) carry no tools.
        if len(request.get('tools', [])) > 5 and PROMPT in json.dumps(request.get('messages')):
            with Model.lock:
                if Model.answers:
                    blocks = Model.answers.pop(0)
        stop = 'tool_use' if any(b['type'] == 'tool_use' for b in blocks) else 'end_turn'
        head = {'id': 'msg_1', 'type': 'message', 'role': 'assistant', 'model': request.get('model')}
        if not request.get('stream'):
            return self.reply(200, json.dumps({**head, 'content': blocks, 'stop_reason': stop, 'stop_sequence': None,
                                               'usage': {'input_tokens': 10, 'output_tokens': 5}}).encode())
        self.send_response(200)
        self.send_header('content-type', 'text/event-stream')
        self.send_header('connection', 'close')
        self.end_headers()

        def send(name, **data):
            self.wfile.write(f'event: {name}\ndata: {json.dumps({"type": name, **data})}\n\n'.encode())
            self.wfile.flush()
        send('message_start', message={**head, 'content': [], 'stop_reason': None, 'stop_sequence': None,
                                       'usage': {'input_tokens': 10, 'output_tokens': 1}})
        for index, block in enumerate(blocks):
            if block['type'] == 'text':
                send('content_block_start', index=index, content_block={'type': 'text', 'text': ''})
                for piece in re.findall(r'(?s).{1,60}', block['text']):
                    send('content_block_delta', index=index, delta={'type': 'text_delta', 'text': piece})
                    time.sleep(0.1)
            else:
                send('content_block_start', index=index, content_block={**block, 'input': {}})
                send('content_block_delta', index=index,
                     delta={'type': 'input_json_delta', 'partial_json': json.dumps(block['input'])})
            send('content_block_stop', index=index)
        send('message_delta', delta={'stop_reason': stop, 'stop_sequence': None}, usage={'output_tokens': 5})
        send('message_stop')
        self.close_connection = True


def sandbox(home):
    """A profile that leaves the program this machine's loopback and no personal files."""
    return f'''(version 1)(allow default)
(deny network-outbound)(allow network-outbound (remote ip "localhost:*"))
(deny file-read* file-write* (subpath "{home}"))
(deny process-exec (literal "/usr/bin/security"))
(deny mach-lookup (global-name "com.apple.SecurityServer") (global-name "com.apple.securityd.xpc"))'''


def record(argv, script, cwd, env):
    """script: (text to wait for, or None; seconds to go on reading; keys to send)."""
    pid, fd = pty.fork()
    if pid == 0:
        os.chdir(cwd)
        os.execvpe(argv[0], argv, env)
    fcntl.ioctl(fd, termios.TIOCSWINSZ, struct.pack('HHHH', ROWS, COLUMNS, 0, 0))
    out = bytearray()

    def read():
        """Whatever comes within 50 ms; False once the program has gone."""
        if not select.select([fd], [], [], 0.05)[0]:
            return True
        try:
            chunk = os.read(fd, 65536)
        except OSError:
            return False
        out.extend(chunk)
        return bool(chunk)

    try:
        for wanted, seconds, keys in script:
            start, limit = len(out), time.monotonic() + 90
            while wanted and wanted not in out[start:]:
                if not read() or time.monotonic() > limit:
                    raise SystemExit(f'never drew {wanted!r}; last output: {bytes(out[-600:])!r}')
            until = time.monotonic() + seconds
            while time.monotonic() < until and read():
                pass
            os.write(fd, keys)
        until = time.monotonic() + 3
        while time.monotonic() < until and read():
            pass
    finally:
        try:
            os.kill(pid, signal.SIGTERM)
        except ProcessLookupError:
            pass
        os.waitpid(pid, 0)
        os.close(fd)
    return bytes(out)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--output', type=Path, default=OUT / (NAME + '.bin'))
    parser.add_argument('--print', action='store_true', help='print the recording as Python byte strings')
    args = parser.parse_args()
    program = shutil.which('claude')
    if not program or not shutil.which('sandbox-exec'):
        raise SystemExit('needs Claude Code and macOS sandbox-exec')
    with tempfile.TemporaryDirectory(prefix='bmux-claude-') as name:
        scratch = Path(name).resolve()
        home, config, project = scratch / 'home', scratch / 'home/.claude', scratch / 'home/demo'
        project.mkdir(parents=True)
        config.mkdir()
        (scratch / 'tmp').mkdir()
        (project / 'greeting.c').write_text(GREETING)
        (project / 'notes.txt').write_text(NOTES)
        settings = {'hasCompletedOnboarding': True, 'theme': 'dark', 'numStartups': 5,
                    'customApiKeyResponses': {'approved': [KEY[-20:]], 'rejected': []},
                    'projects': {str(project): {'hasTrustDialogAccepted': True, 'hasCompletedProjectOnboarding': True}}}
        for path in (home / '.claude.json', config / '.claude.json'):
            path.write_text(json.dumps(settings))
        Model.answers = steps(project)
        server = http.server.ThreadingHTTPServer(('127.0.0.1', 0), Model)
        threading.Thread(target=server.serve_forever, daemon=True).start()
        env = {'TERM': 'xterm-256color', 'HOME': str(home), 'CLAUDE_CONFIG_DIR': str(config), 'SHELL': '/bin/sh',
               'PATH': '/usr/bin:/bin:/usr/sbin:/sbin', 'LANG': 'en_US.UTF-8', 'TMPDIR': str(scratch / 'tmp'), 'TZ': 'UTC',
               'USER': 'demo', 'LOGNAME': 'demo',
               'ANTHROPIC_BASE_URL': f'http://127.0.0.1:{server.server_address[1]}', 'ANTHROPIC_API_KEY': KEY,
               'DISABLE_AUTOUPDATER': '1', 'CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC': '1',
               'DISABLE_TELEMETRY': '1', 'DISABLE_ERROR_REPORTING': '1'}
        argv = ['sandbox-exec', '-p', sandbox(Path.home()), program, '--permission-mode', 'acceptEdits']
        data = record(argv, [('❯'.encode(), 2.0, PROMPT.encode()), (None, 1.0, b'\r'), (b'Nothing else', 3.0, b'/'),
                             (None, 2.0, b'\x1b'), (None, 1.0, b'\x03'), (None, 0.4, b'\x03')], project, env)
        server.shutdown()
        # What it prints after leaving its screen names the session: leave that out.
        data = data[:data.index(b'\r\nResume this session')]
        # The project shows as ~/demo; nothing else of the machine may show.
        host = socket.gethostname().split('.')[0]
        private = [getpass.getuser(), str(Path.home()), host, scratch.name, str(scratch), name, '/Users/', '/private/', '/var/folders']
        uuid = re.search(rb'[0-9a-f]{8}-[0-9a-f]{4}-', data)
        if uuid or any(p.lower().encode() in data.lower() for p in private if len(p) > 2):
            raise SystemExit('the output holds private identifiers; not saved')
    args.output.write_bytes(data)
    print(f'{NAME}: {len(data)} bytes, {len(steps(project)) - len(Model.answers)} of {len(steps(project))} answers used')
    if args.print:
        for line in data.split(b'\x1b'):
            sys.stdout.write(repr(line)[1:] + '\n')


if __name__ == '__main__':
    main()
