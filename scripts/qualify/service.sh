#!/bin/sh
# scripts/qualify/service.sh -- `boggart service` against a real systemd.
#
#   scripts/qualify/service.sh <boggart binary>
#
# tests/service_cli.lua checks the unit's text with a stand-in systemctl. This
# installs one: a user unit whose program and home hold a space, `$`, `$$`,
# `${PATH}` and `%h`, which systemd would expand if the unit let it. It checks
# which program runs, in which home, on which port, that installing again moves
# it, that it comes back after a kill, that a unit systemd refuses is reported
# as not started, and that uninstall ends it.
#
# Not a ctest: it loads and starts units for the user who runs it. Run it as an
# ordinary user where systemd is the first process, in the container that
# docs/research/qualification/README.md describes. The scratch directory it
# makes under $TMPDIR is left behind and named.
set -u
bin=${1:-}
[ -x "$bin" ] || { echo "usage: scripts/qualify/service.sh <boggart binary>" >&2; exit 2; }
XDG_RUNTIME_DIR=${XDG_RUNTIME_DIR:-/run/user/$(id -u)}; export XDG_RUNTIME_DIR
systemctl --user is-system-running 2>/dev/null | grep -Eq 'running|degraded' ||
  { echo "service: no systemd user manager here (loginctl enable-linger $(id -un))" >&2; exit 77; }

root=$(mktemp -d) || exit 2
name=qualify-$$
unit=boggart-serve-$name.service
port=$((20000 + $$ % 20000))
fails=0
ck() { if [ "$2" = "$3" ]; then echo "ok   $1"; else fails=$((fails + 1)); echo "FAIL $1: got '$2', want '$3'"; fi; }
prop() { systemctl --user show -p "$1" --value "$unit"; }
until_running() { # until the service answers, for at most 30 s
  n=0
  while [ $n -lt 60 ]; do
    if service status | grep -q 'running: yes'; then return 0; fi
    sleep 0.5; n=$((n + 1))
  done
  return 1
}
service() { verb=$1; shift; BOGGART_HOME="$root/cli" "$bin" service "$verb" --name "$name" "$@"; }

# shellcheck disable=SC2016 # the names hold these characters as they are
dir=$root'/a$HOME ${PATH} %h $$ x'
# shellcheck disable=SC2016
home=$root'/h$USER ${HOME}%h'
mkdir -p "$dir" && cp "$bin" "$dir/boggart" || exit 2

out=$(service install --bin "$dir/boggart" --home "$home" --port "$port"); ck "install exits 0" $? 0
until_running; ck "the serve answers on its port" $? 0
pid=$(prop MainPID)
ck "the program is the one named" "$(readlink "/proc/$pid/exe")" "$dir/boggart"
ck "it runs in its home" "$(readlink "/proc/$pid/cwd")" "$home"
ck "BOGGART_HOME is exact" "$(tr '\0' '\n' <"/proc/$pid/environ" | sed -n 's/^BOGGART_HOME=//p')" "$home"
ck "the output names the journal" "$(echo "$out" | grep -c "journalctl --user -u $unit")" 1

service install --bin "$dir/boggart" --home "$home" --port $((port + 1)) >/dev/null; ck "a second install exits 0" $? 0
until_running; ck "the serve answers on the new port" $? 0
ck "the old process is gone" "$([ "$(prop MainPID)" != "$pid" ] && [ ! -e "/proc/$pid" ] && echo gone)" gone

pid=$(prop MainPID)
kill -KILL "$pid"
until_running; ck "the serve comes back after a kill" $? 0
ck "as a new process" "$([ "$(prop MainPID)" != "$pid" ] && echo new)" new

mkdir -p "$root/a \"b\"" && cp "$bin" "$root/a \"b\"/boggart"
service install --bin "$root/a \"b\"/boggart" --home "$home" --port "$port" >/dev/null 2>&1
ck "a program path with a quote is refused" $? 2
service status | grep -q 'running: yes'; ck "and the installed service is left alone" $? 0

# a unit systemd will not load: a drop-in breaks it, as a hand edit might
over=${XDG_CONFIG_HOME:-$HOME/.config}/systemd/user/$unit.d
mkdir -p "$over" && printf '[Service]\nExecStart=\nExecStart=relative/path\n' >"$over/broken.conf"
out=$(service install --bin "$dir/boggart" --home "$home" --port "$port" 2>&1); ck "a unit that cannot start fails the install" $? 1
ck "and says so" "$(echo "$out" | grep -c 'not started: systemctl --user restart')" 1
mv "$over" "$root/broken.d"

service install --bin "$dir/boggart" --home "$home" --port "$port" >/dev/null
until_running; ck "mended, it starts" $? 0
pid=$(prop MainPID)
service uninstall --purge-token >/dev/null; ck "uninstall exits 0" $? 0
ck "the process is gone" "$([ ! -e "/proc/$pid" ] && echo gone)" gone
ck "the unit is gone" "$(prop LoadState)" not-found

echo "service: $fails failed; systemd $(systemctl --version | sed -n '1s/^systemd \([0-9]*\).*/\1/p'); scratch left in $root"
[ "$fails" -eq 0 ]
