#!/bin/bash
# The orca feature with default options, end to end: the real download from
# GitHub, state in the feature's volume, recovery after orcad is killed,
# --restart, and pairing a client. scripts/test-compose.sh covers a rebuild.
#
#   devcontainer features test --features orca --skip-scenarios \
#     --base-image mcr.microsoft.com/devcontainers/base:debian .
set +e
source dev-container-features-test-lib

RR="$HOME/.local/share/orca-runtime"
LOG="$HOME/orca-serve.log"
PORT=6768

up() {
  for _ in $(seq 1 "${1:-90}"); do
    (exec 3<>"/dev/tcp/127.0.0.1/$PORT") 2>/dev/null && return 0
    sleep 1
  done
  return 1
}

# Image contents.
check "init is PID 1" bash -c "ps -o args= -p 1 | grep -q docker-init"
check "orca-serve is on PATH" bash -c '[ "$(command -v orca-serve)" = /usr/local/bin/orca-serve ]'
check "options file is installed" grep -q "^ORCA_DEFAULT_PORT='6768'$" /usr/local/share/orca-feature/options
check "no X or GTK packages were added" bash -c "! command -v Xvfb && ! dpkg -l | grep -Eq '^ii +(xvfb|libgtk-3-0)'"
check "the state volume is mounted" mountpoint -q /var/lib/orca-feature
check "/etc/machine-id is kept in the state volume" bash -c \
  '[ "$(readlink /etc/machine-id)" = /var/lib/orca-feature/machine-id ] && grep -Eqx "[0-9a-f]{32}" /etc/machine-id'

check "the remote user owns the workspace" bash -c '[ "$(id -u vscode)" = "$(stat -c %u .)" ]'

# postStartCommand started the runtime (the harness runs lifecycle commands).
up 90 || orca-serve
check "runtime is serving" up
check "latest release is installed" bash -c "[ -x '$RR/current/bin/orca-ide' ]"
check "orca CLI on PATH runs the installed version" bash -c \
  '[ "$(orca --version 2>/dev/null | head -1)" = "$(basename "$(readlink '"$RR"'/current)")" ]'
check "the log holds no pairing offer" bash -c "! grep -q 'orca://pair' '$LOG'"
check "Orca's state is in the volume, private to the user" bash -c '
  v=/var/lib/orca-feature/$(id -un)
  [ "$(stat -c %a "$v")" = 700 ] &&
    [ "$(readlink -f ~/.config/orca)" = "$v/config" ] &&
    [ "$(readlink -f ~/.orca)" = "$v/data" ] &&
    [ "$(readlink -f ~/.local/share/orca-runtime)" = "$v/runtime" ] &&
    [ "$(readlink -f ~/orca/workspaces)" = "$v/workspaces" ]'

orca-serve --restart
# A second start while that one is still booting (orcad takes seconds to bind)
# must wait for it, not kill it as an orphan and start over.
booting=$(orca-serve 2>&1)
check "a start during boot leaves the booting runtime alone" bash -c "[[ '$booting' == *'already listening'* ]]"
up
check "it's serving again after a restart" up

# Kill orcad (the process holding the port); the supervisor brings it back.
orcad=$(awk -F'[:,]' '/"pid"/ { print $2; exit }' "$HOME/.config/orca/orcad.lock")
kill -9 "$orcad"
sleep 3
check "supervisor restarts a killed orcad" bash -c "
  for _ in \$(seq 1 90); do
    (exec 3<>/dev/tcp/127.0.0.1/$PORT) 2>/dev/null && exit 0
    sleep 1
  done
  exit 1"
check "orcad came back as a new process" bash -c \
  "new=\$(awk -F'[:,]' '/\"pid\"/ { print \$2; exit }' '$HOME/.config/orca/orcad.lock'); [ \"\$new\" != '$orcad' ]"

# Foreman's connect hook: an offer from the running server, and a real client
# pairing with it, while a terminal runs undisturbed.
HOOK=/usr/local/share/foreman/connect.d/orca
pid() { awk -F'[:,]' '/"pid"/ { print $2; exit }' "$HOME/.config/orca/orcad.lock"; }
check "connect hook is installed" test -x "$HOOK"
check "connect hook lists its actions" bash -c "$HOOK describe | grep -q '\"id\":\"desktop\"'"
orca repo add --path /tmp --kind folder >/dev/null 2>&1
orca terminal create --worktree path:/tmp --command "sleep 7777" >/dev/null 2>&1
for _ in $(seq 1 30); do pgrep -f 'sleep 7777' >/dev/null && break; sleep 1; done
running=$(pgrep -x -f 'sleep 7777') before=$(pid)
check "a terminal is running" test -n "$running"
offer=$(timeout 60 "$HOOK" run desktop 2>/dev/null)
code=$(printf '%s' "$offer" | grep -o 'orca://pair?code=[A-Za-z0-9_=-]*')
check "connect hook prints a desktop offer" bash -c "[ -n '$code' ]"
check "and one for a phone" bash -c "timeout 60 $HOOK run mobile 2>/dev/null | grep -q '\"value\":\"orca://pair.*\"qr\":true'"
client=$(mktemp -d)
check "a client pairs with the offer" bash -c \
  "HOME='$client' orca environment add --name self --pairing-code '$code' >/dev/null 2>&1"
check "and connects" bash -c "
  for _ in \$(seq 1 60); do
    HOME='$client' orca status --environment self 2>/dev/null | grep -qi 'ConnectionState: connected' && exit 0
    sleep 1
  done
  exit 1"
check "the server never restarted" test "$(pid)" = "$before"
check "the terminal never stopped" test "$(pgrep -x -f 'sleep 7777')" = "$running"

# A restart replaces the server and leaves the terminal alone.
orca-serve --restart
check "restart: the server is a new process" bash -c "[ -n '$(pid)' ] && [ '$(pid)' != '$before' ]"
check "restart: the terminal is still running" test "$(pgrep -x -f 'sleep 7777')" = "$running"
check "restart: and Orca still has it" bash -c "
  for _ in \$(seq 1 30); do
    orca terminal list 2>/dev/null | grep -q '^term_.* connected ' && exit 0
    sleep 1
  done
  exit 1"
# From a terminal, which it stops along with the rest.
before=$(pid)
orca terminal create --worktree path:/tmp --command "orca-serve --restart --all" >/dev/null 2>&1
for _ in $(seq 1 90); do [ -n "$(pid)" ] && [ "$(pid)" != "$before" ] && up && break; sleep 1; done
check "restart --all: replaces the server, run from one of its terminals" bash -c "[ -n '$(pid)' ] && [ '$(pid)' != '$before' ]"
check "restart --all: the terminal is gone" bash -c "! pgrep -x -f 'sleep 7777'"
check "restart --all: it's serving again" up

reportResults
