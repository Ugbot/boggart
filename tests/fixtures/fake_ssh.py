#!/usr/bin/env python3
"""A stand-in for the ssh client, for tests/ssh_route.lua (BMUX-56).

The "remote host" is this machine with HOME=$FAKE_SSH_HOME, so the suite
needs no sshd. Two shapes are understood, the two `boggart ssh` uses:

  fake_ssh.py [opts] HOST CMD...      runs CMD under /bin/sh -c, as a remote
                                      login shell would run the joined words
  fake_ssh.py -N -L LOCAL:REMOTE HOST relays a Unix socket at LOCAL to the
                                      Unix socket at REMOTE until SIGTERM

Options with a value (-o, -L, -p, -l, -i, -F) are consumed. -o
StreamLocalBindUnlink=yes removes a stale LOCAL first, as ssh does; without it
an existing LOCAL is a bind failure, as with ExitOnForwardFailure. Every call
is appended to $FAKE_SSH_LOG when it is set.
"""
import os
import signal
import socket
import sys
import threading

VALUE_OPTS = {"-o", "-L", "-p", "-l", "-i", "-F"}


def parse(argv):
    opts, forwards, no_cmd, i = [], [], False, 0
    while i < len(argv):
        a = argv[i]
        if a in VALUE_OPTS:
            if a == "-o":
                opts.append(argv[i + 1])
            elif a == "-L":
                forwards.append(argv[i + 1])
            i += 2
            continue
        if a in ("-N", "-T", "-t", "-q"):
            no_cmd = no_cmd or a == "-N"
            i += 1
            continue
        if a.startswith("-"):
            sys.exit("fake_ssh: unsupported option " + a)
        return opts, forwards, no_cmd, a, argv[i + 1:]
    sys.exit("fake_ssh: no host")


def pump(src, dst):
    try:
        while True:
            data = src.recv(65536)
            if not data:
                break
            dst.sendall(data)
    except OSError:
        pass
    finally:
        for s in (src, dst):
            try:
                s.shutdown(socket.SHUT_RDWR)
            except OSError:
                pass


def relay(local, remote, unlink):
    if os.path.exists(local):
        if not unlink:
            sys.exit("fake_ssh: bind " + local + ": Address already in use")
        os.unlink(local)
    srv = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    # ssh's StreamLocalBindMask defaults to 0177, so the bound socket is 0600;
    # `boggart ctl` refuses a socket anyone else could open.
    old = os.umask(0o177)
    srv.bind(local)
    os.umask(old)
    srv.listen(16)
    # ssh leaves the bound path behind on exit; so does this, so the suite
    # sees whether `boggart ssh` cleans it up.
    signal.signal(signal.SIGTERM, lambda *_: os._exit(0))
    while True:
        conn, _ = srv.accept()
        up = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        try:
            up.connect(remote)
        except OSError:
            conn.close()
            continue
        threading.Thread(target=pump, args=(conn, up), daemon=True).start()
        threading.Thread(target=pump, args=(up, conn), daemon=True).start()


def main():
    opts, forwards, no_cmd, host, cmd = parse(sys.argv[1:])
    log = os.environ.get("FAKE_SSH_LOG")
    if log:
        with open(log, "a") as f:
            f.write(("forward " if no_cmd else "exec ") + host + "\n")
    home = os.environ["FAKE_SSH_HOME"]
    if no_cmd:
        if len(forwards) != 1:
            sys.exit("fake_ssh: -N needs exactly one -L")
        local, remote = forwards[0].split(":", 1)
        relay(local, remote, "StreamLocalBindUnlink=yes" in opts)
        return
    env = dict(os.environ)
    env["HOME"] = home
    # a real remote has its own data dir, not this machine's test home
    env["BOGGART_HOME"] = os.path.join(home, ".boggart")
    for k in ("FAKE_SSH_HOME", "FAKE_SSH_LOG"):
        env.pop(k, None)
    os.chdir(home)
    os.execve("/bin/sh", ["/bin/sh", "-c", " ".join(cmd)], env)


if __name__ == "__main__":
    main()
