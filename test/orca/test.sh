#!/bin/bash
# The orca feature with default options, end to end: the real download from
# GitHub, state in the feature's volume, pairing mode on a fresh profile,
# supervised mode once a device has connected, recovery after orcad is killed,
# and --restart. scripts/test-compose.sh covers a rebuild.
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
check "Xvfb is installed" bash -c "command -v Xvfb"
check "the state volume is mounted" mountpoint -q /var/lib/orca-feature
check "/etc/machine-id is kept in the state volume" bash -c \
  '[ "$(readlink /etc/machine-id)" = /var/lib/orca-feature/machine-id ] && grep -Eqx "[0-9a-f]{32}" /etc/machine-id'

# These base images may already provide one or both service accounts.
for user in messagebus systemd-network; do
  check "$user has a system UID" bash -c \
    "uid=\$(id -u $user) && [ \"\$uid\" -lt 1000 ]"
done
check "the remote user owns the workspace" bash -c '[ "$(id -u vscode)" = "$(stat -c %u .)" ]'

# postStartCommand started the runtime (the harness runs lifecycle commands).
up 90 || orca-serve
check "runtime is serving" up
check "latest release is installed" bash -c "[ -x '$RR/current/AppRun' ]"
check "orca CLI on PATH runs the installed version" bash -c \
  '[ "$(orca --version 2>/dev/null | head -1)" = "$(basename "$(readlink '"$RR"'/current)")" ]'
check "fresh profile starts in pairing mode" grep -q '^Pairing URL: orca://pair' "$LOG"
check "Orca's state is in the volume, private to the user" bash -c '
  v=/var/lib/orca-feature/$(id -un)
  [ "$(stat -c %a "$v")" = 700 ] &&
    [ "$(readlink -f ~/.config/orca)" = "$v/config" ] &&
    [ "$(readlink -f ~/.orca)" = "$v/data" ] &&
    [ "$(readlink -f ~/.local/share/orca-runtime)" = "$v/runtime" ] &&
    [ "$(readlink -f ~/orca/workspaces)" = "$v/workspaces" ]'

# Pretend the desktop has paired, then restart: now supervised.
sed -i -E 's/"lastSeenAt": *0/"lastSeenAt":1792252400000/' "$HOME/.config/orca/orca-devices.json"
orca-serve --restart
# A second start while that one is still booting (orcad takes seconds to bind)
# must wait for it, not kill it as an orphan and start over.
booting=$(orca-serve 2>&1)
check "a start during boot leaves the booting runtime alone" bash -c "[[ '$booting' == *'already listening'* ]]"
up
check "restart after pairing is supervised" grep -q 'hidden because this supervised server' "$LOG"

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

# Foreman's connect hook: an offer for another desktop, a real client pairing
# with it, and the runtime back to supervised once it has.
HOOK=/usr/local/share/foreman/connect.d/orca
check "connect hook is installed" test -x "$HOOK"
check "connect hook lists its actions" bash -c "$HOOK describe | grep -q '\"id\":\"desktop\"'"
offer=$(timeout 300 "$HOOK" run desktop 2>/dev/null)
code=$(printf '%s' "$offer" | grep -o 'orca://pair?code=[A-Za-z0-9_=-]*')
check "connect hook prints a desktop offer" bash -c "[ -n '$code' ]"
check "the runtime is in pairing mode for it" bash -c "! grep -q 'hidden because this supervised server' '$LOG'"
client=$(mktemp -d)
check "a client pairs with the offer" bash -c \
  "HOME='$client' orca environment add --name self --pairing-code '$code' >/dev/null 2>&1"
# `environment add` only saves it; the desktop app connects straight away,
# and this stands in for that. Not checked: the runtime restarts once the
# offer is used, and this can race it.
HOME=$client orca status --environment self >/dev/null 2>&1
check "the runtime goes back to supervised once it's used" bash -c "
  for _ in \$(seq 1 90); do
    grep -q 'hidden because this supervised server' '$LOG' && exit 0
    sleep 1
  done
  exit 1"
check "the client reconnects to the supervised runtime" bash -c "
  for _ in \$(seq 1 60); do
    HOME='$client' orca status --environment self 2>/dev/null | grep -q 'ConnectionState: connected' && exit 0
    sleep 1
  done
  exit 1"

reportResults
